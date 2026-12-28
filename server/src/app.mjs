import packageInfo from '../package.json' with { type: 'json' };
import { timingSafeEqual } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import Fastify from 'fastify';
import cookie from '@fastify/cookie';
import rateLimit from '@fastify/rate-limit';
import swagger from '@fastify/swagger';
import { bearer } from './auth.mjs';
import { createSecretBox } from './crypto.mjs';
import { createPool, migrate } from './db.mjs';
import { DeskError, Errors, issue } from './errors.mjs';
import { normalizeNetworkProvider } from './providers/headscale.mjs';
import { createMailer } from './providers/mailer.mjs';
import { createOidcClient } from './providers/oidc.mjs';
import { createClusterBus } from './providers/redis.mjs';
import { createSmsProvider } from './providers/sms.mjs';
import { createMetrics } from './services/metrics.mjs';
import { createPolicyPublisher } from './services/policy.mjs';
import { sweepSessions } from './services/sessions.mjs';
import { durations, hash, validToken } from './util.mjs';
import accountRoutes from './routes/account.mjs';
import adminRoutes from './routes/admin.mjs';
import billingRoutes from './routes/billing.mjs';
import clientRoutes from './routes/client.mjs';
import rtcRoutes from './routes/rtc.mjs';
import controllerRoutes from './routes/controller.mjs';
import directAuthRoutes from './routes/direct-auth.mjs';
import eventRoutes from './routes/events.mjs';
import experienceRoutes from './routes/experience.mjs';
import groupRoutes from './routes/groups.mjs';
import hostRoutes from './routes/host.mjs';
import meRoutes from './routes/me.mjs';
import oidcRoutes from './routes/oidc.mjs';
import platformRoutes from './routes/platform.mjs';
import publicRoutes from './routes/public.mjs';
import registrationRoutes from './routes/registration.mjs';
import userRoutes from './routes/users.mjs';

export const DEFAULT_ORG_ID = 'default';

const adminFiles = new Map([
  ['/admin', ['web/admin.html', 'text/html; charset=utf-8']],
  ['/admin/', ['web/admin.html', 'text/html; charset=utf-8']],
  ['/admin/app.js', ['web/admin.js', 'text/javascript; charset=utf-8']],
  ['/admin/style.css', ['web/admin.css', 'text/css; charset=utf-8']],
  ['/admin/desk-remote-mark.png', ['../assets/desk-remote-mark.png', 'image/png']],
  ['/status', ['web/status.html', 'text/html; charset=utf-8']],
  ['/status/', ['web/status.html', 'text/html; charset=utf-8']],
  ['/status/app.js', ['web/status.js', 'text/javascript; charset=utf-8']],
  ['/mobile', ['web/mobile.html', 'text/html; charset=utf-8']],
  ['/mobile/', ['web/mobile.html', 'text/html; charset=utf-8']],
  ['/mobile/app.js', ['web/mobile.js', 'text/javascript; charset=utf-8']],
  ['/mobile/panel.js', ['web/panel.js', 'text/javascript; charset=utf-8']],
  ['/mobile/files.js', ['web/files.js', 'text/javascript; charset=utf-8']],
  ['/mobile/viewer.js', ['web/viewer.js', 'text/javascript; charset=utf-8']],
  ['/mobile/sound.js', ['web/sound.js', 'text/javascript; charset=utf-8']],
  ['/mobile/manifest.webmanifest', ['web/manifest.webmanifest', 'application/manifest+json; charset=utf-8']],
]);
const adminHeaders = {
  'cache-control': 'no-store',
  'content-security-policy': "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; manifest-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'",
  'x-content-type-options': 'nosniff',
  'referrer-policy': 'no-referrer',
};

/**
 * Builds the Desk Remote API.
 * @param options.databaseUrl  PostgreSQL connection string (or pass an existing `pool`)
 * @param options.adminKey     platform administrator key; also administers the default organization
 * @param options.network      NetworkProvider (single-shard or multi-shard) or null
 * @param options.redisUrl     Redis connection string for multi-pod SSE push, short-TTL cache & shared rate limits (optional)
 * @param options.redisKeyPrefix  Redis key/channel namespace prefix (default `'desk'`)
 * @param options.policyDebounceMs  optional coalescing window for Headscale policy publishes
 * @param options.metricsToken optional bearer token required on `GET /metrics`
 * @param options.mailer       MailerProvider instance (or built from `mailWebhookUrl` / `mailWebhookToken`)
 * @param options.sms          SmsProvider instance, or `log => SmsProvider` factory (receives the app logger)
 * @param options.smsAllowedPrefixes  E.164 prefixes SMS codes may be sent to (`DESK_SMS_ALLOWED_PREFIXES`, default `+86`)
 * @param options.allowSelfSignup  enable public self-service 14-day trial registration (`DESK_ALLOW_SELF_SIGNUP`, default `true`)
 * @param options.baseDomain   parent domain for `<slug>.<baseDomain>` subdomain organization routing (`DESK_BASE_DOMAIN`)
 * @param options.billingWebhookSecret  HMAC-SHA256 secret for `POST /v1/platform/billing/webhooks` (`DESK_BILLING_WEBHOOK_SECRET`)
 * @param options.region       deployment region identifier (`cn` | `global`, `DESK_REGION`)
 * @param options.compliance   optional `{ icpNumber, psbNumber }` displayed on Mainland China public pages
 * @param options.stunUrls     `stun:host:port` servers given to both ends of a session (`DESK_STUN_URLS`), tried with the public ones
 * @param options.now          clock in epoch milliseconds (tests inject a fake clock)
 * @param options.logger       Fastify logger option
 * @param options.trustProxy   Fastify trustProxy option (set behind a reverse proxy so request.ip is the client)
 * @param options.dataKey      key material for encrypting secrets at rest (DESK_DATA_KEY); defaults to the admin key
 * @param options.publicUrl    external base URL, used for single sign-on redirects (DESK_PUBLIC_URL)
 * @param options.oidcAllowPrivate  allow identity providers on private networks (on-prem only)
 * @param options.oidcFetch    fetch implementation for identity provider calls (tests)
 * @param options.clientReleases  update feed and minimum compatible version settings
 */
export async function createDeskServer({ databaseUrl, pool, adminKey, network = null, rtcLab = false, redisUrl = null,
  redisKeyPrefix = 'desk', policyDebounceMs = 0, metricsToken = null, mailer = null, mailWebhookUrl = null,
  mailWebhookToken = null, mailFrom = null, sms = null, smsAllowedPrefixes = ['+86'], allowSelfSignup = true, baseDomain = null, billingWebhookSecret = null,
  region = 'cn', compliance = {}, stunUrls = [], now = Date.now,
  logger = false, trustProxy = false, defaultOrgName = 'Default', sweepInterval = 5_000, dataKey = null,
  publicUrl = null, oidcAllowPrivate = false, oidcFetch = null, productName = 'Desk Remote', clientReleases = {} }) {
  if (!validToken(adminKey)) throw new Error('设置 DESK_ADMIN_KEY（至少 32 个 URL 安全字符）');
  if (rtcLab && (network || redisUrl || !publicUrl)) throw new Error('RTC lab requires an independent origin, no mesh or shared bus');
  if (stunUrls.length > 4 || !stunUrls.every(url => /^stun:[A-Za-z0-9.-]+(:\d{1,5})?$/.test(url))) {
    throw new Error('DESK_STUN_URLS 需为最多 4 个以逗号分隔的 stun:主机:端口');
  }
  const db = pool ?? createPool(databaseUrl);
  const ownsPool = !pool;
  await migrate(db);
  await db.query(`
    INSERT INTO organizations (id, name, slug, created_at) VALUES ($1, $2, $1, $3) ON CONFLICT (id) DO NOTHING
  `, [DEFAULT_ORG_ID, defaultOrgName, now()]);

  const shardedNetwork = normalizeNetworkProvider(network);
  const app = Fastify({
    logger: logger && { ...(typeof logger === 'object' ? logger : {}), redact: ['req.headers.authorization'] },
    trustProxy,
    bodyLimit: 65_536,
    requestTimeout: 10_000,
    ajv: { customOptions: { coerceTypes: false, removeAdditional: false, useDefaults: false } },
  });
  const bus = await createClusterBus({ redisUrl, keyPrefix: redisKeyPrefix, log: app.log });
  const metrics = createMetrics({ db, now });
  const metricsHash = metricsToken ? Buffer.from(hash(metricsToken), 'hex') : null;
  const resolvedMailer = mailer ?? createMailer({
    webhookUrl: mailWebhookUrl,
    webhookToken: mailWebhookToken,
    fromAddress: mailFrom ?? 'noreply@deskremote.example.com',
    log: app.log,
  });
  // `sms` may be a factory so providers built from the environment can log gateway failures with the app logger.
  const resolvedSms = (typeof sms === 'function' ? sms(app.log) : sms) ?? createSmsProvider({ log: app.log });

  app.decorate('desk', {
    rtcLab,
    stunUrls,
    db,
    network: shardedNetwork,
    bus,
    metrics,
    mailer: resolvedMailer,
    sms: resolvedSms,
    smsAllowedPrefixes,
    now,
    adminHash: Buffer.from(hash(adminKey), 'hex'),
    defaultOrgId: DEFAULT_ORG_ID,
    durations, productName, oidcAllowPrivate,
    region,
    version: rtcLab ? "2.0.0-test" : packageInfo.version,
    allowSelfSignup: Boolean(allowSelfSignup),
    baseDomain: baseDomain ? baseDomain.trim().toLowerCase().replace(/^\./, '') : null,
    billingWebhookSecret: billingWebhookSecret || null,
    compliance: {
      icpNumber: compliance.icpNumber || null,
      psbNumber: compliance.psbNumber || null,
    },
    publicUrl: publicUrl?.replace(/\/$/, '') ?? null,
    secrets: createSecretBox(dataKey ?? adminKey),
    oidc: createOidcClient({ allowPrivate: oidcAllowPrivate, fetchImpl: oidcFetch }),
    publishPolicy: createPolicyPublisher({
      db, network: shardedNetwork, now, log: app.log, metrics, debounceMs: policyDebounceMs,
    }),
    clientReleases: {
      enabled: clientReleases.enabled ?? true,
      latestVersion: clientReleases.latestVersion ?? packageInfo.version,
      minVersion: clientReleases.minVersion ?? '0.6.0',
      macosDownloadUrl: clientReleases.macosDownloadUrl ?? null,
      windowsDownloadUrl: clientReleases.windowsDownloadUrl ?? null,
      windowsExeDownloadUrl: clientReleases.windowsExeDownloadUrl ?? null,
      windowsMsiDownloadUrl: clientReleases.windowsMsiDownloadUrl ?? null,
      macosSparkleFeedUrl: clientReleases.macosSparkleFeedUrl ?? null,
      sparkleEdSignature: clientReleases.sparkleEdSignature ?? null,
      macosDownloadLength: clientReleases.macosDownloadLength ?? null,
      releaseNotes: clientReleases.releaseNotes ?? null,
    },
  });

  await app.register(swagger, {
    openapi: {
      info: {
        title: 'Desk Remote API', version: packageInfo.version,
        description: 'Control plane only. Sessions require direct peer connectivity (capabilities.directOnly=true, relayAllowed=false). Clipboard and server uploads are disabled. File signaling is available only for direct P2P transfer. stream.relay is a disabled zero-value placeholder for legacy decoders; ladder.relay is empty.',
      },
      components: { securitySchemes: { bearer: { type: 'http', scheme: 'bearer' } } },
      security: [{ bearer: [] }],
    },
  });
  await app.register(cookie);
  await app.register(rateLimit, {
    global: false,
    ...(bus.rateLimitClient ? { redis: bus.rateLimitClient, nameSpace: `${redisKeyPrefix}:rl:` } : {}),
    errorResponseBuilder: () => Errors.rateLimited(),
  });

  app.addHook('onRequest', async request => {
    request.deskStartedAt = process.hrtime.bigint();
  });
  app.addHook('onResponse', async (request, reply) => {
    if (!request.deskStartedAt) return;
    const elapsedSeconds = Number(process.hrtime.bigint() - request.deskStartedAt) / 1e9;
    metrics.recordHttp(request.method, request.routeOptions.url ?? 'unmatched', reply.statusCode, elapsedSeconds);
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

  app.get('/healthz', { schema: { tags: ['health'], summary: 'Liveness probe', security: [] } }, async () => ({ ok: true }));
  app.get('/readyz', {
    schema: { tags: ['health'], summary: 'Readiness probe (database, cluster bus and configured mesh policy publishers)', security: [] },
  }, async () => {
    await db.query('SELECT 1');
    if (!await bus.ping()) throw issue(503, 'REDIS_UNAVAILABLE', 'Redis 集群总线不可用');
    if (!app.desk.publishPolicy.isReady()) {
      throw issue(503, 'NETWORK_SYNC_FAILED', '直连策略未同步，请检查 Headscale 地址、凭据和策略服务。');
    }
    return { ok: true };
  });
  app.get('/metrics', {
    schema: { tags: ['health'], summary: 'Prometheus text-format metrics exporter' },
  }, async (request, reply) => {
    if (metricsHash) {
      const supplied = bearer(request);
      if (!supplied || !timingSafeEqual(Buffer.from(hash(supplied), 'hex'), metricsHash)) {
        throw Errors.adminUnauthorized();
      }
    }
    const body = await metrics.render();
    reply.header('content-type', 'text/plain; version=0.0.4; charset=utf-8').send(body);
  });
  app.get('/openapi.json', { schema: { hide: true } }, async () => app.swagger());

  await app.register(publicRoutes);
  await app.register(clientRoutes);
  await app.register(accountRoutes);
  await app.register(directAuthRoutes);
  await app.register(oidcRoutes);
  await app.register(meRoutes);
  await app.register(userRoutes);
  await app.register(groupRoutes);
  await app.register(hostRoutes);
  await app.register(eventRoutes);
  await app.register(registrationRoutes);
  await app.register(controllerRoutes);
  await app.register(rtcRoutes);
  await app.register(experienceRoutes);
  await app.register(adminRoutes);
  await app.register(billingRoutes);
  await app.register(platformRoutes);

  // Skip a tick while the previous chain is still running: when Headscale is slow, overlapping chains would pile up
  // and exhaust the database pool.
  let sweeping = false;
  const sweep = setInterval(() => {
    if (sweeping) return;
    sweeping = true;
    sweepSessions(db, now(), bus)
      .then(changed => (changed ? app.desk.publishPolicy() : undefined))
      .then(() => db.query(`
        WITH a AS (DELETE FROM web_sessions WHERE expires_at <= $1 OR last_seen_at <= $1 - $2),
             b AS (DELETE FROM oidc_states WHERE expires <= $1)
        DELETE FROM user_setup_tokens WHERE expires <= $1
      `, [now(), durations.sessionIdle]))
      .catch(error => app.log.warn({ err: error }, 'session sweep failed'))
      .finally(() => { sweeping = false; });
  }, sweepInterval);
  sweep.unref();
  // Upgrades can inherit the previous release's standing assignment grants.
  // Reconcile before the first request instead of waiting for the 30 s timer.
  app.addHook('onReady', async () => {
    // Do not wait for the first periodic sweep to retire legacy relay leases.
    await sweepSessions(db, now(), bus);
    if (!shardedNetwork) return;
    await app.desk.publishPolicy(null, { force: true }).catch(error => {
      app.log.warn({ err: error }, 'startup mesh policy refresh failed; scheduled refresh will retry');
    });
  });
  const republish = shardedNetwork && setInterval(() => {
    void app.desk.publishPolicy(null, { force: true }).catch(() => {});
  }, 30_000);
  republish?.unref();

  app.addHook('onClose', async () => {
    clearInterval(sweep);
    if (republish) clearInterval(republish);
    await bus.close();
    if (ownsPool) await db.end();
  });
  return app;
}
