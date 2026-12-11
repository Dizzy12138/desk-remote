import QRCode from 'qrcode';
import { userContext, sessionCookie, webSession } from '../auth.mjs';
import { audit } from '../audit.mjs';
import {
  dummyPasswordHash, hashPassword, newTotpSecret, passwordProblem, totpUri, verifyPassword, verifyTotp,
} from '../crypto.mjs';
import { one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';
import { durations, hash, token } from '../util.mjs';

const maxFailedLogins = 10;
const loginLimit = { max: 20, timeWindow: '1 minute' };
const slugProperty = { type: 'string', pattern: '^[a-z0-9](?:[a-z0-9-]{0,38}[a-z0-9])?$' };
const codeProperty = { type: 'string', pattern: '^\\d{6}$' };
const passwordProperty = { type: 'string', minLength: 1, maxLength: 200 };
const tokenProperty = { type: 'string', pattern: '^[A-Za-z0-9_-]{32,128}$' };

/**
 * Records `step` as the user's last used TOTP step, atomically. Fails when another request already used this or a
 * later step, so one code cannot sign in twice in a race.
 */
export async function claimTotpStep(client, userId, step) {
  const claimed = await client.query(`
    UPDATE users SET totp_last_step = $1 WHERE id = $2 AND (totp_last_step IS NULL OR totp_last_step < $1)
  `, [step, userId]);
  if (!claimed.rowCount) throw issue(401, 'BAD_TOTP', '两步验证码错误或已使用');
}

/** Starts a browser session for `user` and sets the session cookie. Returns the session summary. */
export async function startWebSession(app, request, reply, client, { user, method, restricted }) {
  const { now } = app.desk;
  const value = token();
  const csrf = token();
  const timestamp = now();
  await client.query(`
    INSERT INTO web_sessions (token_hash, user_id, csrf, method, restricted, source_ip, created_at, last_seen_at, expires_at)
    VALUES ($1, $2, $3, $4, $5, $6, $7, $7, $8)
  `, [hash(value), user.id, csrf, method, restricted, request.ip, timestamp, timestamp + durations.sessionAbsolute]);
  await client.query('UPDATE users SET failed_logins = 0, locked_until = NULL, last_login_at = $1 WHERE id = $2',
    [timestamp, user.id]);
  reply.setCookie(sessionCookie, value, {
    // Behind a TLS-terminating proxy without DESK_TRUST_PROXY the request looks like plain HTTP, so also honour
    // an https public URL.
    path: '/', httpOnly: true, sameSite: 'strict',
    secure: request.protocol === 'https' || Boolean(app.desk.publicUrl?.startsWith('https:')),
    maxAge: Math.floor(durations.sessionAbsolute / 1000),
  });
  return { csrf, restricted };
}

async function sessionSummary(app, context) {
  const org = await one(app.desk.db, `
    SELECT o.id, o.name, o.slug, o.require_totp AS "requireTotp", u.password_hash IS NOT NULL AS "hasPassword"
    FROM organizations o JOIN users u ON u.org_id = o.id WHERE u.id = $1
  `, [context.userId]);
  const { hasPassword, ...organization } = org;
  const displayEmail = typeof context.email === 'string' && context.email.endsWith('@phone.deskremote.local')
    ? null
    : context.email;
  return {
    user: { id: context.userId, email: displayEmail, phone: context.phone ?? null, name: context.name, role: context.role,
      totpEnabled: context.totpEnabled, hasPassword },
    organization, csrf: context.csrf, restricted: context.restricted, method: context.method,
  };
}

/** Sign-in, sign-out, password setup and two-factor authentication for people. */
export default async function accountRoutes(app) {
  const { db, now, secrets } = app.desk;
  const tags = ['account'];

  app.get('/v1/auth/organizations/:slug', {
    schema: { tags, summary: 'Public sign-in options for an organization', params: { type: 'object', properties: { slug: slugProperty } } },
  }, async request => {
    const org = await one(db, `
      SELECT o.name, o.slug, COALESCE(c.enabled, FALSE) AS sso FROM organizations o
      LEFT JOIN oidc_configs c ON c.org_id = o.id WHERE o.slug = $1 AND NOT o.disabled
    `, [request.params.slug]);
    if (!org) throw issue(404, 'ORGANIZATION_NOT_FOUND', '组织不存在');
    return org;
  });

  app.post('/v1/auth/login', {
    config: { rateLimit: loginLimit, invalidMessage: '请输入组织标识、邮箱和密码' },
    schema: {
      tags, summary: 'Sign in with email and password (and a TOTP code when enabled)',
      body: {
        type: 'object', required: ['organization', 'email', 'password'], additionalProperties: false,
        properties: { organization: slugProperty, email: { type: 'string', maxLength: 254 }, password: passwordProperty,
          totp: codeProperty },
      },
    },
  }, async (request, reply) => {
    const { organization, email, password, totp } = request.body;
    const timestamp = now();
    const org = await one(db, 'SELECT id, require_totp, disabled FROM organizations WHERE slug = $1', [organization]);
    const user = org && await one(db, 'SELECT * FROM users WHERE org_id = $1 AND email = $2',
      [org.id, email.trim().toLowerCase()]);
    if (user?.locked_until > timestamp) throw issue(423, 'ACCOUNT_LOCKED', '尝试次数过多，账号已临时锁定，请 15 分钟后再试');
    const passwordOK = await verifyPassword(password, user?.password_hash ?? dummyPasswordHash);
    const failure = async (code, message, reason) => {
      if (user) {
        await db.query(`
          UPDATE users SET failed_logins = failed_logins + 1,
            locked_until = CASE WHEN failed_logins + 1 >= $2 THEN $3::bigint ELSE locked_until END
          WHERE id = $1
        `, [user.id, maxFailedLogins, timestamp + durations.loginLock]);
      }
      await audit(db, timestamp, { orgId: org?.id ?? null, actorType: 'user', actorId: user?.id ?? null,
        action: 'auth.login-failed', ip: request.ip, detail: { email: email.trim().toLowerCase(), reason } });
      return issue(401, code, message);
    };
    if (!passwordOK || !user || user.disabled || org.disabled || !user.password_hash) {
      throw await failure('BAD_LOGIN', '账号或密码错误', 'password');
    }
    let step = null;
    if (user.totp_enabled) {
      if (!totp) throw issue(401, 'TOTP_REQUIRED', '请输入两步验证码');
      step = verifyTotp(secrets.open(user.totp_secret), totp, timestamp, user.totp_last_step);
      if (step === null) throw await failure('BAD_TOTP', '两步验证码错误或已使用', 'totp');
    }
    return transaction(db, async client => {
      if (step !== null) await claimTotpStep(client, user.id, step);
      const restricted = org.require_totp && !user.totp_enabled;
      const session = await startWebSession(app, request, reply, client, { user, method: 'password', restricted });
      await audit(client, timestamp, { orgId: org.id, actorType: 'user', actorId: user.id, action: 'auth.login',
        ip: request.ip, detail: { method: 'password', totp: step !== null } });
      return { ...session, user: { id: user.id, email: user.email, name: user.name, role: user.role } };
    });
  });

  app.get('/v1/auth/session', { schema: { tags, summary: 'Current browser session' } }, async request => {
    const context = await userContext(app, request, { allowRestricted: true });
    return sessionSummary(app, context);
  });

  app.post('/v1/auth/logout', { schema: { tags, summary: 'Sign out' } }, async (request, reply) => {
    const context = await webSession(app, request, { allowRestricted: true }).catch(() => null);
    if (context) {
      await db.query('DELETE FROM web_sessions WHERE token_hash = $1', [context.sessionHash]);
      await audit(db, now(), { orgId: context.orgId, actorType: 'user', actorId: context.userId, action: 'auth.logout',
        ip: request.ip });
    }
    reply.clearCookie(sessionCookie, { path: '/' });
    return { ok: true };
  });

  app.post('/v1/auth/setup/inspect', {
    config: { rateLimit: loginLimit, invalidMessage: '链接无效' },
    schema: { tags, summary: 'Look up a password setup link', body: { type: 'object', required: ['token'], properties: { token: tokenProperty } } },
  }, async request => {
    const row = await one(db, `
      SELECT u.email, u.name, o.name AS "organizationName", o.slug FROM user_setup_tokens t
      JOIN users u ON u.id = t.user_id JOIN organizations o ON o.id = u.org_id
      WHERE t.token_hash = $1 AND t.expires > $2 AND NOT u.disabled
    `, [hash(request.body.token), now()]);
    if (!row) throw issue(404, 'SETUP_LINK_INVALID', '设置链接无效或已过期，请联系管理员重新生成');
    return { email: row.email, name: row.name, organization: { name: row.organizationName, slug: row.slug } };
  });

  app.post('/v1/auth/setup', {
    config: { rateLimit: loginLimit, invalidMessage: '请设置有效的密码' },
    schema: {
      tags, summary: 'Set a password from a one-time setup link',
      body: { type: 'object', required: ['token', 'password'], properties: { token: tokenProperty, password: passwordProperty } },
    },
  }, async request => {
    const problem = passwordProblem(request.body.password);
    if (problem) throw issue(400, 'WEAK_PASSWORD', problem);
    const passwordHash = await hashPassword(request.body.password);
    return transaction(db, async client => {
      const row = await one(client, `
        DELETE FROM user_setup_tokens t USING users u
        WHERE t.token_hash = $1 AND t.expires > $2 AND u.id = t.user_id AND NOT u.disabled
        RETURNING u.id, u.org_id, u.email
      `, [hash(request.body.token), now()]);
      if (!row) throw issue(404, 'SETUP_LINK_INVALID', '设置链接无效或已过期，请联系管理员重新生成');
      await client.query('UPDATE users SET password_hash = $1, failed_logins = 0, locked_until = NULL WHERE id = $2',
        [passwordHash, row.id]);
      await client.query('DELETE FROM user_setup_tokens WHERE user_id = $1', [row.id]);
      await client.query('DELETE FROM web_sessions WHERE user_id = $1', [row.id]);
      await audit(client, now(), { orgId: row.org_id, actorType: 'user', actorId: row.id, action: 'auth.password-set',
        ip: request.ip });
      const org = await one(client, 'SELECT slug FROM organizations WHERE id = $1', [row.org_id]);
      return { email: row.email, organization: org.slug };
    });
  });

  app.post('/v1/auth/password', {
    // Bounds guessing of the current password from a hijacked browser session.
    config: { rateLimit: loginLimit, invalidMessage: '请输入当前密码和新密码' },
    schema: {
      tags, summary: 'Change my password (signs out my other sessions)',
      body: { type: 'object', required: ['current', 'next'], properties: { current: passwordProperty, next: passwordProperty } },
    },
  }, async request => {
    const context = await userContext(app, request, { allowRestricted: true });
    const user = await one(db, 'SELECT password_hash FROM users WHERE id = $1', [context.userId]);
    if (!user.password_hash || !await verifyPassword(request.body.current, user.password_hash)) {
      throw issue(403, 'BAD_PASSWORD', '当前密码错误');
    }
    const problem = passwordProblem(request.body.next);
    if (problem) throw issue(400, 'WEAK_PASSWORD', problem);
    const passwordHash = await hashPassword(request.body.next);
    await transaction(db, async client => {
      await client.query('UPDATE users SET password_hash = $1 WHERE id = $2', [passwordHash, context.userId]);
      await client.query('DELETE FROM web_sessions WHERE user_id = $1 AND token_hash <> $2', [context.userId, context.sessionHash]);
      await audit(client, now(), { orgId: context.orgId, actorType: 'user', actorId: context.userId,
        action: 'auth.password-change', ip: request.ip });
    });
    return { ok: true };
  });

  app.post('/v1/auth/totp/setup', { schema: { tags, summary: 'Begin two-factor enrollment (returns a new secret)' } },
    async request => {
      const context = await userContext(app, request, { allowRestricted: true });
      if (context.totpEnabled) throw issue(409, 'TOTP_ALREADY_ENABLED', '已启用两步验证');
      const secret = newTotpSecret();
      await db.query('UPDATE users SET totp_secret = $1 WHERE id = $2', [secrets.seal(secret), context.userId]);
      const uri = totpUri({ secret, account: context.email, issuer: app.desk.productName });
      const svg = await QRCode.toString(uri, { type: 'svg', margin: 1, errorCorrectionLevel: 'M' });
      return { secret, uri, qr: `data:image/svg+xml;base64,${Buffer.from(svg).toString('base64')}` };
    });

  app.post('/v1/auth/totp/enable', {
    config: { rateLimit: loginLimit, invalidMessage: '请输入 6 位验证码' },
    schema: { tags, summary: 'Confirm two-factor enrollment', body: { type: 'object', required: ['code'], properties: { code: codeProperty } } },
  }, async request => {
    const context = await userContext(app, request, { allowRestricted: true });
    const user = await one(db, 'SELECT totp_secret, totp_enabled FROM users WHERE id = $1', [context.userId]);
    if (user.totp_enabled) throw issue(409, 'TOTP_ALREADY_ENABLED', '已启用两步验证');
    if (!user.totp_secret) throw issue(409, 'TOTP_SETUP_REQUIRED', '请先生成两步验证密钥');
    const step = verifyTotp(secrets.open(user.totp_secret), request.body.code, now());
    if (step === null) throw issue(400, 'BAD_TOTP', '验证码错误，请确认手机时间准确');
    await transaction(db, async client => {
      await client.query('UPDATE users SET totp_enabled = TRUE, totp_last_step = $1 WHERE id = $2', [step, context.userId]);
      await client.query('UPDATE web_sessions SET restricted = FALSE WHERE user_id = $1', [context.userId]);
      await audit(client, now(), { orgId: context.orgId, actorType: 'user', actorId: context.userId,
        action: 'auth.totp-enable', ip: request.ip });
    });
    return { ok: true };
  });

  app.post('/v1/auth/totp/disable', {
    config: { rateLimit: loginLimit, invalidMessage: '请输入 6 位验证码' },
    schema: { tags, summary: 'Turn off two-factor authentication', body: { type: 'object', required: ['code'], properties: { code: codeProperty } } },
  }, async request => {
    const context = await userContext(app, request);
    const user = await one(db, `
      SELECT u.totp_secret, u.totp_enabled, u.totp_last_step, o.require_totp
      FROM users u JOIN organizations o ON o.id = u.org_id WHERE u.id = $1
    `, [context.userId]);
    if (!user.totp_enabled) throw issue(409, 'TOTP_NOT_ENABLED', '未启用两步验证');
    if (user.require_totp) throw issue(409, 'TOTP_REQUIRED_BY_ORGANIZATION', '组织要求启用两步验证，不能关闭');
    if (verifyTotp(secrets.open(user.totp_secret), request.body.code, now(), user.totp_last_step) === null) {
      throw issue(400, 'BAD_TOTP', '验证码错误或已使用');
    }
    await db.query('UPDATE users SET totp_enabled = FALSE, totp_secret = NULL, totp_last_step = NULL WHERE id = $1',
      [context.userId]);
    await audit(db, now(), { orgId: context.orgId, actorType: 'user', actorId: context.userId,
      action: 'auth.totp-disable', ip: request.ip });
    return { ok: true };
  });
}
