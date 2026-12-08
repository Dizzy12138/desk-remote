/**
 * Appends an audit event. `db` may be a pool or a transaction client so the event commits with the change it records.
 */
export async function audit(db, now, { orgId = null, actorType, actorId = null, action, targetType = null,
  targetId = null, ip = null, detail = {} }) {
  await db.query(`
    INSERT INTO audit_events (org_id, actor_type, actor_id, action, target_type, target_id, source_ip, detail, at)
    VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
  `, [orgId, actorType, actorId, action, targetType, targetId, ip, JSON.stringify(detail), now]);
}

/** Audit fields for an administrator context produced by adminContext(). */
export const adminActor = (context, request) => ({
  orgId: context.orgId, actorType: context.actorType, actorId: context.actorId, ip: request.ip,
});
