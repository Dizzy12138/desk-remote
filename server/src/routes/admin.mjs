import { randomUUID } from 'node:crypto';
import QRCode from 'qrcode';
import { adminContext } from '../auth.mjs';
import { adminActor, audit } from '../audit.mjs';
import { all, one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';
import { nodeTag } from '../providers/headscale.mjs';
import { deviceStatus, deviceStatusDetail, deviceStatusReason, insertDevice } from '../services/devices.mjs';
import { dropGrantsFor, revokeStaleLeases } from '../services/access.mjs';
import { withApprovalBudget } from '../services/attempts.mjs';
import { endSessions, notifyLeasesRevoked } from '../services/sessions.mjs';
import { approvalCodePattern, durations, enrollmentLink, hash, token, uuidPattern, validName } from '../util.mjs';

const idParams = { type: 'object', required: ['id'], properties: { id: { type: 'string', pattern: uuidPattern } } };
const nameBody = { type: 'object', required: ['name'], properties: { name: { type: 'string', minLength: 1, maxLength: 100 } } };
const codeBody = {
  type: 'object', required: ['code'],
  properties: { code: { type: 'string' }, userID: { type: 'string', pattern: uuidPattern } },
};
// Keyset pagination: `before` is the opaque `next` cursor returned by the previous page.
const auditQuery = {
  type: 'object',
  properties: { limit: { type: 'string', pattern: '^\\d{1,3}$' }, before: { type: 'string', pattern: '^\\d{1,18}$' } },
};
const sessionQuery = {
  type: 'object',
  properties: {
    limit: { type: 'string', pattern: '^\\d{1,3}$' },
    before: { type: 'string', pattern: `^\\d{1,15}_${uuidPattern.slice(1, -1)}$` },
  },
};
const pageLimit = query => Math.min(Number(query.limit ?? 100), 500) || 100;

async function buildEnrollmentPayload(app, request, { ticket, mode }) {
  const server = app.desk.publicUrl ?? `${request.protocol}://${request.host}`;
  const link = enrollmentLink({ server, ticket, mode });
  const svg = await QRCode.toString(link, { type: 'svg', margin: 1, errorCorrectionLevel: 'M' });
  return { link, qr: `data:image/svg+xml;base64,${Buffer.from(svg).toString('base64')}` };
}

/** Organization administration. Every query is scoped to the caller's organization. */
export default async function adminRoutes(app) {
  const { db, now } = app.desk;
  const tags = ['admin'];

  app.get('/v1/admin/organization', { schema: { tags, summary: 'Current organization settings' } }, async request => {
    const context = await adminContext(app, request);
    const org = await one(db, `
      SELECT id, name, slug, plan, device_limit AS "deviceLimit", allow_external_assistance AS "allowExternalAssistance",
             require_totp AS "requireTotp", require_host_consent AS "requireHostConsent",
             FALSE AS "allowClipboard", allow_file_transfer AS "allowFileTransfer",
             max_file_transfer_mb AS "maxFileTransferMb", FALSE AS "allowPrivacyScreen",
             FALSE AS "allowRemoteLock",
             (SELECT COUNT(*)::int FROM devices WHERE org_id = $1) AS "deviceCount"
      FROM organizations WHERE id = $1
    `, [context.orgId]);
    return { ...org, isPlatformAdmin: context.kind === 'platform' };
  });

  app.patch('/v1/admin/organization', {
    config: { invalidMessage: '需要提供有效的组织设置' },
    schema: {
      tags, summary: 'Update organization settings',
      body: {
        type: 'object', minProperties: 1, additionalProperties: false,
        properties: {
          name: { type: 'string', minLength: 1, maxLength: 100 },
          allowExternalAssistance: { type: 'boolean' },
          requireTotp: { type: 'boolean' },
          requireHostConsent: { type: 'boolean' },
          allowClipboard: { type: 'boolean', deprecated: true, description: 'Clipboard relay is disabled. Only false is supported.' },
          allowFileTransfer: { type: 'boolean' },
          maxFileTransferMb: { type: 'integer', minimum: 1, maximum: 102_400 },
          allowPrivacyScreen: { type: 'boolean', deprecated: true, description: 'Unavailable. Only false is supported.' },
          allowRemoteLock: { type: 'boolean', deprecated: true, description: 'Unavailable. Only false is supported.' },
        },
      },
    },
  }, async request => {
    const context = await adminContext(app, request, 'settings');
    const {
      name, allowExternalAssistance, requireTotp, requireHostConsent,
      allowClipboard, allowFileTransfer, maxFileTransferMb, allowPrivacyScreen, allowRemoteLock,
    } = request.body;
    if (allowPrivacyScreen) throw issue(403, 'PRIVACY_SCREEN_DISABLED', '当前版本暂不支持隐私屏和屏蔽本地键鼠');
    if (allowRemoteLock) throw issue(403, 'REMOTE_LOCK_DISABLED', '当前版本暂不支持远程锁屏或断开后锁屏');
    if (allowClipboard) throw issue(410, 'RELAY_DISABLED', '服务器不支持剪贴板中转');
    if (name !== undefined && !validName(name)) throw issue(400, 'INVALID_REQUEST', '请输入有效的组织名称');
    await transaction(db, async client => {
      await client.query(`
        UPDATE organizations SET name = COALESCE($2, name),
          allow_external_assistance = COALESCE($3, allow_external_assistance),
          require_totp = COALESCE($4, require_totp),
          require_host_consent = COALESCE($5, require_host_consent),
          allow_clipboard = COALESCE($6, allow_clipboard),
          allow_file_transfer = COALESCE($7, allow_file_transfer),
          max_file_transfer_mb = COALESCE($8, max_file_transfer_mb),
          allow_privacy_screen = COALESCE($9, allow_privacy_screen),
          allow_remote_lock = COALESCE($10, allow_remote_lock)
        WHERE id = $1
      `, [
        context.orgId, name?.trim() ?? null, allowExternalAssistance ?? null,
        requireTotp ?? null, requireHostConsent ?? null,
        allowClipboard ?? null, allowFileTransfer ?? null, maxFileTransferMb ?? null,
        allowPrivacyScreen ?? null, allowRemoteLock ?? null,
      ]);
      await audit(client, now(), { ...adminActor(context, request), action: 'organization.update',
        targetType: 'organization', targetId: context.orgId, detail: request.body });
    });
    if (requireHostConsent !== undefined) await app.desk.publishPolicy();
    return { ok: true };
  });

  app.post('/v1/invitations', { schema: { tags, summary: 'One-time device invitation (1 hour) with deep link & QR' } }, async request => {
    const context = await adminContext(app, request, 'manage');
    const invitation = token();
    const expires = now() + durations.invitation;
    await db.query('INSERT INTO invitations (code, org_id, expires) VALUES ($1, $2, $3)', [hash(invitation), context.orgId, expires]);
    await audit(db, now(), { ...adminActor(context, request), action: 'invitation.create', detail: { expires } });
    const extra = await buildEnrollmentPayload(app, request, { ticket: invitation, mode: 'invite' });
    return { invitation, expires, ...extra };
  });

  app.post('/v1/admin/deployments', {
    config: { invalidMessage: '安装数量须为 1 到 1000' },
    schema: {
      tags, summary: 'Deployment ticket for N machines (24 hours, host-only by default)',
      body: {
        type: 'object', required: ['limit'], additionalProperties: false,
        properties: {
          limit: { type: 'integer', minimum: 1, maximum: 1000 },
          hostOnly: { type: 'boolean' },
        },
      },
    },
  }, async request => {
    const context = await adminContext(app, request, 'manage');
    const { limit, hostOnly = true } = request.body;
    const invitation = token();
    const expires = now() + durations.deployment;
    await db.query('INSERT INTO deployments (code, org_id, expires, remaining, host_only) VALUES ($1, $2, $3, $4, $5)',
      [hash(invitation), context.orgId, expires, limit, hostOnly]);
    await audit(db, now(), { ...adminActor(context, request), action: 'deployment.create', detail: { limit, expires, hostOnly } });
    const extra = await buildEnrollmentPayload(app, request, { ticket: invitation, mode: 'deploy' });
    return { invitation, expires, hostOnly, ...extra };
  });

  for (const kind of ['device', 'controller']) {
    app.post(`/v1/admin/${kind}-requests/:action`, {
      config: { invalidMessage: '请核对八位审批码', rateLimit: { max: 30, timeWindow: '1 minute' } },
      schema: {
        tags, summary: `Inspect or approve a ${kind} registration request`, body: codeBody,
        params: { type: 'object', properties: { action: { type: 'string', enum: ['inspect', 'approve'] } } },
      },
    }, async request => {
      const context = await adminContext(app, request, request.params.action === 'approve' ? 'manage' : 'read');
      const { code } = request.body;
      if (!approvalCodePattern.test(code)) throw issue(400, 'INVALID_REQUEST', '请核对八位审批码');
      return withApprovalBudget(app.desk.db, [`org:${context.orgId}`, `ip:${request.ip}`], now(), () => (kind === 'device'
        ? reviewDeviceRequest(app, request, context, code, request.params.action)
        : reviewControllerRequest(app, request, context, code, request.params.action)));
    });
  }

  app.post('/v1/admin/controller-invitations', {
    config: { invalidMessage: '请输入有效的控制端名称' }, schema: { tags, summary: 'Controller invitation', body: nameBody },
  }, async request => {
    const context = await adminContext(app, request, 'manage');
    const { name } = request.body;
    if (!validName(name)) throw issue(400, 'INVALID_REQUEST', '请输入有效的控制端名称');
    const id = randomUUID();
    const invitation = token();
    const expires = now() + durations.invitation;
    await transaction(db, async client => {
      await client.query('INSERT INTO controllers (id, org_id, name, credential, created_at) VALUES ($1, $2, $3, $4, $5)',
        [id, context.orgId, name.trim(), hash(token()), now()]);
      await client.query('INSERT INTO controller_invitations (code, controller_id, expires) VALUES ($1, $2, $3)',
        [hash(invitation), id, expires]);
      await audit(client, now(), { ...adminActor(context, request), action: 'controller-invitation.create',
        targetType: 'controller', targetId: id, detail: { name: name.trim() } });
    });
    const extra = await buildEnrollmentPayload(app, request, { ticket: invitation, mode: 'controller' });
    return { id, invitation, expires, ...extra };
  });

  app.get('/v1/admin/devices', { schema: { tags, summary: 'Devices, controllers and registration overview' } },
    async request => {
      const { orgId } = await adminContext(app, request);
      const timestamp = now();
      const devices = (await all(db, `
        SELECT id, access_code AS code, name, address, registered_at AS "registeredAt", last_seen AS "lastSeen",
               rtc, ready, disabled, health_reason AS "healthReason", platform, client_version AS "clientVersion",
               unattended, displays
        FROM devices WHERE org_id = $1 ORDER BY registered_at DESC, lower(name)
      `, [orgId])).map(({ ready, healthReason, ...device }) => {
        const status = deviceStatus({ ...device, ready }, timestamp);
        const detail = { ...device, healthReason };
        return {
          ...device, address: device.address || null, status,
          statusDetail: deviceStatusDetail(detail, status), statusReason: deviceStatusReason(detail, status),
        };
      });
      const invitation = await one(db, `
        SELECT COUNT(*) FILTER (WHERE NOT redeemed AND expires > $2)::int AS pending,
               COUNT(*) FILTER (WHERE NOT redeemed AND expires <= $2)::int AS expired,
               COUNT(*) FILTER (WHERE redeemed)::int AS redeemed
        FROM invitations WHERE org_id = $1
      `, [orgId, timestamp]);
      const assigned = new Map();
      for (const { controller_id, device_id } of await all(db, `
        SELECT a.controller_id, a.device_id FROM assignments a JOIN controllers c ON c.id = a.controller_id WHERE c.org_id = $1
      `, [orgId])) {
        if (!assigned.has(controller_id)) assigned.set(controller_id, []);
        assigned.get(controller_id).push(device_id);
      }
      const controllers = (await all(db, `
        SELECT c.id, c.name, c.disabled, c.user_id AS "userID", u.name AS "userName"
        FROM controllers c LEFT JOIN users u ON u.id = c.user_id WHERE c.org_id = $1 ORDER BY lower(c.name)
      `, [orgId])).map(controller => ({ ...controller, deviceIDs: assigned.get(controller.id) ?? [] }));
      // Pending self-service requests are not yet bound to an organization; only the platform view counts them.
      const pendingDevices = orgId === app.desk.defaultOrgId ? (await one(db, `
        SELECT COUNT(*)::int AS count FROM device_requests r WHERE r.expires > $1
          AND NOT EXISTS (SELECT 1 FROM devices d WHERE d.credential = r.credential)
      `, [timestamp])).count : 0;
      return { devices, invitation, controllers, pendingDevices };
    });

  app.post('/v1/admin/controllers', {
    config: { invalidMessage: '请输入有效的控制端名称' }, schema: { tags, summary: 'Create a controller key', body: nameBody },
  }, async request => {
    const context = await adminContext(app, request, 'manage');
    const { name } = request.body;
    if (!validName(name)) throw issue(400, 'INVALID_REQUEST', '请输入有效的控制端名称');
    const id = randomUUID();
    const key = token();
    await transaction(db, async client => {
      await client.query('INSERT INTO controllers (id, org_id, name, credential, created_at) VALUES ($1, $2, $3, $4, $5)',
        [id, context.orgId, name.trim(), hash(key), now()]);
      await audit(client, now(), { ...adminActor(context, request), action: 'controller.create',
        targetType: 'controller', targetId: id, detail: { name: name.trim() } });
    });
    return { id, key };
  });

  app.patch('/v1/admin/controllers/:id', {
    config: { invalidMessage: '需要提供控制端状态或设备分配' },
    schema: {
      tags, summary: 'Update controller assignments or state', params: idParams,
      body: {
        type: 'object',
        properties: { deviceIDs: { type: 'array', maxItems: 1000, items: { type: 'string' } }, disabled: { type: 'boolean' } },
      },
    },
  }, async request => {
    const context = await adminContext(app, request, 'manage');
    const { id } = request.params;
    const { deviceIDs, disabled } = request.body;
    if (disabled === undefined && deviceIDs === undefined) throw issue(400, 'INVALID_REQUEST', '需要提供控制端状态或设备分配');
    const revoked = await transaction(db, async client => {
      if (!await one(client, 'SELECT 1 FROM controllers WHERE id = $1 AND org_id = $2 FOR UPDATE', [id, context.orgId])) {
        throw issue(404, 'CONTROLLER_NOT_FOUND', '控制端不存在');
      }
      const unique = deviceIDs && [...new Set(deviceIDs)];
      if (unique) {
        const { count } = await one(client, 'SELECT COUNT(*)::int AS count FROM devices WHERE id = ANY($1) AND org_id = $2',
          [unique, context.orgId]);
        if (count !== unique.length) throw issue(400, 'INVALID_REQUEST', '设备分配包含无效设备');
      }
      if (disabled !== undefined) await client.query('UPDATE controllers SET disabled = $1 WHERE id = $2', [disabled, id]);
      if (unique) {
        await client.query('DELETE FROM assignments WHERE controller_id = $1', [id]);
        await client.query('INSERT INTO assignments (controller_id, device_id) SELECT $1, unnest($2::text[])', [id, unique]);
      }
      // A disabled controller loses every session, including temporary (password / assistance) ones.
      const dropped = disabled
        ? (await client.query('DELETE FROM leases WHERE controller_id = $1 RETURNING id, device_id', [id])).rows
        : [];
      const stale = await revokeStaleLeases(client, now(), disabled ? 'controller-disabled' : 'access-revoked', context.orgId);
      await audit(client, now(), { ...adminActor(context, request), action: 'controller.update',
        targetType: 'controller', targetId: id, detail: { disabled, deviceIDs: unique } });
      return [...dropped, ...stale];
    });
    await notifyLeasesRevoked(app.desk.bus, revoked, request.log);
    await app.desk.publishPolicy();
    return { ok: true };
  });

  app.delete('/v1/admin/controllers/:id', {
    schema: { tags, summary: 'Delete a controller and revoke its sessions', params: idParams },
  }, async request => {
    const context = await adminContext(app, request, 'manage');
    const { id } = request.params;
    const { removed, leases, shard } = await transaction(db, async client => {
      const org = await one(client, 'SELECT network_shard FROM organizations WHERE id = $1', [context.orgId]);
      const affected = (await all(client, 'SELECT id, device_id FROM leases WHERE controller_id = $1', [id]));
      const controller = await one(client, 'DELETE FROM controllers WHERE id = $1 AND org_id = $2 RETURNING name',
        [id, context.orgId]);
      if (!controller) throw issue(404, 'CONTROLLER_NOT_FOUND', '控制端不存在');
      await dropGrantsFor(client, 'controller', id);
      await endSessions(client, now(), 'controller-deleted');
      await audit(client, now(), { ...adminActor(context, request), action: 'controller.delete',
        targetType: 'controller', targetId: id, detail: { name: controller.name } });
      const standalone = await client.query('SELECT 1 FROM deployment_devices WHERE device_id = $1', [id]).then(result => !result.rowCount);
      return { removed: standalone, leases: affected, shard: org?.network_shard ?? 'default' };
    });
    await notifyLeasesRevoked(app.desk.bus, leases, request.log);
    await app.desk.publishPolicy(shard);
    // A deployed machine shares its network node with its host identity, which remains.
    if (removed && app.desk.network) await removeNetworkNodes(app, shard, nodeTag('controller', id));
    return { ok: true };
  });

  app.patch('/v1/admin/devices/:id', {
    config: { invalidMessage: '需要指定设备启用状态' },
    schema: {
      tags, summary: 'Enable or pause a device', params: idParams,
      body: { type: 'object', required: ['disabled'], properties: { disabled: { type: 'boolean' } } },
    },
  }, async request => {
    const context = await adminContext(app, request, 'manage');
    const { id } = request.params;
    const { disabled } = request.body;
    const { leases, shard } = await transaction(db, async client => {
      const org = await one(client, 'SELECT network_shard FROM organizations WHERE id = $1', [context.orgId]);
      const result = await client.query(`
        UPDATE devices SET disabled = $1, last_seen = NULL, ready = FALSE,
          assistance_password = NULL, assistance_expires = NULL WHERE id = $2 AND org_id = $3 AND disabled <> $1
      `, [disabled, id, context.orgId]);
      if (!result.rowCount && !await one(client, 'SELECT 1 FROM devices WHERE id = $1 AND org_id = $2', [id, context.orgId])) {
        throw issue(404, 'DEVICE_NOT_FOUND', '设备不存在');
      }
      let affected = [];
      if (disabled) {
        affected = (await client.query('DELETE FROM leases WHERE device_id = $1 RETURNING id', [id])).rows;
        await endSessions(client, now(), 'device-disabled');
      }
      await audit(client, now(), { ...adminActor(context, request), action: 'device.update',
        targetType: 'device', targetId: id, detail: { disabled } });
      return { leases: affected, shard: org?.network_shard ?? 'default' };
    });
    if (disabled) {
      await app.desk.bus?.emit(`host:${id}`, { type: 'device-disabled' });
      for (const lease of leases) await app.desk.bus?.emit(`lease:${lease.id}`, { type: 'revoked' });
    }
    await app.desk.publishPolicy(shard);
    return { ok: true };
  });

  app.delete('/v1/admin/devices/:id', {
    schema: { tags, summary: 'Delete a device, its deployed controller identity and its network node', params: idParams },
  }, async request => {
    const context = await adminContext(app, request, 'manage');
    const { id } = request.params;
    const { leases, shard } = await transaction(db, async client => {
      const org = await one(client, 'SELECT network_shard FROM organizations WHERE id = $1', [context.orgId]);
      const device = await one(client, 'SELECT name FROM devices WHERE id = $1 AND org_id = $2 FOR UPDATE', [id, context.orgId]);
      if (!device) throw issue(404, 'DEVICE_NOT_FOUND', '设备不存在');
      const deployed = await one(client, 'SELECT 1 FROM deployment_devices WHERE device_id = $1', [id]);
      // Sessions on this device, and sessions its deployed controller identity holds on other devices.
      const affected = (await client.query(`
        DELETE FROM leases WHERE device_id = $1 OR ($2 AND controller_id = $1) RETURNING id, device_id
      `, [id, Boolean(deployed)])).rows;
      await client.query('DELETE FROM devices WHERE id = $1', [id]);
      if (deployed) await client.query('DELETE FROM controllers WHERE id = $1 AND org_id = $2', [id, context.orgId]);
      await dropGrantsFor(client, 'device', id);
      if (deployed) await dropGrantsFor(client, 'controller', id);
      await client.query('DELETE FROM network_admissions WHERE tag = $1', [nodeTag('host', id)]);
      await endSessions(client, now(), 'device-deleted');
      await audit(client, now(), { ...adminActor(context, request), action: 'device.delete',
        targetType: 'device', targetId: id, detail: { name: device.name, deployedController: Boolean(deployed) } });
      return { leases: affected, shard: org?.network_shard ?? 'default' };
    });
    await app.desk.bus?.emit(`host:${id}`, { type: 'device-deleted' });
    await notifyLeasesRevoked(app.desk.bus, leases.filter(lease => lease.device_id !== id), request.log);
    for (const lease of leases.filter(item => item.device_id === id)) {
      await app.desk.bus?.emit(`lease:${lease.id}`, { type: 'revoked' });
    }
    await app.desk.publishPolicy(shard);
    if (app.desk.network) await removeNetworkNodes(app, shard, nodeTag('host', id));
    return { ok: true };
  });

  app.post('/v1/admin/devices/:id/connection-password', {
    schema: { tags, summary: 'Disabled: connection passwords are local to the host client', params: idParams },
  }, async request => {
    await adminContext(app, request, 'manage');
    throw issue(403, 'CONNECTION_PASSWORD_LOCAL_ONLY', '连接密码仅允许在被控设备本机客户端本地设置，管理后台禁止生成或获取连接密码');
  });

  app.get('/v1/admin/sessions', { schema: { tags, summary: 'Session history (newest first)', querystring: sessionQuery } },
    async request => {
      const { orgId } = await adminContext(app, request);
      const limit = pageLimit(request.query);
      const [beforeAt, beforeID] = request.query.before?.split('_') ?? [String(Number.MAX_SAFE_INTEGER), ''];
      const sessions = await all(db, `
        SELECT id, device_id AS "deviceID", device_name AS "deviceName", controller_id AS "controllerID",
               controller_name AS "controllerName", method, source_ip AS "sourceIP", started_at AS "startedAt",
               ended_at AS "endedAt", end_reason AS "endReason",
               device_org_id <> controller_org_id AS external
        FROM sessions_history WHERE (device_org_id = $1 OR controller_org_id = $1) AND (started_at, id) < ($2, $3)
        ORDER BY started_at DESC, id DESC LIMIT $4
      `, [orgId, Number(beforeAt), beforeID || '\uffff', limit]);
      const last = sessions.at(-1);
      return { sessions, next: sessions.length === limit ? `${last.startedAt}_${last.id}` : null };
    });

  app.get('/v1/admin/audit', { schema: { tags, summary: 'Audit events (newest first)', querystring: auditQuery } },
    async request => {
      const { orgId } = await adminContext(app, request);
      const limit = pageLimit(request.query);
      const events = await all(db, `
        SELECT id, actor_type AS "actorType", actor_id AS "actorID", action, target_type AS "targetType",
               target_id AS "targetID", source_ip AS "sourceIP", detail, at
        FROM audit_events WHERE org_id = $1 AND id < $2 ORDER BY id DESC LIMIT $3
      `, [orgId, request.query.before ?? Number.MAX_SAFE_INTEGER, limit]);
      return { events, next: events.length === limit ? String(events.at(-1).id) : null };
    });
}

async function removeNetworkNodes(app, shardId, tag) {
  try {
    await app.desk.network.forShard(shardId).removeNodes?.(tag);
  } catch (error) {
    // The database change already succeeded; a stale node without grants cannot reach anything.
    app.log.warn({ err: error, shard: shardId, tag }, 'failed to remove network node');
  }
}

async function reviewDeviceRequest(app, request, context, code, action) {
  const { db, now } = app.desk;
  const timestamp = now();
  return transaction(db, async client => {
    const pending = await one(client, 'SELECT id, name, credential FROM device_requests WHERE code = $1 AND expires > $2 FOR UPDATE',
      [code, timestamp]);
    if (!pending) throw issue(404, 'REQUEST_NOT_FOUND', '申请不存在或已过期');
    const existing = await one(client, 'SELECT id, credential, org_id FROM devices WHERE id = $1 OR credential = $2',
      [pending.id, pending.credential]);
    if (existing && (existing.id !== pending.id || existing.credential !== pending.credential ||
        existing.org_id !== context.orgId)) {
      throw issue(409, 'DEVICE_IDENTITY_CONFLICT', '设备 ID 或凭据已绑定其他设备');
    }
    if (action === 'inspect') return { id: pending.id, name: pending.name, approved: Boolean(existing) };
    if (!existing) {
      await insertDevice(client, { ...pending, orgId: context.orgId }, timestamp);
      await audit(client, timestamp, { ...adminActor(context, request), action: 'device.approve',
        targetType: 'device', targetId: pending.id, detail: { name: pending.name } });
    }
    return { id: pending.id, name: pending.name };
  });
}

async function reviewControllerRequest(app, request, context, code, action) {
  const { db, now } = app.desk;
  return transaction(db, async client => {
    const pending = await one(client, `
      SELECT r.credential, r.name, r.controller_id, c.org_id FROM controller_requests r
      LEFT JOIN controllers c ON c.id = r.controller_id WHERE r.code = $1 AND r.expires > $2 FOR UPDATE OF r
    `, [code, now()]);
    if (!pending) throw issue(404, 'REQUEST_NOT_FOUND', '申请不存在或已过期');
    if (pending.controller_id && pending.org_id !== context.orgId) throw issue(404, 'REQUEST_NOT_FOUND', '申请不存在或已过期');
    if (action === 'inspect') return { name: pending.name, approved: Boolean(pending.controller_id) };
    if (pending.controller_id) return { id: pending.controller_id, name: pending.name };
    const { userID = null } = request.body;
    if (userID && !await one(client, 'SELECT 1 FROM users WHERE id = $1 AND org_id = $2', [userID, context.orgId])) {
      throw issue(400, 'INVALID_REQUEST', '用户不存在');
    }
    const id = randomUUID();
    await client.query(`
      INSERT INTO controllers (id, org_id, user_id, name, credential, created_at) VALUES ($1, $2, $3, $4, $5, $6)
    `, [id, context.orgId, userID, pending.name, pending.credential, now()]);
    await client.query('UPDATE controller_requests SET controller_id = $1 WHERE code = $2', [id, code]);
    await audit(client, now(), { ...adminActor(context, request), action: 'controller.approve',
      targetType: 'controller', targetId: id, detail: { name: pending.name, userID } });
    return { id, name: pending.name };
  });
}
