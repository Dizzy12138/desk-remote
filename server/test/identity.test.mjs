import assert from 'node:assert/strict';
import test from 'node:test';
import { totpCode, totpStep, verifyTotp, base32Encode } from '../src/crypto.mjs';
import { activate, admin, browser, startServer } from './helpers.mjs';

const password = 'correct horse battery';

async function createOrg(request, slug, extra = {}) {
  const created = await request('POST', '/v1/platform/organizations', admin, {
    name: slug.toUpperCase(), slug, owner: { email: `owner@${slug}.example`, name: 'Owner' }, ...extra,
  });
  assert.equal(created.status, 200, JSON.stringify(created.data));
  return created.data;
}

async function invite(owner, email, role, name = email.split('@')[0]) {
  const created = await owner.call('POST', '/v1/admin/users', { email, name, role });
  assert.equal(created.status, 200, JSON.stringify(created.data));
  return created.data;
}

function fakeNetwork() {
  const table = new Map();
  return {
    table, server: 'https://mesh.example.org',
    async publish() {},
    async nodes() { return Array.from(table, ([tag, ip]) => ({ tags: [tag], ip })); },
    address(snapshot, tag) { return snapshot.find(node => node.tags.includes(tag))?.ip; },
    async enroll() { return { key: 'ticket', server: this.server }; },
    async removeNodes(tag) { table.delete(tag); },
  };
}

test('TOTP matches RFC 6238 and rejects replays', () => {
  const secret = base32Encode(Buffer.from('12345678901234567890'));
  assert.equal(totpCode(secret, totpStep(59_000)), '287082');
  assert.equal(totpCode(secret, totpStep(1_111_111_109_000)), '081804');
  const code = totpCode(secret, totpStep(59_000));
  const step = verifyTotp(secret, code, 59_000);
  assert.equal(step, 1);
  assert.equal(verifyTotp(secret, code, 59_000, step), null);
  assert.equal(verifyTotp(secret, '12345', 59_000), null);
});

test('people sign in with roles, CSRF protection, lockout and owner safeguards', async context => {
  const { request, base } = await startServer(context);
  const org = await createOrg(request, 'acme');
  const setupInfo = await request('POST', '/v1/auth/setup/inspect', null, { token: org.owner.setupToken });
  assert.deepEqual(setupInfo.data, { email: 'owner@acme.example', name: 'Owner', organization: { name: 'ACME', slug: 'acme' } });
  const weak = await request('POST', '/v1/auth/setup', null, { token: org.owner.setupToken, password: 'short' });
  assert.equal(weak.data.code, 'WEAK_PASSWORD');
  const owner = await activate(base, 'acme', org.owner.setupToken, 'owner@acme.example');
  assert.equal((await request('POST', '/v1/auth/setup', null, { token: org.owner.setupToken, password })).status, 404);

  const session = await owner.refresh();
  assert.equal(session.data.user.role, 'owner');
  assert.equal(session.data.organization.slug, 'acme');
  assert.equal(session.data.method, 'password');

  // Cookie sessions must echo the CSRF token on state changes.
  const forged = await owner.call('POST', '/v1/invitations', undefined, { withCsrf: false });
  assert.equal(forged.status, 403);
  assert.equal(forged.data.code, 'CSRF_FAILED');
  assert.equal((await owner.call('POST', '/v1/invitations')).status, 200);
  assert.equal((await owner.call('GET', '/v1/admin/devices')).status, 200);

  const roles = {};
  for (const role of ['admin', 'operator', 'auditor', 'member']) {
    const created = await invite(owner, `${role}@acme.example`, role);
    roles[role] = { id: created.id, client: await activate(base, 'acme', created.setupToken, `${role}@acme.example`) };
  }
  assert.equal((await invite(owner, 'admin@acme.example', 'admin').catch(error => error)).message.includes('USER_EXISTS'), true);

  const expectations = [
    ['GET', '/v1/admin/devices', undefined, { admin: 200, operator: 200, auditor: 200, member: 401 }],
    ['GET', '/v1/admin/audit', undefined, { admin: 200, operator: 200, auditor: 200, member: 401 }],
    ['POST', '/v1/invitations', undefined, { admin: 200, operator: 200, auditor: 403, member: 401 }],
    ['POST', '/v1/admin/users', { email: 'x@acme.example', name: 'X', role: 'member' }, { operator: 403, auditor: 403, member: 401 }],
    ['PATCH', '/v1/admin/organization', { name: 'Acme Inc' }, { admin: 200, operator: 403, auditor: 403, member: 401 }],
    ['PUT', '/v1/admin/sso', { issuer: 'https://idp.example', clientId: 'x' }, { admin: 403, operator: 403 }],
    ['POST', '/v1/admin/users', { email: 'boss@acme.example', name: 'Boss', role: 'owner' }, { admin: 403 }],
  ];
  for (const [method, path, body, statuses] of expectations) {
    for (const [role, status] of Object.entries(statuses)) {
      const result = await roles[role].client.call(method, path, body);
      assert.equal(result.status, status, `${role} ${method} ${path}: ${JSON.stringify(result.data)}`);
    }
  }
  assert.equal((await roles.auditor.client.call('POST', '/v1/invitations')).data.code, 'FORBIDDEN');

  // Owner safeguards.
  const self = await owner.call('PATCH', `/v1/admin/users/${org.owner.id}`, { role: 'admin' });
  assert.equal(self.data.code, 'SELF_CHANGE');
  const lastOwner = await request('PATCH', `/v1/admin/users/${org.owner.id}`, org.token, { role: 'admin' });
  assert.equal(lastOwner.data.code, 'LAST_OWNER');
  const adminOnOwner = await roles.admin.client.call('PATCH', `/v1/admin/users/${org.owner.id}`, { disabled: true });
  assert.equal(adminOnOwner.data.code, 'FORBIDDEN');

  // Suspension ends the person's sessions immediately; role changes force a new sign-in.
  assert.equal((await owner.call('PATCH', `/v1/admin/users/${roles.auditor.id}`, { disabled: true })).status, 200);
  assert.equal((await roles.auditor.client.call('GET', '/v1/admin/devices')).status, 401);
  assert.equal((await browser(base).login('acme', 'auditor@acme.example', password)).data.code, 'BAD_LOGIN');
  assert.equal((await owner.call('PATCH', `/v1/admin/users/${roles.operator.id}`, { role: 'auditor' })).status, 200);
  assert.equal((await roles.operator.client.call('GET', '/v1/auth/session')).status, 401);

  // Users of one organization are invisible to another.
  const other = await createOrg(request, 'globex');
  const globexOwner = await activate(base, 'globex', other.owner.setupToken, 'owner@globex.example');
  assert.deepEqual((await globexOwner.call('GET', '/v1/admin/users')).data.map(user => user.email), ['owner@globex.example']);
  assert.equal((await globexOwner.call('PATCH', `/v1/admin/users/${roles.member.id}`, { disabled: true })).status, 404);
  assert.equal((await globexOwner.call('DELETE', `/v1/admin/users/${roles.member.id}`)).status, 404);
  assert.equal((await browser(base).login('globex', 'member@acme.example', password)).data.code, 'BAD_LOGIN');

  // Ten failures lock the account for 15 minutes, even with the right password.
  const attacker = browser(base);
  for (let i = 0; i < 10; i++) assert.equal((await attacker.login('acme', 'member@acme.example', 'wrong password!')).status, 401);
  assert.equal((await attacker.login('acme', 'member@acme.example', password)).status, 423);
  const reset = await owner.call('POST', `/v1/admin/users/${roles.member.id}/reset`, {});
  assert.equal(reset.status, 200);
  await activate(base, 'acme', reset.data.setupToken, 'member@acme.example', 'another good password');

  const { events } = (await owner.call('GET', '/v1/admin/audit?limit=500')).data;
  assert.ok(events.some(event => event.action === 'auth.login-failed'));
  assert.ok(events.some(event => event.action === 'user.create' && event.actorType === 'user' && event.actorID === org.owner.id));

  assert.equal((await owner.call('POST', '/v1/auth/logout')).status, 200);
  assert.equal(owner.cookie, '');
  assert.equal((await owner.call('GET', '/v1/admin/devices')).status, 401);
});

test('organizations can require two-factor authentication', async context => {
  let now = 1_800_000_000_000;
  const { request, base } = await startServer(context, { now: () => now });
  const org = await createOrg(request, 'acme');
  const owner = await activate(base, 'acme', org.owner.setupToken, 'owner@acme.example');
  assert.equal((await owner.call('PATCH', '/v1/admin/organization', { requireTotp: true })).status, 200);
  const member = await invite(owner, 'ops@acme.example', 'operator');
  const ops = await activate(base, 'acme', member.setupToken, 'ops@acme.example');

  const session = (await ops.refresh()).data;
  assert.equal(session.restricted, true);
  const blocked = await ops.call('GET', '/v1/admin/devices');
  assert.equal(blocked.status, 403);
  assert.equal(blocked.data.code, 'TOTP_ENROLLMENT_REQUIRED');

  const setup = (await ops.call('POST', '/v1/auth/totp/setup')).data;
  assert.match(setup.uri, /^otpauth:\/\/totp\//);
  assert.match(setup.qr, /^data:image\/svg\+xml;base64,/);
  assert.equal((await ops.call('POST', '/v1/auth/totp/enable', { code: '000000' })).data.code, 'BAD_TOTP');
  const code = totpCode(setup.secret, totpStep(now));
  assert.equal((await ops.call('POST', '/v1/auth/totp/enable', { code })).status, 200);
  assert.equal((await ops.call('GET', '/v1/admin/devices')).status, 200);
  assert.equal((await ops.call('POST', '/v1/auth/totp/disable', { code: totpCode(setup.secret, totpStep(now) + 1) })).data.code,
    'TOTP_REQUIRED_BY_ORGANIZATION');

  const fresh = browser(base);
  assert.equal((await fresh.login('acme', 'ops@acme.example', password)).data.code, 'TOTP_REQUIRED');
  // The enrollment code was already used for this time step.
  assert.equal((await fresh.login('acme', 'ops@acme.example', password, code)).data.code, 'BAD_TOTP');
  now += 30_000;
  const signedIn = await fresh.login('acme', 'ops@acme.example', password, totpCode(setup.secret, totpStep(now)));
  assert.equal(signedIn.status, 200);
  assert.equal(signedIn.data.restricted, false);

  // Sessions expire after 30 idle minutes.
  now += 31 * 60_000;
  assert.equal((await fresh.call('GET', '/v1/admin/devices')).data.code, 'SESSION_EXPIRED');
});

test('controllers belong to people and follow user and device group grants', async context => {
  const network = fakeNetwork();
  const { request, base } = await startServer(context, { network });
  const org = await createOrg(request, 'acme');
  const owner = await activate(base, 'acme', org.owner.setupToken, 'owner@acme.example');
  const staff = await invite(owner, 'li@acme.example', 'member', 'Li');
  const li = await activate(base, 'acme', staff.setupToken, 'li@acme.example');

  // Li's controller app requests registration; Li approves it on the web as their own.
  const controllerKey = 'k'.repeat(32);
  const { data: { code } } = await request('POST', '/v1/controller-request', controllerKey, { name: 'Li 的 MacBook' });
  assert.deepEqual((await li.call('POST', '/v1/me/controller-requests/inspect', { code })).data, { name: 'Li 的 MacBook', approved: false });
  const approved = await li.call('POST', '/v1/me/controller-requests/approve', { code });
  assert.equal(approved.status, 200);
  assert.equal((await request('GET', '/v1/controller-request', controllerKey)).data.state, 'approved');
  assert.deepEqual((await li.call('GET', '/v1/me/controllers')).data.map(item => item.id), [approved.data.id]);
  const overview = (await owner.call('GET', '/v1/admin/devices')).data;
  assert.equal(overview.controllers.find(item => item.id === approved.data.id).userName, 'Li');
  const { data: { tag: controllerTag } } = await request('GET', '/v1/network/controller', controllerKey);
  network.table.set(controllerTag, '100.64.0.9');

  // A device in the organization.
  const credential = 'c'.repeat(32);
  const { data: { invitation } } = await owner.call('POST', '/v1/invitations');
  const { data: { id: device } } = await request('POST', '/v1/enroll', null, { invitation, credential, name: 'Studio' });
  const { data: { tag: hostTag } } = await request('GET', '/v1/network/host', credential);
  network.table.set(hostTag, '100.64.0.8');
  await request('POST', '/v1/heartbeat', credential, { ready: true, address: '100.64.0.8' });
  assert.deepEqual((await request('GET', '/v1/devices', controllerKey)).data, []);

  // Grant: user group "Design" → device group "Studio Macs".
  const devices = await owner.call('POST', '/v1/admin/device-groups', { name: 'Studio Macs', deviceIDs: [device] });
  const design = await owner.call('POST', '/v1/admin/user-groups', { name: 'Design', userIDs: [staff.id] });
  assert.equal((await owner.call('POST', '/v1/admin/user-groups', { name: 'Design' })).data.code, 'GROUP_EXISTS');
  const grant = await owner.call('POST', '/v1/admin/grants', {
    subjectType: 'user_group', subjectID: design.data.id, targetType: 'device_group', targetID: devices.data.id,
  });
  assert.equal(grant.status, 200);
  assert.equal((await owner.call('POST', '/v1/admin/grants', {
    subjectType: 'user_group', subjectID: design.data.id, targetType: 'device_group', targetID: devices.data.id,
  })).data.code, 'GRANT_EXISTS');
  const grants = (await owner.call('GET', '/v1/admin/grants')).data;
  assert.deepEqual(grants.map(item => [item.subjectName, item.targetName]), [['Design', 'Studio Macs']]);
  assert.deepEqual((await request('GET', '/v1/devices', controllerKey)).data.map(item => item.id), [device]);
  assert.deepEqual((await li.call('GET', '/v1/me/devices')).data.map(item => item.id), [device]);

  const session = await request('POST', `/v1/devices/${device}/session`, controllerKey);
  assert.equal(session.status, 200, JSON.stringify(session.data));
  // Leaving the group revokes the running session and the device.
  assert.equal((await owner.call('PATCH', `/v1/admin/user-groups/${design.data.id}`, { userIDs: [] })).status, 200);
  assert.equal((await request('PATCH', `/v1/sessions/${session.data.lease}`, controllerKey)).status, 409);
  assert.deepEqual((await request('GET', '/v1/devices', controllerKey)).data, []);
  const history = (await owner.call('GET', '/v1/admin/sessions')).data.sessions;
  assert.equal(history[0].endReason, 'access-revoked');

  // A direct grant to the person works too; suspending the person stops their controllers.
  const direct = await owner.call('POST', '/v1/admin/grants', { subjectType: 'user', subjectID: staff.id, targetType: 'device', targetID: device });
  assert.equal((await request('GET', '/v1/devices', controllerKey)).data.length, 1);
  assert.equal((await owner.call('PATCH', `/v1/admin/users/${staff.id}`, { disabled: true })).status, 200);
  assert.equal((await request('GET', '/v1/devices', controllerKey)).status, 401);
  assert.equal((await owner.call('PATCH', `/v1/admin/users/${staff.id}`, { disabled: false })).status, 200);
  assert.equal((await request('GET', '/v1/devices', controllerKey)).data.length, 1);
  assert.equal((await owner.call('DELETE', `/v1/admin/grants/${direct.data.id}`)).status, 200);
  assert.equal((await request('GET', '/v1/devices', controllerKey)).data.length, 0);

  // Grants never reach across organizations.
  const other = await createOrg(request, 'globex');
  const globex = await activate(base, 'globex', other.owner.setupToken, 'owner@globex.example');
  const foreign = await globex.call('POST', '/v1/admin/grants', { subjectType: 'user', subjectID: other.owner.id, targetType: 'device', targetID: device });
  assert.equal(foreign.data.code, 'INVALID_REQUEST');
  assert.equal((await globex.call('POST', '/v1/admin/device-groups', { name: 'Steal', deviceIDs: [device] })).status, 400);
  assert.equal((await globex.call('DELETE', `/v1/admin/device-groups/${devices.data.id}`)).status, 404);
  assert.deepEqual((await globex.call('GET', '/v1/admin/groups')).data, { deviceGroups: [], userGroups: [] });
  // Another person cannot claim Li's approved request.
  assert.equal((await globex.call('POST', '/v1/me/controller-requests/approve', { code })).status, 404);

  // Removing the person removes their controllers.
  assert.equal((await owner.call('DELETE', `/v1/admin/users/${staff.id}`)).status, 200);
  assert.equal((await request('GET', '/v1/devices', controllerKey)).status, 401);
  assert.ok(!network.table.has(controllerTag));
});
