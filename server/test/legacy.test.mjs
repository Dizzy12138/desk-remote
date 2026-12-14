import assert from 'node:assert/strict';
import test from 'node:test';
import { hash } from '../src/util.mjs';
import { admin, startServer } from './helpers.mjs';

const credential = 'c'.repeat(32);

test('identity recovery exposes an id only for the active controller of that dual-role deployment', async context => {
  const { request, app } = await startServer(context);
  const org = (await request('POST', '/v1/platform/organizations', admin, { name: 'Recovery', slug: 'recovery' })).data;
  const { invitation } = (await request('POST', '/v1/admin/deployments', org.token, { limit: 2, hostOnly: false })).data;
  const first = { id: '11111111-1111-4111-8111-111111111111', invitation, name: 'Mac', credential, controllerKey: 'm'.repeat(32) };
  const other = { id: '22222222-2222-4222-8222-222222222222', invitation, name: 'Other',
    credential: 'w'.repeat(32), controllerKey: 'o'.repeat(32) };
  const controller = key => request('GET', '/v1/controller-request', key);
  const host = () => request('GET', '/v1/device-request', first.credential);
  const denied = (response, status) => {
    assert.equal(response.status, status);
    assert.equal(response.data.id, undefined);
  };
  for (const item of [first, other]) {
    assert.equal((await request('POST', '/v1/deploy', null, item)).status, 200);
    assert.deepEqual((await controller(item.controllerKey)).data, { state: 'approved', id: item.id });
  }
  // Installations from before 003 have deployment_devices but no deployed flag.
  await app.desk.db.query('UPDATE devices SET deployed = FALSE WHERE id = $1', [first.id]);
  assert.deepEqual((await controller(first.controllerKey)).data, { state: 'approved', id: first.id });
  assert.deepEqual((await host()).data, { state: 'approved', id: first.id });
  denied(await controller(null), 401);
  denied(await controller('z'.repeat(32)), 410);
  denied(await controller(first.credential), 410);

  const bind = (key, deviceCredential) => request('POST', '/v1/network/controller/bind-host', key, { deviceCredential });
  const user = (await request('POST', '/v1/admin/users', org.token, { email: 'owner@example.org', name: 'Owner', role: 'member' })).data;
  const key = 'p'.repeat(32);
  const { code } = (await request('POST', '/v1/controller-request', key, { name: 'Personal' })).data;
  assert.equal((await request('POST', '/v1/admin/controller-requests/approve', org.token, { code, userID: user.id })).status, 200);
  assert.equal((await bind(key, first.credential)).status, 200);
  assert.deepEqual((await controller(key)).data, { state: 'approved' });
  assert.equal((await request('PATCH', '/v1/admin/users/' + user.id, org.token, { disabled: true })).status, 200);
  denied(await controller(key), 403);
  assert.equal((await bind(first.controllerKey, other.credential)).status, 200);
  assert.deepEqual((await controller(first.controllerKey)).data, { state: 'approved' });
  assert.equal((await bind(first.controllerKey, first.credential)).status, 200);
  assert.deepEqual((await controller(first.controllerKey)).data, { state: 'approved', id: first.id });

  const setDisabled = async (type, disabled) => {
    assert.equal((await request('PATCH', '/v1/admin/' + type + '/' + first.id, org.token, { disabled })).status, 200);
  };
  await setDisabled('controllers', true);
  denied(await controller(first.controllerKey), 403);
  await setDisabled('controllers', false);
  await setDisabled('devices', true);
  denied(await controller(first.controllerKey), 403);
  denied(await host(), 403);
  await setDisabled('devices', false);
  assert.equal((await request('PATCH', '/v1/platform/organizations/' + org.id, admin, { disabled: true })).status, 200);
  denied(await controller(first.controllerKey), 403);
  denied(await host(), 403);
});

test('registration without a routable address and isolation across controllers', async context => {
  let now = 1_000_000;
  const { base, request } = await startServer(context, { now: () => now });

  const page = await fetch(base + '/admin');
  assert.equal(page.status, 200);
  assert.match(await page.text(), /设备管理/);
  assert.match(page.headers.get('content-security-policy'), /img-src 'self'/);
  const mark = await fetch(base + '/admin/desk-remote-mark.png');
  assert.equal(mark.status, 200);
  assert.equal(mark.headers.get('content-type'), 'image/png');
  assert.deepEqual(new Uint8Array((await mark.arrayBuffer()).slice(0, 8)), new Uint8Array([137, 80, 78, 71, 13, 10, 26, 10]));
  assert.equal((await fetch(base + '/admin/app.js')).status, 200);
  assert.equal((await request('GET', '/v1/devices', admin)).status, 401);

  const clientKey = 'q'.repeat(32);
  const { data: { code } } = await request('POST', '/v1/controller-request', clientKey, { name: 'Control 1' });
  assert.match(code, /^[A-F0-9]{8}$/);
  assert.equal((await request('POST', '/v1/controller-request', clientKey, { name: 'Control 1' })).data.code, code);
  assert.equal((await request('GET', '/v1/controller-request', clientKey)).data.state, 'pending');
  assert.equal((await request('GET', '/v1/devices', clientKey)).status, 401);
  assert.equal((await request('POST', '/v1/admin/controller-requests/approve', clientKey, { code })).status, 401);
  const inspection = await request('POST', '/v1/admin/controller-requests/inspect', admin, { code });
  assert.deepEqual(inspection.data, { name: 'Control 1', approved: false });
  const approved = await request('POST', '/v1/admin/controller-requests/approve', admin, { code });
  assert.equal(approved.status, 200);
  assert.equal(approved.data.key, undefined);
  assert.equal((await request('POST', '/v1/admin/controller-requests/approve', admin, { code })).data.id, approved.data.id);
  assert.equal((await request('GET', '/v1/controller-request', clientKey)).data.state, 'approved');
  const first = { id: approved.data.id, key: clientKey };
  const { data: second } = await request('POST', '/v1/admin/controllers', admin, { name: 'Control 2' });
  assert.notEqual(first.key, second.key);
  const firstPath = `/v1/admin/controllers/${first.id}`;
  const secondPath = `/v1/admin/controllers/${second.id}`;
  assert.equal((await request('POST', '/v1/invitations', first.key)).status, 401);
  assert.equal((await request('GET', '/v1/admin/devices', first.key)).status, 401);

  const { data: { invitation } } = await request('POST', '/v1/invitations', admin);
  const enrollment = { invitation, credential, name: 'Studio Mac' };
  assert.equal((await request('POST', '/v1/enroll', null, { ...enrollment, address: '8.8.8.8' })).status, 400);
  const { data: { id } } = await request('POST', '/v1/enroll', null, enrollment);
  assert.ok(id);
  assert.deepEqual((await request('POST', '/v1/enroll', null, enrollment)).data, { id });
  assert.equal((await request('POST', '/v1/enroll', null, { ...enrollment, credential: 'd'.repeat(32) })).status, 403);
  const { data: snapshot } = await request('GET', '/v1/admin/devices', admin);
  assert.equal(snapshot.controllers.length, 2);
  assert.equal(snapshot.controllers.find(controller => controller.id === first.id).name, 'Control 1');
  assert.equal(snapshot.invitation.redeemed, 1);
  assert.equal(snapshot.devices[0].registeredAt, now);
  assert.equal(snapshot.devices[0].address, null);
  assert.deepEqual((await request('GET', '/v1/devices', first.key)).data, []);

  const path = `/v1/devices/${id}/session`;
  assert.equal((await request('PATCH', firstPath, admin, { deviceIDs: [id] })).status, 200);
  assert.equal((await request('POST', path, first.key)).status, 409);
  assert.equal((await request('POST', path, second.key)).status, 404);
  assert.equal((await request('POST', '/v1/heartbeat', first.key, { ready: true })).status, 401);
  assert.equal((await request('POST', '/v1/heartbeat', credential, { ready: true, address: null })).status, 200);
  assert.equal((await request('GET', '/v1/devices', first.key)).data[0].networkReady, false);
  assert.equal((await request('GET', '/v1/devices', first.key)).data[0].status, 'unavailable');
  const fault = { ready: false, address: '100.64.0.42', healthReason: 'capture-permission' };
  assert.equal((await request('POST', '/v1/heartbeat', credential, { ...fault, ready: true })).status, 400);
  assert.equal((await request('POST', '/v1/heartbeat', credential, { ...fault, healthReason: 'free text' })).status, 400);
  assert.equal((await request('POST', '/v1/heartbeat', credential, fault)).status, 200);
  const deviceStatus = (await request('GET', '/v1/devices', first.key)).data[0];
  assert.equal(deviceStatus.networkReady, true);
  assert.equal(deviceStatus.status, 'unavailable');
  assert.equal(deviceStatus.statusDetail, '被控端缺少录屏权限');
  assert.equal((await request('GET', '/v1/local-device', credential)).data.statusDetail, deviceStatus.statusDetail);
  assert.equal((await request('GET', '/v1/admin/devices', admin)).data.devices[0].statusDetail, deviceStatus.statusDetail);
  assert.deepEqual(await request('POST', path, first.key), { status: 409, data: { code: 'DEVICE_UNAVAILABLE', message: deviceStatus.statusDetail, reason: 'capture-permission' } });
  await request('POST', '/v1/heartbeat', credential, { ready: true, address: '100.64.0.42' });
  assert.equal((await request('GET', '/v1/devices', first.key)).data[0].statusDetail, '可接收连接');
  await request('PATCH', secondPath, admin, { deviceIDs: [id] });

  const [a, b] = await Promise.all([request('POST', path, first.key), request('POST', path, second.key)]);
  assert.deepEqual([a.status, b.status].sort(), [200, 409]);
  const winner = a.status === 200 ? first : second;
  const loser = a.status === 200 ? second : first;
  const { lease, address } = a.status === 200 ? a.data : b.data;
  assert.equal(address, '100.64.0.42');
  const session = `/v1/sessions/${lease}`;
  assert.equal((await request('PATCH', session, loser.key)).status, 409);
  await request('DELETE', session, loser.key);
  assert.equal((await request('GET', '/v1/devices', winner.key)).data[0].occupied, true);
  now += 44_000;
  assert.equal((await request('PATCH', session, winner.key)).status, 200);
  now += 44_000;
  assert.equal((await request('POST', path, loser.key)).status, 409);

  assert.equal((await request('PATCH', `/v1/admin/controllers/${winner.id}`, admin, { deviceIDs: [] })).status, 200);
  assert.equal((await request('PATCH', session, winner.key)).status, 409);
  await request('POST', '/v1/heartbeat', credential, { ready: true, address: '100.100.0.8' });
  const replacement = await request('POST', path, loser.key);
  assert.equal(replacement.data.address, '100.100.0.8');
  assert.equal((await request('PATCH', `/v1/admin/devices/${id}`, admin, { disabled: true })).status, 200);
  assert.equal((await request('PATCH', `/v1/sessions/${replacement.data.lease}`, loser.key)).status, 409);
  assert.equal((await request('POST', '/v1/heartbeat', credential, { ready: true })).status, 403);
  await request('PATCH', `/v1/admin/devices/${id}`, admin, { disabled: false });
  await request('POST', '/v1/heartbeat', credential, { ready: true, address: null });
  assert.equal((await request('POST', path, loser.key)).status, 409);
  now += 90_000;
  const { data: [device] } = await request('GET', '/v1/devices', loser.key);
  assert.equal(device.id, id);
  assert.equal(device.status, 'offline');
  assert.equal(device.statusDetail, '设备离线');
  assert.equal(device.address, undefined);
  await request('PATCH', `/v1/admin/controllers/${loser.id}`, admin, { disabled: true });
  assert.equal((await request('GET', '/v1/devices', loser.key)).status, 401);

  const expiredKey = 'e'.repeat(32);
  const pending = await request('POST', '/v1/controller-request', expiredKey, { name: 'Expire' });
  now += 600_000;
  assert.equal((await request('GET', '/v1/controller-request', expiredKey)).status, 410);
  assert.equal((await request('POST', '/v1/admin/controller-requests/approve', admin, { code: pending.data.code })).status, 404);
});

test('preauthorized controllers and managed pairing are scoped to assigned devices', async context => {
  const nodes = new Map();
  const issued = [];
  let policy;
  const network = {
    server: 'https://mesh.example.org',
    async publish(tags, assignments) { policy = { tags, assignments }; },
    async nodes() { return Array.from(nodes, ([tag, ip]) => ({ tags: [tag], ip })); },
    address(snapshot, tag) { return snapshot.find(node => node.tags.includes(tag))?.ip; },
    async enroll(tag) {
      issued.push(tag);
      return { key: 'test-network-ticket', server: this.server };
    },
  };

  const { base, request } = await startServer(context, { network });

  const controllerKey = 'b'.repeat(32);
  const { data: { invitation, id: controller } } = await request('POST', '/v1/admin/controller-invitations', admin, { name: 'Control' });
  const enrollment = { invitation };
  assert.deepEqual((await request('POST', '/v1/controller-enroll', controllerKey, enrollment)).data, { id: controller });
  assert.deepEqual((await request('POST', '/v1/controller-enroll', controllerKey, enrollment)).data, { id: controller });
  assert.equal((await request('POST', '/v1/controller-enroll', 'x'.repeat(32), enrollment)).status, 403);

  const { data: hostInvite } = await request('POST', '/v1/invitations', admin);
  const { data: { id: device } } = await request('POST', '/v1/enroll', null, {
    invitation: hostInvite.invitation, credential, name: 'Studio Mac',
  });
  const other = (await request('POST', '/v1/admin/controllers', admin, { name: 'Other' })).data;
  const controllerRoute = '/v1/network/controller';
  const hostRoute = '/v1/network/host';
  assert.equal((await request('POST', hostRoute, controllerKey)).status, 401);
  const { data: { tag: controllerTag } } = await request('GET', controllerRoute, controllerKey);
  const { data: { tag: hostTag } } = await request('GET', hostRoute, credential);
  await Promise.all([request('POST', hostRoute, credential), request('POST', hostRoute, credential)]);
  assert.deepEqual(issued, [hostTag]);
  assert.ok(policy.tags.includes(hostTag));
  const sessionRoute = `/v1/devices/${device}/session`;
  await request('PATCH', `/v1/admin/controllers/${controller}`, admin, { deviceIDs: [device] });
  assert.deepEqual(policy.assignments, []);
  await request('POST', '/v1/heartbeat', credential, { ready: true, address: '100.64.0.42' });
  nodes.set(hostTag, '100.64.0.42');
  assert.equal((await request('POST', sessionRoute, controllerKey)).status, 409);
  assert.equal((await request('POST', sessionRoute, other.key)).status, 404);
  nodes.set(controllerTag, '100.64.0.43');
  const { data: { lease, pin } } = await request('POST', sessionRoute, controllerKey);
  assert.deepEqual(policy.assignments.map(row => ({ ...row })), [{ controller, device }]);
  assert.match(pin, /^\d{4}$/);
  const { data: { job } } = await request('GET', '/v1/pairing', credential);
  assert.equal(job.pin, pin);
  assert.equal(job.source, '100.64.0.43');
  assert.equal((await request('GET', '/v1/pairing', controllerKey)).status, 401);
  const finish = `/v1/sessions/${lease}/pairing-complete`;
  assert.equal((await request('POST', finish, other.key)).status, 409);
  assert.equal((await request('POST', finish, controllerKey)).status, 200);
  assert.deepEqual((await request('GET', '/v1/pairing', credential)).data, { job: null });
  await request('PATCH', `/v1/admin/controllers/${controller}`, admin, { deviceIDs: [] });
  assert.deepEqual(policy.assignments, []);
});

test('one deployment registers two bidirectional Macs with one network identity per Mac', async context => {
  let time = 1_000_000;
  const nodes = [];
  let sources = [];
  const network = {
    server: 'https://mesh.example.org',
    async publish(tags, assignments, tagForController) {
      assert.equal(tags.length, new Set(tags).size);
      sources = assignments.map(({ controller }) => tagForController(controller));
    },
    async nodes() { return nodes; },
    address(snapshot, tag) { return snapshot.find(node => node.tags.includes(tag))?.ip; },
  };
  const { base, request } = await startServer(context, { network, now: () => time });

  const deploy = '/v1/admin/deployments';
  assert.equal((await request('POST', deploy, credential, { limit: 2 })).status, 401);
  const { data: { invitation } } = await request('POST', deploy, admin, { limit: 2, hostOnly: false });
  const first = {
    invitation, credential, controllerKey: 'd'.repeat(32),
    id: 'a'.repeat(8) + '-aaaa-4aaa-aaaa-aaaaaaaaaaaa', name: 'Mac 1',
  };
  const second = {
    invitation, credential: 'e'.repeat(32), controllerKey: 'f'.repeat(32),
    id: 'b'.repeat(8) + '-bbbb-4bbb-bbbb-bbbbbbbbbbbb', name: 'Mac 2',
  };
  assert.equal((await request('POST', '/v1/deploy', null, first)).status, 200);
  assert.equal((await request('POST', '/v1/deploy', null, second)).status, 200);
  assert.equal((await request('POST', '/v1/deploy', null, { ...first, controllerKey: 'x'.repeat(32) })).status, 409);
  assert.equal((await request('POST', '/v1/deploy', null, {
    ...first, id: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc', credential: 'x'.repeat(32), controllerKey: 'y'.repeat(32),
  })).status, 403);
  time += 86_400_001;
  assert.equal((await request('POST', '/v1/deploy', null, first)).status, 200);
  assert.deepEqual((await request('GET', '/v1/devices', first.controllerKey)).data, []);
  for (const [item, address] of [[first, '100.64.0.42'], [second, '100.64.0.43']]) {
    const host = await request('GET', '/v1/network/host', item.credential);
    const controller = await request('GET', '/v1/network/controller', item.controllerKey);
    assert.deepEqual(host.data, controller.data);
    nodes.push({ tags: [host.data.tag], ip: address });
    assert.equal((await request('POST', '/v1/heartbeat', item.credential, { ready: true, address })).status, 200);
  }
  await request('PATCH', `/v1/admin/controllers/${first.id}`, admin, { deviceIDs: [second.id] });
  await request('PATCH', `/v1/admin/controllers/${second.id}`, admin, { deviceIDs: [first.id] });
  assert.deepEqual(sources, []);
  const firstSession = await request('POST', `/v1/devices/${second.id}/session`, first.controllerKey);
  const secondSession = await request('POST', `/v1/devices/${first.id}/session`, second.controllerKey);
  assert.equal(firstSession.status, 200);
  assert.equal(secondSession.status, 200);
  assert.deepEqual(new Set(sources), new Set(nodes.flatMap(node => node.tags)));
  assert.equal((await request('GET', '/v1/pairing', second.credential)).data.job.source, '100.64.0.42');
  const code = (await request('GET', '/v1/local-device', second.credential)).data.code;
  const otherCode = (await request('GET', '/v1/local-device', first.credential)).data.code;
  assert.match(code, /^[1-9]\d{8}$/);
  assert.notEqual(code, otherCode);
  assert.equal((await request('GET', '/v1/local-device', second.controllerKey)).status, 401);
  const passwordRoute = `/v1/admin/devices/${second.id}/connection-password`;
  assert.equal((await request('POST', passwordRoute, first.controllerKey)).status, 401);
  assert.equal((await request('POST', passwordRoute, admin)).status, 403);
  const password = 'UserLocalPass1';
  const setInitial = await request('POST', '/v1/connection-password', second.credential, { passwordHash: hash(password) });
  assert.equal(setInitial.status, 200);
  await request('DELETE', `/v1/sessions/${firstSession.data.lease}`, first.controllerKey);
  await request('PATCH', `/v1/admin/controllers/${first.id}`, admin, { deviceIDs: [] });
  const direct = '/v1/direct-session';
  const invalid = await request('POST', direct, first.controllerKey, { code, password: 'invalidxxxxx' });
  assert.equal(invalid.status, 403);
  const next = await request('POST', direct, first.controllerKey, { code, passwordHash: hash(password) });
  assert.equal(next.status, 200);
  assert.equal(next.data.deviceID, second.id);
  assert.ok(sources.includes(nodes[0].tags[0]));
  assert.deepEqual((await request('GET', '/v1/devices', first.controllerKey)).data, []);
  const nextPassword = 'UserLocalPass2';
  const rotation = await request('POST', '/v1/connection-password', second.credential, { passwordHash: hash(nextPassword) });
  assert.equal(rotation.status, 200);
  assert.ok(!sources.includes(nodes[0].tags[0]));
  assert.equal((await request('PATCH', `/v1/sessions/${next.data.lease}`, first.controllerKey)).status, 409);
  for (let i = 0; i < 4; i++) {
    assert.equal((await request('POST', direct, first.controllerKey, { code, passwordHash: hash(password) })).status, 403);
  }
  assert.equal((await request('POST', direct, first.controllerKey, { code, passwordHash: hash(password) })).status, 429);
  time += 61_000;
  const reconnected = await request('POST', direct, first.controllerKey, { code, password: nextPassword });
  assert.equal(reconnected.status, 200);
  await request('DELETE', `/v1/sessions/${reconnected.data.lease}`, first.controllerKey);
  assert.ok(!sources.includes(nodes[0].tags[0]));

  const assistanceRoute = '/v1/assistance-password';
  assert.equal((await request('POST', assistanceRoute, second.controllerKey)).status, 401);
  const initial = (await request('POST', assistanceRoute, second.credential)).data;
  time = initial.expires;
  await request('POST', '/v1/heartbeat', second.credential, { ready: true, address: '100.64.0.43' });
  assert.equal((await request('POST', direct, first.controllerKey, initial)).status, 403);
  const { data: offer } = await request('POST', assistanceRoute, second.credential);
  assert.equal(offer.code, code);
  assert.equal(offer.expires, time + 600_000);
  const pair = await Promise.all([request('POST', direct, first.controllerKey, offer),
    request('POST', direct, first.controllerKey, offer)]);
  const winners = pair.filter(item => item.status === 200);
  assert.equal(winners.length, 1);
  await request('DELETE', `/v1/sessions/${winners[0].data.lease}`, first.controllerKey);
  assert.equal((await request('POST', direct, first.controllerKey, offer)).status, 403);
  const usual = await request('POST', direct, first.controllerKey, { code, passwordHash: hash(nextPassword) });
  assert.equal(usual.status, 200);
});
