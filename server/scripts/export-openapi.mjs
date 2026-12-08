// Writes server/openapi.json from the route schemas.
// Uses a throwaway database on the server at DATABASE_URL (default: local development Postgres).
import { randomBytes } from 'node:crypto';
import { writeFile } from 'node:fs/promises';
import pg from 'pg';
import { createDeskServer } from '../src/app.mjs';

const baseUrl = process.env.DATABASE_URL ?? 'postgres://desk:desk@127.0.0.1:5432/desk';
const name = `desk_openapi_${randomBytes(6).toString('hex')}`;

async function maintenance(sql) {
  const client = new pg.Client({ connectionString: baseUrl });
  await client.connect();
  try { await client.query(sql); } finally { await client.end(); }
}

await maintenance(`CREATE DATABASE ${name}`);
try {
  const url = new URL(baseUrl);
  url.pathname = `/${name}`;
  const app = await createDeskServer({ databaseUrl: url.toString(), adminKey: 'o'.repeat(32) });
  await app.ready();
  const target = new URL('../openapi.json', import.meta.url);
  await writeFile(target, `${JSON.stringify(app.swagger(), null, 2)}\n`);
  await app.close();
  console.log(`wrote ${target.pathname}`);
} finally {
  await maintenance(`DROP DATABASE IF EXISTS ${name} WITH (FORCE)`);
}
