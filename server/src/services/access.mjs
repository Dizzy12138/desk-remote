import { endSessions } from './sessions.mjs';

/**
 * Ends assigned sessions that are no longer allowed (after assignments, grants, groups or people change).
 * Temporary sessions opened with a password are unaffected. Call inside the transaction that made the change, and
 * pass the revoked rows to `notifyLeasesRevoked` after it commits so hosts and controllers stop the stream at once.
 * @param orgId  limit the check to devices of this organization (assigned sessions never cross organizations)
 * @returns the revoked leases `{ id, device_id, state }`
 */
export async function revokeStaleLeases(client, timestamp, reason = 'access-revoked', orgId = null) {
  const { rows } = await client.query(`
    DELETE FROM leases l WHERE NOT l.temporary
      AND ($1::text IS NULL OR l.device_id IN (SELECT id FROM devices WHERE org_id = $1))
      AND NOT EXISTS (
        SELECT 1 FROM effective_assignments e WHERE e.controller_id = l.controller_id AND e.device_id = l.device_id
      )
    RETURNING l.id, l.device_id, l.state
  `, [orgId]);
  await endSessions(client, timestamp, reason);
  return rows;
}

/** Removes grants that point at a deleted object. */
export async function dropGrantsFor(client, kind, id) {
  const column = ['device', 'device_group'].includes(kind) ? 'target' : 'subject';
  await client.query(`DELETE FROM grants WHERE ${column}_type = $1 AND ${column}_id = $2`, [kind, id]);
}
