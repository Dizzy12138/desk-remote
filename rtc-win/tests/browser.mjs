// End-to-end check of the real DeskRTC process with the real browser viewer (server/web/viewer.js).
//   node tests/browser.mjs <DeskRTC executable> [screenshot directory]
// On Windows a visible browser window is the desktop being controlled: the viewer must see it, and its clicks and keys
// must arrive there. Elsewhere the helper replays DESK_REPLAY and prints the input it receives.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdtempSync, readdirSync, readFileSync, rmSync } from 'node:fs';
import { createServer } from 'node:http';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';

const { chromium } = createRequire(import.meta.url)('playwright');
const [executable, shots] = process.argv.slice(2);
const windows = process.platform === 'win32';
const channel = process.env.DESK_BROWSER_CHANNEL || undefined;
const web = new URL('../../server/web/', import.meta.url);
const received = mkdtempSync(join(tmpdir(), 'desk-received-'));

const pages = {
  '/': ['text/html', '<!doctype html><video id="v" tabindex="0" autoplay muted playsinline style="width:1280px;height:720px;object-fit:contain;touch-action:none"></video>'],
  '/viewer.js': ['text/javascript', readFileSync(new URL('viewer.js', web))],
  '/files.js': ['text/javascript', readFileSync(new URL('files.js', web))],
  '/sound.js': ['text/javascript', readFileSync(new URL('sound.js', web))],
  '/desktop': ['text/html', `<!doctype html><title>target</title><style>html,body{margin:0;height:100%;background:#e02020;overflow:hidden}
    #box{position:absolute;width:120px;height:120px;background:#fff}</style><div id="box"></div><script>
    window.seen = [];
    for (const type of ['mousedown', 'dblclick', 'contextmenu', 'keydown', 'wheel']) addEventListener(type, e => {
      seen.push({ type, key: e.key, ctrl: e.ctrlKey, shift: e.shiftKey, button: e.button, x: e.screenX, y: e.screenY, dy: e.deltaY });
      e.preventDefault();
    }, { passive: false });
    let n = 0;
    (function draw() { box.style.transform = 'translate(' + (n += 7) % 600 + 'px, 300px)'; requestAnimationFrame(draw); })();</script>`],
};
const server = createServer((request, response) => {
  const [type, body] = pages[request.url] ?? [];
  response.writeHead(type ? 200 : 404, { 'content-type': type ?? 'text/plain' }).end(body);
});
await new Promise(resolve => { server.listen(0, '127.0.0.1', resolve); });
const base = `http://127.0.0.1:${server.address().port}`;

const lines = [];
const options = { args: ['--autoplay-policy=no-user-gesture-required'], channel };
const viewerBrowser = await chromium.launch(options);
const desktopBrowser = windows ? await chromium.launch({ ...options, headless: false, args: ['--start-fullscreen'] }) : null;
let host;
const until = async (what, check, ms = 15_000) => {
  const deadline = Date.now() + ms;
  for (;;) {
    const value = await check();
    if (value) return value;
    if (Date.now() > deadline) throw new Error(`timed out: ${what}`);
    await new Promise(resolve => { setTimeout(resolve, 50); });
  }
};

try {
  const desktop = await desktopBrowser?.newPage({ viewport: null });
  await desktop?.goto(`${base}/desktop`);
  await desktop?.bringToFront();

  host = spawn(executable, ['host', 'session'], {
    env: { ...process.env, DESK_FILE_MB: '10', DESK_RECEIVE_DIR: received },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  const exited = new Promise(resolve => { host.on('exit', resolve); });
  createInterface({ input: host.stderr }).on('line', line => lines.push(line));
  const toViewer = [];
  createInterface({ input: host.stdout }).on('line', line => toViewer.push(JSON.parse(line)));

  const page = await viewerBrowser.newPage({ viewport: { width: 1280, height: 760 } });
  page.on('pageerror', error => lines.push(`page error: ${error.message}`));
  await page.exposeFunction('mailbox', ({ after, messages }) => {
    for (const message of messages) host.stdin.write(`${JSON.stringify(message)}\n`);
    return toViewer.slice(after);
  });
  await page.goto(base);
  const started = Date.now();
  await page.evaluate(async () => {
    const { Viewer } = await import('/viewer.js');
    let sent = 0;
    window.state = {};
    window.viewer = new Viewer({
      video: document.getElementById('v'), lease: 'test', stun: [],
      api: async (path, method, body) => {
        sent = body.offset + body.messages.length;
        return { sent, messages: await window.mailbox(body) };
      },
      onStatus: text => { state.status = text; },
      onControl: allowed => { state.allowed = allowed; },
      onPicture: () => { state.picture = true; },
      onEnd: message => { state.ended = message; },
    });
    void window.viewer.run();
  });
  const state = () => page.evaluate(() => window.state);
  await until('first picture', async () => {
    const { picture, ended } = await state();
    if (ended) throw new Error(`viewer ended: ${ended}`);
    return picture;
  }, 25_000);
  console.log(`first picture after ${Date.now() - started} ms`);
  await until('control', async () => (await state()).allowed);

  if (windows) {
    // The captured desktop is mostly the red page.
    await until('the desktop in the picture', () => page.evaluate(() => {
      const canvas = Object.assign(document.createElement('canvas'), { width: 32, height: 18 });
      const context = canvas.getContext('2d');
      context.drawImage(document.getElementById('v'), 0, 0, 32, 18);
      const { data } = context.getImageData(0, 0, 32, 18);
      let red = 0;
      for (let i = 0; i < data.length; i += 4) red += data[i] > 180 && data[i + 1] < 90 && data[i + 2] < 90;
      return red > 250;
    }));
  }

  const video = await page.locator('#v').boundingBox();
  const middle = [video.x + video.width / 2, video.y + video.height / 2];
  const inputs = async () => (windows ? desktop.evaluate(() => window.seen)
    : lines.filter(line => line.startsWith('input ')).map(line => JSON.parse(line.slice(6))));
  await page.mouse.dblclick(...middle);
  await page.mouse.click(...middle, { button: 'right' });
  await page.mouse.wheel(0, 240);
  await page.keyboard.press('Control+b');
  await page.keyboard.press('Shift+KeyQ');
  await page.keyboard.press('ArrowLeft');
  await until('input', async () => (await inputs()).some(i => i.key === 'ArrowLeft' || i.code === 123));
  const seen = await inputs();
  if (windows) {
    const [width, height] = await desktop.evaluate(() => [screen.width, screen.height]);
    const down = seen.find(i => i.type === 'mousedown');
    assert.ok(Math.abs(down.x - width / 2) <= 3 && Math.abs(down.y - height / 2) <= 3, JSON.stringify({ down, width, height }));
    assert.ok(seen.some(i => i.type === 'dblclick'), 'double click');
    assert.ok(seen.some(i => i.type === 'mousedown' && i.button === 2), 'right click');
    assert.ok(seen.some(i => i.type === 'wheel' && i.dy > 0), 'scrolling down');
    assert.ok(seen.some(i => i.type === 'keydown' && i.key === 'b' && i.ctrl), 'Ctrl+B stays Ctrl+B');
    assert.ok(seen.some(i => i.type === 'keydown' && i.key === 'Q' && i.shift), 'Shift+Q');
  } else {
    assert.ok(seen.some(i => i.kind === 'down' && Math.abs(i.x - 0.5) < 0.01));
    assert.ok(seen.some(i => i.kind === 'keyDown' && i.code === 11 && i.flags === 0x100000));
  }

  // Sound and a file, on their own channels while video runs.
  await page.evaluate(() => window.viewer.setSound(true));
  if (!windows) await until('sound', () => page.evaluate(() => window.viewer.lastSound > 100));
  if (await page.evaluate(() => typeof window.viewer.sendFile === 'function')) {
    const content = Buffer.alloc(700_000, 'desk');
    const result = await page.evaluate(async size => {
      const bytes = new Uint8Array(size).map((_, i) => 'desk'.charCodeAt(i % 4));
      return window.viewer.sendFile(new File([bytes], '测试.bin'));
    }, content.length);
    assert.equal(result, true, 'file accepted');
    assert.deepEqual(readdirSync(received), ['测试.bin']);
    const digest = data => createHash('sha256').update(data).digest('hex');
    assert.equal(digest(readFileSync(join(received, '测试.bin'))), digest(content));
    console.log('file received intact');
  }

  await page.evaluate(() => window.viewer.setQuality(1));
  if (windows) await until('720p', () => page.evaluate(() => Math.min(document.getElementById('v').videoWidth, document.getElementById('v').videoHeight) <= 720), 8000);
  const decoded = () => page.evaluate(() => document.getElementById('v').getVideoPlaybackQuality().totalVideoFrames);
  const [before, at] = [await decoded(), Date.now()];
  await new Promise(resolve => { setTimeout(resolve, 5000); });
  const rate = (await decoded() - before) * 1000 / (Date.now() - at);
  for (const line of lines.filter(l => /encoder|capture|duplication/.test(l))) console.log(line);
  console.log(`${rate.toFixed(1)} pictures per second; ${(await state()).status}`);
  assert.ok(rate > Number(process.env.DESK_MIN_FPS ?? 20), 'picture rate');
  if (shots) await page.screenshot({ path: join(shots, 'rtc-win-viewer.png') });

  // Closing stdin is how the parent ends a session. No key or button may stay down.
  host.stdin.end();
  assert.equal(await Promise.race([exited, new Promise(resolve => { setTimeout(resolve, 5000, 'still running'); })]), 0);
  if (!windows) assert.ok(lines.filter(l => l.startsWith('input ')).at(-1).includes('"reset"'));
  assert.ok(!lines.some(line => line.startsWith('page error')));
  console.log('DeskRTC and the browser viewer: passed');
} catch (error) {
  console.error(lines.slice(-60).join('\n'));
  throw error;
} finally {
  host?.kill();
  await Promise.all([viewerBrowser.close(), desktopBrowser?.close()]);
  server.close();
  rmSync(received, { recursive: true, force: true });
}
