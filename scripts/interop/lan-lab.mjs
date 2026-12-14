// Short-lived, two-machine test coordinator for the user-mode probes.
// No production credentials, system network service, user files or relay.
import { execFileSync, spawn } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { createReadStream, existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { createServer as httpServer } from 'node:http';
import { createServer as tlsServer } from 'node:https';
import { createConnection, createServer, isIPv4 } from 'node:net';
import { networkInterfaces } from 'node:os';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { setTimeout as delay } from 'node:timers/promises';
import { createSocket } from 'node:dgram';
import { bindingReply } from '../../server/stun.mjs';
import { createHeadscaleClient, nodeTag } from '../../server/src/providers/headscale.mjs';

const [local, remote, mode = 'win-to-mac', sample = 'baseline'] = process.argv.slice(2);
if (!['mac-to-win', 'win-to-mac'].includes(mode)) throw new Error('Unknown test direction');
if (!['baseline', 'hevc-4k', 'stream'].includes(sample)) throw new Error('Unknown sample rate');
const fromMac = mode === 'mac-to-win';
const streaming = sample === 'stream';
if (streaming && !fromMac) throw new Error('Streaming requires mac-to-win');
const lan = ip => isIPv4(ip) && /^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)/.test(ip);
if (!lan(local) || !lan(remote) || local === remote || !Object.values(networkInterfaces()).flat().some(i => i.address === local)) {
  throw new Error('Pass the Mac and Windows private LAN IPv4 addresses');
}
process.umask(0o077);
process.chdir(fileURLToPath(new URL('../../', import.meta.url)));
const pairDir = resolve(process.env.DESK_LAB_PAIR_DIR || 'local/desktop-lab/pair');
const native = streaming && process.env.DESK_LAB_NATIVE === '1';
const lossTest = streaming && process.env.DESK_LAB_ADAPT === '1';
if (native && (lossTest || process.env.DESK_LAB_SOCKET_COMPARE === '1'))
  throw new Error('Native playback cannot include controlled loss or socket comparison');
const nativeFlag = resolve(pairDir, 'native-1080p60.ready');
let nativeInode;
if (streaming) {
  mkdirSync(pairDir, { recursive: true, mode: 0o700 });
  const dir = lstatSync(pairDir);
  if (!dir.isDirectory() || dir.uid !== process.getuid() || (dir.mode & 0o777) !== 0o700 ||
      existsSync(resolve(pairDir,'pair-once.txt')) || existsSync(nativeFlag))
    throw new Error('Use a private, empty 0700 PIN directory');
}
const work = mkdtempSync('/private/tmp/desk-lan-test-');
const output = streaming ? work : resolve('local/interop');
const hs = resolve('local/headscale/headscale_0.29.8_darwin_arm64');
const config = work + '/config.json';
const server = 'http://' + local + ':18525';
const env = { HOME: work, TMPDIR: work, PATH: process.env.PATH, NO_PROXY: '*', TS_NO_LOGS_NO_SUPPORT: 'true' };
if (streaming && process.env.DESK_LAB_SOCKET_COMPARE === '1') env.DESK_LAB_SOCKET_COMPARE = '1';
if (lossTest) env.DESK_LAB_ADAPT = '1';
const command = (...args) => execFileSync(hs, ['-c', config, ...args], { env, timeout: 8000, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();
const children = new Set();
const servers = [];
let ending = false;
// Ctrl+C can terminate a downstream tee first. A closed log pipe must
// never interrupt disposal of this run's private keys and temporary DB.
let disposed = false;
function disposeWork() {
  if (disposed) return;
  if (nativeInode && lstatSync(nativeFlag, {throwIfNoEntry:false})?.ino === nativeInode)
    rmSync(nativeFlag, {force:true});
  rmSync(work, { recursive: true, force: true, maxRetries: 3, retryDelay: 50 });
  disposed = true;
}
process.once('exit', disposeWork);
const close = async code => {
  if (ending) return;
  ending = true;
  for (const s of servers) { try { s.close(); } catch {} }
  for (const proc of children) proc.kill('SIGTERM');
  for (let n = 0; n < 40 && children.size; ++n) await delay(50);
  for (const proc of children) proc.kill('SIGKILL');
  try {
    disposeWork();
    if (process.stdout.writable) console.log('Temporary coordinator stopped and disposable state removed.');
  } catch {
    code = 1;
  } finally {
    process.exit(code);
  }
};
for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.on(signal, () => close(0));
for (const stream of [process.stdout, process.stderr]) stream.on('error', () => close(1));
setTimeout(() => close(streaming ? 0 : 1), (streaming ? 12 : 18) * 60_000).unref();
process.on('uncaughtException', e => { console.error('Lab error', e.code || e.name); close(1); });
function run(executable, args, options = {}) {
  const child = spawn(executable, args, { env, stdio: 'ignore', ...options });
  children.add(child);
  child.once('exit', code => {
    children.delete(child);
    if (!ending) {
      console.log('Child exited', executable.split('/').pop(), code);
      close(code === 0 && executable.endsWith('mac-probe') ? 0 : 1);
    }
  });
  return child;
}
function listen(s, port) {
  servers.push(s);
  return new Promise((ok, fail) => {
    s.once('error', fail);
    if ('bind' in s) s.bind(port, local, ok);
    else s.listen(port, local, ok);
  });
}
const onlyWindows = (req, res) => {
  res.setHeader('Cache-Control', 'no-store');
  if (req.socket.remoteAddress === remote) return true;
  res.writeHead(403).end();
  return false;
};
const write = (name, data) => writeFileSync(work + '/' + name, data, { mode: 0o600 });
try {
  const binary = resolve(output, 'deskprobe.exe');
  const motion = streaming && readFileSync(new URL('./DeskMotionProbe.cs', import.meta.url));
  const motionScript = streaming && readFileSync(new URL('./wpf-motion.ps1', import.meta.url));
  const host = (native || lossTest) && readFileSync('local/interop/desk-stream-host.exe');
  const sunshine = (native || lossTest) && readFileSync('local/windows-vendor/Sunshine.zip');
  let ready = false;
  await listen(httpServer((req, res) => {
    if (!onlyWindows(req, res)) return;
    if (req.method === 'GET' && req.url === '/ok') {
      console.log('Windows LAN reachability confirmed.');
      res.end('Desk Remote lab ready');
    } else if (ready && req.method === 'GET' && req.url === '/d.exe') {
      console.log('Windows requested the disposable probe.');
      res.setHeader('Content-Type', 'application/octet-stream');
      createReadStream(binary).pipe(res);
    } else if ((native || lossTest) && ready && req.method === 'GET' &&
               (req.url === '/host.exe' || req.url === '/sunshine.zip')) {
      res.setHeader('Content-Type', 'application/octet-stream');
      res.end(req.url === '/host.exe' ? host : sunshine);
    } else if (streaming && ready && req.method === 'GET' && (req.url === '/motion.cs' || req.url === '/motion.ps1')) {
      res.setHeader('Content-Type', 'text/plain');
      res.end(req.url === '/motion.cs' ? motion : motionScript);
    } else res.writeHead(404).end();
  }), 18528);
  console.log('LAN check listening.');
  write('map.yaml', JSON.stringify({regions:{901:{
    regionid:901,regioncode:'desk-lab',regionname:'Discovery',
    nodes:[{name:'desk-lab-1',regionid:901,hostname:local,ipv4:local,stunonly:true,stunport:18526}],
  }}}).replace('"901":', '901: '));
  write('config.json', JSON.stringify({
    server_url:server,listen_addr:'127.0.0.1:18524',metrics_listen_addr:'',
    grpc_listen_addr:'127.0.0.1:18527',disable_check_updates:true,
    noise:{private_key_path:work+'/noise.key'},prefixes:{v4:'100.64.0.0/10'},
    derp:{server:{enabled:false},urls:[],paths:[work+'/map.yaml'],auto_update_enabled:false},
    database:{type:'sqlite',sqlite:{path:work+'/mesh.sqlite'}},
    policy:{mode:'database'},dns:{magic_dns:false,override_local_dns:false},
    unix_socket:work+'/mesh.sock',unix_socket_permission:'0600'
  }));
  const stun = createSocket('udp4');
  let windowsStun = false;
  stun.on('message', (packet, src) => {
    if (![local, remote].includes(src.address)) return;
    const reply = bindingReply(packet, src);
    if (!reply) return;
    stun.send(reply, src.port, src.address, () => {});
    if (src.address === remote && !windowsStun) {
      windowsStun = true;
      console.log('Windows STUN probe received.');
    }
  });
  await listen(stun, 18526);
  // Restrict access to the test control plane to the two participating machines.
  const seen = new Set();
  await listen(createServer(inbound => {
    if (![local, remote].includes(inbound.remoteAddress)) return inbound.destroy();
    if (inbound.remoteAddress === remote) inbound.once('data', b => {
      const head = b.subarray(0, 12).toString('ascii');
      const step = head.startsWith('GET /key') ? 'discovery' : head.startsWith('POST /ts2021') ? 'handshake' : 'other';
      if (!seen.has(step)) console.log('Windows control connection:', step);
      seen.add(step);
    });
    const dest = createConnection({ host: '127.0.0.1', port: 18524 });
    const end = () => { inbound.destroy(); dest.destroy(); };
    for (const sock of [inbound, dest]) { sock.on('close', end); sock.on('error', end); }
    inbound.pipe(dest).pipe(inbound);
  }), 18525);
  run(hs, ['-c', config, 'serve']);
  for (let n = 0; n < 100; ++n) {
    if (existsSync(work + '/mesh.sock') && await fetch('http://127.0.0.1:18524/health').then(r => r.ok, () => false)) break;
    await delay(150);
  }
  const provider = createHeadscaleClient({
    url: 'https://' + local + ':18529', internalUrl: 'http://127.0.0.1:18524',
    apiKey: command('apikeys','create','--expiration','20m'), nodeCacheMs: 0
  });
  const device = randomUUID(), controller = randomUUID();
  const mac = nodeTag('host',fromMac ? controller : device), win = nodeTag('host',fromMac ? device : controller);
  await provider.publish([mac, win], [{controller, device}], id => nodeTag('host',id));
  console.log('Desk policy published for two disposable hosts.', mode);
  execFileSync('openssl', ['req','-x509','-newkey','ec','-pkeyopt','ec_paramgen_curve:prime256v1',
    '-nodes','-days','1','-subj','/CN=Desk-Lab','-addext','subjectAltName=IP:'+local,
    '-keyout',work+'/key.pem','-out',work+'/pub.pem'], { stdio:'ignore', env });
  const pin = execFileSync('openssl',['x509','-in',work+'/pub.pem','-outform','DER'], {env}).toString('base64');
  const build = spawn('bash',['scripts/interop/build.sh'],{ env: {
    PATH:process.env.PATH,HOME:process.env.HOME,TMPDIR:process.env.TMPDIR ?? '/private/tmp',
    DESK_PROBE_OUT:output, DESK_SAMPLE_PROFILE:sample,DESK_PROBE_PIN:pin,DESK_PROBE_URL:'https://'+local+':18529/join',DESK_PROBE_ROLE:fromMac?'host':'controller'
  }, stdio:'inherit'});
  if (await new Promise(resolve => build.once('exit',resolve)) !== 0) throw new Error('compile');
  write('mac.key', (await provider.enroll(mac)).key);
  const role = ['--peer-file', work+'/peer.ip'];
  if (!fromMac) role.push('--listen');
  const probe = run(resolve(output,'mac-probe'), ['--server',server,'--auth-file',work+'/mac.key', ...role],
                    {stdio:'inherit', cwd: streaming ? pairDir : undefined});
  let addr;
  for (let n = 0; n < 90 && !addr; ++n) {
    await delay(500);
    addr = await provider.addressForTag(mac);
  }
  if (!addr || !probe.pid) throw new Error('Mac did not join');
  let used = false;
  await listen(tlsServer({cert:readFileSync(work+'/pub.pem'),key:readFileSync(work+'/key.pem')}, async (req,res) => {
    if (!onlyWindows(req,res)) return;
    if (req.method !== 'POST' || req.url !== '/join' || used) return res.writeHead(403).end();
    used = true;
    try {
      const {key} = await provider.enroll(win);
      res.setHeader('Content-Type','application/json');
      res.end(JSON.stringify({peer:addr,key}));
      console.log('Single-use Windows join granted.');
      for (let n = 0; !ending && n < 90; ++n) {
        await delay(500);
        if (ending) return;
        const nodes = await provider.nodes();
        const target = provider.address(nodes,win);
        if (provider.address(nodes,mac) === addr && target && target !== addr && isIPv4(target)) {
          if (streaming) {
            if (nodes.length !== 2) throw new Error('Unexpected test node');
            // Match this single Windows enrollment without storing its actual key on disk.
            write('peer.ip.stream', JSON.stringify({lan: remote, proof: createHash('sha256').update(key).digest('hex')}));
          }
          // The Mac reader must never see an empty or partially written address.
          write('peer.tmp', target);
          renameSync(work+'/peer.tmp', work+'/peer.ip');
          console.log('Both tag-to-IP mappings verified by Desk.');
          return;
        }
      }
      if (!ending) throw new Error('two distinct peer addresses were not assigned');
    } catch {
      if (!res.headersSent) res.writeHead(500).end();
      if (!ending) await close(1);
    }
  }),18529);
  ready = true;
  if (native) {
    // Only this private coordinator creates the no-loss marker. The controller
    // removes it after releasing the player so both disposable nodes shut down.
    writeFileSync(nativeFlag, 'native-1080p60\n', {mode:0o600, flag:'wx'});
    nativeInode = lstatSync(nativeFlag).ino;
    setInterval(() => {
      if (!ending && lstatSync(nativeFlag, {throwIfNoEntry:false})?.ino !== nativeInode) close(0);
    }, 500).unref();
    console.log('Native 1080p60, no injected loss. Host utility SHA-256:', createHash('sha256').update(host).digest('hex'));
  }
  if (lossTest) console.log('Controlled loss test only. Host utility SHA-256:', createHash('sha256').update(host).digest('hex'));
  if (streaming) console.log('Motion test source SHA-256:', createHash('sha256').update(motion).digest('hex'));
  if (streaming) console.log('Motion script SHA-256:', createHash('sha256').update(motionScript).digest('hex'));
  if (streaming) console.log('Stream mode: Windows must explicitly run deskprobe.exe --accept-stream. Ctrl+C closes the lab.');
  console.log('Ready. Verify SHA-256 before running the test on Windows:', createHash('sha256').update(readFileSync(binary)).digest('hex'));
} catch (e) {
  console.error('Failed to start isolated test', e.code || e.name, e.status ?? '');
  await close(1);
}
