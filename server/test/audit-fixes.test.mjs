// Regression tests for the control-server audit: export filters, session capabilities, clipboard rejection, realtime
// revocation notices, organization deletion, SSE lifecycle, sweeper serialisation, brute-force windows and deployment lock ordering.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { setTimeout as delay } from 'node:timers/promises';
import test from 'node:test';
import pg from 'pg';
import { createDeskServer } from '../src/app.mjs';
import { createClusterBus } from '../src/providers/redis.mjs';
import { toCsv } from '../src/services/billing.mjs';
import { sweepSessions } from '../src/services/sessions.mjs';
import { hash } from '../src/util.mjs';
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

test('assignment never grants permanent mesh access, including during a replacement consent request', async context => {
  let clock = Date.now();
  const network = fakeNetwork();
  let grants = [];
  network.publish = async (_, rows) => { grants = rows; };
  const { request, device, ctrl, hostCred } = await assignedSession(context, { network, now: () => clock });
  network.table.set(`tag:desk-host-${device.id}`, '100.64.0.20');
  network.table.set(`tag:desk-controller-${ctrl.id}`, '100.64.0.21');
  const local = async () => (await request('GET', '/v1/local-device', hostCred)).data;
  assert.deepEqual(grants, []);
  for (const reason of ['release', 'relay', 'timeout']) {
    const { lease, expires } = await startAssigned(request, device, ctrl);
    const path = `/v1/sessions/${lease}`;
    assert.equal(expires, clock + 45_000);
    assert.equal((await local()).activeSession.expires, expires);
    assert.equal((await request('GET', path, ctrl.key)).data.streamPath, null);
    assert.deepEqual(grants, [{ controller: ctrl.id, device: device.id }], 'allow first probe after acquire');
    clock += 1_000;
    const renewed = await request('PATCH', path, ctrl.key);
    assert.equal(renewed.data.expires, clock + 45_000);
    assert.equal((await local()).activeSession.expires, renewed.data.expires);
    assert.equal((await request('GET', path, ctrl.key)).data.expires, renewed.data.expires);
    if (reason === 'release') {
      assert.equal((await request('DELETE', path, ctrl.key)).status, 200);
    } else if (reason === 'relay') {
      assert.equal((await request('POST', path + '/stream', ctrl.key, { path: 'relay' })).data.code, 'DIRECT_REQUIRED');
    } else {
      await request('PATCH', '/v1/admin/organization', admin, { requireHostConsent: true });
      assert.equal(grants.length, 1);
      clock = renewed.data.expires;
      const pending = await startAssigned(request, device, ctrl);
      assert.equal(pending.state, 'pending');
      assert.equal((await local()).pendingSession.lease, pending.lease);
    }
    assert.equal((await local()).activeSession, null);
    assert.deepEqual(grants, [], reason);
  }
});

test('a committed password rotation remains usable if mesh withdrawal needs a retry', async context => {
  const network = fakeNetwork();
  let unavailable = false;
  network.publish = async () => {
    if (unavailable) throw new Error('mock policy service unavailable');
  };
  const { app, request, device, ctrl, hostCred, events } = await assignedSession(context, { network });
  network.table.set(`tag:desk-host-${device.id}`, '100.64.0.20');
  network.table.set(`tag:desk-controller-${ctrl.id}`, '100.64.0.21');
  const { code } = (await request('GET', '/v1/local-device', hostCred)).data;
  const rotate = password => request('POST', '/v1/connection-password', hostCred, { passwordHash: hash(password) });
  const connect = password => request('POST', '/v1/direct-session', ctrl.key, { code, passwordHash: hash(password) });
  assert.equal((await rotate('first-test-password')).status, 200);
  const first = await connect('first-test-password');
  assert.equal(first.status, 200);
  unavailable = true;
  const updated = await rotate('second-test-password');
  assert.equal(updated.status, 200);
  assert.deepEqual(updated.data, { ok: true, policySyncPending: true });
  assert.ok(events.some(e => e.channel === `lease:${first.data.lease}` && e.event.type === 'revoked'));
  assert.equal((await request('PATCH', `/v1/sessions/${first.data.lease}`, ctrl.key)).status, 409);
  assert.equal((await request('GET', '/v1/pairing', hostCred)).data.job, null);
  unavailable = false;
  await app.desk.publishPolicy();
  assert.equal((await connect('first-test-password')).status, 403);
  assert.equal((await connect('second-test-password')).status, 200);
});

test('an in-flight connection using the old password cannot outlive rotation while queued for quota', async context => {
  const network = fakeNetwork();
  const { app, request, device, ctrl, hostCred } = await assignedSession(context, { network });
  network.table.set(`tag:desk-host-${device.id}`, '100.64.0.20');
  network.table.set(`tag:desk-controller-${ctrl.id}`, '100.64.0.21');
  const { code } = (await request('GET', '/v1/local-device', hostCred)).data;
  const rotate = password => request('POST', '/v1/connection-password', hostCred, { passwordHash: hash(password) });
  await rotate('initial-test-password');
  const blocker = await app.desk.db.connect();
  let queued;
  try {
    await blocker.query('BEGIN');
    await blocker.query('SELECT id FROM organizations WHERE id = $1 FOR UPDATE', [app.desk.defaultOrgId]);
    queued = request('POST', '/v1/direct-session', ctrl.key, { code, passwordHash: hash('initial-test-password') });
    let waiting = false;
    for (let i = 0; i < 100 && !waiting; i++) {
      await delay(10);
      waiting = (await app.desk.db.query(`
        SELECT 1 FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'
      `)).rowCount > 0;
    }
    assert.ok(waiting, 'session queued for the organization lock after initial verification');
    assert.equal((await rotate('replacement-test-password')).status, 200);
  } finally {
    await blocker.query('ROLLBACK');
    blocker.release();
  }
  assert.equal((await queued).data.code, 'ACCESS_REVOKED');
  assert.equal((await request('GET', '/v1/local-device', hostCred)).data.activeSession, null);
  assert.equal((await request('GET', '/v1/pairing', hostCred)).data.job, null);
});

test('startup replaces legacy standing mesh grants before the first API request', async context => {
  const network = fakeNetwork();
  let grants = [{ controller: 'old-controller', device: 'old-host' }];
  network.publish = async (_, rows) => { grants = rows; };
  await startServer(context, { network });
  assert.deepEqual(grants, []);
});

test('a failed automatic PIN write does not leave an active lease or occupy the host', async context => {
  const network = fakeNetwork();
  const { app, request, device, ctrl, hostCred } = await assignedSession(context, { network });
  network.table.set(`tag:desk-host-${device.id}`, '100.64.0.20');
  network.table.set(`tag:desk-controller-${ctrl.id}`, '100.64.0.21');
  // Fail just this write on the throwaway database, after policy publication.
  await app.desk.db.query('ALTER TABLE pairing_jobs ADD CONSTRAINT fail_insert CHECK (false)');
  const failed = await request('POST', `/v1/devices/${device.id}/session`, ctrl.key);
  assert.ok(failed.status >= 500);
  assert.equal((await request('GET', '/v1/local-device', hostCred)).data.activeSession, null);
  assert.equal((await request('GET', '/v1/pairing', hostCred)).data.job, null);
  await app.desk.db.query('ALTER TABLE pairing_jobs DROP CONSTRAINT fail_insert');
  const retry = await startAssigned(request, device, ctrl);
  assert.equal((await request('GET', '/v1/pairing', hostCred)).data.job.lease, retry.lease);
});

test('approval commits cleanup if the assignment disappeared while consent was pending', async context => {
  const { app, request, device, ctrl, hostCred, events } = await assignedSession(context);
  await request('PATCH', '/v1/admin/organization', admin, { requireHostConsent: true });
  const { lease, state } = await startAssigned(request, device, ctrl);
  assert.equal(state, 'pending');
  await app.desk.db.query('DELETE FROM assignments WHERE controller_id = $1', [ctrl.id]);
  const approval = await request('POST', `/v1/host/sessions/${lease}/decision`, hostCred, { approve: true });
  assert.equal(approval.data.code, 'ACCESS_REVOKED');
  assert.equal((await request('GET', '/v1/local-device', hostCred)).data.pendingSession, null);
  assert.equal((await request('GET', `/v1/sessions/${lease}`, ctrl.key)).status, 409);
  assert.ok(events.some(e => e.channel === `lease:${lease}` && e.event.type === 'revoked'));
  assert.equal((await request('GET', '/v1/admin/sessions', admin)).data.sessions[0].endReason, 'access-revoked');
});

test('a failed policy withdrawal still signals both peers after either side disconnects', async context => {
  const network = fakeNetwork();
  let unavailable = false;
  network.publish = async () => {
    if (unavailable) throw new Error('mock policy service unavailable');
  };
  const { app, request, device, ctrl, hostCred, events } = await assignedSession(context, { network });
  network.table.set(`tag:desk-host-${device.id}`, '100.64.0.20');
  network.table.set(`tag:desk-controller-${ctrl.id}`, '100.64.0.21');
  await request('PATCH', '/v1/admin/organization', admin, { requireHostConsent: true });
  for (const by of ['host', 'controller', 'admin']) {
    const { lease } = await startAssigned(request, device, ctrl);
    const approval = await request('POST', `/v1/host/sessions/${lease}/decision`, hostCred, { approve: true });
    assert.equal(approval.data.state, 'active');
    events.length = 0;
    unavailable = true;
    const ended = by === 'host'
      ? await request('DELETE', `/v1/host/sessions/${lease}`, hostCred)
      : by === 'controller' ? await request('DELETE', `/v1/sessions/${lease}`, ctrl.key)
        : await request('PATCH', `/v1/admin/controllers/${ctrl.id}`, admin, { disabled: true });
    assert.equal(ended.data.code, 'NETWORK_SYNC_FAILED');
    assert.ok(events.some(e => e.channel === `host:${device.id}` && e.event.lease === lease), by);
    assert.ok(events.some(e => e.channel === `lease:${lease}`), by);
    assert.equal((await request('GET', '/v1/local-device', hostCred)).data.activeSession, null);
    assert.equal((await app.desk.db.query('SELECT 1 FROM pairing_jobs WHERE lease = $1', [lease])).rowCount, 0);
    unavailable = false;
    await app.desk.publishPolicy();
  }
});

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

test('legacy policies can still be switched off and remain unavailable in session capabilities', async context => {
  const { request, device, ctrl } = await assignedSession(context);
  await request('PATCH', '/v1/admin/organization', admin, { allowPrivacyScreen: false, allowRemoteLock: false });
  const session = await startAssigned(request, device, ctrl);
  assert.equal(session.capabilities.privacyScreen, false);
  assert.equal(session.capabilities.remoteLock, false);
  const polled = await request('GET', `/v1/sessions/${session.lease}`, ctrl.key);
  assert.deepEqual(polled.data.capabilities, session.capabilities);
});

test('clipboard rejects oversized requests before the normal JSON body parser', async context => {
  const { request, device, ctrl } = await assignedSession(context);
  const { lease } = await startAssigned(request, device, ctrl);
  const pushed = await request('POST', `/v1/sessions/${lease}/clipboard`, ctrl.key, { text: '中'.repeat(60_000) });
  assert.equal(pushed.status, 410);
  assert.equal(pushed.data.code, 'RELAY_DISABLED');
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

test('a disconnect between the initial SSE read and first frame is never lost', async context => {
  const { app, base, request, device, ctrl, hostCred } = await assignedSession(context);
  const { lease, expires } = await startAssigned(request, device, ctrl);
  const db = app.desk.db;
  const query = db.query.bind(db);
  let disconnected = false;
  db.query = async (...args) => {
    const result = await query(...args);
    if (!disconnected && args[0].includes('l.stream_tier AS quality')) {
      disconnected = true;
      await request('DELETE', `/v1/host/sessions/${lease}`, hostCred);
    }
    return result;
  };
  const response = await fetch(`${base}/v1/controller/events?lease=${lease}`, {
    headers: { authorization: `Bearer ${ctrl.key}` },
  });
  const { frames } = await readSse(response);
  assert.ok(disconnected);
  assert.equal(frames[0].data.expires, expires);
  assert.equal(frames.at(-1).event, 'ended');
  assert.equal(frames.at(-1).data.code, 'SESSION_DISCONNECTED');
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

test('a sweep waiting on a concurrent renewal never closes history for the surviving lease', async context => {
  let clock = 1_000_000;
  const { request, app, device, ctrl } = await assignedSession(context, { now: () => clock });
  const { lease } = await startAssigned(request, device, ctrl);
  const db = app.desk.db;
  const renewal = await db.connect();
  let sweep;
  try {
    await renewal.query('BEGIN');
    // The old expiry passes after the renewal took the lease lock but before it commits.
    await renewal.query('UPDATE leases SET expires = $1 WHERE id = $2', [clock + 75_000, lease]);
    clock += 46_000;
    sweep = sweepSessions(db, clock);
    let blocked = false;
    for (let i = 0; i < 100 && !blocked; i++) {
      await delay(10);
      blocked = (await db.query(`
        SELECT 1 FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'
      `)).rowCount > 0;
    }
    assert.ok(blocked, 'sweep reached the locked lease');
    await renewal.query('COMMIT');
  } finally {
    await renewal.query('ROLLBACK');
    renewal.release();
    await sweep;
  }
  assert.equal((await request('GET', `/v1/sessions/${lease}`, ctrl.key)).data.state, 'active');
  const history = await db.query('SELECT ended_at, end_reason FROM sessions_history WHERE id = $1', [lease]);
  assert.deepEqual(history.rows, [{ ended_at: null, end_reason: null }]);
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
  const bus = await createClusterBus({
    redisUrl: process.env.DESK_TEST_REDIS_URL ?? 'redis://127.0.0.1:6379',
    keyPrefix: `desk-test-${process.pid}`,
  });
  await bus.close();
  await bus.emit('host:x', { type: 'changed' });
});

test('tenant deletion can cascade to tickets while enrollment waits for the organization lock', async context => {
  const { request, app } = await startServer(context);
  const org = (await request('POST', '/v1/platform/organizations', admin, { name: 'Queue', slug: 'queue' })).data;
  const ticket = (await request('POST', '/v1/admin/deployments', org.token, { limit: 3 })).data;
  const invite = (await request('POST', '/v1/invitations', org.token)).data;
  // Reproduce the exact point at which DELETE /v1/platform/organizations/:id holds the
  // parent row, then let both registration paths queue. Neither may lock its child row.
  const client = await app.desk.db.connect();
  const work = [];
  try {
    await client.query('BEGIN');
    await client.query('SELECT id FROM organizations WHERE id = $1 FOR UPDATE', [org.id]);
    for (const [path, invitation] of [['deploy', ticket.invitation], ['enroll', invite.invitation]]) {
      work.push(request('POST', `/v1/${path}`, null, {
        invitation, id: randomUUID(), name: path, credential: randomUUID().replaceAll('-', ''),
      }));
    }
    let waiting = 0;
    for (let i = 0; i < 100 && waiting < work.length; i++) {
      await delay(20);
      const activity = await app.desk.db.query(`
        SELECT pid FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'
      `);
      waiting = activity.rowCount;
    }
    assert.equal(waiting, work.length);
    await client.query("SET LOCAL lock_timeout = '500ms'");
    await client.query('DELETE FROM organizations WHERE id = $1', [org.id]);
    await client.query('COMMIT');
  } finally {
    await client.query('ROLLBACK');
    client.release();
  }
  const responses = await Promise.all(work);
  assert.deepEqual(responses.map(r => r.data.code), ['DEPLOYMENT_INVALID', 'INVITATION_INVALID']);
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
