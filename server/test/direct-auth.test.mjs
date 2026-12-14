import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import test from 'node:test';
import { createSmsProvider, normalizePhone } from '../src/providers/sms.mjs';
import { admin, browser, startServer } from './helpers.mjs';

test('normalizePhone normalizes Mainland China 11-digit mobiles and E.164 numbers', () => {
  assert.equal(normalizePhone('13800138000'), '+8613800138000');
  assert.equal(normalizePhone('86 138-0013-8000'), '+8613800138000');
  assert.equal(normalizePhone('+86 (139) 1234 5678'), '+8613912345678');
  assert.equal(normalizePhone('+14155552671'), '+14155552671');
  assert.equal(normalizePhone('12345'), null);
  assert.equal(normalizePhone('not-a-phone'), null);
});

test('direct phone and email registration, login without organization slug, and native client host auto-binding', async context => {
  const { base, request } = await startServer(context);

  const opts = await request('GET', '/v1/auth/options');
  assert.equal(opts.status, 200);
  assert.equal(opts.data.emailPassword, true);
  assert.equal(opts.data.emailCodeRequired, false);
  assert.equal(opts.data.phonePassword, true);
  assert.equal(opts.data.smsEnabled, false);

  // SMS send returns 503 SMS_NOT_CONFIGURED when SMS keys have not been configured yet
  const noSms = await request('POST', '/v1/auth/sms/send', null, { phone: '13800138000', purpose: 'register' });
  assert.equal(noSms.status, 503);
  assert.equal(noSms.data.code, 'SMS_NOT_CONFIGURED');

  // Unregistered phone or email returns 404 ACCOUNT_NOT_FOUND with clear registration guidance
  const notRegPhone = await request('POST', '/v1/auth/direct/login', null, {
    account: '13800138000',
    password: 'StrongPassword#2026',
  });
  assert.equal(notRegPhone.status, 404);
  assert.equal(notRegPhone.data.code, 'ACCOUNT_NOT_FOUND');
  assert.match(notRegPhone.data.message, /尚未注册/);

  // 1. Direct phone registration from native desktop client (auto-creates personal workspace, controller & host bind ticket)
  const phoneReg = await request('POST', '/v1/auth/direct/register', null, {
    account: '13800138000',
    password: 'StrongPassword#2026',
    name: '李明',
    controllerName: '李明的 MacBook Pro',
    bindHost: true,
  });
  assert.equal(phoneReg.status, 200);
  assert.equal(phoneReg.data.user.phone, '+8613800138000');
  assert.equal(phoneReg.data.user.email, null);
  assert.equal(phoneReg.data.user.name, '李明');
  assert.ok(phoneReg.data.controller?.key);
  assert.ok(phoneReg.data.hostEnrollment?.ticket);
  assert.match(phoneReg.data.hostEnrollment.link, /^deskremote:\/\/enroll\?/);

  // Duplicate phone registration is rejected with 409 ACCOUNT_EXISTS
  const dupPhone = await request('POST', '/v1/auth/direct/register', null, {
    account: '+86 138-0013-8000',
    password: 'StrongPassword#2026',
  });
  assert.equal(dupPhone.status, 409);
  assert.equal(dupPhone.data.code, 'ACCOUNT_EXISTS');

  // Redeem the auto-issued host enrollment ticket -> host is enrolled AND automatically granted to this user's controller!
  const hostId = randomUUID();
  const hostCred = 'h'.repeat(40);
  const deployed = await request('POST', '/v1/deploy', null, {
    invitation: phoneReg.data.hostEnrollment.ticket,
    id: hostId,
    credential: hostCred,
    name: '李明的办公电脑',
  });
  assert.equal(deployed.status, 200);

  await request('POST', '/v1/heartbeat', hostCred, {
    ready: true,
    address: '192.168.10.88',
    platform: 'macos',
    clientVersion: '1.0.0',
  });

  const myDevices = await request('GET', '/v1/devices', phoneReg.data.controller.key);
  assert.equal(myDevices.status, 200);
  assert.equal(myDevices.data.length, 1);
  assert.equal(myDevices.data[0].id, hostId);
  assert.equal(myDevices.data[0].name, '李明的办公电脑');

  // 2. Log in from a second PC (Windows) using formatted phone number WITHOUT organization slug!
  const winLogin = await request('POST', '/v1/auth/direct/login', null, {
    account: '138-0013-8000',
    password: 'StrongPassword#2026',
    controllerName: '李明的 Windows 台式机',
    bindHost: true,
  });
  assert.equal(winLogin.status, 200);
  assert.equal(winLogin.data.organization.id, phoneReg.data.organization.id);
  assert.ok(winLogin.data.controller?.key);

  // The new Windows controller immediately sees the Mac enrolled earlier!
  const winDevices = await request('GET', '/v1/devices', winLogin.data.controller.key);
  assert.equal(winDevices.status, 200);
  assert.equal(winDevices.data.length, 1);
  assert.equal(winDevices.data[0].id, hostId);

  // 3. Direct email registration & web cookie session verification (+ cross-account host rebind)
  const web = browser(base);
  const emailReg = await web.call('POST', '/v1/auth/direct/register', {
    account: 'WangFang@Example.com',
    password: 'AnotherStrong#2026',
    controllerName: '王芳的笔记本',
    bindHost: true,
  });
  assert.equal(emailReg.status, 200);
  assert.equal(emailReg.data.user.email, 'wangfang@example.com');
  const sessionRes = await web.call('GET', '/v1/auth/session');
  assert.equal(sessionRes.status, 200);
  assert.equal(sessionRes.data.user.email, 'wangfang@example.com');

  // Reusing hostId from Account A against Account B's personal bind ticket returns 409 without consuming the ticket
  const mismatch = await request('POST', '/v1/deploy', null, {
    invitation: emailReg.data.hostEnrollment.ticket,
    id: hostId,
    credential: hostCred,
    name: '切换账号后的电脑',
  });
  assert.equal(mismatch.status, 409);
  assert.equal(mismatch.data.code, 'DEVICE_ORG_MISMATCH');

  // Retrying with a fresh device identity succeeds using the preserved ticket and binds to Account B!
  const freshHostId = randomUUID();
  const freshHostCred = 'f'.repeat(40);
  const rebound = await request('POST', '/v1/deploy', null, {
    invitation: emailReg.data.hostEnrollment.ticket,
    id: freshHostId,
    credential: freshHostCred,
    name: '切换账号后的电脑',
  });
  assert.equal(rebound.status, 200);
  const wangDevices = await request('GET', '/v1/devices', emailReg.data.controller.key);
  assert.equal(wangDevices.status, 200);
  assert.equal(wangDevices.data.length, 1);
  assert.equal(wangDevices.data[0].id, freshHostId);
});

test('pluggable Aliyun SMS and Webhook SMS providers support SMS code registration and sign-in', async context => {
  const sentSms = [];
  const aliyunRequests = [];

  // Verify Aliyun Dysmsapi HMAC-SHA1 request signing format
  const aliyunSms = createSmsProvider({
    provider: 'aliyun',
    aliyunAccessKeyId: 'LTAI5tTestKeyId',
    aliyunAccessKeySecret: 'TestSecretValue123456',
    aliyunSignName: 'Desk远控',
    aliyunTemplateCode: 'SMS_123456789',
    aliyunEndpoint: 'https://dysmsapi.aliyuncs.com/',
    fetchImpl: async (url, init) => {
      aliyunRequests.push({ url, body: init.body });
      return new Response(JSON.stringify({ Code: 'OK', Message: 'OK' }), { status: 200 });
    },
  });
  assert.equal(aliyunSms.enabled, true);
  await aliyunSms.send({ phone: '+8613911112222', code: '654321', purpose: 'login' });
  assert.equal(aliyunRequests.length, 1);
  assert.match(aliyunRequests[0].body, /Signature=/);
  assert.match(aliyunRequests[0].body, /PhoneNumbers=13911112222/);
  assert.match(aliyunRequests[0].body, /TemplateCode=SMS_123456789/);

  // Test end-to-end SMS code registration & SMS code passwordless login on server
  const mockSms = {
    enabled: true,
    mode: 'aliyun',
    async send(msg) {
      sentSms.push(msg);
      return { ok: true };
    },
  };
  const { request } = await startServer(context, { sms: mockSms });

  const sendReg = await request('POST', '/v1/auth/sms/send', null, { phone: '13911112222', purpose: 'register' });
  assert.equal(sendReg.status, 200);
  assert.equal(sentSms.length, 1);
  assert.match(sentSms[0].code, /^\d{6}$/);

  // 60-second resend cooldown enforced per phone number
  const cooldown = await request('POST', '/v1/auth/sms/send', null, { phone: '13911112222', purpose: 'register' });
  assert.equal(cooldown.status, 429);
  assert.equal(cooldown.data.code, 'SMS_COOLDOWN');

  const reg = await request('POST', '/v1/auth/direct/register', null, {
    account: '13911112222',
    password: 'SmsUserPass#2026',
    smsCode: sentSms[0].code,
  });
  assert.equal(reg.status, 200);

  // Send login code to a second phone or advance login test
  // With SMS configured, phone registration must prove possession of the number.
  const unverified = await request('POST', '/v1/auth/direct/register', null, {
    account: '13766668888',
    password: 'SmsLoginPass#2026',
  });
  assert.equal(unverified.status, 400);
  assert.equal(unverified.data.code, 'SMS_CODE_REQUIRED');
  assert.equal((await request('POST', '/v1/auth/sms/send', null, { phone: '13766668888', purpose: 'register' })).status, 200);
  const reg2 = await request('POST', '/v1/auth/direct/register', null, {
    account: '13766668888',
    password: 'SmsLoginPass#2026',
    smsCode: sentSms[sentSms.length - 1].code,
  });
  assert.equal(reg2.status, 200);

  const sendLogin = await request('POST', '/v1/auth/sms/send', null, { phone: '13766668888', purpose: 'login' });
  assert.equal(sendLogin.status, 200);
  const loginCode = sentSms[sentSms.length - 1].code;

  const smsLogin = await request('POST', '/v1/auth/direct/login', null, {
    account: '13766668888',
    smsCode: loginCode,
    controllerName: 'iPad Web',
  });
  assert.equal(smsLogin.status, 200);
  assert.equal(smsLogin.data.user.phone, '+8613766668888');
  assert.ok(smsLogin.data.controller?.key);

  // Admin key still functions unaffected
  const orgs = await request('GET', '/v1/platform/organizations', admin);
  assert.equal(orgs.status, 200);
});

test('auth options advertise email verification and the advertised registration flow completes', async context => {
  const outbox = [];
  const { request } = await startServer(context, { mailer: { mode: 'webhook', async send(message) { outbox.push(message); } } });
  assert.equal((await request('GET', '/v1/auth/options')).data.emailCodeRequired, true);
  const account = 'person@example.test';
  const body = { account, password: 'StrongPassword#2026', controllerName: 'Home' };
  const missing = await request('POST', '/v1/auth/direct/register', null, body);
  assert.equal(missing.data.code, 'EMAIL_CODE_REQUIRED');
  assert.equal((await request('POST', '/v1/auth/email/send', null, { email: account })).status, 200);
  const emailCode = outbox[0].text.match(/\d{6}/)[0];
  const success = await request('POST', '/v1/auth/direct/register', null, { ...body, emailCode });
  assert.equal(success.status, 200);
});

test('native sign-in with an installation id rotates only that installation controller', async context => {
  const { request } = await startServer(context);
  const registered = await request('POST', '/v1/auth/direct/register', null, {
    account: 'install.user@example.com', password: 'InstallStrong#2026',
    controllerName: 'iPhone · 移动端', installationId: 'ios-11111111-aaaa',
  });
  assert.equal(registered.status, 200);
  const first = registered.data.controller;

  const login = body => request('POST', '/v1/auth/direct/login', null, {
    account: 'install.user@example.com', password: 'InstallStrong#2026', ...body,
  });
  const again = await login({ controllerName: 'iPhone · 移动端', installationId: 'ios-11111111-aaaa' });
  assert.equal(again.status, 200);
  assert.equal(again.data.controller.id, first.id);
  assert.equal((await request('GET', '/v1/devices', first.key)).status, 401);
  assert.equal((await request('GET', '/v1/devices', again.data.controller.key)).status, 200);

  const other = await login({ controllerName: 'iPad · 移动端', installationId: 'ipad-22222222-bbbb' });
  assert.notEqual(other.data.controller.id, first.id);
  // Without an installation id every sign-in adds a controller, as before.
  const legacy = await login({ controllerName: 'Mac' });
  assert.notEqual(legacy.data.controller.id, first.id);
  for (const key of [again.data.controller.key, other.data.controller.key, legacy.data.controller.key]) {
    assert.equal((await request('GET', '/v1/devices', key)).status, 200);
  }

  const invalid = await login({ controllerName: 'x', installationId: 'no spaces allowed' });
  assert.equal(invalid.status, 400);
});
