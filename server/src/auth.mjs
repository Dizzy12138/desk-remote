import { timingSafeEqual } from 'node:crypto';
import { one } from './db.mjs';
import { Errors, issue } from './errors.mjs';
import { hash } from './util.mjs';

export const sessionCookie = 'desk_session';
export const roles = Object.freeze(['owner', 'admin', 'operator', 'auditor', 'member']);

/**
 * Role → permissions.
 *   read      view devices, controllers, groups, users, sessions and audit
 *   manage    devices, controllers, groups, grants, invitations, approvals, connection passwords
 *   users     invite, change and remove people (owners only by owners)
 *   settings  organization settings
 *   sso       single sign-on configuration
 */
const permissions = Object.freeze({
  read: new Set(['owner', 'admin', 'operator', 'auditor']),
  manage: new Set(['owner', 'admin', 'operator']),
  users: new Set(['owner', 'admin']),
  settings: new Set(['owner', 'admin']),
  sso: new Set(['owner']),
});

export const allowed = (role, permission) => permissions[permission]?.has(role) ?? false;

export function bearer(request) {
  return request.headers.authorization?.match(/^Bearer ([A-Za-z0-9_-]{32,128})$/)?.[1];
}

const safeMethods = new Set(['GET', 'HEAD', 'OPTIONS']);

/**
 * Resolves the signed-in person from the session cookie, or null.
 * State-changing requests must echo the session's CSRF token in `x-desk-csrf`.
 * @param options.allowRestricted  accept sessions that still have to enroll two-factor authentication
 */
export async function webSession(app, request, { allowRestricted = false } = {}) {
  const value = request.cookies?.[sessionCookie];
  if (!value || !/^[A-Za-z0-9_-]{32,128}$/.test(value)) return null;
  const { db, now, durations } = app.desk;
  const timestamp = now();
  const row = await one(db, `
    SELECT s.token_hash, s.csrf, s.restricted, s.method, s.last_seen_at, s.expires_at,
           u.id AS user_id, u.org_id, u.email, u.phone, u.name, u.role, u.totp_enabled
    FROM web_sessions s JOIN users u ON u.id = s.user_id JOIN organizations o ON o.id = u.org_id
    WHERE s.token_hash = $1 AND NOT u.disabled AND NOT o.disabled
  `, [hash(value)]);
  if (!row || row.expires_at <= timestamp || row.last_seen_at + durations.sessionIdle <= timestamp) {
    if (row) await db.query('DELETE FROM web_sessions WHERE token_hash = $1', [row.token_hash]);
    throw issue(401, 'SESSION_EXPIRED', '登录已过期，请重新登录');
  }
  if (!safeMethods.has(request.method)) {
    const supplied = request.headers['x-desk-csrf'];
    // Compare byte lengths, not string lengths: a same-length header with non-ASCII characters would otherwise make
    // timingSafeEqual throw and surface as a 500.
    const suppliedBytes = typeof supplied === 'string' ? Buffer.from(supplied) : null;
    const expectedBytes = Buffer.from(row.csrf);
    if (!suppliedBytes || suppliedBytes.length !== expectedBytes.length || !timingSafeEqual(suppliedBytes, expectedBytes)) {
      throw issue(403, 'CSRF_FAILED', '请求校验失败，请刷新页面后重试');
    }
  }
  if (row.restricted && !allowRestricted) throw issue(403, 'TOTP_ENROLLMENT_REQUIRED', '组织要求先启用两步验证');
  if (timestamp - row.last_seen_at > 60_000) {
    await db.query('UPDATE web_sessions SET last_seen_at = $1 WHERE token_hash = $2', [timestamp, row.token_hash]);
  }
  return {
    kind: 'user', actorType: 'user', actorId: row.user_id, userId: row.user_id, orgId: row.org_id, role: row.role,
    email: row.email, phone: row.phone ?? null, name: row.name, csrf: row.csrf, restricted: row.restricted, method: row.method,
    totpEnabled: row.totp_enabled, sessionHash: row.token_hash,
  };
}

/** Any signed-in person (including members, who cannot use the admin console). */
export async function userContext(app, request, options) {
  const context = await webSession(app, request, options);
  if (!context) throw issue(401, 'SIGN_IN_REQUIRED', '请先登录');
  return context;
}

/**
 * Resolves an administrator and checks `permission`.
 * - The platform key (DESK_ADMIN_KEY) is the owner of the default organization and may call /v1/platform routes.
 * - Organization API tokens act on their own organization with the token's role.
 * - People sign in with a session cookie and act with their role.
 */
export async function adminContext(app, request, permission = 'read') {
  const context = await resolveAdmin(app, request);
  if (!allowed(context.role, permission)) {
    throw context.role === 'member' ? Errors.adminUnauthorized() : issue(403, 'FORBIDDEN', '当前角色无权执行此操作');
  }
  return context;
}

async function resolveAdmin(app, request) {
  const supplied = bearer(request);
  if (supplied) {
    const digest = hash(supplied);
    if (timingSafeEqual(Buffer.from(digest, 'hex'), app.desk.adminHash)) {
      return { kind: 'platform', actorType: 'platform', actorId: null, orgId: app.desk.defaultOrgId, role: 'owner' };
    }
    const row = await one(app.desk.db, `
      SELECT t.id, t.org_id, t.role FROM api_tokens t JOIN organizations o ON o.id = t.org_id
      WHERE t.token_hash = $1 AND t.revoked_at IS NULL AND NOT o.disabled
    `, [digest]);
    if (!row) throw Errors.adminUnauthorized();
    await app.desk.db.query('UPDATE api_tokens SET last_used_at = $1 WHERE id = $2', [app.desk.now(), row.id]);
    return { kind: 'org', actorType: 'org-token', actorId: row.id, orgId: row.org_id, role: row.role };
  }
  const session = await webSession(app, request);
  if (!session) throw Errors.adminUnauthorized();
  return session;
}

export async function platformContext(app, request) {
  const context = await resolveAdmin(app, request);
  if (context.kind !== 'platform') throw Errors.platformOnly();
  return context;
}

export async function hostContext(app, request) {
  const key = bearer(request);
  const device = key && await one(app.desk.db, `
    SELECT d.id, d.org_id, o.network_shard FROM devices d JOIN organizations o ON o.id = d.org_id
    WHERE d.credential = $1 AND NOT d.disabled AND NOT o.disabled
  `, [hash(key)]);
  if (!device) throw Errors.deviceUnauthorized();
  return { id: device.id, orgId: device.org_id, networkShard: device.network_shard };
}

/** A controller: a machine key, optionally owned by a person. A disabled person's controllers stop working. */
export async function controllerContext(app, request) {
  const key = bearer(request);
  const controller = key && await one(app.desk.db, `
    SELECT c.id, c.org_id, c.name, c.user_id, o.name AS org_name, o.network_shard, u.name AS user_name
    FROM controllers c JOIN organizations o ON o.id = c.org_id
    LEFT JOIN users u ON u.id = c.user_id
    WHERE c.credential = $1 AND NOT c.disabled AND NOT o.disabled AND (c.user_id IS NULL OR NOT u.disabled)
  `, [hash(key)]);
  if (!controller) throw Errors.controllerUnauthorized();
  const displayName = controller.user_name
    ? (controller.user_name === controller.name ? controller.user_name : `${controller.user_name}（${controller.name}）`)
    : controller.name;
  return {
    id: controller.id, orgId: controller.org_id, orgName: controller.org_name, networkShard: controller.network_shard,
    name: controller.name, userId: controller.user_id, userName: controller.user_name ?? null, displayName,
  };
}

export function requireBearer(request, message) {
  const key = bearer(request);
  if (!key) throw issue(401, 'CREDENTIAL_MISSING', message);
  return key;
}
