import { randomUUID } from 'node:crypto';
import { adminContext } from '../auth.mjs';
import { adminActor, audit } from '../audit.mjs';
import { all, isUniqueViolation, one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';
import { dropGrantsFor, revokeStaleLeases } from '../services/access.mjs';
import { notifyLeasesRevoked } from '../services/sessions.mjs';
import { uuidPattern, validName } from '../util.mjs';

const idParams = { type: 'object', required: ['id'], properties: { id: { type: 'string', pattern: uuidPattern } } };
const idList = { type: 'array', maxItems: 5000, items: { type: 'string', pattern: uuidPattern } };

/** Group kinds share one implementation. */
const kinds = [
  { path: 'device-groups', table: 'device_groups', members: 'device_group_members', memberColumn: 'device_id',
    memberTable: 'devices', listKey: 'deviceIDs', grantKind: 'device_group', label: '设备' },
  { path: 'user-groups', table: 'user_groups', members: 'user_group_members', memberColumn: 'user_id',
    memberTable: 'users', listKey: 'userIDs', grantKind: 'user_group', label: '用户' },
];

/** Where grant subjects and targets live; each must belong to the caller's organization. */
const grantObjects = {
  user: { table: 'users', name: 'name' },
  user_group: { table: 'user_groups', name: 'name' },
  controller: { table: 'controllers', name: 'name' },
  device: { table: 'devices', name: 'name' },
  device_group: { table: 'device_groups', name: 'name' },
};

/** Device groups, user groups and access grants. */
export default async function groupRoutes(app) {
  const { db, now } = app.desk;
  const tags = ['access'];

  async function checkMembers(client, kind, orgId, ids) {
    const unique = [...new Set(ids)];
    const { count } = await one(client, `SELECT COUNT(*)::int AS count FROM ${kind.memberTable} WHERE id = ANY($1) AND org_id = $2`,
      [unique, orgId]);
    if (count !== unique.length) throw issue(400, 'INVALID_REQUEST', `成员包含无效${kind.label}`);
    return unique;
  }

  async function setMembers(client, kind, groupId, ids) {
    await client.query(`DELETE FROM ${kind.members} WHERE group_id = $1`, [groupId]);
    await client.query(`INSERT INTO ${kind.members} (group_id, ${kind.memberColumn}) SELECT $1, unnest($2::text[])`, [groupId, ids]);
  }

  const duplicateName = error => {
    if (isUniqueViolation(error)) throw issue(409, 'GROUP_EXISTS', '已有同名分组');
    throw error;
  };

  app.get('/v1/admin/groups', { schema: { tags, summary: 'Device groups and user groups' } }, async request => {
    const { orgId } = await adminContext(app, request);
    const result = {};
    for (const kind of kinds) {
      result[kind.path === 'device-groups' ? 'deviceGroups' : 'userGroups'] = await all(db, `
        SELECT g.id, g.name, COALESCE(array_agg(m.${kind.memberColumn} ORDER BY m.${kind.memberColumn})
          FILTER (WHERE m.${kind.memberColumn} IS NOT NULL), '{}') AS "${kind.listKey}"
        FROM ${kind.table} g LEFT JOIN ${kind.members} m ON m.group_id = g.id
        WHERE g.org_id = $1 GROUP BY g.id ORDER BY lower(g.name)
      `, [orgId]);
    }
    return result;
  });

  for (const kind of kinds) {
    app.post(`/v1/admin/${kind.path}`, {
      config: { invalidMessage: '请输入有效的分组名称' },
      schema: {
        tags, summary: `Create a ${kind.grantKind.replace('_', ' ')}`,
        body: { type: 'object', required: ['name'], additionalProperties: false,
          properties: { name: { type: 'string', minLength: 1, maxLength: 100 }, [kind.listKey]: idList } },
      },
    }, async request => {
      const context = await adminContext(app, request, 'manage');
      const { name } = request.body;
      if (!validName(name)) throw issue(400, 'INVALID_REQUEST', '请输入有效的分组名称');
      const id = randomUUID();
      await transaction(db, async client => {
        const members = await checkMembers(client, kind, context.orgId, request.body[kind.listKey] ?? []);
        await client.query(`INSERT INTO ${kind.table} (id, org_id, name, created_at) VALUES ($1, $2, $3, $4)`,
          [id, context.orgId, name.trim(), now()]).catch(duplicateName);
        await setMembers(client, kind, id, members);
        await audit(client, now(), { ...adminActor(context, request), action: `${kind.grantKind}.create`,
          targetType: kind.grantKind, targetId: id, detail: { name: name.trim(), members: members.length } });
      });
      await app.desk.publishPolicy();
      return { id };
    });

    app.patch(`/v1/admin/${kind.path}/:id`, {
      config: { invalidMessage: '需要提供分组名称或成员' },
      schema: {
        tags, summary: `Rename a ${kind.grantKind.replace('_', ' ')} or replace its members`, params: idParams,
        body: { type: 'object', minProperties: 1, additionalProperties: false,
          properties: { name: { type: 'string', minLength: 1, maxLength: 100 }, [kind.listKey]: idList } },
      },
    }, async request => {
      const context = await adminContext(app, request, 'manage');
      const { id } = request.params;
      const { name } = request.body;
      const ids = request.body[kind.listKey];
      if (name !== undefined && !validName(name)) throw issue(400, 'INVALID_REQUEST', '请输入有效的分组名称');
      const revoked = await transaction(db, async client => {
        if (!await one(client, `SELECT 1 FROM ${kind.table} WHERE id = $1 AND org_id = $2 FOR UPDATE`, [id, context.orgId])) {
          throw issue(404, 'GROUP_NOT_FOUND', '分组不存在');
        }
        if (name !== undefined) {
          await client.query(`UPDATE ${kind.table} SET name = $1 WHERE id = $2`, [name.trim(), id]).catch(duplicateName);
        }
        if (ids) await setMembers(client, kind, id, await checkMembers(client, kind, context.orgId, ids));
        const stale = await revokeStaleLeases(client, now(), 'access-revoked', context.orgId);
        await audit(client, now(), { ...adminActor(context, request), action: `${kind.grantKind}.update`,
          targetType: kind.grantKind, targetId: id, detail: { name, members: ids?.length } });
        return stale;
      });
      await notifyLeasesRevoked(app.desk.bus, revoked, request.log);
      await app.desk.publishPolicy();
      return { ok: true };
    });

    app.delete(`/v1/admin/${kind.path}/:id`, {
      schema: { tags, summary: `Delete a ${kind.grantKind.replace('_', ' ')} and its grants`, params: idParams },
    }, async request => {
      const context = await adminContext(app, request, 'manage');
      const { id } = request.params;
      const revoked = await transaction(db, async client => {
        const group = await one(client, `DELETE FROM ${kind.table} WHERE id = $1 AND org_id = $2 RETURNING name`, [id, context.orgId]);
        if (!group) throw issue(404, 'GROUP_NOT_FOUND', '分组不存在');
        await dropGrantsFor(client, kind.grantKind, id);
        const stale = await revokeStaleLeases(client, now(), 'access-revoked', context.orgId);
        await audit(client, now(), { ...adminActor(context, request), action: `${kind.grantKind}.delete`,
          targetType: kind.grantKind, targetId: id, detail: { name: group.name } });
        return stale;
      });
      await notifyLeasesRevoked(app.desk.bus, revoked, request.log);
      await app.desk.publishPolicy();
      return { ok: true };
    });
  }

  app.get('/v1/admin/grants', { schema: { tags, summary: 'Access grants' } }, async request => {
    const { orgId } = await adminContext(app, request);
    const nameOf = (type, column) => `CASE ${Object.entries(grantObjects).map(([kind, { table, name }]) =>
      `WHEN g.${type}_type = '${kind}' THEN (SELECT ${name} FROM ${table} WHERE id = g.${column})`).join(' ')} END`;
    return all(db, `
      SELECT g.id, g.subject_type AS "subjectType", g.subject_id AS "subjectID", ${nameOf('subject', 'subject_id')} AS "subjectName",
             g.target_type AS "targetType", g.target_id AS "targetID", ${nameOf('target', 'target_id')} AS "targetName",
             g.created_at AS "createdAt"
      FROM grants g WHERE g.org_id = $1 ORDER BY g.created_at, g.id
    `, [orgId]);
  });

  app.post('/v1/admin/grants', {
    config: { invalidMessage: '请选择授权对象和设备' },
    schema: {
      tags, summary: 'Allow a person, user group or controller to control a device or device group',
      body: {
        type: 'object', required: ['subjectType', 'subjectID', 'targetType', 'targetID'], additionalProperties: false,
        properties: {
          subjectType: { type: 'string', enum: ['user', 'user_group', 'controller'] },
          subjectID: { type: 'string', pattern: uuidPattern },
          targetType: { type: 'string', enum: ['device', 'device_group'] },
          targetID: { type: 'string', pattern: uuidPattern },
        },
      },
    },
  }, async request => {
    const context = await adminContext(app, request, 'manage');
    const { subjectType, subjectID, targetType, targetID } = request.body;
    const id = randomUUID();
    await transaction(db, async client => {
      for (const [kind, objectId] of [[subjectType, subjectID], [targetType, targetID]]) {
        if (!await one(client, `SELECT 1 FROM ${grantObjects[kind].table} WHERE id = $1 AND org_id = $2`, [objectId, context.orgId])) {
          throw issue(400, 'INVALID_REQUEST', '授权对象或设备不存在');
        }
      }
      await client.query(`
        INSERT INTO grants (id, org_id, subject_type, subject_id, target_type, target_id, created_at)
        VALUES ($1, $2, $3, $4, $5, $6, $7)
      `, [id, context.orgId, subjectType, subjectID, targetType, targetID, now()]).catch(error => {
        if (isUniqueViolation(error)) throw issue(409, 'GRANT_EXISTS', '已存在相同授权');
        throw error;
      });
      await audit(client, now(), { ...adminActor(context, request), action: 'grant.create', targetType: 'grant',
        targetId: id, detail: request.body });
    });
    await app.desk.publishPolicy();
    return { id };
  });

  app.delete('/v1/admin/grants/:id', {
    schema: { tags, summary: 'Revoke an access grant', params: idParams },
  }, async request => {
    const context = await adminContext(app, request, 'manage');
    const { id } = request.params;
    const revoked = await transaction(db, async client => {
      const grant = await one(client, 'DELETE FROM grants WHERE id = $1 AND org_id = $2 RETURNING *', [id, context.orgId]);
      if (!grant) throw issue(404, 'GRANT_NOT_FOUND', '授权不存在');
      const stale = await revokeStaleLeases(client, now(), 'access-revoked', context.orgId);
      await audit(client, now(), { ...adminActor(context, request), action: 'grant.delete', targetType: 'grant', targetId: id,
        detail: { subjectType: grant.subject_type, subjectID: grant.subject_id, targetType: grant.target_type, targetID: grant.target_id } });
      return stale;
    });
    await notifyLeasesRevoked(app.desk.bus, revoked, request.log);
    await app.desk.publishPolicy();
    return { ok: true };
  });
}
