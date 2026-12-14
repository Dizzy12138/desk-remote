import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { readFile, readdir } from 'node:fs/promises';
import test from 'node:test';
import pg from 'pg';
import { migrate } from '../src/db.mjs';
import { DAY_MS, evaluateEntitlement, publicPlans } from '../src/services/billing.mjs';
import { browser, startServer } from './helpers.mjs';

test('the personal plan never expires and is not offered on the organization pricing page', () => {
  const org = { plan: 'personal', billing_status: 'active', expires_at: null, grace_until: null, disabled: false };
  const entitlement = evaluateEntitlement(org, Date.UTC(2036, 0, 1));
  assert.equal(entitlement.plan.id, 'personal');
  assert.equal(entitlement.lifecycleState, 'active');
  assert.equal(entitlement.expired, false);
  assert.equal(entitlement.limits.deviceLimit, 5);
  assert.equal(entitlement.limits.userLimit, 1);
  assert.equal(entitlement.limits.concurrentSessionLimit, 2);
  assert.ok(!publicPlans().some(plan => plan.id === 'personal'));
});

test('direct registration creates a free personal workspace that keeps connecting after the trial window', async context => {
  let now = Date.UTC(2026, 11, 14, 4, 0, 0);
  const { base, request } = await startServer(context, { now: () => now });

  const web = browser(base);
  const registered = await web.call('POST', '/v1/auth/direct/register', {
    account: 'personal.user@example.com',
    password: 'PersonalStrong#2026',
    controllerName: '我的手机',
    bindHost: true,
  });
  assert.equal(registered.status, 200);
  assert.equal(registered.data.organization.plan, 'personal');

  const billing = await web.call('GET', '/v1/admin/billing');
  assert.equal(billing.status, 200);
  assert.equal(billing.data.plan.id, 'personal');
  assert.equal(billing.data.lifecycleState, 'active');
  assert.equal(billing.data.expiresAt, null);
  assert.equal(billing.data.graceUntil, null);
  assert.equal(billing.data.limits.deviceLimit, 5);

  const hostId = randomUUID();
  const hostCred = 'p'.repeat(40);
  assert.equal((await request('POST', '/v1/deploy', null, {
    invitation: registered.data.hostEnrollment.ticket, id: hostId, credential: hostCred, name: '家里的电脑',
  })).status, 200);

  // Well past the old 14-day trial plus 3-day grace: new connections still work.
  now += 60 * DAY_MS;
  await request('POST', '/v1/heartbeat', hostCred, { ready: true, address: '192.168.1.20', platform: 'windows' });
  // The browser session itself has expired by now; sign in again.
  assert.equal((await web.call('POST', '/v1/auth/direct/login', {
    account: 'personal.user@example.com', password: 'PersonalStrong#2026',
  })).status, 200);
  const later = await web.call('GET', '/v1/admin/billing');
  assert.equal(later.data.lifecycleState, 'active');
  assert.equal(later.data.expired, false);
  const session = await request('POST', `/v1/devices/${hostId}/session`, registered.data.controller.key);
  assert.equal(session.status, 200);
  assert.equal(session.data.state, 'active');
});

test('migration 012 moves untouched direct-registration trials to the personal plan and leaves organizations alone', async t => {
  const { databaseUrl } = await startServer(t);
  const db = new pg.Pool({ connectionString: databaseUrl, options: '-c search_path=upgrade011' });
  try {
    await db.query('CREATE SCHEMA upgrade011');
    await db.query('CREATE TABLE schema_migrations(version INTEGER PRIMARY KEY, name TEXT NOT NULL, applied_at TIMESTAMPTZ DEFAULT now())');
    const folder = new URL('../migrations/', import.meta.url);
    for (const name of (await readdir(folder)).filter(f => /^0(0\d|1[01])_.*\.sql$/.test(f)).sort()) {
      await db.query(await readFile(new URL(name, folder), 'utf8'));
      await db.query('INSERT INTO schema_migrations(version, name) VALUES($1,$2)', [Number(name.slice(0, 3)), name]);
    }
    const orgs = [
      // A consumer workspace still on its automatic trial.
      ['personal-trial', 'u-0123456789', 'trial', 'trialing', true],
      // A consumer workspace that already upgraded to a paid plan.
      ['personal-paid', 'u-abcdefabcd', 'business', 'active', true],
      // An organization signup on the enterprise trial.
      ['org-trial', 'acme', 'trial', 'trialing', false],
      // A look-alike slug without a direct registration record.
      ['org-lookalike', 'u-1111111111', 'trial', 'trialing', false],
    ];
    for (const [id, slug, plan, status, direct] of orgs) {
      await db.query(`
        INSERT INTO organizations(id, name, slug, plan, billing_status, expires_at, grace_until, created_at)
        VALUES ($1, $1, $2, $3, $4, 100, 200, 1)
      `, [id, slug, plan, status]);
      if (direct) {
        await db.query(`
          INSERT INTO audit_events(org_id, actor_type, action, at) VALUES ($1, 'user', 'auth.direct-register', 1)
        `, [id]);
      }
    }
    await migrate(db, { log: () => {} });
    const rows = Object.fromEntries((await db.query(`
      SELECT id, plan, billing_status, expires_at, grace_until FROM organizations
    `)).rows.map(row => [row.id, row]));
    assert.deepEqual(rows['personal-trial'], {
      id: 'personal-trial', plan: 'personal', billing_status: 'active', expires_at: null, grace_until: null,
    });
    assert.equal(rows['personal-paid'].plan, 'business');
    assert.equal(rows['org-trial'].plan, 'trial');
    assert.equal(rows['org-trial'].billing_status, 'trialing');
    assert.equal(rows['org-lookalike'].plan, 'trial');
    const columns = (await db.query(`
      SELECT column_name FROM information_schema.columns
      WHERE table_schema = 'upgrade011' AND table_name = 'controllers' AND column_name = 'installation_id'
    `)).rows;
    assert.equal(columns.length, 1);
  } finally { await db.end(); }
});
