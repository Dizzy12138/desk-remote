import { randomUUID } from 'node:crypto';
import { one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';
import { nodeTag } from '../providers/headscale.mjs';
import { durations, pairingPin } from '../util.mjs';
import { deviceStatus, networkTag, unavailable } from './devices.mjs';

const revoked = () => issue(403, 'ACCESS_REVOKED', '该设备的访问权限已撤销');

/**
 * Closes history rows whose lease no longer exists. Call after deleting leases, inside the same transaction when
 * possible, with the reason for the deletion.
 */
export async function endSessions(db, timestamp, reason) {
  await db.query(`
    UPDATE sessions_history h SET ended_at = $1, end_reason = $2
    WHERE h.ended_at IS NULL AND NOT EXISTS (SELECT 1 FROM leases l WHERE l.id = h.id)
  `, [timestamp, reason]);
}

/** Expires temporary grants and closes history for lapsed leases. Returns true when the network policy changed. */
export async function sweepSessions(db, timestamp) {
  return transaction(db, async client => {
    const removed = (await client.query('DELETE FROM leases WHERE temporary AND expires <= $1', [timestamp])).rowCount;
    await client.query(`
      UPDATE sessions_history h SET ended_at = l.expires, end_reason = 'expired'
      FROM leases l WHERE l.id = h.id AND h.ended_at IS NULL AND l.expires <= $1
    `, [timestamp]);
    await endSessions(client, timestamp, 'expired');
    await client.query('DELETE FROM pairing_jobs WHERE expires <= $1', [timestamp]);
    await client.query('DELETE FROM network_admissions WHERE expires <= $1', [timestamp]);
    await client.query('DELETE FROM connection_attempts WHERE window_ends <= $1', [timestamp]);
    return removed > 0;
  });
}

/**
 * Starts a remote-control session.
 * @param controller  { id, orgId, name }
 * @param device      row with id, org_id, name, address, lastSeen, ready, healthReason and, for password methods, password
 * @param method      'assigned' | 'password' | 'assistance' | 'external-assistance'
 */
export async function startSession(app, { controller, device, method, ip }) {
  const { db, network, now, publishPolicy } = app.desk;
  const temporary = method !== 'assigned';
  const assistance = method === 'assistance' || method === 'external-assistance';
  const status = deviceStatus(device, now());
  if (status !== 'ready') throw unavailable(device, status);

  let source = null;
  if (network) {
    const nodes = await network.nodes();
    const address = network.address(nodes, nodeTag('host', device.id));
    source = network.address(nodes, await networkTag(db, 'controller', controller.id));
    if (!address || address !== device.address || !source) {
      throw issue(409, 'NETWORK_NOT_READY', '控制端或被控设备尚未接入私网');
    }
    const current = await one(db, `
      SELECT disabled, connection_password, assistance_password, assistance_expires FROM devices WHERE id = $1
    `, [device.id]);
    const currentPassword = assistance ? current?.assistance_password : current?.connection_password;
    if (!current || current.disabled || (temporary && currentPassword !== device.password) ||
        (assistance && current.assistance_expires <= now()) ||
        !await one(db, `
          SELECT 1 FROM controllers c LEFT JOIN users u ON u.id = c.user_id
          WHERE c.id = $1 AND NOT c.disabled AND (c.user_id IS NULL OR NOT u.disabled)
        `, [controller.id]) ||
        (!temporary && !await one(db, 'SELECT 1 FROM effective_assignments WHERE controller_id = $1 AND device_id = $2',
          [controller.id, device.id]))) {
      throw revoked();
    }
  }

  const lease = randomUUID();
  const issuedAt = now();
  const expires = issuedAt + durations.lease;
  const inserted = await db.query(`
    INSERT INTO leases (device_id, id, expires, controller_id, temporary) VALUES ($1, $2, $3, $4, $5)
    ON CONFLICT (device_id) DO UPDATE SET id = excluded.id, expires = excluded.expires,
      controller_id = excluded.controller_id, temporary = excluded.temporary
    WHERE leases.expires <= $6
  `, [device.id, lease, expires, controller.id, temporary, issuedAt]);
  if (!inserted.rowCount) throw issue(409, 'DEVICE_OCCUPIED', '设备正在被控制');
  // A replaced, lapsed lease ends its history row.
  await endSessions(db, issuedAt, 'expired');

  try {
    if (source) {
      await publishPolicy();
      if (!await one(db, 'SELECT 1 FROM leases WHERE id = $1 AND expires > $2', [lease, now()])) throw revoked();
    }
    if (assistance) {
      const consumed = (await db.query(`
        UPDATE devices SET assistance_password = NULL, assistance_expires = NULL
        WHERE id = $1 AND NOT disabled AND assistance_password = $2 AND assistance_expires > $3
      `, [device.id, device.password, now()])).rowCount;
      if (!consumed) throw issue(403, 'ASSISTANCE_EXPIRED', '临时协助密码已失效');
    }
  } catch (error) {
    await db.query('DELETE FROM leases WHERE id = $1', [lease]);
    if (source) await publishPolicy().catch(() => {});
    throw error;
  }

  await db.query(`
    INSERT INTO sessions_history (id, device_org_id, controller_org_id, device_id, device_name, controller_id,
      controller_name, method, source_ip, started_at)
    VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)
  `, [lease, device.org_id, controller.orgId, device.id, device.name, controller.id, controller.name, method, ip, issuedAt]);

  if (!source) return { lease, address: device.address };
  const pin = pairingPin();
  await db.query(`
    INSERT INTO pairing_jobs (device_id, lease, pin, source, expires) VALUES ($1, $2, $3, $4, $5)
    ON CONFLICT (device_id) DO UPDATE SET lease = excluded.lease, pin = excluded.pin, source = excluded.source,
      expires = excluded.expires
  `, [device.id, lease, pin, source, expires]);
  return { lease, address: device.address, pin, deviceID: device.id };
}
