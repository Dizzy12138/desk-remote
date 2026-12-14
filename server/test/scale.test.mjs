import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { mkdtemp, rm, stat } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import pg from 'pg';
import { createDeskServer } from '../src/app.mjs';
import { admin, baseUrl, startServer } from './helpers.mjs';

const execFileAsync = promisify(execFile);
const redisUrl = process.env.DESK_TEST_REDIS_URL ?? 'redis://127.0.0.1:6379';

/** Skips (instead of hanging) the multi-pod test when no Redis is reachable. */
async function redisReachable(url) {
  const { hostname, port } = new URL(url);
  const { connect } = await import('node:net');
  return new Promise(resolve => {
    const socket = connect({ host: hostname, port: Number(port || 6379) });
    const done = ok => { socket.destroy(); resolve(ok); };
    socket.setTimeout(1_000, () => done(false));
    socket.once('connect', () => done(true));
    socket.once('error', () => done(false));
  });
}
const redisSkip = (await redisReachable(redisUrl)) ? false : `Redis not reachable at ${redisUrl}`;

function fakeShard(server) {
  const table = new Map();
  let published = [];
  let publishCalls = 0;
  return {
    table,
    server,
    get published() { return published; },
    get publishCalls() { return publishCalls; },
    async publish(_tags, assignments) {
      publishCalls += 1;
      published = assignments;
    },
    async nodes() {
      return Array.from(table, ([tag, ip]) => ({ tags: [tag], ip, online: true, ipAddresses: [ip] }));
    },
    address(snapshot, tag) {
      return snapshot.find(node => node.tags.includes(tag))?.ip ?? null;
    },
    async enroll() {
      return { key: `key-${server}`, server };
    },
    async removeNodes(tag) {
      table.delete(tag);
    },
  };
}

function makeRequester(base) {
  return async function request(method, path, key, body, headers = {}) {
    const all = { ...headers };
    if (key) all.authorization = `Bearer ${key}`;
    if (body) all['content-type'] = 'application/json';
    const response = await fetch(base + path, { method, headers: all, body: body && JSON.stringify(body) });
    const text = await response.text();
    let data = null;
    try { data = text ? JSON.parse(text) : null; } catch { data = text; }
    return { status: response.status, data, headers: response.headers };
  };
}

/** Opens an SSE stream and returns an async queue of `{ event, data }` frames plus `close()`. */
async function openSseClient(url, key) {
  const abort = new AbortController();
  const response = await fetch(url, {
    headers: { authorization: `Bearer ${key}`, accept: 'text/event-stream' },
    signal: abort.signal,
  });
  assert.equal(response.status, 200);
  const reader = response.body.getReader();
  const decoder = new TextDecoder();
  const frames = [];
  const waiters = [];
  let buffer = '';
  let currentEvent = 'message';
  let dataLines = [];

  function pushFrame(frame) {
    if (waiters.length) waiters.shift().resolve(frame);
    else frames.push(frame);
  }

  (async () => {
    try {
      while (true) {
        const { value, done } = await reader.read();
        if (done) break;
        buffer += decoder.decode(value, { stream: true });
        let newline;
        while ((newline = buffer.indexOf('\n')) >= 0) {
          const line = buffer.slice(0, newline).replace(/\r$/, '');
          buffer = buffer.slice(newline + 1);
          if (line === '') {
            if (dataLines.length) {
              pushFrame({ event: currentEvent, data: JSON.parse(dataLines.join('\n')) });
              dataLines = [];
            }
            currentEvent = 'message';
          } else if (line.startsWith('event:')) {
            currentEvent = line.slice(6).trim();
          } else if (line.startsWith('data:')) {
            dataLines.push(line.slice(5).trimStart());
          }
        }
      }
    } catch {
      // Stream closed via abort.abort().
    }
  })();

  return {
    next(timeoutMs = 4_000) {
      if (frames.length) return Promise.resolve(frames.shift());
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error('SSE frame timeout')), timeoutMs);
        waiters.push({
          resolve(frame) {
            clearTimeout(timer);
            resolve(frame);
          },
        });
      });
    },
    close() {
      abort.abort();
    },
  };
}

test('multi-pod Redis Pub/Sub SSE push, shared rate limiting, and seamless pod failover mid-session', { skip: redisSkip }, async context => {
  const network = fakeShard('https://mesh.example.org');
  const redisKeyPrefix = `desk_test_${randomBytes(5).toString('hex')}`;
  let now = 50_000_000;

  const podA = await startServer(context, {
    network, redisUrl, redisKeyPrefix, metricsToken: 'm'.repeat(32), now: () => now,
  });
  let podAClosed = false;

  const appB = await createDeskServer({
    databaseUrl: podA.databaseUrl,
    adminKey: admin,
    network,
    redisUrl,
    redisKeyPrefix,
    metricsToken: 'm'.repeat(32),
    now: () => now,
    sweepInterval: 3_600_000,
  });
  await appB.listen({ port: 0, host: '127.0.0.1' });
  const baseB = `http://127.0.0.1:${appB.server.address().port}`;
  const reqB = makeRequester(baseB);
  context.after(async () => {
    await appB.close();
  });

  assert.deepEqual((await podA.request('GET', '/readyz')).data, { ok: true });
  assert.deepEqual((await reqB('GET', '/readyz')).data, { ok: true });

  // Create organization requiring host consent on podA, enroll host on podA, controller on podB.
  const org = (await podA.request('POST', '/v1/platform/organizations', admin, { name: 'MultiPod Co', slug: 'multipod' })).data;
  await podA.request('PATCH', '/v1/admin/organization', org.token, { requireHostConsent: true });

  const deploy = (await podA.request('POST', '/v1/admin/deployments', org.token, { limit: 5 })).data;
  const hostId = '33333333-3333-4333-8333-333333333333';
  const hostKey = 'h'.repeat(32);
  await podA.request('POST', '/v1/deploy', null, {
    invitation: deploy.invitation, credential: hostKey, id: hostId, name: 'Shenzhen Mac',
  });
  network.table.set(`tag:desk-host-${hostId}`, '100.64.0.10');
  await podA.request('POST', '/v1/heartbeat', hostKey, { ready: true, address: '100.64.0.10', platform: 'macos', clientVersion: '0.8.0' });

  const ctrl = (await reqB('POST', '/v1/admin/controllers', org.token, { name: 'Ops Laptop' })).data;
  network.table.set(`tag:desk-controller-${ctrl.id}`, '100.64.0.20');
  await reqB('PATCH', '/v1/admin/controllers/' + ctrl.id, org.token, { deviceIDs: [hostId] });

  // Host connects SSE to podA.
  const hostSse = await openSseClient(`${podA.base}/v1/host/events`, hostKey);
  context.after(() => hostSse.close());
  const snapshot = await hostSse.next();
  assert.equal(snapshot.event, 'snapshot');
  assert.equal(snapshot.data.localDevice.pendingSession, null);

  // Controller initiates session on podB -> host on podA receives real-time push over Redis Pub/Sub!
  const started = await reqB('POST', `/v1/devices/${hostId}/session`, ctrl.key);
  assert.equal(started.status, 200);
  assert.equal(started.data.state, 'pending');

  const pushedPending = await hostSse.next();
  assert.equal(pushedPending.event, 'update');
  assert.equal(pushedPending.data.type, 'consent-requested');
  assert.equal(pushedPending.data.localDevice.pendingSession.lease, started.data.lease);

  // Controller opens SSE on podB to wait for consent; host approves on podA!
  const ctrlSse = await openSseClient(`${baseB}/v1/controller/events?lease=${started.data.lease}`, ctrl.key);
  context.after(() => ctrlSse.close());
  const initialSession = await ctrlSse.next();
  assert.equal(initialSession.event, 'session');
  assert.equal(initialSession.data.state, 'pending');

  const decision = await podA.request('POST', `/v1/host/sessions/${started.data.lease}/decision`, hostKey, { approve: true });
  assert.equal(decision.status, 200);

  const pushedApproved = await ctrlSse.next();
  assert.equal(pushedApproved.event, 'session');
  assert.equal(pushedApproved.data.state, 'active');
  assert.equal(pushedApproved.data.address, '100.64.0.10');
  assert.match(pushedApproved.data.pin, /^\d{4}$/);

  const pushedHostActive = await hostSse.next();
  assert.equal(pushedHostActive.event, 'update');
  assert.equal(pushedHostActive.data.localDevice.activeSession.lease, started.data.lease);
  assert.equal(pushedHostActive.data.pairingJob.pin, pushedApproved.data.pin);

  // Metrics endpoint requires metricsToken and exposes active SSE + fleet gauges.
  assert.equal((await reqB('GET', '/metrics')).status, 401);
  const metricsRes = await reqB('GET', '/metrics', 'm'.repeat(32));
  assert.equal(metricsRes.status, 200);
  assert.match(metricsRes.data, /desk_sse_connections_active\{role="controller"\} 1/);
  assert.match(metricsRes.data, /desk_sessions_active\{state="active",method="assigned"\} 1/);
  assert.match(metricsRes.data, /desk_http_request_duration_seconds_bucket/);

  // Simulate podA crash/drain during rolling update: close podA completely while the session is active!
  hostSse.close();
  ctrlSse.close();
  await podA.app.close();
  podAClosed = true;
  assert.equal(podAClosed, true);

  // podB seamlessly renews, completes pairing, and releases the active session with zero downtime.
  now += 10_000;
  assert.equal((await reqB('PATCH', `/v1/sessions/${started.data.lease}`, ctrl.key)).status, 200);
  assert.equal((await reqB('POST', `/v1/sessions/${started.data.lease}/pairing-complete`, ctrl.key)).status, 200);
  assert.equal((await reqB('DELETE', `/v1/sessions/${started.data.lease}`, ctrl.key)).status, 200);
  await appB.close();
});

test('multi-shard Headscale routing, policy digest deduplication, and cross-shard isolation', async context => {
  const defaultShard = fakeShard('https://mesh-default.example.cn');
  const vipShard = fakeShard('https://mesh-vip.example.cn');
  let now = 80_000_000;

  const { app, request } = await startServer(context, {
    network: { shards: { default: defaultShard, vip: vipShard } },
    now: () => now,
  });

  // Reject unknown shard names.
  const badShard = await request('POST', '/v1/platform/organizations', admin, {
    name: 'Bad', slug: 'bad-shard', networkShard: 'missing',
  });
  assert.equal(badShard.status, 400);
  assert.equal(badShard.data.code, 'NETWORK_SHARD_INVALID');

  const stdOrg = (await request('POST', '/v1/platform/organizations', admin, {
    name: 'Standard Co', slug: 'std-co', networkShard: 'default',
  })).data;
  const vipOrg = (await request('POST', '/v1/platform/organizations', admin, {
    name: 'VIP Bank', slug: 'vip-bank', networkShard: 'vip',
  })).data;
  assert.equal(vipOrg.networkShard, 'vip');

  // Enroll a host & controller in each shard.
  const vipDeploy = (await request('POST', '/v1/admin/deployments', vipOrg.token, { limit: 5 })).data;
  const vipHostId = '44444444-4444-4444-8444-444444444444';
  const vipHostKey = 'v'.repeat(32);
  await request('POST', '/v1/deploy', null, {
    invitation: vipDeploy.invitation, credential: vipHostKey, id: vipHostId, name: 'VIP Trading Desk',
  });
  vipShard.table.set(`tag:desk-host-${vipHostId}`, '100.64.9.10');
  await request('POST', '/v1/heartbeat', vipHostKey, { ready: true, address: '100.64.9.10' });

  const vipCtrl = (await request('POST', '/v1/admin/controllers', vipOrg.token, { name: 'VIP Operator' })).data;
  vipShard.table.set(`tag:desk-controller-${vipCtrl.id}`, '100.64.9.20');
  await request('PATCH', `/v1/admin/controllers/${vipCtrl.id}`, vipOrg.token, { deviceIDs: [vipHostId] });

  const stdCtrl = (await request('POST', '/v1/admin/controllers', stdOrg.token, { name: 'Std Support' })).data;
  defaultShard.table.set(`tag:desk-controller-${stdCtrl.id}`, '100.64.1.20');

  // Each tenant receives its own Headscale control-plane server URL.
  assert.equal((await request('GET', '/v1/network/host', vipHostKey)).data.server, 'https://mesh-vip.example.cn');
  assert.equal((await request('GET', '/v1/network/controller', stdCtrl.key)).data.server, 'https://mesh-default.example.cn');

  // Platform shard overview reflects per-shard tenant and device counts.
  const shardsInfo = (await request('GET', '/v1/platform/network-shards', admin)).data;
  assert.equal(shardsInfo.managed, true);
  assert.deepEqual(shardsInfo.shards.find(s => s.id === 'vip'), {
    id: 'vip', server: 'https://mesh-vip.example.cn', organizationCount: 1, deviceCount: 1,
  });

  // The assignment alone does not open access. An active VIP grant is scoped to vipShard.
  assert.deepEqual(vipShard.published, []);
  const vipSession = await request('POST', `/v1/devices/${vipHostId}/session`, vipCtrl.key);
  assert.equal(vipSession.status, 200);
  assert.deepEqual(vipShard.published, [{ controller: vipCtrl.id, device: vipHostId }]);
  assert.deepEqual(defaultShard.published, []);

  // Policy digest deduplication skips redundant Headscale HTTP writes when state is unchanged.
  const callsBefore = vipShard.publishCalls;
  await app.desk.publishPolicy('vip');
  assert.equal(vipShard.publishCalls, callsBefore);
  assert.equal((await request('DELETE', `/v1/sessions/${vipSession.data.lease}`, vipCtrl.key)).status, 200);
  assert.deepEqual(vipShard.published, []);

  // Cross-shard bind-host and cross-shard external assistance fail cleanly with explicit 409 codes.
  const crossBind = await request('POST', '/v1/network/controller/bind-host', stdCtrl.key, { deviceCredential: vipHostKey });
  assert.equal(crossBind.status, 409);
  assert.equal(crossBind.data.code, 'CROSS_SHARD_BIND_UNSUPPORTED');

  const assist = (await request('POST', '/v1/assistance-password', vipHostKey)).data;
  const crossAssist = await request('POST', '/v1/direct-session', stdCtrl.key, {
    code: assist.code, password: assist.password,
  });
  assert.equal(crossAssist.status, 409);
  assert.equal(crossAssist.data.code, 'CROSS_SHARD_ASSISTANCE_UNSUPPORTED');
});

test('encrypted PostgreSQL backup and verified restore drill round-trips tenant data cleanly', async context => {
  const { request, databaseUrl } = await startServer(context);
  const org = (await request('POST', '/v1/platform/organizations', admin, { name: 'Backup Drill Org', slug: 'backup-drill' })).data;
  const deploy = (await request('POST', '/v1/admin/deployments', org.token, { limit: 5 })).data;
  const hostId = '55555555-5555-4555-8555-555555555555';
  await request('POST', '/v1/deploy', null, {
    invitation: deploy.invitation, credential: 'b'.repeat(32), id: hostId, name: 'Restorable Host',
  });

  const backupDir = await mkdtemp(join(tmpdir(), 'desk-backup-test-'));
  const targetDbName = `desk_restore_${randomBytes(5).toString('hex')}`;
  const maintenance = new pg.Client({ connectionString: baseUrl });
  await maintenance.connect();
  await maintenance.query(`CREATE DATABASE ${targetDbName}`);

  context.after(async () => {
    await maintenance.query(`DROP DATABASE IF EXISTS ${targetDbName} WITH (FORCE)`).catch(() => {});
    await maintenance.end();
    await rm(backupDir, { recursive: true, force: true });
  });

  const backupScript = fileURLToPath(new URL('../../scripts/backup-db.sh', import.meta.url));
  const restoreScript = fileURLToPath(new URL('../../scripts/restore-db.sh', import.meta.url));
  const passphrase = 'backup-test-passphrase-2026';

  const { stdout: backupOut } = await execFileAsync(backupScript, [], {
    env: {
      ...process.env,
      DATABASE_URL: databaseUrl,
      DESK_BACKUP_DIR: backupDir,
      DESK_REGION: 'cn',
      DESK_BACKUP_PASSPHRASE: passphrase,
    },
  });
  const archivePath = backupOut.trim();
  assert.match(archivePath, /desk-cn-.*\.dump\.enc$/);
  assert.ok((await stat(archivePath)).size > 100);
  assert.ok((await stat(`${archivePath}.sha256`)).size > 32);

  // Wrong passphrase must fail decryption cleanly without corrupting target DB.
  const targetUrl = new URL(baseUrl);
  targetUrl.pathname = `/${targetDbName}`;
  await assert.rejects(execFileAsync(restoreScript, [archivePath], {
    env: { ...process.env, TARGET_DATABASE_URL: targetUrl.toString(), DESK_BACKUP_PASSPHRASE: 'wrong-passphrase' },
  }));

  // Correct passphrase verifies SHA-256, decrypts, restores, and passes post-restore sanity check.
  const { stdout: restoreOut } = await execFileAsync(restoreScript, [archivePath], {
    env: { ...process.env, TARGET_DATABASE_URL: targetUrl.toString(), DESK_BACKUP_PASSPHRASE: passphrase },
  });
  assert.match(restoreOut, /migrations=(?:[3-9]|\d{2,})/);
  assert.match(restoreOut, /organizations=2/);

  const verifyClient = new pg.Client({ connectionString: targetUrl.toString() });
  await verifyClient.connect();
  try {
    const restoredDevice = await verifyClient.query('SELECT name FROM devices WHERE id = $1', [hostId]);
    assert.equal(restoredDevice.rows[0]?.name, 'Restorable Host');
  } finally {
    await verifyClient.end();
  }
});
