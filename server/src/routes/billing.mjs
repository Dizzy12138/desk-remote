import { createHmac, timingSafeEqual } from 'node:crypto';
import { adminContext, platformContext } from '../auth.mjs';
import { adminActor, audit } from '../audit.mjs';
import { all, isUniqueViolation, one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';
import {
  DAY_MS, DEFAULT_GRACE_DAYS, assertPlanFeature, organizationBillingSnapshot, platformMonthlyBillingReport, toCsv,
} from '../services/billing.mjs';
import { endSessions, notify } from '../services/sessions.mjs';
import { normalizeEmail } from './users.mjs';

const domainPattern = '^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$';
const emailPattern = '^[^\\s@]{1,64}@[^\\s@]{1,190}\\.[^\\s@]{2,}$';

const sessionCsvColumns = [
  { key: 'id', header: 'session_id' },
  { key: 'deviceID', header: 'device_id' },
  { key: 'deviceName', header: 'device_name' },
  { key: 'controllerID', header: 'controller_id' },
  { key: 'controllerName', header: 'controller_name' },
  { key: 'method', header: 'method' },
  { key: 'external', header: 'external' },
  { key: 'sourceIP', header: 'source_ip' },
  { key: 'startedAtIso', header: 'started_at' },
  { key: 'endedAtIso', header: 'ended_at' },
  { key: 'durationSeconds', header: 'duration_seconds' },
  { key: 'endReason', header: 'end_reason' },
];

const auditCsvColumns = [
  { key: 'id', header: 'event_id' },
  { key: 'atIso', header: 'timestamp' },
  { key: 'actorType', header: 'actor_type' },
  { key: 'actorID', header: 'actor_id' },
  { key: 'action', header: 'action' },
  { key: 'targetType', header: 'target_type' },
  { key: 'targetID', header: 'target_id' },
  { key: 'sourceIP', header: 'source_ip' },
  { key: 'detail', header: 'detail_json' },
];

const billingCsvColumns = [
  { key: 'month', header: 'month' },
  { key: 'orgId', header: 'org_id' },
  { key: 'slug', header: 'slug' },
  { key: 'name', header: 'organization_name' },
  { key: 'plan', header: 'plan' },
  { key: 'billingStatus', header: 'billing_status' },
  { key: 'lifecycleState', header: 'lifecycle_state' },
  { key: 'billingCustomerId', header: 'billing_customer_id' },
  { key: 'billingEmail', header: 'billing_email' },
  { key: 'networkShard', header: 'network_shard' },
  { key: 'deviceCount', header: 'enrolled_devices' },
  { key: 'deviceLimit', header: 'device_limit' },
  { key: 'userCount', header: 'users' },
  { key: 'userLimit', header: 'user_limit' },
  { key: 'concurrentSessionLimit', header: 'concurrent_session_limit' },
  { key: 'sessionCount', header: 'month_sessions' },
  { key: 'sessionMinutes', header: 'month_session_minutes' },
  { key: 'expiresAtIso', header: 'expires_at' },
];

function verifyWebhookSignature(rawBody, signatureHeader, secret, nowMs) {
  if (typeof signatureHeader !== 'string') {
    throw issue(401, 'WEBHOOK_SIGNATURE_INVALID', '缺少有效的计费回调签名');
  }
  const parts = Object.fromEntries(
    signatureHeader.split(',').map(part => {
      const idx = part.indexOf('=');
      return idx > 0 ? [part.slice(0, idx).trim(), part.slice(idx + 1).trim()] : ['', ''];
    }),
  );
  const ts = Number(parts.t);
  const v1 = parts.v1;
  if (!Number.isInteger(ts) || typeof v1 !== 'string' || !/^[0-9a-f]{64}$/i.test(v1)) {
    throw issue(401, 'WEBHOOK_SIGNATURE_INVALID', '计费回调签名格式无效');
  }
  const nowSec = Math.floor(nowMs / 1000);
  if (Math.abs(nowSec - ts) > 300) {
    throw issue(401, 'WEBHOOK_SIGNATURE_EXPIRED', '计费回调签名时间戳已过期');
  }
  const expected = createHmac('sha256', secret).update(`${ts}.${rawBody}`).digest('hex');
  if (!timingSafeEqual(Buffer.from(v1.toLowerCase(), 'hex'), Buffer.from(expected, 'hex'))) {
    throw issue(401, 'WEBHOOK_SIGNATURE_INVALID', '计费回调签名校验失败');
  }
}

/**
 * Commercial billing, tenant usage & quota visibility, audit/session CSV exports, monthly platform billing export,
 * and HMAC-signed billing webhook receiver.
 */
export default async function billingRoutes(app) {
  const { db, now } = app.desk;

  app.get('/v1/admin/billing', {
    schema: { tags: ['billing'], summary: 'Organization plan, effective quotas, trial/grace status and monthly usage' },
  }, async request => {
    const context = await adminContext(app, request, 'read');
    return organizationBillingSnapshot(db, context.orgId, now());
  });

  app.patch('/v1/admin/billing', {
    config: { invalidMessage: '请提供有效的账单邮箱或专属域名' },
    schema: {
      tags: ['billing'],
      summary: 'Update organization billing contact email or custom sign-in domain',
      body: {
        type: 'object',
        minProperties: 1,
        additionalProperties: false,
        properties: {
          billingEmail: { anyOf: [{ type: 'string', maxLength: 254, pattern: emailPattern }, { type: 'null' }] },
          customDomain: { anyOf: [{ type: 'string', maxLength: 253, pattern: domainPattern }, { type: 'null' }] },
        },
      },
    },
  }, async request => {
    const context = await adminContext(app, request, 'sso');
    const body = request.body;
    const domain = body.customDomain === undefined
      ? undefined
      : (body.customDomain === null ? null : body.customDomain.trim().toLowerCase());
    const email = body.billingEmail === undefined
      ? undefined
      : (body.billingEmail === null ? null : normalizeEmail(body.billingEmail));

    if (domain) {
      await assertPlanFeature(db, context.orgId, 'customDomain', '专属自定义域名', now());
      if (app.desk.baseDomain && (domain === app.desk.baseDomain || domain.endsWith(`.${app.desk.baseDomain}`))) {
        throw issue(400, 'INVALID_CUSTOM_DOMAIN', '自定义域名不能使用平台主域或其子域');
      }
    }

    try {
      await transaction(db, async client => {
        const current = await one(client, 'SELECT billing_email, custom_domain FROM organizations WHERE id = $1 FOR UPDATE',
          [context.orgId]);
        if (!current) throw issue(404, 'ORGANIZATION_NOT_FOUND', '组织不存在');
        await client.query(`
          UPDATE organizations SET billing_email = $2, custom_domain = $3 WHERE id = $1
        `, [
          context.orgId,
          email === undefined ? current.billing_email : email,
          domain === undefined ? current.custom_domain : domain,
        ]);
        await audit(client, now(), {
          ...adminActor(context, request),
          action: 'organization.billing-settings.update',
          targetType: 'organization',
          targetId: context.orgId,
          detail: { billingEmail: email, customDomain: domain },
        });
      });
    } catch (error) {
      if (isUniqueViolation(error)) throw issue(409, 'CUSTOM_DOMAIN_CONFLICT', '该自定义域名已绑定其他组织');
      throw error;
    }
    return { ok: true };
  });

  // Query strings are never coerced (ajv `coerceTypes: false`), so numeric filters are validated as digit strings.
  const exportQuerySchema = {
    type: 'object',
    properties: {
      format: { type: 'string', enum: ['csv', 'json'] },
      from: { type: 'string', pattern: '^\\d{1,15}$' },
      to: { type: 'string', pattern: '^\\d{1,15}$' },
      limit: { type: 'string', pattern: '^[1-9]\\d{0,4}$' },
    },
  };
  const exportRange = query => ({
    format: query.format ?? 'csv',
    from: query.from === undefined ? 0 : Number(query.from),
    to: query.to === undefined ? Number.MAX_SAFE_INTEGER : Number(query.to),
    limit: Math.min(query.limit === undefined ? 2_000 : Number(query.limit), 10_000),
  });

  app.get('/v1/admin/sessions/export', {
    schema: { tags: ['billing'], summary: 'Export organization session history as CSV or JSON', querystring: exportQuerySchema },
  }, async (request, reply) => {
    const context = await adminContext(app, request, 'read');
    const timestamp = now();
    await assertPlanFeature(db, context.orgId, 'auditExport', '会话历史导出', timestamp);
    const { format, from, to, limit } = exportRange(request.query);
    const rows = await all(db, `
      SELECT id, device_id AS "deviceID", device_name AS "deviceName", controller_id AS "controllerID",
             controller_name AS "controllerName", method, source_ip AS "sourceIP",
             started_at AS "startedAt", ended_at AS "endedAt", end_reason AS "endReason",
             device_org_id <> controller_org_id AS external
      FROM sessions_history
      WHERE (device_org_id = $1 OR controller_org_id = $1) AND started_at >= $2 AND started_at <= $3
      ORDER BY started_at DESC, id DESC LIMIT $4
    `, [context.orgId, from, to, limit]);

    await audit(db, timestamp, {
      ...adminActor(context, request),
      action: 'sessions.export',
      targetType: 'organization',
      targetId: context.orgId,
      detail: { format, count: rows.length },
    });

    if (format === 'json') return { exportedAt: timestamp, sessions: rows };
    const formatted = rows.map(row => ({
      ...row,
      startedAtIso: new Date(row.startedAt).toISOString(),
      endedAtIso: row.endedAt ? new Date(row.endedAt).toISOString() : '',
      durationSeconds: row.endedAt ? Math.max(0, Math.round((row.endedAt - row.startedAt) / 1000)) : '',
    }));
    reply
      .header('content-type', 'text/csv; charset=utf-8')
      .header('content-disposition', `attachment; filename="desk-sessions-${context.orgId}.csv"`)
      .send(toCsv(sessionCsvColumns, formatted));
  });

  app.get('/v1/admin/audit/export', {
    schema: { tags: ['billing'], summary: 'Export organization audit events as CSV or JSON', querystring: exportQuerySchema },
  }, async (request, reply) => {
    const context = await adminContext(app, request, 'read');
    const timestamp = now();
    await assertPlanFeature(db, context.orgId, 'auditExport', '审计日志导出', timestamp);
    const { format, from, to, limit } = exportRange(request.query);
    const rows = await all(db, `
      SELECT id, actor_type AS "actorType", actor_id AS "actorID", action, target_type AS "targetType",
             target_id AS "targetID", source_ip AS "sourceIP", detail, at
      FROM audit_events
      WHERE org_id = $1 AND at >= $2 AND at <= $3
      ORDER BY id DESC LIMIT $4
    `, [context.orgId, from, to, limit]);

    await audit(db, timestamp, {
      ...adminActor(context, request),
      action: 'audit.export',
      targetType: 'organization',
      targetId: context.orgId,
      detail: { format, count: rows.length },
    });

    if (format === 'json') return { exportedAt: timestamp, events: rows };
    const formatted = rows.map(row => ({
      ...row,
      atIso: new Date(row.at).toISOString(),
    }));
    reply
      .header('content-type', 'text/csv; charset=utf-8')
      .header('content-disposition', `attachment; filename="desk-audit-${context.orgId}.csv"`)
      .send(toCsv(auditCsvColumns, formatted));
  });

  app.get('/v1/platform/billing/export', {
    schema: {
      tags: ['platform'],
      summary: 'Export monthly billing usage & quota report across all organizations',
      querystring: {
        type: 'object',
        properties: {
          month: { type: 'string', pattern: '^\\d{4}-(?:0[1-9]|1[0-2])$' },
          format: { type: 'string', enum: ['csv', 'json'] },
        },
      },
    },
  }, async (request, reply) => {
    await platformContext(app, request);
    const { month, format = 'json' } = request.query;
    const report = await platformMonthlyBillingReport(db, { month, timestamp: now() });
    if (format === 'json') return report;
    const csvRows = report.organizations.map(item => ({
      ...item,
      expiresAtIso: item.expiresAt ? new Date(item.expiresAt).toISOString() : '',
    }));
    reply
      .header('content-type', 'text/csv; charset=utf-8')
      .header('content-disposition', `attachment; filename="desk-billing-${report.month}.csv"`)
      .send(toCsv(billingCsvColumns, csvRows));
  });

  await app.register(async function webhookScope(scoped) {
    scoped.addContentTypeParser('application/json', { parseAs: 'string' }, (req, rawBody, done) => {
      req.rawBody = rawBody;
      try {
        done(null, JSON.parse(rawBody));
      } catch (err) {
        done(err);
      }
    });

    scoped.post('/v1/platform/billing/webhooks', {
      config: { invalidMessage: '无效的计费事件载荷' },
      schema: {
        tags: ['platform'],
        summary: 'HMAC-SHA256 signed billing webhook receiver (idempotent subscription lifecycle sync)',
        security: [],
        body: {
          type: 'object',
          required: ['eventId', 'type'],
          additionalProperties: false,
          properties: {
            eventId: { type: 'string', minLength: 4, maxLength: 128 },
            type: {
              type: 'string',
              enum: [
                'subscription.activated',
                'subscription.renewed',
                'subscription.plan_changed',
                'subscription.past_due',
                'subscription.canceled',
              ],
            },
            orgId: { type: 'string', minLength: 1, maxLength: 64 },
            slug: { type: 'string', minLength: 1, maxLength: 40 },
            customerId: { type: 'string', minLength: 1, maxLength: 128 },
            plan: { type: 'string', minLength: 1, maxLength: 40 },
            deviceLimit: { type: ['integer', 'null'], minimum: 0 },
            userLimit: { type: ['integer', 'null'], minimum: 0 },
            concurrentSessionLimit: { type: ['integer', 'null'], minimum: 0 },
            expiresAt: { type: ['integer', 'null'], minimum: 0 },
            graceDays: { type: 'integer', minimum: 0, maximum: 90 },
            billingEmail: { type: 'string', maxLength: 254, pattern: emailPattern },
            occurredAt: { type: 'integer', minimum: 0 },
          },
        },
      },
    }, async request => {
      const secret = app.desk.billingWebhookSecret;
      if (!secret) {
        throw issue(503, 'BILLING_WEBHOOK_NOT_CONFIGURED', '服务端尚未配置 DESK_BILLING_WEBHOOK_SECRET');
      }
      const timestamp = now();
      verifyWebhookSignature(request.rawBody ?? '', request.headers['x-desk-billing-signature'], secret, timestamp);

      const payload = request.body;
      const outcome = await transaction(db, async client => {
        if (await one(client, 'SELECT 1 FROM billing_events WHERE event_id = $1', [payload.eventId])) {
          return { duplicate: true, shard: null, revokedLeases: [] };
        }

        let org = null;
        if (payload.orgId) {
          org = await one(client, 'SELECT * FROM organizations WHERE id = $1 FOR UPDATE', [payload.orgId]);
        } else if (payload.slug) {
          org = await one(client, 'SELECT * FROM organizations WHERE slug = $1 FOR UPDATE', [payload.slug]);
        } else if (payload.customerId) {
          org = await one(client, 'SELECT * FROM organizations WHERE billing_customer_id = $1 FOR UPDATE', [payload.customerId]);
        }
        if (!org) throw issue(404, 'ORGANIZATION_NOT_FOUND', '计费事件关联的组织不存在');

        const inserted = await client.query(`
          INSERT INTO billing_events (event_id, org_id, event_type, payload, received_at)
          VALUES ($1, $2, $3, $4, $5) ON CONFLICT (event_id) DO NOTHING
        `, [payload.eventId, org.id, payload.type, JSON.stringify(payload), timestamp]);
        if (!inserted.rowCount) {
          return { duplicate: true, shard: null, revokedLeases: [] };
        }
        // Billing providers retry out of order: an older event (e.g. a late past_due) must not overwrite a newer
        // state (e.g. renewed). Events without `occurredAt` keep the previous last-writer-wins behaviour.
        if (payload.occurredAt != null && org.billing_event_at != null && payload.occurredAt < Number(org.billing_event_at)) {
          await audit(client, timestamp, {
            orgId: org.id, actorType: 'billing-webhook', actorId: payload.eventId, action: `billing.${payload.type}.stale`,
            targetType: 'organization', targetId: org.id, ip: request.ip,
            detail: { occurredAt: payload.occurredAt, lastAppliedAt: Number(org.billing_event_at) },
          });
          return { duplicate: false, stale: true, shard: null, revokedLeases: [] };
        }

        const nextStatus = payload.type === 'subscription.past_due'
          ? 'past_due'
          : (payload.type === 'subscription.canceled' ? 'canceled' : 'active');
        const nextPlan = payload.plan ?? (org.plan === 'trial' && nextStatus === 'active' ? 'business' : org.plan);
        const nextExpires = 'expiresAt' in payload ? payload.expiresAt : org.expires_at;
        const graceDays = payload.graceDays ?? DEFAULT_GRACE_DAYS;
        const nextGrace = nextExpires == null
          ? null
          : (payload.type === 'subscription.canceled' ? nextExpires : nextExpires + graceDays * DAY_MS);

        await client.query(`
          UPDATE organizations SET
            plan = $2,
            billing_status = $3,
            device_limit = $4,
            user_limit = $5,
            concurrent_session_limit = $6,
            expires_at = $7,
            grace_until = $8,
            billing_customer_id = COALESCE($9, billing_customer_id),
            billing_email = COALESCE($10, billing_email),
            billing_event_at = COALESCE($11, billing_event_at)
          WHERE id = $1
        `, [
          org.id,
          nextPlan,
          nextStatus,
          'deviceLimit' in payload ? payload.deviceLimit : org.device_limit,
          'userLimit' in payload ? payload.userLimit : org.user_limit,
          'concurrentSessionLimit' in payload ? payload.concurrentSessionLimit : org.concurrent_session_limit,
          nextExpires,
          nextGrace,
          payload.customerId ?? null,
          payload.billingEmail ? normalizeEmail(payload.billingEmail) : null,
          payload.occurredAt ?? null,
        ]);

        let revokedLeases = [];
        if (nextStatus === 'canceled' && (nextExpires == null || nextExpires <= timestamp)) {
          revokedLeases = (await client.query(`
            DELETE FROM leases WHERE device_id IN (SELECT id FROM devices WHERE org_id = $1)
            RETURNING id, device_id
          `, [org.id])).rows;
          await endSessions(client, timestamp, 'subscription-expired');
        }

        await audit(client, timestamp, {
          orgId: org.id,
          actorType: 'billing-webhook',
          actorId: payload.eventId,
          action: `billing.${payload.type}`,
          targetType: 'organization',
          targetId: org.id,
          ip: request.ip,
          detail: {
            plan: nextPlan,
            billingStatus: nextStatus,
            expiresAt: nextExpires,
            graceUntil: nextGrace,
          },
        });
        return { duplicate: false, orgId: org.id, shard: org.network_shard, revokedLeases };
      });

      if (!outcome.duplicate && outcome.shard) {
        await app.desk.publishPolicy(outcome.shard);
        for (const lease of outcome.revokedLeases) {
          await notify(app.desk.bus, `host:${lease.device_id}`, { type: 'session-revoked', lease: lease.id }, app.log);
          await notify(app.desk.bus, `lease:${lease.id}`, { type: 'revoked' }, app.log);
        }
      }
      return { ok: true, duplicate: outcome.duplicate, ...(outcome.stale ? { stale: true } : {}) };
    });
  });
}
