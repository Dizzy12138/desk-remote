// Browser end-to-end check of web/viewer.js. Not part of `npm test`: it needs Playwright with Chromium.
//   node test/viewer.browser.mjs [screenshot directory]
// One page signs in at /mobile as a person would. The other stands in for the Mac: it speaks the host side of the
// protocol (rtc-mac/Sources/DeskRTC) with a drawn picture instead of a screen, and records the input it receives.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { admin, startServer } from './helpers.mjs';
import { token } from '../src/util.mjs';

const { chromium } = createRequire(import.meta.url)('playwright');
const shots = process.argv[2];
const cleanups = [];
const { app, base, request } = await startServer({ after: work => cleanups.push(work) });
const browser = await chromium.launch({ args: ['--disable-features=WebRtcHideLocalIpsWithMdns'] });
const errors = [];

async function serveHost(page, host, lease) {
  await page.goto(`${base}/status`);
  await page.evaluate(async ({ host, lease }) => {
    const canvas = document.createElement('canvas');
    canvas.width = 1280;
    canvas.height = 720;
    const context = canvas.getContext('2d');
    let n = 0;
    setInterval(() => {
      context.fillStyle = '#1d4e89';
      context.fillRect(0, 0, 1280, 720);
      context.fillStyle = '#fff';
      context.font = '64px sans-serif';
      context.fillText(`Remote Mac ${n += 1}`, 80, 140);
      context.fillRect((n * 9) % 1280, 400, 90, 90);
    }, 16);
    const pc = new RTCPeerConnection();
    const input = pc.createDataChannel('desk.input.v1', { negotiated: true, id: 0 });
    const sound = pc.createDataChannel('desk.sound.v1', { negotiated: true, id: 2, ordered: false, maxRetransmits: 0 });
    input.binaryType = 'arraybuffer';
    window.received = [];
    const send = kind => input.send(new TextEncoder().encode(JSON.stringify({ kind, x: 0, y: 0, code: 0, flags: 0, delta: 0 })));
    window.allow = () => send('allowed');
    input.onopen = () => send('viewOnly');
    input.onmessage = ({ data }) => window.received.push(JSON.parse(new TextDecoder().decode(data)));
    let sequence = 0;
    setInterval(() => {
      if (sound.readyState !== 'open') return;
      const packet = new DataView(new ArrayBuffer(964));
      packet.setUint32(0, sequence += 1, true);
      for (let i = 0; i < 480; i += 1) packet.setInt16(4 + i * 2, Math.sin(i / 12) * 8000, true);
      sound.send(packet.buffer);
    }, 5);
    pc.addTransceiver(canvas.captureStream(60).getVideoTracks()[0], { direction: 'sendonly' });
    const outgoing = [];
    pc.onicecandidate = ({ candidate }) => {
      if (candidate?.candidate && / udp /i.test(candidate.candidate)) outgoing.push({ kind: 'ice', value: candidate.candidate });
    };
    const offer = await pc.createOffer();
    outgoing.push({ kind: 'offer', value: offer.sdp });
    await pc.setLocalDescription(offer);
    let sent = 0;
    let after = 0;
    window.peer = pc;
    const poll = async () => {
      const response = await fetch(`/v1/host/sessions/${lease}/rtc`, {
        method: 'POST', headers: { authorization: `Bearer ${host}`, 'content-type': 'application/json' },
        body: JSON.stringify({ offset: sent, after, messages: outgoing.slice(sent) }),
      });
      if (!response.ok) { window.ended = response.status; return; }
      const reply = await response.json();
      sent = reply.sent;
      after += reply.messages.length;
      for (const { kind, value } of reply.messages) {
        if (kind === 'answer') await pc.setRemoteDescription({ type: 'answer', sdp: value });
        else await pc.addIceCandidate({ candidate: value, sdpMLineIndex: 0 });
      }
      setTimeout(poll, 50);
    };
    void poll();
  }, { host, lease });
}

const kinds = async page => page.evaluate(() => window.received);

try {
  const password = 'correct horse battery';
  const invited = await request('POST', '/v1/admin/users', admin, { email: 'owner@example.com', name: '测试用户', role: 'owner' });
  assert.equal(invited.status, 200, JSON.stringify(invited.data));
  await request('POST', '/v1/auth/setup', null, { token: invited.data.setupToken, password });
  const host = token();
  const { invitation } = (await request('POST', '/v1/invitations', admin)).data;
  await request('POST', '/v1/enroll', null, { invitation, credential: host, name: '书房的 Mac' });
  await request('POST', '/v1/heartbeat', host, { ready: true, rtc: true, address: null });
  const { code, password: once } = (await request('POST', '/v1/assistance-password', host)).data;

  for (const device of [
    { name: 'desktop', viewport: { width: 1280, height: 800 } },
    { name: 'phone', viewport: { width: 390, height: 844 }, hasTouch: true, isMobile: true },
  ]) {
    const { name, ...options } = device;
    const context = await browser.newContext({ ...options, locale: 'zh-CN', deviceScaleFactor: 2 });
    const page = await context.newPage();
    page.on('pageerror', error => errors.push(`${name}: ${error.message}`));
    page.on('console', message => {
      // The page asks whether someone is signed in; 401 is the expected answer before sign-in.
      if (message.type() === 'error' && !message.location().url.endsWith('/v1/auth/session')) errors.push(`${name}: ${message.text()} ${message.location().url}`);
    });
    await page.goto(`${base}/mobile#code=${code}`);
    await page.fill('#mobile-email', 'owner@example.com');
    await page.fill('#mobile-password', password);
    if (shots) await page.screenshot({ path: `${shots}/${name}-login.png` });
    await page.click('#mobile-sign-in button.primary');
    await page.waitForSelector('#mobile-workspace:not([hidden])');
    assert.equal((await page.inputValue('#mobile-code')).replace(/\D/g, ''), code, 'the link fills in the device code');
    const secret = name === 'desktop' ? once : (await request('POST', '/v1/assistance-password', host)).data.password;
    await page.fill('#mobile-conn-password', secret);
    if (shots) await page.screenshot({ path: `${shots}/${name}-home.png` });
    const started = Date.now();
    await page.click('#mobile-code-form button.primary');
    await page.waitForSelector('#viewer:not([hidden])');
    const { lease } = (await request('GET', '/v1/local-device', host)).data.activeSession;
    const mac = await browser.newPage();
    await serveHost(mac, host, lease);
    await page.waitForFunction(() => document.getElementById('viewer-video').videoWidth > 0, null, { timeout: 15_000 }).catch(async error => {
      const state = await mac.evaluate(() => [window.ended, window.peer.signalingState, window.peer.iceConnectionState, window.peer.iceGatheringState]);
      throw new Error(`no picture: host ${state}, page "${await page.textContent('#mobile-message')}" ${errors}`, { cause: error });
    });
    console.log(`${name}: first picture ${Date.now() - started} ms after connecting`);
    assert.equal(await page.textContent('#viewer-control'), '仅观看');

    // Measured for every press: the hint below the picture comes and goes with the permission.
    const middle = async () => {
      const box = await page.locator('#viewer-video').boundingBox();
      return [box.x + box.width / 2, box.y + box.height / 2];
    };
    const press = async () => (options.hasTouch ? page.touchscreen.tap(...await middle()) : page.mouse.click(...await middle()));
    await press();
    await page.waitForTimeout(200);
    assert.ok((await kinds(mac)).every(item => item.kind === 'quality' || item.kind === 'reset'), 'view-only sends no input');

    await mac.evaluate(() => { window.received = []; window.allow(); });
    await page.waitForFunction(() => document.getElementById('viewer-control').textContent === '可控制');
    await press();
    await mac.waitForFunction(() => window.received.some(item => item.kind === 'up'));
    const down = (await kinds(mac)).find(item => item.kind === 'down');
    assert.ok(Math.abs(down.x - 0.5) < 0.01 && Math.abs(down.y - 0.5) < 0.01 && down.code === 0, JSON.stringify(down));

    if (options.hasTouch) {
      await page.click('#viewer-keyboard');
      await page.click('[data-modifier=command]');
      await page.locator('#viewer-text').pressSequentially('c');
      await mac.waitForFunction(() => window.received.some(item => item.kind === 'keyUp' && item.code === 8));
      assert.equal((await kinds(mac)).find(item => item.kind === 'keyDown').flags, 0x100000);
    } else {
      await page.keyboard.press('Control+c');
      await mac.waitForFunction(() => window.received.some(item => item.kind === 'keyUp' && item.code === 8));
      assert.equal((await kinds(mac)).find(item => item.kind === 'keyDown' && item.code === 8).flags, 0x100000, 'Ctrl+C becomes Command+C');
      await page.mouse.click(...await middle(), { button: 'right' });
      await page.mouse.wheel(0, 120);
      await mac.waitForFunction(() => window.received.some(item => item.kind === 'scroll' && item.delta < 0));
      assert.ok((await kinds(mac)).some(item => item.kind === 'down' && item.code === 1));
    }
    await page.selectOption('#viewer-quality', '3');
    await mac.waitForFunction(() => window.received.some(item => item.kind === 'quality' && item.code === 3));
    await page.click('#viewer-sound');
    await page.waitForSelector('#viewer-sound[aria-pressed=true]');
    await page.waitForFunction(() => /直连 · \d+p · [1-9]\d* FPS/.test(document.getElementById('viewer-status').textContent));
    console.log(`${name}: ${await page.textContent('#viewer-status')}`);
    if (shots) await page.screenshot({ path: `${shots}/${name}-viewer.png` });

    if (options.hasTouch) await page.close({ runBeforeUnload: true });
    else await page.click('#viewer-close');
    const deadline = Date.now() + 3000;
    let active = true;
    while (active && Date.now() < deadline) active = Boolean((await request('GET', '/v1/local-device', host)).data.activeSession);
    assert.ok(!active, `${name}: closing the viewer gives the device back`);
    await mac.close();
    await context.close();
  }
  assert.deepEqual(errors, []);
  console.log('browser viewer: passed');
} finally {
  await browser.close();
  for (const work of cleanups) await work();
}
