import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { mkdtemp, rm, stat, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { promisify } from 'node:util';
import { createRequire } from 'node:module';
import { createDeskServer } from '../server/server.mjs';

const pg = createRequire(new URL('../server/package.json', import.meta.url))('pg');
const run = promisify(execFile);
const executable = process.argv[2];
if (!executable) throw new Error('用法：node scripts/smoke-agent.mjs ./local/desk-agent');
const admin = randomBytes(32).toString('hex');
const directory = await mkdtemp(join(tmpdir(), 'desk-agent-smoke-'));
const statePath = join(directory, 'state.json');
const configPath = join(directory, 'Desk Enrollment.json');
// Throwaway database on the PostgreSQL server at DATABASE_URL (default: local development container).
const databaseBase = process.env.DATABASE_URL ?? 'postgres://desk:desk@127.0.0.1:5432/desk';
const databaseName = `desk_smoke_${randomBytes(6).toString('hex')}`;
async function maintenance(sql) {
  const client = new pg.Client({ connectionString: databaseBase });
  await client.connect();
  try { await client.query(sql); } finally { await client.end(); }
}
await maintenance(`CREATE DATABASE ${databaseName}`);
const databaseUrl = new URL(databaseBase);
databaseUrl.pathname = `/${databaseName}`;
const app = await createDeskServer({ databaseUrl: databaseUrl.toString(), adminKey: admin });
const server = app.server;
const sunshine = createServer((request, response) => {
  assert.equal(request.url, '/serverinfo');
  response.end('<root><hostname>Smoke Mac</hostname><appversion>7.1</appversion></root>');
});
const close = server => new Promise(resolve => server.close(resolve));
try {
  await app.listen({ port: 0, host: '127.0.0.1' });
  const address = `http://127.0.0.1:${server.address().port}`;
  const headers = { authorization: `Bearer ${admin}` };
  const inviteResponse = await fetch(`${address}/v1/invitations`, { method: 'POST', headers });
  assert.equal(inviteResponse.status, 200);
  await writeFile(configPath, JSON.stringify({ server: address, ...await inviteResponse.json() }), { mode: 0o600 });
  const environment = { ...process.env, DESK_AGENT_STATE: statePath, DESK_DEVICE_NAME: 'Smoke Mac',
    DESK_ADDRESS: '192.168.254.254' };
  await run(executable, ['setup', configPath], { env: environment });
  assert.equal((await stat(statePath)).mode & 0o777, 0o600);

  let stableID;
  async function checkHeartbeat(expectedStatus) {
    await run(executable, ['once'], { env: environment, timeout: 15_000 });
    const response = await fetch(`${address}/v1/admin/devices`, { headers });
    assert.equal(response.status, 200);
    const { devices: [device], invitation } = await response.json();
    assert.equal(invitation.redeemed, 1);
    assert.equal(device.name, 'Smoke Mac');
    assert.ok(device.lastSeen > 0);
    assert.equal(device.status, expectedStatus);
    stableID ??= device.id;
    assert.equal(device.id, stableID);
    assert.equal(device.address, environment.DESK_ADDRESS);
  }
  sunshine.listen(47989, '127.0.0.1');
  await once(sunshine, 'listening');
  await checkHeartbeat('ready');
  await close(sunshine);
  await run(executable, ['setup', configPath], { env: environment });
  await checkHeartbeat('unavailable');

  const direct = { ...environment, DESK_AGENT_STATE: join(directory, 'direct.json'), DESK_DEVICE_NAME: 'Direct Mac' };
  const agent = async (...args) => (await run(executable, args, { env: direct, timeout: 15_000 })).stdout;
  await assert.rejects(agent('request-registration', 'http://127.0.0.1:1'), /无法连接管理服务/);
  assert.equal(await agent('registered-server'), '');
  const draft = JSON.parse(await agent('request-registration', address));
  assert.equal(draft.state, 'pending');
  assert.match(draft.id, /^[a-f0-9-]{36}$/);
  assert.deepEqual(JSON.parse(await agent('request-registration', address)), draft);
  await assert.rejects(agent('once'), /请先完成设备注册/);
  const approval = await fetch(`${address}/v1/admin/device-requests/approve`, {
    method: 'POST', headers: { ...headers, 'content-type': 'application/json' }, body: JSON.stringify({ code: draft.code }),
  });
  assert.equal(approval.status, 200);
  assert.equal((await approval.json()).id, draft.id);
  assert.deepEqual(JSON.parse(await agent('registration-status')), { id: draft.id, state: 'approved' });
  assert.match(await agent('finish-registration'), new RegExp(draft.id));
  assert.equal((await agent('registered-server')).trim(), address);
  const snapshot = await (await fetch(`${address}/v1/admin/devices`, { headers })).json();
  assert.equal(snapshot.devices.find(device => device.name === 'Direct Mac').id, draft.id);
  assert.ok(snapshot.devices.find(device => device.name === 'Direct Mac').lastSeen > 0);
  const deployment = await fetch(`${address}/v1/admin/deployments`, {
    method: 'POST', headers: { ...headers, 'content-type': 'application/json' }, body: JSON.stringify({ limit: 2 }),
  });
  assert.equal(deployment.status, 200);
  const deployBody = await deployment.json();
  assert.equal(deployBody.hostOnly, true);
  const packageProfile = join(directory, 'package.json');
  await writeFile(packageProfile, JSON.stringify({
    server: address, ...deployBody, deployment: true,
  }), { mode: 0o600 });
  const fresh = { ...environment, DESK_AGENT_STATE: join(directory, 'fresh.json'), DESK_DEVICE_NAME: 'New Mac' };
  await run(executable, ['setup', packageProfile], { env: environment, timeout: 15_000 });
  const upgraded = JSON.parse((await run(executable, ['local-identity'], { env: environment })).stdout);
  assert.equal(upgraded.id, stableID);
  assert.equal(upgraded.key, undefined);
  await run(executable, ['setup-url', deployBody.link], { env: fresh, timeout: 15_000 });
  const enrolledViaLink = JSON.parse((await run(executable, ['local-identity'], { env: fresh })).stdout);
  assert.notEqual(enrolledViaLink.id, stableID);
  assert.equal(enrolledViaLink.server, address);
  assert.equal(enrolledViaLink.key, undefined);
  assert.equal((await stat(fresh.DESK_AGENT_STATE)).mode & 0o777, 0o600);
  console.log('通过：原有注册和心跳、仅被控部署票据与登记链接、升级保留原设备 ID。');
} finally {
  if (sunshine.listening) await close(sunshine);
  await app.close();
  await maintenance(`DROP DATABASE IF EXISTS ${databaseName} WITH (FORCE)`);
  await rm(directory, { recursive: true, force: true });
}
