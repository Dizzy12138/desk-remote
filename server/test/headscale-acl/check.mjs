// Manual, isolated integration check. Invoke with ./server/test/headscale-acl/run.sh.
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { once } from 'node:events';
import { existsSync, writeFileSync } from 'node:fs';
import { randomBytes, randomUUID } from 'node:crypto';
import { checkDesktop } from '../../scripts/check-desktop.mjs';
import { createServer } from 'node:net';
import { createInterface } from 'node:readline';
import { Readable } from 'node:stream';
import { setTimeout as delay } from 'node:timers/promises';
import { createDeskServer } from '../../src/app.mjs';
import { createHeadscaleClient, nodeTag } from '../../src/providers/headscale.mjs';

const dir = process.env.HOME;
assert.match(dir, /^\/private\/tmp\/desk-hs-check\.[a-zA-Z0-9]+$/);
const control = 'http://127.0.0.1:19632';
const config = dir + '/config.json';
const binary = process.argv[2];
const upgrade = process.argv[3] === '--upgrade';
const guarded = process.argv[3] === '--streams' || upgrade;
const flows = guarded || process.argv[3] === '--streams-acl-only';
const stopEvents = new AbortController();
const random = () => randomBytes(24).toString('hex');
const admin = random();
const key = random();
writeFileSync(dir + '/map.yaml', `regions:
  901:
    regionid: 901
    regioncode: local
    regionname: Loopback
    nodes:
      - name: local
        regionid: 901
        hostname: 127.0.0.1
        ipv4: 127.0.0.1
        stunonly: true
        stunport: 19634
`, { flag: 'wx' });
writeFileSync(config, JSON.stringify({
  server_url: control, listen_addr: '127.0.0.1:19632', metrics_listen_addr: '',
  grpc_listen_addr: '127.0.0.1:19633', disable_check_updates: true,
  noise: { private_key_path: dir + '/noise.key' }, prefixes: { v4: '100.64.0.0/10' },
  derp: { server: { enabled: false }, urls: [], paths: [dir + '/map.yaml'], auto_update_enabled: false },
  database: { type: 'sqlite', sqlite: { path: dir + '/mesh.sqlite' } },
  policy: { mode: 'database' }, dns: { magic_dns: false, override_local_dns: false },
  unix_socket: dir + '/mesh.sock', unix_socket_permission: '0600',
}), { flag: 'wx' });

const children = [];
function launch(command, args) {
  const child = spawn(command, args, { cwd: dir, stdio: ['pipe', 'pipe', 'pipe'] });
  children.push(child);
  child.stderr.resume();
  return child;
}
let app;
async function call(method, url, credential, payload) {
  const response = await app.inject({ method, url, headers: credential ? { authorization: 'Bearer ' + credential } : {}, payload });
  const data = response.json();
  if (response.statusCode !== 200) throw Error(`${method} ${url} ${response.statusCode} ${data.code}`);
  return data;
}
async function until(check, name) {
  const start = Date.now();
  for (;;) {
    if (children.some(child => child.exitCode !== null || child.signalCode !== null)) throw Error(`${name} helper exited`);
    if (await check()) return Date.now() - start;
    if (Date.now() - start > (flows ? 20_000 : 7_000)) throw Error(`${name} timed out`);
    await delay(25);
  }
}
try {
  // Fail before any HTTP request if a port belongs to a different process.
  for (const port of [19632, 19633]) {
    const guard = createServer(socket => socket.destroy()).listen(port, '127.0.0.1');
    await once(guard, 'listening');
    await new Promise(resolve => guard.close(resolve));
  }
  const hs = launch(binary, ['-c', config, 'serve']);
  hs.stdout.resume();
  await until(() => existsSync(dir + '/mesh.sock') && fetch(control + '/health').then(r => r.ok, () => false), 'Headscale');
  const apiKey = execFileSync(binary, ['-c', config, 'apikeys', 'create', '--expiration', '5m'],
    { cwd: dir, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
  const network = createHeadscaleClient({ url: 'https://127.0.0.1:19632', internalUrl: control, apiKey, nodeCacheMs: 0 });
  const url = new URL('postgresql://desk@localhost/postgres');
  url.searchParams.set('host', dir);
  url.port = '19631';
  let now = Date.now();
  const options = { databaseUrl: url.toString(), adminKey: admin, network, now: () => now, sweepInterval: 200 };
  const legacy = upgrade ? await import(dir + '/old/server/src/app.mjs') : null;
  app = await (legacy ?? { createDeskServer }).createDeskServer(options);
  await app.ready();
  const { invitation } = await call('POST', '/v1/invitations', admin);
  const host = await call('POST', '/v1/enroll', null, { credential: key, name: 'Test host', invitation });
  const ctrl = await call('POST', '/v1/admin/controllers', admin, { name: 'Test operator' });
  await call('PATCH', '/v1/admin/controllers/' + ctrl.id, admin, { deviceIDs: [host.id] });
  if (upgrade) {
    // Reuse the current Headscale protocol adapter with both API builds. Only
    // the old coordinator and its access policy, not its 0.23 SDK, are tested.
    const oldURL = await app.listen({ host: '127.0.0.1', port: 0 });
    await assert.rejects(checkDesktop({ url: oldURL }), /COORDINATOR_UPGRADE_REQUIRED/);
    console.log('1.0.0 rejected by preflight: COORDINATOR_UPGRADE_REQUIRED');
    const readPolicy = async () => {
      const result = await fetch(control + '/api/v1/policy', { headers: { authorization: 'Bearer ' + apiKey }, redirect: 'error' });
      assert.equal(result.status, 200);
      return JSON.parse((await result.json()).policy).acls.filter(rule => rule.dst.some(dst => dst.includes('47989'))).length;
    };
    const checkHeartbeats = async (expected, base) => {
      for (const platform of ['macos', 'windows']) {
        const body = {
          platform, ready: true, address: '100.64.0.9', clientVersion: '1.0.1',
          unattended: platform === 'windows', p2pFilePort: 47900, media: { encoders: ['h264'], maxFps: 60 },
          displays: [{ index: 0, name: 'Fixture', width: 1920, height: 1080, primary: true }],
        };
        for (const sample of [{ ...body, ready: false, healthReason: 'network', address: null, p2pFilePort: null }, body]) {
          const response = await fetch(base + '/v1/heartbeat', {
            method: 'POST', redirect: 'error', signal: AbortSignal.timeout(5000),
            headers: { authorization: 'Bearer ' + key, 'content-type': 'application/json',
              'x-desk-client-version': '1.0.1', 'x-desk-client-platform': platform },
            body: JSON.stringify(sample),
          });
          assert.equal(response.status, 200);
          await response.json();
        }
      }
      console.log(expected, 'HTTP 200 for both desktop 1.0.1 heartbeat samples (network unavailable and ready)');
    };
    await checkHeartbeats('1.0.0', oldURL);
    const before = (await call('GET', '/v1/local-device', key)).code;
    await app.desk.publishPolicy(null, { force: true });
    assert.equal(await readPolicy(), 1);
    await app.close();
    const local = ['-h', dir, '-p', '19631', '-U', 'desk'];
    const archive = dir + '/before.dump';
    execFileSync('pg_dump', [...local, '-Fc', '-f', archive, 'postgres']);
    execFileSync('createdb', [...local, 'rollback']);
    execFileSync('pg_restore', [...local, '-e', '-d', 'rollback', archive]);
    const restored = new URL(url);
    restored.pathname = '/rollback';
    app = await legacy.createDeskServer({ ...options, network: null, databaseUrl: restored.toString() });
    const rollback = await app.listen({ host: '127.0.0.1', port: 0 });
    assert.equal((await call('GET', '/v1/local-device', key)).code === before, true);
    await checkHeartbeats('rollback clone', rollback);
    // Seed one synthetic not-yet-expired relay lease in the original database
    // before the new app accepts any requests.
    await app.close();
    const { createPool } = await import('../../src/db.mjs');
    const db = createPool(url.toString());
    try {
      await db.query(`INSERT INTO leases (id,device_id,controller_id,expires,stream_path,source_address)
        VALUES ($1,$2,$3,$4,'relay','100.64.0.8')`, [randomUUID(), host.id, ctrl.id, now + 600_000]);
    } finally { await db.end(); }
    app = await createDeskServer({ ...options, sweepInterval: 60_000, clientReleases: {
      windowsExeDownloadUrl: 'https://test.invalid/test.exe', windowsMsiDownloadUrl: 'https://test.invalid/test.msi',
      macosDownloadUrl: 'https://test.invalid/test.pkg',
    } });
    const live = await app.listen({ host: '127.0.0.1', port: 0 });
    await checkDesktop({ url: live, version: '1.0.1' });
    assert.equal((await call('GET', '/v1/local-device', key)).code === before, true);
    assert.equal((await app.desk.db.query('SELECT COUNT(*)::int AS count FROM leases')).rows[0].count, 0);
    assert.equal(await readPolicy(), 0);
    await checkHeartbeats('1.0.1', live);
    console.log('upgrade preflight passed; identity preserved, standing ACL 1 -> 0, legacy relay lease removed');
    await app.close();
    app = await createDeskServer(options);
    await app.ready();
  }
  const tickets = await Promise.all([call('POST', '/v1/network/host', key), call('POST', '/v1/network/controller', ctrl.key)]);
  const probe = launch(dir + '/check', flows ? [guarded ? '--streams' : '--streams-acl-only'] : []);
  const observed = [];
  const events = [];
  let currentLease, closures = 0, retired = 0;
  // Exercise the real host SSE route with disposable bearer credentials.
  // The synthetic receiver models the host closing managed streaming sockets
  // when the lease disappears. The ACL-only control omits that mitigation.
  if (guarded) {
    const address = await app.listen({ host: '127.0.0.1', port: 0 });
    const sse = await fetch(address + '/v1/host/events', {
      headers: { authorization: 'Bearer ' + key }, signal: stopEvents.signal,
    });
    assert.ok(sse.ok);
    const reader = createInterface({ input: Readable.fromWeb(sse.body) });
    reader.on('error', () => {});
    reader.on('line', line => {
      if (!line.startsWith('data: ')) return;
      const next = JSON.parse(line.slice(6)).localDevice?.activeSession?.lease;
      if (currentLease && currentLease !== next) {
        retired++;
        probe.stdin.write('retire\n');
      }
      currentLease = next;
    });
  }
  let grantSeen = false;
  createInterface({ input: probe.stdout }).on('line', raw => {
    if (raw === 'CLOSED') closures++;
    if (flows && /^(READY|IDLE|LIVE|BLOCKED|DELAYED)( \d+)*$/.test(raw)) {
      events.push(raw);
    }
    if (/^FAIL [a-z-]+$/.test(raw)) console.error(raw);
    if (/^[01] [01] [0-9]$/.test(raw)) {
      const [idx, peers, ports] = raw.split(' ').map(Number);
      observed[idx] = { peers, ports };
      if (peers || ports) grantSeen = true;
    }
  });
  probe.stdin.write(JSON.stringify(tickets.map(t => t.key)) + '\n');
  async function expect(label, active) {
    if (flows) {
      const stage = label === 'assigned only' ? 'READY' : label === 'pending' ? 'IDLE' : active ? 'LIVE' : 'BLOCKED';
      if (stage !== 'READY') probe.stdin.write(({ IDLE: 'idle', LIVE: 'start', BLOCKED: 'revoke' })[stage] + '\n');
      await until(() => events.length, label);
      const [event, ...values] = events.shift().split(' ');
      assert.equal(event, stage);
      if (active) console.log(label, 'TCP and UDP echoes', ...values);
      else if (stage === 'BLOCKED') console.log(label, 'peers removed ms', values[0],
        'during policy propagation TCP/UDP received', ...values.slice(1, 3),
        'then old TCP/UDP + new UDP writes', ...values.slice(3), 'received 0, fresh TCP blocked');
      else console.log(label, 'no peers');
      return;
    }
    const start = Date.now();
    const peers = Number(active);
    await until(() => observed[0]?.peers === peers && observed[1]?.peers === peers &&
      observed[0]?.ports === peers * 9 && observed[1]?.ports === 0, label).catch(error => {
      console.error('Last [host,controller] peer and inbound permission counts', observed);
      throw error;
    });
    console.log(label, 'peers', peers, 'host TCP/UDP allowed', observed[0].ports, 'return', observed[1].ports,
      'convergence after API (ms)', Date.now() - start);
  }
  await expect('assigned only', false);
  const address = await network.addressForTag(nodeTag('host', host.id));
  assert.ok(address, 'host missing from Headscale');
  await call('POST', '/v1/heartbeat', key, { ready: true, address });
  const { code } = await call('GET', '/v1/local-device', key);
  const passwordHash = randomBytes(32).toString('hex');
  await call('POST', '/v1/connection-password', key, { passwordHash });
  for (const reason of ['release', 'disconnect', 'relay', 'expiry', 'rotation', 'admin-revoke']) {
    const consent = reason === 'admin-revoke';
    if (consent) {
      await call('PATCH', '/v1/admin/organization', admin, { requireHostConsent: true });
      grantSeen = false;
    }
    const session = reason === 'rotation'
      ? await call('POST', '/v1/direct-session', ctrl.key, { code, passwordHash })
      : await call('POST', '/v1/devices/' + host.id + '/session', ctrl.key);
    const path = '/v1/sessions/' + session.lease;
    if (consent) {
      assert.equal(session.state, 'pending');
      assert.equal((await call('GET', '/v1/pairing', key)).job, null);
      await delay(1_500);
      assert.equal(grantSeen, false, 'no grant should appear before approval');
      await expect('pending', false);
      await call('POST', '/v1/host/sessions/' + session.lease + '/decision', key, { approve: true });
    }
    const active = await call('GET', path, ctrl.key);
    assert.equal(active.capabilities?.directOnly === true && active.capabilities?.relayAllowed === false &&
      active.stream?.directOnly === true, true, 'missing direct-only controller contract');
    const incoming = (await call('GET', '/v1/local-device', key)).activeSession;
    const source = await network.addressForTag(nodeTag('controller', ctrl.id));
    assert.equal(Boolean(source) && incoming?.controllerAddress === source && incoming?.directOnly === true &&
      incoming?.expires === active.expires, true, 'missing verified controller or host lease deadline');
    assert.equal((await call('GET', '/v1/pairing', key)).job?.pin === active.pin && !!active.pin, true);
    if (guarded) await until(() => currentLease === session.lease, 'host session SSE');
    const priorClosures = closures;
    await expect('before first probe', true);
    // Exercise the server's pairing lifecycle only. No real desktop or media server is started.
    await call('POST', path + '/pairing-complete', ctrl.key);
    await call('POST', path + '/stream', ctrl.key, { path: 'direct' });
    await call('PATCH', path, ctrl.key);
    if (reason === 'release') await call('DELETE', path, ctrl.key);
    if (reason === 'disconnect') await call('DELETE', '/v1/host/sessions/' + session.lease, key);
    if (reason === 'admin-revoke') await call('PATCH', '/v1/admin/controllers/' + ctrl.id, admin, { deviceIDs: [] });
    if (reason === 'rotation') await call('POST', '/v1/connection-password', key, { passwordHash: randomBytes(32).toString('hex') });
    if (reason === 'relay') {
      const blocked = await app.inject({ method: 'POST', url: path + '/stream',
        headers: { authorization: 'Bearer ' + ctrl.key }, payload: { path: 'relay' } });
      assert.equal(blocked.json().code, 'DIRECT_REQUIRED');
    }
    if (reason === 'expiry') now = active.expires;
    await expect(reason, false);
    if (guarded) {
      await until(() => closures === priorClosures + 1, 'host stream teardown');
      assert.equal(closures, retired);
    }
    assert.equal((await call('GET', '/v1/local-device', key)).activeSession, null);
  }
  if (flows) {
    if (guarded) console.log('host socket closures confirmed via SSE', closures);
    probe.stdin.write('finish\n');
    await until(() => events.length, 'late delivery check');
    const late = events.shift();
    console.log('late deliveries after reauthorization (TCP, UDP)', late.slice(8));
    assert.equal(late, 'DELAYED 0 0');
  }
} catch (error) {
  // No request bodies, credential-bearing CLI output or stack dumps.
  console.error('Headscale ACL check failed', error.code ?? error.name, error.message.split('\n')[0].slice(0, 160));
  process.exitCode = 1;
} finally {
  stopEvents.abort();
  if (app) await app.close();
  await Promise.all(children.map(async child => {
    if (child.exitCode !== null || child.signalCode !== null) return;
    const done = once(child, 'exit');
    child.kill();
    const timer = setTimeout(() => child.kill('SIGKILL'), 2_000);
    await done;
    clearTimeout(timer);
  }));
}
