import { endSessions } from './sessions.mjs';

/**
 * Ends assigned sessions that are no longer allowed (after assignments, grants, groups or people change).
 * Temporary sessions opened with a password are unaffected. Call inside the transaction that made the change.
 */
export async function revokeStaleLeases(client, timestamp, reason = 'access-revoked') {
  await client.query(`
    DELETE FROM leases l WHERE NOT l.temporary AND NOT EXISTS (
      SELECT 1 FROM effective_assignments e WHERE e.controller_id = l.controller_id AND e.device_id = l.device_id
    )
  `);
  await endSessions(client, timestamp, reason);
}

/** Removes grants that point at a deleted object. */
export async function dropGrantsFor(client, kind, id) {
  const column = ['device', 'device_group'].includes(kind) ? 'target' : 'subject';
  await client.query(`DELETE FROM grants WHERE ${column}_type = $1 AND ${column}_id = $2`, [kind, id]);
}
