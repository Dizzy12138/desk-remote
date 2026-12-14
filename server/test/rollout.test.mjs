import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { readFile, readdir } from 'node:fs/promises';
import { promisify } from 'node:util';
import test from 'node:test';
import pg from 'pg';
import { migrate } from '../src/db.mjs';
import { checkDesktop } from '../scripts/check-desktop.mjs';
import { startServer } from './helpers.mjs';

const channels = ['macos', 'exe', 'msi'];
const installers = {
  latestVersion: '1.0.1',
  windowsExeDownloadUrl: 'https://test.invalid/update.exe',
  windowsMsiDownloadUrl: 'https://test.invalid/update.msi',
  macosDownloadUrl: 'https://test.invalid/update.pkg',
};
const preflight = new URL('../scripts/check-desktop.mjs', import.meta.url);

test('a failed policy refresh prevents rollout until the affected publisher really recovers', async t => {
  let unavailable = true;
  let writes = 0;
  const network = { async publish() {
    writes++;
    if (unavailable) throw Error('simulated unavailable shard');
  } };
  const { base: url, app, request } = await startServer(t, { network, clientReleases: installers });
  assert.equal((await request('GET', '/healthz')).status, 200);
  assert.equal((await request('GET', '/readyz')).status, 503);
  assert.equal((await request('GET', '/readyz')).data.code, 'NETWORK_SYNC_FAILED');
  assert.equal((await request('GET', '/v1/public/status')).data.components.managedNetwork, 'degraded');
  await assert.rejects(checkDesktop({ url }), /MESH_UNSYNCED/);
  unavailable = false;
  await app.desk.publishPolicy();
  assert.deepEqual((await checkDesktop({ url })).channels, channels);
  assert.equal((await request('GET', '/readyz')).status, 200);
  unavailable = true;
  await assert.rejects(app.desk.publishPolicy(null, { force: true }));
  await assert.rejects(checkDesktop({ url }), /MESH_UNSYNCED/);
  unavailable = false;
  await app.desk.publishPolicy(); // identical shared digest cannot mask an earlier failure
  assert.equal(writes, 4);
  assert.equal((await request('GET', '/readyz')).status, 200);

  // The actual script runs via kubectl exec -i in the container. Exercise the
  // exact same command on this test process' ephemeral loopback server.
  const run = promisify(execFile)(process.execPath, [
    '--input-type=module', '-', '--url', url, '--service-only',
  ], { env: { PATH: process.env.PATH } });
  run.child.stdin.end(await readFile(preflight));
  const { stdout } = await run;
  assert.deepEqual(JSON.parse(stdout), {
    ok: true, version: '1.0.1', directOnly: true, leaseScopedAccess: true, channels: [],
  });
});

test('the release preflight rejects unavailable channels, incorrect packages and inconsistent versions', async t => {
  const { base: url } = await startServer(t, { network: { async publish() {} },
    clientReleases: { ...installers, windowsMsiDownloadUrl: null, macosDownloadUrl: 'https://test.invalid/not-a-mac.exe' },
  });
  await assert.rejects(checkDesktop({ url }), /WRONG_INSTALLER/);
  await assert.rejects(checkDesktop({ url, channels: ['msi'] }), /MISSING_UPDATE_CHANNEL/);
  await assert.rejects(checkDesktop({ url, channels: ['exe'], version: '1.0.2' }), /WRONG_RELEASE/);
  assert.deepEqual((await checkDesktop({ url, channels: ['exe'] })).channels, ['exe']);
  await assert.rejects(checkDesktop({ url, channels: ['invalid'] }), /INVALID_CHANNEL/);
  await assert.rejects(checkDesktop({ url: url + '/unexpected' }), /INVALID_ORIGIN/);
});

test('unmanaged development mode remains usable but cannot be approved for cross-device rollout', async t => {
  const { base: url, request } = await startServer(t);
  assert.equal((await request('GET', '/readyz')).status, 200);
  await assert.rejects(checkDesktop({ url }), /MESH_DISABLED/);
});

test('two starting API replicas upgrade a populated schema 008 exactly once and retain device credentials', async t => {
  const { databaseUrl } = await startServer(t);
  // The test harness already populated the public schema. A private schema
  // in the same disposable database holds the old installation.
  const db = new pg.Pool({ connectionString: databaseUrl, options: '-c search_path=upgrade008' });
  try {
    await db.query('CREATE SCHEMA upgrade008');
    await db.query('CREATE TABLE schema_migrations(version INTEGER PRIMARY KEY, name TEXT NOT NULL, applied_at TIMESTAMPTZ DEFAULT now())');
    const folder = new URL('../migrations/', import.meta.url);
    for (const name of (await readdir(folder)).filter(f => /^00[1-8]_.*\.sql$/.test(f)).sort()) {
      await db.query(await readFile(new URL(name, folder), 'utf8'));
      await db.query('INSERT INTO schema_migrations(version, name) VALUES($1,$2)', [Number(name.slice(0, 3)), name]);
    }
    await db.query("INSERT INTO organizations(id,name,slug,created_at) VALUES('org','Org','org',1)");
    await db.query(`INSERT INTO devices(id,org_id,name,credential,access_code,registered_at)
      VALUES('host','org','Fixture','preserved-hash','123456789',1)`);
    const applied = [];
    const run = () => migrate(db, { log: text => applied.push(text.slice('applied migration '.length, 'applied migration '.length + 3)) });
    await Promise.all([run(), run()]);
    await run();
    assert.deepEqual(applied.slice(0, 3), ['009', '010', '011']);
    assert.equal(new Set(applied).size, applied.length);
    assert.deepEqual((await db.query('SELECT credential,access_code,p2p_file_port FROM devices')).rows,
      [{ credential: 'preserved-hash', access_code: '123456789', p2p_file_port: null }]);
  } finally { await db.end(); }
});

test('the bootstrap guard refuses mixed policy writers, including old pods still terminating', async () => {
  const text = await readFile(new URL('../../scripts/bootstrap-k3s.sh', import.meta.url), 'utf8');
  const begin = text.indexOf('if [[ "$DRY_RUN"', text.indexOf('# Old controllers publish permanent ACLs'));
  const end = text.indexOf('TLS_SECRET_NAME=', begin);
  assert.ok(begin > 0 && end > begin);
  // No kubectl binary or cluster access in this test. Exercise only the guarded
  // shell decision and assert the selector still matches the pod template.
  const script = `set -eu
    DRY_RUN=0
    KUBECTL=(fake)
    fake() {
      case "$*" in
        *'get deployment desk-api'*) echo "$SPEC" ;;
        *'get pods'*'desk.remote/session-policy!=leases-v1'*) echo "$PODS" ;;
        *) exit 91 ;;
      esac
    }
    ${text.slice(begin, end)}`;
  const check = (SPEC, PODS = '') => promisify(execFile)('/bin/bash', ['-c', script], { env: { SPEC, PODS, PATH: '/nonexistent' } });
  await check('');
  await check('0/');
  await check('2/leases-v1');
  await assert.rejects(check('2/'), /旧版 desk-api/);
  await assert.rejects(check('0/', 'pod/old'), /旧版 desk-api/);
  const manifest = await readFile(new URL('../../deploy/k8s/base/api-deployment.yaml', import.meta.url), 'utf8');
  assert.match(manifest, /template:[\s\S]+labels:[\s\S]+desk\.remote\/session-policy: leases-v1/);
});
