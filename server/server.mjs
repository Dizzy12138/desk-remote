#!/usr/bin/env node
// Desk Remote API entrypoint.
//   node server.mjs            start the API (runs pending migrations first)
//   node server.mjs migrate    apply database migrations and exit
import { readFileSync } from 'node:fs';
import { createServer as createSecureServer } from 'node:https';
import { fileURLToPath } from 'node:url';
import { createDeskServer } from './src/app.mjs';
import { createPool, migrate } from './src/db.mjs';
import { headscaleFromEnvironment } from './src/providers/headscale.mjs';
import { smsFromEnvironment } from './src/providers/sms.mjs';

export { createDeskServer, headscaleFromEnvironment, smsFromEnvironment };

function databaseUrl(environment) {
  const value = environment.DATABASE_URL ?? environment.DESK_DATABASE_URL;
  if (!value) throw new Error('设置 DATABASE_URL，例如 postgres://desk:desk@127.0.0.1:5432/desk');
  return value;
}

function trustProxy(value) {
  if (!value || value === 'false') return false;
  if (value === 'true') return true;
  if (/^\d+$/.test(value)) return Number(value);
  return value.split(',').map(item => item.trim()).filter(Boolean);
}

async function runMigrations(environment) {
  const pool = createPool(databaseUrl(environment));
  try {
    await migrate(pool, { log: message => console.log(message) });
  } finally {
    await pool.end();
  }
}

async function main(environment) {
  const app = await createDeskServer({
    databaseUrl: databaseUrl(environment),
    adminKey: environment.DESK_ADMIN_KEY,
    network: headscaleFromEnvironment(environment),
    redisUrl: environment.REDIS_URL || environment.DESK_REDIS_URL || null,
    redisKeyPrefix: environment.DESK_REDIS_PREFIX || 'desk',
    policyDebounceMs: Number(environment.DESK_POLICY_DEBOUNCE_MS ?? '50'),
    metricsToken: environment.DESK_METRICS_TOKEN || null,
    mailWebhookUrl: environment.DESK_MAIL_WEBHOOK_URL || null,
    mailWebhookToken: environment.DESK_MAIL_WEBHOOK_TOKEN || null,
    mailFrom: environment.DESK_MAIL_FROM || null,
    sms: log => smsFromEnvironment(environment, log),
    streamLimits: {
      relayMaxTier: environment.DESK_RELAY_MAX_TIER || '1080p60',
      relayMaxKbps: Number(environment.DESK_RELAY_MAX_KBPS || '12000'),
    },
    smsAllowedPrefixes: (environment.DESK_SMS_ALLOWED_PREFIXES || '+86').split(',').map(item => item.trim()).filter(Boolean),
    allowSelfSignup: environment.DESK_ALLOW_SELF_SIGNUP !== 'false',
    baseDomain: environment.DESK_BASE_DOMAIN || null,
    billingWebhookSecret: environment.DESK_BILLING_WEBHOOK_SECRET || null,
    region: environment.DESK_REGION || 'cn',
    compliance: {
      icpNumber: environment.DESK_ICP_NUMBER || null,
      psbNumber: environment.DESK_PSB_NUMBER || null,
    },
    fileSpoolDir: environment.DESK_FILE_SPOOL_DIR || null,
    spoolNode: environment.DESK_SPOOL_NODE || null,
    internalKey: environment.DESK_INTERNAL_KEY || null,
    logger: environment.DESK_LOG_LEVEL === 'silent' ? false : { level: environment.DESK_LOG_LEVEL ?? 'info' },
    trustProxy: trustProxy(environment.DESK_TRUST_PROXY),
    defaultOrgName: environment.DESK_DEFAULT_ORG_NAME ?? 'Default',
    dataKey: environment.DESK_DATA_KEY || null,
    publicUrl: environment.DESK_PUBLIC_URL || null,
    oidcAllowPrivate: environment.DESK_OIDC_ALLOW_PRIVATE === 'true',
    clientReleases: {
      enabled: environment.DESK_UPDATE_ENABLED !== 'false',
      latestVersion: environment.DESK_CLIENT_LATEST_VERSION || '1.0.0',
      minVersion: environment.DESK_CLIENT_MIN_VERSION || '0.6.0',
      macosDownloadUrl: environment.DESK_MACOS_DOWNLOAD_URL || null,
      windowsDownloadUrl: environment.DESK_WINDOWS_DOWNLOAD_URL || null,
      macosSparkleFeedUrl: environment.DESK_MACOS_SPARKLE_FEED_URL || null,
      sparkleEdSignature: environment.DESK_SPARKLE_EDDSA_SIGNATURE || null,
      macosDownloadLength: environment.DESK_MACOS_DOWNLOAD_LENGTH || null,
      releaseNotes: environment.DESK_CLIENT_RELEASE_NOTES || null,
    },
  });
  if (!environment.DESK_DATA_KEY) app.log.warn('DESK_DATA_KEY 未设置：两步验证密钥和 SSO 密钥将用 DESK_ADMIN_KEY 派生的密钥加密，更换管理员密钥会使其失效');
  const port = Number(environment.DESK_PORT ?? '8787');
  const host = environment.DESK_BIND ?? '127.0.0.1';
  await app.listen({ port, host });

  // Optional HTTPS listener for LAN pilots without a reverse proxy; shares the same routes.
  let secure = null;
  const { DESK_LAN_TLS_BIND: tlsHost, DESK_LAN_TLS_CERT: cert, DESK_LAN_TLS_KEY: key } = environment;
  if (tlsHost && cert && key) {
    const securePort = Number(environment.DESK_LAN_TLS_PORT ?? '8843');
    secure = createSecureServer({ cert: readFileSync(cert), key: readFileSync(key), requestTimeout: 10_000 },
      (request, response) => app.routing(request, response));
    await new Promise(resolve => secure.listen(securePort, tlsHost, resolve));
    app.log.info(`Desk LAN https://${tlsHost}:${securePort}/admin`);
  }

  let closing = false;
  const shutdown = signal => {
    if (closing) return;
    closing = true;
    app.log.info({ signal }, 'shutting down');
    secure?.close();
    app.close().then(() => process.exit(0), error => {
      app.log.error({ err: error }, 'shutdown failed');
      process.exit(1);
    });
  };
  process.on('SIGTERM', shutdown);
  process.on('SIGINT', shutdown);
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const command = process.argv[2] === 'migrate' ? runMigrations : main;
  command(process.env).catch(error => {
    console.error(error.message ?? error);
    process.exit(1);
  });
}
