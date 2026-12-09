// Generic OpenID Connect (authorization code + PKCE). Works with Azure AD / Entra ID, Okta, Google Workspace,
// Keycloak, Authing and other standards-compliant providers.
import { createHash, randomBytes } from 'node:crypto';
import { lookup } from 'node:dns/promises';
import { request as httpsRequest } from 'node:https';
import { isIP } from 'node:net';
import { createRemoteJWKSet, customFetch, jwtVerify } from 'jose';
import { issue } from '../errors.mjs';

const discoveryTtl = 10 * 60_000;

/** Expands an IPv6 literal into eight 16-bit groups, or returns null. */
function ipv6Groups(address) {
  let text = address.toLowerCase().split('%')[0];
  const v4 = text.match(/(\d+\.\d+\.\d+\.\d+)$/);
  if (v4) {
    if (isIP(v4[1]) !== 4) return null;
    const [a, b, c, d] = v4[1].split('.').map(Number);
    text = `${text.slice(0, -v4[1].length)}${((a << 8) | b).toString(16)}:${((c << 8) | d).toString(16)}`;
  }
  const halves = text.split('::');
  if (halves.length > 2) return null;
  const head = halves[0] ? halves[0].split(':') : [];
  const tail = halves.length === 2 && halves[1] ? halves[1].split(':') : [];
  const missing = 8 - head.length - tail.length;
  if (halves.length === 1 ? missing !== 0 : missing < 1) return null;
  const groups = [...head, ...Array(halves.length === 2 ? missing : 0).fill('0'), ...tail].map(part => parseInt(part, 16));
  return groups.length === 8 && groups.every(group => Number.isInteger(group) && group >= 0 && group <= 0xffff) ? groups : null;
}

function privateIPv4(address) {
  const [a, b] = address.split('.').map(Number);
  return a === 10 || a === 127 || a === 0 || (a === 169 && b === 254) || (a === 172 && b >= 16 && b <= 31) ||
    (a === 192 && b === 168) || (a === 100 && b >= 64 && b <= 127) || (a === 192 && b === 0) ||
    (a === 198 && (b === 18 || b === 19)) || a >= 224;
}

/**
 * True for any address that is not public. IPv6 is allow-listed to global unicast (2000::/3) minus the ranges that
 * embed or tunnel IPv4 (6to4, Teredo) and documentation space; IPv4-mapped addresses are judged as IPv4.
 */
export function privateAddress(address) {
  if (isIP(address) === 4) return privateIPv4(address);
  const groups = ipv6Groups(address);
  if (!groups) return true;
  if (groups.slice(0, 5).every(group => group === 0) && groups[5] === 0xffff) {
    return privateIPv4(`${groups[6] >> 8}.${groups[6] & 0xff}.${groups[7] >> 8}.${groups[7] & 0xff}`);
  }
  if ((groups[0] & 0xe000) !== 0x2000) return true;
  if (groups[0] === 0x2002) return true;
  if (groups[0] === 0x2001 && (groups[1] === 0 || groups[1] === 0x0db8)) return true;
  return false;
}

/**
 * fetch() replacement that connects to the address it validated, so a DNS answer cannot change between the check
 * and the connection (DNS rebinding). HTTPS only; used when private issuers are not allowed.
 */
export async function pinnedFetch(input, init = {}) {
  const url = new URL(typeof input === 'string' || input instanceof URL ? input : input.url);
  if (url.protocol !== 'https:') throw new TypeError('pinnedFetch only supports HTTPS');
  const host = url.hostname.replace(/^\[|\]$/g, '');
  const entries = isIP(host) ? [{ address: host, family: isIP(host) }] : await lookup(host, { all: true });
  const target = entries.find(entry => !privateAddress(entry.address));
  if (!target || entries.some(entry => privateAddress(entry.address))) {
    throw new TypeError('identity provider address is not public');
  }
  const body = init.body == null ? null : Buffer.from(String(init.body));
  const headers = new Headers(init.headers ?? {});
  if (body) headers.set('content-length', String(body.length));
  return new Promise((resolve, reject) => {
    const request = httpsRequest(url, {
      method: init.method ?? 'GET',
      headers: Object.fromEntries(headers.entries()),
      servername: isIP(host) ? undefined : host,
      lookup: (_hostname, options, callback) => {
        if (options?.all) callback(null, [{ address: target.address, family: target.family }]);
        else callback(null, target.address, target.family);
      },
      signal: init.signal,
    }, response => {
      const chunks = [];
      let size = 0;
      response.on('data', chunk => {
        size += chunk.length;
        if (size > 1_000_000) {
          request.destroy(new Error('identity provider response too large'));
          return;
        }
        chunks.push(chunk);
      });
      response.on('end', () => {
        const status = response.statusCode ?? 502;
        if (init.redirect === 'error' && status >= 300 && status < 400) {
          reject(new TypeError('redirects are not allowed'));
          return;
        }
        const responseHeaders = new Headers();
        for (const [name, value] of Object.entries(response.headers)) {
          if (value != null) responseHeaders.set(name, Array.isArray(value) ? value.join(', ') : String(value));
        }
        resolve(new Response(Buffer.concat(chunks), { status, headers: responseHeaders }));
      });
      response.on('error', reject);
    });
    request.on('error', reject);
    if (body) request.write(body);
    request.end();
  });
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

export function createOidcClient({ allowPrivate = false, fetchImpl = null } = {}) {
  const transport = fetchImpl ?? (allowPrivate ? fetch : pinnedFetch);
  const discoveries = new Map();
  const keySets = new Map();

  async function getJson(url, init) {
    await assertSafeUrl(url, { allowPrivate });
    let response;
    try {
      response = await transport(url, { ...init, redirect: 'error', signal: AbortSignal.timeout(8_000) });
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
    if (!keySets.has(jwksUri)) {
      keySets.set(jwksUri, createRemoteJWKSet(new URL(jwksUri), {
        timeoutDuration: 8_000,
        // Key fetches go through the same address checks as discovery and token calls.
        [customFetch]: async (url, options) => {
          await assertSafeUrl(String(url), { allowPrivate });
          return transport(url, { ...options, redirect: 'error' });
        },
      }));
    }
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
