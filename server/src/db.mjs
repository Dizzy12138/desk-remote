import { readFile, readdir } from 'node:fs/promises';
import pg from 'pg';

// BIGINT columns hold epoch milliseconds, which fit safely in a JavaScript number.
pg.types.setTypeParser(pg.types.builtins.INT8, value => Number(value));

const migrationLock = 7_315_201;
const migrationsDirectory = new URL('../migrations/', import.meta.url);

export function createPool(connectionString, options = {}) {
  if (!connectionString) throw new Error('设置 DATABASE_URL（PostgreSQL 连接串）。');
  // A bounded wait for a pooled connection turns pool exhaustion into failed requests instead of a silent hang.
  const pool = new pg.Pool({
    connectionString, max: options.max ?? 10, application_name: 'desk-remote',
    connectionTimeoutMillis: options.connectionTimeoutMillis ?? 15_000,
  });
  pool.on('error', err => options.onError?.(err));
  return pool;
}

/** Runs `work` inside a transaction and returns its result. */
export async function transaction(pool, work) {
  const client = await pool.connect();
  try {
    await client.query('BEGIN');
    const result = await work(client);
    await client.query('COMMIT');
    return result;
  } catch (error) {
    await client.query('ROLLBACK').catch(() => {});
    throw error;
  } finally {
    client.release();
  }
}

export async function one(db, text, values) {
  return (await db.query(text, values)).rows[0];
}

export async function all(db, text, values) {
  return (await db.query(text, values)).rows;
}

/** Applies pending migrations in order. Safe to run concurrently from several instances. */
export async function migrate(pool, { log = () => {} } = {}) {
  const client = await pool.connect();
  try {
    await client.query('SELECT pg_advisory_lock($1)', [migrationLock]);
    await client.query(`
      CREATE TABLE IF NOT EXISTS schema_migrations (
        version INTEGER PRIMARY KEY, name TEXT NOT NULL, applied_at TIMESTAMPTZ NOT NULL DEFAULT now()
      )`);
    const applied = new Set((await client.query('SELECT version FROM schema_migrations')).rows.map(row => row.version));
    const files = (await readdir(migrationsDirectory)).filter(name => /^\d{3}_[\w-]+\.sql$/.test(name)).sort();
    for (const file of files) {
      const version = Number(file.slice(0, 3));
      if (applied.has(version)) continue;
      const sql = await readFile(new URL(file, migrationsDirectory), 'utf8');
      await client.query('BEGIN');
      try {
        await client.query(sql);
        await client.query('INSERT INTO schema_migrations (version, name) VALUES ($1, $2)', [version, file]);
        await client.query('COMMIT');
        log(`applied migration ${file}`);
      } catch (error) {
        await client.query('ROLLBACK');
        throw new Error(`迁移 ${file} 失败：${error.message}`, { cause: error });
      }
    }
  } finally {
    await client.query('SELECT pg_advisory_unlock($1)', [migrationLock]).catch(() => {});
    client.release();
  }
}

export const isUniqueViolation = error => error?.code === '23505';
