// Installs the 2.0 MSI on this Windows PC and uses it both ways, against a real server:
//   1. the unattended service shares this desktop with the web viewer (picture, input, file, hand-back);
//   2. the installed app controls another device, which a browser page stands in for;
//   3. the lock screen stays visible, which only the service can do. Whether it can be operated is not tested: the CI
//      machine asks for Ctrl+Alt+Del, which Windows does not accept from software.
//   node scripts/interop/windows-rtc.mjs <DeskRemote 2.0 msi> <output directory>
// Needs PostgreSQL (DESK_TEST_DATABASE_URL), Chrome, administrator rights, the host name DESK_E2E_HOST pointing here, and
// DESK_E2E_PFX (password "desk"), a certificate for that name which this PC trusts. For throwaway test machines only.
import assert from 'node:assert/strict';
import { execFile, spawn } from 'node:child_process';
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { createServer } from 'node:https';
import { createRequire } from 'node:module';
import { join, resolve } from 'node:path';
import { promisify } from 'node:util';
import { serveHost } from '../../server/test/drawn-host.mjs';
import { admin, startServer } from '../../server/test/helpers.mjs';
import { token } from '../../server/src/util.mjs';

const { chromium } = createRequire(import.meta.url)('playwright');
const [msi, output] = process.argv.slice(2).map(path => resolve(path));
const origin = `https://${process.env.DESK_E2E_HOST}:8443`;
const program = join(process.env.ProgramFiles, 'Desk Remote', 'Desk Remote.exe');
const data = join(process.env.ProgramData, 'DeskRemote');
const cleanups = [];
const sleep = ms => new Promise(done => { setTimeout(done, ms); });
const until = async (what, check, seconds = 30) => {
  const deadline = Date.now() + seconds * 1000;
  for (;;) {
    const value = await check();
    if (value) return value;
    if (Date.now() > deadline) throw new Error(`timed out: ${what}`);
    await sleep(150);
  }
};
// Nothing here may block: the server runs in this process.
const powershell = async (...args) =>
  (await promisify(execFile)('pwsh', ['-NoProfile', '-NonInteractive', ...args], { encoding: 'utf8' })).stdout.trim();
const helpers = () => powershell('-Command',
  "Get-CimInstance Win32_Process -Filter \"Name='DeskRTC.exe'\" | ForEach-Object { \"$($_.SessionId) $((Invoke-CimMethod -InputObject $_ -MethodName GetOwner).User)\" }");

const { app, request } = await startServer({ after: work => cleanups.push(work) }, { publicUrl: origin });
const secure = createServer({ pfx: readFileSync(process.env.DESK_E2E_PFX), passphrase: 'desk' },
  (incoming, response) => app.routing(incoming, response));
await new Promise(done => { secure.listen(8443, '0.0.0.0', done); });

const flags = ['--autoplay-policy=no-user-gesture-required', '--disable-features=WebRtcHideLocalIpsWithMdns'];
const viewers = await chromium.launch({ channel: 'chrome', args: flags });
const visible = await chromium.launch({ channel: 'chrome', headless: false, args: ['--start-fullscreen'] });
let client;
let passed = false;

/** Keeps a full screenshot, and a small copy in the log for when only the log is at hand. */
const keep = async (page, name) => {
  await page.screenshot({ path: join(output, `${name}.png`) });
  const { width } = page.viewportSize() ?? { width: 1280 };
  const small = await page.screenshot({ type: 'jpeg', quality: 45, scale: 'css' });
  if (small.length < 90_000) console.log(`picture ${name} (${width} px wide): data:image/jpeg;base64,${small.toString('base64')}`);
};
/** Share of the received picture that is the red test page. */
const redness = page => page.evaluate(() => {
  const canvas = Object.assign(document.createElement('canvas'), { width: 32, height: 18 });
  const context = canvas.getContext('2d');
  context.drawImage(document.getElementById('viewer-video'), 0, 0, 32, 18);
  const { data: pixels } = context.getImageData(0, 0, 32, 18);
  let red = 0;
  for (let i = 0; i < pixels.length; i += 4) red += pixels[i] > 180 && pixels[i + 1] < 90 && pixels[i + 2] < 90;
  return red / 576;
});
const picture = page => until('a picture', () => page.evaluate(() => {
  const message = document.getElementById('mobile-message');
  return document.getElementById('viewer-video')?.videoWidth > 0 || (message && !message.hidden && `message: ${message.textContent}`);
}), 40).then(result => assert.equal(result, true));

try {
  const password = 'correct horse battery';
  const invited = await request('POST', '/v1/admin/users', admin, { email: 'owner@example.com', name: '测试用户', role: 'owner' });
  await request('POST', '/v1/auth/setup', null, { token: invited.data.setupToken, password });

  // 1. Install with a deployment ticket, as an administrator would. The service enrolls by itself.
  const { invitation } = (await request('POST', '/v1/admin/deployments', admin, { limit: 1 })).data;
  const started = Date.now();
  const install = spawn(`msiexec /i "${msi}" /qn /norestart /l*v "${join(output, 'install.log')}" SERVER="${origin}" TICKET="${invitation}"`,
    { shell: true, stdio: 'inherit' });
  assert.equal(await new Promise(done => { install.on('exit', done); }), 0, 'msiexec');
  console.log(`installed in ${((Date.now() - started) / 1000).toFixed(1)} s`);
  const device = await until('the service to report this PC as ready', async () => {
    const all = (await request('GET', '/v1/admin/devices', admin)).data.devices;
    return all.find(d => d.status === 'ready' && d.rtc);
  }, 90);
  console.log(`service ready after ${((Date.now() - started) / 1000).toFixed(1)} s: version ${device.clientVersion}, unattended ${device.unattended}`);
  assert.equal(await helpers(), '', 'no media process runs while nobody is connected');
  await app.desk.db.query(`INSERT INTO grants (id, org_id, subject_type, subject_id, target_type, target_id, created_at)
    SELECT gen_random_uuid()::text, org_id, 'user', $1, 'device', $2, 0 FROM devices WHERE id = $2`,
    [(await app.desk.db.query("SELECT id FROM users WHERE email = 'owner@example.com'")).rows[0].id, device.id]);

  const desktop = await visible.newPage({ viewport: null });
  await desktop.setContent(`<!doctype html><title>target</title><style>html,body{margin:0;height:100%;background:#e02020}</style><script>
    window.seen = [];
    for (const type of ['mousedown', 'keydown']) addEventListener(type, e => { seen.push({ type, key: e.key, x: e.screenX, y: e.screenY }); e.preventDefault(); });
    </script>`);
  await desktop.bringToFront();

  const page = await viewers.newPage({ viewport: { width: 1280, height: 800 }, locale: 'zh-CN' });
  await page.goto(`${origin}/mobile`);
  await page.fill('#mobile-email', 'owner@example.com');
  await page.fill('#mobile-password', password);
  await page.click('#mobile-sign-in button.primary');
  const open = async () => {
    await until('the device to be free', async () => {
      await page.click('#mobile-refresh-devices').catch(() => {});
      return page.locator('#mobile-device-list button:enabled').count();
    });
    const at = Date.now();
    await page.locator('#mobile-device-list button:enabled').first().click();
    await picture(page);
    return Date.now() - at;
  };
  console.log(`web viewer: picture ${await open()} ms after the click`);
  const [session, owner] = (await helpers()).split(' ');
  console.log(`media process: Windows session ${session}, account ${owner}`);
  assert.equal(owner, 'SYSTEM');
  assert.notEqual(session, '0');
  await until('this desktop in the picture', async () => await redness(page) > 0.6);
  await until('control', async () => await page.textContent('#viewer-control') === '可控制');
  const box = await page.locator('#viewer-video').boundingBox();
  await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
  await page.keyboard.press('KeyK');
  await until('input on this desktop', () => desktop.evaluate(() => seen.some(i => i.type === 'mousedown') && seen.some(i => i.key === 'k')));

  const content = Buffer.alloc(3_000_000, 'desk remote ');
  await page.setInputFiles('#viewer-file-input', { name: '合同 终稿.bin', mimeType: 'application/octet-stream', buffer: content });
  const file = join(data, 'Transfers', '合同 终稿.bin');
  await until('the file', () => existsSync(file) && statSync(file).size === content.length);
  assert.ok(readFileSync(file).equals(content), 'file content');
  console.log('file received intact');
  await keep(page, 'service-host');
  await page.click('#viewer-close');
  await until('the media process to end', async () => await helpers() === '', 10);
  const log = join(data, 'host-service.log');
  assert.ok(!existsSync(log) || !readFileSync(log, 'utf8').includes('无法直连'), 'a normal hang-up is not reported as a network problem');
  console.log('service host: passed');

  // 2. The installed app as the controlling side.
  const other = token();
  const enroll = (await request('POST', '/v1/invitations', admin)).data.invitation;
  await request('POST', '/v1/enroll', null, { invitation: enroll, credential: other, name: '书房的电脑' });
  await request('POST', '/v1/heartbeat', other, { ready: true, rtc: true, address: null });
  const { code, password: once } = (await request('POST', '/v1/assistance-password', other)).data;
  const controller = (await request('POST', '/v1/admin/controller-invitations', admin, { name: '测试控制端' })).data;
  const ui = join(import.meta.dirname, 'windows-ui.ps1');
  client = spawn(program, [controller.link], { stdio: 'ignore' });
  await powershell('-File', ui, '-Action', 'Accept');
  await until('the app to enroll as a controller', async () =>
    (await app.desk.db.query('SELECT count(*)::int AS n FROM controller_invitations WHERE redeemed_by IS NOT NULL')).rows[0].n === 1);
  const clicked = Date.now();
  await powershell('-File', ui, '-Action', 'Connect', '-Code', code, '-Password', once);
  const lease = await until('the session', async () => (await request('GET', '/v1/local-device', other)).data.activeSession?.lease);
  const drawn = await viewers.newPage();
  await serveHost(drawn, origin, other, lease);
  await drawn.waitForFunction(() => window.peer.iceConnectionState === 'connected' || window.peer.iceConnectionState === 'completed', null, { timeout: 40_000 });
  console.log(`app viewer: connected ${Date.now() - clicked} ms after automation began`);
  await drawn.evaluate(() => { window.received = []; return window.allow(); });
  await sleep(1500);
  const screen = join(output, 'app-viewer.jpg');
  await powershell('-File', ui, '-Action', 'Picture', '-Path', screen);
  console.log(`picture app-viewer (1024 px wide): data:image/jpeg;base64,${readFileSync(screen).toString('base64')}`);
  // Real mouse and keyboard on the app's own window.
  await powershell('-File', ui, '-Action', 'Control');
  await until('input on the other computer', () => drawn.evaluate(() => window.received.some(i => i.kind === 'up') &&
    window.received.some(i => i.kind === 'keyDown' && i.code === 8 && i.flags === 0x100000) && window.received.some(i => i.kind === 'keyUp' && i.code === 8)));
  const frames = () => drawn.evaluate(async () => [...(await window.peer.getStats()).values()].find(r => r.type === 'outbound-rtp' && r.kind === 'video')?.framesSent ?? 0);
  assert.ok(await frames() > 60, 'pictures sent');
  await powershell('-File', ui, '-Action', 'Close');
  await until('the app to give the device back', async () => !(await request('GET', '/v1/local-device', other)).data.activeSession, 10);
  assert.equal(client.exitCode, null, 'closing the remote desktop keeps the app running');
  console.log(readFileSync(join(process.env.LOCALAPPDATA, 'DeskRemote', 'connect-timing.log'), 'utf8').trim());
  console.log('app viewer: passed');
  client.kill();

  // 3. The secure desktop.
  await open();
  await until('this desktop again', async () => await redness(page) > 0.3);
  await powershell('-Command', "(Add-Type -PassThru -Name Lock -Namespace Desk -MemberDefinition '[DllImport(\"user32.dll\")] public static extern bool LockWorkStation();')::LockWorkStation()");
  await until('the lock screen in the picture', async () => await redness(page) < 0.05, 25);
  await sleep(1500);
  await keep(page, 'lock-screen');
  await page.keyboard.press('Enter');
  await sleep(2500);
  await keep(page, 'lock-screen-after-key');
  assert.notEqual(await helpers(), '', 'the session survives locking');
  console.log('lock screen visible: passed');
  await page.click('#viewer-close');
  passed = true;
} catch (error) {
  const screen = join(output, 'failed-desktop.jpg');
  await powershell('-File', join(import.meta.dirname, 'windows-ui.ps1'), '-Action', 'Picture', '-Path', screen).catch(() => {});
  if (existsSync(screen)) console.log(`picture failed-desktop (1024 px wide): data:image/jpeg;base64,${readFileSync(screen).toString('base64')}`);
  console.log(`the app ${client?.exitCode == null ? 'is running or was not started' : `exited with ${client.exitCode}`}`);
  for (const browser of [viewers, visible]) {
    for (const context of browser.contexts()) {
      for (const [index, page] of context.pages().entries()) await page.screenshot({ path: join(output, `failed-${index}.png`) }).catch(() => {});
    }
  }
  console.error((await request('GET', '/v1/admin/devices', admin)).data?.devices);
  for (const log of ['host-service.log', 'msi-error.log', 'session-controls.log']) {
    for (const folder of [data, join(process.env.LOCALAPPDATA, 'DeskRemote')]) {
      const path = join(folder, log);
      if (existsSync(path)) console.error(`--- ${path}\n${readFileSync(path, 'utf8').slice(-6000)}`);
    }
  }
  console.error(existsSync(data) ? readdirSync(data) : 'no data folder');
  throw error;
} finally {
  client?.kill();
  await Promise.all([viewers.close(), visible.close()]);
  secure.close();
  secure.closeAllConnections();
  for (const work of cleanups) await work();
}
if (passed) console.log('Windows 2.0 end to end: passed');
