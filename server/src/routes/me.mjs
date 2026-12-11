import { randomUUID } from 'node:crypto';
import { userContext } from '../auth.mjs';
import { audit } from '../audit.mjs';
import { all, one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';
import { nodeTag } from '../providers/headscale.mjs';
import { dropGrantsFor } from '../services/access.mjs';
import { withApprovalBudget } from '../services/attempts.mjs';
import { endSessions, notifyLeasesRevoked } from '../services/sessions.mjs';
import { approvalCodePattern, uuidPattern } from '../util.mjs';

/**
 * Routes for any signed-in person, including members without console access.
 * A controller app requests registration and shows an approval code; the person signs in on the web and approves it,
 * which makes the controller theirs: its access follows their grants and ends when they are suspended or removed.
 */
export default async function meRoutes(app) {
  const { db, now } = app.desk;
  const tags = ['me'];

  app.get('/v1/me/controllers', { schema: { tags, summary: 'My controllers' } }, async request => {
    const context = await userContext(app, request);
    return all(db, `
      SELECT id, name, disabled, created_at AS "createdAt" FROM controllers WHERE user_id = $1 ORDER BY created_at DESC
    `, [context.userId]);
  });

  app.get('/v1/me/devices', { schema: { tags, summary: 'Devices I may control through my grants' } }, async request => {
    const context = await userContext(app, request);
    return all(db, `
      SELECT DISTINCT d.id, d.name, d.access_code AS code, d.unattended, d.displays FROM grants g
      LEFT JOIN device_group_members m ON g.target_type = 'device_group' AND m.group_id = g.target_id
      JOIN devices d ON d.id = CASE WHEN g.target_type = 'device' THEN g.target_id ELSE m.device_id END
      WHERE g.org_id = $1 AND d.org_id = $1 AND NOT d.disabled AND (
        (g.subject_type = 'user' AND g.subject_id = $2) OR
        (g.subject_type = 'user_group' AND g.subject_id IN (SELECT group_id FROM user_group_members WHERE user_id = $2)))
      ORDER BY d.name
    `, [context.orgId, context.userId]);
  });

  app.post('/v1/me/controller-requests/:action', {
    config: { invalidMessage: '请核对八位审批码', rateLimit: { max: 30, timeWindow: '1 minute' } },
    schema: {
      tags, summary: 'Inspect or approve a controller request as my own controller',
      params: { type: 'object', properties: { action: { type: 'string', enum: ['inspect', 'approve'] } } },
      body: { type: 'object', required: ['code'], properties: { code: { type: 'string' } } },
    },
  }, async request => {
    const context = await userContext(app, request);
    const { code } = request.body;
    if (!approvalCodePattern.test(code)) throw issue(400, 'INVALID_REQUEST', '请核对八位审批码');
    return withApprovalBudget(db, [`user:${context.userId}`, `ip:${request.ip}`], now(), () => transaction(db, async client => {
      const pending = await one(client, `
        SELECT r.credential, r.name, r.controller_id, c.user_id FROM controller_requests r
        LEFT JOIN controllers c ON c.id = r.controller_id WHERE r.code = $1 AND r.expires > $2 FOR UPDATE OF r
      `, [code, now()]);
      if (!pending || (pending.controller_id && pending.user_id !== context.userId)) {
        throw issue(404, 'REQUEST_NOT_FOUND', '申请不存在或已过期');
      }
      if (request.params.action === 'inspect') return { name: pending.name, approved: Boolean(pending.controller_id) };
      if (pending.controller_id) return { id: pending.controller_id, name: pending.name };
      const id = randomUUID();
      await client.query(`
        INSERT INTO controllers (id, org_id, user_id, name, credential, created_at) VALUES ($1, $2, $3, $4, $5, $6)
      `, [id, context.orgId, context.userId, pending.name, pending.credential, now()]);
      await client.query('UPDATE controller_requests SET controller_id = $1 WHERE code = $2', [id, code]);
      await audit(client, now(), { orgId: context.orgId, actorType: 'user', actorId: context.userId,
        action: 'controller.approve-own', targetType: 'controller', targetId: id, ip: request.ip, detail: { name: pending.name } });
      return { id, name: pending.name };
    }));
  });

  app.delete('/v1/me/controllers/:id', {
    schema: {
      tags, summary: 'Sign out one of my controllers',
      params: { type: 'object', required: ['id'], properties: { id: { type: 'string', pattern: uuidPattern } } },
    },
  }, async request => {
    const context = await userContext(app, request);
    const { id } = request.params;
    const { shard, leases } = await transaction(db, async client => {
      const org = await one(client, 'SELECT network_shard FROM organizations WHERE id = $1', [context.orgId]);
      const owned = await one(client, 'SELECT name FROM controllers WHERE id = $1 AND user_id = $2 FOR UPDATE', [id, context.userId]);
      if (!owned) throw issue(404, 'CONTROLLER_NOT_FOUND', '控制端不存在');
      // Delete the controller's sessions explicitly (not by cascade) so their hosts can be told.
      const revoked = (await client.query('DELETE FROM leases WHERE controller_id = $1 RETURNING id, device_id', [id])).rows;
      const removed = await one(client, 'DELETE FROM controllers WHERE id = $1 RETURNING name', [id]);
      await dropGrantsFor(client, 'controller', id);
      await endSessions(client, now(), 'controller-deleted');
      await audit(client, now(), { orgId: context.orgId, actorType: 'user', actorId: context.userId,
        action: 'controller.delete-own', targetType: 'controller', targetId: id, ip: request.ip, detail: { name: removed.name } });
      return { shard: org?.network_shard ?? 'default', leases: revoked };
    });
    await app.desk.publishPolicy(shard);
    await notifyLeasesRevoked(app.desk.bus, leases, request.log);
    await app.desk.network?.forShard(shard).removeNodes?.(nodeTag('controller', id))
      .catch(error => app.log.warn({ err: error, shard }, 'failed to remove network node'));
    return { ok: true };
  });
}
