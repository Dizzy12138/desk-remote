import { randomBytes, randomUUID } from 'node:crypto';
import { audit } from '../audit.mjs';
import { isUniqueViolation, one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';
import { nodeTag } from '../providers/headscale.mjs';
import { durations, pairingPin } from '../util.mjs';
import { assertCanStartSession } from './billing.mjs';
import { deviceStatus, networkTag, unavailable } from './devices.mjs';
import { negotiateStream } from './stream.mjs';

// This release cannot confirm that native privacy, input and lock operations took
// effect. Do not advertise them, even if an older server persisted an enabled flag.
export const inactiveControls = Object.freeze({ privacyScreen: false, blockInput: false, lockOnEnd: false });
const directCapabilities = Object.freeze({
  directOnly: true, relayAllowed: false, clipboard: false, resumableUpload: false,
  privacyScreen: false, blockInput: false, remoteLock: false, lockOnEnd: false,
});

const revoked = () => issue(403, 'ACCESS_REVOKED', '该设备的访问权限已撤销');

/**
 * Publishes a realtime event after the database change it describes has committed. Delivery is best effort: a bus
 * outage must not turn an already-committed change into a client-visible error.
 */
export async function notify(bus, channel, event, log = null) {
  if (!bus) return;
  try {
    await bus.emit(channel, event);
  } catch (err) {
    log?.warn?.({ err, channel, type: event?.type }, 'realtime event delivery failed');
  }
}

/**
 * Tells the host and the controller of each revoked lease (`{ id, device_id }`) that the session is over. Call after the
 * transaction that deleted the leases has committed.
 */
export async function notifyLeasesRevoked(bus, leases, log = null) {
  for (const lease of leases ?? []) {
    await notify(bus, `host:${lease.device_id}`, { type: 'session-revoked', lease: lease.id }, log);
    await notify(bus, `lease:${lease.id}`, { type: 'revoked' }, log);
  }
}

/**
 * Closes history rows whose lease no longer exists. Call after deleting leases, inside the same transaction when
 * possible, with the reason for the deletion.
 */
export async function endSessions(db, timestamp, reason) {
  await db.query(`
    WITH ended AS (
      UPDATE sessions_history h SET ended_at = $1, end_reason = $2
      WHERE h.ended_at IS NULL AND NOT EXISTS (SELECT 1 FROM leases l WHERE l.id = h.id)
      RETURNING h.id
    )
    DELETE FROM pairing_jobs p USING ended WHERE p.lease = ended.id
  `, [timestamp, reason]);
}

// DELETE rechecks expiry after waiting for a concurrent renewal. Closing history
// from the earlier snapshot could mark a still-live session as expired. Always
// lock the lease first, in the same order as explicit disconnect.
async function expireLeases(client, timestamp, deviceId = null) {
  const { rows } = await client.query(`
    WITH lapsed AS (
      DELETE FROM leases WHERE expires <= $1 AND ($2::text IS NULL OR device_id = $2)
      RETURNING id, device_id, state, expires
    ), closed AS (
      UPDATE sessions_history h SET ended_at = l.expires,
        end_reason = CASE WHEN l.state = 'pending' THEN 'consent-timeout' ELSE 'expired' END
      FROM lapsed l WHERE l.id = h.id AND h.ended_at IS NULL
    ), cleared AS (
      DELETE FROM pairing_jobs p USING lapsed l WHERE p.device_id = l.device_id AND p.lease = l.id
    )
    SELECT id, device_id, state FROM lapsed
  `, [timestamp, deviceId]);
  return rows;
}

const sweepLock = 7_315_203;

/** Expires lapsed leases, pending consent requests, and hard-expired subscriptions. Returns true when policy may have changed. */
export async function sweepSessions(db, timestamp, bus = null) {
  const expiredRows = await transaction(db, async client => {
    // Every API pod runs this every few seconds (and controller polls run it on demand). One sweeper at a time is
    // enough; concurrent sweepers only contend for the same rows and can deadlock on the multi-table deletes.
    const { rows: [lock] } = await client.query('SELECT pg_try_advisory_xact_lock($1) AS acquired', [sweepLock]);
    if (!lock.acquired) return [];
    const lapsedRows = await expireLeases(client, timestamp);
    await endSessions(client, timestamp, 'expired');

    // A rolling upgrade can inherit a live lease whose last path was a relay.
    // It must not survive a mobile hold or be resumed with the old pairing PIN.
    const relayedRows = (await client.query(`
      DELETE FROM leases WHERE stream_path = 'relay' RETURNING id, device_id, state
    `)).rows;
    if (relayedRows.length) await endSessions(client, timestamp, 'direct-required');

    const subExpiredRows = (await client.query(`
      DELETE FROM leases l USING devices d, organizations o
      WHERE d.id = l.device_id AND o.id = d.org_id AND (
        (o.expires_at IS NOT NULL AND COALESCE(o.grace_until, o.expires_at) <= $1)
        OR (o.billing_status = 'canceled' AND (o.expires_at IS NULL OR o.expires_at <= $1))
      )
      RETURNING l.id, l.device_id, l.state
    `, [timestamp])).rows;
    if (subExpiredRows.length) {
      await endSessions(client, timestamp, 'subscription-expired');
    }

    await client.query('DELETE FROM pairing_jobs WHERE expires <= $1 OR NOT EXISTS (SELECT 1 FROM leases l WHERE l.id = pairing_jobs.lease)', [timestamp]);
    await client.query('DELETE FROM network_admissions WHERE expires <= $1', [timestamp]);
    await client.query('DELETE FROM connection_attempts WHERE window_ends <= $1', [timestamp]);
    await client.query('DELETE FROM signup_verifications WHERE expires <= $1', [timestamp]);
    await client.query('DELETE FROM sms_verifications WHERE expires <= $1', [timestamp]);
    await client.query('DELETE FROM approval_attempts WHERE window_ends <= $1', [timestamp]);
    return [...lapsedRows, ...relayedRows, ...subExpiredRows];
  });
  for (const row of expiredRows) {
    await notify(bus, `host:${row.device_id}`, { type: 'session-expired', lease: row.id });
    await notify(bus, `lease:${row.id}`, { type: 'session-expired' });
  }
  return expiredRows.some(row => row.state === 'active');
}

/** Direct starts and host approvals must both release the lease if the mesh grant fails. */
async function publishLeasePolicy(app, shard, lease, { createPairing = false } = {}) {
  const { db, now, publishPolicy, bus } = app.desk;
  let reason = 'network-policy-failed';
  try {
    await publishPolicy(shard);
    if (!createPairing) {
      if (!await one(db, 'SELECT 1 FROM leases WHERE id = $1 AND expires > $2', [lease, now()])) throw revoked();
      return;
    }
    // Never let a delayed insert overwrite the next lease's PIN. Hold the same
    // row lock as disconnect until this statement commits, after the mesh grant.
    reason = 'pairing-failed';
    const job = await one(db, `
      WITH active AS (
        SELECT device_id, id, source_address, expires FROM leases
        WHERE id = $1 AND expires > $2 AND state = 'active' AND stream_path IS DISTINCT FROM 'relay'
        FOR UPDATE
      )
      INSERT INTO pairing_jobs (device_id, lease, pin, source, expires)
      SELECT device_id, id, $3, source_address, expires FROM active
      ON CONFLICT (device_id) DO UPDATE SET lease = excluded.lease, pin = excluded.pin,
        source = excluded.source, expires = excluded.expires
      RETURNING pin
    `, [lease, now(), pairingPin()]);
    if (!job) throw revoked();
    return job.pin;
  } catch (error) {
    const removed = await transaction(db, async client => {
      const row = await one(client, 'DELETE FROM leases WHERE id = $1 RETURNING id, device_id', [lease]);
      await client.query('DELETE FROM pairing_jobs WHERE lease = $1', [lease]);
      await client.query(`
        UPDATE sessions_history SET ended_at = $2, end_reason = $3 WHERE id = $1 AND ended_at IS NULL
      `, [lease, now(), reason]);
      return row;
    });
    if (removed) await notifyLeasesRevoked(bus, [removed], app.log);
    // An interrupted policy request may have taken effect despite the error.
    await publishPolicy(shard, { force: true }).catch(() => {});
    throw error;
  }
}

/**
 * Starts a remote-control session (or queues a pending consent request on the host when policy requires it).
 * Cross-organization external assistance ALWAYS requires local confirmation on the controlled host.
 * @param controller  { id, orgId, orgName, name, displayName, networkShard }
 * @param device      row with id, org_id, name, address, lastSeen, ready, healthReason and, for password methods, password
 * @param method      'assigned' | 'password' | 'assistance' | 'external-assistance'
 */
export async function startSession(app, { controller, device, method, rtc = false, displayIndex = 0, quality = 'auto', ip }) {
  const { db, network, now, bus } = app.desk;
  if (app.desk.rtcLab && !rtc) throw issue(409, 'RTC_REQUIRED', '测试环境仅允许 WebRTC 直连');
  const temporary = method !== 'assigned';
  const assistance = method === 'assistance' || method === 'external-assistance';
  await assertCanStartSession(db, device.org_id, now()); // fast fail; re-checked under lock below
  if (Boolean(device.rtc) !== rtc) throw issue(409, 'TRANSPORT_MISMATCH', '两端串流版本不一致，请将两端升级到同一版本');
  const status = deviceStatus(device, now());
  if (status !== 'ready') throw unavailable(device, status);

  // Callers may pre-load the organization policy with the device row; every field must be present to use it, otherwise
  // a missing flag would silently default to "allowed".
  const preloaded = ['requireHostConsent', 'networkShard', 'allowFileTransfer', 'maxFileTransferMb']
    .every(key => device[key] !== undefined);
  const orgPolicy = preloaded
    ? {
      require_host_consent: device.requireHostConsent,
      network_shard: device.networkShard,
      allow_file_transfer: device.allowFileTransfer,
      max_file_transfer_mb: device.maxFileTransferMb,
    }
    : await one(db, `
      SELECT require_host_consent, network_shard, allow_file_transfer, max_file_transfer_mb
      FROM organizations WHERE id = $1
    `, [device.org_id]);
  const requireConsent = app.desk.rtcLab || Boolean(orgPolicy?.require_host_consent) || method === 'external-assistance';
  const deviceShard = orgPolicy?.network_shard ?? 'default';
  const capabilities = {
    ...directCapabilities,
    ...(rtc ? { rtc: true } : {}),
    fileTransfer: !rtc && Boolean(orgPolicy?.allow_file_transfer && device.p2pFilePort && device.address),
    maxFileTransferMb: orgPolicy?.max_file_transfer_mb ?? 50,
  };
  const displays = Array.isArray(device.displays) ? device.displays : [];
  const stream = negotiateStream({ displays, displayIndex, media: device.media, quality });
  const transferToken = randomBytes(24).toString('base64url');
  // No mesh endpoint means file transfer is unavailable for this session.
  const p2p = capabilities.fileTransfer
    ? { address: device.address, port: device.p2pFilePort, token: transferToken }
    : null;

  let source = null;
  if (network && !rtc) {
    if (controller.networkShard && controller.networkShard !== deviceShard) {
      throw issue(409, 'CROSS_SHARD_ASSISTANCE_UNSUPPORTED', '对方组织使用独立组网分片，不支持跨分片直连');
    }
    const shard = network.forShard(deviceShard);
    const address = await shard.addressForTag(nodeTag('host', device.id));
    source = await shard.addressForTag(await networkTag(db, 'controller', controller.id));
    if (!address || address !== device.address || !source) {
      throw issue(409, 'NETWORK_NOT_READY', '控制端或被控设备尚未接入私网');
    }
  }

  const lease = randomUUID();
  const issuedAt = now();
  const state = requireConsent ? 'pending' : 'active';
  const expires = issuedAt + (requireConsent ? durations.consent : durations.lease);
  const controllerLabel = controller.displayName ?? controller.name;
  const controllerOrgName = controller.orgName ?? '';

  // Reserve the device atomically: quota check (org row locked), lapsed-lease replacement, assistance password
  // consumption and the history row commit together or not at all.
  let replaced;
  try {
    replaced = await transaction(db, async client => {
      await assertCanStartSession(client, device.org_id, issuedAt, { forUpdate: true });
      // Recheck after waiting for the quota lock. Password rotation and direct
      // assignment changes must either precede this check or see the new lease
      // and revoke it. Network lookups above never hold database locks.
      const authorized = await one(client, `
        SELECT 1 FROM controllers c JOIN organizations o ON o.id = c.org_id LEFT JOIN users u ON u.id = c.user_id
        WHERE c.id = $1 AND NOT c.disabled AND NOT o.disabled AND (c.user_id IS NULL OR NOT u.disabled)
        FOR SHARE OF c
      `, [controller.id]);
      const current = await one(client, `
        SELECT d.connection_password, d.assistance_password, d.assistance_expires, d.address, d.rtc,
               o.require_host_consent, o.allow_external_assistance, o.network_shard
        FROM devices d JOIN organizations o ON o.id = d.org_id
        WHERE d.id = $1 AND d.org_id = $2 AND NOT d.disabled AND NOT o.disabled
        FOR SHARE OF d
      `, [device.id, device.org_id]);
      const currentPassword = assistance ? current?.assistance_password : current?.connection_password;
      if (!authorized || !current || current.rtc !== rtc || current.address !== device.address || current.network_shard !== deviceShard ||
          (temporary && currentPassword !== device.password) || (assistance && current.assistance_expires <= now()) ||
          (current.require_host_consent && !requireConsent) ||
          (method === 'external-assistance' && !current.allow_external_assistance) ||
          (!temporary && !await one(client, 'SELECT 1 FROM effective_assignments WHERE controller_id = $1 AND device_id = $2',
            [controller.id, device.id]))) throw revoked();
      const expired = await expireLeases(client, issuedAt, device.id);
      await client.query(`
        INSERT INTO leases (
          device_id, id, expires, controller_id, temporary, state, method,
          controller_name, controller_org_id, controller_org_name, source_address, started_at, display_index,
          transfer_token, stream_tier, rtc
        ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16)
      `, [
        device.id, lease, expires, controller.id, temporary, state, method,
        controllerLabel, controller.orgId, controllerOrgName, source, requireConsent ? null : issuedAt, displayIndex,
        transferToken, quality, rtc,
      ]);
      if (assistance) {
        const consumed = (await client.query(`
          UPDATE devices SET assistance_password = NULL, assistance_expires = NULL
          WHERE id = $1 AND NOT disabled AND assistance_password = $2 AND assistance_expires > $3
        `, [device.id, device.password, issuedAt])).rowCount;
        if (!consumed) throw issue(403, 'ASSISTANCE_EXPIRED', '临时协助密码已失效');
      }
      await client.query(`
        INSERT INTO sessions_history (id, device_org_id, controller_org_id, device_id, device_name, controller_id,
          controller_name, method, source_ip, started_at)
        VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)
      `, [lease, device.org_id, controller.orgId, device.id, device.name, controller.id, controllerLabel, method, ip, issuedAt]);
      await endSessions(client, issuedAt, 'expired');
      return expired;
    });
  } catch (error) {
    if (isUniqueViolation(error)) throw issue(409, 'DEVICE_OCCUPIED', '设备正在被控制或等待本机确认');
    throw error;
  }

  await notifyLeasesRevoked(bus, replaced, app.log);
  if (requireConsent) {
    // Replacing a lapsed lease before the sweeper runs must not leave its
    // grant open throughout the new host's consent window.
    if (replaced.some(row => row.state === 'active')) await publishLeasePolicy(app, deviceShard, lease);
    await notify(bus, `host:${device.id}`, { type: 'consent-requested', lease });
    return { lease, state: 'pending', expires, deviceID: device.id, displayIndex, displays, capabilities, stream };
  }
  if (!source) {
    if (rtc && replaced.some(row => row.state === 'active')) await publishLeasePolicy(app, deviceShard, lease);
    await notify(bus, `host:${device.id}`, { type: 'session-started', lease });
    return { lease, state: 'active', expires, ...(rtc ? { deviceID: device.id, rtc: true, stun: app.desk.stunUrls, rtcFileMB: orgPolicy?.allow_file_transfer ? capabilities.maxFileTransferMb : 0 } : {}), address: device.address, displayIndex, displays, capabilities, stream, p2p };
  }
  const pin = await publishLeasePolicy(app, deviceShard, lease, { createPairing: true });
  await notify(bus, `host:${device.id}`, { type: 'session-started', lease });
  return { lease, state: 'active', expires, address: device.address, pin, deviceID: device.id, displayIndex, displays, capabilities, stream, p2p };
}

/** Host user approves or rejects a pending incoming connection on the controlled machine. */
export async function decideHostSession(app, { deviceId, orgId, networkShard = null, leaseId, approve, ip }) {
  const { db, now, bus } = app.desk;
  const timestamp = now();
  const shard = networkShard ?? (await one(db, 'SELECT network_shard FROM organizations WHERE id = $1', [orgId]))?.network_shard ?? 'default';
  if (!approve) {
    const rejected = await transaction(db, async client => {
      const row = await one(client, `
        DELETE FROM leases WHERE id = $1 AND device_id = $2 AND state = 'pending' AND expires > $3
        RETURNING controller_id, controller_org_id, controller_name, method
      `, [leaseId, deviceId, timestamp]);
      if (!row) throw issue(404, 'SESSION_NOT_FOUND', '连接请求不存在或已过期');
      await endSessions(client, timestamp, 'host-rejected');
      const orgs = row.controller_org_id && row.controller_org_id !== orgId ? [orgId, row.controller_org_id] : [orgId];
      for (const targetOrg of orgs) {
        await audit(client, timestamp, {
          orgId: targetOrg, actorType: 'device', actorId: deviceId, action: 'session.consent-rejected',
          targetType: 'session', targetId: leaseId, ip,
          detail: { controllerId: row.controller_id, controllerName: row.controller_name, method: row.method },
        });
      }
      return row;
    });
    await notify(bus, `host:${deviceId}`, { type: 'consent-rejected', lease: leaseId });
    await notify(bus, `lease:${leaseId}`, { type: 'consent-rejected' });
    return { ok: true, state: 'rejected', method: rejected.method };
  }

  const approved = await transaction(db, async client => {
    const row = await one(client, `
      SELECT * FROM leases WHERE id = $1 AND device_id = $2 AND state = 'pending' AND expires > $3 FOR UPDATE
    `, [leaseId, deviceId, timestamp]);
    if (!row) throw issue(404, 'SESSION_NOT_FOUND', '连接请求不存在或已过期');
    const validController = await one(client, `
      SELECT 1 FROM controllers c JOIN organizations o ON o.id = c.org_id LEFT JOIN users u ON u.id = c.user_id
      WHERE c.id = $1 AND NOT c.disabled AND NOT o.disabled AND (c.user_id IS NULL OR NOT u.disabled)
    `, [row.controller_id]);
    const stillAssigned = row.temporary || await one(client, `
      SELECT 1 FROM effective_assignments WHERE controller_id = $1 AND device_id = $2
    `, [row.controller_id, deviceId]);
    if (!validController || !stillAssigned) {
      await client.query('DELETE FROM leases WHERE id = $1', [leaseId]);
      await endSessions(client, timestamp, 'access-revoked');
      // Commit the removal before returning the rejection to the caller.
      return null;
    }
    const activeExpires = timestamp + durations.lease;
    await client.query(`
      UPDATE leases SET state = 'active', expires = $2, started_at = $3 WHERE id = $1
    `, [leaseId, activeExpires, timestamp]);
    if (row.source_address) {
      await client.query(`
        INSERT INTO pairing_jobs (device_id, lease, pin, source, expires) VALUES ($1, $2, $3, $4, $5)
        ON CONFLICT (device_id) DO UPDATE SET lease = excluded.lease, pin = excluded.pin,
          source = excluded.source, expires = excluded.expires
      `, [deviceId, leaseId, pairingPin(), row.source_address, activeExpires]);
    }
    const orgs = row.controller_org_id && row.controller_org_id !== orgId ? [orgId, row.controller_org_id] : [orgId];
    for (const targetOrg of orgs) {
      await audit(client, timestamp, {
        orgId: targetOrg, actorType: 'device', actorId: deviceId, action: 'session.consent-approved',
        targetType: 'session', targetId: leaseId, ip,
        detail: { controllerId: row.controller_id, controllerName: row.controller_name, method: row.method },
      });
    }
    return row;
  });
  if (!approved) {
    await notifyLeasesRevoked(bus, [{ id: leaseId, device_id: deviceId }], app.log);
    throw revoked();
  }
  if (!approved.rtc) await publishLeasePolicy(app, shard, leaseId);
  await notify(bus, `host:${deviceId}`, { type: 'consent-approved', lease: leaseId });
  await notify(bus, `lease:${leaseId}`, { type: 'consent-approved' });
  return { ok: true, state: 'active', method: approved.method };
}

/** Host user immediately terminates an active (or pending) session from the controlled machine. */
export async function disconnectHostSession(app, { deviceId, orgId, networkShard = null, leaseId, ip }) {
  const { db, now, publishPolicy, bus } = app.desk;
  const timestamp = now();
  const shard = networkShard ?? (await one(db, 'SELECT network_shard FROM organizations WHERE id = $1', [orgId]))?.network_shard ?? 'default';
  const removed = await transaction(db, async client => {
    const row = await one(client, `
      DELETE FROM leases WHERE id = $1 AND device_id = $2
      RETURNING controller_id, controller_org_id, controller_name, state, method
    `, [leaseId, deviceId]);
    if (!row) throw issue(404, 'SESSION_NOT_FOUND', '当前没有进行中的连接');
    await client.query('DELETE FROM pairing_jobs WHERE device_id = $1 AND lease = $2', [deviceId, leaseId]);
    const reason = row.state === 'pending' ? 'host-rejected' : 'host-disconnected';
    await endSessions(client, timestamp, reason);
    const orgs = row.controller_org_id && row.controller_org_id !== orgId ? [orgId, row.controller_org_id] : [orgId];
    for (const targetOrg of orgs) {
      await audit(client, timestamp, {
        orgId: targetOrg, actorType: 'device', actorId: deviceId, action: 'session.host-disconnected',
        targetType: 'session', targetId: leaseId, ip,
        detail: { controllerId: row.controller_id, controllerName: row.controller_name, method: row.method, previousState: row.state },
      });
    }
    return row;
  });
  await notify(bus, `host:${deviceId}`, { type: 'host-disconnected', lease: leaseId });
  await notify(bus, `lease:${leaseId}`, { type: 'host-disconnected' });
  if (removed.state === 'active') await publishPolicy(shard);
  return { ok: true };
}

/** Controller polls the state of a session that is waiting for host confirmation. */
export async function inspectControllerSession(app, { controllerId, leaseId }) {
  const { db, now } = app.desk;
  const timestamp = now();
  const row = await one(db, `
    SELECT l.id, l.device_id, l.state, l.rtc, l.expires, l.display_index AS "displayIndex",
           d.address, d.displays, d.media, p.pin, d.p2p_file_port AS "p2pFilePort", l.transfer_token AS "transferToken",
           o.allow_file_transfer AS "allowFileTransfer",
           o.max_file_transfer_mb AS "maxFileTransferMb", l.stream_path AS "streamPath", l.stream_tier AS quality
    FROM leases l
    JOIN devices d ON d.id = l.device_id
    JOIN organizations o ON o.id = d.org_id
    LEFT JOIN pairing_jobs p ON p.device_id = l.device_id AND p.lease = l.id AND p.expires > $3
    WHERE l.id = $1 AND l.controller_id = $2
  `, [leaseId, controllerId, timestamp]);
  if (row?.streamPath === 'relay') {
    if (await sweepSessions(db, timestamp, app.desk.bus)) await app.desk.publishPolicy().catch(() => {});
    throw issue(409, 'DIRECT_REQUIRED', '当前会话不支持中继，请检查双方网络后重新直连。');
  }
  if (row && row.expires > timestamp) {
    const capabilities = {
      ...directCapabilities,
      ...(row.rtc ? { rtc: true } : {}),
      fileTransfer: !row.rtc && Boolean(row.allowFileTransfer && row.p2pFilePort && row.address && row.transferToken),
      maxFileTransferMb: row.maxFileTransferMb ?? 50,
    };
    const displays = Array.isArray(row.displays) ? row.displays : [];
    const stream = negotiateStream({
      displays, displayIndex: row.displayIndex ?? 0, media: row.media, quality: row.quality ?? 'auto',
    });
    if (row.state === 'pending') {
      return {
        ...(row.rtc ? { rtc: true } : {}), lease: row.id, state: 'pending', expires: row.expires, deviceID: row.device_id,
        displayIndex: row.displayIndex ?? 0, displays, capabilities, stream,
      };
    }
    return {
      ...(row.rtc ? { rtc: true, stun: app.desk.stunUrls, rtcFileMB: row.allowFileTransfer ? capabilities.maxFileTransferMb : 0 } : {}), lease: row.id, state: 'active', expires: row.expires, address: row.address,
      ...(row.pin ? { pin: row.pin } : {}), deviceID: row.device_id,
      displayIndex: row.displayIndex ?? 0, displays, capabilities, stream,
      controls: inactiveControls,
      streamPath: row.streamPath ?? null,
      p2p: capabilities.fileTransfer
        ? { address: row.address, port: row.p2pFilePort, token: row.transferToken }
        : null,
    };
  }
  if (row && row.expires <= timestamp) {
    // The periodic sweeper may lose the race to this poll, so this path must notify the host and withdraw the
    // network grant itself rather than silently deleting the lease.
    if (await sweepSessions(db, timestamp, app.desk.bus)) await app.desk.publishPolicy().catch(() => {});
    if (row.state === 'pending') throw issue(409, 'CONSENT_TIMEOUT', '对方未在规定时间内确认连接');
  }
  const history = await one(db, 'SELECT end_reason FROM sessions_history WHERE id = $1 AND controller_id = $2',
    [leaseId, controllerId]);
  if (history?.end_reason === 'host-rejected') throw issue(403, 'SESSION_REJECTED', '对方拒绝了远程连接');
  if (history?.end_reason === 'host-disconnected') throw issue(409, 'SESSION_DISCONNECTED', '对方已断开远程连接');
  if (history?.end_reason === 'consent-timeout') throw issue(409, 'CONSENT_TIMEOUT', '对方未在规定时间内确认连接');
  throw issue(409, 'SESSION_EXPIRED', '会话已过期');
}
