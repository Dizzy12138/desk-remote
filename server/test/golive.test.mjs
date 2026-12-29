import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { mkdtemp, readFile, rm, stat } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { createServer } from 'node:http';
import { promisify } from 'node:util';
import { runHostedAcceptance } from '../../scripts/loadtest-hosted.mjs';
import { createHeadscaleClient, nodeTag } from '../src/providers/headscale.mjs';
import { admin, startServer } from './helpers.mjs';

const execFileAsync = promisify(execFile);
const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), '../..');

test('render-k3s-config.mjs and bootstrap-k3s.sh --dry-run generate 0600 manifests and preserve secrets on re-run', async context => {
  const workDir = await mkdtemp(join(tmpdir(), 'desk-k3s-render-'));
  context.after(async () => {
    await rm(workDir, { recursive: true, force: true });
  });

  const cnOut = join(workDir, 'k3s-cn');
  const { stdout } = await execFileAsync(process.execPath, [
    join(repoRoot, 'scripts/render-k3s-config.mjs'),
    '--region', 'cn',
    '--domain', 'cn.deskremote.cn',
    '--base-domain', 'deskremote.cn',
    '--extra-derp', 'derp-shanghai.deskremote.cn',
    '--icp', '粤ICP备20260001号-1',
    '--psb', '粤公网安备 44030502009999号',
    '--s3-endpoint', 'https://cos.ap-guangzhou.myqcloud.com',
    '--s3-uri', 's3://desk-backups-cn/postgres',
    '--output', cnOut,
  ]);
  const parsed = JSON.parse(stdout);
  assert.equal(parsed.ok, true);
  assert.equal(parsed.region, 'cn');
  assert.equal(parsed.endpoints.adminConsole, 'https://cn.deskremote.cn/admin');

  // Verify 0600 permissions on generated secret files
  const secretStat = await stat(join(cnOut, 'desk-secrets.yaml'));
  assert.equal(secretStat.mode & 0o777, 0o600);
  const envStat = await stat(join(cnOut, 'credentials.env'));
  assert.equal(envStat.mode & 0o777, 0o600);

  // No relay endpoint, key or public map. The legacy extra-node flag selects a STUN-only host.
  const hsYaml = await readFile(join(cnOut, 'headscale-config.yaml'), 'utf8');
  assert.match(hsYaml, /mode: database/);
  assert.match(hsYaml, /urls: \[\]/);
  assert.match(hsYaml, /\n        nodes:\n          - name: "desk-cn-1"/);
  assert.equal(parsed.endpoints.derpRelay, null);
  assert.equal(parsed.endpoints.stun, 'cn.deskremote.cn:3478');
  assert.match(hsYaml, /hostname: "cn\.deskremote\.cn"/);
  assert.equal((hsYaml.match(/stunonly: true/g) ?? []).length, 2);
  assert.doesNotMatch(hsYaml, /derpport:|insecurefortests:/);
  assert.doesNotMatch(await readFile(join(cnOut, 'desk-secrets.yaml'), 'utf8'), /DERP_TS_AUTHKEY/);
  assert.match(hsYaml, /derp-shanghai\.deskremote\.cn/);

  const patchYaml = await readFile(join(cnOut, 'patch-live.yaml'), 'utf8');
  assert.match(patchYaml, /replicas: 3/);
  assert.match(patchYaml, /https:\/\/cos\.ap-guangzhou\.myqcloud\.com/);

  // Re-running against the same directory MUST preserve DESK_DATA_KEY and POSTGRES_PASSWORD!
  const firstEnv = await readFile(join(cnOut, 'credentials.env'), 'utf8');
  assert.doesNotMatch(firstEnv, /DERP_TS_AUTHKEY/);
  assert.doesNotMatch(patchYaml, /desk-derp|desk-derper|\/derp\b/);
  await execFileAsync('bash', [
    join(repoRoot, 'scripts/bootstrap-k3s.sh'),
    '--region', 'cn',
    '--domain', 'cn.deskremote.cn',
    '--config-dir', cnOut,
    '--dry-run',
  ]);
  const secondEnv = await readFile(join(cnOut, 'credentials.env'), 'utf8');
  assert.equal(secondEnv, firstEnv);

  // Re-running with custom non-443 public NAT port (--https-port 44205 --stun-port -1) preserves keys and updates URLs/STUN map
  const { stdout: customOut } = await execFileAsync(process.execPath, [
    join(repoRoot, 'scripts/render-k3s-config.mjs'),
    '--region', 'cn',
    '--domain', 'cn.deskremote.cn',
    '--https-port', '44205',
    '--stun-port', '-1',
    '--derp-ipv4', '183.195.251.174',
    '--output', cnOut,
  ]);
  const customParsed = JSON.parse(customOut);
  assert.equal(customParsed.httpsPort, 44205);
  assert.equal(customParsed.stunPort, -1);
  assert.equal(customParsed.endpoints.adminConsole, 'https://cn.deskremote.cn:44205/admin');
  assert.equal(customParsed.endpoints.meshServer, 'https://mesh.cn.deskremote.cn:44205');
  const customHs = await readFile(join(cnOut, 'headscale-config.yaml'), 'utf8');
  assert.match(customHs, /server_url: https:\/\/mesh\.cn\.deskremote\.cn:44205/);
  assert.equal(customParsed.endpoints.stun, null);
  assert.match(customHs, /stunonly: true/);
  assert.doesNotMatch(customHs, /derpport:/);
  assert.match(customHs, /stunport: -1/);
  assert.match(customHs, /ipv4: "183\.195\.251\.174"/);

  // IP mode still supports Headscale. The obsolete TLS flag must not re-enable DERP.
  const { stdout: ipOut } = await execFileAsync(process.execPath, [
    join(repoRoot, 'scripts/render-k3s-config.mjs'),
    '--region', 'cn',
    '--domain', '183.195.251.174',
    '--https-port', '44205',
    '--stun-port', '-1',
    '--derp-insecure-tls',
    '--output', cnOut,
  ]);
  const ipParsed = JSON.parse(ipOut);
  assert.equal(ipParsed.endpoints.adminConsole, 'https://183.195.251.174:44205/admin');
  assert.equal(ipParsed.endpoints.meshServer, 'https://183.195.251.174:44205');
  assert.equal(ipParsed.endpoints.derpRelay, null);
  const ipHs = await readFile(join(cnOut, 'headscale-config.yaml'), 'utf8');
  assert.match(ipHs, /server_url: https:\/\/183\.195\.251\.174:44205/);
  assert.doesNotMatch(ipHs, /insecurefortests:|derpport:/);
  const ipPatch = await readFile(join(cnOut, 'patch-live.yaml'), 'utf8');
  assert.doesNotMatch(ipPatch, /- path: \/derp/);
  assert.match(ipPatch, /- path: \/ts2021/);
});

test('bootstrap dry-run builds the rendered image, announces UDP mapping and skips disabled STUN', async context => {
  const dir = await mkdtemp(join(tmpdir(), 'desk-direct-deploy-'));
  context.after(() => rm(dir, { recursive: true, force: true }));
  const env = { PATH: process.env.PATH, HOME: dir };
  const args = [
    join(repoRoot, 'scripts/bootstrap-k3s.sh'), '--region', 'global', '--domain', 'test.example.org',
    '--config-dir', dir, '--local-image', '--dry-run',
  ];
  const customImage = 'registry.example.org:5050/desk/server:sha-abc123';
  const first = await execFileAsync('bash', [...args, '--stun-port', '14478'], {
    env: { ...env, DESK_IMAGE: customImage },
  });
  assert.ok(first.stdout.includes(`-t ${customImage}`));
  assert.match(first.stdout, /rollout restart deployment\/desk-api/);
  assert.match(first.stdout, /rollout restart deployment\/desk-stun/);
  assert.match(first.stdout, /rollout status deployment\/desk-stun/);
  assert.match(first.stderr, /UDP 14478.*UDP 3478/);
  assert.match(await readFile(join(dir, 'headscale-config.yaml'), 'utf8'), /stunport: 14478/);
  const patch = await readFile(join(dir, 'patch-live.yaml'), 'utf8');
  assert.equal(patch.split(`image: "${customImage}"`).length - 1, 5);
  const second = await execFileAsync('bash', [...args, '--stun-port', '-1'], { env });
  assert.ok(second.stdout.includes(`-t ${customImage}`), 'preserve a saved custom image on re-render');
  assert.doesNotMatch(second.stdout, /rollout (?:restart|status) deployment\/desk-stun/);
  assert.match(await readFile(join(dir, 'patch-live.yaml'), 'utf8'), /name: desk-stun[\s\S]+?replicas: 0/);
  const migrated = await execFileAsync('bash', [...args, '--image', 'ghcr.io/dizzy12138/desk-remote-server:1.0.0'], { env });
  assert.ok(migrated.stdout.includes('-t ghcr.io/dizzy12138/desk-remote-server:1.0.1'));
  const before = await readFile(join(dir, 'credentials.env'), 'utf8');
  await assert.rejects(execFileAsync('bash', [...args, '--image', 'registry.example.org/server:1.0.0'], { env }),
    /自定义镜像指向旧版本/);
  assert.equal(await readFile(join(dir, 'credentials.env'), 'utf8'), before);
});

test('loadtest-hosted.mjs executes full smoke + concurrent multi-device H6 session benchmark and cleans up tenant', async context => {
  const metricsToken = 'm'.repeat(32);
  const { base, request } = await startServer(context, {
    region: 'cn',
    metricsToken,
    compliance: { icpNumber: '粤ICP备20260001号-1' },
  });

  // Default organization cannot be deleted via DELETE /v1/platform/organizations/default
  const defaultDel = await request('DELETE', '/v1/platform/organizations/default', admin);
  assert.equal(defaultDel.status, 409);
  assert.equal(defaultDel.data.code, 'DEFAULT_ORGANIZATION');

  const report = await runHostedAcceptance({
    url: base,
    adminKey: admin,
    metricsToken,
    devices: 12,
    sessions: 5,
    heartbeatRounds: 2,
    concurrency: 6,
    maxP95Ms: 2500,
    smokeOnly: false,
  });

  assert.equal(report.ok, true);
  assert.equal(report.summary.unexpectedErrors, 0);
  assert.equal(report.smoke.region, 'cn');
  assert.equal(report.smoke.version, '1.0.1');
  assert.equal(report.smoke.metricsVerified, true);
  assert.equal(report.stages.enroll.count, 12);
  assert.equal(report.stages.heartbeat.count, 24);
  assert.equal(report.stages['session-start'].count, 5);
  assert.equal(report.stages['display-switch'].count, 5);
  assert.equal(report.stages['p2p-file-signaling'].count, 5);
  assert.equal(report.stages['tenant-cleanup'].count, 1);

  // Verify temporary benchmark tenant was completely deleted!
  const orgsAfter = await request('GET', '/v1/platform/organizations', admin);
  assert.equal(orgsAfter.status, 200);
  assert.deepEqual(orgsAfter.data.map(o => o.id), ['default']);
});

test('createHeadscaleClient supports in-cluster internalUrl and Headscale v0.23 user/forcedTags/ACL semantics', async context => {
  const users = new Set();
  const policies = [];
  const server = createServer((req, res) => {
    const chunks = [];
    req.on('data', c => chunks.push(c));
    req.on('end', () => {
      const body = chunks.length ? JSON.parse(Buffer.concat(chunks).toString('utf8')) : {};
      res.setHeader('content-type', 'application/json');
      if (req.method === 'POST' && req.url === '/api/v1/user') {
        users.add(body.name);
        res.end(JSON.stringify({ user: { id: '1', name: body.name } }));
        return;
      }
      if (req.method === 'POST' && req.url === '/api/v1/preauthkey') {
        if (!body.user || !users.has(body.user)) {
          res.statusCode = 500;
          res.end(JSON.stringify({ code: 2, message: 'user not found' }));
          return;
        }
        res.end(JSON.stringify({ preAuthKey: { user: body.user, key: 'hskey-live-ok', aclTags: body.aclTags } }));
        return;
      }
      if (req.method === 'PUT' && req.url === '/api/v1/policy') {
        const parsed = JSON.parse(body.policy);
        if (!Array.isArray(parsed.acls) || parsed.acls.length === 0) {
          res.statusCode = 500;
          res.end(JSON.stringify({ code: 2, message: 'loading ACL policy file: empty policy' }));
          return;
        }
        policies.push(parsed);
        res.end(JSON.stringify({ policy: body.policy }));
        return;
      }
      if (req.method === 'GET' && req.url === '/api/v1/node') {
        res.end(JSON.stringify({
          nodes: [
            { id: '9', online: true, forcedTags: ['tag:desk-host-d1'], ipAddresses: ['100.64.0.9'] },
          ],
        }));
        return;
      }
      res.statusCode = 404;
      res.end('{}');
    });
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  context.after(() => server.close());
  const { port } = server.address();

  const hs = createHeadscaleClient({
    url: 'https://mesh.remote.aifansuper.com',
    internalUrl: `http://127.0.0.1:${port}`,
    apiKey: 'hs-secret',
    user: 'desk-infra',
  });

  // 1. Enrollment returns public HTTPS server while talking over internalUrl HTTP and auto-creating desk-infra user
  const enrolled = await hs.enroll('tag:desk-host-d1');
  assert.equal(enrolled.server, 'https://mesh.remote.aifansuper.com');
  assert.equal(enrolled.key, 'hskey-live-ok');

  // 2. Zero-session policy publish still emits a valid non-empty ACL list for Headscale v0.23
  await hs.publish(['tag:desk-host-d1'], [], id => nodeTag('controller', id));
  assert.equal(policies.length, 1);
  assert.deepEqual(policies[0].tagOwners['tag:desk-host-d1'], ['desk-infra']);
  assert.equal(policies[0].acls.length, 1);

  // 3. Active session publish emits GameStream TCP + UDP rules and forcedTags resolve node IP
  await hs.publish(['tag:desk-controller-c1', 'tag:desk-host-d1'], [{ controller: 'c1', device: 'd1' }], id => nodeTag('controller', id));
  assert.equal(policies.length, 2);
  assert.equal(policies[1].acls.length, 2);
  assert.equal(await hs.addressForTag('tag:desk-host-d1'), '100.64.0.9');
});


test('Headscale 0.29 policy owners and numeric enrollment IDs work for existing users without broadening grants', async context => {
  const attempts = [];
  const policies = [];
  const server = createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = chunks.length ? JSON.parse(Buffer.concat(chunks)) : {};
    const reply = (status, value) => {
      res.writeHead(status, { 'content-type': 'application/json' });
      res.end(JSON.stringify(value));
    };
    if (req.url === '/api/v1/user') {
      if (req.method === 'POST') return reply(409, { message: 'user already exists' });
      return reply(200, { users: [
        { name: 'other', id: '5' }, { name: 'desk-infra', provider: 'oidc', id: '10' },
        { name: 'desk-infra', provider: '', id: '18446744073709551614' },
      ] });
    }
    if (req.url === '/api/v1/policy') {
      const policy = JSON.parse(body.policy);
      policies.push(policy);
      if (policy.tagOwners['tag:desk-host-d1'][0] !== 'desk-infra@') {
        return reply(500, { message: 'setting policy: parsing policy: invalid owner format' });
      }
      return reply(200, {});
    }
    if (req.url === '/api/v1/preauthkey') {
      attempts.push(body.user);
      if (body.user === 'desk-infra') return reply(400, { message: 'invalid value for uint64 field user' });
      if (attempts.length === 4) return reply(500, { message: 'backend unavailable' });
      return reply(200, { preAuthKey: { key: 'test-only' } });
    }
    return reply(404, {});
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  context.after(() => server.close());
  const hs = createHeadscaleClient({
    url: 'https://127.0.0.1', internalUrl: 'http://127.0.0.1:' + server.address().port, apiKey: 'test-only',
  });
  const tags = ['tag:desk-host-d1', 'tag:desk-controller-c1'];
  const publish = () => hs.publish(tags, [{ controller: 'c1', device: 'd1' }], id => nodeTag('controller', id));
  await publish();
  await publish();
  assert.equal(policies.length, 3);
  assert.deepEqual(policies[1].acls, policies[0].acls);
  assert.deepEqual(policies[2].tagOwners, Object.fromEntries(tags.map(tag => [tag, ['desk-infra@']])));
  for (const tag of tags) assert.equal((await hs.enroll(tag)).key, 'test-only');
  await assert.rejects(hs.enroll(tags[0]), /backend unavailable/);
  assert.deepEqual(attempts, ['desk-infra', ...Array(3).fill('18446744073709551614')]);
});

test('K3s preserves, clears and validates desktop release settings, rolling the API when the manifest changes', async context => {
  const dir = await mkdtemp(join(tmpdir(), 'desk-desktop-releases-'));
  context.after(() => rm(dir, { recursive: true, force: true }));
  const args = [join(repoRoot, 'scripts/render-k3s-config.mjs'),
    '--region', 'global', '--domain', 'test.example.org', '--output', dir];
  const render = (settings = {}) => execFileAsync(process.execPath, args, {
    env: { PATH: process.env.PATH, HOME: dir, ...settings },
  });
  const read = name => readFile(join(dir, name), 'utf8');
  const settings = {
    DESK_CLIENT_LATEST_VERSION: '1.0.2', DESK_CLIENT_MIN_VERSION: '1.0.1', DESK_UPDATE_ENABLED: 'true',
    DESK_WINDOWS_DOWNLOAD_URL: 'https://example.org/old.msi',
    DESK_WINDOWS_EXE_DOWNLOAD_URL: 'https://example.org/new.exe?channel=desktop',
    DESK_WINDOWS_MSI_DOWNLOAD_URL: 'https://example.org/new.msi',
    DESK_MACOS_DOWNLOAD_URL: 'https://example.org/new.pkg',
  };
  await render(settings);
  const first = await read('patch-live.yaml');
  assert.match(first, /desk\.remote\/releases-digest: "[0-9a-f]{64}"/);
  await render();
  const secret = await read('desk-secrets.yaml');
  for (const [name, value] of Object.entries(settings)) assert.ok(secret.includes(name + ': "' + value + '"'));
  assert.equal(await read('patch-live.yaml'), first);
  for (const invalid of [
    { DESK_WINDOWS_EXE_DOWNLOAD_URL: 'https://example.org/wrong.msi' },
    { DESK_WINDOWS_MSI_DOWNLOAD_URL: 'http://example.org/new.msi' },
    { DESK_WINDOWS_MSI_DOWNLOAD_URL: 'https://username@example.org/new.msi' },
    { DESK_CLIENT_MIN_VERSION: '1.0.3' },
    { DESK_CLIENT_LATEST_VERSION: 'invalid' },
    { DESK_UPDATE_ENABLED: 'yes' },
  ]) {
    await assert.rejects(render(invalid));
    assert.equal(await read('desk-secrets.yaml'), secret);
  }
  await render({ DESK_WINDOWS_EXE_DOWNLOAD_URL: '' });
  assert.notEqual(await read('patch-live.yaml'), first);
  assert.ok(!(await read('desk-secrets.yaml')).includes('DESK_WINDOWS_EXE_DOWNLOAD_URL'));
  assert.ok(!(await read('credentials.env')).includes('DESK_WINDOWS_EXE_DOWNLOAD_URL'));
});

test('K3s gives the 2.0 STUN servers to the API, keeps them on a re-run and clears them on request', async context => {
  const dir = await mkdtemp(join(tmpdir(), 'desk-rtc-stun-'));
  context.after(() => rm(dir, { recursive: true, force: true }));
  const render = (...flags) => execFileAsync('bash', [join(repoRoot, 'scripts/bootstrap-k3s.sh'),
    '--region', 'cn', '--domain', '203.0.113.10', '--config-dir', dir, '--dry-run', ...flags],
  { env: { PATH: process.env.PATH, HOME: dir } });
  const value = async () => (await readFile(join(dir, 'patch-live.yaml'), 'utf8')).match(/name: DESK_STUN_URLS\n\s+value: "(.*)"/)[1];
  await render();
  assert.equal(await value(), '');
  await render('--rtc-stun', 'stun:a.example.cn:44206, stun:b.example.cn');
  assert.equal(await value(), 'stun:a.example.cn:44206,stun:b.example.cn');
  await render();
  assert.equal(await value(), 'stun:a.example.cn:44206,stun:b.example.cn');
  await assert.rejects(render('--rtc-stun', 'turn:a.example.cn:3478'), /stun:主机:端口/);
  assert.equal(await value(), 'stun:a.example.cn:44206,stun:b.example.cn');
  await render('--rtc-stun', '');
  assert.equal(await value(), '');
  await render();
  assert.equal(await value(), '');
});
