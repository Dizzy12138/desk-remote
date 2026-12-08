import { createHash, randomBytes, randomInt, randomUUID, timingSafeEqual } from 'node:crypto';
import { createServer } from 'node:http';
import { createServer as createSecureServer } from 'node:https';
import { mkdirSync, readFileSync } from 'node:fs';
import { dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { DatabaseSync } from 'node:sqlite';
import { headscaleFromEnvironment, nodeTag } from './network.mjs';

const token = () => randomBytes(32).toString('base64url');
const hash = value => createHash('sha256').update(value).digest('hex');
const tokenPattern = /^[A-Za-z0-9_-]{32,128}$/;
const heartbeatTimeout = 90_000;
const leaseDuration = 45_000;
const approvalDuration = 10 * 60_000;
const assistanceDuration = 10 * 60_000;
const hostHealthMessages = new Map([
  ['network', '等待组网'],
  ['capture-permission', '被控 Mac 缺少录屏权限'],
  ['capture', '被控设备无法采集画面或初始化编码器'],
  ['starting', '正在启动串流服务'],
  ['stream', '被控端串流服务未就绪'],
  ['receive-disabled', '被控端已关闭接收连接'],
]);
const deviceIDPattern = /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/;
const issue = (status, message) => Object.assign(new Error(message), { status });
const publicAdminFiles = new Map([
  ['/admin', ['admin.html', 'text/html; charset=utf-8']],
  ['/admin/', ['admin.html', 'text/html; charset=utf-8']],
  ['/admin/app.js', ['admin.js', 'text/javascript; charset=utf-8']],
  ['/admin/style.css', ['admin.css', 'text/css; charset=utf-8']],
  ['/admin/desk-remote-mark.png', ['../../assets/desk-remote-mark.png', 'image/png']],
]);

function validToken(value) {
  return typeof value === 'string' && tokenPattern.test(value);
}

function privateIPv4(value) {
  if (typeof value !== 'string' || !/^(0|[1-9]\d{0,2})(\.(0|[1-9]\d{0,2})){3}$/.test(value)) return false;
  const octets = value.split('.').map(Number);
  if (octets.some(number => number > 255)) return false;
  const [a, b] = octets;
  return a === 10 || (a === 100 && b >= 64 && b <= 127) ||
    (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168);
}

async function jsonBody(request) {
  let size = 0;
  const chunks = [];
  for await (const chunk of request) {
    size += chunk.length;
    if (size > 65_536) throw issue(413, '请求内容过大');
    chunks.push(chunk);
  }
  try {
    const result = JSON.parse(Buffer.concat(chunks).toString('utf8'));
    if (!result || Array.isArray(result) || typeof result !== 'object') throw new Error();
    return result;
  } catch {
    throw issue(400, '需要有效的 JSON 对象');
  }
}

export function createDeskServer({ databasePath, adminKey, network = null, now = Date.now }) {
  if (!validToken(adminKey)) {
    throw new Error('设置 DESK_ADMIN_KEY（至少 32 个 URL 安全字符）');
  }
  const adminHash = Buffer.from(hash(adminKey), 'hex');
  if (databasePath !== ':memory:') mkdirSync(dirname(databasePath), { recursive: true, mode: 0o700 });
  const db = new DatabaseSync(databasePath);
  db.exec(`
    PRAGMA foreign_keys = ON;
    PRAGMA journal_mode = WAL;
    CREATE TABLE IF NOT EXISTS devices (
      id TEXT PRIMARY KEY, name TEXT NOT NULL, address TEXT NOT NULL, credential TEXT UNIQUE NOT NULL,
      last_seen INTEGER, ready INTEGER NOT NULL DEFAULT 0, registered_at INTEGER,
      disabled INTEGER NOT NULL DEFAULT 0
    );
    CREATE TABLE IF NOT EXISTS invitations (
      code TEXT PRIMARY KEY, expires INTEGER NOT NULL, device_id TEXT REFERENCES devices(id)
    );
    CREATE TABLE IF NOT EXISTS device_requests (
      credential TEXT PRIMARY KEY, code TEXT UNIQUE NOT NULL, id TEXT UNIQUE NOT NULL, name TEXT NOT NULL,
      expires INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS controllers (
      id TEXT PRIMARY KEY, name TEXT NOT NULL, credential TEXT UNIQUE NOT NULL, disabled INTEGER NOT NULL DEFAULT 0
    );
    CREATE TABLE IF NOT EXISTS controller_requests (
      credential TEXT PRIMARY KEY, code TEXT UNIQUE NOT NULL, name TEXT NOT NULL, expires INTEGER NOT NULL,
      controller_id TEXT REFERENCES controllers(id)
    );
    CREATE TABLE IF NOT EXISTS controller_invitations (
      code TEXT PRIMARY KEY, controller_id TEXT NOT NULL REFERENCES controllers(id), expires INTEGER NOT NULL,
      redeemed_by TEXT
    );
    CREATE TABLE IF NOT EXISTS deployments (
      code TEXT PRIMARY KEY, expires INTEGER NOT NULL, remaining INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS deployment_devices (
      device_id TEXT PRIMARY KEY REFERENCES devices(id)
    );
    CREATE TABLE IF NOT EXISTS assignments (
      controller_id TEXT REFERENCES controllers(id), device_id TEXT REFERENCES devices(id),
      PRIMARY KEY (controller_id, device_id)
    );
    CREATE TABLE IF NOT EXISTS leases (
      device_id TEXT PRIMARY KEY REFERENCES devices(id), id TEXT UNIQUE NOT NULL, expires INTEGER NOT NULL,
      controller_id TEXT REFERENCES controllers(id)
    );
  `);
  const columns = new Set(db.prepare('PRAGMA table_info(devices)').all().map(column => column.name));
  if (!columns.has('registered_at')) db.exec('ALTER TABLE devices ADD COLUMN registered_at INTEGER');
  if (!columns.has('disabled')) db.exec('ALTER TABLE devices ADD COLUMN disabled INTEGER NOT NULL DEFAULT 0');
  if (!db.prepare('PRAGMA table_info(leases)').all().some(column => column.name === 'controller_id')) {
    db.exec('ALTER TABLE leases ADD COLUMN controller_id TEXT REFERENCES controllers(id)');
  }
  db.exec('BEGIN IMMEDIATE');
  try {
    const deviceColumns = new Set(db.prepare('PRAGMA table_info(devices)').all().map(column => column.name));
    if (!deviceColumns.has('access_code')) db.exec('ALTER TABLE devices ADD COLUMN access_code TEXT');
    if (!deviceColumns.has('connection_password')) db.exec('ALTER TABLE devices ADD COLUMN connection_password TEXT');
    if (!deviceColumns.has('assistance_password')) db.exec('ALTER TABLE devices ADD COLUMN assistance_password TEXT');
    if (!deviceColumns.has('assistance_expires')) db.exec('ALTER TABLE devices ADD COLUMN assistance_expires INTEGER');
    if (!deviceColumns.has('health_reason')) db.exec('ALTER TABLE devices ADD COLUMN health_reason TEXT');
    if (!db.prepare('PRAGMA table_info(leases)').all().some(column => column.name === 'temporary')) {
      db.exec('ALTER TABLE leases ADD COLUMN temporary INTEGER NOT NULL DEFAULT 0');
    }
    db.exec('CREATE UNIQUE INDEX IF NOT EXISTS device_access_codes ON devices(access_code)');
    const update = db.prepare('UPDATE devices SET access_code = ? WHERE id = ?');
    for (const { id } of db.prepare('SELECT id FROM devices WHERE access_code IS NULL').all()) update.run(newAccessCode(), id);
    db.exec('COMMIT');
  } catch (error) { db.exec('ROLLBACK'); throw error; }

  const attempts = new Map();
  const pairing = new Map();
  const admissions = new Map();
  let policyQueue = Promise.resolve();

  function networkTag(role, id) {
    if (role === 'controller' && db.prepare('SELECT 1 FROM deployment_devices WHERE device_id = ?').get(id)) {
      return nodeTag('host', id);
    }
    return nodeTag(role, id);
  }

  function publishPolicy() {
    if (!network) return Promise.resolve();
    policyQueue = policyQueue.catch(() => {}).then(async () => {
      const controllers = db.prepare('SELECT id FROM controllers').all().map(({ id }) => networkTag('controller', id));
      const hosts = db.prepare('SELECT id FROM devices').all().map(({ id }) => nodeTag('host', id));
      const assignments = db.prepare(`
        SELECT c.id AS controller, d.id AS device FROM assignments a
        JOIN controllers c ON c.id = a.controller_id JOIN devices d ON d.id = a.device_id
        WHERE c.disabled = 0 AND d.disabled = 0 AND c.id <> d.id
        UNION
        SELECT l.controller_id, l.device_id FROM leases l
        JOIN controllers c ON c.id = l.controller_id JOIN devices d ON d.id = l.device_id
        WHERE l.temporary = 1 AND l.expires > ? AND c.disabled = 0 AND d.disabled = 0
      `).all(now());
      try { await network.publish([...new Set([...controllers, ...hosts])], assignments, id => networkTag('controller', id)); }
      catch (error) { console.error(error.message); throw issue(503, '无法同步 Headscale 网络权限'); }
    });
    return policyQueue;
  }

  function hostID(request) {
    const key = bearer(request);
    const device = key && db.prepare('SELECT id FROM devices WHERE credential = ? AND disabled = 0').get(hash(key));
    if (!device) throw issue(401, '设备凭据无效或已暂停');
    return device.id;
  }

  function bearer(request) {
    return request.headers.authorization?.match(/^Bearer ([A-Za-z0-9_-]{32,128})$/)?.[1];
  }

  function authorized(request, expected) {
    const supplied = bearer(request);
    return supplied && timingSafeEqual(Buffer.from(hash(supplied), 'hex'), expected);
  }

  function requireKey(request, expected) {
    if (!authorized(request, expected)) throw issue(401, '访问密钥无效');
  }

  function controllerID(request) {
    const credential = bearer(request);
    const controller = credential && db.prepare('SELECT id FROM controllers WHERE credential = ? AND disabled = 0')
      .get(hash(credential));
    if (!controller) throw issue(401, '控制端密钥无效或已暂停');
    return controller.id;
  }

  function validName(name) {
    return typeof name === 'string' && Boolean(name.trim()) && name.length <= 100;
  }

  function approvalCode(table) {
    const exists = db.prepare(`SELECT 1 FROM ${table} WHERE code = ?`);
    let code;
    do {
      code = randomBytes(4).toString('hex').toUpperCase();
    } while (exists.get(code));
    return code;
  }

  function newAccessCode() {
    const exists = db.prepare('SELECT 1 FROM devices WHERE access_code = ?');
    let code;
    do { code = String(randomInt(100_000_000, 1_000_000_000)); }
    while (exists.get(code));
    return code;
  }

  function insertDevice({ id, name, address, credential }, timestamp) {
    db.prepare('INSERT INTO devices (id, name, address, credential, registered_at, access_code) VALUES (?, ?, ?, ?, ?, ?)')
      .run(id, name.trim(), address ?? '', credential, timestamp, newAccessCode());
  }

  function register({ invitation, credential, name, address, id: suppliedID }, timestamp) {
    if (!validToken(invitation) || !validToken(credential) || !validName(name) ||
        (suppliedID !== undefined && (typeof suppliedID !== 'string' || !deviceIDPattern.test(suppliedID))) ||
        (address != null && !privateIPv4(address))) {
      throw issue(400, '注册需要有效的邀请码、设备密钥和设备名称');
    }
    const credentialHash = hash(credential);
    const codeHash = hash(invitation);
    db.exec('BEGIN IMMEDIATE');
    try {
      const invite = db.prepare('SELECT expires, device_id FROM invitations WHERE code = ?').get(codeHash);
      if (!invite) throw issue(403, '邀请码无效或已过期');
      if (invite.device_id) {
        const device = db.prepare('SELECT credential FROM devices WHERE id = ?').get(invite.device_id);
        if (device.credential !== credentialHash) throw issue(403, '邀请码已使用');
        db.exec('COMMIT');
        return { id: invite.device_id };
      }
      if (invite.expires <= timestamp) throw issue(403, '邀请码已过期');
      const existing = db.prepare('SELECT id FROM devices WHERE credential = ?').get(credentialHash);
      if (existing) {
        if (existing.id !== suppliedID) throw issue(409, '该设备密钥已注册');
        db.exec('COMMIT');
        return { id: existing.id };
      }
      const id = suppliedID ?? randomUUID();
      if (db.prepare('SELECT 1 FROM devices WHERE id = ?').get(id)) throw issue(409, '设备 ID 已被使用');
      insertDevice({ id, name, address, credential: credentialHash }, timestamp);
      db.prepare('UPDATE invitations SET device_id = ? WHERE code = ?').run(id, codeHash);
      db.exec('COMMIT');
      return { id };
    } catch (error) {
      db.exec('ROLLBACK');
      throw error;
    }
  }

  function deviceStatus({ lastSeen, ready, address }, timestamp) {
    if (lastSeen === null || timestamp - lastSeen >= heartbeatTimeout) return 'offline';
    return address && ready ? 'ready' : 'unavailable';
  }

  function deviceStatusDetail({ lastSeen, address, healthReason }, status) {
    if (lastSeen === null) return '已登记，等待首次状态上报';
    if (status === 'offline') return '设备离线';
    if (status === 'ready') return '可接收连接';
    return hostHealthMessages.get(healthReason) ?? (address ? '被控端串流服务未就绪' : '等待组网');
  }

  async function startSession(controller, device, temporary = false, assistance = false) {
    const timestamp = now();
    const status = deviceStatus(device, timestamp);
    if (status !== 'ready') {
      throw issue(409, deviceStatusDetail(device, status));
    }
    let source = null;
    if (network) {
      const nodes = await network.nodes();
      const address = network.address(nodes, nodeTag('host', device.id));
      source = network.address(nodes, networkTag('controller', controller));
      if (!address || address !== device.address || !source) throw issue(409, '控制端或被控 Mac 尚未接入私网');
      const current = db.prepare(`
        SELECT disabled, connection_password, assistance_password, assistance_expires FROM devices WHERE id = ?
      `).get(device.id);
      const currentPassword = assistance ? current?.assistance_password : current?.connection_password;
      if (current?.disabled !== 0 || (temporary && currentPassword !== device.password) ||
          (assistance && current.assistance_expires <= now()) ||
          !db.prepare('SELECT 1 FROM controllers WHERE id = ? AND disabled = 0').get(controller) ||
          (!temporary && !db.prepare('SELECT 1 FROM assignments WHERE controller_id = ? AND device_id = ?').get(controller, device.id))) {
        throw issue(403, '该设备的访问权限已撤销');
      }
    }
    const lease = randomUUID();
    const issuedAt = now();
    const expires = issuedAt + leaseDuration;
    const result = db.prepare(`
      INSERT INTO leases (device_id, id, expires, controller_id, temporary) VALUES (?, ?, ?, ?, ?)
      ON CONFLICT(device_id) DO UPDATE SET id = excluded.id, expires = excluded.expires,
        controller_id = excluded.controller_id, temporary = excluded.temporary
      WHERE leases.expires <= ?
    `).run(device.id, lease, expires, controller, Number(temporary), issuedAt);
    if (!result.changes) throw issue(409, '设备正在被控制');
    if (!source) return { lease, address: device.address };
    try {
      await publishPolicy();
      if (!db.prepare('SELECT 1 FROM leases WHERE id = ? AND expires > ?').get(lease, now())) {
        throw issue(403, '该设备的访问权限已撤销');
      }
      if (assistance) {
        const consumed = db.prepare(`
          UPDATE devices SET assistance_password = NULL, assistance_expires = NULL
          WHERE id = ? AND disabled = 0 AND assistance_password = ? AND assistance_expires > ?
        `).run(device.id, device.password, now()).changes;
        if (!consumed) {
          db.prepare('DELETE FROM leases WHERE id = ?').run(lease);
          await publishPolicy();
          throw issue(403, '临时协助密码已失效');
        }
      }
    } catch (error) {
      db.prepare('DELETE FROM leases WHERE id = ?').run(lease);
      throw error;
    }
    for (const [id, job] of pairing) if (job.expires <= issuedAt) pairing.delete(id);
    const pin = String(randomInt(0, 10_000)).padStart(4, '0');
    pairing.set(device.id, { lease, pin, source, expires });
    return { lease, address: device.address, pin, deviceID: device.id };
  }

  async function route(request) {
    const path = request.url;
    const method = request.method;
    if (path === '/healthz' && method === 'GET') return { ok: true };
    if (path === '/v1/network' && method === 'GET') return { managed: Boolean(network) };
    if ((path === '/v1/network/controller' || path === '/v1/network/host') && (method === 'GET' || method === 'POST')) {
      const role = path.endsWith('/host') ? 'host' : 'controller';
      const id = role === 'host' ? hostID(request) : controllerID(request);
      if (!network) throw issue(503, '管理服务尚未配置 Headscale');
      const tag = networkTag(role, id);
      if (method === 'GET') return { server: network.server, tag };
      for (const [name, value] of admissions) if (value.expires <= now()) admissions.delete(name);
      if (!admissions.has(tag)) {
        const ticket = publishPolicy().then(async () => {
          if ((await network.nodes()).some(node => node.tags?.includes(tag))) {
            throw issue(409, '该设备已绑定一个组网节点，请恢复原节点或由管理员移除旧节点');
          }
          return network.enroll(tag);
        });
        admissions.set(tag, { expires: now() + 280_000, ticket });
        ticket.catch(() => admissions.delete(tag));
      }
      return admissions.get(tag).ticket;
    }
    if (path === '/v1/local-device' && method === 'GET') {
      const id = hostID(request);
      const device = db.prepare(`
        SELECT access_code AS code, last_seen AS lastSeen, address, ready, health_reason AS healthReason
        FROM devices WHERE id = ?
      `).get(id);
      const status = deviceStatus(device, now());
      return {
        code: device.code, statusDetail: deviceStatusDetail(device, status),
        healthReason: status === 'unavailable' ? device.healthReason : null,
      };
    }
    if (path === '/v1/assistance-password' && method === 'POST') {
      const id = hostID(request);
      const password = randomBytes(9).toString('base64url');
      const expires = now() + assistanceDuration;
      const device = db.prepare(`
        UPDATE devices SET assistance_password = ?, assistance_expires = ?
        WHERE id = ? AND disabled = 0 RETURNING access_code AS code
      `).get(hash(password), expires, id);
      if (!device) throw issue(403, '设备已暂停');
      return { code: device.code, password, expires };
    }
    const adminPassword = /^\/v1\/admin\/devices\/([a-f\d-]{36})\/connection-password$/.exec(path);
    if (method === 'POST' && (path === '/v1/connection-password' || adminPassword)) {
      if (adminPassword) requireKey(request, adminHash);
      const id = adminPassword?.[1] ?? hostID(request);
      const password = randomBytes(9).toString('base64url');
      db.exec('BEGIN IMMEDIATE');
      let revoked;
      try {
        if (!db.prepare('UPDATE devices SET connection_password = ? WHERE id = ?').run(hash(password), id).changes) {
          throw issue(404, '设备不存在');
        }
        revoked = db.prepare('DELETE FROM leases WHERE device_id = ? AND temporary = 1').run(id).changes;
        db.exec('COMMIT');
      } catch (error) { db.exec('ROLLBACK'); throw error; }
      if (revoked) await publishPolicy();
      return { password };
    }
    if (path === '/v1/pairing' && method === 'GET') {
      const id = hostID(request);
      let job = pairing.get(id);
      if (job && (job.expires <= now() || !db.prepare('SELECT 1 FROM leases WHERE id = ? AND expires > ?').get(job.lease, now()))) {
        pairing.delete(id);
        job = null;
      }
      return { job: job ?? null };
    }
    if (path === '/v1/device-request' && (method === 'GET' || method === 'POST')) {
      const key = bearer(request);
      if (!key) throw issue(401, '缺少设备凭据');
      const credential = hash(key);
      const existingDevice = () => db.prepare('SELECT id, disabled FROM devices WHERE credential = ?').get(credential);
      if (method === 'GET') {
        const device = existingDevice();
        if (device?.disabled) throw issue(403, '此 Mac 已暂停');
        if (device) return { state: 'approved', id: device.id };
        const existing = db.prepare('SELECT id, code, expires FROM device_requests WHERE credential = ? AND expires > ?')
          .get(credential, now());
        return existing ? { state: 'pending', ...existing } : { state: 'expired' };
      }

      const { id, name } = await jsonBody(request);
      if (typeof id !== 'string' || !deviceIDPattern.test(id) || !validName(name)) {
        throw issue(400, '请提供有效的设备 ID 和名称');
      }
      const device = existingDevice();
      if (device?.disabled) throw issue(403, '此 Mac 已暂停');
      if (device) {
        if (device.id !== id) throw issue(409, '设备凭据已绑定其他 ID');
        return { state: 'approved', id };
      }
      db.prepare('DELETE FROM device_requests WHERE expires <= ?').run(now());
      const existing = db.prepare('SELECT id, code, expires FROM device_requests WHERE credential = ?').get(credential);
      if (existing) {
        if (existing.id !== id) throw issue(409, '设备凭据已有注册申请');
        return { state: 'pending', ...existing };
      }
      if (db.prepare('SELECT 1 FROM devices WHERE id = ? UNION ALL SELECT 1 FROM device_requests WHERE id = ?').get(id, id)) {
        throw issue(409, '设备 ID 已被使用');
      }
      if (db.prepare('SELECT COUNT(*) AS count FROM device_requests').get().count >= 500) {
        throw issue(429, '待处理的设备申请过多，请稍后再试');
      }
      const code = approvalCode('device_requests');
      const expires = now() + approvalDuration;
      db.prepare('INSERT INTO device_requests (credential, code, id, name, expires) VALUES (?, ?, ?, ?, ?)')
        .run(credential, code, id, name.trim(), expires);
      return { state: 'pending', code, expires, id };
    }
    const adminDeviceRequest = /^\/v1\/admin\/device-requests\/(inspect|approve)$/.exec(path);
    if (adminDeviceRequest && method === 'POST') {
      requireKey(request, adminHash);
      const { code } = await jsonBody(request);
      if (typeof code !== 'string' || !/^[A-F0-9]{8}$/.test(code)) throw issue(400, '请核对八位审批码');
      const timestamp = now();
      const pending = db.prepare('SELECT id, name, credential FROM device_requests WHERE code = ? AND expires > ?')
        .get(code, timestamp);
      if (!pending) throw issue(404, '申请不存在或已过期');
      const existing = db.prepare('SELECT id, credential FROM devices WHERE id = ? OR credential = ?')
        .get(pending.id, pending.credential);
      if (existing && (existing.id !== pending.id || existing.credential !== pending.credential)) {
        throw issue(409, '设备 ID 或凭据已绑定其他设备');
      }
      if (adminDeviceRequest[1] === 'inspect') return { id: pending.id, name: pending.name, approved: Boolean(existing) };
      if (!existing) insertDevice(pending, timestamp);
      return { id: pending.id, name: pending.name };
    }
    if (path === '/v1/controller-request' && ['GET', 'POST'].includes(method)) {
      const key = bearer(request);
      if (!key) throw issue(401, '缺少控制端凭据');
      const credential = hash(key);
      const timestamp = now();
      if (method === 'GET') {
        const controller = db.prepare('SELECT disabled FROM controllers WHERE credential = ?').get(credential);
        if (controller) {
          if (controller.disabled) throw issue(403, '此控制端已暂停');
          return { state: 'approved' };
        }
        const existing = db.prepare('SELECT expires, controller_id FROM controller_requests WHERE credential = ?')
          .get(credential);
        if (!existing || existing.expires <= timestamp) throw issue(410, '申请已过期，请重新创建');
        return { state: existing.controller_id ? 'approved' : 'pending' };
      }
      const { name } = await jsonBody(request);
      if (!validName(name)) throw issue(400, '请输入有效的控制端名称');
      db.prepare('DELETE FROM controller_requests WHERE expires <= ?').run(now());
      const existing = db.prepare('SELECT code, expires FROM controller_requests WHERE credential = ?').get(credential);
      if (existing) return existing;
      if (db.prepare('SELECT 1 FROM controllers WHERE credential = ?').get(credential)) {
        throw issue(409, '此控制端已创建');
      }
      if (db.prepare('SELECT COUNT(*) AS count FROM controller_requests WHERE controller_id IS NULL').get().count >= 500) {
        throw issue(429, '待处理的控制端申请过多，请稍后再试');
      }
      const code = approvalCode('controller_requests');
      const expires = now() + approvalDuration;
      db.prepare('INSERT INTO controller_requests (credential, code, name, expires) VALUES (?, ?, ?, ?)')
        .run(credential, code, name.trim(), expires);
      return { code, expires };
    }
    const adminRequest = /^\/v1\/admin\/controller-requests\/(inspect|approve)$/.exec(path);
    if (adminRequest && method === 'POST') {
      requireKey(request, adminHash);
      const { code } = await jsonBody(request);
      if (typeof code !== 'string' || !/^[A-F0-9]{8}$/.test(code)) throw issue(400, '请核对八位审批码');
      const pending = db.prepare(`
        SELECT credential, name, controller_id FROM controller_requests WHERE code = ? AND expires > ?
      `).get(code, now());
      if (!pending) throw issue(404, '申请不存在或已过期');
      if (adminRequest[1] === 'inspect') return { name: pending.name, approved: Boolean(pending.controller_id) };
      if (pending.controller_id) return { id: pending.controller_id, name: pending.name };
      const id = randomUUID();
      db.exec('BEGIN IMMEDIATE');
      try {
        db.prepare('INSERT INTO controllers (id, name, credential) VALUES (?, ?, ?)')
          .run(id, pending.name, pending.credential);
        db.prepare('UPDATE controller_requests SET controller_id = ? WHERE code = ?').run(id, code);
        db.exec('COMMIT');
      } catch (error) {
        db.exec('ROLLBACK');
        throw error;
      }
      return { id, name: pending.name };
    }
    if (path === '/v1/admin/deployments' && method === 'POST') {
      requireKey(request, adminHash);
      const { limit } = await jsonBody(request);
      if (!Number.isInteger(limit) || limit < 1 || limit > 1000) throw issue(400, '安装数量须为 1 到 1000');
      const invitation = token();
      const expires = now() + 86_400_000;
      db.prepare('INSERT INTO deployments (code, expires, remaining) VALUES (?, ?, ?)').run(hash(invitation), expires, limit);
      return { invitation, expires };
    }
    if (path === '/v1/deploy' && method === 'POST') {
      const { invitation, credential, controllerKey, id, name } = await jsonBody(request);
      if (!validToken(invitation) || !validToken(credential) || !validToken(controllerKey) ||
          credential === controllerKey || typeof id !== 'string' || !deviceIDPattern.test(id) || !validName(name)) {
        throw issue(400, '注册需要有效的安装票据和本机身份');
      }
      const deviceHash = hash(credential);
      const controllerHash = hash(controllerKey);
      db.exec('BEGIN IMMEDIATE');
      try {
        const device = db.prepare('SELECT credential, disabled FROM devices WHERE id = ?').get(id);
        const controller = db.prepare('SELECT credential FROM controllers WHERE id = ?').get(id);
        if (device && (device.credential !== deviceHash || device.disabled)) throw issue(403, '设备身份无效或已暂停');
        if (controller) {
          if (controller.credential !== controllerHash ||
              !db.prepare('SELECT 1 FROM deployment_devices WHERE device_id = ?').get(id)) {
            throw issue(409, '设备已有其他控制端身份');
          }
        } else {
          const changed = db.prepare('UPDATE deployments SET remaining = remaining - 1 WHERE code = ? AND expires > ? AND remaining > 0')
            .run(hash(invitation), now());
          if (!changed.changes) throw issue(403, '安装票据无效、已过期或已达到安装数量');
          if (!device) insertDevice({ id, name, credential: deviceHash }, now());
          db.prepare('INSERT INTO controllers (id, name, credential) VALUES (?, ?, ?)').run(id, name.trim(), controllerHash);
          db.prepare('INSERT INTO deployment_devices (device_id) VALUES (?)').run(id);
        }
        db.exec('COMMIT');
        return { id };
      } catch (error) { db.exec('ROLLBACK'); throw error; }
    }
    if (path === '/v1/invitations' && method === 'POST') {
      requireKey(request, adminHash);
      const invitation = token();
      const expires = now() + 3_600_000;
      db.prepare('INSERT INTO invitations (code, expires) VALUES (?, ?)').run(hash(invitation), expires);
      return { invitation, expires };
    }
    if (path === '/v1/admin/controller-invitations' && method === 'POST') {
      requireKey(request, adminHash);
      const { name } = await jsonBody(request);
      if (!validName(name)) throw issue(400, '请输入有效的控制端名称');
      const id = randomUUID();
      const invitation = token();
      const expires = now() + 3_600_000;
      db.exec('BEGIN IMMEDIATE');
      try {
        db.prepare('INSERT INTO controllers (id, name, credential) VALUES (?, ?, ?)').run(id, name.trim(), hash(token()));
        db.prepare('INSERT INTO controller_invitations (code, controller_id, expires) VALUES (?, ?, ?)')
          .run(hash(invitation), id, expires);
        db.exec('COMMIT');
      } catch (error) { db.exec('ROLLBACK'); throw error; }
      return { id, invitation, expires };
    }
    if (path === '/v1/controller-enroll' && method === 'POST') {
      const key = bearer(request);
      const { invitation } = await jsonBody(request);
      if (!key || !validToken(invitation)) throw issue(400, '缺少控制端凭据或注册票据');
      const credential = hash(key);
      const digest = hash(invitation);
      const item = db.prepare(`
        SELECT i.controller_id AS id, i.expires, i.redeemed_by AS redeemed, c.disabled
        FROM controller_invitations i JOIN controllers c ON c.id = i.controller_id WHERE i.code = ?
      `).get(digest);
      if (!item || item.disabled || (item.redeemed ? item.redeemed !== credential : item.expires <= now())) {
        throw issue(403, '控制端票据不可用');
      }
      if (item.redeemed) return { id: item.id };
      if (db.prepare('SELECT 1 FROM controllers WHERE credential = ?').get(credential)) throw issue(409, '该控制端已注册');
      db.exec('BEGIN IMMEDIATE');
      try {
        db.prepare('UPDATE controllers SET credential = ? WHERE id = ?').run(credential, item.id);
        db.prepare('UPDATE controller_invitations SET redeemed_by = ? WHERE code = ?').run(credential, digest);
        db.exec('COMMIT');
      } catch (error) { db.exec('ROLLBACK'); throw error; }
      return { id: item.id };
    }
    if (path === '/v1/enroll' && method === 'POST') return register(await jsonBody(request), now());
    if (path === '/v1/heartbeat' && method === 'POST') {
      const credential = bearer(request);
      if (!credential) throw issue(401, '设备密钥无效');
      const { ready, address, healthReason } = await jsonBody(request);
      if (typeof ready !== 'boolean' || (address != null && !privateIPv4(address)) ||
          (healthReason != null && (ready || !hostHealthMessages.has(healthReason)))) {
        throw issue(400, '需要有效的串流探测结果和私网地址');
      }
      const credentialHash = hash(credential);
      const result = db.prepare(`
        UPDATE devices SET last_seen = ?, ready = ?, address = COALESCE(?, address), health_reason = ?
        WHERE credential = ? AND disabled = 0
      `).run(now(), Number(ready), address === undefined ? null : address ?? '', healthReason ?? null, credentialHash);
      if (!result.changes) {
        if (db.prepare('SELECT 1 FROM devices WHERE credential = ? AND disabled = 1').get(credentialHash)) {
          throw issue(403, '设备已暂停');
        }
        throw issue(401, '设备密钥无效');
      }
      return { ok: true };
    }
    if (path === '/v1/admin/devices' && method === 'GET') {
      requireKey(request, adminHash);
      const timestamp = now();
      const devices = db.prepare(`
        SELECT id, access_code AS code, name, address, registered_at AS registeredAt, last_seen AS lastSeen,
               ready, disabled, health_reason AS healthReason
        FROM devices ORDER BY registered_at DESC, name COLLATE NOCASE
      `).all().map(({ ready, disabled, healthReason, ...device }) => {
        const status = deviceStatus({ ...device, ready }, timestamp);
        return {
          ...device, address: device.address || null, disabled: Boolean(disabled), status,
          statusDetail: deviceStatusDetail({ ...device, healthReason }, status),
        };
      });
      const invitation = db.prepare(`
        SELECT COALESCE(SUM(device_id IS NULL AND expires > ?), 0) AS pending,
               COALESCE(SUM(device_id IS NULL AND expires <= ?), 0) AS expired,
               COALESCE(SUM(device_id IS NOT NULL), 0) AS redeemed
        FROM invitations
      `).get(timestamp, timestamp);
      const assigned = new Map();
      for (const { controller_id, device_id } of db.prepare('SELECT controller_id, device_id FROM assignments').all()) {
        if (!assigned.has(controller_id)) assigned.set(controller_id, []);
        assigned.get(controller_id).push(device_id);
      }
      const controllers = db.prepare('SELECT id, name, disabled FROM controllers ORDER BY name COLLATE NOCASE').all()
        .map(({ id, name, disabled }) => ({ id, name, disabled: Boolean(disabled), deviceIDs: assigned.get(id) ?? [] }));
      const pendingDevices = db.prepare(`
        SELECT COUNT(*) AS count FROM device_requests r WHERE r.expires > ?
          AND NOT EXISTS (SELECT 1 FROM devices d WHERE d.credential = r.credential)
      `).get(timestamp).count;
      return { devices, invitation, controllers, pendingDevices };
    }
    if (path === '/v1/admin/controllers' && method === 'POST') {
      requireKey(request, adminHash);
      const { name } = await jsonBody(request);
      if (!validName(name)) throw issue(400, '请输入有效的控制端名称');
      const id = randomUUID();
      const key = token();
      db.prepare('INSERT INTO controllers (id, name, credential) VALUES (?, ?, ?)').run(id, name.trim(), hash(key));
      return { id, key };
    }
    const adminController = /^\/v1\/admin\/controllers\/([a-f\d-]{36})$/.exec(path);
    if (adminController && method === 'PATCH') {
      requireKey(request, adminHash);
      const id = adminController[1];
      const { deviceIDs, disabled } = await jsonBody(request);
      if (!db.prepare('SELECT 1 FROM controllers WHERE id = ?').get(id)) throw issue(404, '控制端不存在');
      if (deviceIDs !== undefined) {
        const exists = db.prepare('SELECT 1 FROM devices WHERE id = ?');
        if (!Array.isArray(deviceIDs) || deviceIDs.length > 1_000 ||
            deviceIDs.some(deviceID => typeof deviceID !== 'string' || !exists.get(deviceID))) {
          throw issue(400, '设备分配包含无效设备');
        }
      }
      if ((disabled !== undefined && typeof disabled !== 'boolean') || (disabled === undefined && deviceIDs === undefined)) {
        throw issue(400, '需要提供控制端状态或设备分配');
      }
      db.exec('BEGIN IMMEDIATE');
      try {
        if (disabled !== undefined) db.prepare('UPDATE controllers SET disabled = ? WHERE id = ?').run(Number(disabled), id);
        if (deviceIDs !== undefined) {
          db.prepare('DELETE FROM assignments WHERE controller_id = ?').run(id);
          const assign = db.prepare('INSERT INTO assignments (controller_id, device_id) VALUES (?, ?)');
          for (const deviceID of new Set(deviceIDs)) assign.run(id, deviceID);
          db.prepare(`
            DELETE FROM leases WHERE controller_id = ? AND temporary = 0 AND device_id NOT IN (
              SELECT device_id FROM assignments WHERE controller_id = ?
            )
          `).run(id, id);
        }
        if (disabled) db.prepare('DELETE FROM leases WHERE controller_id = ?').run(id);
        db.exec('COMMIT');
      } catch (error) {
        db.exec('ROLLBACK');
        throw error;
      }
      await publishPolicy();
      return { ok: true };
    }
    const adminDevice = /^\/v1\/admin\/devices\/([a-f\d-]{36})$/.exec(path);
    if (adminDevice && method === 'PATCH') {
      requireKey(request, adminHash);
      const { disabled } = await jsonBody(request);
      if (typeof disabled !== 'boolean') throw issue(400, '需要指定设备启用状态');
      db.exec('BEGIN IMMEDIATE');
      try {
        const result = db.prepare(`
          UPDATE devices SET disabled = ?, last_seen = NULL, ready = 0,
            assistance_password = NULL, assistance_expires = NULL WHERE id = ? AND disabled != ?
        `).run(Number(disabled), adminDevice[1], Number(disabled));
        if (!result.changes && !db.prepare('SELECT 1 FROM devices WHERE id = ?').get(adminDevice[1])) {
          throw issue(404, '设备不存在');
        }
        if (disabled) db.prepare('DELETE FROM leases WHERE device_id = ?').run(adminDevice[1]);
        db.exec('COMMIT');
      } catch (error) {
        db.exec('ROLLBACK');
        throw error;
      }
      await publishPolicy();
      return { ok: true };
    }
    if (path === '/v1/devices' && method === 'GET') {
      const controller = controllerID(request);
      const timestamp = now();
      return db.prepare(`
        SELECT d.id, d.access_code AS code, d.name, d.address, d.last_seen AS lastSeen, d.ready,
               d.health_reason AS healthReason, l.expires AS leaseExpiry
        FROM assignments a JOIN devices d ON d.id = a.device_id LEFT JOIN leases l ON l.device_id = d.id
        WHERE a.controller_id = ? AND d.disabled = 0 AND d.id <> a.controller_id
        ORDER BY d.name COLLATE NOCASE, d.id
      `).all(controller).map(({ id, code, name, lastSeen, ready, address, healthReason, leaseExpiry }) => {
        const status = deviceStatus({ lastSeen, ready, address }, timestamp);
        return {
          id, code, name, lastSeen, networkReady: Boolean(address), status,
          statusDetail: deviceStatusDetail({ lastSeen, address, healthReason }, status),
          occupied: leaseExpiry !== null && leaseExpiry > timestamp,
        };
      });
    }
    const newSession = /^\/v1\/devices\/([a-f\d-]{36})\/session$/.exec(path);
    if (newSession && method === 'POST') {
      const controller = controllerID(request);
      const device = db.prepare(`
        SELECT d.id, d.address, d.last_seen AS lastSeen, d.ready, d.health_reason AS healthReason
        FROM assignments a JOIN devices d ON d.id = a.device_id
        WHERE d.id = ? AND a.controller_id = ? AND d.disabled = 0 AND d.id <> a.controller_id
      `).get(newSession[1], controller);
      if (!device) throw issue(404, '设备不存在');
      return startSession(controller, device);
    }
    if (path === '/v1/direct-session' && method === 'POST') {
      const controller = controllerID(request);
      if (!network) throw issue(409, '设备码连接需要管理服务启用自动组网');
      const { code, password } = await jsonBody(request);
      if (typeof code !== 'string' || !/^[1-9]\d{8}$/.test(code) ||
          typeof password !== 'string' || !/^[A-Za-z0-9_-]{12}$/.test(password)) {
        throw issue(400, '请输入 9 位设备码和有效的连接密码');
      }
      const timestamp = now();
      for (const [id, attempt] of attempts) if (attempt.expires <= timestamp) attempts.delete(id);
      const attempt = attempts.get(controller) ?? { count: 0, expires: timestamp + 60_000 };
      if (attempt.count >= 5) throw issue(429, '连接尝试过多，请稍后重试');
      const device = db.prepare(`
        SELECT id, address, last_seen AS lastSeen, ready, health_reason AS healthReason,
               connection_password AS password, assistance_password AS assistancePassword, assistance_expires AS assistanceExpires
        FROM devices WHERE access_code = ? AND disabled = 0 AND id <> ?
      `).get(code, controller);
      const digest = Buffer.from(hash(password), 'hex');
      const matches = saved => saved && timingSafeEqual(Buffer.from(saved, 'hex'), digest);
      const assistance = device?.assistanceExpires > timestamp && matches(device.assistancePassword);
      if (!assistance && !matches(device?.password)) {
        attempt.count += 1;
        attempts.set(controller, attempt);
        throw issue(403, '设备码或连接密码错误');
      }
      return startSession(controller, assistance ? { ...device, password: device.assistancePassword } : device, true, Boolean(assistance));
    }
    const session = /^\/v1\/sessions\/([a-f\d-]{36})$/.exec(path);
    const pairingComplete = /^\/v1\/sessions\/([a-f\d-]{36})\/pairing-complete$/.exec(path);
    if (pairingComplete && method === 'POST') {
      const controller = controllerID(request);
      const active = db.prepare('SELECT device_id FROM leases WHERE id = ? AND controller_id = ? AND expires > ?')
        .get(pairingComplete[1], controller, now());
      if (!active) throw issue(409, '会话已过期');
      if (pairing.get(active.device_id)?.lease === pairingComplete[1]) pairing.delete(active.device_id);
      return { ok: true };
    }
    if (session && (method === 'PATCH' || method === 'DELETE')) {
      const controller = controllerID(request);
      if (method === 'DELETE') {
        const removed = db.prepare('DELETE FROM leases WHERE id = ? AND controller_id = ? RETURNING temporary').get(session[1], controller);
        if (removed?.temporary) await publishPolicy();
      } else {
        const timestamp = now();
        const result = db.prepare('UPDATE leases SET expires = ? WHERE id = ? AND controller_id = ? AND expires > ?')
          .run(timestamp + leaseDuration, session[1], controller, timestamp);
        if (!result.changes) throw issue(409, '会话已过期');
      }
      return { ok: true };
    }
    throw issue(404, '接口不存在');
  }

  const server = createServer({ requestTimeout: 10_000, headersTimeout: 8_000 }, async (request, response) => {
    const send = (status, body) => {
      response.writeHead(status, { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' });
      response.end(JSON.stringify(body));
    };
    try {
      const asset = request.method === 'GET' && publicAdminFiles.get(request.url);
      if (asset) {
        const [file, contentType] = asset;
        const content = readFileSync(new URL(`./web/${file}`, import.meta.url));
        response.writeHead(200, {
          'content-type': contentType,
          'cache-control': 'no-store',
          'content-security-policy': "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'",
          'x-content-type-options': 'nosniff',
        });
        response.end(content);
        return;
      }
      send(200, await route(request));
    } catch (error) {
      if (!error.status) console.error(error);
      send(error.status ?? 500, { message: error.status ? error.message : '服务暂时不可用' });
    }
  });
  const retryPolicy = network && setInterval(() => { void publishPolicy().catch(() => {}); }, 30_000);
  retryPolicy?.unref();
  const expireGrants = network && setInterval(() => {
    if (db.prepare('DELETE FROM leases WHERE temporary = 1 AND expires <= ?').run(now()).changes) {
      void publishPolicy().catch(() => {});
    }
  }, 5_000);
  expireGrants?.unref();
  server.on('close', () => { if (retryPolicy) clearInterval(retryPolicy); if (expireGrants) clearInterval(expireGrants); db.close(); });
  return server;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  process.umask(0o077);
  const server = createDeskServer({
    databasePath: process.env.DESK_DB ?? 'local/desk.sqlite',
    adminKey: process.env.DESK_ADMIN_KEY,
    network: headscaleFromEnvironment(process.env),
  });
  const port = Number(process.env.DESK_PORT ?? '8787');
  server.listen(port, '127.0.0.1', () => console.log(`Desk API http://127.0.0.1:${port}`));
  const { DESK_LAN_TLS_BIND: host, DESK_LAN_TLS_CERT: cert, DESK_LAN_TLS_KEY: key } = process.env;
  if (host || cert || key) {
    if (!host || !cert || !key || !privateIPv4(host)) throw new Error('局域网 HTTPS 必须绑定私有 IPv4 并提供证书。');
    const securePort = Number(process.env.DESK_LAN_TLS_PORT ?? '8843');
    const secure = createSecureServer({
      cert: readFileSync(cert), key: readFileSync(key), requestTimeout: 10_000, headersTimeout: 8_000,
    }, server.listeners('request')[0]);
    secure.listen(securePort, host, () => console.log(`Desk LAN https://${host}:${securePort}/admin`));
  }
}
