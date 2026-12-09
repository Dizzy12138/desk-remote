import assert from 'node:assert/strict';
import { createHash, randomUUID } from 'node:crypto';
import { mkdtemp, readdir, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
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
  const { request, base } = await startServer(context, { network: net });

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
      clipboard: true,
      fileTransfer: true,
      maxFileTransferMb: 50,
      privacyScreen: true,
      remoteLock: true,
      resumableUpload: true,
    });

    const startedPush = await hostSse.next();
    assert.equal(startedPush.event, 'update');
    assert.equal(startedPush.data.localDevice.activeSession.displayIndex, 1);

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

test('bidirectional session clipboard sync, SSE push, participant isolation, and DLP policy enforcement', async context => {
  const { request, base } = await startServer(context);

  const hostCred = 'd'.repeat(32);
  const outsiderCred = 'o'.repeat(32);
  const invite1 = await request('POST', '/v1/invitations', admin);
  const dev1 = await request('POST', '/v1/enroll', null, {
    invitation: invite1.data.invitation, credential: hostCred, name: 'Host-1', address: '192.168.10.5',
  });
  const invite2 = await request('POST', '/v1/invitations', admin);
  await request('POST', '/v1/enroll', null, {
    invitation: invite2.data.invitation, credential: outsiderCred, name: 'Outsider-Host', address: '192.168.10.6',
  });
  await request('POST', '/v1/heartbeat', hostCred, { ready: true, address: '192.168.10.5' });

  const ctrl = await request('POST', '/v1/admin/controllers', admin, { name: 'Ctrl-1' });
  const outsiderCtrl = await request('POST', '/v1/admin/controllers', admin, { name: 'Ctrl-Outsider' });
  await request('PATCH', `/v1/admin/controllers/${ctrl.data.id}`, admin, { deviceIDs: [dev1.data.id] });

  const session = await request('POST', `/v1/devices/${dev1.data.id}/session`, ctrl.data.key);
  assert.equal(session.status, 200);
  const lease = session.data.lease;

  const hostSse = await openSseClient(`${base}/v1/host/events`, hostCred);
  const ctrlSse = await openSseClient(`${base}/v1/controller/events?lease=${lease}`, ctrl.data.key);
  try {
    await hostSse.next(); // initial snapshot
    await ctrlSse.next(); // initial session

    // Unrelated host or controller tokens cannot access this session's clipboard!
    const badCtrl = await request('GET', `/v1/sessions/${lease}/clipboard`, outsiderCtrl.data.key);
    assert.equal(badCtrl.status, 403);
    assert.equal(badCtrl.data.code, 'SESSION_FORBIDDEN');
    const badHost = await request('POST', `/v1/sessions/${lease}/clipboard`, outsiderCred, { text: 'steal' });
    assert.equal(badHost.status, 403);

    // Controller pushes clipboard -> host receives SSE notification and pulls text.
    const push1 = await request('POST', `/v1/sessions/${lease}/clipboard`, ctrl.data.key, { text: '你好，远端剪贴板！' });
    assert.equal(push1.status, 200);
    assert.equal(push1.data.sequence, 1);
    assert.equal(push1.data.direction, 'controller-to-host');

    const hostClipPush = await hostSse.next();
    assert.equal(hostClipPush.data.type, 'clipboard-updated');
    assert.equal(hostClipPush.data.sequence, 1);

    const hostRead = await request('GET', `/v1/sessions/${lease}/clipboard`, hostCred);
    assert.equal(hostRead.status, 200);
    assert.equal(hostRead.data.text, '你好，远端剪贴板！');
    assert.equal(hostRead.data.sequence, 1);

    // Deduplicated ?after=1 returns unchanged: true.
    const dupRead = await request('GET', `/v1/sessions/${lease}/clipboard?after=1`, hostCred);
    assert.equal(dupRead.status, 200);
    assert.equal(dupRead.data.unchanged, true);

    // Host pushes clipboard -> controller receives SSE notification on /v1/controller/events!
    const push2 = await request('POST', `/v1/sessions/${lease}/clipboard`, hostCred, { text: '来自被控端的报错日志' });
    assert.equal(push2.status, 200);
    assert.equal(push2.data.sequence, 2);
    assert.equal(push2.data.direction, 'host-to-controller');

    const ctrlClipPush = await ctrlSse.next();
    assert.equal(ctrlClipPush.event, 'update');
    assert.equal(ctrlClipPush.data.type, 'clipboard-updated');
    assert.equal(ctrlClipPush.data.sequence, 2);

    const ctrlRead = await request('GET', `/v1/sessions/${lease}/clipboard?after=1`, ctrl.data.key);
    assert.equal(ctrlRead.status, 200);
    assert.equal(ctrlRead.data.text, '来自被控端的报错日志');

    // Organization admin disables allowClipboard via DLP setting -> immediate 403 CLIPBOARD_DISABLED.
    const dlpOff = await request('PATCH', '/v1/admin/organization', admin, { allowClipboard: false });
    assert.equal(dlpOff.status, 200);
    const blockedPush = await request('POST', `/v1/sessions/${lease}/clipboard`, ctrl.data.key, { text: 'blocked' });
    assert.equal(blockedPush.status, 403);
    assert.equal(blockedPush.data.code, 'CLIPBOARD_DISABLED');
  } finally {
    hostSse.close();
    ctrlSse.close();
  }
});

test('SHA-256 verified streaming file transfer, path traversal sanitization, DLP quota/toggle, audit & spool cleanup', async context => {
  const spoolDir = await mkdtemp(join(tmpdir(), 'desk-test-spool-'));
  context.after(async () => {
    await rm(spoolDir, { recursive: true, force: true });
  });
  const { request, base } = await startServer(context, { fileSpoolDir: spoolDir });

  // Configure maxFileTransferMb = 1 MB for quota testing.
  const policyRes = await request('PATCH', '/v1/admin/organization', admin, { maxFileTransferMb: 1 });
  assert.equal(policyRes.status, 200);

  const hostCred = 'f'.repeat(32);
  const invite = await request('POST', '/v1/invitations', admin);
  const dev = await request('POST', '/v1/enroll', null, {
    invitation: invite.data.invitation, credential: hostCred, name: 'File-Host', address: '192.168.20.9',
  });
  await request('POST', '/v1/heartbeat', hostCred, { ready: true, address: '192.168.20.9' });
  const ctrl = await request('POST', '/v1/admin/controllers', admin, { name: 'File-Ctrl' });
  await request('PATCH', `/v1/admin/controllers/${ctrl.data.id}`, admin, { deviceIDs: [dev.data.id] });

  const session = await request('POST', `/v1/devices/${dev.data.id}/session`, ctrl.data.key);
  assert.equal(session.status, 200);
  const lease = session.data.lease;
  assert.equal(session.data.capabilities.maxFileTransferMb, 1);

  const payload = Buffer.from('Desk Remote H6 安全文件传输与 SHA-256 完整性校验测试内容\n', 'utf8');
  const sha = createHash('sha256').update(payload).digest('hex');

  // 1. Checksum mismatch is rejected and leaves no orphan file.
  const badShaRes = await fetch(`${base}/v1/sessions/${lease}/files`, {
    method: 'POST',
    headers: {
      authorization: `Bearer ${ctrl.data.key}`,
      'content-type': 'application/octet-stream',
      'x-desk-file-name': encodeURIComponent('report.txt'),
      'x-desk-sha256': '0'.repeat(64),
    },
    body: payload,
  });
  assert.equal(badShaRes.status, 400);
  assert.equal((await badShaRes.json()).code, 'FILE_CHECKSUM_MISMATCH');

  // 2. Upload with path-traversal attempt `../../etc/诊断报告.txt` -> sanitized to `诊断报告.txt` & verified!
  const uploadRes = await fetch(`${base}/v1/sessions/${lease}/files`, {
    method: 'POST',
    headers: {
      authorization: `Bearer ${ctrl.data.key}`,
      'content-type': 'application/octet-stream',
      'x-desk-file-name': encodeURIComponent('../../etc/诊断报告.txt'),
      'x-desk-sha256': sha,
    },
    body: payload,
  });
  assert.equal(uploadRes.status, 200);
  const uploaded = await uploadRes.json();
  assert.equal(uploaded.name, '诊断报告.txt');
  assert.equal(uploaded.sha256, sha);
  assert.equal(uploaded.size, payload.length);
  assert.equal(uploaded.direction, 'controller-to-host');

  // 3. Host lists and downloads the file, verifying exact bytes and X-Desk-SHA256 header.
  const listed = await request('GET', `/v1/sessions/${lease}/files`, hostCred);
  assert.equal(listed.status, 200);
  assert.equal(listed.data.files.length, 1);
  assert.equal(listed.data.files[0].name, '诊断报告.txt');

  const downloadRes = await fetch(`${base}/v1/sessions/${lease}/files/${uploaded.id}`, {
    headers: { authorization: `Bearer ${hostCred}` },
  });
  assert.equal(downloadRes.status, 200);
  assert.equal(downloadRes.headers.get('x-desk-sha256'), sha);
  assert.deepEqual(Buffer.from(await downloadRes.arrayBuffer()), payload);

  // 4. Oversized upload (> 1 MB policy cap) returns 413 FILE_TOO_LARGE.
  const bigBuffer = Buffer.alloc(1024 * 1024 + 64, 0x61);
  const tooBigRes = await fetch(`${base}/v1/sessions/${lease}/files`, {
    method: 'POST',
    headers: {
      authorization: `Bearer ${hostCred}`,
      'content-type': 'application/octet-stream',
      'x-desk-file-name': 'oversized.bin',
    },
    body: bigBuffer,
  });
  assert.equal(tooBigRes.status, 413);
  assert.equal((await tooBigRes.json()).code, 'FILE_TOO_LARGE');

  // 5. Audit trail recorded `session.file-transfer` with SHA-256 and sanitized file name.
  const auditRes = await request('GET', '/v1/admin/audit?limit=10', admin);
  assert.equal(auditRes.status, 200);
  const transferAudit = auditRes.data.events.find(e => e.action === 'session.file-transfer');
  assert.ok(transferAudit);
  assert.equal(transferAudit.detail.fileName, '诊断报告.txt');
  assert.equal(transferAudit.detail.sha256, sha);

  // 6. Disabling allowFileTransfer blocks downloads/uploads with 403 FILE_TRANSFER_DISABLED.
  await request('PATCH', '/v1/admin/organization', admin, { allowFileTransfer: false });
  const blockedList = await request('GET', `/v1/sessions/${lease}/files`, hostCred);
  assert.equal(blockedList.status, 403);
  assert.equal(blockedList.data.code, 'FILE_TRANSFER_DISABLED');

  // 7. Ending the session immediately purges the session's spool directory on disk!
  const beforeEntries = await readdir(spoolDir);
  assert.ok(beforeEntries.includes(lease));
  const released = await request('DELETE', `/v1/sessions/${lease}`, ctrl.data.key);
  assert.equal(released.status, 200);
  const afterEntries = await readdir(spoolDir);
  assert.ok(!afterEntries.includes(lease));
});

test('mobile web workspace PWA assets and personal mobile controller provisioning follow user grants', async context => {
  const { request, base } = await startServer(context);

  // Mobile workspace HTML, JS, and PWA manifest are served with strict CSP headers.
  const htmlRes = await fetch(`${base}/mobile`);
  assert.equal(htmlRes.status, 200);
  assert.match(htmlRes.headers.get('content-security-policy') ?? '', /manifest-src 'self'/);
  assert.match(await htmlRes.text(), /Desk Remote · 移动控制工作台/);

  const jsRes = await fetch(`${base}/mobile/app.js`);
  assert.equal(jsRes.status, 200);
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
});
