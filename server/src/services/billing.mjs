import { all, one } from '../db.mjs';
import { issue } from '../errors.mjs';

export const DAY_MS = 86_400_000;
export const DEFAULT_TRIAL_DAYS = 14;
export const DEFAULT_GRACE_DAYS = 3;
export const PERSONAL_PLAN = 'personal';
export const PERSONAL_DEVICE_LIMIT = 5;

/**
 * Built-in commercial plan catalog.
 * - `standard` preserves unlimited defaults for legacy / operator-created organizations unless overridden per org.
 * - `trial` is assigned automatically to self-service organization signups (14 days + 3-day grace period).
 * - `personal` is the free, non-expiring plan of workspaces created by direct (consumer) registration.
 */
export const PLAN_CATALOG = new Map([
  ['trial', {
    id: 'trial',
    name: '企业试用版',
    public: true,
    trialDays: DEFAULT_TRIAL_DAYS,
    graceDays: DEFAULT_GRACE_DAYS,
    deviceLimit: 10,
    userLimit: 5,
    concurrentSessionLimit: 3,
    ssoAllowed: false,
    auditExportAllowed: true,
    customDomainAllowed: false,
  }],
  ['personal', {
    id: 'personal',
    name: '个人免费版',
    // Not listed on the organization pricing page: it is assigned by direct registration only.
    public: false,
    deviceLimit: PERSONAL_DEVICE_LIMIT,
    userLimit: 1,
    concurrentSessionLimit: 2,
    ssoAllowed: false,
    auditExportAllowed: false,
    customDomainAllowed: false,
  }],
  ['starter', {
    id: 'starter',
    name: '基础版',
    public: true,
    deviceLimit: 25,
    userLimit: 10,
    concurrentSessionLimit: 5,
    ssoAllowed: false,
    auditExportAllowed: false,
    customDomainAllowed: false,
  }],
  ['standard', {
    id: 'standard',
    name: '标准版',
    public: false,
    deviceLimit: null,
    userLimit: null,
    concurrentSessionLimit: null,
    ssoAllowed: true,
    auditExportAllowed: true,
    customDomainAllowed: true,
  }],
  ['business', {
    id: 'business',
    name: '商业版',
    public: true,
    deviceLimit: 100,
    userLimit: 50,
    concurrentSessionLimit: 20,
    ssoAllowed: true,
    auditExportAllowed: true,
    customDomainAllowed: true,
  }],
  ['enterprise', {
    id: 'enterprise',
    name: '企业旗舰版',
    public: true,
    deviceLimit: null,
    userLimit: null,
    concurrentSessionLimit: null,
    ssoAllowed: true,
    auditExportAllowed: true,
    customDomainAllowed: true,
  }],
]);

export function planDefinition(planId) {
  return PLAN_CATALOG.get(planId) ?? {
    ...PLAN_CATALOG.get('standard'),
    id: planId || 'standard',
    name: planId || '标准版',
  };
}

export function publicPlans() {
  return [...PLAN_CATALOG.values()]
    .filter(plan => plan.public)
    .map(({ public: _pub, ...rest }) => rest);
}

/**
 * Evaluates an organization's effective quotas, feature flags, and trial/subscription lifecycle state at `timestamp`.
 * During `grace` (`expires_at < now <= grace_until`), existing remote-control sessions keep working while new device
 * enrollments are paused and the admin console surfaces a renewal warning.
 */
export function evaluateEntitlement(org, timestamp) {
  const def = planDefinition(org.plan);
  const limits = {
    deviceLimit: org.device_limit ?? def.deviceLimit ?? null,
    userLimit: org.user_limit ?? def.userLimit ?? null,
    concurrentSessionLimit: org.concurrent_session_limit ?? def.concurrentSessionLimit ?? null,
  };
  const features = {
    sso: Boolean(def.ssoAllowed),
    auditExport: Boolean(def.auditExportAllowed),
    customDomain: Boolean(def.customDomainAllowed),
  };

  let lifecycleState = 'active';
  if (org.disabled) {
    lifecycleState = 'suspended';
  } else if (org.billing_status === 'canceled' && (org.expires_at == null || timestamp > org.expires_at)) {
    lifecycleState = 'expired';
  } else if (org.expires_at != null && timestamp > org.expires_at) {
    const graceDeadline = org.grace_until ?? org.expires_at;
    lifecycleState = timestamp <= graceDeadline ? 'grace' : 'expired';
  } else if (org.billing_status === 'past_due') {
    lifecycleState = 'past_due';
  } else if (org.billing_status === 'trialing' || org.plan === 'trial') {
    lifecycleState = 'trialing';
  }

  return {
    plan: { id: def.id, name: def.name },
    billingStatus: org.billing_status ?? 'active',
    lifecycleState,
    inGracePeriod: lifecycleState === 'grace',
    expired: lifecycleState === 'expired',
    expiresAt: org.expires_at ?? null,
    graceUntil: org.grace_until ?? null,
    limits,
    features,
  };
}

export async function loadOrganizationForQuota(db, orgId, { forUpdate = false } = {}) {
  const lock = forUpdate ? ' FOR UPDATE' : '';
  const org = await one(db, `
    SELECT id, name, slug, plan, device_limit, user_limit, concurrent_session_limit,
           billing_status, expires_at, grace_until, custom_domain, billing_customer_id, billing_email, disabled
    FROM organizations WHERE id = $1${lock}
  `, [orgId]);
  if (!org) throw issue(404, 'ORGANIZATION_NOT_FOUND', '组织不存在');
  return org;
}

/** Enforced inside a transaction (`FOR UPDATE`) whenever enrolling a new device. */
export async function assertCanEnrollDevice(client, orgId, timestamp) {
  const org = await loadOrganizationForQuota(client, orgId, { forUpdate: true });
  const entitlement = evaluateEntitlement(org, timestamp);
  if (entitlement.expired || entitlement.inGracePeriod) {
    throw issue(402, 'SUBSCRIPTION_EXPIRED', entitlement.inGracePeriod
      ? '订阅已到期（当前处于宽限期），请续费后再登记新设备'
      : '试用或订阅已到期，请续费后再登记设备');
  }
  if (entitlement.limits.deviceLimit != null) {
    const { count } = await one(client, 'SELECT COUNT(*)::int AS count FROM devices WHERE org_id = $1', [orgId]);
    if (count >= entitlement.limits.deviceLimit) {
      throw issue(403, 'DEVICE_LIMIT_REACHED', '组织设备数量已达到套餐上限');
    }
  }
  return entitlement;
}

/** Enforced inside a transaction (`FOR UPDATE`) whenever inviting or auto-creating a user. */
export async function assertCanAddUser(client, orgId, timestamp) {
  const org = await loadOrganizationForQuota(client, orgId, { forUpdate: true });
  const entitlement = evaluateEntitlement(org, timestamp);
  if (entitlement.expired) {
    throw issue(402, 'SUBSCRIPTION_EXPIRED', '试用或订阅已到期，请续费后再添加成员');
  }
  if (entitlement.limits.userLimit != null) {
    const { count } = await one(client, 'SELECT COUNT(*)::int AS count FROM users WHERE org_id = $1', [orgId]);
    if (count >= entitlement.limits.userLimit) {
      throw issue(403, 'USER_LIMIT_REACHED', '组织成员数量已达到套餐上限');
    }
  }
  return entitlement;
}

/**
 * Enforced when starting a remote-control session against a device in `orgId`.
 * Note: `grace` period intentionally allows remote-control sessions so existing operations are not abruptly cut off.
 */
export async function assertCanStartSession(db, orgId, timestamp, { forUpdate = false } = {}) {
  // Callers that go on to insert a lease must pass a transaction client and `forUpdate: true`, so the count below
  // and the insert are serialised per organization and parallel connects cannot exceed the plan limit.
  const org = await loadOrganizationForQuota(db, orgId, { forUpdate });
  const entitlement = evaluateEntitlement(org, timestamp);
  if (entitlement.expired) {
    throw issue(402, 'SUBSCRIPTION_EXPIRED', '该组织的试用或订阅已到期，无法建立新的远控连接');
  }
  if (entitlement.limits.concurrentSessionLimit != null) {
    const { count } = await one(db, `
      SELECT COUNT(*)::int AS count FROM leases l JOIN devices d ON d.id = l.device_id
      WHERE d.org_id = $1 AND l.expires > $2
    `, [orgId, timestamp]);
    if (count >= entitlement.limits.concurrentSessionLimit) {
      throw issue(429, 'SESSION_LIMIT_REACHED', '当前并发远控会话数已达到套餐上限');
    }
  }
  return entitlement;
}

export async function assertPlanFeature(db, orgId, feature, label, timestamp = Date.now()) {
  const org = await loadOrganizationForQuota(db, orgId);
  const entitlement = evaluateEntitlement(org, timestamp);
  if (!entitlement.features[feature]) {
    throw issue(403, 'PLAN_FEATURE_UNAVAILABLE', `当前套餐不支持${label}，请升级套餐`);
  }
  return entitlement;
}

export function monthBoundsUtc(monthStr, fallbackTimestamp) {
  let year;
  let monthIndex;
  if (monthStr) {
    const match = /^(\d{4})-(0[1-9]|1[0-2])$/.exec(monthStr);
    if (!match) throw issue(400, 'INVALID_REQUEST', '月份格式应为 YYYY-MM');
    year = Number(match[1]);
    monthIndex = Number(match[2]) - 1;
  } else {
    const d = new Date(fallbackTimestamp);
    year = d.getUTCFullYear();
    monthIndex = d.getUTCMonth();
  }
  const start = Date.UTC(year, monthIndex, 1);
  const end = Date.UTC(year, monthIndex + 1, 1);
  const label = `${year}-${String(monthIndex + 1).padStart(2, '0')}`;
  return { month: label, start, end };
}

export async function organizationBillingSnapshot(db, orgId, timestamp) {
  const org = await loadOrganizationForQuota(db, orgId);
  const entitlement = evaluateEntitlement(org, timestamp);
  const { start, end, month } = monthBoundsUtc(null, timestamp);
  const counts = await one(db, `
    SELECT
      (SELECT COUNT(*)::int FROM devices WHERE org_id = $1) AS "deviceCount",
      (SELECT COUNT(*)::int FROM users WHERE org_id = $1 AND NOT disabled) AS "activeUserCount",
      (SELECT COUNT(*)::int FROM users WHERE org_id = $1) AS "userCount",
      (SELECT COUNT(*)::int FROM leases l JOIN devices d ON d.id = l.device_id
       WHERE d.org_id = $1 AND l.expires > $2) AS "activeSessionCount",
      (SELECT COUNT(*)::int FROM sessions_history
       WHERE device_org_id = $1 AND started_at >= $3 AND started_at < $4) AS "monthSessionCount",
      COALESCE((SELECT ROUND(SUM(GREATEST(0, COALESCE(ended_at, $2) - started_at)) / 60000.0, 2)::float8
       FROM sessions_history
       WHERE device_org_id = $1 AND started_at >= $3 AND started_at < $4), 0) AS "monthSessionMinutes"
  `, [orgId, timestamp, start, end]);

  return {
    organization: {
      id: org.id,
      name: org.name,
      slug: org.slug,
      customDomain: org.custom_domain ?? null,
      billingEmail: org.billing_email ?? null,
      billingCustomerId: org.billing_customer_id ?? null,
    },
    ...entitlement,
    usage: {
      month,
      ...counts,
    },
  };
}

export async function platformMonthlyBillingReport(db, { month: monthParam, timestamp }) {
  const { month, start, end } = monthBoundsUtc(monthParam, timestamp);
  const effectiveNow = Math.min(timestamp, end);
  const rows = await all(db, `
    SELECT o.id, o.slug, o.name, o.plan, o.billing_status, o.device_limit, o.user_limit,
           o.concurrent_session_limit, o.expires_at, o.grace_until, o.disabled,
           o.billing_customer_id, o.billing_email, o.network_shard,
           (SELECT COUNT(*)::int FROM devices d WHERE d.org_id = o.id) AS "deviceCount",
           (SELECT COUNT(*)::int FROM users u WHERE u.org_id = o.id) AS "userCount",
           (SELECT COUNT(*)::int FROM sessions_history h
            WHERE h.device_org_id = o.id AND h.started_at >= $1 AND h.started_at < $2) AS "sessionCount",
           COALESCE((SELECT ROUND(SUM(GREATEST(0, LEAST(COALESCE(h.ended_at, $3), $2) - GREATEST(h.started_at, $1))) / 60000.0, 2)::float8
            FROM sessions_history h
            WHERE h.device_org_id = o.id AND h.started_at < $2 AND COALESCE(h.ended_at, $3) > $1), 0) AS "sessionMinutes"
    FROM organizations o
    ORDER BY o.created_at
  `, [start, end, effectiveNow]);

  const items = rows.map(row => {
    const entitlement = evaluateEntitlement(row, timestamp);
    return {
      month,
      orgId: row.id,
      slug: row.slug,
      name: row.name,
      plan: row.plan,
      planName: entitlement.plan.name,
      billingStatus: row.billing_status,
      lifecycleState: entitlement.lifecycleState,
      billingCustomerId: row.billing_customer_id ?? '',
      billingEmail: row.billing_email ?? '',
      networkShard: row.network_shard,
      deviceLimit: entitlement.limits.deviceLimit,
      deviceCount: row.deviceCount,
      userLimit: entitlement.limits.userLimit,
      userCount: row.userCount,
      concurrentSessionLimit: entitlement.limits.concurrentSessionLimit,
      sessionCount: row.sessionCount,
      sessionMinutes: row.sessionMinutes,
      expiresAt: row.expires_at,
    };
  });
  return { month, start, end, generatedAt: timestamp, organizations: items };
}

/**
 * RFC 4180 CSV serializer with spreadsheet formula-injection neutralization (`=`, `+`, `-`, `@`, tab, CR prefixed with `'`).
 */
export function toCsv(columns, rows) {
  const escapeCell = raw => {
    if (raw === null || raw === undefined) return '';
    let text = typeof raw === 'object' ? JSON.stringify(raw) : String(raw);
    // Tab and carriage return also start formulas in some spreadsheet applications (OWASP CSV injection).
    if (/^[=+\-@\t\r]/.test(text) && !/^-\d+(?:\.\d+)?$/.test(text)) {
      text = `'${text}`;
    }
    if (/[",\r\n]/.test(text)) {
      return `"${text.replaceAll('"', '""')}"`;
    }
    return text;
  };
  const header = columns.map(col => escapeCell(col.header)).join(',');
  const body = rows.map(row => columns.map(col => escapeCell(row[col.key])).join(','));
  return `${[header, ...body].join('\r\n')}\r\n`;
}
