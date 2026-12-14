import { randomUUID } from 'node:crypto';
import { requireBearer } from '../auth.mjs';
import { audit } from '../audit.mjs';
import { one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';
import { insertDevice } from '../services/devices.mjs';
import { approvalCode, deviceIDPattern, durations, hash, privateIPv4, validName, validToken } from '../util.mjs';

/** Unauthenticated callers may create at most this many pending requests per source address. */
const pendingPerSource = 10;
const pendingTotal = 5_000;
const registrationLimit = { max: 30, timeWindow: '1 minute' };
const deploymentLimit = { max: 300, timeWindow: '1 minute' };

const nameProperty = { type: 'string', minLength: 1, maxLength: 100 };
const tokenProperty = { type: 'string', pattern: '^[A-Za-z0-9_-]{32,128}$' };
const deviceIDProperty = { type: 'string', pattern: deviceIDPattern.source };

async function uniqueApprovalCode(db, table) {
  for (;;) {
    const code = approvalCode();
    if (!await one(db, `SELECT 1 FROM ${table} WHERE code = $1`, [code])) return code;
  }
}

async function enforcePendingLimits(db, table, ip, timestamp, extraFilter = '') {
  const { total, fromSource } = await one(db, `
    SELECT COUNT(*)::int AS total, COUNT(*) FILTER (WHERE source_ip = $2)::int AS "fromSource"
    FROM ${table} WHERE expires > $1 ${extraFilter}
  `, [timestamp, ip]);
  if (fromSource >= pendingPerSource || total >= pendingTotal) {
    throw issue(429, 'TOO_MANY_PENDING', table === 'device_requests'
      ? '待处理的设备申请过多，请稍后再试' : '待处理的控制端申请过多，请稍后再试');
  }
}

/** Device and controller enrollment: approval requests, invitations and deployment tickets. */
export default async function registrationRoutes(app) {
  const { db, now } = app.desk;

  app.get('/v1/device-request', { schema: { tags: ['registration'], summary: 'Device registration request status' } },
    async request => {
      const credential = hash(requireBearer(request, '缺少设备凭据'));
      const device = await one(db, `
        SELECT d.id, d.disabled OR o.disabled AS disabled FROM devices d
        JOIN organizations o ON o.id = d.org_id WHERE d.credential = $1
      `, [credential]);
      if (device?.disabled) throw issue(403, 'DEVICE_DISABLED', '此设备已暂停');
      if (device) return { state: 'approved', id: device.id };
      const existing = await one(db, 'SELECT id, code, expires FROM device_requests WHERE credential = $1 AND expires > $2',
        [credential, now()]);
      return existing ? { state: 'pending', ...existing } : { state: 'expired' };
    });

  app.post('/v1/device-request', {
    config: { rateLimit: registrationLimit, invalidMessage: '请提供有效的设备 ID 和名称' },
    schema: {
      tags: ['registration'], summary: 'Request device registration (approved by an administrator)',
      body: { type: 'object', required: ['id', 'name'], properties: { id: deviceIDProperty, name: nameProperty } },
    },
  }, async request => {
    const credential = hash(requireBearer(request, '缺少设备凭据'));
    const { id, name } = request.body;
    if (!validName(name)) throw issue(400, 'INVALID_REQUEST', '请提供有效的设备 ID 和名称');
    const device = await one(db, 'SELECT id, disabled FROM devices WHERE credential = $1', [credential]);
    if (device?.disabled) throw issue(403, 'DEVICE_DISABLED', '此设备已暂停');
    if (device) {
      if (device.id !== id) throw issue(409, 'CREDENTIAL_CONFLICT', '设备凭据已绑定其他 ID');
      return { state: 'approved', id };
    }
    const timestamp = now();
    await db.query('DELETE FROM device_requests WHERE expires <= $1', [timestamp]);
    const existing = await one(db, 'SELECT id, code, expires FROM device_requests WHERE credential = $1', [credential]);
    if (existing) {
      if (existing.id !== id) throw issue(409, 'CREDENTIAL_CONFLICT', '设备凭据已有注册申请');
      return { state: 'pending', ...existing };
    }
    // A concurrent identical request may have inserted this id since the credential lookup above.
    const owner = await one(db, 'SELECT credential, code, expires FROM device_requests WHERE id = $1', [id]);
    if (owner?.credential === credential) return { state: 'pending', id, code: owner.code, expires: owner.expires };
    if (owner || await one(db, 'SELECT 1 FROM devices WHERE id = $1', [id])) {
      throw issue(409, 'DEVICE_ID_CONFLICT', '设备 ID 已被使用');
    }
    await enforcePendingLimits(db, 'device_requests', request.ip, timestamp);
    const code = await uniqueApprovalCode(db, 'device_requests');
    const expires = timestamp + durations.approval;
    // A client retrying (or racing itself) must get its pending request back, not a 500 from the primary key.
    const inserted = await db.query(`
      INSERT INTO device_requests (credential, code, id, name, source_ip, expires) VALUES ($1, $2, $3, $4, $5, $6)
      ON CONFLICT DO NOTHING
    `, [credential, code, id, name.trim(), request.ip, expires]);
    if (!inserted.rowCount) {
      const raced = await one(db, 'SELECT id, code, expires FROM device_requests WHERE credential = $1', [credential]);
      if (raced?.id === id) return { state: 'pending', ...raced };
      throw issue(409, 'DEVICE_ID_CONFLICT', '设备 ID 已被使用');
    }
    return { state: 'pending', code, expires, id };
  });

  app.get('/v1/controller-request', { schema: {
    tags: ['registration'], summary: 'Controller request status',
    description: 'An approved legacy dual-role installation includes the authenticated controller UUID in id. ' +
      'For recovery require approved and an exact match with the local device UUID. Other approvals omit id.',
  } },
    async request => {
      const credential = hash(requireBearer(request, '缺少控制端凭据'));
      // Only a legacy deployment created the controller and device with the same
      // UUID. A personal controller sharing a host network tag is not that identity.
      // deployment_devices predates devices.deployed, which defaults to false on upgrade.
      const controller = await one(db, `
        SELECT c.id, c.disabled OR o.disabled OR (c.user_id IS NOT NULL AND u.disabled IS DISTINCT FROM FALSE) AS disabled,
               d.id IS NOT NULL AS deployed, d.disabled AS "deviceDisabled"
        FROM controllers c JOIN organizations o ON o.id = c.org_id
        LEFT JOIN users u ON u.id = c.user_id AND u.org_id = c.org_id
        LEFT JOIN deployment_devices dd ON dd.device_id = c.id
        LEFT JOIN devices d ON d.id = dd.device_id AND d.org_id = c.org_id AND c.user_id IS NULL
          AND (c.host_device_id IS NULL OR c.host_device_id = c.id)
        WHERE c.credential = $1
      `, [credential]);
      if (controller) {
        if (controller.disabled) throw issue(403, 'CONTROLLER_DISABLED', '此控制端已暂停');
        if (controller.deviceDisabled) throw issue(403, 'DEVICE_DISABLED', '此设备已暂停');
        if (controller.deployed) return { state: 'approved', id: controller.id };
        return { state: 'approved' };
      }
      const existing = await one(db, 'SELECT expires, controller_id FROM controller_requests WHERE credential = $1', [credential]);
      if (!existing || existing.expires <= now()) throw issue(410, 'REQUEST_EXPIRED', '申请已过期，请重新创建');
      return { state: existing.controller_id ? 'approved' : 'pending' };
    });

  app.post('/v1/controller-request', {
    config: { rateLimit: registrationLimit, invalidMessage: '请输入有效的控制端名称' },
    schema: {
      tags: ['registration'], summary: 'Request controller registration',
      body: { type: 'object', required: ['name'], properties: { name: nameProperty } },
    },
  }, async request => {
    const credential = hash(requireBearer(request, '缺少控制端凭据'));
    const { name } = request.body;
    if (!validName(name)) throw issue(400, 'INVALID_REQUEST', '请输入有效的控制端名称');
    const timestamp = now();
    await db.query('DELETE FROM controller_requests WHERE expires <= $1', [timestamp]);
    const existing = await one(db, 'SELECT code, expires FROM controller_requests WHERE credential = $1', [credential]);
    if (existing) return existing;
    if (await one(db, 'SELECT 1 FROM controllers WHERE credential = $1', [credential])) {
      throw issue(409, 'CONTROLLER_EXISTS', '此控制端已创建');
    }
    await enforcePendingLimits(db, 'controller_requests', request.ip, timestamp, 'AND controller_id IS NULL');
    const code = await uniqueApprovalCode(db, 'controller_requests');
    const expires = timestamp + durations.approval;
    const inserted = await db.query(`
      INSERT INTO controller_requests (credential, code, name, source_ip, expires) VALUES ($1, $2, $3, $4, $5)
      ON CONFLICT (credential) DO NOTHING
    `, [credential, code, name.trim(), request.ip, expires]);
    if (!inserted.rowCount) {
      const raced = await one(db, 'SELECT code, expires FROM controller_requests WHERE credential = $1', [credential]);
      if (raced) return raced;
      throw issue(409, 'REQUEST_CONFLICT', '申请冲突，请重试');
    }
    return { code, expires };
  });

  app.post('/v1/enroll', {
    config: { rateLimit: registrationLimit, invalidMessage: '注册需要有效的邀请码、设备密钥和设备名称' },
    schema: {
      tags: ['registration'], summary: 'Register a device with a one-time invitation', security: [],
      body: {
        type: 'object', required: ['invitation', 'credential', 'name'],
        properties: {
          invitation: tokenProperty, credential: tokenProperty, name: nameProperty,
          address: { type: ['string', 'null'] }, id: deviceIDProperty,
        },
      },
    },
  }, async request => {
    const { invitation, credential, name, address, id: suppliedID } = request.body;
    if (!validName(name) || (address != null && !privateIPv4(address))) {
      throw issue(400, 'INVALID_REQUEST', '注册需要有效的邀请码、设备密钥和设备名称');
    }
    const credentialHash = hash(credential);
    const codeHash = hash(invitation);
    const timestamp = now();
    return transaction(db, async client => {
      // Tenant deletion takes the organization lock before cascading down to tickets.
      // Enrollment must follow the same order (insertDevice also locks the organization).
      await client.query(`
        SELECT o.id FROM organizations o JOIN invitations i ON i.org_id = o.id WHERE i.code = $1 FOR UPDATE OF o
      `, [codeHash]);
      const invite = await one(client, 'SELECT org_id, expires, device_id, redeemed FROM invitations WHERE code = $1 FOR UPDATE',
        [codeHash]);
      if (!invite) throw issue(403, 'INVITATION_INVALID', '邀请码无效或已过期');
      if (invite.redeemed) {
        const device = invite.device_id && await one(client, 'SELECT credential FROM devices WHERE id = $1', [invite.device_id]);
        if (device?.credential !== credentialHash) throw issue(403, 'INVITATION_USED', '邀请码已使用');
        return { id: invite.device_id };
      }
      if (invite.expires <= timestamp) throw issue(403, 'INVITATION_EXPIRED', '邀请码已过期');
      const existing = await one(client, 'SELECT id FROM devices WHERE credential = $1', [credentialHash]);
      if (existing) {
        if (existing.id !== suppliedID) throw issue(409, 'CREDENTIAL_CONFLICT', '该设备密钥已注册');
        return { id: existing.id };
      }
      const id = suppliedID ?? randomUUID();
      await insertDevice(client, { id, orgId: invite.org_id, name, address, credential: credentialHash }, timestamp);
      await client.query('UPDATE invitations SET device_id = $1, redeemed = TRUE WHERE code = $2', [id, codeHash]);
      await audit(client, timestamp, { orgId: invite.org_id, actorType: 'device', actorId: id, action: 'device.enroll',
        targetType: 'device', targetId: id, ip: request.ip, detail: { name: name.trim(), method: 'invitation' } });
      return { id };
    });
  });

  app.post('/v1/deploy', {
    config: { rateLimit: deploymentLimit, invalidMessage: '注册需要有效的安装票据和本机身份' },
    schema: {
      tags: ['registration'], summary: 'Register a machine with a deployment ticket (host-only by default)', security: [],
      body: {
        type: 'object', required: ['invitation', 'credential', 'id', 'name'],
        properties: {
          invitation: tokenProperty, credential: tokenProperty, controllerKey: tokenProperty,
          id: deviceIDProperty, name: nameProperty,
        },
      },
    },
  }, async request => {
    const { invitation, credential, controllerKey, id, name } = request.body;
    if ((controllerKey && credential === controllerKey) || !validName(name)) {
      throw issue(400, 'INVALID_REQUEST', '注册需要有效的安装票据和本机身份');
    }
    const deviceHash = hash(credential);
    const controllerHash = controllerKey ? hash(controllerKey) : null;
    const timestamp = now();
    const result = await transaction(db, async client => {
      await client.query('SELECT pg_advisory_xact_lock(hashtext($1))', [`desk-deploy:${id}`]);
      const device = await one(client, 'SELECT org_id, credential, disabled, deployed FROM devices WHERE id = $1', [id]);
      const controller = await one(client, 'SELECT credential FROM controllers WHERE id = $1', [id]);
      if (device && (device.credential !== deviceHash || device.disabled)) {
        throw issue(403, 'DEVICE_IDENTITY_INVALID', '设备身份无效或已暂停');
      }
      if (controller) {
        if (!controllerHash || controller.credential !== controllerHash ||
            !await one(client, 'SELECT 1 FROM deployment_devices WHERE device_id = $1', [id])) {
          throw issue(409, 'CONTROLLER_IDENTITY_CONFLICT', '设备已有其他控制端身份');
        }
        return { id, hostOnly: false, granted: false };
      }
      // Match tenant deletion's lock order before spending a deployment ticket. Recheck
      // ticket validity in UPDATE after waiting; a concurrent delete may have won.
      await client.query(`
        SELECT o.id FROM organizations o JOIN deployments t ON t.org_id = o.id
        WHERE t.code = $1 FOR UPDATE OF o
      `, [hash(invitation)]);
      if (device?.deployed) {
        // Still allow an owner-bound personal ticket in the same org to grant this person access to the existing host.
        const bindTicket = await one(client, `
          UPDATE deployments SET remaining = remaining - 1
          WHERE code = $1 AND expires > $2 AND remaining > 0 AND org_id = $3 AND owner_user_id IS NOT NULL
          RETURNING org_id, owner_user_id
        `, [hash(invitation), timestamp, device.org_id]);
        if (bindTicket?.owner_user_id) {
          await client.query(`
            INSERT INTO grants (id, org_id, subject_type, subject_id, target_type, target_id, created_at)
            VALUES ($1, $2, 'user', $3, 'device', $4, $5)
            ON CONFLICT (subject_type, subject_id, target_type, target_id) DO NOTHING
          `, [randomUUID(), bindTicket.org_id, bindTicket.owner_user_id, id, timestamp]);
          return { id, hostOnly: true, granted: true };
        }
        const otherOrgTicket = await one(client, `
          SELECT org_id FROM deployments
          WHERE code = $1 AND expires > $2 AND remaining > 0 AND owner_user_id IS NOT NULL
        `, [hash(invitation), timestamp]);
        if (otherOrgTicket && otherOrgTicket.org_id !== device.org_id) {
          throw issue(409, 'DEVICE_ORG_MISMATCH', '此设备此前绑定在其他账号空间');
        }
        return { id, hostOnly: true, granted: false };
      }
      const ticket = await one(client, `
        UPDATE deployments SET remaining = remaining - 1
        WHERE code = $1 AND expires > $2 AND remaining > 0 RETURNING org_id, host_only, owner_user_id
      `, [hash(invitation), timestamp]);
      if (!ticket) throw issue(403, 'DEPLOYMENT_INVALID', '安装票据无效、已过期或已达到安装数量');
      if (device && device.org_id !== ticket.org_id) {
        throw issue(403, 'DEVICE_IDENTITY_INVALID', '设备已登记到其他组织');
      }
      if (!ticket.host_only && !controllerHash) {
        throw issue(400, 'INVALID_REQUEST', '此双向安装票据需要提供控制端凭据');
      }
      if (!device) await insertDevice(client, { id, orgId: ticket.org_id, name, credential: deviceHash }, timestamp);
      await client.query('UPDATE devices SET deployed = TRUE WHERE id = $1', [id]);
      if (!ticket.host_only) {
        await client.query('INSERT INTO controllers (id, org_id, name, credential, created_at) VALUES ($1, $2, $3, $4, $5)',
          [id, ticket.org_id, name.trim(), controllerHash, timestamp]);
        await client.query('INSERT INTO deployment_devices (device_id) VALUES ($1)', [id]);
      }
      let granted = false;
      if (ticket.owner_user_id) {
        await client.query(`
          INSERT INTO grants (id, org_id, subject_type, subject_id, target_type, target_id, created_at)
          VALUES ($1, $2, 'user', $3, 'device', $4, $5)
          ON CONFLICT (subject_type, subject_id, target_type, target_id) DO NOTHING
        `, [randomUUID(), ticket.org_id, ticket.owner_user_id, id, timestamp]);
        granted = true;
      }
      await audit(client, timestamp, { orgId: ticket.org_id, actorType: 'device', actorId: id, action: 'device.deploy',
        targetType: 'device', targetId: id, ip: request.ip, detail: { name: name.trim(), hostOnly: ticket.host_only, ownerBound: granted } });
      return { id, hostOnly: ticket.host_only, granted };
    });
    if (result.granted) await app.desk.publishPolicy();
    return { id: result.id, hostOnly: result.hostOnly };
  });

  app.post('/v1/controller-enroll', {
    config: { rateLimit: registrationLimit, invalidMessage: '缺少控制端凭据或注册票据' },
    schema: {
      tags: ['registration'], summary: 'Redeem a controller invitation',
      body: { type: 'object', required: ['invitation'], properties: { invitation: tokenProperty } },
    },
  }, async request => {
    const key = requireBearer(request, '缺少控制端凭据或注册票据');
    const { invitation } = request.body;
    if (!validToken(invitation)) throw issue(400, 'INVALID_REQUEST', '缺少控制端凭据或注册票据');
    const credential = hash(key);
    const digest = hash(invitation);
    return transaction(db, async client => {
      await client.query(`
        SELECT o.id FROM organizations o JOIN controllers c ON c.org_id = o.id
        JOIN controller_invitations i ON i.controller_id = c.id WHERE i.code = $1 FOR UPDATE OF o
      `, [digest]);
      const item = await one(client, `
        SELECT i.controller_id AS id, i.expires, i.redeemed_by AS redeemed, c.disabled, c.org_id
        FROM controller_invitations i JOIN controllers c ON c.id = i.controller_id WHERE i.code = $1 FOR UPDATE OF i
      `, [digest]);
      if (!item || item.disabled || (item.redeemed ? item.redeemed !== credential : item.expires <= now())) {
        throw issue(403, 'INVITATION_INVALID', '控制端票据不可用');
      }
      if (item.redeemed) return { id: item.id };
      if (await one(client, 'SELECT 1 FROM controllers WHERE credential = $1', [credential])) {
        throw issue(409, 'CONTROLLER_EXISTS', '该控制端已注册');
      }
      await client.query('UPDATE controllers SET credential = $1 WHERE id = $2', [credential, item.id]);
      await client.query('UPDATE controller_invitations SET redeemed_by = $1 WHERE code = $2', [credential, digest]);
      await audit(client, now(), { orgId: item.org_id, actorType: 'controller', actorId: item.id, action: 'controller.enroll',
        targetType: 'controller', targetId: item.id, ip: request.ip });
      return { id: item.id };
    });
  });
}
