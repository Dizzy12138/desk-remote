import { randomUUID } from 'node:crypto';
import { adminContext } from '../auth.mjs';
import { adminActor, audit } from '../audit.mjs';
import { all, isUniqueViolation, one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';
import { nodeTag } from '../providers/headscale.mjs';
import { dropGrantsFor } from '../services/access.mjs';
import { assertCanAddUser } from '../services/billing.mjs';
import { endSessions, notifyLeasesRevoked } from '../services/sessions.mjs';
import { durations, hash, token, uuidPattern, validName } from '../util.mjs';

const idParams = { type: 'object', required: ['id'], properties: { id: { type: 'string', pattern: uuidPattern } } };
const roleProperty = { type: 'string', enum: ['owner', 'admin', 'operator', 'auditor', 'member'] };
const emailPattern = /^[^\s@]{1,64}@[^\s@]{1,190}\.[^\s@]{2,}$/;

/** Issues a one-time password setup link token, replacing older ones. */
export async function issueSetupToken(client, userId, timestamp) {
  const value = token();
  const expires = timestamp + durations.userSetup;
  await client.query('DELETE FROM user_setup_tokens WHERE user_id = $1', [userId]);
  await client.query('INSERT INTO user_setup_tokens (token_hash, user_id, expires) VALUES ($1, $2, $3)',
    [hash(value), userId, expires]);
  return { setupToken: value, setupExpires: expires };
}

/** Inserts a person, enforcing organization user quotas. Throws USER_EXISTS for a duplicate email in the organization. */
export async function insertUser(client, { orgId, email, name, role, oidcSubject = null }, timestamp) {
  await assertCanAddUser(client, orgId, timestamp);
  const id = randomUUID();
  try {
    await client.query('SAVEPOINT insert_user');
    await client.query(`
      INSERT INTO users (id, org_id, email, name, role, oidc_subject, created_at) VALUES ($1, $2, $3, $4, $5, $6, $7)
    `, [id, orgId, email, name, role, oidcSubject, timestamp]);
    await client.query('RELEASE SAVEPOINT insert_user');
  } catch (error) {
    await client.query('ROLLBACK TO SAVEPOINT insert_user');
    if (isUniqueViolation(error)) throw issue(409, 'USER_EXISTS', '该邮箱已在组织中');
    throw error;
  }
  return id;
}

export const normalizeEmail = email => (typeof email === 'string' ? email.trim().toLowerCase() : '');

/** People in an organization: invitation, roles, suspension, removal and password resets. */
export default async function userRoutes(app) {
  const { db, now } = app.desk;
  const tags = ['users'];

  // Owners can only be appointed, changed or removed by owners.
  const requireOwnerFor = (context, ...roles) => {
    if (roles.includes('owner') && context.role !== 'owner') throw issue(403, 'FORBIDDEN', '只有所有者可以管理所有者');
  };

  async function activeOwnersExcept(client, orgId, userId) {
    return (await one(client, `
      SELECT COUNT(*)::int AS count FROM users WHERE org_id = $1 AND role = 'owner' AND NOT disabled AND id <> $2
    `, [orgId, userId])).count;
  }

  async function loadTarget(client, context, id) {
    const target = await one(client, 'SELECT * FROM users WHERE id = $1 AND org_id = $2 FOR UPDATE', [id, context.orgId]);
    if (!target) throw issue(404, 'USER_NOT_FOUND', '用户不存在');
    return target;
  }

  /** Ends everything a person currently holds: web sessions and remote sessions from their controllers. */
  async function revokePerson(client, userId, reason) {
    await client.query('DELETE FROM web_sessions WHERE user_id = $1', [userId]);
    const { rows } = await client.query(`
      DELETE FROM leases WHERE controller_id IN (SELECT id FROM controllers WHERE user_id = $1) RETURNING id, device_id
    `, [userId]);
    await endSessions(client, now(), reason);
    return rows;
  }

  app.get('/v1/admin/users', { schema: { tags, summary: 'People in the organization' } }, async request => {
    const { orgId } = await adminContext(app, request);
    return all(db, `
      SELECT u.id, u.email, u.name, u.role, u.disabled, u.totp_enabled AS "totpEnabled",
             u.password_hash IS NOT NULL AS "hasPassword", u.oidc_subject IS NOT NULL AS "sso",
             u.last_login_at AS "lastLoginAt", u.created_at AS "createdAt",
             COALESCE((SELECT array_agg(m.group_id ORDER BY m.group_id) FROM user_group_members m WHERE m.user_id = u.id), '{}')
               AS "groupIDs",
             (SELECT COUNT(*)::int FROM controllers c WHERE c.user_id = u.id) AS "controllerCount"
      FROM users u WHERE u.org_id = $1 ORDER BY lower(u.name), u.email
    `, [orgId]);
  });

  app.post('/v1/admin/users', {
    config: { invalidMessage: '请输入有效的邮箱、姓名和角色' },
    schema: {
      tags, summary: 'Invite a person (returns a one-time password setup link token)',
      body: {
        type: 'object', required: ['email', 'name', 'role'], additionalProperties: false,
        properties: { email: { type: 'string', maxLength: 254 }, name: { type: 'string', minLength: 1, maxLength: 100 }, role: roleProperty },
      },
    },
  }, async request => {
    const context = await adminContext(app, request, 'users');
    const email = normalizeEmail(request.body.email);
    const { name, role } = request.body;
    if (!emailPattern.test(email) || !validName(name)) throw issue(400, 'INVALID_REQUEST', '请输入有效的邮箱、姓名和角色');
    requireOwnerFor(context, role);
    return transaction(db, async client => {
      const id = await insertUser(client, { orgId: context.orgId, email, name: name.trim(), role }, now());
      const setup = await issueSetupToken(client, id, now());
      await audit(client, now(), { ...adminActor(context, request), action: 'user.create', targetType: 'user',
        targetId: id, detail: { email, role } });
      return { id, ...setup };
    });
  });

  app.patch('/v1/admin/users/:id', {
    config: { invalidMessage: '需要提供姓名、角色或启用状态' },
    schema: {
      tags, summary: 'Change a person’s name, role or suspension', params: idParams,
      body: {
        type: 'object', minProperties: 1, additionalProperties: false,
        properties: { name: { type: 'string', minLength: 1, maxLength: 100 }, role: roleProperty, disabled: { type: 'boolean' } },
      },
    },
  }, async request => {
    const context = await adminContext(app, request, 'users');
    const { id } = request.params;
    const { name, role, disabled } = request.body;
    if (name !== undefined && !validName(name)) throw issue(400, 'INVALID_REQUEST', '请输入有效的姓名');
    const revoked = await transaction(db, async client => {
      const target = await loadTarget(client, context, id);
      requireOwnerFor(context, target.role, role);
      const roleChange = role !== undefined && role !== target.role;
      const suspending = disabled === true && !target.disabled;
      if (context.userId === id && (roleChange || suspending)) {
        throw issue(409, 'SELF_CHANGE', '不能修改自己的角色或暂停自己');
      }
      if (target.role === 'owner' && (roleChange || suspending) && !await activeOwnersExcept(client, context.orgId, id)) {
        throw issue(409, 'LAST_OWNER', '组织至少需要一位有效的所有者');
      }
      await client.query('UPDATE users SET name = $2, role = $3, disabled = $4 WHERE id = $1',
        [id, name?.trim() ?? target.name, role ?? target.role, disabled ?? target.disabled]);
      let leases = [];
      if (suspending) leases = await revokePerson(client, id, 'user-disabled');
      else if (roleChange) await client.query('DELETE FROM web_sessions WHERE user_id = $1', [id]);
      await audit(client, now(), { ...adminActor(context, request), action: 'user.update', targetType: 'user',
        targetId: id, detail: request.body });
      return leases;
    });
    await app.desk.publishPolicy();
    await notifyLeasesRevoked(app.desk.bus, revoked, request.log);
    return { ok: true };
  });

  app.delete('/v1/admin/users/:id', {
    schema: { tags, summary: 'Remove a person and their personal controllers', params: idParams },
  }, async request => {
    const context = await adminContext(app, request, 'users');
    const { id } = request.params;
    const { controllers, shard, leases } = await transaction(db, async client => {
      const org = await one(client, 'SELECT network_shard FROM organizations WHERE id = $1', [context.orgId]);
      const target = await loadTarget(client, context, id);
      requireOwnerFor(context, target.role);
      if (context.userId === id) throw issue(409, 'SELF_CHANGE', '不能删除自己');
      if (target.role === 'owner' && !await activeOwnersExcept(client, context.orgId, id)) {
        throw issue(409, 'LAST_OWNER', '组织至少需要一位有效的所有者');
      }
      const owned = (await all(client, 'SELECT id FROM controllers WHERE user_id = $1', [id])).map(row => row.id);
      const revoked = await revokePerson(client, id, 'user-deleted');
      await dropGrantsFor(client, 'user', id);
      for (const controller of owned) await dropGrantsFor(client, 'controller', controller);
      await client.query('DELETE FROM users WHERE id = $1', [id]);
      await endSessions(client, now(), 'user-deleted');
      await audit(client, now(), { ...adminActor(context, request), action: 'user.delete', targetType: 'user',
        targetId: id, detail: { email: target.email, controllers: owned.length } });
      return { controllers: owned, shard: org?.network_shard ?? 'default', leases: revoked };
    });
    await app.desk.publishPolicy(shard);
    await notifyLeasesRevoked(app.desk.bus, leases, request.log);
    for (const controller of controllers) {
      await app.desk.network?.forShard(shard).removeNodes?.(nodeTag('controller', controller))
        .catch(error => app.log.warn({ err: error, shard }, 'failed to remove network node'));
    }
    return { ok: true };
  });

  app.post('/v1/admin/users/:id/reset', {
    config: { invalidMessage: '请求参数无效' },
    schema: {
      tags, summary: 'Issue a new password setup link (optionally clearing two-factor authentication)', params: idParams,
      body: { type: 'object', additionalProperties: false, properties: { resetTotp: { type: 'boolean' } } },
    },
  }, async request => {
    const context = await adminContext(app, request, 'users');
    const { id } = request.params;
    const resetTotp = request.body?.resetTotp === true;
    return transaction(db, async client => {
      const target = await loadTarget(client, context, id);
      requireOwnerFor(context, target.role);
      if (context.userId === id) throw issue(409, 'SELF_CHANGE', '请在账号设置中修改自己的密码');
      if (resetTotp) {
        await client.query('UPDATE users SET totp_enabled = FALSE, totp_secret = NULL, totp_last_step = NULL WHERE id = $1', [id]);
      }
      await client.query('UPDATE users SET failed_logins = 0, locked_until = NULL WHERE id = $1', [id]);
      await client.query('DELETE FROM web_sessions WHERE user_id = $1', [id]);
      const setup = await issueSetupToken(client, id, now());
      await audit(client, now(), { ...adminActor(context, request), action: 'user.reset', targetType: 'user',
        targetId: id, detail: { resetTotp } });
      return setup;
    });
  });
}
