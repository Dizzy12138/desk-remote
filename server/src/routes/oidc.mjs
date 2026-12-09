import { adminContext } from '../auth.mjs';
import { adminActor, audit } from '../audit.mjs';
import { one, transaction } from '../db.mjs';
import { DeskError, issue } from '../errors.mjs';
import { assertSafeUrl } from '../providers/oidc.mjs';
import { assertPlanFeature } from '../services/billing.mjs';
import { durations } from '../util.mjs';
import { startWebSession } from './account.mjs';
import { insertUser, normalizeEmail } from './users.mjs';

const slugParams = { type: 'object', required: ['slug'], properties: { slug: { type: 'string', pattern: '^[a-z0-9](?:[a-z0-9-]{0,38}[a-z0-9])?$' } } };
const returnPattern = /^[A-Za-z0-9=_-]{0,64}$/;

/** Single sign-on with OpenID Connect, configured per organization. */
export default async function oidcRoutes(app) {
  const { db, now, secrets, oidc } = app.desk;
  const tags = ['sso'];
  const redirectUri = request => `${app.desk.publicUrl ?? `${request.protocol}://${request.host}`}/v1/auth/oidc/callback`;

  app.get('/v1/auth/oidc/:slug/start', {
    schema: {
      tags, summary: 'Begin single sign-on (redirects to the identity provider)', params: slugParams,
      querystring: { type: 'object', properties: { return: { type: 'string', maxLength: 64 } } },
    },
  }, async (request, reply) => {
    const config = await one(db, `
      SELECT c.*, o.id AS org FROM organizations o JOIN oidc_configs c ON c.org_id = o.id
      WHERE o.slug = $1 AND NOT o.disabled AND c.enabled
    `, [request.params.slug]);
    if (!config) return reply.redirect('/admin#sso-error=SSO_NOT_CONFIGURED');
    const returnTo = returnPattern.test(request.query.return ?? '') ? request.query.return ?? '' : '';
    try {
      const uri = redirectUri(request);
      const start = await oidc.authorization({ issuer: config.issuer, clientId: config.client_id, redirectUri: uri });
      await db.query('DELETE FROM oidc_states WHERE expires <= $1', [now()]);
      await db.query(`
        INSERT INTO oidc_states (state, org_id, nonce, code_verifier, redirect_uri, return_to, expires)
        VALUES ($1, $2, $3, $4, $5, $6, $7)
      `, [start.state, config.org, start.nonce, start.codeVerifier, uri, returnTo, now() + durations.oidcState]);
      return reply.redirect(start.url);
    } catch (error) {
      request.log.warn({ err: error }, 'oidc start failed');
      return reply.redirect(`/admin#sso-error=${error instanceof DeskError ? error.code : 'OIDC_PROVIDER_ERROR'}`);
    }
  });

  app.get('/v1/auth/oidc/callback', {
    schema: {
      tags, summary: 'Single sign-on callback',
      querystring: { type: 'object', properties: { code: { type: 'string', maxLength: 4096 }, state: { type: 'string', maxLength: 128 },
        error: { type: 'string', maxLength: 200 } } },
    },
  }, async (request, reply) => {
    const { code, state, error: providerError } = request.query;
    let orgId = null;
    try {
      const flow = state && await one(db, 'DELETE FROM oidc_states WHERE state = $1 AND expires > $2 RETURNING *', [state, now()]);
      if (!flow) throw issue(400, 'SSO_STATE_INVALID', '登录已过期，请重新发起');
      orgId = flow.org_id;
      if (providerError || !code) throw issue(401, 'SSO_CANCELLED', '身份提供方未完成登录');
      const config = await one(db, 'SELECT * FROM oidc_configs WHERE org_id = $1 AND enabled', [flow.org_id]);
      if (!config) throw issue(400, 'SSO_NOT_CONFIGURED', '组织未启用单点登录');
      const claims = await oidc.complete({
        issuer: config.issuer, clientId: config.client_id, clientSecret: secrets.open(config.client_secret),
        redirectUri: flow.redirect_uri, code, codeVerifier: flow.code_verifier, nonce: flow.nonce,
      });
      const email = normalizeEmail(claims.email);
      // Linking by email is only safe for an email the provider asserts it verified; a missing claim is not proof.
      if (!email || claims.email_verified !== true) throw issue(403, 'SSO_EMAIL_MISSING', '身份提供方没有提供已验证的邮箱');
      const domain = email.split('@')[1];
      if (config.allowed_domains.length && !config.allowed_domains.includes(domain)) {
        throw issue(403, 'SSO_DOMAIN_NOT_ALLOWED', '该邮箱域名不允许登录此组织');
      }
      await transaction(db, async client => {
        let user = await one(client, 'SELECT * FROM users WHERE org_id = $1 AND oidc_subject = $2 FOR UPDATE', [flow.org_id, claims.sub])
          ?? await one(client, 'SELECT * FROM users WHERE org_id = $1 AND email = $2 FOR UPDATE', [flow.org_id, email]);
        if (user && user.oidc_subject && user.oidc_subject !== claims.sub) {
          throw issue(403, 'SSO_ACCOUNT_MISMATCH', '该邮箱已绑定其他单点登录账号');
        }
        if (!user) {
          if (!config.auto_create_role) throw issue(403, 'SSO_NOT_INVITED', '你还没有被邀请加入此组织');
          const name = typeof claims.name === 'string' && claims.name.trim() ? claims.name.trim().slice(0, 100) : email;
          const id = await insertUser(client, { orgId: flow.org_id, email, name, role: config.auto_create_role,
            oidcSubject: claims.sub }, now());
          await audit(client, now(), { orgId: flow.org_id, actorType: 'user', actorId: id, action: 'user.create-sso',
            targetType: 'user', targetId: id, ip: request.ip, detail: { email, role: config.auto_create_role } });
          user = await one(client, 'SELECT * FROM users WHERE id = $1', [id]);
        } else if (!user.oidc_subject) {
          // Never silently bind an identity-provider account to a privileged local account; owners and admins link
          // SSO from their own signed-in session instead.
          if (['owner', 'admin'].includes(user.role)) {
            throw issue(403, 'SSO_LINK_REQUIRES_CONFIRMATION', '管理员账号需先用密码登录后再绑定单点登录');
          }
          await client.query('UPDATE users SET oidc_subject = $1 WHERE id = $2', [claims.sub, user.id]);
        }
        if (user.disabled) throw issue(403, 'USER_DISABLED', '账号已暂停');
        // The identity provider is responsible for multi-factor authentication on this path.
        await startWebSession(app, request, reply, client, { user, method: 'oidc', restricted: false });
        await audit(client, now(), { orgId: flow.org_id, actorType: 'user', actorId: user.id, action: 'auth.login',
          ip: request.ip, detail: { method: 'oidc' } });
      });
      return reply.redirect(`/admin#${flow.return_to ?? ''}`);
    } catch (error) {
      const failure = error instanceof DeskError ? error.code : 'OIDC_PROVIDER_ERROR';
      if (!(error instanceof DeskError)) request.log.warn({ err: error }, 'oidc callback failed');
      if (orgId) {
        await audit(db, now(), { orgId, actorType: 'user', action: 'auth.login-failed', ip: request.ip,
          detail: { method: 'oidc', reason: failure } }).catch(() => {});
      }
      return reply.redirect(`/admin#sso-error=${failure}`);
    }
  });

  app.get('/v1/admin/sso', { schema: { tags, summary: 'Single sign-on settings' } }, async request => {
    const context = await adminContext(app, request, 'settings');
    const config = await one(db, `
      SELECT enabled, issuer, client_id AS "clientId", allowed_domains AS "allowedDomains", auto_create_role AS "autoCreateRole",
             updated_at AS "updatedAt"
      FROM oidc_configs WHERE org_id = $1
    `, [context.orgId]);
    return { config: config ?? null, redirectUri: redirectUri(request) };
  });

  app.put('/v1/admin/sso', {
    config: { invalidMessage: '请填写身份提供方地址、Client ID 和 Client Secret' },
    schema: {
      tags, summary: 'Configure OpenID Connect single sign-on',
      body: {
        type: 'object', required: ['issuer', 'clientId'], additionalProperties: false,
        properties: {
          enabled: { type: 'boolean' },
          issuer: { type: 'string', minLength: 8, maxLength: 300 },
          clientId: { type: 'string', minLength: 1, maxLength: 300 },
          clientSecret: { type: 'string', minLength: 1, maxLength: 1000 },
          allowedDomains: { type: 'array', maxItems: 20, items: { type: 'string', pattern: '^[a-z0-9.-]{3,190}$' } },
          autoCreateRole: { type: ['string', 'null'], enum: ['member', 'auditor', 'operator', null] },
        },
      },
    },
  }, async request => {
    const context = await adminContext(app, request, 'sso');
    const { enabled = true, issuer, clientId, clientSecret, allowedDomains = [], autoCreateRole = null } = request.body;
    // Check the plan before any outbound request, even when saving a disabled configuration.
    await assertPlanFeature(db, context.orgId, 'sso', '企业单点登录 (SSO)', now());
    await assertSafeUrl(issuer, { allowPrivate: app.desk.oidcAllowPrivate });
    try {
      await oidc.discover(issuer);
    } catch (error) {
      // Do not echo provider status codes or bodies back: they turn this endpoint into a network scanner.
      if (app.desk.oidcAllowPrivate) throw error;
      throw issue(502, 'OIDC_PROVIDER_ERROR', '无法从该地址读取 OpenID Connect 配置，请核对身份提供方地址');
    }
    await transaction(db, async client => {
      const existing = await one(client, 'SELECT client_secret FROM oidc_configs WHERE org_id = $1 FOR UPDATE', [context.orgId]);
      if (!existing && !clientSecret) throw issue(400, 'INVALID_REQUEST', '首次配置需要填写 Client Secret');
      const sealed = clientSecret ? secrets.seal(clientSecret) : existing.client_secret;
      await client.query(`
        INSERT INTO oidc_configs (org_id, enabled, issuer, client_id, client_secret, allowed_domains, auto_create_role, updated_at)
        VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
        ON CONFLICT (org_id) DO UPDATE SET enabled = excluded.enabled, issuer = excluded.issuer, client_id = excluded.client_id,
          client_secret = excluded.client_secret, allowed_domains = excluded.allowed_domains,
          auto_create_role = excluded.auto_create_role, updated_at = excluded.updated_at
      `, [context.orgId, enabled, issuer, clientId, sealed, [...new Set(allowedDomains)], autoCreateRole, now()]);
      await audit(client, now(), { ...adminActor(context, request), action: 'sso.update', targetType: 'organization',
        targetId: context.orgId, detail: { enabled, issuer, clientId, allowedDomains, autoCreateRole, secretChanged: Boolean(clientSecret) } });
    });
    return { ok: true };
  });

  app.delete('/v1/admin/sso', { schema: { tags, summary: 'Remove single sign-on settings' } }, async request => {
    const context = await adminContext(app, request, 'sso');
    await db.query('DELETE FROM oidc_configs WHERE org_id = $1', [context.orgId]);
    await audit(db, now(), { ...adminActor(context, request), action: 'sso.delete', targetType: 'organization', targetId: context.orgId });
    return { ok: true };
  });
}
