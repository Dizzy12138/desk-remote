// Shared test harness: every test gets its own throwaway PostgreSQL database.
import { randomBytes } from 'node:crypto';
import pg from 'pg';
import { createDeskServer } from '../src/app.mjs';

export const admin = 'a'.repeat(32);
export const baseUrl = process.env.DESK_TEST_DATABASE_URL ?? 'postgres://desk:desk@127.0.0.1:5432/desk';

async function withMaintenance(work) {
  const client = new pg.Client({ connectionString: baseUrl });
  await client.connect();
  try { return await work(client); } finally { await client.end(); }
}

/**
 * Starts an API instance on a fresh database and an ephemeral port.
 * Returns `request(method, path, key, body) → { status, data }` plus the app and base URL.
 */
export async function startServer(context, { network = null, now = Date.now, adminKey = admin, ...options } = {}) {
  const name = `desk_test_${randomBytes(6).toString('hex')}`;
  await withMaintenance(client => client.query(`CREATE DATABASE ${name}`));
  const url = new URL(baseUrl);
  url.pathname = `/${name}`;
  const app = await createDeskServer({
    databaseUrl: url.toString(), adminKey, network, now, sweepInterval: 3_600_000, ...options,
  });
  await app.listen({ port: 0, host: '127.0.0.1' });
  context.after(async () => {
    await app.close();
    await withMaintenance(client => client.query(`DROP DATABASE IF EXISTS ${name} WITH (FORCE)`));
  });
  const base = `http://127.0.0.1:${app.server.address().port}`;

  async function request(method, path, key, body, headers = {}) {
    const all = { ...headers };
    if (key) all.authorization = `Bearer ${key}`;
    if (body) all['content-type'] = 'application/json';
    const response = await fetch(base + path, { method, headers: all, body: body && JSON.stringify(body) });
    const text = await response.text();
    return { status: response.status, data: text ? JSON.parse(text) : null };
  }
  return { app, base, request, databaseUrl: url.toString() };
}

/** A cookie-keeping client that behaves like the web console in a browser. */
export function browser(base) {
  let cookie = '';
  let csrf = '';
  async function call(method, path, body, { withCsrf = true } = {}) {
    const headers = {};
    if (cookie) headers.cookie = cookie;
    if (csrf && withCsrf && method !== 'GET') headers['x-desk-csrf'] = csrf;
    if (body) headers['content-type'] = 'application/json';
    const response = await fetch(base + path, { method, headers, body: body && JSON.stringify(body), redirect: 'manual' });
    for (const line of response.headers.getSetCookie()) {
      const [pair] = line.split(';');
      const index = pair.indexOf('=');
      if (pair.slice(0, index) === 'desk_session') cookie = pair.slice(index + 1) ? pair : '';
    }
    const text = await response.text();
    let data = null;
    try { data = text ? JSON.parse(text) : null; } catch { data = text; }
    return { status: response.status, data, headers: response.headers };
  }
  return {
    call,
    get cookie() { return cookie; },
    async login(organization, email, password, totp) {
      const result = await call('POST', '/v1/auth/login', { organization, email, password, ...(totp ? { totp } : {}) });
      if (result.status === 200) csrf = result.data.csrf;
      return result;
    },
    async refresh() {
      const result = await call('GET', '/v1/auth/session');
      if (result.status === 200) csrf = result.data.csrf;
      return result;
    },
  };
}

/** Accepts a password setup link and signs in. */
export async function activate(base, organization, setupToken, email, password = 'correct horse battery') {
  const client = browser(base);
  const setup = await client.call('POST', '/v1/auth/setup', { token: setupToken, password });
  if (setup.status !== 200) throw new Error(`setup failed: ${JSON.stringify(setup.data)}`);
  const login = await client.login(organization, email, password);
  if (login.status !== 200) throw new Error(`login failed: ${JSON.stringify(login.data)}`);
  return client;
}
