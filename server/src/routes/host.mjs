import { bearer, controllerContext, hostContext } from '../auth.mjs';
import { audit } from '../audit.mjs';
import { one, transaction } from '../db.mjs';
import { Errors, issue } from '../errors.mjs';
import { deviceStatus, deviceStatusDetail, hostHealthReasons, networkTag } from '../services/devices.mjs';
import { decideHostSession, disconnectHostSession, endSessions, inactiveControls, notifyLeasesRevoked } from '../services/sessions.mjs';
import { durations, generatedPassword, hash, privateIPv4, uuidPattern, validSemver } from '../util.mjs';

const admissionLock = 'desk-admission:';
const sessionParams = { type: 'object', required: ['id'], properties: { id: { type: 'string', pattern: uuidPattern } } };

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
      const { id, networkShard } = await identify(request);
      const shard = requireNetwork().forShard(networkShard);
      return { server: shard.server, tag: await networkTag(db, role, id) };
    });

    app.post(path, { schema: { tags: ['network'], summary: `One-time network enrollment key for the ${role} role` } },
      async request => {
        const { id, networkShard } = await identify(request);
        const shard = requireNetwork().forShard(networkShard);
        const tag = await networkTag(db, role, id);
        const current = await one(db, 'SELECT server, key FROM network_admissions WHERE tag = $1 AND expires > $2', [tag, now()]);
        if (current) return current;
        // Publish (so the policy owns this tag) before taking a pooled connection for the transaction below: the
        // publisher needs a connection of its own, and doing it inside the transaction let a burst of enrollments
        // hold every pooled connection while each waited for one more, hanging the whole API.
        await app.desk.publishPolicy(networkShard);
        // Serialize per tag across instances so concurrent requests share one key.
        return transaction(db, async client => {
          await client.query('SELECT pg_advisory_xact_lock(hashtext($1))', [admissionLock + tag]);
          const existing = await one(client, 'SELECT server, key FROM network_admissions WHERE tag = $1 AND expires > $2',
            [tag, now()]);
          if (existing) return existing;
          if (await shard.hasTag(tag)) {
            throw issue(409, 'NETWORK_NODE_EXISTS', '该设备已绑定一个组网节点，请恢复原节点或由管理员移除旧节点');
          }
          const ticket = await shard.enroll(tag);
          await client.query(`
            INSERT INTO network_admissions (tag, server, key, expires) VALUES ($1, $2, $3, $4)
            ON CONFLICT (tag) DO UPDATE SET server = excluded.server, key = excluded.key, expires = excluded.expires
          `, [tag, ticket.server, ticket.key, now() + durations.admission]);
          return { server: ticket.server, key: ticket.key };
        });
      });
  }

  app.post('/v1/network/controller/bind-host', {
    config: { invalidMessage: '需要提供本机被控设备凭据' },
    schema: {
      tags: ['network'],
      summary: 'Share an enrolled host tailscaled node with a personal controller on the same machine',
      body: {
        type: 'object', required: ['deviceCredential'], additionalProperties: false,
        properties: { deviceCredential: { type: 'string', pattern: '^[A-Za-z0-9_-]{32,128}$' } },
      },
    },
  }, async request => {
    const controller = await controllerContext(app, request);
    const device = await one(db, `
      SELECT d.id, o.network_shard AS "networkShard" FROM devices d JOIN organizations o ON o.id = d.org_id
      WHERE d.credential = $1 AND NOT d.disabled AND NOT o.disabled
    `, [hash(request.body.deviceCredential)]);
    if (!device) throw issue(403, 'DEVICE_UNAUTHORIZED', '本机设备凭据无效或已暂停');
    if (device.networkShard !== controller.networkShard) {
      throw issue(409, 'CROSS_SHARD_BIND_UNSUPPORTED', '本机设备与当前控制端不在同一组网分片，无法共用节点');
    }
    await db.query('UPDATE controllers SET host_device_id = $1 WHERE id = $2', [device.id, controller.id]);
    await app.desk.publishPolicy(controller.networkShard);
    return {
      hostDeviceID: device.id,
      server: app.desk.network?.forShard(controller.networkShard).server ?? null,
      tag: await networkTag(db, 'controller', controller.id),
    };
  });

  app.get('/v1/local-device', { schema: { tags: ['host'], summary: 'Own device code, health and session status, including activeSession.controllerAddress (verified mesh IP or null)' } },
    async request => {
      const host = await hostContext(app, request);
      return (await loadHostBundle(app, host, request)).localDevice;
    });

  app.post('/v1/host/sessions/:id/decision', {
    config: { invalidMessage: '请指定是否允许此次连接' },
    schema: {
      tags: ['host'], summary: 'Approve or reject a pending incoming remote-control session', params: sessionParams,
      body: { type: 'object', required: ['approve'], additionalProperties: false, properties: { approve: { type: 'boolean' } } },
    },
  }, async request => {
    const host = await hostContext(app, request);
    return decideHostSession(app, {
      deviceId: host.id, orgId: host.orgId, leaseId: request.params.id, approve: request.body.approve, ip: request.ip,
    });
  });

  app.delete('/v1/host/sessions/:id', {
    schema: { tags: ['host'], summary: 'Immediately disconnect an active or pending session on this host', params: sessionParams },
  }, async request => {
    const host = await hostContext(app, request);
    return disconnectHostSession(app, {
      deviceId: host.id, orgId: host.orgId, leaseId: request.params.id, ip: request.ip,
    });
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

  app.post('/v1/connection-password', {
    config: { invalidMessage: '请提供本机客户端本地计算的连接密码哈希' },
    schema: {
      tags: ['host'],
      summary: 'Save a client-computed SHA-256 connection password hash (plaintext never leaves the host)',
      body: {
        type: 'object',
        required: ['passwordHash'],
        additionalProperties: false,
        properties: {
          passwordHash: { type: 'string', pattern: '^[0-9a-fA-F]{64}$' },
        },
      },
    },
  }, async request => {
    const host = await hostContext(app, request);
    return saveClientConnectionPassword(app, request, host.id, host.orgId,
      request.body.passwordHash.toLowerCase(),
      { actorType: 'device', actorId: host.id, orgId: host.orgId });
  });

  app.get('/v1/pairing', { schema: { tags: ['host'], summary: 'Pending pairing job for this device' } }, async request => {
    const { id } = await hostContext(app, request);
    const job = await one(db, `
      SELECT p.lease, p.pin, p.source, p.expires FROM pairing_jobs p JOIN leases l ON l.id = p.lease
      WHERE p.device_id = $1 AND p.expires > $2 AND l.state = 'active' AND l.expires > $2
        AND l.stream_path IS DISTINCT FROM 'relay'
    `, [id, now()]);
    return { job: job ?? null };
  });

  app.post('/v1/heartbeat', {
    config: { invalidMessage: '需要有效的串流探测结果和私网地址' },
    schema: {
      tags: ['host'], summary: 'Report readiness, client version and tailnet address',
      body: {
        type: 'object', required: ['ready'],
        properties: {
          rtc: { type: 'boolean' }, ready: { type: 'boolean' },
          address: { type: ['string', 'null'] },
          healthReason: { type: ['string', 'null'], enum: [...hostHealthReasons.keys(), null] },
          platform: { type: ['string', 'null'], enum: ['macos', 'windows', null] },
          clientVersion: { type: ['string', 'null'], maxLength: 40 },
          unattended: { type: 'boolean' },
          p2pFilePort: { type: ['integer', 'null'], enum: [47900, null] },
          media: {
            type: 'object',
            additionalProperties: false,
            properties: {
              encoders: { type: 'array', maxItems: 3, uniqueItems: true, items: { type: 'string', enum: ['h264', 'hevc', 'av1'] } },
              maxFps: { type: 'integer', minimum: 30, maximum: 240 },
            },
          },
          displays: {
            type: 'array',
            maxItems: 16,
            items: {
              type: 'object',
              required: ['index', 'name', 'width', 'height', 'primary'],
              additionalProperties: false,
              properties: {
                index: { type: 'integer', minimum: 0, maximum: 15 },
                name: { type: 'string', minLength: 1, maxLength: 80 },
                width: { type: 'integer', minimum: 1, maximum: 32768 },
                height: { type: 'integer', minimum: 1, maximum: 32768 },
                primary: { type: 'boolean' },
              },
            },
          },
        },
      },
    },
  }, async request => {
    const credential = bearer(request);
    if (!credential) throw issue(401, 'DEVICE_UNAUTHORIZED', '设备密钥无效');
    const { ready, address, healthReason, platform, unattended, displays, media, p2pFilePort } = request.body;
    if (app.desk.rtcLab && (!request.body.rtc || address || p2pFilePort)) {
      throw issue(409, 'RTC_REQUIRED', '测试环境仅接收 WebRTC 直连设备');
    }
    const rawVersion = request.body.clientVersion ?? request.headers['x-desk-client-version'] ?? null;
    const clientVersion = typeof rawVersion === 'string' && validSemver(rawVersion.trim()) ? rawVersion.trim() : null;
    if ((request.body.clientVersion != null && !validSemver(request.body.clientVersion)) ||
        (address != null && !privateIPv4(address)) || (healthReason != null && ready)) {
      throw issue(400, 'INVALID_REQUEST', '需要有效的串流探测结果和私网地址');
    }
    const headerPlatform = request.headers['x-desk-client-platform'];
    const resolvedPlatform = platform ?? (['macos', 'windows'].includes(headerPlatform) ? headerPlatform : null);
    const credentialHash = hash(credential);
    const result = await db.query(`
      UPDATE devices d SET last_seen = $1, ready = $2, rtc = $13, address = CASE WHEN $13 THEN '' ELSE COALESCE($3, d.address) END, health_reason = $4,
        platform = COALESCE($5, d.platform), client_version = COALESCE($6, d.client_version),
        unattended = COALESCE($7, d.unattended), displays = COALESCE($8::jsonb, d.displays),
        media = COALESCE($10::jsonb, d.media),
        p2p_file_port = CASE WHEN $11::boolean THEN $12::integer ELSE d.p2p_file_port END
      FROM organizations o WHERE o.id = d.org_id AND d.credential = $9 AND NOT d.disabled AND NOT o.disabled
    `, [
      now(),
      ready,
      address === undefined ? null : address ?? '',
      healthReason ?? null,
      resolvedPlatform,
      clientVersion,
      unattended ?? null,
      displays === undefined ? null : JSON.stringify(displays),
      credentialHash,
      media === undefined ? null : JSON.stringify(media),
      p2pFilePort !== undefined,
      p2pFilePort ?? null, request.body.rtc === true,
    ]);
    if (!result.rowCount) {
      if (await one(db, 'SELECT 1 FROM devices WHERE credential = $1', [credentialHash])) {
        throw issue(403, 'DEVICE_DISABLED', '设备已暂停');
      }
      throw issue(401, 'DEVICE_UNAUTHORIZED', '设备密钥无效');
    }
    return { ok: true };
  });
}

/** One database snapshot: a delayed SSE read must never pair one lease's PIN with another's address or token. */
export async function loadHostBundle(app, host, request) {
  const { db, now } = app.desk;
  const timestamp = now();
  const device = await one(db, `
    SELECT d.rtc, l.rtc AS "leaseRTC", d.access_code AS code, d.last_seen AS "lastSeen", d.address, d.ready, d.health_reason AS "healthReason",
           l.id, l.state, l.method, l.controller_name AS "controllerName", l.controller_org_id AS "controllerOrgId", l.controller_id AS "controllerID",
           l.controller_org_name AS "controllerOrgName", l.expires, l.started_at AS "startedAt",
           l.display_index AS "displayIndex", l.transfer_token AS "transferToken",
           l.source_address AS "controllerAddress",
           o.allow_file_transfer AS "allowFileTransfer", o.max_file_transfer_mb AS "maxFileTransferMb",
           p.pin AS "pairingPin", p.source AS "pairingSource", p.expires AS "pairingExpires"
    FROM devices d JOIN organizations o ON o.id = d.org_id
    LEFT JOIN leases l ON l.device_id = d.id AND l.expires > $2 AND l.stream_path IS DISTINCT FROM 'relay'
    LEFT JOIN pairing_jobs p ON l.state = 'active' AND p.lease = l.id AND p.device_id = d.id AND p.expires > $2
    WHERE d.id = $1 AND d.credential = $3 AND NOT d.disabled AND NOT o.disabled
  `, [host.id, timestamp, hash(bearer(request))]);
  if (!device) throw Errors.deviceUnauthorized();
  const lease = device.id ? device : null;
  const status = deviceStatus(device, timestamp);
  const summary = lease && {
    lease: lease.id,
    controllerName: lease.controllerName,
    controllerOrgName: lease.controllerOrgName,
    external: Boolean(lease.controllerOrgId && lease.controllerOrgId !== host.orgId),
    method: lease.method,
  };
  const localDevice = {
    code: device.code,
    statusDetail: deviceStatusDetail(device, status),
    healthReason: status === 'unavailable' ? device.healthReason : null,
    pendingSession: lease?.state === 'pending' ? { ...summary, expires: lease.expires } : null,
    activeSession: lease?.state === 'active'
      ? {
        ...(lease.leaseRTC ? { rtc: true, stun: app.desk.stunUrls, controllerID: lease.controllerID, rtcFileMB: lease.allowFileTransfer ? lease.maxFileTransferMb : 0 } : {}), controllerAddress: lease.controllerAddress, directOnly: true,
        ...summary, startedAt: lease.startedAt, expires: lease.expires,
        displayIndex: lease.displayIndex ?? 0, controls: inactiveControls,
        // Peer-to-peer file transfer: the controller presents this token to the host's mesh file port.
        transfer: !lease.leaseRTC && lease.transferToken && lease.allowFileTransfer
          ? { token: lease.transferToken, maxFileTransferMb: lease.maxFileTransferMb }
          : null,
      }
      : null,
  };
  const pairingJob = device.pairingPin
    ? { lease: device.id, pin: device.pairingPin, source: device.pairingSource, expires: device.pairingExpires }
    : null;
  return { localDevice, pairingJob };
}

/** Saves a device's client-side connection password verifier (double SHA-256) and revokes temporary sessions using the old one. */
export async function saveClientConnectionPassword(app, request, deviceID, orgId, clientPasswordHash, actor) {
  const { db, now, bus } = app.desk;
  const storedVerifier = hash(clientPasswordHash);
  const { revoked, shard } = await transaction(db, async client => {
    const org = await one(client, 'SELECT network_shard FROM organizations WHERE id = $1', [orgId]);
    const changed = await client.query('UPDATE devices SET connection_password = $1 WHERE id = $2 AND org_id = $3',
      [storedVerifier, deviceID, orgId]);
    if (!changed.rowCount) throw issue(404, 'DEVICE_NOT_FOUND', '设备不存在');
    const removed = (await client.query('DELETE FROM leases WHERE device_id = $1 AND temporary RETURNING id, device_id', [deviceID])).rows;
    await endSessions(client, now(), 'password-rotated');
    await audit(client, now(), { ...actor, ip: request.ip, action: 'device.connection-password.set',
      targetType: 'device', targetId: deviceID, detail: { revokedSessions: removed.length } });
    return { revoked: removed, shard: org?.network_shard ?? 'default' };
  });
  if (revoked.length) {
    await notifyLeasesRevoked(bus, revoked, request.log);
    try {
      await app.desk.publishPolicy(shard);
    } catch (error) {
      // The verifier and lease removal are committed. Returning a write failure
      // here causes desktop clients to retain a password that no longer works.
      request.log.warn({ err: error, shard }, 'password rotated, awaiting scheduled mesh policy refresh');
      return { ok: true, policySyncPending: true };
    }
  }
  return { ok: true };
}
