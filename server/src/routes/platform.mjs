import { randomUUID } from 'node:crypto';
import { platformContext } from '../auth.mjs';
import { adminActor, audit } from '../audit.mjs';
import { all, isUniqueViolation, one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';
import { endSessions } from '../services/sessions.mjs';
import { hash, token, uuidPattern } from '../util.mjs';
import { insertUser, issueSetupToken, normalizeEmail } from './users.mjs';

const orgParams = { type: 'object', required: ['id'], properties: { id: { type: 'string', pattern: '^[a-z0-9-]{1,64}$' } } };
const slugPattern = '^[a-z0-9](?:[a-z0-9-]{0,38}[a-z0-9])?$';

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
    return all(db, `
      SELECT o.id, o.name, o.slug, o.plan, o.device_limit AS "deviceLimit", o.disabled, o.created_at AS "createdAt",
             o.allow_external_assistance AS "allowExternalAssistance", o.network_shard AS "networkShard",
             (SELECT COUNT(*)::int FROM devices d WHERE d.org_id = o.id) AS "deviceCount",
             (SELECT COUNT(*)::int FROM controllers c WHERE c.org_id = o.id) AS "controllerCount"
      FROM organizations o ORDER BY o.created_at
    `);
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
          deviceLimit: { type: ['integer', 'null'], minimum: 0 },
          networkShard: { type: 'string', pattern: slugPattern },
          owner: {
            type: 'object', required: ['email', 'name'], additionalProperties: false,
            properties: { email: { type: 'string', pattern: '^[^\\s@]{1,64}@[^\\s@]{1,190}\\.[^\\s@]{2,}$' },
              name: { type: 'string', minLength: 1, maxLength: 100 } },
          },
        },
      },
    },
  }, async request => {
    const context = await platformContext(app, request);
    const { name, slug, plan = 'standard', deviceLimit = null, owner } = request.body;
    const shard = validateShard(request.body.networkShard ?? 'default');
    if (!name.trim()) throw issue(400, 'INVALID_REQUEST', '请输入有效的组织名称');
    const id = randomUUID();
    try {
      return await transaction(db, async client => {
        await client.query(`
          INSERT INTO organizations (id, name, slug, plan, device_limit, network_shard, created_at)
          VALUES ($1, $2, $3, $4, $5, $6, $7)
        `, [id, name.trim(), slug, plan, deviceLimit, shard, now()]);
        const credential = await issueToken(client, id, 'Initial owner token');
        let firstOwner;
        if (owner) {
          const ownerId = await insertUser(client, { orgId: id, email: normalizeEmail(owner.email), name: owner.name.trim(),
            role: 'owner' }, now());
          firstOwner = { id: ownerId, ...await issueSetupToken(client, ownerId, now()) };
        }
        await audit(client, now(), { ...adminActor(context, request), orgId: id, action: 'organization.create',
          targetType: 'organization', targetId: id, detail: { name: name.trim(), slug, plan, deviceLimit, networkShard: shard } });
        return { id, name: name.trim(), slug, networkShard: shard, token: credential.token, owner: firstOwner };
      });
    } catch (error) {
      if (isUniqueViolation(error)) throw issue(409, 'ORGANIZATION_EXISTS', '组织标识已被使用');
      throw error;
    }
  });

  app.patch('/v1/platform/organizations/:id', {
    config: { invalidMessage: '需要提供有效的组织设置' },
    schema: {
      tags, summary: 'Update an organization (plan, limits, suspension, network shard)', params: orgParams,
      body: {
        type: 'object', minProperties: 1, additionalProperties: false,
        properties: {
          name: { type: 'string', minLength: 1, maxLength: 100 },
          plan: { type: 'string', minLength: 1, maxLength: 40 },
          deviceLimit: { type: ['integer', 'null'], minimum: 0 },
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
    const touchedShards = await transaction(db, async client => {
      const current = await one(client, 'SELECT * FROM organizations WHERE id = $1 FOR UPDATE', [id]);
      if (!current) throw issue(404, 'ORGANIZATION_NOT_FOUND', '组织不存在');
      if (id === app.desk.defaultOrgId && body.disabled) throw issue(409, 'DEFAULT_ORGANIZATION', '不能暂停默认组织');
      const nextShard = requestedShard ?? current.network_shard;
      const shardChanged = nextShard !== current.network_shard;
      await client.query(`
        UPDATE organizations SET name = $2, plan = $3, device_limit = $4, disabled = $5,
          allow_external_assistance = $6, network_shard = $7
        WHERE id = $1
      `, [id, body.name?.trim() ?? current.name, body.plan ?? current.plan,
        'deviceLimit' in body ? body.deviceLimit : current.device_limit,
        body.disabled ?? current.disabled, body.allowExternalAssistance ?? current.allow_external_assistance, nextShard]);
      if (body.disabled || shardChanged) {
        await client.query(`
          DELETE FROM leases WHERE device_id IN (SELECT id FROM devices WHERE org_id = $1)
            OR controller_id IN (SELECT id FROM controllers WHERE org_id = $1)
        `, [id]);
        await endSessions(client, now(), body.disabled ? 'organization-disabled' : 'network-shard-changed');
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
      return [...new Set([current.network_shard, nextShard])];
    });
    for (const shard of touchedShards) await app.desk.publishPolicy(shard);
    return { ok: true };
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
