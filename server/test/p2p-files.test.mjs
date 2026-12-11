// Peer-to-peer file transfer bookkeeping and cross-replica spool forwarding.
import assert from 'node:assert/strict';
import { createHash, randomUUID } from 'node:crypto';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { createDeskServer } from '../src/app.mjs';
import { spoolForwarding } from '../src/services/spool-forward.mjs';
import { admin, startServer } from './helpers.mjs';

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

async function spoolDir(context) {
  const dir = await mkdtemp(join(tmpdir(), 'desk-p2p-'));
  context.after(() => rm(dir, { recursive: true, force: true }));
  return dir;
}

async function session(context, options = {}) {
  const network = fakeNetwork();
  const server = await startServer(context, { network, fileSpoolDir: await spoolDir(context), ...options });
  const { request, app } = server;
  const events = [];
  const emit = app.desk.bus.emit.bind(app.desk.bus);
  app.desk.bus.emit = async (channel, event) => { events.push({ channel, event }); return emit(channel, event); };
  const hostKey = 'p'.repeat(32);
  const { data: { invitation } } = await request('POST', '/v1/invitations', admin);
  const { data: device } = await request('POST', '/v1/enroll', null, { invitation, credential: hostKey, name: 'Host' });
  const beat = await request('POST', '/v1/heartbeat', hostKey, { ready: true, address: '100.64.0.30', p2pFilePort: 47900 });
  assert.equal(beat.status, 200, JSON.stringify(beat.data));
  const { data: ctrl } = await request('POST', '/v1/admin/controllers', admin, { name: 'Ctrl' });
  await request('PATCH', `/v1/admin/controllers/${ctrl.id}`, admin, { deviceIDs: [device.id] });
  network.table.set(`tag:desk-host-${device.id}`, '100.64.0.30');
  network.table.set(`tag:desk-controller-${ctrl.id}`, '100.64.0.31');
  const started = await request('POST', `/v1/devices/${device.id}/session`, ctrl.key);
  assert.equal(started.status, 200, JSON.stringify(started.data));
  return { ...server, events, hostKey, device, ctrl, started: started.data, lease: started.data.lease };
}

test('host advertises its P2P file port; session and host snapshot share a per-lease token', async context => {
  const { request, hostKey, ctrl, lease, started } = await session(context);
  assert.equal((await request('POST', '/v1/heartbeat', hostKey, { ready: true, p2pFilePort: 47901 })).status, 400);
  assert.deepEqual(Object.keys(started.p2p).sort(), ['address', 'port', 'token']);
  assert.equal(started.p2p.port, 47900);
  assert.equal(started.p2p.address, '100.64.0.30');
  assert.ok(started.p2p.token.length >= 32);

  const inspected = await request('GET', `/v1/sessions/${lease}`, ctrl.key);
  assert.deepEqual(inspected.data.p2p, started.p2p);
  const local = await request('GET', '/v1/local-device', hostKey);
  assert.equal(local.data.activeSession.transfer.token, started.p2p.token);
  assert.equal(local.data.activeSession.transfer.maxFileTransferMb, 50);

  await request('PATCH', '/v1/admin/organization', admin, { allowFileTransfer: false });
  assert.equal((await request('GET', `/v1/sessions/${lease}`, ctrl.key)).data.p2p, null);
  assert.equal((await request('GET', '/v1/local-device', hostKey)).data.activeSession.transfer, null);
});

test('P2P offers, deliveries and relay requests are audited and pushed', async context => {
  const { app, request, hostKey, ctrl, lease, device, events } = await session(context);
  const record = { fileId: randomUUID(), name: '报告.pdf', size: 1024, sha256: 'a'.repeat(64) };

  assert.equal((await request('POST', `/v1/sessions/${lease}/p2p-files`, ctrl.key, { ...record, stage: 'offered' })).status, 403);
  assert.equal((await request('POST', `/v1/sessions/${lease}/p2p-files`, hostKey, { ...record, stage: 'offered' })).status, 200);
  assert.ok(events.some(e => e.channel === `lease:${lease}` && e.event.type === 'file-offered' && e.event.fileId === record.fileId));

  assert.equal((await request('POST', `/v1/sessions/${lease}/p2p-files`, ctrl.key, { ...record, stage: 'delivered' })).status, 200);
  assert.equal((await request('POST', `/v1/sessions/${lease}/p2p-files`, hostKey,
    { ...record, fileId: randomUUID(), stage: 'delivered' })).status, 200);
  const { rows } = await app.desk.db.query(
    "SELECT detail FROM audit_events WHERE action = 'session.file-transfer' ORDER BY id");
  assert.deepEqual(rows.map(r => [r.detail.direction, r.detail.via]),
    [['host-to-controller', 'p2p'], ['controller-to-host', 'p2p']]);

  const tooBig = await request('POST', `/v1/sessions/${lease}/p2p-files`, hostKey,
    { ...record, size: 51 * 1024 * 1024, stage: 'offered' });
  assert.equal(tooBig.data.code, 'FILE_TOO_LARGE');

  assert.equal((await request('POST', `/v1/sessions/${lease}/p2p-files/${record.fileId}/relay`, hostKey)).status, 403);
  assert.equal((await request('POST', `/v1/sessions/${lease}/p2p-files/${record.fileId}/relay`, ctrl.key)).status, 200);
  assert.ok(events.some(e => e.channel === `host:${device.id}` && e.event.type === 'file-relay-requested'));
});

test('uploads and downloads are forwarded to the replica that holds the spool', async context => {
  const { app: first, base: firstBase, databaseUrl, request, ctrl, hostKey, lease } = await session(context);
  const second = await createDeskServer({
    databaseUrl, adminKey: admin, network: first.desk.network, sweepInterval: 3_600_000,
    fileSpoolDir: await spoolDir(context),
  });
  await second.listen({ port: 0, host: '127.0.0.1' });
  context.after(() => second.close().catch(() => {}));
  const secondBase = `http://127.0.0.1:${second.server.address().port}`;
  const key = 'k'.repeat(40);
  Object.assign(first.desk.spoolForwarding, spoolForwarding({ node: `127.0.0.1:${first.server.address().port}`, key }));
  Object.assign(second.desk.spoolForwarding, spoolForwarding({ node: `127.0.0.1:${second.server.address().port}`, key }));

  const payload = Buffer.alloc(200_000, 7);
  const sha256 = createHash('sha256').update(payload).digest('hex');
  const created = await request('POST', `/v1/sessions/${lease}/uploads`, ctrl.key, { name: 'big.bin', size: payload.length, sha256 });
  assert.equal(created.status, 200);
  const put = (base, offset, body) => fetch(`${base}/v1/sessions/${lease}/uploads/${created.data.id}`, {
    method: 'PUT',
    headers: { authorization: `Bearer ${ctrl.key}`, 'content-type': 'application/octet-stream', 'x-desk-offset': String(offset) },
    body,
  });
  // Chunks land on the other replica and are streamed to the one holding the partial file.
  const half = await put(secondBase, 0, payload.subarray(0, 100_000));
  assert.equal(half.status, 200, await half.clone().text());
  const status = await fetch(`${secondBase}/v1/sessions/${lease}/uploads/${created.data.id}`,
    { headers: { authorization: `Bearer ${ctrl.key}` } });
  assert.equal((await status.json()).offset, 100_000);
  const done = await (await put(secondBase, 100_000, payload.subarray(100_000))).json();
  assert.equal(done.complete, true, JSON.stringify(done));

  for (const base of [secondBase, firstBase]) {
    const ranged = await fetch(`${base}/v1/sessions/${lease}/files/${done.id}`,
      { headers: { authorization: `Bearer ${hostKey}`, range: 'bytes=199990-' } });
    assert.equal(ranged.status, 206);
    assert.deepEqual(Buffer.from(await ranged.arrayBuffer()), payload.subarray(199_990));
  }

  // A forged forwarding header is not trusted, and the owner being down yields a clean 503.
  const forged = await fetch(`${secondBase}/v1/sessions/${lease}/files/${done.id}`,
    { headers: { authorization: `Bearer ${hostKey}`, 'x-desk-spool-forward': 'nope' } });
  assert.equal(forged.status, 200);
  await forged.arrayBuffer();
  await first.desk.db.query("UPDATE session_files SET spool_node = '127.0.0.1:19' WHERE id = $1", [done.id]);
  const down = await fetch(`${secondBase}/v1/sessions/${lease}/files/${done.id}`, { headers: { authorization: `Bearer ${hostKey}` } });
  assert.equal(down.status, 503);
  assert.equal((await down.json()).code, 'SPOOL_NODE_UNAVAILABLE');
});
