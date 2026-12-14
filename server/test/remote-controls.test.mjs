// Privacy screen / remote lock controls, mobile pairing PIN, direct-only path reports and lease renewal.
import assert from 'node:assert/strict';
import test from 'node:test';
import { sweepSessions } from '../src/services/sessions.mjs';
import { admin, startServer } from './helpers.mjs';

async function activeSession(context, options = {}) {
  const events = [];
  const server = await startServer(context, options);
  const { bus } = server.app.desk;
  const emit = bus.emit.bind(bus);
  bus.emit = async (channel, event) => {
    events.push({ channel, event });
    return emit(channel, event);
  };
  const { request } = server;
  const hostCred = 'h'.repeat(32);
  const { data: { invitation } } = await request('POST', '/v1/invitations', admin);
  const { data: device } = await request('POST', '/v1/enroll', null, { invitation, credential: hostCred, name: 'Host' });
  await request('POST', '/v1/heartbeat', hostCred, { ready: true, address: '100.64.0.20' });
  const { data: ctrl } = await request('POST', '/v1/admin/controllers', admin, { name: 'Ctrl' });
  await request('PATCH', `/v1/admin/controllers/${ctrl.id}`, admin, { deviceIDs: [device.id] });
  options.network?.table.set(`tag:desk-host-${device.id}`, '100.64.0.20');
  options.network?.table.set(`tag:desk-controller-${ctrl.id}`, '100.64.0.21');
  const session = await request('POST', `/v1/devices/${device.id}/session`, ctrl.key);
  assert.equal(session.status, 200, JSON.stringify(session.data));
  return { ...server, events, hostCred, device, ctrl, session: session.data, lease: session.data.lease };
}

test('unsupported host controls cannot be enabled or announced, even with previous settings', async context => {
  const { app, request, events, lease, hostCred, ctrl, session } = await activeSession(context);
  const off = { privacyScreen: false, blockInput: false, lockOnEnd: false };
  for (const key of [...Object.keys(off), 'remoteLock']) assert.equal(session.capabilities[key], false);
  const org = (await request('GET', '/v1/admin/organization', admin)).data;
  for (const key of ['allowPrivacyScreen', 'allowRemoteLock']) {
    assert.equal(org[key], false);
    assert.equal((await request('PATCH', '/v1/admin/organization', admin, { [key]: true })).status, 403);
  }

  const byHost = await request('PUT', `/v1/sessions/${lease}/controls`, hostCred, { privacyScreen: true });
  assert.equal(byHost.data.code, 'SESSION_FORBIDDEN');
  for (const key of Object.keys(off)) {
    const denied = await request('PUT', `/v1/sessions/${lease}/controls`, ctrl.key, { [key]: true });
    assert.equal(denied.status, 403);
    assert.equal(denied.data.code, key === 'lockOnEnd' ? 'REMOTE_LOCK_DISABLED' : 'PRIVACY_SCREEN_DISABLED');
  }
  const lock = await request('POST', `/v1/sessions/${lease}/lock`, ctrl.key);
  assert.equal(lock.status, 403);
  assert.equal(lock.data.code, 'REMOTE_LOCK_DISABLED');
  assert.ok(!events.some(e => ['controls-changed', 'lock-requested'].includes(e.event.type)));

  // Host and controller both see safe values even if the lease was issued before the upgrade.
  await app.desk.db.query('UPDATE leases SET controls = $2::jsonb WHERE id = $1',
    [lease, JSON.stringify({ privacyScreen: true, blockInput: true, lockOnEnd: true })]);
  const local = await request('GET', '/v1/local-device', hostCred);
  assert.deepEqual(local.data.activeSession.controls, off);
  const inspected = await request('GET', `/v1/sessions/${lease}`, ctrl.key);
  assert.deepEqual(inspected.data.controls, off);
  assert.deepEqual(inspected.data.capabilities, session.capabilities);
  const reset = await request('PUT', `/v1/sessions/${lease}/controls`, ctrl.key, { privacyScreen: false });
  assert.equal(reset.status, 200);
  assert.deepEqual(reset.data.controls, off);
  assert.deepEqual(events.find(e => e.event.type === 'controls-changed').event.controls, off);
  const persisted = await app.desk.db.query('SELECT controls FROM leases WHERE id = $1', [lease]);
  assert.deepEqual(persisted.rows[0].controls, off);
});

function fakeNetwork() {
  const table = new Map();
  return {
    table,
    server: 'https://mesh.example.cn',
    async publish() {},
    async nodes() { return Array.from(table, ([tag, ip]) => ({ tags: [tag], ip, online: true, ipAddresses: [ip] })); },
    address(snapshot, tag) { return snapshot.find(node => node.tags.includes(tag))?.ip ?? null; },
    async enroll() { return { key: 'ticket', server: this.server }; },
    async removeNodes(tag) { table.delete(tag); },
  };
}

test('mobile pairing PIN replaces the server PIN for the host', async context => {
  const { app, request, lease, ctrl, events, device, session } = await activeSession(context, { network: fakeNetwork() });
  assert.match(session.pin, /^\d{4}$/);
  const bad = await request('PUT', `/v1/sessions/${lease}/pairing-pin`, ctrl.key, { pin: '12a4' });
  assert.equal(bad.status, 400);
  const ok = await request('PUT', `/v1/sessions/${lease}/pairing-pin`, ctrl.key, { pin: '4321' });
  assert.equal(ok.status, 200);
  const { rows: [job] } = await app.desk.db.query('SELECT pin FROM pairing_jobs WHERE lease = $1', [lease]);
  assert.equal(job.pin, '4321');
  assert.ok(events.some(e => e.event.type === 'pairing-pin' && e.channel === `host:${device.id}`));
  assert.equal((await request('GET', `/v1/sessions/${lease}`, ctrl.key)).data.pin, '4321');
});

test('renewals preserve pending pairing across sweeps without bringing a completed PIN back', async context => {
  let now = 1_000_000;
  const { app, request, lease, ctrl, hostCred, session } = await activeSession(context, {
    network: fakeNetwork(), now: () => now,
  });
  const path = `/v1/sessions/${lease}`;
  const pairing = async () => (await request('GET', '/v1/pairing', hostCred)).data.job;
  now += 30_000;
  assert.equal((await request('PATCH', path, ctrl.key)).status, 200);
  now += 20_000; // Slow first desktop pairing, past the initial lease.
  await sweepSessions(app.desk.db, now);
  assert.equal((await pairing())?.pin, session.pin);
  assert.equal((await request('PATCH', path, ctrl.key, { holdSeconds: 600 })).status, 200);
  now += 90_000; // The mobile controller switched to Moonlight and is now returning with a PIN.
  await sweepSessions(app.desk.db, now);
  assert.equal((await request('PUT', path + '/pairing-pin', ctrl.key, { pin: '4351' })).status, 200);
  assert.equal((await pairing())?.pin, '4351');
  assert.equal((await request('POST', path + '/pairing-complete', ctrl.key)).status, 200);
  assert.equal((await request('PATCH', path, ctrl.key)).status, 200);
  assert.equal(await pairing(), null);
  assert.equal((await request('PUT', path + '/pairing-pin', ctrl.key, { pin: '4351' })).status, 409);
});

test('repeated mobile holds do not keep a stale PIN alive past ten minutes', async context => {
  let now = 1_000_000;
  const { request, lease, ctrl, hostCred } = await activeSession(context, { network: fakeNetwork(), now: () => now });
  const path = `/v1/sessions/${lease}`;
  const renew = () => request('PATCH', path, ctrl.key, { holdSeconds: 600 });
  assert.equal((await renew()).status, 200);
  now += 590_000;
  assert.equal((await renew()).status, 200);
  assert.equal((await request('GET', '/v1/pairing', hostCred)).data.job.expires, 1_600_000);
  now += 10_000;
  assert.equal((await renew()).status, 200);
  assert.equal((await request('GET', '/v1/pairing', hostCred)).data.job, null);
  assert.equal((await request('PUT', path + '/pairing-pin', ctrl.key, { pin: '3210' })).status, 409);
});

test('direct/local stream reports receive a profile; relay revokes the lease and pairing job', async context => {
  const { app, request, lease, ctrl, hostCred, events } = await activeSession(context, { network: fakeNetwork() });
  await request('POST', '/v1/heartbeat', hostCred, {
    ready: true, address: '100.64.0.20',
    displays: [{ index: 0, name: 'Main', width: 3840, height: 2160, primary: true }],
    media: { encoders: ['hevc'], maxFps: 60 },
  });
  const direct = await request('POST', `/v1/sessions/${lease}/stream`, ctrl.key, { path: 'direct', tier: '2160p60' });
  assert.equal(direct.status, 200, JSON.stringify(direct.data));
  assert.equal(direct.data.profile.tier, '2160p60');
  const local = await request('POST', `/v1/sessions/${lease}/stream`, ctrl.key, { path: 'local' });
  assert.equal(local.status, 200);
  assert.deepEqual(local.data.profile, direct.data.profile);
  assert.equal(local.data.stream.directOnly, true);
  assert.equal((await app.desk.db.query('SELECT 1 FROM pairing_jobs WHERE lease = $1', [lease])).rowCount, 1);
  const relay = await request('POST', `/v1/sessions/${lease}/stream`, ctrl.key, { path: 'relay', latencyMs: 80 });
  assert.equal(relay.status, 409);
  assert.equal(relay.data.code, 'DIRECT_REQUIRED');
  assert.equal(relay.data.profile, undefined);
  assert.equal((await request('PATCH', `/v1/sessions/${lease}`, ctrl.key)).status, 409);
  assert.equal((await app.desk.db.query('SELECT 1 FROM pairing_jobs WHERE lease = $1', [lease])).rowCount, 0);
  const history = await app.desk.db.query('SELECT end_reason FROM sessions_history WHERE id = $1', [lease]);
  assert.equal(history.rows[0].end_reason, 'direct-required');
  const { rows } = await app.desk.db.query("SELECT detail FROM audit_events WHERE action = 'session.relay-blocked'");
  assert.deepEqual(rows.map(row => row.detail), [{ from: 'local', to: 'relay' }]);
  assert.ok(events.some(e => e.event.type === 'session-revoked' && e.event.lease === lease));
  assert.ok(events.some(e => e.event.type === 'revoked' && e.channel === `lease:${lease}`));
});

test('mobile controllers can hold a lease while suspended, bounded to 10 minutes', async context => {
  let now = 9_000_000;
  const { app, request, lease, ctrl } = await activeSession(context, { now: () => now });
  assert.equal((await request('PATCH', `/v1/sessions/${lease}`, ctrl.key, { holdSeconds: 900 })).status, 400);
  assert.equal((await request('PATCH', `/v1/sessions/${lease}`, ctrl.key, { holdSeconds: 300 })).status, 200);
  assert.equal((await request('PATCH', `/v1/sessions/${lease}`, ctrl.key)).status, 200, 'plain renew still works');
  const { rows: [row] } = await app.desk.db.query('SELECT expires FROM leases WHERE id = $1', [lease]);
  assert.equal(row.expires, now + 300_000, 'a plain renew does not shorten the hold');
  now += 240_000;
  assert.equal((await request('GET', `/v1/sessions/${lease}`, ctrl.key)).data.state, 'active');
  now += 120_000;
  assert.equal((await request('GET', `/v1/sessions/${lease}`, ctrl.key)).status, 409);
});

test('previously relayed sessions cannot renew or expose an old pairing PIN after an upgrade', async context => {
  const { app, request, lease, ctrl, hostCred } = await activeSession(context, { network: fakeNetwork() });
  await app.desk.db.query("UPDATE leases SET stream_path = 'relay' WHERE id = $1", [lease]);
  assert.equal((await request('PUT', `/v1/sessions/${lease}/pairing-pin`, ctrl.key, { pin: '9876' })).status, 409);
  assert.equal((await request('POST', `/v1/sessions/${lease}/pairing-complete`, ctrl.key)).status, 409);
  assert.equal((await request('GET', '/v1/local-device', hostCred)).data.activeSession, null);
  assert.equal((await request('PATCH', `/v1/sessions/${lease}`, ctrl.key, { holdSeconds: 600 })).status, 409);
  const inspected = await request('GET', `/v1/sessions/${lease}`, ctrl.key);
  assert.equal(inspected.data.code, 'DIRECT_REQUIRED');
  assert.equal((await app.desk.db.query('SELECT 1 FROM leases WHERE id = $1', [lease])).rowCount, 0);
  assert.equal((await app.desk.db.query('SELECT 1 FROM pairing_jobs WHERE lease = $1', [lease])).rowCount, 0);
});

test('reporting direct on an inherited relay lease cannot reactivate its pending PIN', async context => {
  const { app, request, lease, ctrl, hostCred } = await activeSession(context, { network: fakeNetwork() });
  await app.desk.db.query("UPDATE leases SET stream_path = 'relay' WHERE id = $1", [lease]);
  const result = await request('POST', `/v1/sessions/${lease}/stream`, ctrl.key, { path: 'direct' });
  assert.equal(result.status, 409);
  assert.equal(result.data.code, 'DIRECT_REQUIRED');
  assert.equal((await request('GET', '/v1/pairing', hostCred)).data.job, null);
  assert.equal((await request('PATCH', `/v1/sessions/${lease}`, ctrl.key)).status, 409);
});
