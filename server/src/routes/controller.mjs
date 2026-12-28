import { timingSafeEqual } from 'node:crypto';
import { controllerContext } from '../auth.mjs';
import { audit } from '../audit.mjs';
import { all, one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';
import { deviceStatus, deviceStatusDetail, deviceStatusReason } from '../services/devices.mjs';
import { endSessions, inspectControllerSession, notify, startSession } from '../services/sessions.mjs';
import { qualityTiers } from '../services/stream.mjs';
import { durations, hash, uuidPattern } from '../util.mjs';
import { enforceMinClientVersion } from './client.mjs';

/**
 * Failed direct-connection attempts allowed per window. Long-term connection passwords are chosen by people (6+
 * characters), so the per-device budget uses a long window: with a one-minute window a distributed guesser could keep
 * trying 30 passwords a minute against one device code indefinitely (43,200 a day).
 */
const controllerFailures = 5;
const codeFailures = 30;
const codeWindowMs = 15 * 60_000;
const idParams = { type: 'object', required: ['id'], properties: { id: { type: 'string', pattern: uuidPattern } } };

const deviceColumns = `
  d.id, d.org_id, d.name, d.address, d.rtc, d.last_seen AS "lastSeen", d.ready, d.health_reason AS "healthReason",
  d.unattended, d.displays, d.media, d.p2p_file_port AS "p2pFilePort"
`;

/** Records a failed attempt for each subject and reports whether any subject is over its limit. */
async function countFailure(db, timestamp, subjects) {
  for (const subject of subjects) {
    const windowMs = subject.startsWith('code:') ? codeWindowMs : durations.attemptWindow;
    await db.query(`
      INSERT INTO connection_attempts (subject, count, window_ends) VALUES ($1, 1, $2)
      ON CONFLICT (subject) DO UPDATE SET
        count = CASE WHEN connection_attempts.window_ends <= $3 THEN 1 ELSE connection_attempts.count + 1 END,
        window_ends = CASE WHEN connection_attempts.window_ends <= $3 THEN $2 ELSE connection_attempts.window_ends END
    `, [subject, timestamp + windowMs, timestamp]);
  }
}

async function blocked(db, timestamp, controllerID, code) {
  const rows = await all(db, 'SELECT subject, count FROM connection_attempts WHERE subject = ANY($1) AND window_ends > $2',
    [[`controller:${controllerID}`, `code:${code}`], timestamp]);
  return rows.some(row => row.count >= (row.subject.startsWith('controller:') ? controllerFailures : codeFailures));
}

/** Routes used by the controlling side. */
export default async function controllerRoutes(app) {
  const { db, now } = app.desk;

  app.get('/v1/devices', { schema: { tags: ['controller'], summary: 'Devices assigned to this controller' } },
    async request => {
      const controller = await controllerContext(app, request);
      const timestamp = now();
      const rows = await all(db, `
        SELECT d.id, d.access_code AS code, d.name, d.address, d.rtc, d.last_seen AS "lastSeen", d.ready,
               d.health_reason AS "healthReason", d.unattended, d.displays, l.expires AS "leaseExpiry"
        FROM effective_assignments a JOIN devices d ON d.id = a.device_id LEFT JOIN leases l ON l.device_id = d.id
        WHERE a.controller_id = $1 AND d.org_id = $2 AND NOT d.disabled AND d.id <> a.controller_id
        ORDER BY lower(d.name), d.id
      `, [controller.id, controller.orgId]);
      return rows.map(({ id, code, name, lastSeen, ready, address, rtc, healthReason, unattended, displays, leaseExpiry }) => {
        const status = deviceStatus({ lastSeen, ready, address, rtc }, timestamp);
        const device = { lastSeen, address, healthReason };
        return {
          id, code, name, lastSeen, networkReady: Boolean(address || rtc), status,
          statusDetail: deviceStatusDetail(device, status), statusReason: deviceStatusReason(device, status),
          occupied: leaseExpiry !== null && leaseExpiry > timestamp,
          unattended: Boolean(unattended), rtc: Boolean(rtc),
          displays: Array.isArray(displays) ? displays : [],
        };
      });
    });

  app.post('/v1/devices/:id/session', {
    schema: {
      tags: ['controller'],
      summary: 'Start a session with an assigned device',
      params: idParams,
      body: {
        type: ['object', 'null'],
        additionalProperties: false,
        properties: {
          displayIndex: { type: 'integer', minimum: 0, maximum: 15 },
          quality: { type: 'string', enum: qualityTiers },
        },
      },
    },
  }, async request => {
    enforceMinClientVersion(app, request);
    const controller = await controllerContext(app, request);
    const device = await one(db, `
      SELECT ${deviceColumns}, o.require_host_consent AS "requireHostConsent", o.network_shard AS "networkShard",
             o.allow_file_transfer AS "allowFileTransfer",
             o.max_file_transfer_mb AS "maxFileTransferMb"
      FROM effective_assignments a JOIN devices d ON d.id = a.device_id JOIN organizations o ON o.id = d.org_id
      WHERE d.id = $1 AND a.controller_id = $2 AND d.org_id = $3 AND NOT d.disabled AND d.id <> a.controller_id
    `, [request.params.id, controller.id, controller.orgId]);
    if (!device) throw issue(404, 'DEVICE_NOT_FOUND', '设备不存在');
    return startSession(app, {
      controller,
      device,
      method: 'assigned', rtc: request.headers['x-desk-transport'] === 'rtc2',
      displayIndex: request.body?.displayIndex ?? 0,
      quality: request.body?.quality ?? 'auto',
      ip: request.ip,
    });
  });

  app.post('/v1/direct-session', {
    config: { rateLimit: { max: 30, timeWindow: '1 minute' }, invalidMessage: '请输入 9 位设备码和有效的连接密码' },
    schema: {
      tags: ['controller'], summary: 'Start a session with a device code and password (or client SHA-256 passwordHash)',
      body: {
        type: 'object', required: ['code'],
        properties: {
          code: { type: 'string', pattern: '^[1-9]\\d{8}$' },
          password: { type: 'string', minLength: 6, maxLength: 64 },
          passwordHash: { type: 'string', pattern: '^[0-9a-fA-F]{64}$' },
          displayIndex: { type: 'integer', minimum: 0, maximum: 15 },
          quality: { type: 'string', enum: qualityTiers },
        },
      },
    },
  }, async request => {
    enforceMinClientVersion(app, request);
    const controller = await controllerContext(app, request);
    if (!app.desk.network && request.headers['x-desk-transport'] !== 'rtc2') throw issue(409, 'NETWORK_NOT_CONFIGURED', '设备码连接需要管理服务启用自动组网');
    const { code, password, passwordHash, displayIndex = 0, quality = 'auto' } = request.body;
    if (!passwordHash && !password) {
      throw issue(400, 'INVALID_REQUEST', '请输入 9 位设备码和有效的连接密码');
    }
    const timestamp = now();
    if (await blocked(db, timestamp, controller.id, code)) throw issue(429, 'RATE_LIMITED', '连接尝试过多，请稍后重试');
    const device = await one(db, `
      SELECT ${deviceColumns}, d.connection_password AS password, d.assistance_password AS "assistancePassword",
             d.assistance_expires AS "assistanceExpires", o.allow_external_assistance AS "allowExternal",
             o.require_host_consent AS "requireHostConsent", o.network_shard AS "networkShard",
             o.allow_file_transfer AS "allowFileTransfer",
             o.max_file_transfer_mb AS "maxFileTransferMb"
      FROM devices d JOIN organizations o ON o.id = d.org_id
      WHERE d.access_code = $1 AND NOT d.disabled AND NOT o.disabled AND d.id <> $2
    `, [code, controller.id]);
    const clientHashHex = passwordHash ? passwordHash.toLowerCase() : hash(password);
    const assistanceDigest = Buffer.from(clientHashHex, 'hex');
    const longTermDigest = Buffer.from(hash(clientHashHex), 'hex');
    const matches = (saved, expected) => Boolean(saved) && timingSafeEqual(Buffer.from(saved, 'hex'), expected);
    const external = device && device.org_id !== controller.orgId;
    const assistance = device?.assistanceExpires > timestamp && matches(device.assistancePassword, assistanceDigest) &&
      (!external || device.allowExternal);
    // Long-term connection passwords only work inside the device's own organization.
    const longTerm = !external && matches(device?.password, longTermDigest);
    if (!assistance && !longTerm) {
      await countFailure(db, timestamp, [`controller:${controller.id}`, `code:${code}`]);
      await audit(db, timestamp, {
        orgId: device?.org_id ?? controller.orgId, actorType: 'controller', actorId: controller.id,
        action: 'session.denied', targetType: 'device', targetId: device?.id ?? null, ip: request.ip,
        detail: { code, controllerOrgId: controller.orgId },
      });
      throw issue(403, 'BAD_CREDENTIALS', '设备码或连接密码错误');
    }
    const method = assistance ? (external ? 'external-assistance' : 'assistance') : 'password';
    const target = assistance ? { ...device, password: device.assistancePassword } : device;
    const result = await startSession(app, { controller, device: target, rtc: request.headers['x-desk-transport'] === 'rtc2', method, displayIndex, quality, ip: request.ip });
    if (external) {
      // Cross-organization assistance is recorded on both sides.
      for (const orgId of [device.org_id, controller.orgId]) {
        await audit(db, now(), { orgId, actorType: 'controller', actorId: controller.id, action: 'session.external-assistance',
          targetType: 'device', targetId: device.id, ip: request.ip,
          detail: { lease: result.lease, state: result.state, deviceOrgId: device.org_id, controllerOrgId: controller.orgId,
            controllerName: controller.displayName ?? controller.name, controllerOrgName: controller.orgName, deviceName: device.name } });
      }
    }
    return result;
  });

  app.get('/v1/sessions/:id', {
    schema: { tags: ['controller'], summary: 'Poll session state while waiting for host confirmation', params: idParams },
  }, async request => {
    const controller = await controllerContext(app, request);
    return inspectControllerSession(app, { controllerId: controller.id, leaseId: request.params.id });
  });

  app.post('/v1/sessions/:id/pairing-complete', {
    schema: { tags: ['controller'], summary: 'Confirm that streaming pairing finished', params: idParams },
  }, async request => {
    const controller = await controllerContext(app, request);
    const active = await one(db, `
      SELECT device_id FROM leases WHERE id = $1 AND controller_id = $2 AND state = 'active' AND expires > $3
        AND stream_path IS DISTINCT FROM 'relay'
    `, [request.params.id, controller.id, now()]);
    if (!active) throw issue(409, 'SESSION_EXPIRED', '会话已过期');
    await db.query('DELETE FROM pairing_jobs WHERE device_id = $1 AND lease = $2', [active.device_id, request.params.id]);
    await notify(app.desk.bus, `host:${active.device_id}`, { type: 'pairing-complete', lease: request.params.id }, request.log);
    return { ok: true };
  });

  app.patch('/v1/sessions/:id', {
    config: { invalidMessage: '保持时长需在 45–600 秒之间' },
    schema: {
      tags: ['controller'],
      summary: 'Renew a session lease; mobile controllers may hold it up to 10 minutes while suspended behind Moonlight',
      params: idParams,
      body: {
        type: ['object', 'null'], additionalProperties: false,
        properties: { holdSeconds: { type: 'integer', minimum: 45, maximum: 600 } },
      },
    },
  }, async request => {
    const controller = await controllerContext(app, request);
    const timestamp = now();
    const hold = request.body?.holdSeconds ? request.body.holdSeconds * 1000 : durations.lease;
    // Keep a pending pairing alive through slow first connects and the mobile
    // handoff. Never recreate a completed job or extend it beyond ten minutes
    // from activation, even for a desktop that continues renewing all day.
    const result = await db.query(`
      WITH renewed AS (
        UPDATE leases SET expires = GREATEST(expires, $1)
        WHERE id = $2 AND controller_id = $3 AND state = 'active' AND expires > $4
          AND stream_path IS DISTINCT FROM 'relay'
        RETURNING id, device_id, expires, LEAST(expires, started_at + $5) AS pairing_until
      ), kept AS (
        UPDATE pairing_jobs p SET expires = r.pairing_until FROM renewed r
        WHERE p.device_id = r.device_id AND p.lease = r.id AND p.expires > $4 AND p.expires < r.pairing_until
      )
      SELECT id, expires FROM renewed
    `, [timestamp + hold, request.params.id, controller.id, timestamp, durations.pairingWindow]);
    if (!result.rowCount) throw issue(409, 'SESSION_EXPIRED', '会话已过期');
    return { ok: true, expires: result.rows[0].expires };
  });

  app.delete('/v1/sessions/:id', {
    schema: { tags: ['controller'], summary: 'End a session', params: idParams },
  }, async request => {
    const controller = await controllerContext(app, request);
    // One transaction, so the history row is always closed as 'released' (not later by an unrelated sweep under
    // another reason) together with the lease and its pairing job.
    const removed = await transaction(db, async client => {
      const row = await one(client, 'DELETE FROM leases WHERE id = $1 AND controller_id = $2 RETURNING state, device_id',
        [request.params.id, controller.id]);
      if (!row) return null;
      await client.query('DELETE FROM pairing_jobs WHERE lease = $1', [request.params.id]);
      await endSessions(client, now(), 'released');
      return row;
    });
    if (removed) {
      await notify(app.desk.bus, `host:${removed.device_id}`, { type: 'session-released', lease: request.params.id }, request.log);
      await notify(app.desk.bus, `lease:${request.params.id}`, { type: 'session-released' }, request.log);
      if (removed.state === 'active') await app.desk.publishPolicy(controller.networkShard);
    }
    return { ok: true };
  });
}
