import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import test from 'node:test';
import { hash, token } from '../src/util.mjs';
import { activate, admin, startServer } from './helpers.mjs';

function fakeNetwork() {
  const table = new Map();
  return {
    table,
    server: 'https://mesh.example.cn',
    async publish() {},
    async nodes() {
      return Array.from(table, ([tag, ip]) => ({ tags: [tag], ip, online: true, ipAddresses: [ip] }));
    },
    address(snapshot, tag) {
      return snapshot.find(node => node.tags.includes(tag))?.ip ?? null;
    },
    async enroll() {
      return { key: 'ticket', server: this.server };
    },
    async removeNodes(tag) {
      table.delete(tag);
    },
  };
}

async function openSseClient(url, key) {
  const abort = new AbortController();
  const response = await fetch(url, {
    headers: { authorization: `Bearer ${key}`, accept: 'text/event-stream' },
    signal: abort.signal,
  });
  assert.equal(response.status, 200);
  const reader = response.body.getReader();
  const decoder = new TextDecoder();
  const frames = [];
  const waiters = [];
  let buffer = '';
  let currentEvent = 'message';
  let dataLines = [];

  function pushFrame(frame) {
    if (waiters.length) waiters.shift().resolve(frame);
    else frames.push(frame);
  }

  (async () => {
    try {
      while (true) {
        const { value, done } = await reader.read();
        if (done) break;
        buffer += decoder.decode(value, { stream: true });
        let newline;
        while ((newline = buffer.indexOf('\n')) >= 0) {
          const line = buffer.slice(0, newline).replace(/\r$/, '');
          buffer = buffer.slice(newline + 1);
          if (line === '') {
            if (dataLines.length) {
              pushFrame({ event: currentEvent, data: JSON.parse(dataLines.join('\n')) });
              dataLines = [];
            }
            currentEvent = 'message';
          } else if (line.startsWith('event:')) {
            currentEvent = line.slice(6).trim();
          } else if (line.startsWith('data:')) {
            dataLines.push(line.slice(5).trimStart());
          }
        }
      }
    } catch {
      // Closed via abort.abort().
    }
  })();

  return {
    next(timeoutMs = 4_000) {
      if (frames.length) return Promise.resolve(frames.shift());
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error('SSE frame timeout')), timeoutMs);
        waiters.push({
          resolve(frame) {
            clearTimeout(timer);
            resolve(frame);
          },
        });
      });
    },
    close() {
      abort.abort();
    },
  };
}

test('unattended host flag, multi-display inventory, and live mid-session display switching with host SSE push', async context => {
  const net = fakeNetwork();
  const { request, base, app } = await startServer(context, { network: net });

  const hostCred = 'h'.repeat(32);
  const invite = await request('POST', '/v1/invitations', admin);
  assert.equal(invite.status, 200);
  const enrolled = await request('POST', '/v1/enroll', null, {
    invitation: invite.data.invitation,
    credential: hostCred,
    name: 'Windows-Unattended-Workstation',
  });
  assert.equal(enrolled.status, 200);
  const deviceId = enrolled.data.id;

  const ctrl = await request('POST', '/v1/admin/controllers', admin, { name: 'Ops-Mac' });
  assert.equal(ctrl.status, 200);
  await request('PATCH', `/v1/admin/controllers/${ctrl.data.id}`, admin, { deviceIDs: [deviceId] });

  net.table.set(`tag:desk-host-${deviceId}`, '100.64.0.11');
  net.table.set(`tag:desk-controller-${ctrl.data.id}`, '100.64.0.12');

  const displays = [
    { index: 0, name: '主显示器', width: 3840, height: 2160, primary: true },
    { index: 1, name: '副屏 Dell', width: 2560, height: 1440, primary: false },
    { index: 2, name: '竖屏', width: 1440, height: 2560, primary: false },
  ];
  const hb = await request('POST', '/v1/heartbeat', hostCred, {
    ready: true,
    address: '100.64.0.11',
    platform: 'windows',
    clientVersion: '1.0.0',
    unattended: true,
    displays,
  });
  assert.equal(hb.status, 200);

  // Controller device list & Admin device list both expose unattended=true and all 3 displays.
  const listed = await request('GET', '/v1/devices', ctrl.data.key);
  assert.equal(listed.status, 200);
  assert.equal(listed.data.length, 1);
  assert.equal(listed.data[0].unattended, true);
  assert.equal(listed.data[0].displays.length, 3);
  assert.equal(listed.data[0].displays[1].name, '副屏 Dell');

  const adminDevices = await request('GET', '/v1/admin/devices', admin);
  assert.equal(adminDevices.status, 200);
  assert.equal(adminDevices.data.devices[0].unattended, true);
  assert.equal(adminDevices.data.devices[0].displays.length, 3);

  // Subscribe host to SSE push, then start session targeting displayIndex=1 and live-switch to displayIndex=2.
  const hostSse = await openSseClient(`${base}/v1/host/events`, hostCred);
  try {
    const initial = await hostSse.next();
    assert.equal(initial.event, 'snapshot');

    const started = await request('POST', `/v1/devices/${deviceId}/session`, ctrl.data.key, { displayIndex: 1 });
    assert.equal(started.status, 200);
    assert.equal(started.data.displayIndex, 1);
    assert.equal(started.data.displays.length, 3);
    assert.deepEqual(started.data.capabilities, {
      directOnly: true,
      relayAllowed: false,
      clipboard: false,
      fileTransfer: false,
      maxFileTransferMb: 50,
      privacyScreen: false,
      blockInput: false,
      remoteLock: false,
      lockOnEnd: false,
      resumableUpload: false,
    });

    const startedPush = await hostSse.next();
    assert.equal(startedPush.event, 'update');
    assert.equal(startedPush.data.localDevice.activeSession.displayIndex, 1);
    assert.equal(startedPush.data.localDevice.activeSession.controllerAddress, '100.64.0.12');
    assert.equal(startedPush.data.localDevice.activeSession.directOnly, true);

    // Previous releases may still emit transfer notifications on the shared bus.
    // Neither participant should receive those, even if an older client asks for them.
    const lease = started.data.lease;
    const ctrlSse = await openSseClient(`${base}/v1/controller/events?lease=${lease}`, ctrl.data.key);
    try {
      assert.equal((await ctrlSse.next()).event, 'session');
      for (const type of ['file-transferred', 'file-relay-requested', 'clipboard-updated', 'controls-changed', 'lock-requested']) {
        await app.desk.bus.emit(`host:${deviceId}`, { type, lease });
        await app.desk.bus.emit(`lease:${lease}`, { type });
      }
      await app.desk.bus.emit(`lease:${lease}`, { type: 'file-delivered', via: 'p2p' });
      assert.equal((await ctrlSse.next()).data.type, 'file-delivered');
    } finally {
      ctrlSse.close();
    }

    const switched = await request('PATCH', `/v1/sessions/${started.data.lease}/display`, ctrl.data.key, { displayIndex: 2 });
    assert.equal(switched.status, 200);
    assert.equal(switched.data.displayIndex, 2);

    const switchPush = await hostSse.next();
    assert.equal(switchPush.event, 'update');
    assert.equal(switchPush.data.type, 'display-selected');
    assert.equal(switchPush.data.displayIndex, 2);
    assert.equal(switchPush.data.localDevice.activeSession.displayIndex, 2);

    const inspected = await request('GET', `/v1/sessions/${started.data.lease}`, ctrl.data.key);
    assert.equal(inspected.status, 200);
    assert.equal(inspected.data.displayIndex, 2);
  } finally {
    hostSse.close();
  }
});

async function swapDesktopRoles(context, peerPlatform) {
  let now = 1_000_000;
  let grants = [];
  const network = fakeNetwork();
  network.publish = async (tags, assignments, controllerTag) => {
    grants = assignments.map(({ controller, device }) => [controllerTag(controller), device]);
  };
  const { request, base } = await startServer(context, { network, now: () => now });
  async function call(method, path, key, payload) {
    const { status, data } = await request(method, path, key, payload);
    assert.equal(status, 200, `${method} ${path}: ${data?.code}`);
    return data;
  }
  const { invitation } = await call('POST', '/v1/admin/deployments', admin, { limit: 2, hostOnly: false });
  async function desktop(platform, address) {
    const id = randomUUID();
    const credential = token();
    const controllerKey = token();
    await call('POST', '/v1/deploy', null, { invitation, id, credential, controllerKey, name: platform });
    const { tag } = await call('GET', '/v1/network/host', credential);
    assert.equal((await call('GET', '/v1/network/controller', controllerKey)).tag, tag);
    network.table.set(tag, address);
    const { code } = await call('GET', '/v1/local-device', credential);
    assert.match(code, /^[1-9]\d{8}$/);
    const passwordHash = hash(token());
    await call('POST', '/v1/connection-password', credential, { passwordHash });
    const heartbeat = ready => call('POST', '/v1/heartbeat', credential, {
      platform, clientVersion: '1.0.1', address, ready, healthReason: ready ? null : 'stream',
      displays: [{ index: 0, name: 'Main', width: 3840, height: 2160, primary: true }],
      media: { encoders: ['hevc'], maxFps: 60 },
    });
    return { id, credential, controllerKey, address, tag, code, passwordHash, heartbeat };
  }
  const mac = await desktop('macos', '100.64.0.22');
  const peer = await desktop(peerPlatform, '100.64.0.23');
  assert.notEqual(mac.code, peer.code);

  for (const [controller, host] of [[mac, peer], [peer, mac]]) {
    const consent = host === mac;
    const quality = consent ? '1080p60' : '2160p60';
    await call('PATCH', '/v1/admin/organization', admin, { requireHostConsent: consent });
    const key = controller.controllerKey;
    const credentials = { code: host.code, passwordHash: host.passwordHash, quality };
    await host.heartbeat(false);
    const offline = await request('POST', '/v1/direct-session', key, credentials);
    assert.equal(offline.data.code, 'DEVICE_UNAVAILABLE');
    assert.equal(offline.data.reason, 'stream');
    await host.heartbeat(true);
    const events = await openSseClient(`${base}/v1/host/events`, host.credential);
    try {
      assert.equal((await events.next()).data.localDevice.activeSession, null);
      const started = await call('POST', '/v1/direct-session', key, credentials);
      const path = `/v1/sessions/${started.lease}`;
      if (consent) {
        assert.equal(started.state, 'pending');
        assert.equal(started.pin, undefined);
        assert.equal((await events.next()).data.pairingJob, null);
        assert.deepEqual(grants, []);
        await call('POST', `/v1/host/sessions/${started.lease}/decision`, host.credential, { approve: true });
      }
      const active = await call('GET', path, key);
      assert.equal(active.state, 'active');
      assert.equal(active.address, host.address);
      assert.deepEqual(grants, [[controller.tag, host.id]]);
      assert.equal(active.capabilities.directOnly, true);
      assert.equal(active.capabilities.relayAllowed, false);
      assert.equal(active.stream.directOnly, true);
      assert.equal(active.stream.direct.tier, quality);
      assert.match(active.pin, /^\d{4}$/);
      const { localDevice, pairingJob } = (await events.next()).data;
      assert.equal(localDevice.activeSession.controllerAddress, controller.address);
      assert.equal(localDevice.activeSession.expires, now + 45_000);
      assert.equal(localDevice.activeSession.expires, active.expires);
      assert.equal(localDevice.activeSession.directOnly, true);
      assert.equal(pairingJob.source, controller.address);
      assert.equal(pairingJob.pin, active.pin);
      assert.equal(pairingJob.lease, started.lease);
      assert.deepEqual((await call('GET', '/v1/pairing', host.credential)).job, pairingJob);
      const { profile } = await call('POST', path + '/stream', key, { path: 'direct', tier: '2160p60' });
      assert.deepEqual(profile, active.stream.direct);
      await call('POST', path + '/pairing-complete', key);
      assert.equal((await events.next()).data.pairingJob, null);
      now += 30_000;
      await call('PATCH', path, key);
      now += 20_000; // The original 45-second lease would have expired.
      assert.equal((await call('GET', path, key)).streamPath, 'direct');
      if (consent) {
        const blocked = await request('POST', path + '/stream', key, { path: 'relay' });
        assert.equal(blocked.status, 409);
        assert.equal(blocked.data.code, 'DIRECT_REQUIRED');
      } else {
        await call('DELETE', path, key);
      }
      assert.equal((await events.next()).data.localDevice.activeSession, null);
      assert.deepEqual(grants, []);
      assert.equal((await request('PATCH', path, key)).status, 409);
    } finally {
      events.close();
    }
  }
}

test('macOS and Windows swap roles using device codes, host consent, pairing and direct-only leases',
  context => swapDesktopRoles(context, 'windows'));

test('two Macs with the same name swap roles using distinct device codes and direct-only leases',
  context => swapDesktopRoles(context, 'macos'));

test('mobile web workspace PWA assets and personal mobile controller provisioning follow user grants', async context => {
  const { request, base } = await startServer(context);

  // Mobile workspace HTML, JS, and PWA manifest are served with strict CSP headers.
  const htmlRes = await fetch(`${base}/mobile`);
  assert.equal(htmlRes.status, 200);
  assert.match(htmlRes.headers.get('content-security-policy') ?? '', /manifest-src 'self'/);
  assert.match(await htmlRes.text(), /Desk Remote · 移动控制工作台/);

  const jsRes = await fetch(`${base}/mobile/app.js`);
  assert.equal(jsRes.status, 200);
  assert.doesNotMatch(await jsRes.text(), /\/(clipboard|files|uploads)\b/);
  const manifestRes = await fetch(`${base}/mobile/manifest.webmanifest`);
  assert.equal(manifestRes.status, 200);
  assert.equal((await manifestRes.json()).start_url, '/mobile');

  // Create a member account, enroll a device, and grant the member access to that device.
  const createdUser = await request('POST', '/v1/admin/users', admin, {
    email: 'mobile.engineer@example.cn',
    name: '林工',
    role: 'member',
  });
  assert.equal(createdUser.status, 200);

  const hostCred = 'm'.repeat(32);
  const invite = await request('POST', '/v1/invitations', admin);
  const dev = await request('POST', '/v1/enroll', null, {
    invitation: invite.data.invitation, credential: hostCred, name: '总部运维机', address: '192.168.30.10',
  });
  await request('POST', '/v1/heartbeat', hostCred, {
    ready: true,
    address: '192.168.30.10',
    unattended: true,
    displays: [{ index: 0, name: '主屏', width: 1920, height: 1080, primary: true }],
  });

  const grantRes = await request('POST', '/v1/admin/grants', admin, {
    subjectType: 'user',
    subjectID: createdUser.data.id,
    targetType: 'device',
    targetID: dev.data.id,
  });
  assert.equal(grantRes.status, 200);

  // Member signs in on /mobile and provisions their personal mobile controller.
  const web = await activate(base, 'default', createdUser.data.setupToken, 'mobile.engineer@example.cn');
  const provisioned = await web.call('POST', '/v1/me/mobile-controller');
  assert.equal(provisioned.status, 200);
  assert.ok(provisioned.data.key);

  // Mobile controller immediately sees granted devices and can start a session!
  const mobileDevices = await request('GET', '/v1/devices', provisioned.data.key);
  assert.equal(mobileDevices.status, 200);
  assert.equal(mobileDevices.data.length, 1);
  assert.equal(mobileDevices.data[0].name, '总部运维机');
  assert.equal(mobileDevices.data[0].unattended, true);

  // Re-provisioning rotates the key on the same controller record rather than creating duplicates.
  const rotated = await web.call('POST', '/v1/me/mobile-controller');
  assert.equal(rotated.status, 200);
  assert.equal(rotated.data.id, provisioned.data.id);
  assert.notEqual(rotated.data.key, provisioned.data.key);
  const oldKeyAttempt = await request('GET', '/v1/devices', provisioned.data.key);
  assert.equal(oldKeyAttempt.status, 401);

  // Per-installation controllers: a second phone or the PWA no longer signs the first one out.
  const phoneA = await web.call('POST', '/v1/me/mobile-controller', { installationId: 'android-aaaaaaaa', deviceName: 'Pixel 8' });
  assert.equal(phoneA.status, 200);
  assert.notEqual(phoneA.data.id, rotated.data.id);
  assert.equal(phoneA.data.name, '移动端 · Pixel 8');
  assert.equal(phoneA.data.installationId, 'android-aaaaaaaa');
  const phoneB = await web.call('POST', '/v1/me/mobile-controller', { installationId: 'ios-bbbbbbbbbbbb' });
  assert.equal(phoneB.status, 200);
  assert.notEqual(phoneB.data.id, phoneA.data.id);
  const legacyAgain = await web.call('POST', '/v1/me/mobile-controller');
  assert.equal(legacyAgain.status, 200);
  assert.equal(legacyAgain.data.id, rotated.data.id);
  for (const key of [phoneA.data.key, phoneB.data.key, legacyAgain.data.key]) {
    assert.equal((await request('GET', '/v1/devices', key)).status, 200);
  }

  // Signing in again on phone A reuses its controller and rotates only its key.
  const phoneAAgain = await web.call('POST', '/v1/me/mobile-controller', { installationId: 'android-aaaaaaaa', deviceName: 'Pixel 8' });
  assert.equal(phoneAAgain.status, 200);
  assert.equal(phoneAAgain.data.id, phoneA.data.id);
  assert.equal((await request('GET', '/v1/devices', phoneA.data.key)).status, 401);
  assert.equal((await request('GET', '/v1/devices', phoneAAgain.data.key)).status, 200);
  assert.equal((await request('GET', '/v1/devices', phoneB.data.key)).status, 200);
  assert.equal((await request('GET', '/v1/devices', legacyAgain.data.key)).status, 200);

  // Concurrent first sign-ins of one installation converge on a single controller.
  const racing = await Promise.all([1, 2, 3].map(() => web.call('POST', '/v1/me/mobile-controller', { installationId: 'pwa-cccccccc' })));
  assert.deepEqual(racing.map(result => result.status), [200, 200, 200]);
  assert.equal(new Set(racing.map(result => result.data.id)).size, 1);

  // Malformed installation ids are rejected with a readable message.
  const invalid = await web.call('POST', '/v1/me/mobile-controller', { installationId: 'bad id!' });
  assert.equal(invalid.status, 400);
  assert.match(invalid.data.message, /安装标识/);

  // An administrator's disable applies to the installation's controller too.
  const disabled = await request('PATCH', `/v1/admin/controllers/${phoneB.data.id}`, admin, { disabled: true });
  assert.equal(disabled.status, 200);
  const blocked = await web.call('POST', '/v1/me/mobile-controller', { installationId: 'ios-bbbbbbbbbbbb' });
  assert.equal(blocked.status, 403);
  assert.equal(blocked.data.code, 'CONTROLLER_DISABLED');
  assert.equal((await request('GET', '/v1/devices', phoneAAgain.data.key)).status, 200);
});
