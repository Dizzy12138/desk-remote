import { randomUUID } from 'node:crypto';
import { audit } from '../audit.mjs';
import { hashPassword, passwordProblem } from '../crypto.mjs';
import { isUniqueViolation, one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';
import { DAY_MS, DEFAULT_GRACE_DAYS, DEFAULT_TRIAL_DAYS, publicPlans } from '../services/billing.mjs';
import { hash, token, validName } from '../util.mjs';
import { startWebSession } from './account.mjs';
import { normalizeEmail } from './users.mjs';

const slugPattern = '^[a-z0-9](?:[a-z0-9-]{0,38}[a-z0-9])?$';
const emailPattern = '^[^\\s@]{1,64}@[^\\s@]{1,190}\\.[^\\s@]{2,}$';
const signupVerificationTtlMs = 30 * 60_000;
const maxPendingSignupsPerIp = 5;

export const RESERVED_SLUGS = new Set([
  'default', 'admin', 'api', 'status', 'mobile', 'www', 'mesh', 'derp', 'mail', 'auth', 'billing', 'metrics', 'healthz', 'readyz',
]);

function normalizeHostHeader(raw) {
  if (typeof raw !== 'string') return '';
  return raw.trim().toLowerCase().replace(/:\d+$/, '').replace(/\.$/, '');
}

/**
 * Unauthenticated public routes: service status page, commercial plan catalog, custom-domain / subdomain organization
 * discovery, and zero-touch self-service 14-day trial signup with email verification.
 */
export default async function publicRoutes(app) {
  const { db, now, bus } = app.desk;
  const tags = ['public'];

  app.get('/v1/public/status', {
    schema: { tags, summary: 'Public regional service health and compliance metadata', security: [] },
  }, async () => {
    let dbOk = false;
    let busOk = false;
    try {
      await db.query('SELECT 1');
      dbOk = true;
    } catch {
      dbOk = false;
    }
    try {
      busOk = await bus.ping();
    } catch {
      busOk = false;
    }
    const synced = app.desk.publishPolicy.isReady();
    const ok = dbOk && busOk && synced;
    return {
      ok,
      status: ok ? 'operational' : 'degraded',
      version: app.desk.version,
      productName: app.desk.productName,
      region: app.desk.region,
      allowSelfSignup: app.desk.allowSelfSignup,
      capabilities: {
        ...(app.desk.rtcLab ? { rtcLab: true } : {}),
        directOnly: true, relayAllowed: false, leaseScopedAccess: true, rtc: true,
        fileRelay: false, clipboardRelay: false, windowsPackages: ['exe', 'msi'],
      },
      components: {
        api: 'operational',
        database: dbOk ? 'operational' : 'degraded',
        clusterBus: busOk ? 'operational' : 'degraded',
        managedNetwork: !app.desk.network ? 'disabled' : synced ? 'operational' : 'degraded',
      },
      compliance: app.desk.compliance,
      checkedAt: now(),
    };
  });

  app.get('/v1/public/plans', {
    schema: { tags, summary: 'Public commercial plan catalog and trial availability', security: [] },
  }, async () => ({
    allowSelfSignup: app.desk.allowSelfSignup,
    region: app.desk.region,
    plans: publicPlans(),
  }));

  app.get('/v1/public/org-resolve', {
    schema: {
      tags,
      summary: 'Resolve organization sign-in context from custom domain or tenant subdomain',
      security: [],
      querystring: {
        type: 'object',
        properties: { host: { type: 'string', maxLength: 253 } },
      },
    },
  }, async request => {
    const host = normalizeHostHeader(request.query.host ?? request.headers.host ?? request.hostname);
    let org = null;
    if (host) {
      org = await one(db, `
        SELECT o.name, o.slug, COALESCE(c.enabled, FALSE) AS sso
        FROM organizations o LEFT JOIN oidc_configs c ON c.org_id = o.id
        WHERE o.custom_domain = $1 AND NOT o.disabled
      `, [host]);
      if (!org && app.desk.baseDomain && host.endsWith(`.${app.desk.baseDomain}`)) {
        const candidateSlug = host.slice(0, -(app.desk.baseDomain.length + 1));
        if (candidateSlug && !candidateSlug.includes('.') && !RESERVED_SLUGS.has(candidateSlug)) {
          org = await one(db, `
            SELECT o.name, o.slug, COALESCE(c.enabled, FALSE) AS sso
            FROM organizations o LEFT JOIN oidc_configs c ON c.org_id = o.id
            WHERE o.slug = $1 AND NOT o.disabled
          `, [candidateSlug]);
        }
      }
    }
    return {
      organization: org ?? null,
      allowSelfSignup: app.desk.allowSelfSignup,
      region: app.desk.region,
      compliance: app.desk.compliance,
    };
  });

  app.post('/v1/public/signup', {
    config: {
      rateLimit: { max: 10, timeWindow: '1 minute' },
      invalidMessage: '请填写完整的组织名称、组织标识、姓名、邮箱和至少 8 位的登录密码',
    },
    schema: {
      tags,
      summary: 'Start self-service 14-day enterprise trial signup and send verification email',
      security: [],
      body: {
        type: 'object',
        required: ['organizationName', 'slug', 'ownerName', 'email', 'password'],
        additionalProperties: false,
        properties: {
          organizationName: { type: 'string', minLength: 1, maxLength: 100 },
          slug: { type: 'string', pattern: slugPattern },
          ownerName: { type: 'string', minLength: 1, maxLength: 100 },
          email: { type: 'string', maxLength: 254, pattern: emailPattern },
          password: { type: 'string', minLength: 8, maxLength: 200 },
        },
      },
    },
  }, async request => {
    if (!app.desk.allowSelfSignup) {
      throw issue(403, 'SELF_SIGNUP_DISABLED', '当前环境未开放自助试用注册，请联系平台管理员开通');
    }
    const { organizationName, slug, ownerName, password } = request.body;
    const email = normalizeEmail(request.body.email);
    if (!validName(organizationName) || !validName(ownerName)) {
      throw issue(400, 'INVALID_REQUEST', '请输入有效的组织名称和联系人姓名');
    }
    if (RESERVED_SLUGS.has(slug)) {
      throw issue(409, 'ORGANIZATION_EXISTS', '该组织标识为系统保留名称，请换一个标识');
    }
    const problem = passwordProblem(password);
    if (problem) throw issue(400, 'WEAK_PASSWORD', problem);

    // Links in real mail must not be built from the attacker-controlled Host header. Checked before anything is
    // stored, so a misconfigured server does not fill the per-address pending quota with undeliverable requests.
    if (!app.desk.publicUrl && app.desk.mailer.mode === 'webhook') {
      throw issue(503, 'PUBLIC_URL_REQUIRED', '服务端未配置 DESK_PUBLIC_URL，暂时无法发送验证邮件');
    }
    const timestamp = now();
    await db.query('DELETE FROM signup_verifications WHERE expires <= $1', [timestamp]);
    const { pendingFromIp } = await one(db, `
      SELECT COUNT(*)::int AS "pendingFromIp" FROM signup_verifications WHERE source_ip = $1 AND expires > $2
    `, [request.ip, timestamp]);
    if (pendingFromIp >= maxPendingSignupsPerIp) {
      throw issue(429, 'TOO_MANY_PENDING', '当前网络待验证的注册申请过多，请稍后再试');
    }
    if (await one(db, 'SELECT 1 FROM organizations WHERE slug = $1', [slug])) {
      throw issue(409, 'ORGANIZATION_EXISTS', '该组织标识已被使用，请更换标识');
    }

    const rawToken = token();
    const expires = timestamp + signupVerificationTtlMs;
    const passwordHash = await hashPassword(password);
    await db.query(`
      INSERT INTO signup_verifications (
        token_hash, org_name, slug, owner_name, email, password_hash, source_ip, created_at, expires
      ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
    `, [hash(rawToken), organizationName.trim(), slug, ownerName.trim(), email, passwordHash, request.ip, timestamp, expires]);

    const origin = app.desk.publicUrl ?? `${request.protocol}://${request.host}`;
    const verifyUrl = `${origin}/admin#verify-signup=${rawToken}`;
    const esc = value => String(value).replace(/[&<>"']/g, char => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[char]);
    await app.desk.mailer.send({
      to: email,
      subject: `【${app.desk.productName}】验证邮箱并开通 14 天企业试用`,
      category: 'signup-verification',
      token: rawToken,
      verifyUrl,
      text: `${ownerName.trim()}，你好：\n\n请打开以下链接完成验证并立即开通组织「${organizationName.trim()}」（标识：${slug}）的 14 天免费试用（30 分钟内有效）：\n${verifyUrl}\n`,
      html: `<p>${esc(ownerName.trim())}，你好：</p><p>请点击以下链接验证邮箱，立即开通组织 <strong>${esc(organizationName.trim())}</strong>（<code>${esc(slug)}</code>）的 14 天企业试用（30 分钟内有效）：</p><p><a href="${esc(verifyUrl)}">${esc(verifyUrl)}</a></p>`,
    });

    return { ok: true, expires };
  });

  app.post('/v1/public/signup/verify', {
    config: {
      rateLimit: { max: 20, timeWindow: '1 minute' },
      invalidMessage: '验证链接无效或已过期',
    },
    schema: {
      tags,
      summary: 'Complete email verification, provision trial organization, and sign in the owner',
      security: [],
      body: {
        type: 'object',
        required: ['token'],
        additionalProperties: false,
        properties: {
          token: { type: 'string', pattern: '^[A-Za-z0-9_-]{32,128}$' },
        },
      },
    },
  }, async (request, reply) => {
    if (!app.desk.allowSelfSignup) {
      throw issue(403, 'SELF_SIGNUP_DISABLED', '当前环境未开放自助试用注册');
    }
    const tokenHash = hash(request.body.token);
    const timestamp = now();
    try {
      return await transaction(db, async client => {
        const pending = await one(client, 'SELECT * FROM signup_verifications WHERE token_hash = $1 FOR UPDATE', [tokenHash]);
        if (!pending || pending.expires <= timestamp) {
          if (pending) await client.query('DELETE FROM signup_verifications WHERE token_hash = $1', [tokenHash]);
          throw issue(400, 'VERIFICATION_INVALID', '验证链接无效或已过期，请重新提交试用申请');
        }
        if (await one(client, 'SELECT 1 FROM organizations WHERE slug = $1', [pending.slug])) {
          await client.query('DELETE FROM signup_verifications WHERE slug = $1', [pending.slug]);
          throw issue(409, 'ORGANIZATION_EXISTS', '该组织标识已被使用，请重新提交申请');
        }
        await client.query('DELETE FROM signup_verifications WHERE slug = $1', [pending.slug]);

        const orgId = randomUUID();
        const userId = randomUUID();
        const expiresAt = timestamp + DEFAULT_TRIAL_DAYS * DAY_MS;
        const graceUntil = expiresAt + DEFAULT_GRACE_DAYS * DAY_MS;

        await client.query(`
          INSERT INTO organizations (
            id, name, slug, plan, billing_status, expires_at, grace_until, billing_email, created_at
          ) VALUES ($1, $2, $3, 'trial', 'trialing', $4, $5, $6, $7)
        `, [orgId, pending.org_name, pending.slug, expiresAt, graceUntil, pending.email, timestamp]);

        await client.query(`
          INSERT INTO users (id, org_id, email, name, role, password_hash, created_at)
          VALUES ($1, $2, $3, $4, 'owner', $5, $6)
        `, [userId, orgId, pending.email, pending.owner_name, pending.password_hash, timestamp]);

        const session = await startWebSession(app, request, reply, client, {
          user: { id: userId },
          method: 'password',
          restricted: false,
        });
        await audit(client, timestamp, {
          orgId,
          actorType: 'user',
          actorId: userId,
          action: 'organization.self-signup',
          targetType: 'organization',
          targetId: orgId,
          ip: request.ip,
          detail: { slug: pending.slug, email: pending.email, plan: 'trial', expiresAt, graceUntil },
        });

        return {
          organization: {
            id: orgId,
            name: pending.org_name,
            slug: pending.slug,
            plan: 'trial',
            expiresAt,
            graceUntil,
          },
          user: {
            id: userId,
            email: pending.email,
            name: pending.owner_name,
            role: 'owner',
          },
          csrf: session.csrf,
        };
      });
    } catch (error) {
      if (isUniqueViolation(error)) throw issue(409, 'ORGANIZATION_EXISTS', '该组织标识已被使用');
      throw error;
    }
  });
}
