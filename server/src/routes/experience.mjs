import { createHash, randomUUID } from 'node:crypto';
import { createReadStream, createWriteStream } from 'node:fs';
import { mkdir, readdir, rm } from 'node:fs/promises';
import { join } from 'node:path';
import { bearer, controllerContext, userContext } from '../auth.mjs';
import { audit } from '../audit.mjs';
import { all, one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';
import { hash, token, uuidPattern } from '../util.mjs';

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
           o.disabled AS org_disabled, o.allow_clipboard, o.allow_file_transfer, o.max_file_transfer_mb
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
  const { db, now, bus, fileSpoolDir } = app.desk;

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
      SELECT id, file_name, byte_size, sha256, storage_path
      FROM session_files WHERE id = $1 AND lease_id = $2
    `, [request.params.fileId, request.params.id]);
    if (!file) throw issue(404, 'FILE_NOT_FOUND', '传输文件不存在或随会话结束已清理');

    reply
      .header('content-type', 'application/octet-stream')
      .header('content-length', String(file.byte_size))
      .header('x-desk-sha256', file.sha256)
      .header('x-desk-file-name', encodeURIComponent(file.file_name))
      .header('content-disposition', `attachment; filename*=UTF-8''${encodeURIComponent(file.file_name)}`);
    return reply.send(createReadStream(file.storage_path));
  });

  await app.register(async function binaryUploadScope(scoped) {
    scoped.addContentTypeParser('application/octet-stream', (req, payload, done) => {
      done(null, payload);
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

      const timestamp = now();
      await db.query(`
        INSERT INTO session_files (id, lease_id, direction, file_name, byte_size, sha256, storage_path, created_at)
        VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
      `, [fileId, request.params.id, participant.direction, fileName, byteSize, sha256, targetPath, timestamp]);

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

      if (participant.role === 'controller') {
        await bus?.emit(`host:${participant.lease.device_id}`, {
          type: 'file-transferred',
          lease: request.params.id,
          fileId,
          name: fileName,
          size: byteSize,
          sha256,
          direction: participant.direction,
        });
      } else {
        await bus?.emit(`lease:${request.params.id}`, {
          type: 'file-transferred',
          fileId,
          name: fileName,
          size: byteSize,
          sha256,
          direction: participant.direction,
        });
      }

      return { id: fileId, name: fileName, size: byteSize, sha256, direction: participant.direction, createdAt: timestamp };
    });
  });
}
