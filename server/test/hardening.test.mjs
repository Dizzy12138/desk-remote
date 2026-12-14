// Regression tests for the security and correctness hardening pass.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import test from 'node:test';
import { hashPassword } from '../src/crypto.mjs';
import { admin, startServer } from './helpers.mjs';

const DEFAULT_ORG = 'default';

/** Enrolls `count` ready hosts into the default organization and assigns them all to one controller. */
async function hostsWithController(request, count) {
  const devices = [];
  for (let i = 0; i < count; i += 1) {
    const { data: { invitation } } = await request('POST', '/v1/invitations', admin);
    const credential = String.fromCharCode(97 + i).repeat(32);
    const { data: { id } } = await request('POST', '/v1/enroll', null, { invitation, credential, name: `Host ${i}` });
    await request('POST', '/v1/heartbeat', credential, { ready: true, address: `100.64.0.${10 + i}` });
    devices.push({ id, credential });
  }
  const { data: controller } = await request('POST', '/v1/admin/controllers', admin, { name: 'Operator' });
  const assigned = await request('PATCH', `/v1/admin/controllers/${controller.id}`, admin, {
    deviceIDs: devices.map(device => device.id),
  });
  assert.equal(assigned.status, 200);
  return { devices, controller };
}

test('concurrent session limit holds under parallel connects', async context => {
  const { app, request } = await startServer(context);
  const { devices, controller } = await hostsWithController(request, 4);
  await app.desk.db.query('UPDATE organizations SET concurrent_session_limit = 1 WHERE id = $1', [DEFAULT_ORG]);

  const results = await Promise.all(devices.map(device => request('POST', `/v1/devices/${device.id}/session`, controller.key)));
  const statuses = results.map(result => result.status).sort();
  assert.deepEqual(statuses, [200, 429, 429, 429]);
  for (const result of results.filter(r => r.status === 429)) assert.equal(result.data.code, 'SESSION_LIMIT_REACHED');
  const { rows: [{ count }] } = await app.desk.db.query('SELECT COUNT(*)::int AS count FROM leases');
  assert.equal(count, 1);
});

test('a lapsed lease with clipboard data is replaced cleanly', async context => {
  let now = 5_000_000;
  const { app, request } = await startServer(context, { now: () => now });
  const { devices: [device], controller } = await hostsWithController(request, 1);
  const path = `/v1/devices/${device.id}/session`;

  const first = await request('POST', path, controller.key);
  assert.equal(first.status, 200);
  await app.desk.db.query(`
    INSERT INTO session_clipboards (lease_id, direction, text_content, updated_at)
    VALUES ($1, 'controller-to-host', 'secret', $2)
  `, [first.data.lease, now]);

  now += 60_000; // past the 45 s lease, before any sweep runs
  await request('POST', '/v1/heartbeat', device.credential, { ready: true, address: '100.64.0.10' });
  const second = await request('POST', path, controller.key);
  assert.equal(second.status, 200, JSON.stringify(second.data));
  assert.notEqual(second.data.lease, first.data.lease);
  const { rows } = await app.desk.db.query('SELECT lease_id FROM session_clipboards');
  assert.deepEqual(rows, [], 'the old session clipboard must not survive into the new session');
  const { rows: history } = await app.desk.db.query('SELECT id, end_reason FROM sessions_history ORDER BY started_at');
  assert.equal(history.length, 2);
  assert.equal(history[0].end_reason, 'expired');
});

test('SMS code attempts are limited even though each guess fails', async context => {
  const sent = [];
  const sms = { enabled: true, mode: 'test', async send(message) { sent.push(message); } };
  const { request } = await startServer(context, { sms });

  assert.equal((await request('POST', '/v1/auth/sms/send', null, { phone: '13900001111', purpose: 'register' })).status, 200);
  const registered = await request('POST', '/v1/auth/direct/register', null, {
    account: '13900001111', password: 'Correct#Horse2026', smsCode: sent.at(-1).code,
  });
  assert.equal(registered.status, 200);

  assert.equal((await request('POST', '/v1/auth/sms/send', null, { phone: '13900001111', purpose: 'login' })).status, 200);
  const code = sent.at(-1).code;
  const wrong = code === '000000' ? '111111' : '000000';
  for (let i = 0; i < 5; i += 1) {
    const guess = await request('POST', '/v1/auth/direct/login', null, { account: '13900001111', smsCode: wrong });
    assert.equal(guess.status, 401);
  }
  const late = await request('POST', '/v1/auth/direct/login', null, { account: '13900001111', smsCode: code });
  assert.equal(late.status, 401, 'the real code must be burned after five wrong guesses');

  // Login codes are never sent to numbers without an account, and only to allowed regions.
  assert.equal((await request('POST', '/v1/auth/sms/send', null, { phone: '13900002222', purpose: 'login' })).status, 404);
  const foreign = await request('POST', '/v1/auth/sms/send', null, { phone: '+447700900123', purpose: 'register' });
  assert.equal(foreign.data.code, 'SMS_REGION_UNSUPPORTED');
});

test('members cannot mint host enrollment tickets through direct login', async context => {
  const { app, request } = await startServer(context);
  const timestamp = Date.now();
  await app.desk.db.query(`
    INSERT INTO users (id, org_id, email, name, role, password_hash, created_at)
    VALUES ($1, $2, 'member@example.com', 'Member', 'member', $3, $4)
  `, [randomUUID(), DEFAULT_ORG, await hashPassword('Member#Pass2026'), timestamp]);

  const denied = await request('POST', '/v1/auth/direct/login', null, {
    account: 'member@example.com', password: 'Member#Pass2026', bindHost: true,
  });
  assert.equal(denied.status, 403);
  assert.equal(denied.data.code, 'HOST_BIND_FORBIDDEN');
  const plain = await request('POST', '/v1/auth/direct/login', null, {
    account: 'member@example.com', password: 'Member#Pass2026',
  });
  assert.equal(plain.status, 200);
});

test('approval codes lock out after repeated misses', async context => {
  const { request } = await startServer(context);
  for (let i = 0; i < 10; i += 1) {
    const miss = await request('POST', '/v1/admin/controller-requests/inspect', admin, { code: `0000000${i}` });
    assert.equal(miss.status, 404);
  }
  const locked = await request('POST', '/v1/admin/controller-requests/inspect', admin, { code: '0000000A' });
  assert.equal(locked.status, 429);
  assert.equal(locked.data.code, 'TOO_MANY_ATTEMPTS');
});

test('sessions carry a negotiated 4K60 profile for direct paths and only an inert legacy relay placeholder', async context => {
  const { request } = await startServer(context);
  const { devices: [device], controller } = await hostsWithController(request, 1);
  const heartbeat = await request('POST', '/v1/heartbeat', device.credential, {
    ready: true, address: '100.64.0.10',
    displays: [{ index: 0, name: 'Studio Display', width: 3840, height: 2160, primary: true }],
    media: { encoders: ['h264', 'hevc'], maxFps: 60 },
  });
  assert.equal(heartbeat.status, 200);
  const rejected = await request('POST', '/v1/heartbeat', device.credential, { ready: true, media: { encoders: ['vp9'] } });
  assert.equal(rejected.status, 400);

  const session = await request('POST', `/v1/devices/${device.id}/session`, controller.key, { quality: 'auto' });
  assert.equal(session.status, 200);
  const { stream } = session.data;
  assert.deepEqual(stream.direct, { tier: '2160p60', width: 3840, height: 2160, fps: 60, codec: 'hevc', bitrateKbps: 50_000 });
  assert.equal(stream.directOnly, true);
  assert.deepEqual(stream.relay, { disabled: true, tier: 'disabled', width: 0, height: 0, fps: 0, codec: 'hevc', bitrateKbps: 0 });
  assert.deepEqual(stream.ladder.relay, []);
  assert.deepEqual(stream.ladder.direct.map(step => step.tier), ['2160p60', '1440p60', '1080p60', '1080p30']);
  const inspected = await request('GET', `/v1/sessions/${session.data.lease}`, controller.key);
  assert.equal(inspected.data.stream.direct.tier, '2160p60');
});
