import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';
import test from 'node:test';
import { DAY_MS } from '../src/services/billing.mjs';
import { sweepSessions } from '../src/services/sessions.mjs';
import { admin, browser, startServer } from './helpers.mjs';

function fakeNetwork() {
  const table = new Map();
  let published = [];
  return {
    table,
    get published() { return published; },
    server: 'https://mesh.example.cn',
    async publish(_tags, assignments) { published = assignments; },
    async nodes() { return Array.from(table, ([tag, ip]) => ({ tags: [tag], ip, online: true, ipAddresses: [ip] })); },
    address(snapshot, tag) { return snapshot.find(node => node.tags.includes(tag))?.ip ?? null; },
    async enroll() { return { key: 'ticket', server: this.server }; },
    async removeNodes(tag) { table.delete(tag); },
  };
}

function signWebhook(bodyObj, secret, nowMs) {
  const raw = JSON.stringify(bodyObj);
  const ts = Math.floor(nowMs / 1000);
  const sig = createHmac('sha256', secret).update(`${ts}.${raw}`).digest('hex');
  return { raw, header: `t=${ts},v1=${sig}` };
}

test('zero-touch self-service 14-day trial signup, public status page, compliance metadata and domain discovery', async context => {
  const outbox = [];
  const mailer = {
    mode: 'test',
    async send(msg) {
      outbox.push(msg);
      return { delivered: true };
    },
  };
  let now = Date.UTC(2026, 11, 8, 2, 0, 0);
  const { request, base } = await startServer(context, {
    now: () => now,
    mailer,
    region: 'cn',
    baseDomain: 'deskremote.cn',
    publicUrl: 'https://cn.deskremote.cn',
    compliance: { icpNumber: '粤ICP备20260001号-1', psbNumber: '粤公网安备 44030502009999号' },
  });

  // Public status endpoint & HTML page work unauthenticated and report compliance numbers.
  const statusRes = await request('GET', '/v1/public/status');
  assert.equal(statusRes.status, 200);
  assert.equal(statusRes.data.ok, true);
  assert.equal(statusRes.data.region, 'cn');
  assert.equal(statusRes.data.compliance.icpNumber, '粤ICP备20260001号-1');
  const statusHtml = await fetch(`${base}/status`);
  assert.equal(statusHtml.status, 200);
  assert.match(await statusHtml.text(), /服务运行状态/);

  // Public plans catalog lists trial, starter, business, enterprise.
  const plansRes = await request('GET', '/v1/public/plans');
  assert.equal(plansRes.status, 200);
  assert.deepEqual(plansRes.data.plans.map(p => p.id), ['trial', 'starter', 'business', 'enterprise']);

  // Reserved slugs are rejected.
  const reserved = await request('POST', '/v1/public/signup', null, {
    organizationName: 'Bad Slug', slug: 'admin', ownerName: 'Li', email: 'li@example.cn', password: 'correct horse battery',
  });
  assert.equal(reserved.status, 409);

  // Customer submits self-service trial signup.
  const signup = await request('POST', '/v1/public/signup', null, {
    organizationName: '星海科技',
    slug: 'xinghai',
    ownerName: '陈工',
    email: 'chen@xinghai.cn',
    password: 'correct horse battery',
  });
  assert.equal(signup.status, 200);
  assert.equal(outbox.length, 1);
  assert.equal(outbox[0].to, 'chen@xinghai.cn');
  assert.match(outbox[0].verifyUrl, /^https:\/\/cn\.deskremote\.cn\/admin#verify-signup=/);

  // Customer clicks verification link -> organization is provisioned on 14-day trial and owner is signed in immediately!
  const web = browser(base);
  const verified = await web.call('POST', '/v1/public/signup/verify', { token: outbox[0].token }, { withCsrf: false });
  assert.equal(verified.status, 200);
  assert.equal(verified.data.organization.slug, 'xinghai');
  assert.equal(verified.data.organization.plan, 'trial');
  assert.equal(verified.data.user.role, 'owner');
  await web.refresh();

  // Owner immediately inspects billing quotas and generates a deployment link without any operator intervention.
  const billing = await web.call('GET', '/v1/admin/billing');
  assert.equal(billing.status, 200);
  assert.equal(billing.data.lifecycleState, 'trialing');
  assert.deepEqual(billing.data.limits, { deviceLimit: 10, userLimit: 5, concurrentSessionLimit: 3 });

  const deploy = await web.call('POST', '/v1/admin/deployments', { limit: 5 });
  assert.equal(deploy.status, 200);
  assert.match(deploy.data.link, /^deskremote:\/\/enroll\?/);

  // Subdomain org-resolve automatically identifies xinghai.deskremote.cn.
  const resolved = await request('GET', '/v1/public/org-resolve?host=xinghai.deskremote.cn');
  assert.equal(resolved.status, 200);
  assert.equal(resolved.data.organization.slug, 'xinghai');
  assert.equal(resolved.data.organization.name, '星海科技');

  // Re-using the consumed verification token fails cleanly.
  assert.equal((await request('POST', '/v1/public/signup/verify', null, { token: outbox[0].token })).status, 400);
});

test('plan quotas, feature gates, grace-period continuity and trial hard-expiry enforcement', async context => {
  const network = fakeNetwork();
  let now = Date.UTC(2026, 11, 8, 4, 0, 0);
  const { app, request } = await startServer(context, {
    network,
    now: () => now,
    allowSelfSignup: false,
  });

  // Self-signup disabled when allowSelfSignup is false.
  assert.equal((await request('POST', '/v1/public/signup', null, {
    organizationName: 'Closed', slug: 'closed', ownerName: 'A', email: 'a@b.cn', password: 'correct horse battery',
  })).data.code, 'SELF_SIGNUP_DISABLED');

  const expiresAt = now + 14 * DAY_MS;
  const graceUntil = expiresAt + 3 * DAY_MS;
  const org = (await request('POST', '/v1/platform/organizations', admin, {
    name: 'Quota Corp',
    slug: 'quota-corp',
    plan: 'starter',
    deviceLimit: 2,
    userLimit: 2,
    concurrentSessionLimit: 1,
    expiresAt,
    graceUntil,
  })).data;

  // Starter plan blocks SSO, custom domain, and audit CSV export.
  const ssoBlocked = await request('PUT', '/v1/admin/sso', org.token, {
    enabled: true, issuer: 'https://idp.example.com', clientId: 'cid', clientSecret: 'sec',
  });
  assert.equal(ssoBlocked.status, 403);
  assert.equal(ssoBlocked.data.code, 'PLAN_FEATURE_UNAVAILABLE');

  const domainBlocked = await request('PATCH', '/v1/admin/billing', org.token, { customDomain: 'remote.quotacorp.com' });
  assert.equal(domainBlocked.status, 403);
  assert.equal(domainBlocked.data.code, 'PLAN_FEATURE_UNAVAILABLE');

  const exportBlocked = await request('GET', '/v1/admin/audit/export?format=json', org.token);
  assert.equal(exportBlocked.status, 403);
  assert.equal(exportBlocked.data.code, 'PLAN_FEATURE_UNAVAILABLE');

  // Enforce userLimit = 2.
  assert.equal((await request('POST', '/v1/admin/users', org.token, {
    email: 'u1@quota.com', name: 'U1', role: 'member',
  })).status, 200);
  assert.equal((await request('POST', '/v1/admin/users', org.token, {
    email: 'u2@quota.com', name: 'U2', role: 'member',
  })).status, 200);
  const overUser = await request('POST', '/v1/admin/users', org.token, {
    email: 'u3@quota.com', name: 'U3', role: 'member',
  });
  assert.equal(overUser.status, 403);
  assert.equal(overUser.data.code, 'USER_LIMIT_REACHED');

  // Enroll 2 devices (hitting deviceLimit = 2) and 2 controllers.
  const deploy = (await request('POST', '/v1/admin/deployments', org.token, { limit: 10 })).data;
  const hostA = 'aaaaaaaa-1111-4111-8111-111111111111';
  const hostB = 'bbbbbbbb-2222-4222-8222-222222222222';
  const hostC = 'cccccccc-3333-4333-8333-333333333333';
  assert.equal((await request('POST', '/v1/deploy', null, {
    invitation: deploy.invitation, credential: '1'.repeat(32), id: hostA, name: 'Host A',
  })).status, 200);
  assert.equal((await request('POST', '/v1/deploy', null, {
    invitation: deploy.invitation, credential: '2'.repeat(32), id: hostB, name: 'Host B',
  })).status, 200);
  const overDevice = await request('POST', '/v1/deploy', null, {
    invitation: deploy.invitation, credential: '3'.repeat(32), id: hostC, name: 'Host C',
  });
  assert.equal(overDevice.status, 403);
  assert.equal(overDevice.data.code, 'DEVICE_LIMIT_REACHED');

  network.table.set(`tag:desk-host-${hostA}`, '100.64.2.10');
  network.table.set(`tag:desk-host-${hostB}`, '100.64.2.11');
  await request('POST', '/v1/heartbeat', '1'.repeat(32), { ready: true, address: '100.64.2.10' });
  await request('POST', '/v1/heartbeat', '2'.repeat(32), { ready: true, address: '100.64.2.11' });

  const ctrl1 = (await request('POST', '/v1/admin/controllers', org.token, { name: 'Ctrl 1' })).data;
  const ctrl2 = (await request('POST', '/v1/admin/controllers', org.token, { name: 'Ctrl 2' })).data;
  network.table.set(`tag:desk-controller-${ctrl1.id}`, '100.64.2.21');
  network.table.set(`tag:desk-controller-${ctrl2.id}`, '100.64.2.22');
  await request('PATCH', `/v1/admin/controllers/${ctrl1.id}`, org.token, { deviceIDs: [hostA, hostB] });
  await request('PATCH', `/v1/admin/controllers/${ctrl2.id}`, org.token, { deviceIDs: [hostA, hostB] });

  // First session succeeds; second concurrent session hits concurrentSessionLimit = 1!
  const s1 = await request('POST', `/v1/devices/${hostA}/session`, ctrl1.key);
  assert.equal(s1.status, 200);
  const s2 = await request('POST', `/v1/devices/${hostB}/session`, ctrl2.key);
  assert.equal(s2.status, 429);
  assert.equal(s2.data.code, 'SESSION_LIMIT_REACHED');
  await request('DELETE', `/v1/sessions/${s1.data.lease}`, ctrl1.key);

  // Advance clock into GRACE PERIOD (expiresAt + 1 day):
  // - Existing remote-control sessions STILL WORK (no abrupt service outage!).
  // - Enrolling new devices is blocked with 402 SUBSCRIPTION_EXPIRED.
  now = expiresAt + DAY_MS;
  await request('POST', '/v1/heartbeat', '1'.repeat(32), { ready: true, address: '100.64.2.10' });
  const graceBilling = (await request('GET', '/v1/admin/billing', org.token)).data;
  assert.equal(graceBilling.lifecycleState, 'grace');
  assert.equal(graceBilling.inGracePeriod, true);

  const graceSession = await request('POST', `/v1/devices/${hostA}/session`, ctrl1.key);
  assert.equal(graceSession.status, 200);

  await request('PATCH', `/v1/platform/organizations/${org.id}`, admin, { deviceLimit: 10 });
  const graceDeploy = (await request('POST', '/v1/admin/deployments', org.token, { limit: 2 })).data;
  const graceEnroll = await request('POST', '/v1/deploy', null, {
    invitation: graceDeploy.invitation, credential: '3'.repeat(32), id: hostC, name: 'Host C',
  });
  assert.equal(graceEnroll.status, 402);
  assert.equal(graceEnroll.data.code, 'SUBSCRIPTION_EXPIRED');

  // Advance clock to 5 seconds before graceUntil and renew the live session, then cross graceUntil (hard expiry):
  // - Active session is swept with 'subscription-expired'.
  // - Starting a new session fails with 402 SUBSCRIPTION_EXPIRED.
  now = graceUntil - 5_000;
  await request('POST', '/v1/heartbeat', '1'.repeat(32), { ready: true, address: '100.64.2.10' });
  const preExpirySession = await request('POST', `/v1/devices/${hostA}/session`, ctrl1.key);
  assert.equal(preExpirySession.status, 200);

  now = graceUntil + 1_000;
  await sweepSessions(app.desk.db, now, app.desk.bus);

  const sessionsAfterExpiry = (await request('GET', '/v1/admin/sessions', org.token)).data.sessions;
  assert.equal(sessionsAfterExpiry[0].endReason, 'subscription-expired');

  const blockedAfterExpiry = await request('POST', `/v1/devices/${hostA}/session`, ctrl1.key);
  assert.equal(blockedAfterExpiry.status, 402);
  assert.equal(blockedAfterExpiry.data.code, 'SUBSCRIPTION_EXPIRED');
});

test('HMAC-signed billing webhooks, custom domain resolution, and CSV billing & audit exports', async context => {
  const network = fakeNetwork();
  const webhookSecret = 'whsec_commercial_test_secret_2026';
  let now = Date.UTC(2026, 11, 15, 10, 0, 0);
  const { request, base } = await startServer(context, {
    network,
    now: () => now,
    baseDomain: 'deskremote.cn',
    billingWebhookSecret: webhookSecret,
  });

  // Create an expired trial organization.
  const org = (await request('POST', '/v1/platform/organizations', admin, {
    name: '=FormulaTech',
    slug: 'formulatech',
    plan: 'trial',
    expiresAt: now - 10 * DAY_MS,
    graceUntil: now - 5 * DAY_MS,
  })).data;

  // Unsigned / bad-signature webhook is rejected with 401.
  const badRes = await fetch(`${base}/v1/platform/billing/webhooks`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', 'x-desk-billing-signature': 't=100,v1=' + '0'.repeat(64) },
    body: JSON.stringify({ eventId: 'evt_bad_1', type: 'subscription.activated', slug: 'formulatech' }),
  });
  assert.equal(badRes.status, 401);

  // Signed webhook upgrades org to 'business' plan and extends subscription by 365 days.
  const newExpiry = now + 365 * DAY_MS;
  const eventPayload = {
    eventId: 'evt_activate_001',
    type: 'subscription.activated',
    slug: 'formulatech',
    customerId: 'cus_998877',
    plan: 'business',
    deviceLimit: 150,
    expiresAt: newExpiry,
    billingEmail: 'finance@formulatech.cn',
  };
  const signed = signWebhook(eventPayload, webhookSecret, now);
  const whRes = await fetch(`${base}/v1/platform/billing/webhooks`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', 'x-desk-billing-signature': signed.header },
    body: signed.raw,
  });
  assert.equal(whRes.status, 200);
  assert.deepEqual(await whRes.json(), { ok: true, duplicate: false });

  // Replaying the exact same eventId is idempotent.
  const dupRes = await fetch(`${base}/v1/platform/billing/webhooks`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', 'x-desk-billing-signature': signed.header },
    body: signed.raw,
  });
  assert.equal(dupRes.status, 200);
  assert.deepEqual(await dupRes.json(), { ok: true, duplicate: true });

  // Organization is now active on 'business' plan with deviceLimit = 150 and custom domain feature unlocked!
  const billing = (await request('GET', '/v1/admin/billing', org.token)).data;
  assert.equal(billing.lifecycleState, 'active');
  assert.equal(billing.plan.id, 'business');
  assert.equal(billing.limits.deviceLimit, 150);
  assert.equal(billing.organization.billingCustomerId, 'cus_998877');

  assert.equal((await request('PATCH', '/v1/admin/billing', org.token, {
    customDomain: 'remote.formulatech.cn',
  })).status, 200);
  const customResolved = await request('GET', '/v1/public/org-resolve?host=remote.formulatech.cn:8443');
  assert.equal(customResolved.data.organization.slug, 'formulatech');

  // Enroll a device, run a 2-minute session, and export tenant audit CSV + platform monthly billing CSV.
  const deploy = (await request('POST', '/v1/admin/deployments', org.token, { limit: 2 })).data;
  const hostId = 'dddddddd-4444-4444-8444-444444444444';
  await request('POST', '/v1/deploy', null, {
    invitation: deploy.invitation, credential: 'f'.repeat(32), id: hostId, name: 'Prod Workstation',
  });
  network.table.set(`tag:desk-host-${hostId}`, '100.64.5.10');
  await request('POST', '/v1/heartbeat', 'f'.repeat(32), { ready: true, address: '100.64.5.10' });

  const ctrl = (await request('POST', '/v1/admin/controllers', org.token, { name: 'Lead Engineer' })).data;
  network.table.set(`tag:desk-controller-${ctrl.id}`, '100.64.5.20');
  await request('PATCH', `/v1/admin/controllers/${ctrl.id}`, org.token, { deviceIDs: [hostId] });

  const session = await request('POST', `/v1/devices/${hostId}/session`, ctrl.key);
  assert.equal(session.status, 200);
  now += 120_000;
  await request('DELETE', `/v1/sessions/${session.data.lease}`, ctrl.key);

  const sessionsCsv = await fetch(`${base}/v1/admin/sessions/export?format=csv`, {
    headers: { authorization: `Bearer ${org.token}` },
  });
  assert.equal(sessionsCsv.status, 200);
  assert.match(sessionsCsv.headers.get('content-type'), /text\/csv/);
  const sessionsCsvText = await sessionsCsv.text();
  assert.match(sessionsCsvText, /session_id,device_id,device_name/);
  assert.match(sessionsCsvText, /Prod Workstation/);
  assert.match(sessionsCsvText, /,120,released/);

  const auditCsv = await fetch(`${base}/v1/admin/audit/export?format=csv`, {
    headers: { authorization: `Bearer ${org.token}` },
  });
  assert.equal(auditCsv.status, 200);
  assert.match(await auditCsv.text(), /billing\.subscription\.activated/);

  // Platform monthly billing CSV export neutralizes leading '=' formula injection and reports 2.0 session minutes.
  const platformCsv = await fetch(`${base}/v1/platform/billing/export?month=2026-12&format=csv`, {
    headers: { authorization: `Bearer ${admin}` },
  });
  assert.equal(platformCsv.status, 200);
  const platformCsvText = await platformCsv.text();
  assert.match(platformCsvText, /'=FormulaTech/);
  assert.match(platformCsvText, /cus_998877/);
  assert.match(platformCsvText, /,1,150,0,50,20,1,2,/);
});
