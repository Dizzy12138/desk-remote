import { randomUUID } from 'node:crypto';
import { bearer, controllerContext, userContext } from '../auth.mjs';
import { audit } from '../audit.mjs';
import { isUniqueViolation, one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';
import { inactiveControls, inspectControllerSession, notifyLeasesRevoked } from '../services/sessions.mjs';
import { qualityTiers } from '../services/stream.mjs';
import { hash, token, uuidPattern } from '../util.mjs';

const sessionParams = {
  type: 'object',
  required: ['id'],
  properties: { id: { type: 'string', pattern: uuidPattern } },
};

/** Sanitizes an incoming filename to a safe basename with no path separators or control characters. */
export function sanitizeTransferFileName(rawHeader) {
  if (typeof rawHeader !== 'string' || !rawHeader.trim()) {
    throw issue(400, 'INVALID_FILE_NAME', '请提供有效的文件名（X-Desk-File-Name）');
  }
  let decoded;
  try {
    decoded = decodeURIComponent(rawHeader.trim());
  } catch {
    decoded = rawHeader.trim();
  }
  const base = decoded
    .replaceAll('\\', '/')
    .split('/')
    .pop()
    ?.replace(/[\u0000-\u001f\u007f]/g, '')
    .trim() ?? '';
  if (!base || base === '.' || base === '..' || base.length > 180) {
    throw issue(400, 'INVALID_FILE_NAME', '文件名无效或过长');
  }
  return base;
}

// Retire the data plane before parsing a body, even for older binary clients or requests
// forwarded by a replica from a previous release. There is no disk, database or bus fallback.
async function relayDisabled() {
  throw issue(410, 'RELAY_DISABLED', '仅支持设备直连，服务器不再中转文件或剪贴板。请更新双方客户端并检查直连状态。');
}

/** Session controls a controller may request on the host. */
const controlKeys = ['privacyScreen', 'blockInput', 'lockOnEnd'];

/**
 * Resolves either the active controller OR the controlled host participating in active lease `leaseId`.
 * Rejects any unrelated device/controller token with 403/404.
 */
async function sessionParticipant(app, request, leaseId) {
  const { db, now } = app.desk;
  const supplied = bearer(request);
  if (!supplied) throw issue(401, 'CREDENTIAL_MISSING', '缺少会话访问凭据');
  const digest = hash(supplied);
  const timestamp = now();

  const lease = await one(db, `
    SELECT l.id, l.device_id, l.controller_id, l.state, l.expires, l.display_index,
           d.org_id, d.address, d.p2p_file_port, l.transfer_token, d.credential AS device_credential, d.disabled AS device_disabled,
           c.credential AS controller_credential, c.disabled AS controller_disabled, c.user_id,
           u.disabled AS user_disabled,
           o.disabled AS org_disabled, o.allow_file_transfer, o.max_file_transfer_mb
    FROM leases l
    JOIN devices d ON d.id = l.device_id
    JOIN controllers c ON c.id = l.controller_id
    JOIN organizations o ON o.id = d.org_id
    LEFT JOIN users u ON u.id = c.user_id
    WHERE l.id = $1 AND l.stream_path IS DISTINCT FROM 'relay'
  `, [leaseId]);

  if (!lease || lease.state !== 'active' || lease.expires <= timestamp) {
    throw issue(409, 'SESSION_EXPIRED', '远控会话未激活或已结束');
  }
  if (lease.org_disabled || lease.device_disabled || lease.controller_disabled || lease.user_disabled) {
    throw issue(403, 'ACCESS_REVOKED', '会话关联的设备或账号已停用');
  }

  if (digest === lease.controller_credential) {
    return {
      role: 'controller',
      actorType: 'controller',
      actorId: lease.controller_id,
      lease,
    };
  }
  if (digest === lease.device_credential) {
    return {
      role: 'host',
      actorType: 'device',
      actorId: lease.device_id,
      lease,
    };
  }
  throw issue(403, 'SESSION_FORBIDDEN', '无权访问此远控会话的数据通道');
}

export default async function experienceRoutes(app) {
  const { db, now, bus } = app.desk;

  // Keep explicit tombstones so old clients can distinguish a permanent policy change
  // from a transient transfer failure. Fastify supplies HEAD for each GET.
  for (const [path, methods] of [
    ['clipboard', ['get', 'post']],
    ['files', ['get', 'post']],
    ['files/:fileId', ['get']],
    ['uploads', ['post']],
    ['uploads/:uploadId', ['get', 'put', 'delete']],
    ['p2p-files/:fileId/relay', ['post']],
  ]) {
    for (const method of methods) {
      app[method](`/v1/sessions/:id/${path}`, {
        onRequest: relayDisabled,
        schema: {
          tags: ['experience'], deprecated: true, security: [],
          summary: 'Retired: the server never relays session data',
          response: { 410: {
            description: 'RELAY_DISABLED. Establish a direct peer connection instead.',
            type: 'object', properties: { code: { type: 'string' }, message: { type: 'string' } },
          } },
        },
      }, relayDisabled);
    }
  }

  app.post('/v1/me/mobile-controller', {
    config: { invalidMessage: '请提供有效的安装标识（8–128 位字母、数字或 ._:-）' },
    schema: {
      tags: ['me'],
      summary: 'Provision or rotate the signed-in user personal Mobile/Web controller identity',
      description: 'With `installationId` (a random id the app generates once per installation), each phone or browser '
        + 'gets its own controller and only that installation\'s key is rotated, so signing in elsewhere does not sign this '
        + 'installation out. Without it (legacy clients), the single shared mobile controller is rotated.',
      body: {
        type: ['object', 'null'],
        additionalProperties: false,
        properties: {
          installationId: { type: 'string', pattern: '^[A-Za-z0-9._:-]{8,128}$' },
          deviceName: { type: 'string', minLength: 1, maxLength: 60 },
        },
      },
    },
  }, async request => {
    const context = await userContext(app, request);
    const installationId = request.body?.installationId ?? null;
    const deviceName = request.body?.deviceName?.replace(/[\u0000-\u001f\u007f]/g, '').trim() || null;
    const key = token();
    const credentialHash = hash(key);
    const legacyLabel = '移动端 Web 控制端';
    const label = installationId && deviceName ? `移动端 · ${deviceName}`.slice(0, 100) : legacyLabel;
    const timestamp = now();

    const provision = () => transaction(db, async client => {
      // An installation only ever rotates its own controller. Callers without an installation id keep the
      // previous behaviour: one shared controller per person, rotated on every sign-in.
      const existing = installationId
        ? await one(client, `
          SELECT id, disabled FROM controllers WHERE user_id = $1 AND org_id = $2 AND installation_id = $3 FOR UPDATE
        `, [context.userId, context.orgId, installationId])
        : await one(client, `
          SELECT id, disabled FROM controllers
          WHERE user_id = $1 AND org_id = $2 AND name = $3 AND installation_id IS NULL FOR UPDATE
        `, [context.userId, context.orgId, legacyLabel]);
      if (existing) {
        // Rotating the key must not undo an administrator's decision to disable this controller.
        if (existing.disabled) throw issue(403, 'CONTROLLER_DISABLED', '该移动控制端已被管理员停用，请联系管理员');
        await client.query(`
          UPDATE controllers SET credential = $1, name = CASE WHEN $3::boolean THEN $4 ELSE name END WHERE id = $2
        `, [credentialHash, existing.id, Boolean(installationId && deviceName), label]);
        await audit(client, timestamp, {
          orgId: context.orgId, actorType: 'user', actorId: context.userId, action: 'controller.mobile-rotate',
          targetType: 'controller', targetId: existing.id, ip: request.ip,
          detail: { name: label, installation: Boolean(installationId) },
        });
        return existing.id;
      }
      const createdId = randomUUID();
      await client.query(`
        INSERT INTO controllers (id, org_id, user_id, name, credential, installation_id, created_at)
        VALUES ($1, $2, $3, $4, $5, $6, $7)
      `, [createdId, context.orgId, context.userId, label, credentialHash, installationId, timestamp]);
      await audit(client, timestamp, {
        orgId: context.orgId,
        actorType: 'user',
        actorId: context.userId,
        action: 'controller.mobile-provision',
        targetType: 'controller',
        targetId: createdId,
        ip: request.ip,
        detail: { name: label, installation: Boolean(installationId) },
      });
      return createdId;
    });
    let id;
    try {
      id = await provision();
    } catch (error) {
      // Two first sign-ins of the same installation raced on the unique index: the retry rotates the winner's key.
      if (!installationId || !isUniqueViolation(error)) throw error;
      id = await provision();
    }
    const org = await one(db, 'SELECT network_shard FROM organizations WHERE id = $1', [context.orgId]);
    await app.desk.publishPolicy(org?.network_shard ?? 'default');
    const nameRow = await one(db, 'SELECT name FROM controllers WHERE id = $1', [id]);
    return { id, name: nameRow?.name ?? label, key, installationId };
  });

  app.patch('/v1/sessions/:id/display', {
    config: { invalidMessage: '请提供有效的显示器编号（0–15）' },
    schema: {
      tags: ['controller'],
      summary: 'Switch active remote display monitor mid-session',
      params: sessionParams,
      body: {
        type: 'object',
        required: ['displayIndex'],
        additionalProperties: false,
        properties: {
          displayIndex: { type: 'integer', minimum: 0, maximum: 15 },
        },
      },
    },
  }, async request => {
    const controller = await controllerContext(app, request);
    const { displayIndex } = request.body;
    const updated = await one(db, `
      UPDATE leases SET display_index = $1
      WHERE id = $2 AND controller_id = $3 AND state = 'active' AND expires > $4
      RETURNING device_id
    `, [displayIndex, request.params.id, controller.id, now()]);
    if (!updated) throw issue(409, 'SESSION_EXPIRED', '会话已过期');
    await bus?.emit(`host:${updated.device_id}`, {
      type: 'display-selected',
      lease: request.params.id,
      displayIndex,
    });
    return { ok: true, displayIndex };
  });

  app.post('/v1/sessions/:id/p2p-files', {
    config: { invalidMessage: '请提供有效的点对点传输记录' },
    schema: {
      tags: ['experience'],
      summary: 'Record a peer-to-peer file transfer over the mesh (host offers a file, or the receiver confirms delivery)',
      params: sessionParams,
      body: {
        type: 'object', required: ['fileId', 'name', 'size', 'sha256', 'stage'], additionalProperties: false,
        properties: {
          fileId: { type: 'string', pattern: uuidPattern },
          name: { type: 'string', minLength: 1, maxLength: 1024 },
          size: { type: 'integer', minimum: 1 },
          sha256: { type: 'string', pattern: '^[0-9a-fA-F]{64}$' },
          stage: { type: 'string', enum: ['offered', 'delivered'] },
        },
      },
    },
  }, async request => {
    const participant = await sessionParticipant(app, request, request.params.id);
    const { lease } = participant;
    if (!lease.allow_file_transfer) throw issue(403, 'FILE_TRANSFER_DISABLED', '组织安全策略已禁止远控文件传输');
    if (!lease.address || !lease.p2p_file_port || !lease.transfer_token) {
      throw issue(409, 'DIRECT_REQUIRED', '被控端未提供直连文件端口，无法传输。请更新客户端并检查组网状态。');
    }
    const { fileId, size, stage } = request.body;
    if (size > lease.max_file_transfer_mb * 1024 * 1024) {
      throw issue(413, 'FILE_TOO_LARGE', `文件大小超过组织策略上限（${lease.max_file_transfer_mb} MB）`);
    }
    const name = sanitizeTransferFileName(encodeURIComponent(request.body.name));
    const sha256 = request.body.sha256.toLowerCase();
    const timestamp = now();
    if (stage === 'offered') {
      // Controllers only ever connect to the host, so only the host offers files for the controller to pull.
      if (participant.role !== 'host') throw issue(403, 'SESSION_FORBIDDEN', '仅被控端可以发起点对点文件推送');
      await audit(db, timestamp, {
        orgId: lease.org_id, actorType: 'device', actorId: lease.device_id, action: 'session.file-offer',
        targetType: 'session', targetId: request.params.id, ip: request.ip,
        detail: { fileId, fileName: name, byteSize: size, sha256, direction: 'host-to-controller', via: 'p2p' },
      });
      await bus?.emit(`lease:${request.params.id}`, {
        type: 'file-offered', fileId, name, size, sha256, direction: 'host-to-controller', via: 'p2p',
      });
      return { ok: true };
    }
    // `delivered` is reported by the receiving side once the SHA-256 matched.
    const direction = participant.role === 'host' ? 'controller-to-host' : 'host-to-controller';
    await audit(db, timestamp, {
      orgId: lease.org_id, actorType: participant.actorType, actorId: participant.actorId, action: 'session.file-transfer',
      targetType: 'session', targetId: request.params.id, ip: request.ip,
      detail: { fileId, fileName: name, byteSize: size, sha256, direction, via: 'p2p' },
    });
    const event = { type: 'file-delivered', fileId, name, size, sha256, direction, via: 'p2p' };
    if (participant.role === 'host') await bus?.emit(`lease:${request.params.id}`, event);
    else await bus?.emit(`host:${lease.device_id}`, { ...event, lease: request.params.id });
    return { ok: true };
  });

  app.put('/v1/sessions/:id/controls', {
    config: { invalidMessage: '请提供有效的会话控制选项' },
    schema: {
      tags: ['controller'],
      summary: 'Clear legacy controls. Enabling privacy, local input blocking or lock-on-end returns 403.',
      description: 'Only false flags are accepted. A reset clears all three flags, including settings saved by older versions.',
      params: sessionParams,
      body: {
        type: 'object',
        minProperties: 1,
        additionalProperties: false,
        properties: Object.fromEntries(controlKeys.map(key => [key, { type: 'boolean' }])),
      },
    },
  }, async request => {
    const participant = await sessionParticipant(app, request, request.params.id);
    if (participant.role !== 'controller') throw issue(403, 'SESSION_FORBIDDEN', '仅控制端可以修改会话控制选项');
    const { lease } = participant;
    if (request.body.privacyScreen || request.body.blockInput) {
      throw issue(403, 'PRIVACY_SCREEN_DISABLED', '当前版本暂不支持隐私屏和屏蔽本地键鼠');
    }
    if (request.body.lockOnEnd) {
      throw issue(403, 'REMOTE_LOCK_DISABLED', '当前版本暂不支持远程锁屏或断开后锁屏');
    }
    const timestamp = now();
    const updated = await one(db, `
      UPDATE leases SET controls = $2::jsonb
      WHERE id = $1 AND state = 'active' AND expires > $3
      RETURNING id
    `, [request.params.id, JSON.stringify(inactiveControls), timestamp]);
    if (!updated) throw issue(409, 'SESSION_EXPIRED', '远控会话未激活或已结束');
    await audit(db, timestamp, {
      orgId: lease.org_id, actorType: 'controller', actorId: lease.controller_id, action: 'session.controls',
      targetType: 'session', targetId: request.params.id, ip: request.ip, detail: inactiveControls,
    });
    const controls = inactiveControls;
    await bus?.emit(`host:${lease.device_id}`, { type: 'controls-changed', lease: request.params.id, controls });
    return { ok: true, controls };
  });

  app.post('/v1/sessions/:id/lock', {
    schema: { tags: ['controller'], summary: 'Unavailable in this version. Returns 403 REMOTE_LOCK_DISABLED.', params: sessionParams },
  }, async request => {
    const participant = await sessionParticipant(app, request, request.params.id);
    if (participant.role !== 'controller') throw issue(403, 'SESSION_FORBIDDEN', '仅控制端可以远程锁屏');
    throw issue(403, 'REMOTE_LOCK_DISABLED', '当前版本暂不支持远程锁屏或断开后锁屏');
  });

  app.put('/v1/sessions/:id/pairing-pin', {
    config: { invalidMessage: '请输入 Moonlight 显示的 4 位配对 PIN' },
    schema: {
      tags: ['controller'],
      summary: 'Submit the PIN shown by a mobile Moonlight client so the host accepts its pairing',
      params: sessionParams,
      body: {
        type: 'object', required: ['pin'], additionalProperties: false,
        properties: { pin: { type: 'string', pattern: '^\\d{4}$' } },
      },
    },
  }, async request => {
    const controller = await controllerContext(app, request);
    const timestamp = now();
    const job = await one(db, `
      UPDATE pairing_jobs p SET pin = $3
      FROM leases l
      WHERE l.id = $1 AND l.controller_id = $2 AND l.state = 'active' AND l.expires > $4 AND p.expires > $4
        AND l.stream_path IS DISTINCT FROM 'relay'
        AND p.lease = l.id AND p.device_id = l.device_id
      RETURNING p.device_id
    `, [request.params.id, controller.id, request.body.pin, timestamp]);
    if (!job) throw issue(409, 'PAIRING_NOT_PENDING', '当前会话没有待完成的配对，请重新发起连接');
    await bus?.emit(`host:${job.device_id}`, { type: 'pairing-pin', lease: request.params.id });
    return { ok: true };
  });

  app.post('/v1/sessions/:id/stream', {
    config: { invalidMessage: '请提供有效的传输路径和画质档位' },
    schema: {
      tags: ['controller'],
      summary: 'Report direct/local path and receive a direct streaming profile',
      description: 'Reporting relay revokes the lease and returns 409 DIRECT_REQUIRED. No relay profile is available.',
      params: sessionParams,
      body: {
        type: 'object', required: ['path'], additionalProperties: false,
        properties: {
          path: { type: 'string', enum: ['direct', 'relay', 'local'] },
          tier: { type: 'string', enum: qualityTiers },
          latencyMs: { type: 'number', minimum: 0, maximum: 60_000 },
          quality: { type: 'string', enum: qualityTiers },
        },
      },
    },
  }, async request => {
    const controller = await controllerContext(app, request);
    const { path, tier = null, quality } = request.body;
    const previous = await one(db, `
      SELECT l.stream_path, d.org_id FROM leases l JOIN devices d ON d.id = l.device_id
      WHERE l.id = $1 AND l.controller_id = $2 AND l.state = 'active' AND l.expires > $3
    `, [request.params.id, controller.id, now()]);
    if (!previous) throw issue(409, 'SESSION_EXPIRED', '远控会话未激活或已结束');
    if (path === 'relay' || previous.stream_path === 'relay') {
      // A legacy controller may already be using this route. Withdraw its lease and
      // pairing job together before notifying either endpoint or publishing the ACL.
      const timestamp = now();
      const removed = await transaction(db, async client => {
        const row = await one(client, `
          DELETE FROM leases l USING devices d, organizations o
          WHERE l.id = $1 AND l.controller_id = $2 AND l.state = 'active' AND l.expires > $3
            AND d.id = l.device_id AND o.id = d.org_id
          RETURNING l.id, l.device_id, l.stream_path, d.org_id, o.network_shard
        `, [request.params.id, controller.id, timestamp]);
        if (!row) throw issue(409, 'SESSION_EXPIRED', '远控会话未激活或已结束');
        await client.query('DELETE FROM pairing_jobs WHERE lease = $1', [row.id]);
        await client.query(`
          UPDATE sessions_history SET ended_at = $2, end_reason = 'direct-required'
          WHERE id = $1 AND ended_at IS NULL
        `, [row.id, timestamp]);
        await audit(client, timestamp, {
          orgId: row.org_id, actorType: 'controller', actorId: controller.id, action: 'session.relay-blocked',
          targetType: 'session', targetId: row.id, ip: request.ip, detail: { from: row.stream_path, to: path },
        });
        return row;
      });
      await notifyLeasesRevoked(bus, [removed], app.log);
      await app.desk.publishPolicy(removed.network_shard).catch(error => {
        app.log.warn({ err: error }, 'direct-only policy refresh failed; scheduled refresh will retry');
      });
      throw issue(409, 'DIRECT_REQUIRED', '未能建立设备直连，当前会话已结束。请检查双方网络后重连。');
    }
    // A player may still report its previous tier during a path change. Only an
    // explicit quality choice should override the preference saved at acquisition.
    await db.query(`
      UPDATE leases SET stream_path = $2, stream_tier = COALESCE($3, stream_tier, $4)
      WHERE id = $1 AND stream_path IS DISTINCT FROM 'relay'
    `, [request.params.id, path, quality ?? null, tier]);
    if (previous.stream_path && previous.stream_path !== path) {
      await audit(db, now(), {
        orgId: previous.org_id, actorType: 'controller', actorId: controller.id, action: 'session.path-changed',
        targetType: 'session', targetId: request.params.id, ip: request.ip,
        detail: { from: previous.stream_path, to: path, latencyMs: request.body.latencyMs ?? null },
      });
    }
    const session = await inspectControllerSession(app, { controllerId: controller.id, leaseId: request.params.id });
    return { ok: true, path, profile: session.stream.direct, stream: session.stream };
  });
}
