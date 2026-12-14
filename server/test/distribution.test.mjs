import assert from 'node:assert/strict';
import test from 'node:test';
import { activate, admin, startServer } from './helpers.mjs';

function fakeNetwork() {
  const table = new Map();
  let published = [];
  return {
    table,
    get published() { return published; },
    server: 'https://mesh.example.org',
    async publish(_tags, assignments) { published = assignments; },
    async nodes() { return Array.from(table, ([tag, ip]) => ({ tags: [tag], ip })); },
    address(snapshot, tag) { return snapshot.find(node => node.tags.includes(tag))?.ip; },
    async enroll() { return { key: 'ticket', server: this.server }; },
    async removeNodes(tag) { table.delete(tag); },
  };
}

test('deployment tickets default to host-only and emit deep links with QR codes', async context => {
  let now = 2_000_000;
  const { request } = await startServer(context, { now: () => now, publicUrl: 'https://desk.example.cn' });
  const org = (await request('POST', '/v1/platform/organizations', admin, { name: 'Acme', slug: 'acme' })).data;

  const invite = (await request('POST', '/v1/invitations', org.token)).data;
  assert.match(invite.link, /^deskremote:\/\/enroll\?server=https%3A%2F%2Fdesk\.example\.cn&ticket=[A-Za-z0-9_-]+&mode=invite$/);
  assert.match(invite.qr, /^data:image\/svg\+xml;base64,/);

  const deployment = (await request('POST', '/v1/admin/deployments', org.token, { limit: 1 })).data;
  assert.equal(deployment.hostOnly, true);
  assert.match(deployment.link, /^deskremote:\/\/enroll\?server=https%3A%2F%2Fdesk\.example\.cn&ticket=[A-Za-z0-9_-]+&mode=deploy$/);
  assert.match(deployment.qr, /^data:image\/svg\+xml;base64,/);

  const hostId = '11111111-1111-4111-8111-111111111111';
  const hostCred = 'h'.repeat(32);
  const enrolled = await request('POST', '/v1/deploy', null, {
    invitation: deployment.invitation, credential: hostCred, id: hostId, name: 'Finance PC',
  });
  assert.equal(enrolled.status, 200);
  assert.deepEqual(enrolled.data, { id: hostId, hostOnly: true });

  // No controller identity was created for this deployed machine.
  const snapshot = (await request('GET', '/v1/admin/devices', org.token)).data;
  assert.equal(snapshot.devices.length, 1);
  assert.equal(snapshot.controllers.length, 0);
  assert.equal((await request('GET', '/v1/devices', hostCred)).status, 401);

  // A second machine exceeds limit = 1, while the same machine retrying after 24h succeeds idempotently.
  assert.equal((await request('POST', '/v1/deploy', null, {
    invitation: deployment.invitation, credential: 'i'.repeat(32),
    id: '22222222-2222-4222-8222-222222222222', name: 'Other PC',
  })).data.code, 'DEPLOYMENT_INVALID');
  now += 90_000_000;
  assert.equal((await request('POST', '/v1/deploy', null, {
    invitation: deployment.invitation, credential: hostCred, id: hostId, name: 'Finance PC',
  })).status, 200);
  assert.equal((await request('POST', '/v1/deploy', null, {
    invitation: deployment.invitation, credential: 'x'.repeat(32), id: hostId, name: 'Finance PC',
  })).status, 403);
});

test('host consent policy gates network policy and pairing, and hosts can reject or disconnect live sessions', async context => {
  const network = fakeNetwork();
  let now = 10_000_000;
  const { request, base } = await startServer(context, { network, now: () => now });
  const org = (await request('POST', '/v1/platform/organizations', admin, {
    name: 'Acme Corp', slug: 'acme', owner: { email: 'owner@acme.example', name: '张三' },
  })).data;
  const owner = await activate(base, 'acme', org.owner.setupToken, 'owner@acme.example');

  // Bind a personal controller to 张三 and enroll a host device.
  const controllerKey = 'k'.repeat(32);
  const { data: { code: approvalCode } } = await request('POST', '/v1/controller-request', controllerKey, { name: '张三的笔记本' });
  const { data: { id: controllerId } } = await owner.call('POST', '/v1/me/controller-requests/approve', { code: approvalCode });
  const { data: { tag: controllerTag } } = await request('GET', '/v1/network/controller', controllerKey);
  network.table.set(controllerTag, '100.64.0.51');

  const hostCred = 'c'.repeat(32);
  const { data: { invitation } } = await owner.call('POST', '/v1/invitations');
  const { data: { id: deviceId } } = await request('POST', '/v1/enroll', null, { invitation, credential: hostCred, name: 'CEO Mac' });
  const { data: { tag: hostTag } } = await request('GET', '/v1/network/host', hostCred);
  network.table.set(hostTag, '100.64.0.50');
  await request('POST', '/v1/heartbeat', hostCred, {
    ready: true, address: '100.64.0.50', platform: 'macos', clientVersion: '0.7.0',
  });
  await owner.call('POST', '/v1/admin/grants', {
    subjectType: 'user', subjectID: org.owner.id, targetType: 'device', targetID: deviceId,
  });
  assert.equal(network.published.length, 0);

  // With host consent even a requested lease has no network grant until approval.
  assert.equal((await owner.call('PATCH', '/v1/admin/organization', { requireHostConsent: true })).status, 200);
  assert.equal((await owner.call('GET', '/v1/admin/organization')).data.requireHostConsent, true);
  assert.equal(network.published.length, 0);

  // 1) Rejection flow.
  const first = await request('POST', `/v1/devices/${deviceId}/session`, controllerKey);
  assert.equal(first.status, 200);
  assert.equal(first.data.state, 'pending');
  assert.equal(first.data.address, undefined);
  assert.equal(network.published.length, 0);
  assert.equal((await request('PATCH', `/v1/sessions/${first.data.lease}`, controllerKey)).status, 409);

  const hostPending = (await request('GET', '/v1/local-device', hostCred)).data;
  assert.equal(hostPending.pendingSession.lease, first.data.lease);
  assert.equal(hostPending.pendingSession.controllerName, '张三（张三的笔记本）');
  assert.equal(hostPending.pendingSession.controllerOrgName, 'Acme Corp');
  assert.equal(hostPending.activeSession, null);

  assert.equal((await request('POST', `/v1/host/sessions/${first.data.lease}/decision`, hostCred, { approve: false })).status, 200);
  const rejected = await request('GET', `/v1/sessions/${first.data.lease}`, controllerKey);
  assert.equal(rejected.status, 403);
  assert.equal(rejected.data.code, 'SESSION_REJECTED');

  // 2) Consent timeout flow.
  now += 1_000;
  const second = (await request('POST', `/v1/devices/${deviceId}/session`, controllerKey)).data;
  now += 61_000;
  const timedOut = await request('GET', `/v1/sessions/${second.lease}`, controllerKey);
  assert.equal(timedOut.status, 409);
  assert.equal(timedOut.data.code, 'CONSENT_TIMEOUT');

  // 3) Approval + host one-click disconnect flow.
  const third = (await request('POST', `/v1/devices/${deviceId}/session`, controllerKey)).data;
  assert.equal((await request('GET', `/v1/sessions/${third.lease}`, controllerKey)).data.state, 'pending');
  assert.equal((await request('GET', '/v1/pairing', hostCred)).data.job, null);
  assert.equal((await request('POST', `/v1/host/sessions/${third.lease}/decision`, hostCred, { approve: true })).status, 200);
  assert.deepEqual(network.published.map(row => ({ ...row })), [{ controller: controllerId, device: deviceId }]);

  const active = (await request('GET', `/v1/sessions/${third.lease}`, controllerKey)).data;
  assert.equal(active.state, 'active');
  assert.equal(active.address, '100.64.0.50');
  assert.match(active.pin, /^\d{4}$/);
  assert.equal((await request('GET', '/v1/pairing', hostCred)).data.job.pin, active.pin);

  const hostActive = (await request('GET', '/v1/local-device', hostCred)).data;
  assert.equal(hostActive.pendingSession, null);
  assert.equal(hostActive.activeSession.lease, third.lease);
  assert.equal(hostActive.activeSession.controllerName, '张三（张三的笔记本）');

  // Controlled host clicks "Disconnect now".
  now += 5_000;
  assert.equal((await request('DELETE', `/v1/host/sessions/${third.lease}`, hostCred)).status, 200);
  assert.equal(network.published.length, 0);
  const disconnected = await request('GET', `/v1/sessions/${third.lease}`, controllerKey);
  assert.equal(disconnected.status, 409);
  assert.equal(disconnected.data.code, 'SESSION_DISCONNECTED');

  const { sessions } = (await owner.call('GET', '/v1/admin/sessions')).data;
  assert.deepEqual(sessions.map(item => item.endReason), ['host-disconnected', 'consent-timeout', 'host-rejected']);
});

test('a failed consent policy publication frees the host and withdraws its pairing PIN immediately', async context => {
  const network = fakeNetwork();
  network.publish = async (_tags, assignments) => {
    if (assignments.length) throw new Error('mock policy service unavailable');
  };
  const { request } = await startServer(context, { network });
  await request('PATCH', '/v1/admin/organization', admin, { requireHostConsent: true });
  const credential = 'h'.repeat(32);
  const { data: { invitation } } = await request('POST', '/v1/invitations', admin);
  const { data: host } = await request('POST', '/v1/enroll', null, { invitation, credential, name: 'Host' });
  const { data: ctrl } = await request('POST', '/v1/admin/controllers', admin, { name: 'Controller' });
  await request('PATCH', `/v1/admin/controllers/${ctrl.id}`, admin, { deviceIDs: [host.id] });
  network.table.set(`tag:desk-host-${host.id}`, '100.64.0.20');
  network.table.set(`tag:desk-controller-${ctrl.id}`, '100.64.0.21');
  await request('POST', '/v1/heartbeat', credential, { ready: true, address: '100.64.0.20' });
  const start = () => request('POST', `/v1/devices/${host.id}/session`, ctrl.key);
  const { data: { lease } } = await start();
  const approval = await request('POST', `/v1/host/sessions/${lease}/decision`, credential, { approve: true });
  assert.equal(approval.data.code, 'NETWORK_SYNC_FAILED');
  assert.equal((await request('GET', '/v1/pairing', credential)).data.job, null);
  assert.equal((await request('GET', '/v1/local-device', credential)).data.activeSession, null);
  assert.equal((await request('GET', `/v1/sessions/${lease}`, ctrl.key)).status, 409);
  assert.equal((await start()).data.state, 'pending');
});

test('client version discovery, Sparkle appcast, minimum version enforcement and accessibility health', async context => {
  const { request, base } = await startServer(context, {
    publicUrl: 'https://desk.example.cn',
    clientReleases: {
      enabled: true,
      latestVersion: '0.8.0',
      minVersion: '0.7.0',
      macosDownloadUrl: 'https://downloads.desk.example.cn/DeskRemote-0.8.0.pkg',
      windowsDownloadUrl: 'https://downloads.desk.example.cn/DeskRemote-0.8.0-x64.msi',
      sparkleEdSignature: 'ed25519sig==',
      macosDownloadLength: 52428800,
      releaseNotes: '签名安装包与运行时登记',
    },
  });

  const outdated = await request('GET', '/v1/client/version?platform=macos&version=0.6.0');
  assert.equal(outdated.status, 200);
  assert.equal(outdated.data.updateAvailable, true);
  assert.equal(outdated.data.forceUpdate, true);
  assert.equal(outdated.data.downloadUrl, 'https://downloads.desk.example.cn/DeskRemote-0.8.0.pkg');
  assert.equal(outdated.data.feedUrl, 'https://desk.example.cn/v1/client/appcast.xml');

  const compatible = await request('GET', '/v1/client/version?platform=windows&version=0.7.0');
  assert.equal(compatible.data.updateAvailable, true);
  assert.equal(compatible.data.forceUpdate, false);
  assert.equal(compatible.data.downloadUrl, 'https://downloads.desk.example.cn/DeskRemote-0.8.0-x64.msi');

  const current = await request('GET', '/v1/client/version?platform=macos&version=0.8.0');
  assert.equal(current.data.updateAvailable, false);
  assert.equal(current.data.forceUpdate, false);

  const appcast = await fetch(`${base}/v1/client/appcast.xml`);
  assert.equal(appcast.status, 200);
  assert.match(appcast.headers.get('content-type'), /application\/rss\+xml/);
  const xml = await appcast.text();
  assert.match(xml, /sparkle:version>0\.8\.0</);
  assert.match(xml, /sparkle:edSignature="ed25519sig=="/);
  assert.match(xml, /DeskRemote-0\.8\.0\.pkg/);

  // Heartbeat records platform, clientVersion and accessibility-permission healthReason.
  const hostCred = 'h'.repeat(32);
  const { data: { invitation } } = await request('POST', '/v1/invitations', admin);
  const { data: { id: deviceId } } = await request('POST', '/v1/enroll', null, { invitation, credential: hostCred, name: 'Studio Mac' });
  const hb = await request('POST', '/v1/heartbeat', hostCred, {
    ready: false, address: '100.64.0.99', healthReason: 'accessibility-permission', platform: 'macos', clientVersion: '0.7.0',
  });
  assert.equal(hb.status, 200);
  const { devices: [device] } = (await request('GET', '/v1/admin/devices', admin)).data;
  assert.equal(device.platform, 'macos');
  assert.equal(device.clientVersion, '0.7.0');
  assert.equal(device.statusDetail, '被控端缺少辅助功能权限');
  assert.equal(device.statusReason, 'accessibility-permission');

  // Session endpoints reject outdated clients with 426 UPGRADE_REQUIRED.
  const controller = (await request('POST', '/v1/admin/controllers', admin, { name: 'Old Client' })).data;
  await request('PATCH', `/v1/admin/controllers/${controller.id}`, admin, { deviceIDs: [deviceId] });
  const blocked = await request('POST', `/v1/devices/${deviceId}/session`, controller.key, undefined, {
    'x-desk-client-version': '0.6.5',
  });
  assert.equal(blocked.status, 426);
  assert.equal(blocked.data.code, 'UPGRADE_REQUIRED');
  assert.equal(blocked.data.minVersion, '0.7.0');

  // A personal controller running on an enrolled host shares that host's tailscaled node tag.
  const bound = await request('POST', '/v1/network/controller/bind-host', controller.key, {
    deviceCredential: hostCred,
  });
  assert.equal(bound.status, 200);
  assert.equal(bound.data.hostDeviceID, deviceId);
  assert.equal(bound.data.tag, `tag:desk-host-${deviceId}`);
});

test('Windows updates select the installed format while legacy requests retain their download URL', async context => {
  const { clientReleasesFromEnvironment } = await import('../src/releases.mjs');
  const exe = 'https://downloads.example.org/DeskRemote.EXE?version=1.0.2';
  const msi = 'https://downloads.example.org/DeskRemote-x64.msi';
  const legacy = 'https://downloads.example.org/current.msi';
  const clientReleases = clientReleasesFromEnvironment({
    DESK_CLIENT_LATEST_VERSION: '1.0.2', DESK_CLIENT_MIN_VERSION: '1.0.0',
    DESK_WINDOWS_DOWNLOAD_URL: legacy,
    DESK_WINDOWS_EXE_DOWNLOAD_URL: exe, DESK_WINDOWS_MSI_DOWNLOAD_URL: msi,
  }, '1.0.1');
  const { request } = await startServer(context, { clientReleases });
  const query = '/v1/client/version?platform=windows&version=1.0.1';
  for (const [suffix, expected] of [['', legacy], ['&package=exe', exe], ['&package=msi', msi]]) {
    const { status, data } = await request('GET', query + suffix);
    assert.equal(status, 200);
    assert.equal(data.downloadUrl, expected);
    assert.equal(data.feedUrl, expected);
    assert.equal(data.latestVersion, '1.0.2');
    assert.equal(data.updateAvailable, true);
    assert.equal(data.forceUpdate, false);
  }
  assert.equal((await request('GET', query + '&package=zip')).status, 400);
  assert.equal((await request('GET', '/v1/client/version?platform=macos&package=exe')).status, 400);
});

test('a missing Windows channel never offers the other format or weakens mandatory upgrades', async context => {
  const legacy = 'https://downloads.example.org/legacy.msi';
  const { request } = await startServer(context, { clientReleases: {
    latestVersion: '1.0.2', minVersion: '1.0.1', windowsDownloadUrl: legacy,
  } });
  const query = '/v1/client/version?platform=windows&package=';
  const msi = (await request('GET', query + 'msi&version=1.0.1')).data;
  assert.equal(msi.downloadUrl, legacy);
  assert.equal(msi.updateAvailable, true);
  for (const old of [true, false]) {
    const { data } = await request('GET', query + 'exe&version=' + (old ? '1.0.0' : '1.0.1'));
    assert.equal(data.updateAvailable, false);
    assert.equal(data.downloadUrl, null);
    assert.equal(data.feedUrl, null);
    assert.equal(data.forceUpdate, old);
  }
});

test('disabled optional Windows updates retain matching mandatory upgrades', async context => {
  const exe = 'https://downloads.example.org/current.exe';
  const { request } = await startServer(context, { clientReleases: {
    enabled: false, latestVersion: '1.0.2', minVersion: '1.0.1', windowsExeDownloadUrl: exe,
  } });
  const query = '/v1/client/version?platform=windows&package=exe&version=';
  const optional = (await request('GET', query + '1.0.1')).data;
  assert.equal(optional.updateAvailable, false);
  assert.equal(optional.downloadUrl, null);
  const mandatory = (await request('GET', query + '1.0.0')).data;
  assert.equal(mandatory.forceUpdate, true);
  assert.equal(mandatory.downloadUrl, exe);
  assert.equal(mandatory.feedUrl, null);
});
