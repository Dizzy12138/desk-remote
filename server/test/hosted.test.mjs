import assert from 'node:assert/strict';
import test from 'node:test';
import { hash } from '../src/util.mjs';
import { admin, startServer } from './helpers.mjs';

function fakeNetwork() {
  const table = new Map();
  const removed = [];
  return {
    table, removed,
    server: 'https://mesh.example.org',
    async publish() {},
    async nodes() { return Array.from(table, ([tag, ip]) => ({ tags: [tag], ip })); },
    address(snapshot, tag) { return snapshot.find(node => node.tags.includes(tag))?.ip; },
    async enroll() { return { key: 'ticket', server: this.server }; },
    async removeNodes(tag) { removed.push(tag); table.delete(tag); },
  };
}

/** Enrolls a device with an invitation from `token` and makes it reachable. */
async function onlineDevice(request, network, token, credential, address, name = 'Mac') {
  const { data: { invitation } } = await request('POST', '/v1/invitations', token);
  const enrolled = await request('POST', '/v1/enroll', null, { invitation, credential, name });
  assert.equal(enrolled.status, 200);
  const { data: { tag } } = await request('GET', '/v1/network/host', credential);
  network.table.set(tag, address);
  assert.equal((await request('POST', '/v1/heartbeat', credential, { ready: true, address })).status, 200);
  const { data: { code } } = await request('GET', '/v1/local-device', credential);
  return { id: enrolled.data.id, code, credential };
}

async function onlineController(request, network, token, name, address) {
  const { data: { id, key } } = await request('POST', '/v1/admin/controllers', token, { name });
  const { data: { tag } } = await request('GET', '/v1/network/controller', key);
  network.table.set(tag, address);
  return { id, key };
}

async function createOrg(request, slug, extra = {}) {
  const created = await request('POST', '/v1/platform/organizations', admin, { name: slug.toUpperCase(), slug, ...extra });
  assert.equal(created.status, 200);
  return created.data;
}

test('organizations are isolated from each other', async context => {
  const network = fakeNetwork();
  const { request } = await startServer(context, { network });
  const acme = await createOrg(request, 'acme');
  const globex = await createOrg(request, 'globex');
  assert.equal((await request('POST', '/v1/platform/organizations', admin, { name: 'x', slug: 'acme' })).data.code,
    'ORGANIZATION_EXISTS');
  // Organization tokens cannot use platform routes.
  const forbidden = await request('GET', '/v1/platform/organizations', acme.token);
  assert.equal(forbidden.status, 403);
  assert.equal(forbidden.data.code, 'PLATFORM_ONLY');
  assert.equal((await request('GET', '/v1/admin/devices', 'z'.repeat(32))).data.code, 'ADMIN_UNAUTHORIZED');

  const device = await onlineDevice(request, network, acme.token, 'c'.repeat(32), '100.64.0.10');
  const controller = await onlineController(request, network, acme.token, 'Acme Control', '100.64.0.11');
  const foreign = await onlineController(request, network, globex.token, 'Globex Control', '100.64.0.12');

  assert.equal((await request('GET', '/v1/admin/devices', acme.token)).data.devices.length, 1);
  const globexView = (await request('GET', '/v1/admin/devices', globex.token)).data;
  assert.deepEqual(globexView.devices, []);
  assert.deepEqual(globexView.controllers.map(item => item.id), [foreign.id]);
  assert.equal((await request('GET', '/v1/admin/devices', admin)).data.devices.length, 0);

  // Another organization cannot touch, assign or delete the device or controller.
  const patch = await request('PATCH', `/v1/admin/devices/${device.id}`, globex.token, { disabled: true });
  assert.equal(patch.status, 404);
  assert.equal(patch.data.code, 'DEVICE_NOT_FOUND');
  assert.equal((await request('DELETE', `/v1/admin/devices/${device.id}`, globex.token)).status, 404);
  assert.equal((await request('PATCH', `/v1/admin/controllers/${controller.id}`, globex.token, { disabled: true })).status, 404);
  assert.equal((await request('DELETE', `/v1/admin/controllers/${controller.id}`, globex.token)).status, 404);
  assert.equal((await request('POST', `/v1/admin/devices/${device.id}/connection-password`, globex.token)).status, 403);
  assert.equal((await request('POST', `/v1/admin/devices/${device.id}/connection-password`, acme.token)).status, 403);
  const assign = await request('PATCH', `/v1/admin/controllers/${foreign.id}`, globex.token, { deviceIDs: [device.id] });
  assert.equal(assign.status, 400);
  assert.equal(assign.data.code, 'INVALID_REQUEST');
  assert.equal((await request('POST', `/v1/devices/${device.id}/session`, foreign.key)).status, 404);

  // Host sets its own local connection password (only SHA-256 hash is sent); long-term passwords never cross organizations.
  const password = 'MyCustomPassword88';
  const savedPwd = await request('POST', '/v1/connection-password', 'c'.repeat(32), { passwordHash: hash(password) });
  assert.equal(savedPwd.status, 200);
  const denied = await request('POST', '/v1/direct-session', foreign.key, { code: device.code, passwordHash: hash(password) });
  assert.equal(denied.status, 403);
  assert.equal(denied.data.code, 'BAD_CREDENTIALS');
  const same = await request('POST', '/v1/direct-session', controller.key, { code: device.code, passwordHash: hash(password) });
  assert.equal(same.status, 200);
  await request('DELETE', `/v1/sessions/${same.data.lease}`, controller.key);

  // Suspended organizations lose admin access.
  assert.equal((await request('PATCH', `/v1/platform/organizations/${globex.id}`, admin, { disabled: true })).status, 200);
  assert.equal((await request('GET', '/v1/admin/devices', globex.token)).status, 401);
  assert.equal((await request('PATCH', '/v1/platform/organizations/default', admin, { disabled: true })).status, 409);
  const listed = (await request('GET', '/v1/platform/organizations', admin)).data;
  assert.deepEqual(listed.map(org => org.slug).sort(), ['acme', 'default', 'globex']);
  assert.equal(listed.find(org => org.slug === 'acme').deviceCount, 1);
});

test('cross-organization assistance needs a one-time password and is audited on both sides', async context => {
  const network = fakeNetwork();
  const { request } = await startServer(context, { network });
  const acme = await createOrg(request, 'acme');
  const helper = await createOrg(request, 'helpdesk');
  const device = await onlineDevice(request, network, acme.token, 'c'.repeat(32), '100.64.0.20');
  const outsider = await onlineController(request, network, helper.token, 'Support', '100.64.0.21');

  const offer = (await request('POST', '/v1/assistance-password', device.credential)).data;
  const session = await request('POST', '/v1/direct-session', outsider.key, { code: offer.code, password: offer.password });
  assert.equal(session.status, 200);
  assert.equal(session.data.deviceID, device.id);
  assert.equal(session.data.state, 'pending');
  assert.equal(session.data.address, undefined);
  const hostView = (await request('GET', '/v1/local-device', device.credential)).data;
  assert.equal(hostView.pendingSession.lease, session.data.lease);
  assert.equal(hostView.pendingSession.controllerOrgName, 'HELPDESK');
  assert.equal(hostView.pendingSession.external, true);
  assert.equal((await request('POST', `/v1/host/sessions/${session.data.lease}/decision`, device.credential, { approve: true })).status, 200);
  const activated = await request('GET', `/v1/sessions/${session.data.lease}`, outsider.key);
  assert.equal(activated.status, 200);
  assert.equal(activated.data.state, 'active');
  assert.equal(activated.data.address, '100.64.0.20');
  await request('DELETE', `/v1/sessions/${session.data.lease}`, outsider.key);

  for (const token of [acme.token, helper.token]) {
    const { events } = (await request('GET', '/v1/admin/audit', token)).data;
    const event = events.find(item => item.action === 'session.external-assistance');
    assert.ok(event, 'external assistance is audited');
    assert.equal(event.targetID, device.id);
    assert.equal(event.detail.controllerOrgId, helper.id);
    const { sessions } = (await request('GET', '/v1/admin/sessions', token)).data;
    assert.equal(sessions.length, 1);
    assert.equal(sessions[0].method, 'external-assistance');
    assert.equal(sessions[0].external, true);
    assert.equal(sessions[0].endReason, 'released');
    assert.ok(sessions[0].endedAt);
  }

  // The organization can refuse outside assistance entirely.
  assert.equal((await request('PATCH', '/v1/admin/organization', acme.token, { allowExternalAssistance: false })).status, 200);
  assert.equal((await request('GET', '/v1/admin/organization', acme.token)).data.allowExternalAssistance, false);
  const next = (await request('POST', '/v1/assistance-password', device.credential)).data;
  const refused = await request('POST', '/v1/direct-session', outsider.key, { code: next.code, password: next.password });
  assert.equal(refused.status, 403);
  const { events } = (await request('GET', '/v1/admin/audit', acme.token)).data;
  assert.ok(events.some(item => item.action === 'session.denied' && item.targetID === device.id));
});

test('device deletion, device limits, audit trail and session history', async context => {
  const network = fakeNetwork();
  let now = 5_000_000;
  const { request } = await startServer(context, { network, now: () => now });
  const org = await createOrg(request, 'acme', { deviceLimit: 1 });
  const device = await onlineDevice(request, network, org.token, 'c'.repeat(32), '100.64.0.30');
  const { data: { invitation } } = await request('POST', '/v1/invitations', org.token);
  const over = await request('POST', '/v1/enroll', null, { invitation, credential: 'd'.repeat(32), name: 'Second' });
  assert.equal(over.status, 403);
  assert.equal(over.data.code, 'DEVICE_LIMIT_REACHED');

  const controller = await onlineController(request, network, org.token, 'Control', '100.64.0.31');
  await request('PATCH', `/v1/admin/controllers/${controller.id}`, org.token, { deviceIDs: [device.id] });
  const session = await request('POST', `/v1/devices/${device.id}/session`, controller.key);
  assert.equal(session.status, 200);
  now += 1_000;
  const removal = await request('DELETE', `/v1/admin/devices/${device.id}`, org.token);
  assert.equal(removal.status, 200);
  assert.deepEqual(network.removed, [`tag:desk-host-${device.id}`]);
  assert.equal((await request('POST', '/v1/heartbeat', device.credential, { ready: true })).status, 401);
  assert.deepEqual((await request('GET', '/v1/devices', controller.key)).data, []);
  assert.equal((await request('DELETE', `/v1/admin/devices/${device.id}`, org.token)).status, 404);

  const { sessions } = (await request('GET', '/v1/admin/sessions', org.token)).data;
  assert.equal(sessions.length, 1);
  assert.equal(sessions[0].method, 'assigned');
  assert.equal(sessions[0].deviceName, 'Mac');
  assert.equal(sessions[0].controllerName, 'Control');
  assert.equal(sessions[0].endReason, 'device-deleted');
  assert.equal(sessions[0].endedAt, now);

  const { events, next } = (await request('GET', '/v1/admin/audit?limit=2', org.token)).data;
  assert.equal(events.length, 2);
  assert.equal(events[0].action, 'device.delete');
  assert.equal(events[0].actorType, 'org-token');
  const older = (await request('GET', `/v1/admin/audit?before=${next}`, org.token)).data.events;
  assert.ok(older.some(item => item.action === 'device.enroll'));
  assert.ok(older.every(item => item.id < Number(next)));
  assert.ok(!older.some(item => events.some(seen => seen.id === item.id)));
  assert.equal((await request('GET', '/v1/admin/audit?limit=abc', org.token)).status, 400);

  // Deleting a controller ends its access as well.
  assert.equal((await request('DELETE', `/v1/admin/controllers/${controller.id}`, org.token)).status, 200);
  assert.equal((await request('GET', '/v1/devices', controller.key)).status, 401);
});

test('pending registration requests are capped per source address', async context => {
  const { request } = await startServer(context);
  for (let i = 0; i < 10; i++) {
    const key = `k${String(i).padStart(2, '0')}`.padEnd(32, 'x');
    assert.equal((await request('POST', '/v1/controller-request', key, { name: `Control ${i}` })).status, 200);
  }
  const capped = await request('POST', '/v1/controller-request', 'y'.repeat(32), { name: 'One too many' });
  assert.equal(capped.status, 429);
  assert.equal(capped.data.code, 'TOO_MANY_PENDING');
});

test('health, error shapes and OpenAPI document', async context => {
  const { request, base } = await startServer(context);
  assert.deepEqual((await request('GET', '/healthz')).data, { ok: true });
  assert.deepEqual((await request('GET', '/readyz')).data, { ok: true });
  const missing = await request('GET', '/v1/nothing');
  assert.equal(missing.status, 404);
  assert.equal(missing.data.code, 'NOT_FOUND');
  const malformed = await fetch(`${base}/v1/admin/deployments`, {
    method: 'POST', headers: { authorization: `Bearer ${admin}`, 'content-type': 'application/json' }, body: '{',
  });
  assert.equal(malformed.status, 400);
  assert.equal((await malformed.json()).code, 'INVALID_REQUEST');
  const invalid = await request('POST', '/v1/admin/deployments', admin, { limit: 0 });
  assert.deepEqual(invalid.data, { code: 'INVALID_REQUEST', message: '安装数量须为 1 到 1000' });
  const big = await request('POST', '/v1/admin/controllers', admin, { name: 'x'.repeat(70_000) });
  assert.equal(big.status, 413);
  const document = (await request('GET', '/openapi.json')).data;
  assert.equal(document.openapi.startsWith('3.'), true);
  for (const path of ['/v1/direct-session', '/v1/admin/audit', '/v1/platform/organizations']) {
    assert.ok(document.paths[path], `${path} documented`);
  }
});
