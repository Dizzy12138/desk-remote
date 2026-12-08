import assert from 'node:assert/strict';
import { createHash, randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { createServer } from 'node:http';
import test from 'node:test';
import { SignJWT, exportJWK, generateKeyPair } from 'jose';
import { assertSafeUrl } from '../src/providers/oidc.mjs';
import { activate, admin, browser, startServer } from './helpers.mjs';

/** A minimal OpenID Connect provider: discovery, JWKS and a token endpoint that checks PKCE. */
async function fakeProvider(context) {
  const { publicKey, privateKey } = await generateKeyPair('RS256');
  const jwk = { ...await exportJWK(publicKey), kid: 'k1', alg: 'RS256', use: 'sig' };
  const codes = new Map();
  const server = createServer(async (request, response) => {
    const url = new URL(request.url, issuer);
    const json = (status, body) => {
      response.writeHead(status, { 'content-type': 'application/json' });
      response.end(JSON.stringify(body));
    };
    if (url.pathname === '/.well-known/openid-configuration') {
      return json(200, { issuer, authorization_endpoint: `${issuer}/authorize`, token_endpoint: `${issuer}/token`,
        jwks_uri: `${issuer}/jwks` });
    }
    if (url.pathname === '/jwks') return json(200, { keys: [jwk] });
    if (url.pathname === '/token' && request.method === 'POST') {
      let body = '';
      for await (const chunk of request) body += chunk;
      const form = new URLSearchParams(body);
      const grant = codes.get(form.get('code'));
      codes.delete(form.get('code'));
      const challenge = createHash('sha256').update(form.get('code_verifier') ?? '').digest('base64url');
      if (!grant || form.get('client_secret') !== 'shh' || challenge !== grant.challenge ||
          form.get('redirect_uri') !== grant.redirectUri) {
        return json(400, { error: 'invalid_grant' });
      }
      const idToken = await new SignJWT({ nonce: grant.nonce, email: grant.email, email_verified: true, name: grant.name })
        .setProtectedHeader({ alg: 'RS256', kid: 'k1' }).setIssuer(issuer).setAudience(grant.audience ?? 'desk')
        .setSubject(grant.sub).setIssuedAt().setExpirationTime('5m').sign(privateKey);
      return json(200, { access_token: 'x', token_type: 'Bearer', id_token: idToken });
    }
    json(404, {});
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  context.after(() => new Promise(resolve => server.close(resolve)));
  const issuer = `http://127.0.0.1:${server.address().port}`;
  return {
    issuer,
    /** Simulates the user signing in at the provider; returns the callback query. */
    authorize(location, identity) {
      const url = new URL(location);
      assert.equal(url.origin, issuer);
      assert.equal(url.searchParams.get('code_challenge_method'), 'S256');
      const code = randomBytes(12).toString('hex');
      codes.set(code, { ...identity, nonce: url.searchParams.get('nonce'), challenge: url.searchParams.get('code_challenge'),
        redirectUri: url.searchParams.get('redirect_uri') });
      return `/v1/auth/oidc/callback?code=${code}&state=${url.searchParams.get('state')}`;
    },
  };
}

test('identity provider URLs must be public HTTPS unless private providers are allowed', async () => {
  await assert.rejects(assertSafeUrl('http://idp.example.com', { allowPrivate: false }), { code: 'OIDC_ISSUER_INVALID' });
  await assert.rejects(assertSafeUrl('https://127.0.0.1', { allowPrivate: false }), { code: 'OIDC_ISSUER_INVALID' });
  await assert.rejects(assertSafeUrl('https://10.1.2.3/realms/x', { allowPrivate: false }), { code: 'OIDC_ISSUER_INVALID' });
  await assert.rejects(assertSafeUrl('https://[::1]/', { allowPrivate: false }), { code: 'OIDC_ISSUER_INVALID' });
  await assert.rejects(assertSafeUrl('file:///etc/passwd', { allowPrivate: true }), { code: 'OIDC_ISSUER_INVALID' });
  assert.ok(await assertSafeUrl('https://8.8.8.8/', { allowPrivate: false }));
  assert.ok(await assertSafeUrl('http://keycloak.internal/realms/x', { allowPrivate: true }));
});

test('single sign-on with OpenID Connect', async context => {
  const idp = await fakeProvider(context);
  const { request, base } = await startServer(context, { oidcAllowPrivate: true });
  const org = (await request('POST', '/v1/platform/organizations', admin, {
    name: 'Acme', slug: 'acme', owner: { email: 'owner@acme.example', name: 'Owner' },
  })).data;
  const owner = await activate(base, 'acme', org.owner.setupToken, 'owner@acme.example');
  assert.equal((await request('GET', '/v1/auth/organizations/acme')).data.sso, false);

  const unreachable = await owner.call('PUT', '/v1/admin/sso', { issuer: 'http://127.0.0.1:1', clientId: 'desk', clientSecret: 'shh' });
  assert.equal(unreachable.status, 502);
  assert.equal(unreachable.data.code, 'OIDC_PROVIDER_ERROR');
  assert.equal((await owner.call('PUT', '/v1/admin/sso', { issuer: idp.issuer, clientId: 'desk' })).status, 400);
  const saved = await owner.call('PUT', '/v1/admin/sso', {
    issuer: idp.issuer, clientId: 'desk', clientSecret: 'shh', allowedDomains: ['acme.example'],
  });
  assert.equal(saved.status, 200, JSON.stringify(saved.data));
  const settings = (await owner.call('GET', '/v1/admin/sso')).data;
  assert.equal(settings.config.issuer, idp.issuer);
  assert.equal(settings.config.clientSecret, undefined);
  assert.equal(settings.redirectUri, `${base}/v1/auth/oidc/callback`);
  assert.equal((await request('GET', '/v1/auth/organizations/acme')).data.sso, true);

  async function signIn(identity, returnTo = '') {
    const client = browser(base);
    const start = await client.call('GET', `/v1/auth/oidc/acme/start?return=${encodeURIComponent(returnTo)}`);
    assert.equal(start.status, 302);
    const callback = idp.authorize(start.headers.get('location'), identity);
    const done = await client.call('GET', callback);
    assert.equal(done.status, 302);
    return { client, location: done.headers.get('location'), callback };
  }

  // Not invited and no automatic provisioning.
  const stranger = await signIn({ sub: 'u-1', email: 'new@acme.example', name: 'New' });
  assert.equal(stranger.location, '/admin#sso-error=SSO_NOT_INVITED');
  assert.equal(stranger.client.cookie, '');

  // An invited person (matched by email) signs in and is linked to the provider subject.
  const created = (await owner.call('POST', '/v1/admin/users', { email: 'wang@acme.example', name: 'Wang', role: 'operator' })).data;
  const wang = await signIn({ sub: 'u-2', email: 'Wang@Acme.example', name: 'Wang' }, 'approve=ABCD1234');
  assert.equal(wang.location, '/admin#approve=ABCD1234');
  const session = (await wang.client.refresh()).data;
  assert.equal(session.user.id, created.id);
  assert.equal(session.method, 'oidc');
  assert.equal((await wang.client.call('GET', '/v1/admin/devices')).status, 200);
  const users = (await owner.call('GET', '/v1/admin/users')).data;
  assert.equal(users.find(user => user.id === created.id).sso, true);

  // Replaying the callback fails; a different subject cannot take over the linked email.
  assert.equal((await browser(base).call('GET', wang.callback)).headers.get('location'), '/admin#sso-error=SSO_STATE_INVALID');
  assert.equal((await signIn({ sub: 'u-evil', email: 'wang@acme.example' })).location, '/admin#sso-error=SSO_ACCOUNT_MISMATCH');
  assert.equal((await signIn({ sub: 'u-3', email: 'x@other.example' })).location, '/admin#sso-error=SSO_DOMAIN_NOT_ALLOWED');
  assert.equal((await signIn({ sub: 'u-4', email: 'aud@acme.example', audience: 'someone-else' })).location,
    '/admin#sso-error=OIDC_TOKEN_INVALID');

  // Automatic provisioning creates members on first sign-in.
  await owner.call('PUT', '/v1/admin/sso', { issuer: idp.issuer, clientId: 'desk', allowedDomains: ['acme.example'], autoCreateRole: 'member' });
  const zhao = await signIn({ sub: 'u-5', email: 'zhao@acme.example', name: '赵' });
  assert.equal(zhao.location, '/admin#');
  const me = (await zhao.client.refresh()).data;
  assert.equal(me.user.role, 'member');
  assert.equal(me.user.name, '赵');
  assert.equal((await zhao.client.call('GET', '/v1/admin/devices')).status, 401);

  // Suspended people cannot sign in through the provider either.
  await owner.call('PATCH', `/v1/admin/users/${me.user.id}`, { disabled: true });
  assert.equal((await signIn({ sub: 'u-5', email: 'zhao@acme.example' })).location, '/admin#sso-error=USER_DISABLED');

  const { events } = (await owner.call('GET', '/v1/admin/audit?limit=500')).data;
  assert.ok(events.some(event => event.action === 'auth.login' && event.detail.method === 'oidc'));
  assert.ok(events.some(event => event.action === 'user.create-sso'));
  assert.ok(events.some(event => event.action === 'sso.update' && event.detail.clientSecret === undefined));
});
