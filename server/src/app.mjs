import { readFile } from 'node:fs/promises';
import Fastify from 'fastify';
import rateLimit from '@fastify/rate-limit';
import swagger from '@fastify/swagger';
import { createPool, migrate } from './db.mjs';
import { DeskError, Errors } from './errors.mjs';
import { createPolicyPublisher } from './services/policy.mjs';
import { sweepSessions } from './services/sessions.mjs';
import { hash, validToken } from './util.mjs';
import adminRoutes from './routes/admin.mjs';
import controllerRoutes from './routes/controller.mjs';
import hostRoutes from './routes/host.mjs';
import platformRoutes from './routes/platform.mjs';
import registrationRoutes from './routes/registration.mjs';

export const DEFAULT_ORG_ID = 'default';

const adminFiles = new Map([
  ['/admin', ['web/admin.html', 'text/html; charset=utf-8']],
  ['/admin/', ['web/admin.html', 'text/html; charset=utf-8']],
  ['/admin/app.js', ['web/admin.js', 'text/javascript; charset=utf-8']],
  ['/admin/style.css', ['web/admin.css', 'text/css; charset=utf-8']],
  ['/admin/desk-remote-mark.png', ['../assets/desk-remote-mark.png', 'image/png']],
]);
const adminHeaders = {
  'cache-control': 'no-store',
  'content-security-policy': "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'",
  'x-content-type-options': 'nosniff',
  'referrer-policy': 'no-referrer',
};

/**
 * Builds the Desk Remote API.
 * @param options.databaseUrl  PostgreSQL connection string (or pass an existing `pool`)
 * @param options.adminKey     platform administrator key; also administers the default organization
 * @param options.network      NetworkProvider or null
 * @param options.now          clock in epoch milliseconds (tests inject a fake clock)
 * @param options.logger       Fastify logger option
 * @param options.trustProxy   Fastify trustProxy option (set behind a reverse proxy so request.ip is the client)
 */
export async function createDeskServer({ databaseUrl, pool, adminKey, network = null, now = Date.now,
  logger = false, trustProxy = false, defaultOrgName = 'Default', sweepInterval = 5_000 }) {
  if (!validToken(adminKey)) throw new Error('设置 DESK_ADMIN_KEY（至少 32 个 URL 安全字符）');
  const db = pool ?? createPool(databaseUrl);
  const ownsPool = !pool;
  await migrate(db);
  await db.query(`
    INSERT INTO organizations (id, name, slug, created_at) VALUES ($1, $2, $1, $3) ON CONFLICT (id) DO NOTHING
  `, [DEFAULT_ORG_ID, defaultOrgName, now()]);

  const app = Fastify({
    logger: logger && { ...(typeof logger === 'object' ? logger : {}), redact: ['req.headers.authorization'] },
    trustProxy,
    bodyLimit: 65_536,
    requestTimeout: 10_000,
    ajv: { customOptions: { coerceTypes: false, removeAdditional: false, useDefaults: false } },
  });
  app.decorate('desk', {
    db, network, now,
    adminHash: Buffer.from(hash(adminKey), 'hex'),
    defaultOrgId: DEFAULT_ORG_ID,
    publishPolicy: createPolicyPublisher({ db, network, now, log: app.log }),
  });

  await app.register(swagger, {
    openapi: {
      info: { title: 'Desk Remote API', version: '0.7.0' },
      components: { securitySchemes: { bearer: { type: 'http', scheme: 'bearer' } } },
      security: [{ bearer: [] }],
    },
  });
  await app.register(rateLimit, {
    global: false,
    errorResponseBuilder: () => Errors.rateLimited(),
  });

  app.setErrorHandler((error, request, reply) => {
    let failure = error;
    if (error.validation) {
      failure = Errors.invalid(request.routeOptions.config?.invalidMessage ?? '请求参数无效');
    } else if (error.code === 'FST_ERR_CTP_BODY_TOO_LARGE') {
      failure = new DeskError(413, 'PAYLOAD_TOO_LARGE', '请求内容过大');
    } else if (error.code?.startsWith?.('FST_ERR_CTP_') || error instanceof SyntaxError) {
      failure = Errors.invalid('需要有效的 JSON 对象');
    } else if (!(error instanceof DeskError)) {
      request.log.error({ err: error }, 'unhandled error');
      failure = Errors.internal();
    }
    reply.code(failure.status).send(failure.toJSON());
  });
  app.setNotFoundHandler((request, reply) => {
    const failure = Errors.notFound();
    reply.code(404).send(failure.toJSON());
  });
  app.addHook('onSend', async (request, reply, payload) => {
    if (!reply.getHeader('cache-control')) reply.header('cache-control', 'no-store');
    return payload;
  });

  for (const [path, [file, contentType]] of adminFiles) {
    app.get(path, { schema: { hide: true } }, async (request, reply) => {
      const content = await readFile(new URL(`../${file}`, import.meta.url));
      reply.headers({ ...adminHeaders, 'content-type': contentType }).send(content);
    });
  }

  app.get('/healthz', { schema: { tags: ['health'], summary: 'Liveness probe' } }, async () => ({ ok: true }));
  app.get('/readyz', { schema: { tags: ['health'], summary: 'Readiness probe (database reachable)' } }, async () => {
    await db.query('SELECT 1');
    return { ok: true };
  });
  app.get('/openapi.json', { schema: { hide: true } }, async () => app.swagger());

  await app.register(hostRoutes);
  await app.register(registrationRoutes);
  await app.register(controllerRoutes);
  await app.register(adminRoutes);
  await app.register(platformRoutes);

  const sweep = setInterval(() => {
    sweepSessions(db, now())
      .then(changed => (changed ? app.desk.publishPolicy() : undefined))
      .catch(error => app.log.warn({ err: error }, 'session sweep failed'));
  }, sweepInterval);
  sweep.unref();
  const republish = network && setInterval(() => { void app.desk.publishPolicy().catch(() => {}); }, 30_000);
  republish?.unref();

  app.addHook('onClose', async () => {
    clearInterval(sweep);
    if (republish) clearInterval(republish);
    if (ownsPool) await db.end();
  });
  return app;
}
