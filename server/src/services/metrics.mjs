import { all, one } from '../db.mjs';
import { durations } from '../util.mjs';

const latencyBuckets = [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5];

function escapeLabel(value) {
  return String(value ?? '').replaceAll('\\', '\\\\').replaceAll('"', '\\"').replaceAll('\n', '\\n');
}

function formatLabels(labels) {
  const entries = Object.entries(labels ?? {});
  if (!entries.length) return '';
  return `{${entries.map(([k, v]) => `${k}="${escapeLabel(v)}"`).join(',')}}`;
}

/** Prometheus metrics registry & text exporter for Desk Remote API pods. */
export function createMetrics({ db, now }) {
  const httpRequests = new Map();
  const httpDurations = new Map();
  const policyPublishes = new Map();
  const activeSse = { host: 0, controller: 0 };
  let dbSnapshot = { expires: 0, lines: [] };

  function incMap(map, key, delta = 1) {
    map.set(key, (map.get(key) ?? 0) + delta);
  }

  function recordHttp(method, route, status, seconds) {
    const labelKey = JSON.stringify({ method, route, status: String(status) });
    incMap(httpRequests, labelKey, 1);

    const histKey = JSON.stringify({ method, route });
    let hist = httpDurations.get(histKey);
    if (!hist) {
      hist = { counts: new Array(latencyBuckets.length).fill(0), sum: 0, count: 0 };
      httpDurations.set(histKey, hist);
    }
    hist.sum += seconds;
    hist.count += 1;
    for (let i = 0; i < latencyBuckets.length; i++) {
      if (seconds <= latencyBuckets[i]) hist.counts[i] += 1;
    }
  }

  function recordPolicyPublish(shard, outcome) {
    incMap(policyPublishes, JSON.stringify({ shard, outcome }), 1);
  }

  function trackSse(role, delta) {
    if (role in activeSse) activeSse[role] = Math.max(0, activeSse[role] + delta);
  }

  async function loadFleetLines() {
    const timestamp = now();
    if (dbSnapshot.expires > timestamp) return dbSnapshot.lines;

    const lines = [];
    const orgs = await one(db, `
      SELECT COUNT(*) FILTER (WHERE NOT disabled)::int AS active,
             COUNT(*) FILTER (WHERE disabled)::int AS disabled
      FROM organizations
    `);
    lines.push('# HELP desk_organizations_total Registered organizations by state.');
    lines.push('# TYPE desk_organizations_total gauge');
    lines.push(`desk_organizations_total{state="active"} ${orgs.active}`);
    lines.push(`desk_organizations_total{state="disabled"} ${orgs.disabled}`);

    const cutoff = timestamp - durations.heartbeatTimeout;
    const devices = await one(db, `
      SELECT COUNT(*) FILTER (WHERE disabled)::int AS disabled,
             COUNT(*) FILTER (WHERE NOT disabled AND (last_seen IS NULL OR last_seen <= $1))::int AS offline,
             COUNT(*) FILTER (WHERE NOT disabled AND last_seen > $1 AND ready AND address <> '')::int AS ready,
             COUNT(*) FILTER (WHERE NOT disabled AND last_seen > $1 AND (NOT ready OR address = ''))::int AS unavailable
      FROM devices
    `, [cutoff]);
    lines.push('# HELP desk_devices_total Enrolled devices by health status.');
    lines.push('# TYPE desk_devices_total gauge');
    for (const status of ['ready', 'unavailable', 'offline', 'disabled']) {
      lines.push(`desk_devices_total{status="${status}"} ${devices[status]}`);
    }

    const leases = await all(db, `
      SELECT state, method, COUNT(*)::int AS count FROM leases WHERE expires > $1 GROUP BY state, method
    `, [timestamp]);
    lines.push('# HELP desk_sessions_active Currently open or pending remote-control leases.');
    lines.push('# TYPE desk_sessions_active gauge');
    if (!leases.length) {
      lines.push('desk_sessions_active{state="active",method="assigned"} 0');
    } else {
      for (const row of leases) {
        lines.push(`desk_sessions_active${formatLabels({ state: row.state, method: row.method })} ${row.count}`);
      }
    }

    dbSnapshot = { expires: timestamp + 5_000, lines };
    return lines;
  }

  async function render() {
    const out = [];
    out.push('# HELP desk_process_resident_memory_bytes Resident memory size in bytes.');
    out.push('# TYPE desk_process_resident_memory_bytes gauge');
    out.push(`desk_process_resident_memory_bytes ${process.memoryUsage().rss}`);

    out.push('# HELP desk_process_uptime_seconds Process uptime in seconds.');
    out.push('# TYPE desk_process_uptime_seconds gauge');
    out.push(`desk_process_uptime_seconds ${process.uptime().toFixed(3)}`);

    out.push('# HELP desk_sse_connections_active Open real-time SSE push streams on this pod.');
    out.push('# TYPE desk_sse_connections_active gauge');
    out.push(`desk_sse_connections_active{role="host"} ${activeSse.host}`);
    out.push(`desk_sse_connections_active{role="controller"} ${activeSse.controller}`);

    out.push('# HELP desk_http_requests_total HTTP requests processed by this pod.');
    out.push('# TYPE desk_http_requests_total counter');
    for (const [raw, count] of httpRequests) {
      out.push(`desk_http_requests_total${formatLabels(JSON.parse(raw))} ${count}`);
    }

    out.push('# HELP desk_http_request_duration_seconds HTTP request latency histogram.');
    out.push('# TYPE desk_http_request_duration_seconds histogram');
    for (const [raw, hist] of httpDurations) {
      const baseLabels = JSON.parse(raw);
      for (let i = 0; i < latencyBuckets.length; i++) {
        out.push(`desk_http_request_duration_seconds_bucket${formatLabels({ ...baseLabels, le: latencyBuckets[i] })} ${hist.counts[i]}`);
      }
      out.push(`desk_http_request_duration_seconds_bucket${formatLabels({ ...baseLabels, le: '+Inf' })} ${hist.count}`);
      out.push(`desk_http_request_duration_seconds_sum${formatLabels(baseLabels)} ${hist.sum.toFixed(6)}`);
      out.push(`desk_http_request_duration_seconds_count${formatLabels(baseLabels)} ${hist.count}`);
    }

    out.push('# HELP desk_network_policy_publishes_total Headscale policy publish operations by shard and outcome.');
    out.push('# TYPE desk_network_policy_publishes_total counter');
    for (const [raw, count] of policyPublishes) {
      out.push(`desk_network_policy_publishes_total${formatLabels(JSON.parse(raw))} ${count}`);
    }

    out.push(...await loadFleetLines());
    return `${out.join('\n')}\n`;
  }

  return { recordHttp, recordPolicyPublish, trackSse, render };
}
