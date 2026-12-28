import { createHash, randomBytes } from 'node:crypto';
import assert from 'node:assert/strict';
import test from 'node:test';
import { admin, startServer } from './helpers.mjs';
import { token } from '../src/util.mjs';
import { action, characterKey, directCandidate, modifiers, normalize, readSound, remoteCode, remoteFlags } from '../web/viewer.js';
import { Sha256 } from '../web/files.js';

test('browser input matches the Mac host protocol', () => {
  // The host decodes a fixed structure of at most 512 bytes, so no field may be missing.
  assert.deepEqual(Object.keys(action('move')).sort(), ['code', 'delta', 'flags', 'kind', 'x', 'y']);
  assert.ok(JSON.stringify(action('scroll', { x: 1 / 3, y: 2 / 3, flags: 0x1e0000, delta: -500 })).length < 512);
  assert.equal(remoteCode('KeyA', true), 0);
  assert.equal(remoteCode('MetaLeft', true), 55);
  assert.equal(remoteCode('ControlLeft', false), 55, 'Ctrl acts as Command on other keyboards');
  assert.equal(remoteCode('BrowserBack', true), null);
  const copy = { ctrlKey: true, metaKey: false, altKey: false, shiftKey: false };
  assert.equal(remoteFlags(copy, false), modifiers.command);
  assert.equal(remoteFlags(copy, true), modifiers.control);
  assert.deepEqual(characterKey('a'), { code: 0, flags: 0 });
  assert.deepEqual(characterKey('A'), { code: 0, flags: modifiers.shift });
  assert.deepEqual(characterKey('?'), { code: 44, flags: modifiers.shift });
  assert.equal(characterKey('中'), null);
});

test('pointer positions exclude the letterbox', () => {
  const rect = { left: 100, top: 50, width: 1600, height: 1000 }; // the 16:9 picture is 900 high, with 50 above
  assert.deepEqual(normalize(900, 550, rect, 1920, 1080), { x: 0.5, y: 0.5 });
  assert.deepEqual(normalize(100, 100, rect, 1920, 1080), { x: 0, y: 0 });
  assert.equal(normalize(900, 99, rect, 1920, 1080), null);
  assert.equal(normalize(900, 550, rect, 0, 0), null);
});

test('only direct UDP candidates and fresh sound packets are accepted', () => {
  assert.ok(directCandidate('candidate:1 1 udp 5 a1b2.local 4567 typ host generation 0'));
  assert.ok(directCandidate('candidate:1 1 UDP 5 192.0.2.1 4567 typ srflx raddr 0.0.0.0 rport 0'));
  for (const line of ['', 'candidate:1 1 tcp 5 192.0.2.1 9 typ host', 'candidate:1 1 udp 5 192.0.2.1 4567 typ relay',
    'candidate:1 2 udp 5 192.0.2.1 4567 typ host']) assert.ok(!directCandidate(line), line);
  const packet = new ArrayBuffer(12);
  const view = new DataView(packet);
  view.setUint32(0, 0xffffffff, true);
  view.setInt16(4, -32768, true);
  view.setInt16(6, 16384, true);
  const sound = readSound(packet, null);
  assert.equal(sound.sequence, 0xffffffff);
  assert.deepEqual([...sound.samples], [-1, 0.5, 0, 0]);
  assert.equal(readSound(packet, 0xffffffff), null, 'a repeated packet is dropped');
  view.setUint32(0, 0, true);
  assert.ok(readSound(packet, 0xffffffff), 'the sequence number may wrap');
  assert.equal(readSound(new ArrayBuffer(6), null), null);
});

test('sessions carry the configured STUN servers and the host learns which controller is connected', async t => {
  await assert.rejects(startServer(t, { stunUrls: ['turn:relay.example.cn:3478'] }), /DESK_STUN_URLS/);
  const stun = ['stun:stun.example.cn:3478'];
  const { base, request } = await startServer(t, { stunUrls: stun });
  const host = token();
  const { invitation } = (await request('POST', '/v1/invitations', admin)).data;
  const { id } = (await request('POST', '/v1/enroll', null, { invitation, credential: host, name: 'Mac' })).data;
  const viewer = (await request('POST', '/v1/admin/controllers', admin, { name: 'Phone' })).data;
  await request('PATCH', `/v1/admin/controllers/${viewer.id}`, admin, { deviceIDs: [id] });
  await request('POST', '/v1/heartbeat', host, { ready: true, rtc: true, address: null });
  assert.equal((await request('GET', '/v1/devices', viewer.key)).data[0].rtc, true);
  const started = (await request('POST', `/v1/devices/${id}/session`, viewer.key, {}, { 'x-desk-transport': 'rtc2' })).data;
  assert.deepEqual(started.stun, stun);
  assert.deepEqual((await request('GET', `/v1/sessions/${started.lease}`, viewer.key)).data.stun, stun);
  const { activeSession } = (await request('GET', '/v1/local-device', host)).data;
  assert.deepEqual(activeSession.stun, stun);
  assert.equal(activeSession.controllerID, viewer.id);
  assert.equal(activeSession.external, false);
  for (const path of ['/mobile', '/mobile/app.js', '/mobile/panel.js', '/mobile/files.js', '/mobile/viewer.js', '/mobile/sound.js']) {
    assert.equal((await fetch(base + path)).status, 200, path);
  }
});

test('incremental SHA-256 agrees with Node for every block boundary', () => {
  const data = randomBytes(1000);
  for (const length of [0, 1, 55, 56, 63, 64, 65, 119, 120, 128, 1000]) {
    for (const step of [1, 13, 64, 1000]) {
      const hash = new Sha256();
      for (let at = 0; at < length; at += step) hash.update(data.subarray(at, Math.min(length, at + step)));
      assert.equal(Buffer.from(hash.digest()).toString('hex'), createHash('sha256').update(data.subarray(0, length)).digest('hex'), `${length}/${step}`);
    }
  }
});
