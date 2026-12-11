import { createHash, randomUUID } from 'node:crypto';
import { createReadStream, createWriteStream } from 'node:fs';
import { mkdir, open, readdir, rm, stat } from 'node:fs/promises';
import { join } from 'node:path';
import { bearer, controllerContext, userContext } from '../auth.mjs';
import { audit } from '../audit.mjs';
import { all, one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';
import { inspectControllerSession } from '../services/sessions.mjs';
import { forwardRequest, needsForward } from '../services/spool-forward.mjs';
import { qualityTiers } from '../services/stream.mjs';
import { hash, token, uuidPattern } from '../util.mjs';

/** Returns the full, explicit set of session controls. */
export function normalizeControls(raw) {
  const value = raw && typeof raw === 'object' ? raw : {};
  return { privacyScreen: Boolean(value.privacyScreen), blockInput: Boolean(value.blockInput), lockOnEnd: Boolean(value.lockOnEnd) };
}

const sessionParams = {
  type: 'object',
  required: ['id'],
  properties: { id: { type: 'string', pattern: uuidPattern } },
};

const fileParams = {
  type: 'object',
  required: ['id', 'fileId'],
  properties: {
    id: { type: 'string', pattern: uuidPattern },
    fileId: { type: 'string', pattern: uuidPattern },
  },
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

/** Removes spooled session directories whose lease is no longer active. */
export async function sweepSessionFiles(db, spoolDir) {
  if (!spoolDir) return;
  let entries;
  try {
    entries = await readdir(spoolDir, { withFileTypes: true });
  } catch {
    return;
  }
  if (!entries.length) return;
  const active = new Set((await all(db, 'SELECT id FROM leases')).map(row => row.id));
  for (const entry of entries) {
    if (entry.isDirectory() && !active.has(entry.name)) {
      await rm(join(spoolDir, entry.name), { recursive: true, force: true }).catch(() => {});
    }
  }
}

const uploadParams = {
  type: 'object',
  required: ['id', 'uploadId'],
  properties: {
    id: { type: 'string', pattern: uuidPattern },
    uploadId: { type: 'string', pattern: uuidPattern },
  },
};

/** Largest chunk accepted by one resumable-upload request. */
export const uploadChunkLimit = 67_108_864;
const writerLeaseMs = 120_000;
const clipboardBodyLimit = 262_144 * 6 + 1_024;

/**
 * Parses a single `bytes=` range against a resource of `size` bytes.
 * Returns null when no (or an unsupported multi-) range was asked for, 'invalid' when unsatisfiable.
 */
export function parseRange(header, size) {
  if (typeof header !== 'string' || !header.startsWith('bytes=') || header.includes(',')) return null;
  const match = /^bytes=(\d*)-(\d*)$/.exec(header.trim());
  if (!match || (!match[1] && !match[2])) return 'invalid';
  let start;
  let end;
  if (!match[1]) {
    const suffix = Number(match[2]);
    if (!suffix) return 'invalid';
    start = Math.max(0, size - suffix);
    end = size - 1;
  } else {
    start = Number(match[1]);
    end = match[2] ? Math.min(Number(match[2]), size - 1) : size - 1;
  }
  if (!Number.isSafeInteger(start) || start >= size || end < start) return 'invalid';
  return { start, end };
}

async function spoolFileExists(path) {
  try {
    return (await stat(path)).isFile();
  } catch {
    return false;
  }
}

async function hashFile(path) {
  const hasher = createHash('sha256');
  for await (const chunk of createReadStream(path)) hasher.update(chunk);
  return hasher.digest('hex');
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
           d.org_id, d.credential AS device_credential, d.disabled AS device_disabled,
           c.credential AS controller_credential, c.disabled AS controller_disabled, c.user_id,
           u.disabled AS user_disabled,
           o.disabled AS org_disabled, o.allow_clipboard, o.allow_file_transfer, o.max_file_transfer_mb,
           o.allow_privacy_screen, o.allow_remote_lock, l.controls
    FROM leases l
    JOIN devices d ON d.id = l.device_id
    JOIN controllers c ON c.id = l.controller_id
    JOIN organizations o ON o.id = d.org_id
    LEFT JOIN users u ON u.id = c.user_id
    WHERE l.id = $1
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
      direction: 'controller-to-host',
      lease,
    };
  }
  if (digest === lease.device_credential) {
    return {
      role: 'host',
      actorType: 'device',
      actorId: lease.device_id,
      direction: 'host-to-controller',
      lease,
    };
  }
  throw issue(403, 'SESSION_FORBIDDEN', '无权访问此远控会话的数据通道');
}

/**
 * H6 experience routes:
 * - Multi-display live switching (`PATCH /v1/sessions/:id/display`)
 * - Bidirectional session clipboard sync (`GET/POST /v1/sessions/:id/clipboard`)
 * - DLP-governed bidirectional file transfer (`GET/POST /v1/sessions/:id/files`, `GET /v1/sessions/:id/files/:fileId`)
 * - Personal mobile/web controller provisioning (`POST /v1/me/mobile-controller`)
 */
export default async function experienceRoutes(app) {
  const { db, now, bus, fileSpoolDir, spoolForwarding } = app.desk;

  /** Registers a fully received, verified file and notifies the other session participant. */
  async function recordTransfer(participant, request, { fileId, fileName, byteSize, sha256, targetPath }) {
    const timestamp = now();
    await db.query(`
      INSERT INTO session_files (id, lease_id, direction, file_name, byte_size, sha256, storage_path, created_at, spool_node)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
    `, [fileId, request.params.id, participant.direction, fileName, byteSize, sha256, targetPath, timestamp,
      spoolForwarding.node]);

    await audit(db, timestamp, {
      orgId: participant.lease.org_id,
      actorType: participant.actorType,
      actorId: participant.actorId,
      action: 'session.file-transfer',
      targetType: 'session',
      targetId: request.params.id,
      ip: request.ip,
      detail: { fileId, fileName, byteSize, sha256, direction: participant.direction },
    });

    const event = { type: 'file-transferred', fileId, name: fileName, size: byteSize, sha256, direction: participant.direction };
    if (participant.role === 'controller') {
      await bus?.emit(`host:${participant.lease.device_id}`, { ...event, lease: request.params.id });
    } else {
      await bus?.emit(`lease:${request.params.id}`, event);
    }
    return { id: fileId, name: fileName, size: byteSize, sha256, direction: participant.direction, createdAt: timestamp };
  }

  app.post('/v1/me/mobile-controller', {
    schema: {
      tags: ['me'],
      summary: 'Provision or rotate the signed-in user personal Mobile/Web controller identity',
    },
  }, async request => {
    const context = await userContext(app, request);
    const key = token();
    const credentialHash = hash(key);
    const label = '移动端 Web 控制端';
    const timestamp = now();

    const id = await transaction(db, async client => {
      const existing = await one(client, `
        SELECT id, disabled FROM controllers WHERE user_id = $1 AND org_id = $2 AND name = $3 FOR UPDATE
      `, [context.userId, context.orgId, label]);
      if (existing) {
        // Rotating the key must not undo an administrator's decision to disable this controller.
        if (existing.disabled) throw issue(403, 'CONTROLLER_DISABLED', '该移动控制端已被管理员停用，请联系管理员');
        await client.query('UPDATE controllers SET credential = $1 WHERE id = $2', [credentialHash, existing.id]);
        await audit(client, timestamp, {
          orgId: context.orgId, actorType: 'user', actorId: context.userId, action: 'controller.mobile-rotate',
          targetType: 'controller', targetId: existing.id, ip: request.ip, detail: { name: label },
        });
        return existing.id;
      }
      const createdId = randomUUID();
      await client.query(`
        INSERT INTO controllers (id, org_id, user_id, name, credential, created_at)
        VALUES ($1, $2, $3, $4, $5, $6)
      `, [createdId, context.orgId, context.userId, label, credentialHash, timestamp]);
      await audit(client, timestamp, {
        orgId: context.orgId,
        actorType: 'user',
        actorId: context.userId,
        action: 'controller.mobile-provision',
        targetType: 'controller',
        targetId: createdId,
        ip: request.ip,
      });
      return createdId;
    });
    const org = await one(db, 'SELECT network_shard FROM organizations WHERE id = $1', [context.orgId]);
    await app.desk.publishPolicy(org?.network_shard ?? 'default');
    return { id, name: label, key };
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

  app.get('/v1/sessions/:id/clipboard', {
    schema: {
      tags: ['experience'],
      summary: 'Read latest synced clipboard text for an active session',
      params: sessionParams,
      querystring: {
        type: 'object',
        additionalProperties: false,
        properties: {
          after: { type: 'string', pattern: '^\\d{1,12}$' },
        },
      },
    },
  }, async request => {
    const participant = await sessionParticipant(app, request, request.params.id);
    if (!participant.lease.allow_clipboard) {
      throw issue(403, 'CLIPBOARD_DISABLED', '组织安全策略已禁止远控剪贴板同步');
    }
    const row = await one(db, `
      SELECT sequence, direction, text_content AS text, updated_at AS "updatedAt"
      FROM session_clipboards WHERE lease_id = $1
    `, [request.params.id]);
    if (!row) return { sequence: 0, text: null, direction: null, updatedAt: null };
    if (request.query.after !== undefined && row.sequence <= Number(request.query.after)) {
      return { sequence: row.sequence, unchanged: true };
    }
    return row;
  });

  app.post('/v1/sessions/:id/clipboard', {
    // 262,144 characters can take up to 6 bytes each once JSON-encoded (\uXXXX escapes); the global 64 KB body
    // limit would otherwise reject clipboards far below the advertised size (about 21k CJK characters).
    bodyLimit: clipboardBodyLimit,
    config: { invalidMessage: '剪贴板文本不能为空且不超过 256 KB' },
    schema: {
      tags: ['experience'],
      summary: 'Push clipboard text between controller and controlled host',
      params: sessionParams,
      body: {
        type: 'object',
        required: ['text'],
        additionalProperties: false,
        properties: {
          text: { type: 'string', minLength: 1, maxLength: 262_144 },
        },
      },
    },
  }, async request => {
    const participant = await sessionParticipant(app, request, request.params.id);
    if (!participant.lease.allow_clipboard) {
      throw issue(403, 'CLIPBOARD_DISABLED', '组织安全策略已禁止远控剪贴板同步');
    }
    const timestamp = now();
    const saved = await one(db, `
      INSERT INTO session_clipboards (lease_id, sequence, direction, text_content, updated_at)
      VALUES ($1, 1, $2, $3, $4)
      ON CONFLICT (lease_id) DO UPDATE SET
        sequence = session_clipboards.sequence + 1,
        direction = excluded.direction,
        text_content = excluded.text_content,
        updated_at = excluded.updated_at
      RETURNING sequence
    `, [request.params.id, participant.direction, request.body.text, timestamp]);

    if (participant.role === 'controller') {
      await bus?.emit(`host:${participant.lease.device_id}`, {
        type: 'clipboard-updated',
        lease: request.params.id,
        sequence: saved.sequence,
        direction: participant.direction,
      });
    } else {
      await bus?.emit(`lease:${request.params.id}`, {
        type: 'clipboard-updated',
        sequence: saved.sequence,
        direction: participant.direction,
      });
    }
    return { ok: true, sequence: saved.sequence, direction: participant.direction };
  });

  app.get('/v1/sessions/:id/files', {
    schema: {
      tags: ['experience'],
      summary: 'List files transferred within an active session',
      params: sessionParams,
    },
  }, async request => {
    const participant = await sessionParticipant(app, request, request.params.id);
    if (!participant.lease.allow_file_transfer) {
      throw issue(403, 'FILE_TRANSFER_DISABLED', '组织安全策略已禁止远控文件传输');
    }
    const files = await all(db, `
      SELECT id, direction, file_name AS name, byte_size AS size, sha256, created_at AS "createdAt"
      FROM session_files WHERE lease_id = $1 ORDER BY created_at DESC, id DESC
    `, [request.params.id]);
    return { files };
  });

  app.get('/v1/sessions/:id/files/:fileId', {
    schema: {
      tags: ['experience'],
      summary: 'Download a file transferred within an active session',
      params: fileParams,
    },
  }, async (request, reply) => {
    const participant = await sessionParticipant(app, request, request.params.id);
    if (!participant.lease.allow_file_transfer) {
      throw issue(403, 'FILE_TRANSFER_DISABLED', '组织安全策略已禁止远控文件传输');
    }
    const file = await one(db, `
      SELECT id, file_name, byte_size, sha256, storage_path, spool_node
      FROM session_files WHERE id = $1 AND lease_id = $2
    `, [request.params.fileId, request.params.id]);
    if (!file) throw issue(404, 'FILE_NOT_FOUND', '传输文件不存在或随会话结束已清理');
    // Spooled on another replica: stream the request there.
    if (needsForward(spoolForwarding, request, file.spool_node)) {
      return forwardRequest(spoolForwarding, request, reply, file.spool_node);
    }
    // The spool is local disk: answer cleanly (instead of a 500 / truncated 200) when the bytes are not on this
    // instance, e.g. a multi-replica deployment whose spool directory is not shared between pods.
    if (!await spoolFileExists(file.storage_path)) {
      throw issue(404, 'FILE_NOT_FOUND', '传输文件不存在或随会话结束已清理');
    }

    const range = parseRange(request.headers.range, file.byte_size);
    if (range === 'invalid') {
      return reply.code(416).header('content-range', `bytes */${file.byte_size}`).send();
    }
    reply
      .header('content-type', 'application/octet-stream')
      .header('accept-ranges', 'bytes')
      .header('x-desk-sha256', file.sha256)
      .header('x-desk-file-name', encodeURIComponent(file.file_name))
      .header('content-disposition', `attachment; filename*=UTF-8''${encodeURIComponent(file.file_name)}`);
    if (range) {
      reply
        .code(206)
        .header('content-range', `bytes ${range.start}-${range.end}/${file.byte_size}`)
        .header('content-length', String(range.end - range.start + 1));
      return reply.send(createReadStream(file.storage_path, { start: range.start, end: range.end }));
    }
    reply.header('content-length', String(file.byte_size));
    return reply.send(createReadStream(file.storage_path));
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

  app.post('/v1/sessions/:id/p2p-files/:fileId/relay', {
    schema: {
      tags: ['experience'],
      summary: 'Ask the host to send an offered file through the server relay because the peer-to-peer path failed',
      params: fileParams,
    },
  }, async request => {
    const participant = await sessionParticipant(app, request, request.params.id);
    if (participant.role !== 'controller') throw issue(403, 'SESSION_FORBIDDEN', '仅控制端可以请求中转');
    if (!participant.lease.allow_file_transfer) throw issue(403, 'FILE_TRANSFER_DISABLED', '组织安全策略已禁止远控文件传输');
    await bus?.emit(`host:${participant.lease.device_id}`, {
      type: 'file-relay-requested', lease: request.params.id, fileId: request.params.fileId,
    });
    return { ok: true };
  });

  app.put('/v1/sessions/:id/controls', {
    config: { invalidMessage: '请提供有效的会话控制选项' },
    schema: {
      tags: ['controller'],
      summary: 'Toggle host privacy screen, local input blocking and lock-on-disconnect for an active session',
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
    if ((request.body.privacyScreen || request.body.blockInput) && !lease.allow_privacy_screen) {
      throw issue(403, 'PRIVACY_SCREEN_DISABLED', '组织安全策略未开放隐私屏与本地输入屏蔽');
    }
    if (request.body.lockOnEnd && !lease.allow_remote_lock) {
      throw issue(403, 'REMOTE_LOCK_DISABLED', '组织安全策略未开放远程锁屏');
    }
    const timestamp = now();
    const updated = await one(db, `
      UPDATE leases SET controls = controls || $2::jsonb
      WHERE id = $1 AND state = 'active' AND expires > $3
      RETURNING controls
    `, [request.params.id, JSON.stringify(request.body), timestamp]);
    if (!updated) throw issue(409, 'SESSION_EXPIRED', '远控会话未激活或已结束');
    await audit(db, timestamp, {
      orgId: lease.org_id, actorType: 'controller', actorId: lease.controller_id, action: 'session.controls',
      targetType: 'session', targetId: request.params.id, ip: request.ip, detail: request.body,
    });
    const controls = normalizeControls(updated.controls);
    await bus?.emit(`host:${lease.device_id}`, { type: 'controls-changed', lease: request.params.id, controls });
    return { ok: true, controls };
  });

  app.post('/v1/sessions/:id/lock', {
    schema: { tags: ['controller'], summary: 'Lock the host workstation immediately', params: sessionParams },
  }, async request => {
    const participant = await sessionParticipant(app, request, request.params.id);
    if (participant.role !== 'controller') throw issue(403, 'SESSION_FORBIDDEN', '仅控制端可以远程锁屏');
    if (!participant.lease.allow_remote_lock) throw issue(403, 'REMOTE_LOCK_DISABLED', '组织安全策略未开放远程锁屏');
    const timestamp = now();
    await audit(db, timestamp, {
      orgId: participant.lease.org_id, actorType: 'controller', actorId: participant.lease.controller_id,
      action: 'session.lock', targetType: 'session', targetId: request.params.id, ip: request.ip,
    });
    await bus?.emit(`host:${participant.lease.device_id}`, { type: 'lock-requested', lease: request.params.id });
    return { ok: true };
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
      UPDATE pairing_jobs p SET pin = $3, expires = GREATEST(p.expires, $4)
      FROM leases l
      WHERE l.id = $1 AND l.controller_id = $2 AND l.state = 'active' AND l.expires > $5
        AND p.lease = l.id AND p.device_id = l.device_id
      RETURNING p.device_id
    `, [request.params.id, controller.id, request.body.pin, timestamp + 120_000, timestamp]);
    if (!job) throw issue(409, 'PAIRING_NOT_PENDING', '当前会话没有待完成的配对，请重新发起连接');
    await bus?.emit(`host:${job.device_id}`, { type: 'pairing-pin', lease: request.params.id });
    return { ok: true };
  });

  app.post('/v1/sessions/:id/stream', {
    config: { invalidMessage: '请提供有效的传输路径和画质档位' },
    schema: {
      tags: ['controller'],
      summary: 'Report the measured mesh path and running profile; returns the profile recommended for it',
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
    const { path, tier = null, quality = 'auto' } = request.body;
    const previous = await one(db, `
      SELECT l.stream_path, d.org_id FROM leases l JOIN devices d ON d.id = l.device_id
      WHERE l.id = $1 AND l.controller_id = $2 AND l.state = 'active' AND l.expires > $3
    `, [request.params.id, controller.id, now()]);
    if (!previous) throw issue(409, 'SESSION_EXPIRED', '远控会话未激活或已结束');
    await db.query('UPDATE leases SET stream_path = $2, stream_tier = COALESCE($3, stream_tier) WHERE id = $1',
      [request.params.id, path, tier]);
    if (previous.stream_path && previous.stream_path !== path) {
      await audit(db, now(), {
        orgId: previous.org_id, actorType: 'controller', actorId: controller.id, action: 'session.path-changed',
        targetType: 'session', targetId: request.params.id, ip: request.ip,
        detail: { from: previous.stream_path, to: path, latencyMs: request.body.latencyMs ?? null },
      });
    }
    const session = await inspectControllerSession(app, { controllerId: controller.id, leaseId: request.params.id, quality });
    const profile = path === 'relay' ? session.stream.relay : session.stream.direct;
    return { ok: true, path, profile, stream: session.stream };
  });

  await app.register(async function binaryUploadScope(scoped) {
    scoped.addContentTypeParser('application/octet-stream', (req, payload, done) => {
      done(null, payload);
    });

    scoped.post('/v1/sessions/:id/uploads', {
      config: { invalidMessage: '请提供文件名、大小和 SHA-256' },
      schema: {
        tags: ['experience'],
        summary: 'Create a resumable upload for a large file (resume with HEAD/PUT)',
        params: sessionParams,
        body: {
          type: 'object', required: ['name', 'size', 'sha256'], additionalProperties: false,
          properties: {
            name: { type: 'string', minLength: 1, maxLength: 1024 },
            size: { type: 'integer', minimum: 1 },
            sha256: { type: 'string', pattern: '^[0-9a-fA-F]{64}$' },
          },
        },
      },
    }, async request => {
      const participant = await sessionParticipant(app, request, request.params.id);
      if (!participant.lease.allow_file_transfer) {
        throw issue(403, 'FILE_TRANSFER_DISABLED', '组织安全策略已禁止远控文件传输');
      }
      const fileName = sanitizeTransferFileName(encodeURIComponent(request.body.name));
      const maxBytes = participant.lease.max_file_transfer_mb * 1024 * 1024;
      if (request.body.size > maxBytes) {
        throw issue(413, 'FILE_TOO_LARGE', `文件大小超过组织策略上限（${participant.lease.max_file_transfer_mb} MB）`);
      }
      const leaseDir = join(fileSpoolDir, request.params.id);
      await mkdir(leaseDir, { recursive: true });
      const uploadId = randomUUID();
      const storagePath = join(leaseDir, `${uploadId}.part`);
      await (await open(storagePath, 'w', 0o600)).close();
      const timestamp = now();
      await db.query(`
        INSERT INTO session_uploads (id, lease_id, direction, actor_type, actor_id, file_name, byte_size, sha256,
                                     storage_path, created_at, updated_at, spool_node)
        VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $10, $11)
      `, [uploadId, request.params.id, participant.direction, participant.actorType, participant.actorId, fileName,
        request.body.size, request.body.sha256.toLowerCase(), storagePath, timestamp, spoolForwarding.node]);
      return { id: uploadId, name: fileName, size: request.body.size, offset: 0, chunkLimit: uploadChunkLimit };
    });

    async function ownUpload(request) {
      const participant = await sessionParticipant(app, request, request.params.id);
      if (!participant.lease.allow_file_transfer) {
        throw issue(403, 'FILE_TRANSFER_DISABLED', '组织安全策略已禁止远控文件传输');
      }
      const upload = await one(db, `
        SELECT id, file_name, byte_size, sha256, received, storage_path, actor_type, actor_id, spool_node
        FROM session_uploads WHERE id = $1 AND lease_id = $2
      `, [request.params.uploadId, request.params.id]);
      if (!upload || upload.actor_type !== participant.actorType || upload.actor_id !== participant.actorId) {
        throw issue(404, 'UPLOAD_NOT_FOUND', '上传任务不存在或已随会话结束清理');
      }
      return { participant, upload };
    }

    scoped.get('/v1/sessions/:id/uploads/:uploadId', {
      schema: { tags: ['experience'], summary: 'Bytes already received for a resumable upload', params: uploadParams },
    }, async (request, reply) => {
      const { upload } = await ownUpload(request);
      if (needsForward(spoolForwarding, request, upload.spool_node)) {
        return forwardRequest(spoolForwarding, request, reply, upload.spool_node);
      }
      return { id: upload.id, name: upload.file_name, size: upload.byte_size, offset: upload.received, chunkLimit: uploadChunkLimit };
    });

    scoped.put('/v1/sessions/:id/uploads/:uploadId', {
      bodyLimit: uploadChunkLimit,
      schema: {
        tags: ['experience'],
        summary: 'Append a chunk at X-Desk-Offset; the last chunk verifies SHA-256 and publishes the file',
        params: uploadParams,
      },
    }, async (request, reply) => {
      const { participant, upload } = await ownUpload(request);
      // The partial file lives on the replica that created the upload; stream the chunk there.
      if (needsForward(spoolForwarding, request, upload.spool_node)) {
        return forwardRequest(spoolForwarding, request, reply, upload.spool_node, { body: request.body });
      }
      const offset = Number(request.headers['x-desk-offset']);
      if (!Number.isSafeInteger(offset) || offset < 0) {
        throw issue(400, 'INVALID_REQUEST', '请在 X-Desk-Offset 中提供当前续传偏移量');
      }
      const stream = request.body;
      if (!stream || typeof stream[Symbol.asyncIterator] !== 'function') {
        throw issue(400, 'INVALID_REQUEST', '请使用 application/octet-stream 上传分片');
      }
      if (!await spoolFileExists(upload.storage_path)) {
        throw issue(409, 'UPLOAD_STORAGE_UNAVAILABLE', '上传缓存不可用，请重新创建上传任务');
      }
      const writer = randomUUID();
      const timestamp = now();
      // Only one writer per upload, and only at the offset the server already holds.
      const claimed = await one(db, `
        UPDATE session_uploads SET writer = $3, writer_until = $4
        WHERE id = $1 AND received = $2 AND (writer IS NULL OR writer_until < $5)
        RETURNING received
      `, [upload.id, offset, writer, timestamp + writerLeaseMs, timestamp]);
      if (!claimed) {
        const current = await one(db, 'SELECT received FROM session_uploads WHERE id = $1', [upload.id]);
        reply.code(409);
        return { code: 'UPLOAD_OFFSET_MISMATCH', message: '续传偏移量不一致，请按 offset 继续', offset: current?.received ?? 0 };
      }

      let written = 0;
      let failure = null;
      const handle = await open(upload.storage_path, 'r+');
      try {
        // Drop bytes past the committed offset left by an interrupted earlier attempt.
        await handle.truncate(offset);
        for await (const chunk of stream) {
          if (offset + written + chunk.length > upload.byte_size) {
            throw issue(413, 'UPLOAD_OVERFLOW', '上传内容超过声明的文件大小');
          }
          await handle.write(chunk, 0, chunk.length, offset + written);
          written += chunk.length;
        }
      } catch (error) {
        failure = error;
      } finally {
        await handle.close().catch(() => {});
      }
      const received = offset + written;
      await db.query(`
        UPDATE session_uploads SET received = $3, writer = NULL, writer_until = NULL, updated_at = $4
        WHERE id = $1 AND writer = $2
      `, [upload.id, writer, received, now()]);
      if (failure) throw failure;

      if (received < upload.byte_size) {
        return { id: upload.id, offset: received, size: upload.byte_size, complete: false };
      }
      const size = (await stat(upload.storage_path)).size;
      const sha256 = await hashFile(upload.storage_path);
      if (size !== upload.byte_size || sha256 !== upload.sha256) {
        await rm(upload.storage_path, { force: true }).catch(() => {});
        await db.query('DELETE FROM session_uploads WHERE id = $1', [upload.id]);
        throw issue(400, 'FILE_CHECKSUM_MISMATCH', '文件 SHA-256 校验不一致，请重新上传');
      }
      const finished = await one(db, 'DELETE FROM session_uploads WHERE id = $1 RETURNING id', [upload.id]);
      if (!finished) throw issue(409, 'UPLOAD_NOT_FOUND', '上传任务已完成');
      const targetPath = join(fileSpoolDir, request.params.id, `${upload.id}.bin`);
      const { rename } = await import('node:fs/promises');
      await rename(upload.storage_path, targetPath);
      const file = await recordTransfer(participant, request, {
        fileId: upload.id, fileName: upload.file_name, byteSize: size, sha256, targetPath,
      });
      return { ...file, offset: size, complete: true };
    });

    scoped.delete('/v1/sessions/:id/uploads/:uploadId', {
      schema: { tags: ['experience'], summary: 'Abandon a resumable upload', params: uploadParams },
    }, async (request, reply) => {
      const { upload } = await ownUpload(request);
      if (needsForward(spoolForwarding, request, upload.spool_node)) {
        return forwardRequest(spoolForwarding, request, reply, upload.spool_node);
      }
      await db.query('DELETE FROM session_uploads WHERE id = $1', [upload.id]);
      await rm(upload.storage_path, { force: true }).catch(() => {});
      return { ok: true };
    });

    scoped.post('/v1/sessions/:id/files', {
      bodyLimit: 524_288_000,
      schema: {
        tags: ['experience'],
        summary: 'Stream-upload a file across an active session with SHA-256 integrity & DLP audit',
        params: sessionParams,
      },
    }, async request => {
      const participant = await sessionParticipant(app, request, request.params.id);
      if (!participant.lease.allow_file_transfer) {
        throw issue(403, 'FILE_TRANSFER_DISABLED', '组织安全策略已禁止远控文件传输');
      }
      const fileName = sanitizeTransferFileName(request.headers['x-desk-file-name']);
      const expectedSha = typeof request.headers['x-desk-sha256'] === 'string'
        ? request.headers['x-desk-sha256'].trim().toLowerCase()
        : null;
      if (expectedSha && !/^[0-9a-f]{64}$/.test(expectedSha)) {
        throw issue(400, 'INVALID_REQUEST', 'X-Desk-SHA256 必须为 64 位十六进制摘要');
      }

      const maxBytes = participant.lease.max_file_transfer_mb * 1024 * 1024;
      const leaseDir = join(fileSpoolDir, request.params.id);
      await mkdir(leaseDir, { recursive: true });
      const fileId = randomUUID();
      const targetPath = join(leaseDir, `${fileId}.bin`);

      const hasher = createHash('sha256');
      let byteSize = 0;
      const stream = request.body;
      if (!stream || typeof stream[Symbol.asyncIterator] !== 'function') {
        throw issue(400, 'INVALID_REQUEST', '请使用 application/octet-stream 上传文件内容');
      }

      const out = createWriteStream(targetPath, { mode: 0o600 });
      try {
        for await (const chunk of stream) {
          byteSize += chunk.length;
          if (byteSize > maxBytes) {
            throw issue(413, 'FILE_TOO_LARGE', `文件大小超过组织策略上限（${participant.lease.max_file_transfer_mb} MB）`);
          }
          hasher.update(chunk);
          if (!out.write(chunk)) {
            await new Promise((resolve, reject) => {
              const onDrain = () => {
                out.off('error', onError);
                resolve();
              };
              const onError = err => {
                out.off('drain', onDrain);
                reject(err);
              };
              out.once('drain', onDrain);
              out.once('error', onError);
            });
          }
        }
        await new Promise((resolve, reject) => {
          out.end(err => (err ? reject(err) : resolve()));
        });
      } catch (err) {
        out.destroy();
        await rm(targetPath, { force: true }).catch(() => {});
        throw err;
      }

      if (byteSize === 0) {
        await rm(targetPath, { force: true }).catch(() => {});
        throw issue(400, 'EMPTY_FILE', '不能传输空文件');
      }
      const sha256 = hasher.digest('hex');
      if (expectedSha && sha256 !== expectedSha) {
        await rm(targetPath, { force: true }).catch(() => {});
        throw issue(400, 'FILE_CHECKSUM_MISMATCH', '文件 SHA-256 校验不一致，已拒绝保存');
      }

      return recordTransfer(participant, request, { fileId, fileName, byteSize, sha256, targetPath });
    });
  });
}
