// Privacy screen / remote lock controls, mobile pairing PIN, path reports and resumable uploads.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { parseRange } from '../src/routes/experience.mjs';
import { admin, startServer } from './helpers.mjs';

async function activeSession(context, options = {}) {
  const spoolDir = await mkdtemp(join(tmpdir(), 'desk-remote-'));
  context.after(() => rm(spoolDir, { recursive: true, force: true }));
  const events = [];
  const server = await startServer(context, { fileSpoolDir: spoolDir, ...options });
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

test('parseRange handles open, bounded, suffix and invalid ranges', () => {
  assert.equal(parseRange(undefined, 10), null);
  assert.deepEqual(parseRange('bytes=4-', 10), { start: 4, end: 9 });
  assert.deepEqual(parseRange('bytes=2-5', 10), { start: 2, end: 5 });
  assert.deepEqual(parseRange('bytes=-3', 10), { start: 7, end: 9 });
  assert.deepEqual(parseRange('bytes=2-99', 10), { start: 2, end: 9 });
  assert.equal(parseRange('bytes=10-', 10), 'invalid');
  assert.equal(parseRange('bytes=5-2', 10), 'invalid');
  assert.equal(parseRange('bytes=0-1,4-5', 10), null);
});

test('controller toggles privacy screen and lock; host sees controls; policy can forbid them', async context => {
  const { request, events, lease, hostCred, ctrl, device, session } = await activeSession(context);
  assert.equal(session.capabilities.privacyScreen, true);
  assert.equal(session.capabilities.remoteLock, true);

  const byHost = await request('PUT', `/v1/sessions/${lease}/controls`, hostCred, { privacyScreen: true });
  assert.equal(byHost.status, 403);

  const on = await request('PUT', `/v1/sessions/${lease}/controls`, ctrl.key, { privacyScreen: true, lockOnEnd: true });
  assert.equal(on.status, 200);
  assert.deepEqual(on.data.controls, { privacyScreen: true, blockInput: false, lockOnEnd: true });
  const pushed = events.find(e => e.event.type === 'controls-changed');
  assert.equal(pushed.channel, `host:${device.id}`);
  assert.equal(pushed.event.controls.privacyScreen, true);

  const local = await request('GET', '/v1/local-device', hostCred);
  assert.deepEqual(local.data.activeSession.controls, { privacyScreen: true, blockInput: false, lockOnEnd: true });

  const inspected = await request('GET', `/v1/sessions/${lease}`, ctrl.key);
  assert.equal(inspected.data.controls.lockOnEnd, true);

  const lock = await request('POST', `/v1/sessions/${lease}/lock`, ctrl.key);
  assert.equal(lock.status, 200);
  assert.ok(events.some(e => e.event.type === 'lock-requested' && e.channel === `host:${device.id}`));

  await request('PATCH', '/v1/admin/organization', admin, { allowPrivacyScreen: false, allowRemoteLock: false });
  const denied = await request('PUT', `/v1/sessions/${lease}/controls`, ctrl.key, { blockInput: true });
  assert.equal(denied.data.code, 'PRIVACY_SCREEN_DISABLED');
  const off = await request('PUT', `/v1/sessions/${lease}/controls`, ctrl.key, { privacyScreen: false });
  assert.equal(off.status, 200, 'turning protection off is always allowed');
  assert.equal((await request('POST', `/v1/sessions/${lease}/lock`, ctrl.key)).data.code, 'REMOTE_LOCK_DISABLED');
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

test('stream path report returns the profile for the path', async context => {
  const { app, request, lease, ctrl, hostCred } = await activeSession(context);
  await request('POST', '/v1/heartbeat', hostCred, {
    ready: true, address: '100.64.0.20',
    displays: [{ index: 0, name: 'Main', width: 3840, height: 2160, primary: true }],
    media: { encoders: ['hevc'], maxFps: 60 },
  });
  const direct = await request('POST', `/v1/sessions/${lease}/stream`, ctrl.key, { path: 'direct', tier: '2160p60' });
  assert.equal(direct.status, 200, JSON.stringify(direct.data));
  assert.equal(direct.data.profile.tier, '2160p60');
  const relay = await request('POST', `/v1/sessions/${lease}/stream`, ctrl.key, { path: 'relay', latencyMs: 80 });
  assert.ok(relay.data.profile.bitrateKbps <= 12000);
  const { rows } = await app.desk.db.query("SELECT detail FROM audit_events WHERE action = 'session.path-changed'");
  assert.equal(rows.length, 1);
  assert.equal(rows[0].detail.to, 'relay');
  const pending = await request('PUT', `/v1/sessions/${lease}/pairing-pin`, ctrl.key, { pin: '1234' });
  assert.equal(pending.data.code, 'PAIRING_NOT_PENDING');
});

test('resumable upload survives an interrupted chunk and verifies SHA-256; downloads honour Range', async context => {
  const { base, request, lease, ctrl, hostCred, events } = await activeSession(context);
  const payload = Buffer.alloc(300_000);
  for (let i = 0; i < payload.length; i += 1) payload[i] = (i * 31) % 251;
  const sha256 = createHash('sha256').update(payload).digest('hex');

  const created = await request('POST', `/v1/sessions/${lease}/uploads`, ctrl.key, { name: '../大文件.bin', size: payload.length, sha256 });
  assert.equal(created.status, 200, JSON.stringify(created.data));
  assert.equal(created.data.name, '大文件.bin');
  const url = `${base}/v1/sessions/${lease}/uploads/${created.data.id}`;
  const put = (offset, body, key = ctrl.key) => fetch(url, {
    method: 'PUT',
    headers: { authorization: `Bearer ${key}`, 'content-type': 'application/octet-stream', 'x-desk-offset': String(offset) },
    body,
  });

  const first = await put(0, payload.subarray(0, 100_000));
  assert.equal(first.status, 200);
  assert.equal((await first.json()).offset, 100_000);

  const wrongOffset = await put(50_000, payload.subarray(50_000, 60_000));
  assert.equal(wrongOffset.status, 409);
  assert.equal((await wrongOffset.json()).offset, 100_000);

  const otherParty = await put(100_000, payload.subarray(100_000, 110_000), hostCred);
  assert.equal(otherParty.status, 404, 'the other participant cannot write into this upload');

  const status = await request('GET', `/v1/sessions/${lease}/uploads/${created.data.id}`, ctrl.key);
  assert.equal(status.data.offset, 100_000);

  const overflow = await put(100_000, Buffer.concat([payload.subarray(100_000), Buffer.alloc(10)]));
  assert.equal(overflow.status, 413);

  const resumed = await request('GET', `/v1/sessions/${lease}/uploads/${created.data.id}`, ctrl.key);
  const done = await put(resumed.data.offset, payload.subarray(resumed.data.offset));
  const doneBody = await done.json();
  assert.equal(done.status, 200, JSON.stringify(doneBody));
  assert.equal(doneBody.complete, true);
  assert.equal(doneBody.sha256, sha256);
  assert.ok(events.some(e => e.event.type === 'file-transferred' && e.event.fileId === doneBody.id));

  const gone = await request('GET', `/v1/sessions/${lease}/uploads/${created.data.id}`, ctrl.key);
  assert.equal(gone.status, 404);

  const ranged = await fetch(`${base}/v1/sessions/${lease}/files/${doneBody.id}`, {
    headers: { authorization: `Bearer ${hostCred}`, range: 'bytes=299990-' },
  });
  assert.equal(ranged.status, 206);
  assert.equal(ranged.headers.get('content-range'), `bytes 299990-299999/${payload.length}`);
  assert.deepEqual(Buffer.from(await ranged.arrayBuffer()), payload.subarray(299_990));

  const full = await fetch(`${base}/v1/sessions/${lease}/files/${doneBody.id}`, { headers: { authorization: `Bearer ${hostCred}` } });
  assert.equal(createHash('sha256').update(Buffer.from(await full.arrayBuffer())).digest('hex'), sha256);

  const tooBig = await request('POST', `/v1/sessions/${lease}/uploads`, ctrl.key, { name: 'x', size: 60 * 1024 * 1024 * 1024, sha256 });
  assert.equal(tooBig.data.code, 'FILE_TOO_LARGE');

  const bad = await request('POST', `/v1/sessions/${lease}/uploads`, ctrl.key, { name: 'bad.bin', size: 4, sha256 });
  const badPut = await fetch(`${base}/v1/sessions/${lease}/uploads/${bad.data.id}`, {
    method: 'PUT',
    headers: { authorization: `Bearer ${ctrl.key}`, 'content-type': 'application/octet-stream', 'x-desk-offset': '0' },
    body: Buffer.from('nope'),
  });
  assert.equal((await badPut.json()).code, 'FILE_CHECKSUM_MISMATCH');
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
