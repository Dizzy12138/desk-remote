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
export async function startServer(context, { network = null, now = Date.now, adminKey = admin } = {}) {
  const name = `desk_test_${randomBytes(6).toString('hex')}`;
  await withMaintenance(client => client.query(`CREATE DATABASE ${name}`));
  const url = new URL(baseUrl);
  url.pathname = `/${name}`;
  const app = await createDeskServer({ databaseUrl: url.toString(), adminKey, network, now, sweepInterval: 3_600_000 });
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
  return { app, base, request };
}
