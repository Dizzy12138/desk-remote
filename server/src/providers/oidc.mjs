// Generic OpenID Connect (authorization code + PKCE). Works with Azure AD / Entra ID, Okta, Google Workspace,
// Keycloak, Authing and other standards-compliant providers.
import { createHash, randomBytes } from 'node:crypto';
import { lookup } from 'node:dns/promises';
import { isIP } from 'node:net';
import { createRemoteJWKSet, jwtVerify } from 'jose';
import { issue } from '../errors.mjs';

const discoveryTtl = 10 * 60_000;

function privateAddress(address) {
  if (isIP(address) === 4) {
    const [a, b] = address.split('.').map(Number);
    return a === 10 || a === 127 || a === 0 || (a === 169 && b === 254) || (a === 172 && b >= 16 && b <= 31) ||
      (a === 192 && b === 168) || (a === 100 && b >= 64 && b <= 127) || a >= 224;
  }
  const lower = address.toLowerCase();
  return lower === '::1' || lower === '::' || lower.startsWith('fc') || lower.startsWith('fd') || lower.startsWith('fe80') ||
    lower.startsWith('::ffff:') && privateAddress(lower.slice(7));
}

/**
 * Organization administrators choose the issuer, so the server must not be steered into internal services.
 * Hosted deployments require HTTPS and public addresses; on-prem installs may allow private issuers.
 */
export async function assertSafeUrl(value, { allowPrivate }) {
  let url;
  try { url = new URL(value); } catch { throw issue(400, 'OIDC_ISSUER_INVALID', '身份提供方地址无效'); }
  if (allowPrivate) {
    if (!['https:', 'http:'].includes(url.protocol)) throw issue(400, 'OIDC_ISSUER_INVALID', '身份提供方地址无效');
    return url;
  }
  if (url.protocol !== 'https:') throw issue(400, 'OIDC_ISSUER_INVALID', '身份提供方地址必须使用 HTTPS');
  const host = url.hostname.replace(/^\[|\]$/g, '');
  const addresses = isIP(host) ? [host] : (await lookup(host, { all: true }).catch(() => [])).map(entry => entry.address);
  if (!addresses.length || addresses.some(privateAddress)) {
    throw issue(400, 'OIDC_ISSUER_INVALID', '身份提供方地址不可访问或指向内网');
  }
  return url;
}

export function createOidcClient({ allowPrivate = false, fetchImpl = fetch } = {}) {
  const discoveries = new Map();
  const keySets = new Map();

  async function getJson(url, init) {
    await assertSafeUrl(url, { allowPrivate });
    let response;
    try {
      response = await fetchImpl(url, { ...init, redirect: 'error', signal: AbortSignal.timeout(8_000) });
    } catch {
      throw issue(502, 'OIDC_PROVIDER_ERROR', '无法连接身份提供方');
    }
    if (!response.ok) throw issue(502, 'OIDC_PROVIDER_ERROR', `身份提供方返回错误（HTTP ${response.status}）`);
    return response.json();
  }

  async function discover(issuer) {
    const cached = discoveries.get(issuer);
    if (cached && cached.expires > Date.now()) return cached.value;
    const value = await getJson(`${issuer.replace(/\/$/, '')}/.well-known/openid-configuration`);
    if (value.issuer !== issuer || !value.authorization_endpoint || !value.token_endpoint || !value.jwks_uri) {
      throw issue(502, 'OIDC_PROVIDER_ERROR', '身份提供方配置不符合 OpenID Connect 规范（issuer 不一致或缺少端点）');
    }
    await Promise.all([value.authorization_endpoint, value.token_endpoint, value.jwks_uri]
      .map(endpoint => assertSafeUrl(endpoint, { allowPrivate })));
    discoveries.set(issuer, { value, expires: Date.now() + discoveryTtl });
    return value;
  }

  function keySet(jwksUri) {
    if (!keySets.has(jwksUri)) keySets.set(jwksUri, createRemoteJWKSet(new URL(jwksUri), { timeoutDuration: 8_000 }));
    return keySets.get(jwksUri);
  }

  return {
    discover,

    /** Builds the authorization redirect. Returns { url, state, nonce, codeVerifier }. */
    async authorization({ issuer, clientId, redirectUri }) {
      const metadata = await discover(issuer);
      const state = randomBytes(24).toString('base64url');
      const nonce = randomBytes(24).toString('base64url');
      const codeVerifier = randomBytes(32).toString('base64url');
      const url = new URL(metadata.authorization_endpoint);
      url.search = new URLSearchParams({
        response_type: 'code', client_id: clientId, redirect_uri: redirectUri, scope: 'openid email profile',
        state, nonce, code_challenge: createHash('sha256').update(codeVerifier).digest('base64url'),
        code_challenge_method: 'S256',
      }).toString();
      return { url: url.toString(), state, nonce, codeVerifier };
    },

    /** Exchanges the code and verifies the ID token. Returns its claims. */
    async complete({ issuer, clientId, clientSecret, redirectUri, code, codeVerifier, nonce }) {
      const metadata = await discover(issuer);
      const tokens = await getJson(metadata.token_endpoint, {
        method: 'POST',
        headers: { 'content-type': 'application/x-www-form-urlencoded', accept: 'application/json' },
        body: new URLSearchParams({
          grant_type: 'authorization_code', code, redirect_uri: redirectUri, client_id: clientId,
          client_secret: clientSecret, code_verifier: codeVerifier,
        }),
      });
      if (typeof tokens.id_token !== 'string') throw issue(502, 'OIDC_PROVIDER_ERROR', '身份提供方未返回 ID Token');
      let payload;
      try {
        ({ payload } = await jwtVerify(tokens.id_token, keySet(metadata.jwks_uri), {
          issuer, audience: clientId, clockTolerance: 60,
        }));
      } catch {
        throw issue(401, 'OIDC_TOKEN_INVALID', 'ID Token 校验失败');
      }
      if (payload.nonce !== nonce) throw issue(401, 'OIDC_TOKEN_INVALID', 'ID Token 校验失败');
      return payload;
    },
  };
}
