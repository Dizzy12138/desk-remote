// Peer-to-peer file transfer signaling and direct-only policy enforcement.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import test from 'node:test';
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

async function session(context, options = {}) {
  const network = fakeNetwork();
  const server = await startServer(context, { network, ...options });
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
  assert.equal(started.capabilities.directOnly, true);
  assert.equal(started.capabilities.fileTransfer, true);
  assert.equal(started.capabilities.relayAllowed, false);
  assert.equal(started.capabilities.resumableUpload, false);
  assert.equal(started.p2p.port, 47900);
  assert.equal(started.p2p.address, '100.64.0.30');
  assert.ok(started.p2p.token.length >= 32);

  const inspected = await request('GET', `/v1/sessions/${lease}`, ctrl.key);
  assert.deepEqual(inspected.data.p2p, started.p2p);
  const local = await request('GET', '/v1/local-device', hostKey);
  assert.equal(local.data.activeSession.transfer.token, started.p2p.token);
  assert.equal(local.data.activeSession.controllerAddress, '100.64.0.31');
  assert.equal(local.data.activeSession.transfer.maxFileTransferMb, 50);

  await request('PATCH', '/v1/admin/organization', admin, { allowFileTransfer: false });
  assert.equal((await request('GET', `/v1/sessions/${lease}`, ctrl.key)).data.p2p, null);
  assert.equal((await request('GET', '/v1/local-device', hostKey)).data.activeSession.transfer, null);
});

test('P2P offers and deliveries are audited and pushed; a relay request cannot reach the host', async context => {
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

  for (const key of [hostKey, ctrl.key]) {
    const denied = await request('POST', `/v1/sessions/${lease}/p2p-files/${record.fileId}/relay`, key);
    assert.equal(denied.status, 410);
    assert.equal(denied.data.code, 'RELAY_DISABLED');
  }
  assert.ok(!events.some(e => e.channel === `host:${device.id}` && e.event.type === 'file-relay-requested'));
  await request('PATCH', '/v1/admin/organization', admin, { allowFileTransfer: false });
  const blocked = await request('POST', `/v1/sessions/${lease}/p2p-files`, hostKey, { ...record, stage: 'offered' });
  assert.equal(blocked.data.code, 'FILE_TRANSFER_DISABLED');
});

test('retired relay APIs reject both participants before body parsing, without file or clipboard writes', async context => {
  const { app, request, hostKey, ctrl, lease, events } = await session(context);
  const id = randomUUID();
  const paths = [
    ['GET', 'clipboard?after=1'], ['POST', 'clipboard'], ['GET', 'files'], ['POST', 'files'],
    ['GET', `files/${id}`], ['HEAD', `files/${id}`], ['POST', 'uploads'], ['HEAD', `uploads/${id}`],
    ['GET', `uploads/${id}`], ['PUT', `uploads/${id}`], ['DELETE', `uploads/${id}`],
    ['POST', `p2p-files/${id}/relay`],
  ];
  for (const key of [hostKey, ctrl.key]) {
    for (const [method, path] of paths) {
      const payload = ['POST', 'PUT'].includes(method) ? Buffer.from('not a valid JSON body') : undefined;
      const response = await app.inject({
        method, url: `/v1/sessions/${lease}/${path}`,
        headers: {
          authorization: `Bearer ${key}`, 'x-desk-spool-forward': 'legacy',
          'content-type': path === 'clipboard' ? 'application/json' : 'application/octet-stream',
        }, payload,
      });
      assert.equal(response.statusCode, 410, `${method} ${path}: ${response.body}`);
      if (method !== 'HEAD') assert.equal(response.json().code, 'RELAY_DISABLED');
    }
  }
  const org = await request('GET', '/v1/admin/organization', admin);
  assert.equal(org.data.allowClipboard, false);
  assert.equal((await request('PATCH', '/v1/admin/organization', admin, { allowClipboard: true })).status, 410);
  for (const table of ['session_files', 'session_uploads', 'session_clipboards']) {
    assert.equal((await app.desk.db.query(`SELECT 1 FROM ${table}`)).rowCount, 0);
  }
  assert.ok(!events.some(e => /^(clipboard-|file-)/.test(e.event.type)));
  assert.equal((await request('PATCH', `/v1/sessions/${lease}`, ctrl.key)).status, 200);
});
