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

  // Verify Headscale database policy mode, empty public DERP urls, and dual regional DERP nodes indentation
  const hsYaml = await readFile(join(cnOut, 'headscale-config.yaml'), 'utf8');
  assert.match(hsYaml, /mode: database/);
  assert.match(hsYaml, /urls: \[\]/);
  assert.match(hsYaml, /\n        nodes:\n          - name: "desk-cn-1"/);
  assert.match(hsYaml, /derp\.cn\.deskremote\.cn/);
  assert.match(hsYaml, /derp-shanghai\.deskremote\.cn/);

  const patchYaml = await readFile(join(cnOut, 'patch-live.yaml'), 'utf8');
  assert.match(patchYaml, /replicas: 3/);
  assert.match(patchYaml, /https:\/\/cos\.ap-guangzhou\.myqcloud\.com/);

  // Re-running against the same directory MUST preserve DESK_DATA_KEY and POSTGRES_PASSWORD!
  const firstEnv = await readFile(join(cnOut, 'credentials.env'), 'utf8');
  await execFileAsync('bash', [
    join(repoRoot, 'scripts/bootstrap-k3s.sh'),
    '--region', 'cn',
    '--domain', 'cn.deskremote.cn',
    '--config-dir', cnOut,
    '--dry-run',
  ]);
  const secondEnv = await readFile(join(cnOut, 'credentials.env'), 'utf8');
  assert.equal(secondEnv, firstEnv);

  // Re-running with custom non-443 public NAT port (--https-port 44205 --stun-port -1) preserves keys and updates URLs/DERP map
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
  assert.match(customHs, /derpport: 44205/);
  assert.match(customHs, /stunport: -1/);
  assert.match(customHs, /ipv4: "183\.195\.251\.174"/);

  // Pure-IP SNI-free mode (--domain 183.195.251.174 --https-port 44205 --derp-insecure-tls) multiplexes API, Headscale, and DERP on one IP:port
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
  assert.equal(ipParsed.endpoints.derpRelay, 'https://183.195.251.174:44205');
  const ipHs = await readFile(join(cnOut, 'headscale-config.yaml'), 'utf8');
  assert.match(ipHs, /server_url: https:\/\/183\.195\.251\.174:44205/);
  assert.match(ipHs, /insecurefortests: true/);
  const ipPatch = await readFile(join(cnOut, 'patch-live.yaml'), 'utf8');
  assert.match(ipPatch, /- path: \/derp/);
  assert.match(ipPatch, /- path: \/ts2021/);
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
  assert.equal(report.smoke.version, '1.0.0');
  assert.equal(report.smoke.metricsVerified, true);
  assert.equal(report.stages.enroll.count, 12);
  assert.equal(report.stages.heartbeat.count, 24);
  assert.equal(report.stages['session-start'].count, 5);
  assert.equal(report.stages['display-switch'].count, 5);
  assert.equal(report.stages['file-transfer'].count, 5);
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

