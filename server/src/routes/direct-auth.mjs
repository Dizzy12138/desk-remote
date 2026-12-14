import { randomBytes, randomInt, randomUUID, timingSafeEqual } from 'node:crypto';
import { allowed } from '../auth.mjs';
import { audit } from '../audit.mjs';
import { dummyPasswordHash, hashPassword, passwordProblem, verifyPassword, verifyTotp } from '../crypto.mjs';
import { all, isUniqueViolation, one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';
import { normalizePhone } from '../providers/sms.mjs';
import { PERSONAL_PLAN } from '../services/billing.mjs';
import { durations, hash, token, validName } from '../util.mjs';
import { claimTotpStep, startWebSession } from './account.mjs';

const DAY_MS = 24 * 60 * 60 * 1000;
const SMS_CODE_TTL_MS = 5 * 60 * 1000;
const SMS_RESEND_COOLDOWN_MS = 60 * 1000;
const SMS_MAX_ATTEMPTS = 5;
const SMS_DAILY_PER_PHONE = 10;
const SMS_HOURLY_PER_IP = 20;
const HOUR_MS = 60 * 60 * 1000;
const HOST_BIND_TICKET_TTL_MS = 15 * 60 * 1000;
const maxFailedLogins = 10;

const directAuthLimit = { max: 25, timeWindow: '1 minute' };
const smsSendLimit = { max: 5, timeWindow: '1 minute' };
const emailSendLimit = { max: 5, timeWindow: '1 minute' };

const emailRegex = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const slugProperty = { type: 'string', pattern: '^[a-z0-9](?:[a-z0-9-]{0,38}[a-z0-9])?$' };
const codeProperty = { type: 'string', pattern: '^\\d{6}$' };

/**
 * Parses an `account` input into either `{ kind: 'phone', phone, syntheticEmail, defaultName }`
 * or `{ kind: 'email', email, defaultName }`.
 */
export function parseDirectAccount(raw) {
  if (typeof raw !== 'string') throw issue(400, 'INVALID_ACCOUNT', '请输入有效的手机号或邮箱地址');
  const trimmed = raw.trim();
  if (!trimmed || trimmed.length > 254) {
    throw issue(400, 'INVALID_ACCOUNT', '请输入有效的手机号或邮箱地址');
  }
  if (trimmed.includes('@')) {
    const email = trimmed.toLowerCase();
    if (!emailRegex.test(email) || email.endsWith('@phone.deskremote.local')) {
      throw issue(400, 'INVALID_ACCOUNT', '请输入有效的邮箱地址');
    }
    const localPart = email.split('@')[0].slice(0, 40) || '用户';
    return { kind: 'email', email, phone: null, defaultName: localPart };
  }
  const phone = normalizePhone(trimmed);
  if (!phone) {
    throw issue(400, 'INVALID_ACCOUNT', '请输入有效的 11 位手机号（或 +国际区号）或邮箱地址');
  }
  const masked = phone.startsWith('+86') && phone.length === 14
    ? `${phone.slice(3, 6)}****${phone.slice(10)}`
    : phone.slice(0, 4) + '****' + phone.slice(-3);
  return {
    kind: 'phone',
    phone,
    email: `${phone.replace(/^\+/, '')}@phone.deskremote.local`,
    defaultName: `手机用户 ${masked}`,
  };
}

function publicDisplayEmail(email) {
  return typeof email === 'string' && email.endsWith('@phone.deskremote.local') ? null : email;
}

function resolveOrigin(app, request) {
  if (app.desk.publicUrl) return app.desk.publicUrl;
  const host = request.headers.host || request.hostname || '127.0.0.1:8787';
  return `${request.protocol}://${host}`;
}

/** Optional client-generated id of an app installation (see `/v1/me/mobile-controller`). */
const installationIdProperty = { type: 'string', pattern: '^[A-Za-z0-9._:-]{8,128}$' };

async function provisionClientAccess(client, app, request, {
  orgId, userId, controllerName, installationId = null, bindHost, timestamp,
}) {
  let controller = null;
  let hostEnrollment = null;
  const origin = resolveOrigin(app, request);

  if (controllerName) {
    const cleanCtrlName = controllerName.trim().slice(0, 100) || '我的控制端';
    const rawKey = token();
    // With an installation id, signing in again on the same installation rotates that installation's own
    // controller instead of adding another one; other installations keep their keys.
    const existing = installationId
      ? await one(client, `
        SELECT id, disabled FROM controllers WHERE user_id = $1 AND org_id = $2 AND installation_id = $3 FOR UPDATE
      `, [userId, orgId, installationId])
      : null;
    if (existing?.disabled) throw issue(403, 'CONTROLLER_DISABLED', '该设备的控制端已被管理员停用，请联系管理员');
    const controllerId = existing?.id ?? randomUUID();
    if (existing) {
      await client.query('UPDATE controllers SET credential = $1, name = $2 WHERE id = $3',
        [hash(rawKey), cleanCtrlName, controllerId]);
    } else {
      await client.query(`
        INSERT INTO controllers (id, org_id, user_id, name, credential, installation_id, created_at)
        VALUES ($1, $2, $3, $4, $5, $6, $7)
      `, [controllerId, orgId, userId, cleanCtrlName, hash(rawKey), installationId, timestamp]);
    }
    controller = { id: controllerId, name: cleanCtrlName, key: rawKey, server: origin };
  }

  if (bindHost) {
    const rawTicket = token();
    const expires = timestamp + HOST_BIND_TICKET_TTL_MS;
    await client.query(`
      INSERT INTO deployments (code, org_id, remaining, expires, host_only, owner_user_id)
      VALUES ($1, $2, 1, $3, TRUE, $4)
    `, [hash(rawTicket), orgId, expires, userId]);
    const link = `deskremote://enroll?server=${encodeURIComponent(origin)}&ticket=${encodeURIComponent(rawTicket)}&mode=deploy`;
    hostEnrollment = { ticket: rawTicket, link, expires, server: origin };
  }

  return { controller, hostEnrollment };
}

const codeMessages = {
  sms: { missing: '短信验证码错误或已过期，请重新获取', wrong: '短信验证码错误，请核对后重试',
    tooMany: '验证码错误次数过多，请重新获取短信验证码', code: 'BAD_SMS_CODE' },
  email: { missing: '邮箱验证码错误或已过期，请重新获取', wrong: '邮箱验证码错误，请核对后重试',
    tooMany: '验证码错误次数过多，请重新获取邮箱验证码', code: 'BAD_EMAIL_CODE' },
};

function sameHash(a, b) {
  const left = Buffer.from(String(a), 'hex');
  const right = Buffer.from(String(b), 'hex');
  return left.length === right.length && timingSafeEqual(left, right);
}

/**
 * Checks a verification code in its own committed transaction and returns the verification row id.
 * Failed attempts are committed here, before the caller's transaction, so throwing afterwards cannot roll the
 * counter back (which previously made the attempt limit ineffective and allowed brute-forcing 6-digit codes).
 * The caller consumes the code with `consumeVerificationCode` inside its own transaction.
 */
export async function checkVerificationCode(db, { channel = 'sms', target, purpose, code, timestamp }) {
  const messages = codeMessages[channel];
  const outcome = await transaction(db, async client => {
    const row = await one(client, `
      SELECT id, code_hash, attempts FROM sms_verifications
      WHERE phone = $1 AND purpose = $2 AND channel = $3 AND expires > $4
      ORDER BY created_at DESC LIMIT 1 FOR UPDATE
    `, [target, purpose, channel, timestamp]);
    if (!row) return 'missing';
    if (row.attempts >= SMS_MAX_ATTEMPTS) {
      await client.query('DELETE FROM sms_verifications WHERE id = $1', [row.id]);
      return 'tooMany';
    }
    if (!sameHash(row.code_hash, hash(code))) {
      if (row.attempts + 1 >= SMS_MAX_ATTEMPTS) {
        await client.query('DELETE FROM sms_verifications WHERE id = $1', [row.id]);
      } else {
        await client.query('UPDATE sms_verifications SET attempts = attempts + 1 WHERE id = $1', [row.id]);
      }
      return 'wrong';
    }
    return { id: row.id };
  });
  if (outcome === 'tooMany') throw issue(429, `${channel.toUpperCase()}_TOO_MANY_ATTEMPTS`, messages.tooMany);
  if (typeof outcome === 'string') throw issue(401, messages.code, messages[outcome]);
  return outcome.id;
}

/** Deletes a code checked by `checkVerificationCode` so it can be used once only. */
export async function consumeVerificationCode(client, { id, channel = 'sms' }) {
  const consumed = await client.query('DELETE FROM sms_verifications WHERE id = $1', [id]);
  if (!consumed.rowCount) throw issue(401, codeMessages[channel].code, codeMessages[channel].missing);
}

/** True when a verification channel is configured, in which case sign-up through that channel must be verified. */
const smsRequired = app => Boolean(app.desk.sms?.enabled);
const emailRequired = app => app.desk.mailer?.mode === 'webhook';

function escapeHtml(value) {
  return String(value).replace(/[&<>"']/g, char => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[char]);
}

/**
 * Stores a new verification code after enforcing per-target cooldown and daily cap, and a per-IP hourly cap.
 * The target is locked with a transaction-scoped advisory lock so concurrent requests cannot both pass the cooldown.
 */
async function issueVerificationCode(db, { channel, target, purpose, ip, timestamp, cooldownCode, cooldownMessage }) {
  const code = String(randomInt(0, 1_000_000)).padStart(6, '0');
  const expires = timestamp + SMS_CODE_TTL_MS;
  await transaction(db, async client => {
    await client.query('SELECT pg_advisory_xact_lock(hashtext($1))', [`verify:${channel}:${target}`]);
    const stats = await one(client, `
      SELECT
        COUNT(*) FILTER (WHERE phone = $1 AND created_at > $3)::int AS recent,
        COUNT(*) FILTER (WHERE phone = $1 AND created_at > $4)::int AS daily,
        COUNT(*) FILTER (WHERE source_ip = $2 AND created_at > $5)::int AS "ipHourly"
      FROM sms_verifications WHERE channel = $6 AND (phone = $1 OR source_ip = $2) AND created_at > $4
    `, [target, ip, timestamp - SMS_RESEND_COOLDOWN_MS, timestamp - DAY_MS, timestamp - HOUR_MS, channel]);
    if (stats.recent) throw issue(429, cooldownCode, cooldownMessage);
    if (stats.daily >= SMS_DAILY_PER_PHONE || stats.ipHourly >= SMS_HOURLY_PER_IP) {
      throw issue(429, 'VERIFICATION_QUOTA_EXCEEDED', '验证码发送次数已达上限，请稍后再试');
    }
    await client.query(`
      INSERT INTO sms_verifications (id, phone, purpose, code_hash, source_ip, created_at, expires, channel)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
    `, [randomUUID(), target, purpose, hash(code), ip, timestamp, expires, channel]);
  });
  return { code, expires };
}

export default async function directAuthRoutes(app) {
  const { db, now, secrets } = app.desk;
  const tags = ['account'];

  app.get('/v1/auth/options', {
    schema: {
      tags,
      summary: 'Available direct sign-in and sign-up methods (email, phone, SMS availability)',
      description: 'When emailCodeRequired is true, request an email code before registering with an email address. smsEnabled indicates the equivalent requirement for phone sign-up.',
      security: [],
    },
  }, async () => ({
    allowSelfSignup: app.desk.allowSelfSignup,
    emailPassword: true,
    phonePassword: true,
    emailCodeRequired: emailRequired(app),
    smsEnabled: smsRequired(app),
    smsProvider: app.desk.sms?.mode ?? 'disabled',
  }));

  app.post('/v1/auth/sms/send', {
    config: { rateLimit: smsSendLimit, invalidMessage: '请输入有效的手机号' },
    schema: {
      tags,
      summary: 'Send a 6-digit SMS verification code for phone registration or sign-in',
      security: [],
      body: {
        type: 'object',
        required: ['phone', 'purpose'],
        additionalProperties: false,
        properties: {
          phone: { type: 'string', minLength: 7, maxLength: 32 },
          purpose: { type: 'string', enum: ['register', 'login'] },
        },
      },
    },
  }, async request => {
    if (!app.desk.sms?.enabled) {
      throw issue(503, 'SMS_NOT_CONFIGURED', '短信验证码通道尚未配置密钥，请直接使用手机号或邮箱加密码注册/登录');
    }
    const phone = normalizePhone(request.body.phone);
    if (!phone) throw issue(400, 'INVALID_PHONE', '请输入有效的 11 位手机号（或 +国际区号）');
    const { purpose } = request.body;
    if (purpose === 'register' && !app.desk.allowSelfSignup) {
      throw issue(403, 'SELF_SIGNUP_DISABLED', '当前环境未开放自助注册');
    }

    const prefixes = app.desk.smsAllowedPrefixes ?? ['+86'];
    if (!prefixes.some(prefix => phone.startsWith(prefix))) {
      throw issue(400, 'SMS_REGION_UNSUPPORTED', '暂不支持向该国家或地区的手机号发送验证码');
    }
    const timestamp = now();
    if (purpose === 'login') {
      // Never spend an SMS on a number with no account (limits SMS pumping).
      const known = await one(db, 'SELECT 1 FROM users WHERE phone = $1 AND NOT disabled LIMIT 1', [phone]);
      if (!known) {
        throw app.desk.allowSelfSignup
          ? issue(404, 'ACCOUNT_NOT_FOUND', '该手机号尚未注册，请切换到「免费注册」创建账号')
          : issue(400, 'SMS_NOT_AVAILABLE', '无法向该手机号发送登录验证码');
      }
    }
    const { code, expires } = await issueVerificationCode(db, {
      channel: 'sms', target: phone, purpose, ip: request.ip, timestamp,
      cooldownCode: 'SMS_COOLDOWN', cooldownMessage: '验证码发送过于频繁，请 60 秒后再试',
    });

    await app.desk.sms.send({ phone, code, purpose });
    return { ok: true, expires };
  });

  app.post('/v1/auth/email/send', {
    config: { rateLimit: emailSendLimit, invalidMessage: '请输入有效的邮箱地址' },
    schema: {
      tags,
      summary: 'Send a 6-digit verification code to an email address for direct registration',
      security: [],
      body: {
        type: 'object',
        required: ['email'],
        additionalProperties: false,
        properties: {
          email: { type: 'string', minLength: 3, maxLength: 254 },
          purpose: { type: 'string', enum: ['register'] },
        },
      },
    },
  }, async request => {
    if (!emailRequired(app)) {
      throw issue(503, 'EMAIL_NOT_CONFIGURED', '邮件通道尚未配置，可直接使用邮箱加密码注册');
    }
    if (!app.desk.allowSelfSignup) throw issue(403, 'SELF_SIGNUP_DISABLED', '当前环境未开放自助注册');
    const parsed = parseDirectAccount(request.body.email);
    if (parsed.kind !== 'email') throw issue(400, 'INVALID_ACCOUNT', '请输入有效的邮箱地址');
    const timestamp = now();
    const { code, expires } = await issueVerificationCode(db, {
      channel: 'email', target: parsed.email, purpose: 'register', ip: request.ip, timestamp,
      cooldownCode: 'EMAIL_COOLDOWN', cooldownMessage: '验证码发送过于频繁，请 60 秒后再试',
    });
    const product = escapeHtml(app.desk.productName ?? 'Desk Remote');
    await app.desk.mailer.send({
      to: parsed.email,
      subject: `${app.desk.productName ?? 'Desk Remote'} 注册验证码`,
      text: `您的注册验证码是 ${code}，5 分钟内有效。如非本人操作请忽略本邮件。`,
      html: `<p>您正在注册 ${product}。</p><p>验证码：<strong>${code}</strong>（5 分钟内有效）</p><p>如非本人操作请忽略本邮件。</p>`,
      category: 'signup-code',
    });
    return { ok: true, expires };
  });

  app.post('/v1/auth/direct/register', {
    config: { rateLimit: directAuthLimit, invalidMessage: '请输入有效的手机号或邮箱，以及至少 8 位的登录密码' },
    schema: {
      tags,
      summary: 'One-step email or phone registration (auto-creates personal workspace and optionally binds native client)',
      security: [],
      body: {
        type: 'object',
        required: ['account', 'password'],
        additionalProperties: false,
        properties: {
          account: { type: 'string', minLength: 3, maxLength: 254 },
          password: { type: 'string', minLength: 8, maxLength: 200 },
          name: { type: 'string', maxLength: 100 },
          smsCode: codeProperty,
          emailCode: codeProperty,
          controllerName: { type: 'string', minLength: 1, maxLength: 100 },
          installationId: installationIdProperty,
          bindHost: { type: 'boolean' },
        },
      },
    },
  }, async (request, reply) => {
    if (!app.desk.allowSelfSignup) {
      throw issue(403, 'SELF_SIGNUP_DISABLED', '当前环境未开放自助注册，请联系管理员开通账号');
    }
    const parsed = parseDirectAccount(request.body.account);
    const problem = passwordProblem(request.body.password);
    if (problem) throw issue(400, 'WEAK_PASSWORD', problem);

    const displayName = request.body.name?.trim()
      ? request.body.name.trim()
      : parsed.defaultName;
    if (!validName(displayName)) {
      throw issue(400, 'INVALID_REQUEST', '请输入有效的昵称或姓名');
    }
    if (request.body.controllerName && !validName(request.body.controllerName)) {
      throw issue(400, 'INVALID_REQUEST', '控制端设备名称无效');
    }

    // An account identifier must be proven before it is claimed whenever a channel to prove it is configured.
    if (parsed.kind === 'phone' && smsRequired(app) && !request.body.smsCode) {
      throw issue(400, 'SMS_CODE_REQUIRED', '请先获取并填写短信验证码');
    }
    if (parsed.kind === 'email' && emailRequired(app) && !request.body.emailCode) {
      throw issue(400, 'EMAIL_CODE_REQUIRED', '请先获取并填写邮箱验证码');
    }

    const passwordHash = await hashPassword(request.body.password);
    const timestamp = now();
    const channel = parsed.kind === 'phone' ? 'sms' : 'email';
    const submittedCode = parsed.kind === 'phone' ? request.body.smsCode : request.body.emailCode;
    const verificationId = submittedCode
      ? await checkVerificationCode(db, {
        channel, target: parsed.kind === 'phone' ? parsed.phone : parsed.email, purpose: 'register',
        code: submittedCode, timestamp,
      })
      : null;

    try {
      const result = await transaction(db, async client => {
        // Serialise registrations of the same identifier: the uniqueness check below is otherwise check-then-insert
        // across different (new) organizations, which no unique index covers.
        await client.query('SELECT pg_advisory_xact_lock(hashtext($1))', [`direct-account:${parsed.email}`]);
        if (verificationId) await consumeVerificationCode(client, { id: verificationId, channel });

        // Reject duplicate direct account registration cleanly so email/phone uniquely identifies the person.
        const existing = parsed.kind === 'phone'
          ? await one(client, 'SELECT id FROM users WHERE phone = $1 OR LOWER(email) = $2 LIMIT 1', [parsed.phone, parsed.email])
          : await one(client, 'SELECT id FROM users WHERE LOWER(email) = $1 LIMIT 1', [parsed.email]);
        if (existing) {
          throw issue(409, 'ACCOUNT_EXISTS', parsed.kind === 'phone'
            ? '该手机号已注册，请切换到「账号登录」直接登录'
            : '该邮箱已注册，请切换到「账号登录」直接登录');
        }

        let slug = '';
        for (let i = 0; i < 6; i += 1) {
          const candidate = `u-${randomBytes(5).toString('hex')}`;
          if (!await one(client, 'SELECT 1 FROM organizations WHERE slug = $1', [candidate])) {
            slug = candidate;
            break;
          }
        }
        if (!slug) throw issue(500, 'INTERNAL_ERROR', '无法生成个人工作空间标识，请重试');

        const orgId = randomUUID();
        const userId = randomUUID();
        const workspaceName = `${displayName} 的空间`.slice(0, 100);
        const billingEmail = parsed.kind === 'email' ? parsed.email : null;

        // Consumer workspaces use the free personal plan, which never expires. Organization signups
        // (`/v1/public/signup`) keep the enterprise trial.
        await client.query(`
          INSERT INTO organizations (
            id, name, slug, plan, billing_status, expires_at, grace_until, billing_email, created_at
          ) VALUES ($1, $2, $3, $4, 'active', NULL, NULL, $5, $6)
        `, [orgId, workspaceName, slug, PERSONAL_PLAN, billingEmail, timestamp]);

        await client.query(`
          INSERT INTO users (id, org_id, email, phone, name, role, password_hash, created_at)
          VALUES ($1, $2, $3, $4, $5, 'owner', $6, $7)
        `, [userId, orgId, parsed.email, parsed.phone, displayName, passwordHash, timestamp]);

        const web = await startWebSession(app, request, reply, client, {
          user: { id: userId },
          method: 'password',
          restricted: false,
        });

        const clientAccess = await provisionClientAccess(client, app, request, {
          orgId,
          userId,
          controllerName: request.body.controllerName ?? null,
          installationId: request.body.installationId ?? null,
          bindHost: Boolean(request.body.bindHost),
          timestamp,
        });

        await audit(client, timestamp, {
          orgId,
          actorType: 'user',
          actorId: userId,
          action: 'auth.direct-register',
          targetType: 'user',
          targetId: userId,
          ip: request.ip,
          detail: { kind: parsed.kind, controllerBound: Boolean(clientAccess.controller) },
        });

        return {
          ...web,
          user: {
            id: userId,
            email: publicDisplayEmail(parsed.email),
            phone: parsed.phone,
            name: displayName,
            role: 'owner',
          },
          organization: { id: orgId, name: workspaceName, slug, plan: PERSONAL_PLAN },
          ...clientAccess,
        };
      });

      if (result.controller) await app.desk.publishPolicy();
      return result;
    } catch (error) {
      if (isUniqueViolation(error)) {
        throw issue(409, 'ACCOUNT_EXISTS', '该手机号或邮箱已注册，请直接登录');
      }
      throw error;
    }
  });

  app.post('/v1/auth/direct/login', {
    config: { rateLimit: directAuthLimit, invalidMessage: '请输入手机号或邮箱以及登录密码（或短信验证码）' },
    schema: {
      tags,
      summary: 'Direct email or phone sign-in without organization slug (supports web cookie and native client controller provisioning)',
      security: [],
      body: {
        type: 'object',
        required: ['account'],
        additionalProperties: false,
        properties: {
          account: { type: 'string', minLength: 3, maxLength: 254 },
          password: { type: 'string', minLength: 1, maxLength: 200 },
          smsCode: codeProperty,
          totp: codeProperty,
          organization: slugProperty,
          controllerName: { type: 'string', minLength: 1, maxLength: 100 },
          installationId: installationIdProperty,
          bindHost: { type: 'boolean' },
        },
      },
    },
  }, async (request, reply) => {
    const { password, smsCode, totp, organization, controllerName, installationId, bindHost } = request.body;
    if (!password && !smsCode) {
      throw issue(400, 'INVALID_REQUEST', '请输入登录密码或短信验证码');
    }
    if (controllerName && !validName(controllerName)) {
      throw issue(400, 'INVALID_REQUEST', '控制端设备名称无效');
    }

    const parsed = parseDirectAccount(request.body.account);
    if (smsCode && parsed.kind !== 'phone') {
      throw issue(400, 'INVALID_REQUEST', '短信验证码登录仅支持手机号');
    }

    const timestamp = now();
    // Prove possession of the phone before revealing anything about its accounts (e.g. organization lists).
    const smsVerificationId = smsCode
      ? await checkVerificationCode(db, { channel: 'sms', target: parsed.phone, purpose: 'login', code: smsCode, timestamp })
      : null;
    const candidates = await all(db, `
      SELECT u.*, o.slug AS org_slug, o.name AS org_name, o.require_totp AS org_require_totp, o.disabled AS org_disabled
      FROM users u JOIN organizations o ON o.id = u.org_id
      WHERE (${parsed.kind === 'phone' ? 'u.phone = $1 OR LOWER(u.email) = $2' : 'LOWER(u.email) = $1'})
        ${organization ? `AND o.slug = $${parsed.kind === 'phone' ? 3 : 2}` : ''}
      ORDER BY u.created_at ASC
    `, parsed.kind === 'phone'
      ? (organization ? [parsed.phone, parsed.email, organization] : [parsed.phone, parsed.email])
      : (organization ? [parsed.email, organization] : [parsed.email]));

    const activeCandidates = candidates.filter(row => !row.disabled && !row.org_disabled);
    for (const row of activeCandidates) {
      if (row.locked_until > timestamp) {
        throw issue(423, 'ACCOUNT_LOCKED', '尝试次数过多，账号已临时锁定，请 15 分钟后再试');
      }
    }

    const unregisteredMessage = parsed.kind === 'phone'
      ? '该手机号尚未注册，请切换到「免费注册」创建账号'
      : '该邮箱尚未注册，请切换到「免费注册」创建账号';

    let matchedUser = null;
    if (smsCode) {
      if (!candidates.length) {
        throw app.desk.allowSelfSignup
          ? issue(404, 'ACCOUNT_NOT_FOUND', unregisteredMessage)
          : issue(401, 'BAD_LOGIN', '账号或验证码错误');
      }
      if (!activeCandidates.length) {
        throw issue(403, 'ACCOUNT_DISABLED', '该账号已被停用，请联系管理员');
      }
      if (activeCandidates.length > 1 && !organization) {
        throw issue(409, 'MULTIPLE_ORGANIZATIONS', '该手机号关联了多个企业组织，请选择要登录的组织', {
          organizations: activeCandidates.map(c => ({ slug: c.org_slug, name: c.org_name })),
        });
      }
      matchedUser = activeCandidates[0];
    } else {
      if (!candidates.length) {
        await verifyPassword(password, dummyPasswordHash);
        throw app.desk.allowSelfSignup
          ? issue(404, 'ACCOUNT_NOT_FOUND', unregisteredMessage)
          : issue(401, 'BAD_LOGIN', '账号或密码错误');
      }
      if (!activeCandidates.length) {
        await verifyPassword(password, dummyPasswordHash);
        throw issue(403, 'ACCOUNT_DISABLED', '该账号已被停用，请联系管理员');
      }
      const verified = [];
      for (const candidate of activeCandidates) {
        if (candidate.password_hash && await verifyPassword(password, candidate.password_hash)) {
          verified.push(candidate);
        }
      }
      if (!verified.length) {
        for (const candidate of activeCandidates) {
          await db.query(`
            UPDATE users SET failed_logins = failed_logins + 1,
              locked_until = CASE WHEN failed_logins + 1 >= $2 THEN $3::bigint ELSE locked_until END
            WHERE id = $1
          `, [candidate.id, maxFailedLogins, timestamp + durations.loginLock]);
          await audit(db, timestamp, {
            orgId: candidate.org_id,
            actorType: 'user',
            actorId: candidate.id,
            action: 'auth.login-failed',
            ip: request.ip,
            detail: { account: parsed.kind === 'phone' ? parsed.phone : parsed.email, reason: 'password' },
          });
        }
        throw issue(401, 'BAD_LOGIN', '登录密码错误，请核对后重试');
      }
      if (verified.length > 1 && !organization) {
        throw issue(409, 'MULTIPLE_ORGANIZATIONS', '该账号在多个企业组织中可用，请选择要登录的组织标识', {
          organizations: verified.map(c => ({ slug: c.org_slug, name: c.org_name })),
        });
      }
      matchedUser = verified[0];
    }

    let step = null;
    if (matchedUser.totp_enabled) {
      if (!totp) throw issue(401, 'TOTP_REQUIRED', '请输入两步验证码');
      step = verifyTotp(secrets.open(matchedUser.totp_secret), totp, timestamp, matchedUser.totp_last_step);
      if (step === null) {
        await db.query(`
          UPDATE users SET failed_logins = failed_logins + 1,
            locked_until = CASE WHEN failed_logins + 1 >= $2 THEN $3::bigint ELSE locked_until END
          WHERE id = $1
        `, [matchedUser.id, maxFailedLogins, timestamp + durations.loginLock]);
        await audit(db, timestamp, {
          orgId: matchedUser.org_id,
          actorType: 'user',
          actorId: matchedUser.id,
          action: 'auth.login-failed',
          ip: request.ip,
          detail: { reason: 'totp' },
        });
        throw issue(401, 'BAD_TOTP', '两步验证码错误或已使用');
      }
    }

    if (bindHost && !allowed(matchedUser.role, 'manage')) {
      throw issue(403, 'HOST_BIND_FORBIDDEN', '当前账号没有为组织登记被控设备的权限，请联系管理员');
    }

    const result = await transaction(db, async client => {
      if (smsVerificationId) await consumeVerificationCode(client, { id: smsVerificationId, channel: 'sms' });
      if (step !== null) await claimTotpStep(client, matchedUser.id, step);
      const restricted = Boolean(matchedUser.org_require_totp && !matchedUser.totp_enabled);
      const web = await startWebSession(app, request, reply, client, {
        user: matchedUser,
        method: smsCode ? 'sms' : 'password',
        restricted,
      });

      const clientAccess = (!restricted && (controllerName || bindHost))
        ? await provisionClientAccess(client, app, request, {
          orgId: matchedUser.org_id,
          userId: matchedUser.id,
          controllerName: controllerName ?? null,
          installationId: installationId ?? null,
          bindHost: Boolean(bindHost),
          timestamp,
        })
        : { controller: null, hostEnrollment: null };

      await audit(client, timestamp, {
        orgId: matchedUser.org_id,
        actorType: 'user',
        actorId: matchedUser.id,
        action: 'auth.login',
        ip: request.ip,
        detail: {
          method: smsCode ? 'sms' : 'password',
          totp: step !== null,
          controllerBound: Boolean(clientAccess.controller),
        },
      });

      return {
        ...web,
        user: {
          id: matchedUser.id,
          email: publicDisplayEmail(matchedUser.email),
          phone: matchedUser.phone,
          name: matchedUser.name,
          role: matchedUser.role,
        },
        organization: { id: matchedUser.org_id, name: matchedUser.org_name, slug: matchedUser.org_slug },
        ...clientAccess,
      };
    });

    if (result.controller) await app.desk.publishPolicy();
    return result;
  });
}
