import { hostContext, controllerContext } from '../auth.mjs';
import { audit } from '../audit.mjs';
import { one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';
import { deviceStatus, deviceStatusDetail, hostHealthReasons, networkTag } from '../services/devices.mjs';
import { endSessions } from '../services/sessions.mjs';
import { durations, generatedPassword, hash, privateIPv4 } from '../util.mjs';
import { bearer } from '../auth.mjs';

const admissionLock = 'desk-admission:';

/** Routes called by the controlled machine (host agent), plus the shared network endpoints. */
export default async function hostRoutes(app) {
  const { db, now } = app.desk;

  app.get('/v1/network', { schema: { tags: ['network'], summary: 'Whether managed networking is enabled', security: [] } },
    async () => ({ managed: Boolean(app.desk.network) }));

  for (const role of ['controller', 'host']) {
    const path = `/v1/network/${role}`;
    const identify = request => (role === 'host' ? hostContext(app, request) : controllerContext(app, request));
    const requireNetwork = () => {
      if (!app.desk.network) throw issue(503, 'NETWORK_NOT_CONFIGURED', '管理服务尚未配置 Headscale');
      return app.desk.network;
    };

    app.get(path, { schema: { tags: ['network'], summary: `Network identity for the ${role} role` } }, async request => {
      const { id } = await identify(request);
      const network = requireNetwork();
      return { server: network.server, tag: await networkTag(db, role, id) };
    });

    app.post(path, { schema: { tags: ['network'], summary: `One-time network enrollment key for the ${role} role` } },
      async request => {
        const { id } = await identify(request);
        const network = requireNetwork();
        const tag = await networkTag(db, role, id);
        // Serialize per tag across instances so concurrent requests share one key.
        return transaction(db, async client => {
          await client.query('SELECT pg_advisory_xact_lock(hashtext($1))', [admissionLock + tag]);
          const existing = await one(client, 'SELECT server, key FROM network_admissions WHERE tag = $1 AND expires > $2',
            [tag, now()]);
          if (existing) return existing;
          await app.desk.publishPolicy();
          if ((await network.nodes()).some(node => node.tags?.includes(tag))) {
            throw issue(409, 'NETWORK_NODE_EXISTS', '该设备已绑定一个组网节点，请恢复原节点或由管理员移除旧节点');
          }
          const ticket = await network.enroll(tag);
          await client.query(`
            INSERT INTO network_admissions (tag, server, key, expires) VALUES ($1, $2, $3, $4)
            ON CONFLICT (tag) DO UPDATE SET server = excluded.server, key = excluded.key, expires = excluded.expires
          `, [tag, ticket.server, ticket.key, now() + durations.admission]);
          return { server: ticket.server, key: ticket.key };
        });
      });
  }

  app.get('/v1/local-device', { schema: { tags: ['host'], summary: 'Own device code and health' } }, async request => {
    const { id } = await hostContext(app, request);
    const device = await one(db, `
      SELECT access_code AS code, last_seen AS "lastSeen", address, ready, health_reason AS "healthReason"
      FROM devices WHERE id = $1
    `, [id]);
    const status = deviceStatus(device, now());
    return {
      code: device.code, statusDetail: deviceStatusDetail(device, status),
      healthReason: status === 'unavailable' ? device.healthReason : null,
    };
  });

  app.post('/v1/assistance-password', { schema: { tags: ['host'], summary: 'Create a one-time assistance password' } },
    async request => {
      const host = await hostContext(app, request);
      const password = generatedPassword();
      const expires = now() + durations.assistance;
      const device = await one(db, `
        UPDATE devices SET assistance_password = $1, assistance_expires = $2
        WHERE id = $3 AND NOT disabled RETURNING access_code AS code
      `, [hash(password), expires, host.id]);
      if (!device) throw issue(403, 'DEVICE_DISABLED', '设备已暂停');
      await audit(db, now(), { orgId: host.orgId, actorType: 'device', actorId: host.id, action: 'device.assistance.create',
        targetType: 'device', targetId: host.id, ip: request.ip, detail: { expires } });
      return { code: device.code, password, expires };
    });

  app.post('/v1/connection-password', { schema: { tags: ['host'], summary: 'Rotate the long-term connection password' } },
    async request => {
      const host = await hostContext(app, request);
      return rotateConnectionPassword(app, request, host.id, host.orgId,
        { actorType: 'device', actorId: host.id, orgId: host.orgId });
    });

  app.get('/v1/pairing', { schema: { tags: ['host'], summary: 'Pending pairing job for this device' } }, async request => {
    const { id } = await hostContext(app, request);
    const job = await one(db, `
      SELECT p.lease, p.pin, p.source, p.expires FROM pairing_jobs p JOIN leases l ON l.id = p.lease
      WHERE p.device_id = $1 AND p.expires > $2 AND l.expires > $2
    `, [id, now()]);
    return { job: job ?? null };
  });

  app.post('/v1/heartbeat', {
    config: { invalidMessage: '需要有效的串流探测结果和私网地址' },
    schema: {
      tags: ['host'], summary: 'Report readiness and tailnet address',
      body: {
        type: 'object', required: ['ready'],
        properties: {
          ready: { type: 'boolean' },
          address: { type: ['string', 'null'] },
          healthReason: { type: ['string', 'null'], enum: [...hostHealthReasons.keys(), null] },
        },
      },
    },
  }, async request => {
    const credential = bearer(request);
    if (!credential) throw issue(401, 'DEVICE_UNAUTHORIZED', '设备密钥无效');
    const { ready, address, healthReason } = request.body;
    if ((address != null && !privateIPv4(address)) || (healthReason != null && ready)) {
      throw issue(400, 'INVALID_REQUEST', '需要有效的串流探测结果和私网地址');
    }
    const credentialHash = hash(credential);
    const result = await db.query(`
      UPDATE devices d SET last_seen = $1, ready = $2, address = COALESCE($3, d.address), health_reason = $4
      FROM organizations o WHERE o.id = d.org_id AND d.credential = $5 AND NOT d.disabled AND NOT o.disabled
    `, [now(), ready, address === undefined ? null : address ?? '', healthReason ?? null, credentialHash]);
    if (!result.rowCount) {
      if (await one(db, 'SELECT 1 FROM devices WHERE credential = $1', [credentialHash])) {
        throw issue(403, 'DEVICE_DISABLED', '设备已暂停');
      }
      throw issue(401, 'DEVICE_UNAUTHORIZED', '设备密钥无效');
    }
    return { ok: true };
  });
}

/** Replaces a device's long-term connection password and revokes temporary sessions that used the old one. */
export async function rotateConnectionPassword(app, request, deviceID, orgId, actor) {
  const { db, now } = app.desk;
  const password = generatedPassword();
  const revoked = await transaction(db, async client => {
    const changed = await client.query('UPDATE devices SET connection_password = $1 WHERE id = $2 AND org_id = $3',
      [hash(password), deviceID, orgId]);
    if (!changed.rowCount) throw issue(404, 'DEVICE_NOT_FOUND', '设备不存在');
    const removed = (await client.query('DELETE FROM leases WHERE device_id = $1 AND temporary', [deviceID])).rowCount;
    await endSessions(client, now(), 'password-rotated');
    await audit(client, now(), { ...actor, ip: request.ip, action: 'device.connection-password.rotate',
      targetType: 'device', targetId: deviceID, detail: { revokedSessions: removed } });
    return removed;
  });
  if (revoked) await app.desk.publishPolicy();
  return { password };
}
