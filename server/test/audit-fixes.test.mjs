// Regression tests for the control-server audit: export filters, session capabilities, clipboard size, realtime
// revocation notices, organization deletion, SSE lifecycle, sweeper serialisation, brute-force windows and spool errors.
import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import pg from 'pg';
import { createDeskServer } from '../src/app.mjs';
import { createClusterBus } from '../src/providers/redis.mjs';
import { toCsv } from '../src/services/billing.mjs';
import { sweepSessions } from '../src/services/sessions.mjs';
import { admin, startServer } from './helpers.mjs';

function fakeNetwork() {
  const table = new Map();
  return {
    table,
    server: 'https://mesh.example.org',
    async publish() {},
    async nodes() { return Array.from(table, ([tag, ip]) => ({ tags: [tag], ip })); },
    address(snapshot, tag) { return snapshot.find(node => node.tags.includes(tag))?.ip; },
    async enroll() { return { key: 'ticket', server: this.server }; },
    async removeNodes(tag) { table.delete(tag); },
  };
}

/** Records every realtime event the server emits. */
function recordEvents(app) {
  const events = [];
  const { bus } = app.desk;
  const emit = bus.emit.bind(bus);
  bus.emit = async (channel, event) => {
    events.push({ channel, event });
    return emit(channel, event);
  };
  return events;
}

/** A host enrolled in the default organization, reachable without managed networking, plus an assigned controller. */
async function assignedSession(context, options = {}) {
  const server = await startServer(context, options);
  const { request } = server;
  const events = recordEvents(server.app);
  const hostCred = 'h'.repeat(32);
  const { data: { invitation } } = await request('POST', '/v1/invitations', admin);
  const { data: device } = await request('POST', '/v1/enroll', null, { invitation, credential: hostCred, name: 'Host' });
  await request('POST', '/v1/heartbeat', hostCred, { ready: true, address: '100.64.0.20' });
  const { data: ctrl } = await request('POST', '/v1/admin/controllers', admin, { name: 'Ctrl' });
  await request('PATCH', `/v1/admin/controllers/${ctrl.id}`, admin, { deviceIDs: [device.id] });
  return { ...server, events, hostCred, device, ctrl };
}

async function startAssigned(request, device, ctrl) {
  const session = await request('POST', `/v1/devices/${device.id}/session`, ctrl.key);
  assert.equal(session.status, 200, JSON.stringify(session.data));
  return session.data;
}

/** Reads SSE frames from `response` until the server ends the stream or `timeoutMs` passes. */
async function readSse(response, timeoutMs = 3_000) {
  const reader = response.body.getReader();
  const decoder = new TextDecoder();
  let text = '';
  let ended = false;
  const timer = setTimeout(() => reader.cancel().catch(() => {}), timeoutMs);
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) { ended = text.length > 0; break; }
      text += decoder.decode(value, { stream: true });
    }
  } catch {
    // cancelled by the timer
  } finally {
    clearTimeout(timer);
  }
  const frames = text.split('\n\n').filter(Boolean).map(frame => {
    const event = /^event: (.*)$/m.exec(frame)?.[1];
    const data = /^data: (.*)$/m.exec(frame)?.[1];
    return { event, data: data ? JSON.parse(data) : null };
  }).filter(frame => frame.event);
  return { frames, ended };
}

test('session and audit exports honour from, to and limit query parameters', async context => {
  const { request } = await assignedSession(context);
  const all = await request('GET', '/v1/admin/audit/export?format=json', admin);
  assert.equal(all.status, 200);
  assert.ok(all.data.events.length >= 3);
  const limited = await request('GET', '/v1/admin/audit/export?format=json&limit=1', admin);
  assert.equal(limited.status, 200, JSON.stringify(limited.data));
  assert.equal(limited.data.events.length, 1);
  const future = await request('GET', `/v1/admin/audit/export?format=json&from=${Date.now() + 86_400_000}`, admin);
  assert.equal(future.status, 200);
  assert.equal(future.data.events.length, 0);
  const sessions = await request('GET', '/v1/admin/sessions/export?format=json&from=0&to=9999999999999&limit=10', admin);
  assert.equal(sessions.status, 200, JSON.stringify(sessions.data));
  assert.equal((await request('GET', '/v1/admin/audit/export?limit=0', admin)).status, 400);
  assert.equal((await request('GET', '/v1/admin/audit/export?limit=abc', admin)).status, 400);
});

test('session start reports privacy screen and remote lock capabilities from organization policy', async context => {
  const { request, device, ctrl } = await assignedSession(context);
  await request('PATCH', '/v1/admin/organization', admin, { allowPrivacyScreen: false, allowRemoteLock: false });
  const session = await startAssigned(request, device, ctrl);
  assert.equal(session.capabilities.privacyScreen, false);
  assert.equal(session.capabilities.remoteLock, false);
  const polled = await request('GET', `/v1/sessions/${session.lease}`, ctrl.key);
  assert.deepEqual(polled.data.capabilities, session.capabilities);
});

test('clipboard accepts large multi-byte text up to the advertised limit', async context => {
  const { request, device, ctrl, hostCred } = await assignedSession(context);
  const { lease } = await startAssigned(request, device, ctrl);
  const text = '中'.repeat(60_000); // ~180 KB of UTF-8, well under 262,144 characters
  const pushed = await request('POST', `/v1/sessions/${lease}/clipboard`, ctrl.key, { text });
  assert.equal(pushed.status, 200, JSON.stringify(pushed.data));
  const read = await request('GET', `/v1/sessions/${lease}/clipboard`, hostCred);
  assert.equal(read.data.text.length, 60_000);
  const tooLong = await request('POST', `/v1/sessions/${lease}/clipboard`, ctrl.key, { text: 'a'.repeat(262_145) });
  assert.equal(tooLong.status, 400);
});

test('revoking access in the console tells the host and the controller at once', async context => {
  const { request, events, device, ctrl } = await assignedSession(context);
  const first = await startAssigned(request, device, ctrl);
  assert.equal((await request('PATCH', `/v1/admin/controllers/${ctrl.id}`, admin, { deviceIDs: [] })).status, 200);
  assert.ok(events.some(e => e.channel === `host:${device.id}` && e.event.type === 'session-revoked' && e.event.lease === first.lease));
  assert.ok(events.some(e => e.channel === `lease:${first.lease}` && e.event.type === 'revoked'));
  const history = (await request('GET', '/v1/admin/sessions', admin)).data.sessions;
  assert.equal(history.find(row => row.id === first.lease).endReason, 'access-revoked');

  // Disabling the controller ends its sessions the same way.
  await request('PATCH', `/v1/admin/controllers/${ctrl.id}`, admin, { deviceIDs: [device.id] });
  const second = await startAssigned(request, device, ctrl);
  assert.equal((await request('PATCH', `/v1/admin/controllers/${ctrl.id}`, admin, { disabled: true })).status, 200);
  assert.ok(events.some(e => e.channel === `host:${device.id}` && e.event.type === 'session-revoked' && e.event.lease === second.lease));
  const ended = (await request('GET', '/v1/admin/sessions', admin)).data.sessions.find(row => row.id === second.lease);
  assert.equal(ended.endReason, 'controller-disabled');
});

test('suspending a person ends and announces the sessions of their controllers', async context => {
  const { request, events, device } = await assignedSession(context);
  const person = await request('POST', '/v1/admin/users', admin, { email: 'li@example.com', name: 'Li', role: 'member' });
  assert.equal(person.status, 200);
  const key = 'k'.repeat(40);
  const { data: { code } } = await request('POST', '/v1/controller-request', key, { name: 'Li laptop' });
  const approved = await request('POST', '/v1/admin/controller-requests/approve', admin, { code, userID: person.data.id });
  assert.equal(approved.status, 200);
  assert.equal((await request('POST', '/v1/admin/grants', admin, {
    subjectType: 'user', subjectID: person.data.id, targetType: 'device', targetID: device.id,
  })).status, 200);
  const session = await startAssigned(request, device, { key });
  assert.equal((await request('PATCH', `/v1/admin/users/${person.data.id}`, admin, { disabled: true })).status, 200);
  assert.ok(events.some(e => e.channel === `host:${device.id}` && e.event.type === 'session-revoked' && e.event.lease === session.lease));
  assert.ok(events.some(e => e.channel === `lease:${session.lease}` && e.event.type === 'revoked'));
});

test('deleting an organization closes cross-organization sessions it took part in', async context => {
  const network = fakeNetwork();
  const { request, app } = await startServer(context, { network });
  const events = recordEvents(app);
  const acme = (await request('POST', '/v1/platform/organizations', admin, { name: 'ACME', slug: 'acme' })).data;
  const helper = (await request('POST', '/v1/platform/organizations', admin, { name: 'HELP', slug: 'helpdesk' })).data;
  const credential = 'c'.repeat(32);
  const { data: { invitation } } = await request('POST', '/v1/invitations', acme.token);
  const device = (await request('POST', '/v1/enroll', null, { invitation, credential, name: 'Mac' })).data;
  network.table.set((await request('GET', '/v1/network/host', credential)).data.tag, '100.64.0.20');
  await request('POST', '/v1/heartbeat', credential, { ready: true, address: '100.64.0.20' });
  const outsider = (await request('POST', '/v1/admin/controllers', helper.token, { name: 'Support' })).data;
  network.table.set((await request('GET', '/v1/network/controller', outsider.key)).data.tag, '100.64.0.21');

  const offer = (await request('POST', '/v1/assistance-password', credential)).data;
  const session = await request('POST', '/v1/direct-session', outsider.key, { code: offer.code, password: offer.password });
  assert.equal(session.status, 200, JSON.stringify(session.data));
  await request('POST', `/v1/host/sessions/${session.data.lease}/decision`, credential, { approve: true });

  assert.equal((await request('DELETE', `/v1/platform/organizations/${helper.id}`, admin)).status, 200);
  const [row] = (await request('GET', '/v1/admin/sessions', acme.token)).data.sessions;
  assert.equal(row.id, session.data.lease);
  assert.ok(row.endedAt, 'the device organization keeps a closed history row');
  assert.equal(row.endReason, 'organization-deleted');
  assert.equal((await request('GET', '/v1/local-device', credential)).data.activeSession, null);
  assert.ok(events.some(e => e.channel === `host:${device.id}` && e.event.type === 'session-revoked'));
});

test('event streams end when the session or the device is gone', async context => {
  const { request, base, device, ctrl, hostCred } = await assignedSession(context);
  const { lease } = await startAssigned(request, device, ctrl);
  const controllerStream = await fetch(`${base}/v1/controller/events?lease=${lease}`, {
    headers: { authorization: `Bearer ${ctrl.key}` },
  });
  const controllerRead = readSse(controllerStream);
  await new Promise(resolve => setTimeout(resolve, 100));
  assert.equal((await request('DELETE', `/v1/host/sessions/${lease}`, hostCred)).status, 200);
  const controllerResult = await controllerRead;
  assert.ok(controllerResult.ended, 'controller stream is closed by the server');
  assert.equal(controllerResult.frames.at(-1).event, 'ended');
  assert.equal(controllerResult.frames.at(-1).data.code, 'SESSION_DISCONNECTED');

  const hostStream = await fetch(`${base}/v1/host/events`, { headers: { authorization: `Bearer ${hostCred}` } });
  const hostRead = readSse(hostStream);
  await new Promise(resolve => setTimeout(resolve, 100));
  assert.equal((await request('DELETE', `/v1/admin/devices/${device.id}`, admin)).status, 200);
  const hostResult = await hostRead;
  assert.ok(hostResult.ended, 'host stream is closed by the server');
  assert.equal(hostResult.frames.at(-1).event, 'ended');
});

test('open event streams are ended on shutdown', async context => {
  const { app, base, hostCred } = await assignedSession(context);
  const hostStream = await fetch(`${base}/v1/host/events`, { headers: { authorization: `Bearer ${hostCred}` } });
  const hostRead = readSse(hostStream, 5_000);
  await new Promise(resolve => setTimeout(resolve, 100));
  const started = Date.now();
  await app.close();
  assert.ok(Date.now() - started < 3_000, 'close does not wait for the client to hang up');
  assert.ok((await hostRead).ended);
});

test('only one sweeper runs at a time across instances', async context => {
  let clock = Date.now();
  const { request, app, device, ctrl, databaseUrl } = await assignedSession(context, { now: () => clock });
  const { lease } = await startAssigned(request, device, ctrl);
  clock += 10 * 60_000;
  const other = new pg.Client({ connectionString: databaseUrl });
  await other.connect();
  try {
    await other.query('BEGIN');
    await other.query('SELECT pg_advisory_xact_lock(7315203)');
    await sweepSessions(app.desk.db, clock);
    assert.ok((await app.desk.db.query('SELECT 1 FROM leases WHERE id = $1', [lease])).rowCount, 'skipped while locked');
    await other.query('COMMIT');
  } finally {
    await other.end();
  }
  await sweepSessions(app.desk.db, clock);
  assert.equal((await app.desk.db.query('SELECT 1 FROM leases WHERE id = $1', [lease])).rowCount, 0);
});

test('device-code password guessing is budgeted over fifteen minutes, not one', async context => {
  let clock = Date.UTC(2026, 11, 8, 4, 0, 0);
  const network = fakeNetwork();
  // Distinct client addresses keep the per-IP route rate limit (real clock) out of the way of the per-code budget.
  const { request } = await startServer(context, { network, now: () => clock, trustProxy: true });
  const from = index => ({ 'x-forwarded-for': `203.0.113.${index}` });
  const credential = 'c'.repeat(32);
  const { data: { invitation } } = await request('POST', '/v1/invitations', admin);
  await request('POST', '/v1/enroll', null, { invitation, credential, name: 'Mac' });
  const { data: { code } } = await request('GET', '/v1/local-device', credential);
  const controllers = [];
  for (let i = 0; i < 7; i++) controllers.push((await request('POST', '/v1/admin/controllers', admin, { name: `C${i}` })).data);
  let attempts = 0;
  for (const controller of controllers.slice(0, 6)) {
    for (let i = 0; i < 5; i++) {
      const denied = await request('POST', '/v1/direct-session', controller.key, { code, password: `wrong-${attempts}` },
        from(attempts++));
      assert.equal(denied.status, 403);
    }
  }
  clock += 2 * 60_000;
  const blocked = await request('POST', '/v1/direct-session', controllers[6].key, { code, password: 'another-guess' }, from(200));
  assert.equal(blocked.status, 429);
  clock += 15 * 60_000;
  const later = await request('POST', '/v1/direct-session', controllers[6].key, { code, password: 'another-guess' }, from(201));
  assert.equal(later.status, 403);
});

test('a realtime bus outage does not fail the request that changed the database', async () => {
  const bus = await createClusterBus({ redisUrl: 'redis://127.0.0.1:6379', keyPrefix: `desk-test-${process.pid}` });
  await bus.close();
  await bus.emit('host:x', { type: 'changed' });
});

test('a transferred file missing from this instance spool answers 404, not 500', async context => {
  const spoolDir = await mkdtemp(join(tmpdir(), 'desk-audit-'));
  context.after(() => rm(spoolDir, { recursive: true, force: true }));
  const { request, base, device, ctrl, hostCred } = await assignedSession(context, { fileSpoolDir: spoolDir });
  const { lease } = await startAssigned(request, device, ctrl);
  const uploaded = await fetch(`${base}/v1/sessions/${lease}/files`, {
    method: 'POST',
    headers: { authorization: `Bearer ${ctrl.key}`, 'content-type': 'application/octet-stream', 'x-desk-file-name': 'a.txt' },
    body: 'hello',
  });
  assert.equal(uploaded.status, 200);
  const file = await uploaded.json();
  await rm(join(spoolDir, lease), { recursive: true, force: true });
  const download = await request('GET', `/v1/sessions/${lease}/files/${file.id}`, hostCred);
  assert.equal(download.status, 404);
  assert.equal(download.data.code, 'FILE_NOT_FOUND');

  const created = await request('POST', `/v1/sessions/${lease}/uploads`, ctrl.key, { name: 'b.bin', size: 4, sha256: 'a'.repeat(64) });
  await rm(join(spoolDir, lease), { recursive: true, force: true });
  const chunk = await fetch(`${base}/v1/sessions/${lease}/uploads/${created.data.id}`, {
    method: 'PUT',
    headers: { authorization: `Bearer ${ctrl.key}`, 'content-type': 'application/octet-stream', 'x-desk-offset': '0' },
    body: 'abcd',
  });
  assert.equal(chunk.status, 409);
  assert.equal((await chunk.json()).code, 'UPLOAD_STORAGE_UNAVAILABLE');
});

test('signup refuses before storing anything when verification mail cannot be linked safely', async context => {
  const { request, app } = await startServer(context, { mailer: { mode: 'webhook', async send() {} } });
  const result = await request('POST', '/v1/public/signup', null, {
    organizationName: 'Acme', slug: 'acme-co', ownerName: 'Li', email: 'li@example.com', password: 'correct horse battery',
  });
  assert.equal(result.status, 503);
  assert.equal((await app.desk.db.query('SELECT 1 FROM signup_verifications')).rowCount, 0);
});

test('CSV export neutralises tab- and carriage-return-led formulas', () => {
  const csv = toCsv([{ header: 'v', key: 'v' }], [{ v: '\t=1+1' }, { v: '\r=1+1' }, { v: '-5' }]);
  assert.equal(csv, "v\r\n'\t=1+1\r\n\"'\r=1+1\"\r\n-5\r\n");
});

test('sweeper and foreign-key indexes exist', async context => {
  const { app } = await startServer(context);
  const { rows } = await app.desk.db.query(`
    SELECT indexname FROM pg_indexes WHERE indexname = ANY($1)
  `, [['web_sessions_expires_idx', 'web_sessions_last_seen_idx', 'controllers_host_device_idx', 'deployments_owner_user_idx']]);
  assert.equal(rows.length, 4);
});

test('a non-ASCII CSRF header is rejected as a CSRF failure, not a server error', async context => {
  const { request, base } = await startServer(context);
  const invited = await request('POST', '/v1/admin/users', admin, { email: 'wu@example.com', name: 'Wu', role: 'admin' });
  const setup = await fetch(`${base}/v1/auth/setup`, {
    method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ token: invited.data.setupToken, password: 'correct horse battery' }),
  });
  assert.equal(setup.status, 200);
  const login = await fetch(`${base}/v1/auth/login`, {
    method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ organization: 'default', email: 'wu@example.com', password: 'correct horse battery' }),
  });
  const cookie = login.headers.getSetCookie()[0].split(';')[0];
  const { csrf } = await login.json();
  const forged = `\u00e9${'a'.repeat(csrf.length - 1)}`;
  const changed = await fetch(`${base}/v1/admin/controllers`, {
    method: 'POST', headers: { cookie, 'x-desk-csrf': forged, 'content-type': 'application/json' },
    body: JSON.stringify({ name: 'X' }),
  });
  assert.equal(changed.status, 403);
  assert.equal((await changed.json()).code, 'CSRF_FAILED');
});

test('a burst of network enrollments cannot exhaust the connection pool', async context => {
  const network = fakeNetwork();
  const { request, databaseUrl } = await startServer(context, { network });
  const credentials = [];
  for (let i = 0; i < 3; i++) {
    const credential = String(i).repeat(32);
    const { data: { invitation } } = await request('POST', '/v1/invitations', admin);
    assert.equal((await request('POST', '/v1/enroll', null, { invitation, credential, name: `Host ${i}` })).status, 200);
    credentials.push(credential);
  }
  // A second instance on the same database with a deliberately tiny pool.
  const pool = new pg.Pool({ connectionString: databaseUrl, max: 2 });
  pool.on('error', () => {});
  const small = await createDeskServer({ pool, adminKey: admin, network, sweepInterval: 3_600_000 });
  const burst = Promise.all(credentials.map(credential => small.inject({
    method: 'POST', url: '/v1/network/host', headers: { authorization: `Bearer ${credential}` },
  })));
  const outcome = await Promise.race([burst, new Promise(resolve => setTimeout(() => resolve('hung'), 5_000))]);
  try {
    assert.notEqual(outcome, 'hung', 'enrollment requests deadlocked on the pool');
    for (const response of outcome) assert.equal(response.statusCode, 200, response.body);
  } finally {
    if (outcome !== 'hung') await small.close();
    // A deadlocked pool cannot be ended gracefully; dropping the test database terminates its connections.
    if (outcome !== 'hung') await pool.end();
  }
});

test('concurrent identical registration requests return one pending request', async context => {
  const { request } = await startServer(context);
  const id = '3f1c2a4b-5d6e-4f70-8a9b-0c1d2e3f4a5b';
  const devices = await Promise.all(Array.from({ length: 5 }, () =>
    request('POST', '/v1/device-request', 'd'.repeat(40), { id, name: 'Mac' })));
  for (const result of devices) assert.equal(result.status, 200, JSON.stringify(result.data));
  assert.equal(new Set(devices.map(result => result.data.code)).size, 1);
  const controllers = await Promise.all(Array.from({ length: 5 }, () =>
    request('POST', '/v1/controller-request', 'e'.repeat(40), { name: 'Laptop' })));
  for (const result of controllers) assert.equal(result.status, 200, JSON.stringify(result.data));
  assert.equal(new Set(controllers.map(result => result.data.code)).size, 1);
});
