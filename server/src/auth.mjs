import { timingSafeEqual } from 'node:crypto';
import { one } from './db.mjs';
import { Errors, issue } from './errors.mjs';
import { hash } from './util.mjs';

export function bearer(request) {
  return request.headers.authorization?.match(/^Bearer ([A-Za-z0-9_-]{32,128})$/)?.[1];
}

/**
 * Resolves an administrator.
 * - The platform key (DESK_ADMIN_KEY) acts on the default organization and may call /v1/platform routes.
 * - Organization API tokens act only on their own organization.
 */
export async function adminContext(app, request) {
  const supplied = bearer(request);
  if (!supplied) throw Errors.adminUnauthorized();
  const digest = hash(supplied);
  if (timingSafeEqual(Buffer.from(digest, 'hex'), app.desk.adminHash)) {
    return { kind: 'platform', actorType: 'platform', actorId: null, orgId: app.desk.defaultOrgId };
  }
  const row = await one(app.desk.db, `
    SELECT t.id, t.org_id, t.role FROM api_tokens t JOIN organizations o ON o.id = t.org_id
    WHERE t.token_hash = $1 AND t.revoked_at IS NULL AND NOT o.disabled
  `, [digest]);
  if (!row) throw Errors.adminUnauthorized();
  await app.desk.db.query('UPDATE api_tokens SET last_used_at = $1 WHERE id = $2', [app.desk.now(), row.id]);
  return { kind: 'org', actorType: 'org-token', actorId: row.id, orgId: row.org_id, role: row.role };
}

export async function platformContext(app, request) {
  const context = await adminContext(app, request);
  if (context.kind !== 'platform') throw Errors.platformOnly();
  return context;
}

export async function hostContext(app, request) {
  const key = bearer(request);
  const device = key && await one(app.desk.db, `
    SELECT d.id, d.org_id FROM devices d JOIN organizations o ON o.id = d.org_id
    WHERE d.credential = $1 AND NOT d.disabled AND NOT o.disabled
  `, [hash(key)]);
  if (!device) throw Errors.deviceUnauthorized();
  return { id: device.id, orgId: device.org_id };
}

export async function controllerContext(app, request) {
  const key = bearer(request);
  const controller = key && await one(app.desk.db, `
    SELECT c.id, c.org_id, c.name FROM controllers c JOIN organizations o ON o.id = c.org_id
    WHERE c.credential = $1 AND NOT c.disabled AND NOT o.disabled
  `, [hash(key)]);
  if (!controller) throw Errors.controllerUnauthorized();
  return { id: controller.id, orgId: controller.org_id, name: controller.name };
}

export function requireBearer(request, message) {
  const key = bearer(request);
  if (!key) throw issue(401, 'CREDENTIAL_MISSING', message);
  return key;
}
