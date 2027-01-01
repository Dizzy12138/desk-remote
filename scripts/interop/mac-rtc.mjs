// Installs the 2.0 package on this Mac and uses it, against a real server:
//   1. upgrade over an older installation with an enrolled agent, then check what is on disk;
//   2. the screen permission: which program macOS asks about;
//   3. this Mac shared with the web viewer (picture, mouse, keyboard);
//   4. the installed app as the controlling side, connected to this Mac's own agent with the real media program on both ends.
//   5. uninstall.
//   node scripts/interop/mac-rtc.mjs <Desk Remote 2.0 pkg> <output directory>
// Changes system privacy settings and /Applications. For throwaway CI machines only.
import assert from 'node:assert/strict';
import { execFile, spawn } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { createRequire } from 'node:module';
import { homedir } from 'node:os';
import { join, resolve } from 'node:path';
import { promisify } from 'node:util';
import { admin, startServer } from '../../server/test/helpers.mjs';

if (process.env.GITHUB_ACTIONS !== 'true') throw new Error('This changes system settings; it only runs on CI machines.');
const { chromium } = createRequire(import.meta.url)('playwright');
const [pkg, output] = process.argv.slice(2).map(path => resolve(path));
const bundle = '/Applications/Desk Remote.app';
const support = join(homedir(), 'Library/Application Support/DeskRemote');
const agent = join(support, 'desk-agent');
const service = `gui/${process.getuid()}/local.deskremote.agent`;
const networkJob = '/Library/LaunchDaemons/local.deskremote.network.plist';
const uninstaller = '/Library/PrivilegedHelperTools/local.deskremote.maintenance';
const cleanups = [];
const sleep = ms => new Promise(done => { setTimeout(done, ms); });
// Nothing here may block: the server runs in this process.
const run = async (file, args, env = {}) => (await promisify(execFile)(file, args, {
  encoding: 'utf8', maxBuffer: 64e6, timeout: 120_000, env: { ...process.env, ...env } })).stdout.trim();
const quiet = (...args) => run(...args).catch(error => `${error.stdout ?? ''}${error.stderr ?? error.message}`.trim());
const sh = script => run('/bin/bash', ['-c', `set -euo pipefail; ${script}`]);
const ui = (...args) => run('osascript', ['-l', 'JavaScript', join(import.meta.dirname, 'mac-ui.js'), ...args]);
const until = async (what, check, seconds = 30) => {
  const deadline = Date.now() + seconds * 1000;
  for (;;) {
    const value = await check();
    if (value) return value;
    if (Date.now() > deadline) throw new Error(`timed out: ${what}`);
    await sleep(200);
  }
};
const screen = async name => {
  const path = join(output, `${name}.png`);
  await quiet('/usr/sbin/screencapture', ['-x', path]);
  await quiet('/usr/bin/sips', ['-Z', '1280', '-s', 'format', 'jpeg', '-s', 'formatOptions', '45', path, '--out', join(output, `${name}.jpg`)]);
  const small = join(output, `${name}.jpg`);
  if (existsSync(small)) console.log(`picture ${name} (1280 px wide): data:image/jpeg;base64,${readFileSync(small).toString('base64')}`);
};
const media = () => quiet('/usr/bin/pgrep', ['-x', 'DeskRTC']);
const privacy = () => quiet('sudo', ['sqlite3', '/Library/Application Support/com.apple.TCC/TCC.db',
  "SELECT service, client, client_type, auth_value FROM access WHERE client LIKE '%desk%' OR client LIKE '%Desk%'"]);
/** What a person does in System Settings. */
const allow = (feature, client) => run('sudo', ['sqlite3', '/Library/Application Support/com.apple.TCC/TCC.db',
  `INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version, indirect_object_identifier, flags)
   VALUES ('kTCCService${feature}', '${client}', ${client.startsWith('/') ? 1 : 0}, 2, 4, 1, 'UNUSED', 0)`]);

const origin = 'http://127.0.0.1:8787';
// The app refuses to connect to the Mac it runs on. A second address for the same server lets one Mac play both parts.
const second = 'http://127.0.0.1:8788';
const { app, request } = await startServer({ after: work => cleanups.push(work) }, { publicUrl: origin });
for (const port of [8787, 8788]) {
  const extra = createServer((incoming, response) => app.routing(incoming, response));
  await new Promise(done => { extra.listen(port, '127.0.0.1', done); });
  cleanups.unshift(() => { extra.close(); extra.closeAllConnections(); });
}
const viewers = await chromium.launch({ channel: 'chrome', args: ['--autoplay-policy=no-user-gesture-required', '--disable-features=WebRtcHideLocalIpsWithMdns'] });
const visible = await chromium.launch({ channel: 'chrome', headless: false, args: ['--start-maximized'] });
let passed = false;
const messages = [];
const failures = [];
/** One failing stage does not hide the result of the next. */
const stage = async (name, work) => {
  try { await work(); console.log(`${name}: passed`); } catch (error) {
    failures.push(name);
    console.error(`${name}: FAILED`, error);
    await screen(`failed-${failures.length}`);
    for (const process of ['DeskController', 'DeskRTC']) console.error(`--- ${process}\n${await ui('text', process).catch(e => e.message)}`);
    console.error(`--- media program\n${messages.join('').slice(-3000)}`);
  }
};
const devices = async () => (await request('GET', '/v1/admin/devices', admin)).data.devices;
const tccLog = async () => console.log(`--- tccd\n${(await quiet('sudo', ['/usr/bin/log', 'show', '--last', '20s', '--info', '--debug', '--style', 'compact', '--predicate',
  'process == "tccd" AND (eventMessage CONTAINS "ScreenCapture" OR eventMessage CONTAINS "AttributionChain") AND eventMessage CONTAINS[c] "desk"'])).slice(0, 5000)}`);
const redness = page => page.evaluate(() => {
  const canvas = Object.assign(document.createElement('canvas'), { width: 32, height: 18 });
  const context = canvas.getContext('2d');
  context.drawImage(document.getElementById('viewer-video'), 0, 0, 32, 18);
  const { data: pixels } = context.getImageData(0, 0, 32, 18);
  let red = 0;
  for (let i = 0; i < pixels.length; i += 4) red += pixels[i] > 150 && pixels[i + 1] < 110 && pixels[i + 2] < 110;
  return red / 576;
});

try {
  const password = 'correct horse battery';
  const invited = await request('POST', '/v1/admin/users', admin, { email: 'owner@example.com', name: '测试用户', role: 'owner' });
  await request('POST', '/v1/auth/setup', null, { token: invited.data.setupToken, password });
  console.log(await run('sw_vers', []));

  // 1. An older installation: other version, bundled streaming programs, no media program, and an enrolled agent.
  const old = join(output, 'old');
  await sh(`mkdir -p "${old}/root"; pkgutil --expand-full "${pkg}" "${old}/x"
    app="${old}/root/Desk Remote.app"; ditto "${old}/x/application.pkg/Payload/Desk Remote.app" "$app"
    rm -rf "$app/Contents/Frameworks" "$app/Contents/MacOS/DeskRTC"
    mkdir -p "$app/Contents/Resources/Vendor/Moonlight.app/Contents"; echo old > "$app/Contents/Resources/Vendor/Moonlight.app/Contents/leftover"
    plutil -replace CFBundleShortVersionString -string 1.0.2 "$app/Contents/Info.plist"; plutil -replace CFBundleVersion -string 1002 "$app/Contents/Info.plist"
    rm -rf "$app/Contents/Resources/Vendor/Moonlight.app/_"; codesign --force --identifier desk-agent-old --sign - "$app/Contents/Resources/desk-agent"
    pkgbuild --analyze --root "${old}/root" "${old}/c.plist" >/dev/null; plutil -replace 0.BundleIsRelocatable -bool NO "${old}/c.plist"
    pkgbuild --root "${old}/root" --component-plist "${old}/c.plist" --install-location /Applications --identifier com.deskremote.app --version 1.0.2 "${old}/old.pkg" >/dev/null
    sudo installer -pkg "${old}/old.pkg" -target / >/dev/null
    # The 1.x virtual network, with a harmless program in its place.
    sudo install -d -o root -g wheel -m 755 /Library/PrivilegedHelperTools
    for name in tailscale tailscaled operator maintenance; do sudo install -o root -g wheel -m 755 /bin/sleep "/Library/PrivilegedHelperTools/local.deskremote.$name"; done
    sudo plutil -create xml1 ${networkJob}; sudo plutil -insert Label -string local.deskremote.network ${networkJob}
    sudo plutil -insert ProgramArguments -json '["/bin/sleep","100000"]' ${networkJob}; sudo chmod 644 ${networkJob}
    sudo launchctl bootstrap system ${networkJob}`);
  const { invitation } = (await request('POST', '/v1/admin/deployments', admin, { limit: 1 })).data;
  await run('/bin/bash', [`${bundle}/Contents/Resources/install-agent.sh`, '--url'], {
    DESK_AGENT_BINARY: `${bundle}/Contents/Resources/desk-agent`,
    DESK_SETUP_LINK: `deskremote://enroll?server=${encodeURIComponent(second)}&ticket=${invitation}&mode=deploy` });
  const before = await until('the old agent to enroll', async () => (await devices())[0]);
  console.log(`older installation enrolled: ${before.code} (${before.status})`);

  const started = Date.now();
  await run('sudo', ['installer', '-pkg', pkg, '-target', '/']);
  console.log(`installed in ${((Date.now() - started) / 1000).toFixed(1)} s`);
  await sh(`codesign --verify --strict --deep "${bundle}"; test ! -e "${bundle}/Contents/Resources/Vendor"
    test "$(plutil -extract CFBundleShortVersionString raw "${bundle}/Contents/Info.plist")" = 2.0.0
    test "$(stat -f %Su "${bundle}")" = root; test -z "$(find "${bundle}" -perm -0002 ! -type l)"
    test -z "$(find /Applications -maxdepth 1 -name 'Desk Remote*.localized')"`);
  await sh(`test ! -e ${networkJob}; if sudo launchctl print system/local.deskremote.network >/dev/null 2>&1; then exit 1; fi
    test "$(ls /Library/PrivilegedHelperTools | grep deskremote)" = local.deskremote.maintenance; grep -q uninstall ${uninstaller}
    cmp "${agent}" "${bundle}/Contents/Resources/desk-agent"
    test "$(plutil -extract ProgramArguments json -o - "$HOME/Library/LaunchAgents/local.deskremote.agent.plist")" = '["\\/Applications\\/Desk Remote.app\\/Contents\\/MacOS\\/DeskController","run"]'`);
  await until('the new agent, before the app was ever opened', async () => (await devices()).some(d => d.clientVersion === '2.0.0' && d.statusReason === 'capture-permission'), 45);
  console.log('1.x network removed, agent already updated and reporting the missing permission: passed');
  await sleep(1000);
  await screen('permission-request');
  console.log(await sh(`cd "${bundle}"; find . -type f ! -path '*/Headers/*' | sort`));
  console.log(`libraries outside the system: ${await sh(`cd "${bundle}/Contents"; for f in MacOS/DeskController MacOS/DeskRTC Resources/desk-agent; do otool -L "$f" | grep -v ':$' | grep -Ev '^\\s+(/usr/lib|/System)' || true; done | sort -u`)}`);
  console.log(`Gatekeeper: ${await quiet('/usr/sbin/spctl', ['-a', '-vv', '-t', 'install', pkg])}`);

  await run('/usr/bin/open', [bundle]);
  await until('the app window', async () => (await ui('text', 'DeskController').catch(() => '')).includes('Desk Remote'));
  await until('the agent to be replaced', () => sh(`cmp -s "${agent}" "${bundle}/Contents/Resources/desk-agent" && echo same || true`), 40);
  const device = await until('this Mac to report', async () => (await devices()).find(d => d.rtc && d.clientVersion === '2.0.0'), 60)
    .catch(async error => { console.error(await devices()); throw error; });
  assert.equal(device.code, before.code, 'the upgrade keeps the device code');
  console.log(`upgraded after ${((Date.now() - started) / 1000).toFixed(1)} s`);
  await sleep(1500);
  await screen('app');
  assert.equal(await media(), '', 'no media program runs while nobody is connected');

  // 2. Which program needs the screen permission?
  await app.desk.db.query(`INSERT INTO grants (id, org_id, subject_type, subject_id, target_type, target_id, created_at)
    SELECT gen_random_uuid()::text, org_id, 'user', $1, 'device', $2, 0 FROM devices WHERE id = $2`,
    [(await app.desk.db.query("SELECT id FROM users WHERE email = 'owner@example.com'")).rows[0].id, device.id]);
  const page = await viewers.newPage({ viewport: { width: 1280, height: 800 }, locale: 'zh-CN' });
  await page.goto(`${origin}/mobile`);
  await page.fill('#mobile-email', 'owner@example.com');
  await page.fill('#mobile-password', password);
  await page.click('#mobile-sign-in button.primary');
  /** Milliseconds until the picture, or the message shown instead. */
  const open = async () => {
    await until('the device to be free', async () => {
      await page.click('#mobile-refresh-devices').catch(() => {});
      return page.locator('#mobile-device-list button:enabled').count();
    });
    const at = Date.now();
    await page.locator('#mobile-device-list button:enabled').first().click();
    const result = await until('a picture or a message', () => page.evaluate(() => {
      const message = document.getElementById('mobile-message');
      return document.getElementById('viewer-video')?.videoWidth > 0 || (message && !message.hidden && message.textContent);
    }), 40);
    return result === true ? Date.now() - at : result;
  };
  const close = async () => {
    if (await page.locator('#viewer-close').isVisible()) await page.click('#viewer-close');
    await until('the media program to end', async () => await media() === '', 10);
  };
  const entries = await privacy();
  console.log(`privacy entries: ${entries || 'none'}`);
  assert.ok(!entries.includes('desk-agent'), 'macOS lists only "Desk Remote"');
  await allow('ScreenCapture', 'com.deskremote.app');
  // Written straight into the list, which a program that has already asked does not hear of. So before it asks.
  await allow('Accessibility', 'com.deskremote.app');
  await until('this Mac to be ready once allowed', async () => (await devices()).some(d => d.status === 'ready'), 20);
  // macOS 15 asks once more. It has to ask now, not when somebody connects.
  await sleep(2500);
  await screen('second-question');
  console.log(`second question answered in ${await ui('dialog', '-', 'Allow')}`);
  // Reads the media program's messages from outside, for a failure below. The agent normally keeps them to itself.
  const trace = spawn('sudo', ['/usr/sbin/dtrace', '-q', '-x', 'strsize=1k', '-n',
    'syscall::write*:entry /execname == "DeskRTC" && arg0 == 2/ { printf("%s", stringof(copyin(arg1, arg2 < 1000 ? arg2 : 1000))); }']);
  for (const stream of [trace.stdout, trace.stderr]) stream.on('data', data => messages.push(String(data)));
  await sleep(4000);
  const result = await open();
  console.log(`web viewer: ${typeof result === 'number' ? `picture ${result} ms after the click` : result}`);
  await screen('sharing');
  assert.equal(typeof result, 'number', 'a picture');

  await stage('web viewer controls this Mac', async () => {
    // 3. This desktop in the web viewer, with control as this organization's own viewer gets it.
    const desktop = await visible.newPage({ viewport: null });
    await desktop.setContent(`<!doctype html><title>target</title><style>html,body{margin:0;height:100%;background:#e02020}</style><script>
      window.seen = [];
      for (const type of ['mousedown', 'keydown']) addEventListener(type, e => { seen.push({ type, key: e.key }); e.preventDefault(); });
      </script>`);
    // Only the window. The agent is the same program, started with "run".
    await quiet('/usr/bin/pkill', ['-f', 'MacOS/DeskController$']);
    await desktop.bringToFront();
    await until('this desktop in the picture', async () => await redness(page) > 0.4);
    // This organization's own viewer controls as soon as macOS allows it. Any other one is asked about in a
    // question that is already on the screen.
    const controls = async () => await page.textContent('#viewer-control') === '可控制';
    if (!await until('control without a question', controls, 6).catch(() => false)) {
      await ui('press', 'DeskRTC', '允许本次控制');
    }
    await until('control', controls);
    const box = await page.locator('#viewer-video').boundingBox();
    await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
    await sleep(500);
    await page.keyboard.press('KeyK');
    await until('input on this desktop', () => desktop.evaluate(() => seen.some(i => i.type === 'mousedown') && seen.some(i => i.key === 'k')));
    await page.screenshot({ path: join(output, 'web-viewer.png') });
  });
  await close();

  await stage('Mac to Mac on one computer', async () => {
    // 4. The app controls a Mac: its own media program receives what the agent's media program sends.
    const link = (await request('POST', '/v1/admin/controller-invitations', admin, { name: '测试控制端' })).data.link;
    await run('/usr/bin/open', [link]);
    await ui('press', 'DeskController', '登记');
    await until('the app to enroll as a controller', async () =>
      (await app.desk.db.query('SELECT count(*)::int AS n FROM controller_invitations WHERE redeemed_by IS NOT NULL')).rows[0].n === 1);
    await ui('type', 'DeskController', '9 位设备码', device.code);
    await ui('type', 'DeskController', '连接密码或临时密码', await run(agent, ['get-connection-password']));
    await ui('enter', 'DeskController');
    await until('both media programs', async () => (await media()).split('\n').length === 2, 20);
    await until('the picture in the app', async () => (await ui('text', 'DeskController')).includes('正在观看'), 30);
    await sleep(2500);
    await screen('mac-to-mac');
    console.log(`player window: ${(await ui('text', 'DeskRTC')).split('\n').find(line => line.includes('AXWindow'))}`);
    await ui('press', 'DeskRTC', 'close button');
    await until('both media programs to end', async () => await media() === '', 10);
  });

  // 5. Uninstall with the tool the app uses.
  await run('sudo', [uninstaller, 'uninstall']);
  await sh(`test ! -e "${bundle}"; test ! -e ${uninstaller}; test ! -e "${agent}"; test ! -e "$HOME/Library/LaunchAgents/local.deskremote.agent.plist"
    test -s "${join(support, 'agent.json')}"; if launchctl print ${service} >/dev/null 2>&1; then exit 1; fi; if pkgutil --pkgs | grep deskremote; then exit 1; fi`);
  console.log('uninstall: passed');
  assert.deepEqual(failures, []);
  passed = true;
} catch (error) {
  await screen('failed-desktop');
  for (const name of ['DeskController', 'DeskRTC']) console.error(`--- ${name}\n${await ui('text', name).catch(e => e.message)}`);
  console.error(`--- media program\n${messages.join('').slice(-6000)}`);
  // The media program by itself, with a drawn picture: tells a capture problem from an encoder problem.
  console.error(`--- loop\n${(await quiet(`${bundle}/Contents/MacOS/DeskRTC`, ['loop', '8'])).split('\n').slice(-8).join('\n')}`);
  console.error(await quiet('/bin/launchctl', ['print', service]).then(text => text.slice(0, 1500)));
  for (const log of ['agent.log', 'connect-timing.log']) {
    const path = join(support, log);
    if (existsSync(path)) console.error(`--- ${log}\n${readFileSync(path, 'utf8').slice(-3000)}`);
  }
  console.error(await privacy(), await devices());
  throw error;
} finally {
  await quiet('/bin/launchctl', ['bootout', service]);
  await quiet('sudo', ['/usr/bin/pkill', '-x', 'dtrace']);
  await quiet('/usr/bin/killall', ['DeskController']);
  await Promise.all([viewers.close(), visible.close()]);
  for (const work of cleanups) await work();
}
if (passed) console.log('Mac 2.0 end to end: passed');
