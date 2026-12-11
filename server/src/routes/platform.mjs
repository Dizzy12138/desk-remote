import { randomUUID } from 'node:crypto';
import { platformContext } from '../auth.mjs';
import { adminActor, audit } from '../audit.mjs';
import { all, isUniqueViolation, one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';
import { DAY_MS, DEFAULT_GRACE_DAYS, evaluateEntitlement } from '../services/billing.mjs';
import { endSessions, notifyLeasesRevoked } from '../services/sessions.mjs';
import { hash, token, uuidPattern } from '../util.mjs';
import { insertUser, issueSetupToken, normalizeEmail } from './users.mjs';

const orgParams = { type: 'object', required: ['id'], properties: { id: { type: 'string', pattern: '^[a-z0-9-]{1,64}$' } } };
const slugPattern = '^[a-z0-9](?:[a-z0-9-]{0,38}[a-z0-9])?$';
const domainPattern = '^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$';
const emailPattern = '^[^\\s@]{1,64}@[^\\s@]{1,190}\\.[^\\s@]{2,}$';

/** Platform operator routes (hosted service). Only the platform key may call them. */
export default async function platformRoutes(app) {
  const { db, now } = app.desk;
  const tags = ['platform'];

  async function issueToken(client, orgId, name) {
    const value = token();
    const id = randomUUID();
    await client.query('INSERT INTO api_tokens (id, org_id, name, token_hash, created_at) VALUES ($1, $2, $3, $4, $5)',
      [id, orgId, name, hash(value), now()]);
    return { id, token: value };
  }

  function validateShard(shardId) {
    if (!shardId) return 'default';
    if (app.desk.network && !app.desk.network.hasShard(shardId)) {
      throw issue(400, 'NETWORK_SHARD_INVALID', `组网分片 ${shardId} 未配置`);
    }
    return shardId;
  }

  app.get('/v1/platform/network-shards', { schema: { tags, summary: 'Configured Headscale network shards and tenant counts' } },
    async request => {
      await platformContext(app, request);
      const configured = app.desk.network?.shardIds() ?? ['default'];
      const usage = await all(db, `
        SELECT o.network_shard AS shard,
               COUNT(DISTINCT o.id)::int AS "organizationCount",
               COUNT(d.id)::int AS "deviceCount"
        FROM organizations o LEFT JOIN devices d ON d.org_id = o.id
        GROUP BY o.network_shard
      `);
      const usageByShard = new Map(usage.map(row => [row.shard, row]));
      return {
        managed: Boolean(app.desk.network),
        shards: configured.map(id => ({
          id,
          server: app.desk.network ? app.desk.network.forShard(id).server : null,
          organizationCount: usageByShard.get(id)?.organizationCount ?? 0,
          deviceCount: usageByShard.get(id)?.deviceCount ?? 0,
        })),
      };
    });

  app.get('/v1/platform/organizations', { schema: { tags, summary: 'List organizations' } }, async request => {
    await platformContext(app, request);
    const timestamp = now();
    const rows = await all(db, `
      SELECT o.id, o.name, o.slug, o.plan, o.device_limit, o.user_limit, o.concurrent_session_limit,
             o.billing_status, o.expires_at, o.grace_until, o.custom_domain, o.billing_customer_id, o.billing_email,
             o.disabled, o.created_at AS "createdAt",
             o.allow_external_assistance AS "allowExternalAssistance", o.network_shard AS "networkShard",
             (SELECT COUNT(*)::int FROM devices d WHERE d.org_id = o.id) AS "deviceCount",
             (SELECT COUNT(*)::int FROM controllers c WHERE c.org_id = o.id) AS "controllerCount",
             (SELECT COUNT(*)::int FROM users u WHERE u.org_id = o.id) AS "userCount",
             (SELECT COUNT(*)::int FROM leases l JOIN devices d ON d.id = l.device_id
              WHERE d.org_id = o.id AND l.expires > $1) AS "activeSessionCount"
      FROM organizations o ORDER BY o.created_at
    `, [timestamp]);
    return rows.map(row => {
      const entitlement = evaluateEntitlement(row, timestamp);
      return {
        id: row.id,
        name: row.name,
        slug: row.slug,
        plan: row.plan,
        planName: entitlement.plan.name,
        billingStatus: row.billing_status,
        lifecycleState: entitlement.lifecycleState,
        deviceLimit: entitlement.limits.deviceLimit,
        userLimit: entitlement.limits.userLimit,
        concurrentSessionLimit: entitlement.limits.concurrentSessionLimit,
        expiresAt: row.expires_at ?? null,
        graceUntil: row.grace_until ?? null,
        customDomain: row.custom_domain ?? null,
        billingCustomerId: row.billing_customer_id ?? null,
        billingEmail: row.billing_email ?? null,
        disabled: row.disabled,
        createdAt: row.createdAt,
        allowExternalAssistance: row.allowExternalAssistance,
        networkShard: row.networkShard,
        deviceCount: row.deviceCount,
        controllerCount: row.controllerCount,
        userCount: row.userCount,
        activeSessionCount: row.activeSessionCount,
      };
    });
  });

  app.post('/v1/platform/organizations', {
    config: { invalidMessage: '需要组织名称和由小写字母、数字、连字符组成的标识' },
    schema: {
      tags, summary: 'Create an organization and its first administration token',
      body: {
        type: 'object', required: ['name', 'slug'], additionalProperties: false,
        properties: {
          name: { type: 'string', minLength: 1, maxLength: 100 },
          slug: { type: 'string', pattern: slugPattern },
          plan: { type: 'string', minLength: 1, maxLength: 40 },
          billingStatus: { type: 'string', enum: ['trialing', 'active', 'past_due', 'canceled'] },
          deviceLimit: { type: ['integer', 'null'], minimum: 0 },
          userLimit: { type: ['integer', 'null'], minimum: 0 },
          concurrentSessionLimit: { type: ['integer', 'null'], minimum: 0 },
          expiresAt: { type: ['integer', 'null'], minimum: 0 },
          graceUntil: { type: ['integer', 'null'], minimum: 0 },
          customDomain: { anyOf: [{ type: 'string', maxLength: 253, pattern: domainPattern }, { type: 'null' }] },
          billingCustomerId: { type: ['string', 'null'], maxLength: 128 },
          billingEmail: { anyOf: [{ type: 'string', maxLength: 254, pattern: emailPattern }, { type: 'null' }] },
          networkShard: { type: 'string', pattern: slugPattern },
          owner: {
            type: 'object', required: ['email', 'name'], additionalProperties: false,
            properties: { email: { type: 'string', pattern: emailPattern },
              name: { type: 'string', minLength: 1, maxLength: 100 } },
          },
        },
      },
    },
  }, async request => {
    const context = await platformContext(app, request);
    const {
      name, slug, plan = 'standard', deviceLimit = null, userLimit = null, concurrentSessionLimit = null,
      expiresAt = null, owner,
    } = request.body;
    const billingStatus = request.body.billingStatus ?? (plan === 'trial' ? 'trialing' : 'active');
    const graceUntil = request.body.graceUntil !== undefined
      ? request.body.graceUntil
      : (expiresAt != null ? expiresAt + DEFAULT_GRACE_DAYS * DAY_MS : null);
    const customDomain = request.body.customDomain?.trim().toLowerCase() ?? null;
    const billingCustomerId = request.body.billingCustomerId?.trim() ?? null;
    const billingEmail = request.body.billingEmail ? normalizeEmail(request.body.billingEmail) : (owner ? normalizeEmail(owner.email) : null);
    const shard = validateShard(request.body.networkShard ?? 'default');
    if (!name.trim()) throw issue(400, 'INVALID_REQUEST', '请输入有效的组织名称');
    const id = randomUUID();
    try {
      return await transaction(db, async client => {
        await client.query(`
          INSERT INTO organizations (
            id, name, slug, plan, billing_status, device_limit, user_limit, concurrent_session_limit,
            expires_at, grace_until, custom_domain, billing_customer_id, billing_email, network_shard, created_at
          ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15)
        `, [
          id, name.trim(), slug, plan, billingStatus, deviceLimit, userLimit, concurrentSessionLimit,
          expiresAt, graceUntil, customDomain, billingCustomerId, billingEmail, shard, now(),
        ]);
        const credential = await issueToken(client, id, 'Initial owner token');
        let firstOwner;
        if (owner) {
          const ownerId = await insertUser(client, { orgId: id, email: normalizeEmail(owner.email), name: owner.name.trim(),
            role: 'owner' }, now());
          firstOwner = { id: ownerId, ...await issueSetupToken(client, ownerId, now()) };
        }
        await audit(client, now(), { ...adminActor(context, request), orgId: id, action: 'organization.create',
          targetType: 'organization', targetId: id, detail: {
            name: name.trim(), slug, plan, billingStatus, deviceLimit, userLimit, concurrentSessionLimit,
            expiresAt, graceUntil, customDomain, networkShard: shard,
          } });
        return { id, name: name.trim(), slug, plan, networkShard: shard, token: credential.token, owner: firstOwner };
      });
    } catch (error) {
      if (isUniqueViolation(error)) {
        if (error.constraint === 'organizations_custom_domain_key') {
          throw issue(409, 'CUSTOM_DOMAIN_CONFLICT', '该自定义域名已绑定其他组织');
        }
        throw issue(409, 'ORGANIZATION_EXISTS', '组织标识已被使用');
      }
      throw error;
    }
  });

  app.patch('/v1/platform/organizations/:id', {
    config: { invalidMessage: '需要提供有效的组织设置' },
    schema: {
      tags, summary: 'Update an organization (plan, quotas, expiration, suspension, custom domain, network shard)', params: orgParams,
      body: {
        type: 'object', minProperties: 1, additionalProperties: false,
        properties: {
          name: { type: 'string', minLength: 1, maxLength: 100 },
          plan: { type: 'string', minLength: 1, maxLength: 40 },
          billingStatus: { type: 'string', enum: ['trialing', 'active', 'past_due', 'canceled'] },
          deviceLimit: { type: ['integer', 'null'], minimum: 0 },
          userLimit: { type: ['integer', 'null'], minimum: 0 },
          concurrentSessionLimit: { type: ['integer', 'null'], minimum: 0 },
          expiresAt: { type: ['integer', 'null'], minimum: 0 },
          graceUntil: { type: ['integer', 'null'], minimum: 0 },
          customDomain: { anyOf: [{ type: 'string', maxLength: 253, pattern: domainPattern }, { type: 'null' }] },
          billingCustomerId: { type: ['string', 'null'], maxLength: 128 },
          billingEmail: { anyOf: [{ type: 'string', maxLength: 254, pattern: emailPattern }, { type: 'null' }] },
          disabled: { type: 'boolean' },
          allowExternalAssistance: { type: 'boolean' },
          networkShard: { type: 'string', pattern: slugPattern },
        },
      },
    },
  }, async request => {
    const context = await platformContext(app, request);
    const { id } = request.params;
    const body = request.body;
    const requestedShard = body.networkShard !== undefined ? validateShard(body.networkShard) : undefined;
    try {
      const { touchedShards, revoked } = await transaction(db, async client => {
        const current = await one(client, 'SELECT * FROM organizations WHERE id = $1 FOR UPDATE', [id]);
        if (!current) throw issue(404, 'ORGANIZATION_NOT_FOUND', '组织不存在');
        if (id === app.desk.defaultOrgId && body.disabled) throw issue(409, 'DEFAULT_ORGANIZATION', '不能暂停默认组织');
        const nextShard = requestedShard ?? current.network_shard;
        const shardChanged = nextShard !== current.network_shard;
        const nextExpires = 'expiresAt' in body ? body.expiresAt : current.expires_at;
        const nextGrace = 'graceUntil' in body
          ? body.graceUntil
          : ('expiresAt' in body ? (nextExpires != null ? nextExpires + DEFAULT_GRACE_DAYS * DAY_MS : null) : current.grace_until);
        const nextBillingStatus = body.billingStatus ?? current.billing_status;
        const nextCustomDomain = 'customDomain' in body
          ? (body.customDomain ? body.customDomain.trim().toLowerCase() : null)
          : current.custom_domain;
        const nextCustomerId = 'billingCustomerId' in body ? (body.billingCustomerId?.trim() ?? null) : current.billing_customer_id;
        const nextBillingEmail = 'billingEmail' in body
          ? (body.billingEmail ? normalizeEmail(body.billingEmail) : null)
          : current.billing_email;

        await client.query(`
          UPDATE organizations SET
            name = $2, plan = $3, billing_status = $4,
            device_limit = $5, user_limit = $6, concurrent_session_limit = $7,
            expires_at = $8, grace_until = $9, custom_domain = $10,
            billing_customer_id = $11, billing_email = $12,
            disabled = $13, allow_external_assistance = $14, network_shard = $15
          WHERE id = $1
        `, [
          id,
          body.name?.trim() ?? current.name,
          body.plan ?? current.plan,
          nextBillingStatus,
          'deviceLimit' in body ? body.deviceLimit : current.device_limit,
          'userLimit' in body ? body.userLimit : current.user_limit,
          'concurrentSessionLimit' in body ? body.concurrentSessionLimit : current.concurrent_session_limit,
          nextExpires,
          nextGrace,
          nextCustomDomain,
          nextCustomerId,
          nextBillingEmail,
          body.disabled ?? current.disabled,
          body.allowExternalAssistance ?? current.allow_external_assistance,
          nextShard,
        ]);

        const hardExpired = (nextExpires != null && (nextGrace ?? nextExpires) <= now()) ||
          (nextBillingStatus === 'canceled' && (nextExpires == null || nextExpires <= now()));
        let leases = [];
        if (body.disabled || shardChanged || hardExpired) {
          leases = (await client.query(`
            DELETE FROM leases WHERE device_id IN (SELECT id FROM devices WHERE org_id = $1)
              OR controller_id IN (SELECT id FROM controllers WHERE org_id = $1)
            RETURNING id, device_id
          `, [id])).rows;
          const reason = body.disabled
            ? 'organization-disabled'
            : (shardChanged ? 'network-shard-changed' : 'subscription-expired');
          await endSessions(client, now(), reason);
        }
        if (shardChanged) {
          await client.query(`
            DELETE FROM network_admissions WHERE tag IN (
              SELECT 'tag:desk-host-' || id FROM devices WHERE org_id = $1
              UNION
              SELECT 'tag:desk-controller-' || id FROM controllers WHERE org_id = $1
            )
          `, [id]);
        }
        await audit(client, now(), { ...adminActor(context, request), orgId: id, action: 'organization.update',
          targetType: 'organization', targetId: id, detail: body });
        return { touchedShards: [...new Set([current.network_shard, nextShard])], revoked: leases };
      });
      for (const shard of touchedShards) await app.desk.publishPolicy(shard);
      await notifyLeasesRevoked(app.desk.bus, revoked, request.log);
      return { ok: true };
    } catch (error) {
      if (isUniqueViolation(error)) throw issue(409, 'CUSTOM_DOMAIN_CONFLICT', '该自定义域名已绑定其他组织');
      throw error;
    }
  });

  app.post('/v1/platform/organizations/:id/tokens', {
    config: { invalidMessage: '请输入有效的令牌名称' },
    schema: {
      tags, summary: 'Issue an additional organization administration token', params: orgParams,
      body: { type: 'object', required: ['name'], properties: { name: { type: 'string', minLength: 1, maxLength: 100 } } },
    },
  }, async request => {
    const context = await platformContext(app, request);
    const { id } = request.params;
    return transaction(db, async client => {
      if (!await one(client, 'SELECT 1 FROM organizations WHERE id = $1', [id])) {
        throw issue(404, 'ORGANIZATION_NOT_FOUND', '组织不存在');
      }
      const credential = await issueToken(client, id, request.body.name.trim());
      await audit(client, now(), { ...adminActor(context, request), orgId: id, action: 'token.create',
        targetType: 'api_token', targetId: credential.id, detail: { name: request.body.name.trim() } });
      return credential;
    });
  });

  app.delete('/v1/platform/organizations/:id', {
    schema: {
      tags,
      summary: 'Permanently delete a non-default organization, revoking sessions and removing network nodes',
      params: orgParams,
    },
  }, async request => {
    const context = await platformContext(app, request);
    const { id } = request.params;
    if (id === app.desk.defaultOrgId) {
      throw issue(409, 'DEFAULT_ORGANIZATION', '不能删除默认组织');
    }
    const removed = await transaction(db, async client => {
      const current = await one(client, 'SELECT id, name, slug, network_shard FROM organizations WHERE id = $1 FOR UPDATE', [id]);
      if (!current) throw issue(404, 'ORGANIZATION_NOT_FOUND', '组织不存在');
      const hostIds = (await all(client, 'SELECT id FROM devices WHERE org_id = $1', [id])).map(r => r.id);
      const ctrlIds = (await all(client, 'SELECT id FROM controllers WHERE org_id = $1', [id])).map(r => r.id);
      await client.query(`
        DELETE FROM network_admissions WHERE tag IN (
          SELECT 'tag:desk-host-' || id FROM devices WHERE org_id = $1
          UNION
          SELECT 'tag:desk-controller-' || id FROM controllers WHERE org_id = $1
        )
      `, [id]);
      // End sessions explicitly rather than by cascade: cross-organization sessions (external assistance in either
      // direction) keep a history row in the other organization, which must be closed, and the other side's host or
      // controller must be told.
      const leases = (await client.query(`
        DELETE FROM leases WHERE device_id IN (SELECT id FROM devices WHERE org_id = $1)
          OR controller_id IN (SELECT id FROM controllers WHERE org_id = $1)
        RETURNING id, device_id
      `, [id])).rows;
      await endSessions(client, now(), 'organization-deleted');
      await client.query('DELETE FROM sessions_history WHERE device_org_id = $1 AND controller_org_id = $1', [id]);
      await client.query('DELETE FROM organizations WHERE id = $1', [id]);
      await audit(client, now(), {
        ...adminActor(context, request),
        orgId: null,
        action: 'organization.delete',
        targetType: 'organization',
        targetId: id,
        detail: { slug: current.slug, name: current.name },
      });
      return { shard: current.network_shard, hostIds, ctrlIds, leases };
    });

    await app.desk.publishPolicy(removed.shard);
    await notifyLeasesRevoked(app.desk.bus, removed.leases, request.log);
    if (app.desk.network) {
      const shardNet = app.desk.network.forShard(removed.shard);
      if (shardNet.removeNodes) {
        for (const hid of removed.hostIds) {
          await shardNet.removeNodes(`tag:desk-host-${hid}`).catch(() => {});
        }
        for (const cid of removed.ctrlIds) {
          await shardNet.removeNodes(`tag:desk-controller-${cid}`).catch(() => {});
        }
      }
    }
    return { ok: true };
  });

  app.delete('/v1/platform/tokens/:id', {
    schema: {
      tags, summary: 'Revoke an organization administration token',
      params: { type: 'object', required: ['id'], properties: { id: { type: 'string', pattern: uuidPattern } } },
    },
  }, async request => {
    const context = await platformContext(app, request);
    const revoked = await one(db, 'UPDATE api_tokens SET revoked_at = $1 WHERE id = $2 AND revoked_at IS NULL RETURNING org_id',
      [now(), request.params.id]);
    if (!revoked) throw issue(404, 'TOKEN_NOT_FOUND', '令牌不存在');
    await audit(db, now(), { ...adminActor(context, request), orgId: revoked.org_id, action: 'token.revoke',
      targetType: 'api_token', targetId: request.params.id });
    return { ok: true };
  });
}
