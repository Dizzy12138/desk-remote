#!/usr/bin/env node
/**
 * Desk Remote Hosted Go-Live Smoke & High-Concurrency Load Acceptance Tool (`scripts/loadtest-hosted.mjs`).
 *
 * Performs two phases against a live Desk Remote cluster (local, `cn` bare-metal k3s, or `global` cloud VM):
 *   1. Pre-flight Smoke Verification:
 *      - Liveness (`/healthz`), readiness (`/readyz` Postgres + Redis), public status (`/v1/public/status`)
 *      - Web consoles (`/admin`, `/mobile`, `/mobile/manifest.webmanifest`, `/status`) & strict CSP headers
 *      - Prometheus metrics (`/metrics`, when `--metrics-token` is provided or unauthenticated)
 *   2. Isolated Multi-Tenant Concurrent Load Benchmark:
 *      - Creates an isolated temporary enterprise tenant (`loadtest-<runId>`)
 *      - Batch-enrolls N simulated unattended multi-display hosts via deployment tickets
 *      - Executes concurrent heartbeat bursts, SSE push stream subscriptions (`/v1/host/events`),
 *        and full remote-control session lifecycles (acquire -> live display switch ->
 *        P2P offer and delivery metadata -> release; marks the run incomplete if a live Headscale
 *        shard requires real WireGuard nodes not simulated by HTTP)
 *      - Reports p50 / p95 / p99 latencies, throughput (req/s), and enforces 0% unexpected error rate
 *      - Deletes the temporary tenant (`DELETE /v1/platform/organizations/:id`) on exit so zero test data remains!
 *
 * Usage:
 *   node scripts/loadtest-hosted.mjs \
 *     --url https://cn.deskremote.cn \
 *     --admin-key "$DESK_ADMIN_KEY" \
 *     [--metrics-token "$DESK_METRICS_TOKEN"] \
 *     [--devices 60] \
 *     [--sessions 20] \
 *     [--heartbeat-rounds 3] \
 *     [--concurrency 15] \
 *     [--max-p95-ms 800] \
 *     [--json]
 */
import { randomBytes, randomUUID } from 'node:crypto';
import { realpathSync } from 'node:fs';
import { performance } from 'node:perf_hooks';
import { pathToFileURL } from 'node:url';

function parseArgs(argv) {
  const opts = {
    url: process.env.DESK_PUBLIC_URL || 'http://127.0.0.1:8787',
    adminKey: process.env.DESK_ADMIN_KEY || '',
    metricsToken: process.env.DESK_METRICS_TOKEN || '',
    devices: 40,
    sessions: 15,
    heartbeatRounds: 3,
    concurrency: 12,
    maxP95Ms: 1200,
    smokeOnly: false,
    json: false,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i];
    const next = () => {
      if (i + 1 >= argv.length) throw new Error(`参数 ${flag} 缺少值`);
      i += 1;
      return argv[i];
    };
    // Math.max(1, NaN) is NaN, which would silently turn the benchmark loops into no-ops and report a pass.
    const integer = () => {
      const value = Number(next());
      if (!Number.isInteger(value)) throw new Error(`参数 ${flag} 需要整数`);
      return value;
    };
    switch (flag) {
      case '--url': opts.url = next().replace(/\/+$/, ''); break;
      case '--admin-key': opts.adminKey = next().trim(); break;
      case '--metrics-token': opts.metricsToken = next().trim(); break;
      case '--devices': opts.devices = Math.max(1, integer()); break;
      case '--sessions': opts.sessions = Math.max(0, integer()); break;
      case '--heartbeat-rounds': opts.heartbeatRounds = Math.max(1, integer()); break;
      case '--concurrency': opts.concurrency = Math.max(1, integer()); break;
      case '--max-p95-ms': opts.maxP95Ms = Math.max(50, integer()); break;
      case '--smoke-only': opts.smokeOnly = true; break;
      case '--json': opts.json = true; break;
      case '--help':
      case '-h':
        console.log('用法: node scripts/loadtest-hosted.mjs --url <https://...> --admin-key <DESK_ADMIN_KEY> [--devices 60] [--sessions 20] [--concurrency 15] [--smoke-only] [--json]');
        process.exit(0);
        break;
      default:
        throw new Error(`未知参数: ${flag}`);
    }
  }
  return opts;
}

function percentile(sortedMs, p) {
  if (!sortedMs.length) return 0;
  const idx = Math.min(sortedMs.length - 1, Math.max(0, Math.ceil((p / 100) * sortedMs.length) - 1));
  return Number(sortedMs[idx].toFixed(2));
}

async function mapConcurrent(items, limit, worker) {
  const results = new Array(items.length);
  let cursor = 0;
  let failure;
  const runners = Array.from({ length: Math.min(limit, items.length) }, async () => {
    while (!failure && cursor < items.length) {
      const idx = cursor;
      cursor += 1;
      try {
        results[idx] = await worker(items[idx], idx);
      } catch (error) {
        failure ??= error;
      }
    }
  });
  // Do not delete the test tenant while enrollment transactions are still in flight.
  await Promise.all(runners);
  if (failure) throw failure;
  return results;
}

export async function runHostedAcceptance(opts) {
  if (!opts.adminKey || opts.adminKey.length < 32) {
    throw new Error('请通过 --admin-key 或环境变量 DESK_ADMIN_KEY 提供至少 32 位的平台管理员密钥');
  }
  const latencies = [];
  const stageStats = {};
  let totalRequests = 0;
  let unexpectedErrors = 0;
  const startedAt = performance.now();

  function recordStage(stage, elapsedMs, ok = true) {
    totalRequests += 1;
    latencies.push(elapsedMs);
    if (!ok) unexpectedErrors += 1;
    if (!stageStats[stage]) stageStats[stage] = { count: 0, errors: 0, samples: [] };
    stageStats[stage].count += 1;
    if (!ok) stageStats[stage].errors += 1;
    stageStats[stage].samples.push(elapsedMs);
  }

  async function api(stage, method, path, { key = null, body = undefined, headers = {}, rawBody = false } = {}) {
    const t0 = performance.now();
    const reqHeaders = { ...headers };
    if (key) reqHeaders.authorization = `Bearer ${key}`;
    let payload = body;
    if (body !== undefined && !rawBody) {
      reqHeaders['content-type'] = 'application/json';
      payload = JSON.stringify(body);
    }
    const response = await fetch(`${opts.url}${path}`, { method, headers: reqHeaders, body: payload });
    const text = await response.text();
    const elapsed = performance.now() - t0;
    let data = null;
    try { data = text ? JSON.parse(text) : null; } catch { data = text; }
    return { status: response.status, data, headers: response.headers, elapsed };
  }

  // ---- Phase 1: Pre-Flight Smoke Verification ----
  const smoke = {};
  for (const [label, path] of [
    ['healthz', '/healthz'],
    ['readyz', '/readyz'],
    ['publicStatus', '/v1/public/status'],
    ['publicPlans', '/v1/public/plans'],
    ['adminHtml', '/admin'],
    ['mobileHtml', '/mobile'],
    ['mobileManifest', '/mobile/manifest.webmanifest'],
    ['statusHtml', '/status'],
  ]) {
    const res = await api('smoke', 'GET', path);
    const ok = res.status === 200;
    recordStage('smoke', res.elapsed, ok);
    if (!ok) throw new Error(`冒烟检查失败 [${path}]: HTTP ${res.status} ${JSON.stringify(res.data)}`);
    if (label === 'adminHtml' || label === 'mobileHtml') {
      const csp = res.headers.get('content-security-policy') || '';
      if (!csp.includes("script-src 'self'")) {
        throw new Error(`安全响应头缺失严格 CSP [${path}]: ${csp}`);
      }
    }
    if (label === 'publicStatus') {
      if (!res.data?.ok) throw new Error(`公开状态页显示服务降级: ${JSON.stringify(res.data)}`);
      smoke.region = res.data.region;
      smoke.version = res.data.version;
      smoke.managedNetwork = res.data.components?.managedNetwork === 'operational';
    }
  }

  if (opts.metricsToken) {
    const mRes = await api('smoke', 'GET', '/metrics', { key: opts.metricsToken });
    const ok = mRes.status === 200 && typeof mRes.data === 'string' && mRes.data.includes('desk_');
    recordStage('smoke', mRes.elapsed, ok);
    if (!ok) throw new Error(`Prometheus /metrics 校验失败: HTTP ${mRes.status}`);
    smoke.metricsVerified = true;
  }

  if (opts.smokeOnly) {
    return buildReport({ opts, smoke, latencies, stageStats, totalRequests, unexpectedErrors, startedAt });
  }

  // ---- Phase 2: Isolated Multi-Tenant Concurrent Load Benchmark ----
  const runSlug = `lt-${randomBytes(4).toString('hex')}`;
  const createdOrg = await api('tenant-setup', 'POST', '/v1/platform/organizations', {
    key: opts.adminKey,
    body: {
      name: `LoadTest-${runSlug}`,
      slug: runSlug,
      plan: 'enterprise',
      deviceLimit: Math.max(opts.devices + 10, 100),
      concurrentSessionLimit: Math.max(opts.sessions + 10, 50),
    },
  });
  recordStage('tenant-setup', createdOrg.elapsed, createdOrg.status === 200);
  if (createdOrg.status !== 200) {
    throw new Error(`创建隔离压测组织失败: HTTP ${createdOrg.status} ${JSON.stringify(createdOrg.data)}`);
  }
  const orgId = createdOrg.data.id;
  const orgToken = createdOrg.data.token;

  const openSseAborts = [];
  try {
    // 1) Create batch deployment ticket & controller
    const dep = await api('tenant-setup', 'POST', '/v1/admin/deployments', {
      key: orgToken,
      body: { limit: opts.devices, hostOnly: true },
    });
    recordStage('tenant-setup', dep.elapsed, dep.status === 200);
    if (dep.status !== 200) throw new Error(`签发批量部署票据失败: HTTP ${dep.status}`);

    const policy = await api('tenant-setup', 'PATCH', '/v1/admin/organization', {
      key: orgToken, body: { allowFileTransfer: true },
    });
    recordStage('tenant-setup', policy.elapsed, policy.status === 200);

    const ctrl = await api('tenant-setup', 'POST', '/v1/admin/controllers', {
      key: orgToken,
      body: { name: 'LoadTest-Controller' },
    });
    recordStage('tenant-setup', ctrl.elapsed, ctrl.status === 200);
    if (ctrl.status !== 200) throw new Error(`创建压测控制端失败: HTTP ${ctrl.status}`);

    // 2) Concurrent device enrollment
    const deviceSpecs = Array.from({ length: opts.devices }, (_, i) => ({
      index: i,
      id: randomUUID(),
      credential: randomBytes(24).toString('base64url'),
      address: `192.168.${10 + Math.floor(i / 200)}.${10 + (i % 200)}`,
    }));

    // /v1/deploy is capped at 300 per source per minute. Wait between waves
    // of new registrations. Heartbeats below still target the entire fleet.
    for (let offset = 0; offset < deviceSpecs.length; offset += 250) {
      if (offset) await new Promise(resolve => setTimeout(resolve, 62_000));
      await mapConcurrent(deviceSpecs.slice(offset, offset + 250), opts.concurrency, async spec => {
        const res = await api('enroll', 'POST', '/v1/deploy', {
          body: {
            invitation: dep.data.invitation,
            id: spec.id,
            credential: spec.credential,
            name: `LT-Host-${spec.index + 1}`,
          },
        });
        recordStage('enroll', res.elapsed, res.status === 200);
        if (res.status !== 200) {
          throw new Error(`设备并发登记失败 (#${spec.index}): HTTP ${res.status} ${JSON.stringify(res.data)}`);
        }
      });
    }

    // Assign devices to controller
    const assign = await api('tenant-setup', 'PATCH', `/v1/admin/controllers/${ctrl.data.id}`, {
      key: orgToken,
      body: { deviceIDs: deviceSpecs.map(d => d.id) },
    });
    recordStage('tenant-setup', assign.elapsed, assign.status === 200);

    // 3) Open SSE streams on a subset of hosts to verify real-time push fan-out under load
    const sseSampleCount = Math.min(10, deviceSpecs.length);
    for (let i = 0; i < sseSampleCount; i += 1) {
      const abort = new AbortController();
      openSseAborts.push(abort);
      const t0 = performance.now();
      const sseRes = await fetch(`${opts.url}/v1/host/events`, {
        headers: { authorization: `Bearer ${deviceSpecs[i].credential}`, accept: 'text/event-stream' },
        signal: abort.signal,
      });
      recordStage('sse-connect', performance.now() - t0, sseRes.status === 200);
    }

    // 4) Concurrent multi-display unattended heartbeat rounds
    for (let round = 0; round < opts.heartbeatRounds; round += 1) {
      await mapConcurrent(deviceSpecs, opts.concurrency, async spec => {
        const res = await api('heartbeat', 'POST', '/v1/heartbeat', {
          key: spec.credential,
          body: {
            ready: true,
            address: spec.address,
            platform: spec.index % 2 === 0 ? 'windows' : 'macos',
            clientVersion: '1.0.1',
            p2pFilePort: 47900,
            unattended: true,
            displays: [
              { index: 0, name: 'Primary', width: 2560, height: 1440, primary: true },
              { index: 1, name: 'Secondary', width: 1920, height: 1080, primary: false },
            ],
          },
        });
        recordStage('heartbeat', res.elapsed, res.status === 200);
      });
    }

    // 5) Controller device directory query under load
    const listRes = await api('device-list', 'GET', '/v1/devices', { key: ctrl.data.key });
    recordStage('device-list', listRes.elapsed, listRes.status === 200 && Array.isArray(listRes.data));

    // 6) Concurrent remote-control session + H6 data-channel lifecycles
    // Note: when live Headscale is enabled on a real server, HTTP-simulated hosts aren't registered as
    // real WireGuard peers in Headscale, so `/v1/devices/:id/session` legitimately returns 409 NETWORK_NOT_READY.
    const sessionTargets = deviceSpecs.slice(0, Math.min(opts.sessions, deviceSpecs.length));
    // Hold all leases until the last acquire completes. The previous
    // per-worker release silently limited a 50-session run to 10 leases.
    const started = await mapConcurrent(sessionTargets, opts.concurrency, async spec => {
      const startRes = await api('session-start', 'POST', `/v1/devices/${spec.id}/session`, {
        key: ctrl.data.key,
        body: { displayIndex: 0 },
      });
      const isExpectedWireGuardGate = smoke.managedNetwork && startRes.status === 409 && (
        startRes.data?.code === 'NETWORK_NOT_READY' ||
        (startRes.data?.code === 'DEVICE_UNAVAILABLE' && startRes.data?.reason === 'network')
      );
      if (isExpectedWireGuardGate) {
        // Expected on live Headscale cluster because simulated HTTP hosts do not run real tailscaled WireGuard tunnels.
        recordStage('session-start-network-gated', startRes.elapsed, false);
        return;
      }
      recordStage('session-start', startRes.elapsed, startRes.status === 200 && Boolean(startRes.data?.p2p?.token));
      if (startRes.status !== 200) return;

      return { spec, lease: startRes.data.lease };
    });
    const active = started.filter(Boolean);
    smoke.activeSessions = active.length;
    await opts.onSessionsAcquired?.(active.length);
    await mapConcurrent(active, opts.concurrency, async ({ spec, lease }) => {
      const dispRes = await api('display-switch', 'PATCH', `/v1/sessions/${lease}/display`, {
        key: ctrl.data.key,
        body: { displayIndex: 1 },
      });
      recordStage('display-switch', dispRes.elapsed, dispRes.status === 200);

      // No media or file contents are sent to the API.
      const record = { fileId: randomUUID(), name: 'acceptance.txt', size: 1024, sha256: 'a'.repeat(64) };
      const offer = await api('p2p-file-signaling', 'POST', `/v1/sessions/${lease}/p2p-files`, {
        key: spec.credential, body: { ...record, stage: 'offered' },
      });
      const delivered = await api('p2p-file-signaling', 'POST', `/v1/sessions/${lease}/p2p-files`, {
        key: ctrl.data.key, body: { ...record, stage: 'delivered' },
      });
      recordStage('p2p-file-signaling', offer.elapsed, offer.status === 200);
      recordStage('p2p-file-delivered', delivered.elapsed, delivered.status === 200);

      const endRes = await api('session-end', 'DELETE', `/v1/sessions/${lease}`, { key: ctrl.data.key });
      recordStage('session-end', endRes.elapsed, endRes.status === 200);
    });
  } finally {
    for (const abort of openSseAborts) abort.abort();
    const cleanup = await api('tenant-cleanup', 'DELETE', `/v1/platform/organizations/${orgId}`, {
      key: opts.adminKey,
    });
    recordStage('tenant-cleanup', cleanup.elapsed, cleanup.status === 200);
  }

  return buildReport({ opts, smoke, latencies, stageStats, totalRequests, unexpectedErrors, startedAt });
}

function buildReport({ opts, smoke, latencies, stageStats, totalRequests, unexpectedErrors, startedAt }) {
  const durationSec = (performance.now() - startedAt) / 1000;
  const sorted = [...latencies].sort((a, b) => a - b);
  const p50 = percentile(sorted, 50);
  const p95 = percentile(sorted, 95);
  const p99 = percentile(sorted, 99);
  const rps = Number((totalRequests / Math.max(durationSec, 0.001)).toFixed(1));

  const stages = {};
  for (const [name, st] of Object.entries(stageStats)) {
    const s = [...st.samples].sort((a, b) => a - b);
    stages[name] = {
      count: st.count,
      errors: st.errors,
      p50Ms: percentile(s, 50),
      p95Ms: percentile(s, 95),
    };
  }

  const passed = unexpectedErrors === 0 && p95 <= opts.maxP95Ms;
  return {
    ok: passed,
    targetUrl: opts.url,
    smoke,
    benchmark: opts.smokeOnly ? null : {
      devices: opts.devices,
      sessions: opts.sessions,
      heartbeatRounds: opts.heartbeatRounds,
      concurrency: opts.concurrency,
    },
    summary: {
      totalRequests,
      unexpectedErrors,
      durationSeconds: Number(durationSec.toFixed(2)),
      requestsPerSecond: rps,
      latencyMs: { p50, p95, p99, thresholdP95: opts.maxP95Ms },
    },
    stages,
  };
}

const isDirectRun = Boolean(process.argv[1]) && (() => {
  try {
    return import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href;
  } catch {
    return import.meta.url === `file://${process.argv[1]}`;
  }
})();

if (isDirectRun) {
  Promise.resolve().then(() => runHostedAcceptance(parseArgs(process.argv.slice(2))))
    .then(report => {
      if (report.ok && !process.argv.includes('--json')) {
        console.log(`✅ Desk Remote 上线冒烟与并发压测验收通过 (${report.targetUrl})`);
        console.log(`   区域/版本: ${report.smoke.region ?? '—'} / v${report.smoke.version ?? '—'} | 总请求: ${report.summary.totalRequests} | 错误: ${report.summary.unexpectedErrors}`);
        console.log(`   吞吐率: ${report.summary.requestsPerSecond} req/s | 延迟 p50=${report.summary.latencyMs.p50}ms, p95=${report.summary.latencyMs.p95}ms, p99=${report.summary.latencyMs.p99}ms`);
      }
      console.log(JSON.stringify(report, null, 2));
      if (!report.ok) process.exit(1);
    })
    .catch(error => {
      console.error(`❌ 验收失败: ${error.message}`);
      process.exit(1);
    });
}
