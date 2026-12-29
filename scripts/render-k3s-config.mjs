#!/usr/bin/env node
/**
 * Desk Remote Production k3s Manifest & Secret Generator (`cn` bare-metal / `global` cloud VM).
 *
 * Generates an isolated, 0600-protected Kustomize overlay directory with cryptographically random
 * secrets (preserving existing keys across re-runs so DESK_DATA_KEY and POSTGRES_PASSWORD are never
 * accidentally rotated), Headscale database-policy ConfigMap, STUN-only address discovery,
 * and regional Ingress / backup settings.
 *
 * Example (`cn` bare-metal server in domestic cross-border IDC):
 *   node scripts/render-k3s-config.mjs \
 *     --region cn \
 *     --domain cn.deskremote.cn \
 *     --base-domain deskremote.cn \
 *     --icp "粤ICP备20260001号-1" \
 *     --psb "粤公网安备 44030502009999号" \
 *     --s3-endpoint "https://cos.ap-guangzhou.myqcloud.com" \
 *     --s3-uri "s3://desk-backups-cn/postgres"
 *
 * Operator-supplied values (object storage keys, mail webhook, ICP/PSB numbers, base domain)
 * may also be passed via environment variables (see printHelp) so they stay out of shell history, and are persisted
 * to credentials.env and reloaded on later runs. Precedence: flag > environment variable > credentials.env.
 */
import { createHash, randomBytes } from 'node:crypto';
import { chmodSync, existsSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from 'node:fs';
import { dirname, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { clientReleasesFromEnvironment, releaseKeys } from '../server/src/releases.mjs';

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const serverVersion = JSON.parse(readFileSync(resolve(repoRoot, 'server/package.json'), 'utf8')).version;
const defaultRepository = 'ghcr.io/dizzy12138/desk-remote-server';
const defaultImage = `${defaultRepository}:${serverVersion}`;
// The public router may map a different UDP port to this fixed Kubernetes NodePort.
const stunNodePort = 3478;

function urlSafeSecret(bytes = 32) {
  return randomBytes(bytes).toString('base64url');
}

function parseArgs(argv) {
  const opts = {
    region: 'cn',
    domain: '',
    meshDomain: '',
    stunDomain: '',
    baseDomain: '',
    extraStuns: [],
    httpsPort: 443,
    stunPort: stunNodePort,
    stunIpv4: '',
    replicas: null,
    image: '',
    tlsSecret: '',
    icp: '',
    psb: '',
    mailFrom: '',
    mailWebhookUrl: '',
    mailWebhookToken: '',
    smsProvider: '',
    aliyunAccessKeyId: '',
    aliyunAccessKeySecret: '',
    aliyunSmsSignName: '',
    aliyunSmsTemplateCode: '',
    smsWebhookUrl: '',
    smsWebhookToken: '',
    s3Endpoint: '',
    s3Uri: '',
    s3AccessKey: '',
    s3SecretKey: '',
    backupAgeRecipient: '',
    headscaleApiKey: 'PENDING_HEADSCALE_BOOTSTRAP',
    allowSelfSignup: '',
    rtcStun: null,
    output: '',
  };

  for (let i = 0; i < argv.length; i += 1) {
    const flag = argv[i];
    const next = () => {
      if (i + 1 >= argv.length) throw new Error(`参数 ${flag} 缺少值`);
      i += 1;
      return argv[i];
    };
    switch (flag) {
      case '--region': opts.region = next().trim().toLowerCase(); break;
      case '--domain': opts.domain = next().trim().toLowerCase(); break;
      case '--mesh-domain': opts.meshDomain = next().trim().toLowerCase(); break;
      case '--derp-domain':
      case '--stun-domain': opts.stunDomain = next().trim().toLowerCase(); break;
      case '--base-domain': opts.baseDomain = next().trim().toLowerCase(); break;
      case '--extra-derp':
      case '--extra-stun': opts.extraStuns.push(next().trim().toLowerCase()); break;
      case '--https-port': opts.httpsPort = Number(next()); break;
      case '--stun-port': opts.stunPort = Number(next()); break;
      case '--derp-ipv4':
      case '--stun-ipv4': opts.stunIpv4 = next().trim(); break;
      case '--derp-insecure-tls': break; // v1.0 CLI compatibility; STUN has no TLS endpoint.
      case '--replicas': opts.replicas = Number(next()); break;
      case '--image': opts.image = next().trim(); break;
      case '--tls-secret': opts.tlsSecret = next().trim(); break;
      case '--icp': opts.icp = next().trim(); break;
      case '--psb': opts.psb = next().trim(); break;
      case '--mail-from': opts.mailFrom = next().trim(); break;
      case '--mail-webhook-url': opts.mailWebhookUrl = next().trim(); break;
      case '--mail-webhook-token': opts.mailWebhookToken = next().trim(); break;
      case '--sms-provider': opts.smsProvider = next().trim().toLowerCase(); break;
      case '--aliyun-sms-key-id': opts.aliyunAccessKeyId = next().trim(); break;
      case '--aliyun-sms-key-secret': opts.aliyunAccessKeySecret = next().trim(); break;
      case '--aliyun-sms-sign-name': opts.aliyunSmsSignName = next().trim(); break;
      case '--aliyun-sms-template-code': opts.aliyunSmsTemplateCode = next().trim(); break;
      case '--sms-webhook-url': opts.smsWebhookUrl = next().trim(); break;
      case '--sms-webhook-token': opts.smsWebhookToken = next().trim(); break;
      case '--s3-endpoint': opts.s3Endpoint = next().trim(); break;
      case '--s3-uri': opts.s3Uri = next().trim(); break;
      case '--s3-access-key': opts.s3AccessKey = next().trim(); break;
      case '--s3-secret-key': opts.s3SecretKey = next().trim(); break;
      case '--headscale-api-key': opts.headscaleApiKey = next().trim(); break;
      case '--backup-age-recipient': opts.backupAgeRecipient = next().trim(); break;
      case '--allow-self-signup': opts.allowSelfSignup = next().trim(); break;
      case '--rtc-stun': opts.rtcStun = next().trim(); break;
      case '--output': opts.output = next().trim(); break;
      case '--help':
      case '-h':
        printHelp();
        process.exit(0);
        break;
      default:
        throw new Error(`未知参数：${flag}（使用 --help 查看说明）`);
    }
  }
  return opts;
}

function printHelp() {
  console.log(`用法: node scripts/render-k3s-config.mjs --region <cn|global> --domain <域名或公网IP> [选项]

必填参数:
  --region <cn|global>          部署区域（cn 默认 3 副本 API；global 默认 2 副本 API）
  --domain <host|ipv4>          控制面主域名（如 cn.deskremote.cn）或纯公网 IPv4（机房未过白时直连）

可选参数:
  --mesh-domain <host>          Headscale 协调域名（默认 mesh.<domain>；纯 IP 模式下同 <domain> 按路径复用）
  --stun-domain <host>          公网地址探测主机（默认与 API 域名相同）
  --extra-stun <host>           备用 STUN 主机（可重复）
  --https-port <1..65535>       公网 HTTPS 映射端口（默认 443，支持非标公网 NAT 端口如 44205）
  --stun-port <-1|1..65535>     公网 UDP 端口，必须转发到节点 UDP 3478，-1 禁用 STUN
  --stun-ipv4 <ip>              可选指定主 STUN 节点公网 IPv4
  --rtc-stun <stun:主机:端口,…>  2.0 视频直连使用的 STUN，最多 4 个，逗号分隔；填 "" 清除。与上面仅供 1.x 组网的 --stun-* 无关
  --base-domain <host>          组织专属子域根域名（例如 deskremote.cn -> <slug>.deskremote.cn）
  --replicas <N>                desk-api Pod 副本数（默认 cn=3, global=2）
  --image <repo:tag>            服务端镜像（默认 ${defaultImage}）
  --tls-secret <name>           Ingress TLS Secret 名称（默认 desk-<region>-tls）
  --icp <备案号>                中国大陆区 ICP 备案号
  --psb <公网安备号>            中国大陆区公安联网备案号
  --mail-from <email>           发件人邮箱（默认 noreply@<domain>）
  --mail-webhook-url <url>      发信 HTTP Webhook 地址
  --mail-webhook-token <tok>    发信 HTTP Webhook Bearer 令牌
  --s3-endpoint <url>           异地备份对象存储 Endpoint（cn 区请填境内 COS/OSS 地址，确保数据不出境）
  --s3-uri <s3://bucket/prefix> 异地备份目标路径（默认 s3://desk-remote-backups-<region>/postgres）
  --s3-access-key <id>          对象存储 AccessKeyId
  --s3-secret-key <secret>      对象存储 SecretAccessKey
  --backup-age-recipient <age1…> 备份 age 公钥加密收件人（推荐；私钥离线保管，未设置时回退已弃用的口令加密）
  --allow-self-signup <true|false> 是否开放自助试用注册（默认 true，取值会写入 credentials.env 并在重复执行时保留）
  --output <dir>                输出目录（默认 local/k3s-<region>）

环境变量（优先级：命令行参数 > 环境变量 > 已有 credentials.env；以下取值均会写入 credentials.env 并在重复执行时保留）:
  DESK_BASE_DOMAIN  DESK_ICP_NUMBER  DESK_PSB_NUMBER  DESK_MAIL_WEBHOOK_URL  DESK_MAIL_WEBHOOK_TOKEN
  DESK_S3_ENDPOINT  DESK_S3_URI  DESK_S3_ACCESS_KEY  DESK_S3_SECRET_KEY
  DESK_BACKUP_AGE_RECIPIENT  DESK_IMAGE  DESK_ALLOW_SELF_SIGNUP  DESK_HEADSCALE_API_KEY  DESK_STUN_URLS
  ${releaseKeys.join('  ')}`);
}

function loadExistingEnv(envPath) {
  const map = new Map();
  if (!existsSync(envPath)) return map;
  for (const rawLine of readFileSync(envPath, 'utf8').split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || line.startsWith('#')) continue;
    const eq = line.indexOf('=');
    if (eq <= 0) continue;
    const key = line.slice(0, eq).trim();
    let val = line.slice(eq + 1).trim();
    if (val.length >= 2 && val.startsWith("'") && val.endsWith("'")) {
      val = val.slice(1, -1).replaceAll("'\\''", "'");
    } else if (val.length >= 2 && val.startsWith('"') && val.endsWith('"')) {
      val = val.slice(1, -1);
    }
    if (val) map.set(key, val);
  }
  return map;
}

// Shell-safe KEY=value line so `set -a && source credentials.env` works for values with spaces (e.g. PSB numbers).
function envLine(key, value) {
  const str = String(value ?? '');
  if (/^[A-Za-z0-9_./:@%+=,-]*$/.test(str)) return `${key}=${str}`;
  return `${key}='${str.replaceAll("'", "'\\''")}'`;
}

function yamlQuote(value) {
  return JSON.stringify(String(value ?? ''));
}

function isIpv4(host) {
  if (!/^(?:\d{1,3}\.){3}\d{1,3}$/.test(host)) return false;
  return host.split('.').every(part => Number(part) >= 0 && Number(part) <= 255);
}

function validHostname(host) {
  return isIpv4(host) || /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$/.test(host);
}

function writePrivateFile(path, content) {
  writeFileSync(path, content, { encoding: 'utf8', mode: 0o600 });
  chmodSync(path, 0o600);
}

function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (!['cn', 'global'].includes(opts.region)) {
    throw new Error('--region 仅支持 cn 或 global');
  }
  if (!opts.domain || !validHostname(opts.domain)) {
    throw new Error('请通过 --domain 提供有效的生产域名或公网 IPv4（例如 cn.deskremote.cn 或 183.195.251.174）');
  }
  const ipMode = isIpv4(opts.domain);
  const meshDomain = opts.meshDomain || (ipMode ? opts.domain : `mesh.${opts.domain}`);
  const stunDomain = opts.stunDomain || opts.domain;
  for (const h of [meshDomain, stunDomain, ...opts.extraStuns]) {
    if (!validHostname(h)) throw new Error(`域名或 IP 格式无效：${h}`);
  }
  if (!Number.isInteger(opts.httpsPort) || opts.httpsPort < 1 || opts.httpsPort > 65535) {
    throw new Error('--https-port 必须为 1..65535 之间的整数');
  }
  const stunPort = opts.stunPort === 0 ? -1 : opts.stunPort;
  if (!Number.isInteger(stunPort) || (stunPort !== -1 && (stunPort < 1 || stunPort > 65535))) {
    throw new Error('--stun-port 必须为 -1（禁用 STUN）或 1..65535 之间的整数');
  }
  if (stunPort !== -1 && stunPort !== stunNodePort) {
    console.error(`提示: 请将公网 ${stunDomain} UDP ${stunPort} 转发到运行 desk-stun 的节点 UDP ${stunNodePort}。--stun-port 只设置对外公布的端口。`);
  }
  const stunIpv4 = opts.stunIpv4 || (isIpv4(stunDomain) ? stunDomain : '');
  if (stunIpv4 && !isIpv4(stunIpv4)) {
    throw new Error('--stun-ipv4 必须为有效的 IPv4 地址');
  }

  const portSuffix = opts.httpsPort === 443 ? '' : `:${opts.httpsPort}`;
  const publicOrigin = `https://${opts.domain}${portSuffix}`;
  const meshOrigin = `https://${meshDomain}${portSuffix}`;

  const replicas = Number.isInteger(opts.replicas) && opts.replicas >= 1
    ? opts.replicas
    : (opts.region === 'cn' ? 3 : 2);
  const tlsSecret = opts.tlsSecret || `desk-${opts.region}-tls`;
  const outDir = resolve(process.cwd(), opts.output || `local/k3s-${opts.region}`);
  mkdirSync(outDir, { recursive: true, mode: 0o700 });
  chmodSync(outDir, 0o700);

  const credentialsPath = resolve(outDir, 'credentials.env');
  const existing = loadExistingEnv(credentialsPath);
  // Flag > environment variable > previously persisted credentials.env value.
  const pick = (flagValue, envName, existingKey) =>
    flagValue || String(process.env[envName] ?? '').trim() || existing.get(existingKey) || '';

  const baseDomain = pick(opts.baseDomain, 'DESK_BASE_DOMAIN', 'DESK_BASE_DOMAIN').toLowerCase();
  if (baseDomain && !validHostname(baseDomain)) throw new Error(`--base-domain 格式无效：${baseDomain}`);
  const icp = pick(opts.icp, 'DESK_ICP_NUMBER', 'DESK_ICP_NUMBER');
  const psb = pick(opts.psb, 'DESK_PSB_NUMBER', 'DESK_PSB_NUMBER');
  const mailWebhookUrl = pick(opts.mailWebhookUrl, 'DESK_MAIL_WEBHOOK_URL', 'DESK_MAIL_WEBHOOK_URL');
  const mailWebhookToken = pick(opts.mailWebhookToken, 'DESK_MAIL_WEBHOOK_TOKEN', 'DESK_MAIL_WEBHOOK_TOKEN');
  const s3Endpoint = pick(opts.s3Endpoint, 'DESK_S3_ENDPOINT', 'DESK_BACKUP_S3_ENDPOINT');
  const s3Uri = pick(opts.s3Uri, 'DESK_S3_URI', 'DESK_BACKUP_S3_URI') || `s3://desk-remote-backups-${opts.region}/postgres`;
  // Headscale state archives go next to the PostgreSQL dumps: s3://bucket/postgres -> s3://bucket/headscale.
  const headscaleS3Uri = `${s3Uri.replace(/\/+$/, '').replace(/\/postgres$/, '')}/headscale`;
  const s3AccessKey = pick(opts.s3AccessKey, 'DESK_S3_ACCESS_KEY', 'AWS_ACCESS_KEY_ID');
  const s3SecretKey = pick(opts.s3SecretKey, 'DESK_S3_SECRET_KEY', 'AWS_SECRET_ACCESS_KEY');
  const backupAgeRecipient = pick(opts.backupAgeRecipient, 'DESK_BACKUP_AGE_RECIPIENT', 'DESK_BACKUP_AGE_RECIPIENT');
  const mailFrom = opts.mailFrom || `noreply@${baseDomain || (ipMode ? 'deskremote.local' : opts.domain)}`;

  const pgPassword = existing.get('POSTGRES_PASSWORD') || urlSafeSecret(24);
  const adminKey = existing.get('DESK_ADMIN_KEY') || urlSafeSecret(36);
  const dataKey = existing.get('DESK_DATA_KEY') || urlSafeSecret(36);
  const metricsToken = existing.get('DESK_METRICS_TOKEN') || urlSafeSecret(28);
  const billingWebhookSecret = existing.get('DESK_BILLING_WEBHOOK_SECRET') || urlSafeSecret(32);
  const backupPassphrase = existing.get('DESK_BACKUP_PASSPHRASE') || urlSafeSecret(36);
  const redisPassword = existing.get('REDIS_PASSWORD') || urlSafeSecret(24);
  const suppliedHeadscaleKey = opts.headscaleApiKey !== 'PENDING_HEADSCALE_BOOTSTRAP'
    ? opts.headscaleApiKey
    : String(process.env.DESK_HEADSCALE_API_KEY ?? '').trim();
  const headscaleApiKey = suppliedHeadscaleKey || existing.get('HEADSCALE_API_KEY') || 'PENDING_HEADSCALE_BOOTSTRAP';
  // Persisted like the other operator settings: a later re-render without --image / --allow-self-signup must not
  // silently roll the cluster back to the default image or re-open self sign-up.
  const requestedImage = pick(opts.image, 'DESK_IMAGE', 'DESK_IMAGE');
  const obsoleteImage = /:v?(?:0\.\d+\.\d+|1\.0\.0)(?:[-+@].*)?$/i.test(requestedImage);
  const image = !requestedImage || (obsoleteImage && requestedImage.startsWith(`${defaultRepository}:`))
    ? defaultImage : requestedImage;
  if (obsoleteImage && image !== defaultImage) {
    throw new Error('自定义镜像指向旧版本，请使用 --image 指定包含直连策略和 STUN 服务的 1.0.1 或更新镜像');
  }
  // This value is also consumed by the bootstrapper as the local build tag.
  if (!/^[a-zA-Z0-9][a-zA-Z0-9._:/@-]*$/.test(image)) throw new Error('服务端镜像引用格式不正确');
  const allowSelfSignup = (pick(opts.allowSelfSignup, 'DESK_ALLOW_SELF_SIGNUP', 'DESK_ALLOW_SELF_SIGNUP') || 'true').toLowerCase();
  if (!['true', 'false'].includes(allowSelfSignup)) throw new Error('--allow-self-signup 仅支持 true 或 false');

  // STUN servers for 2.0 video. An explicitly empty value clears them; omitting it keeps the previous ones.
  const rtcStun = String(opts.rtcStun ?? process.env.DESK_STUN_URLS ?? existing.get('DESK_STUN_URLS') ?? '')
    .split(',').map(item => item.trim()).filter(Boolean);
  if (rtcStun.length > 4 || !rtcStun.every(url => /^stun:[A-Za-z0-9.-]+(:\d{1,5})?$/.test(url))) {
    throw new Error('--rtc-stun 需为最多 4 个以逗号分隔的 stun:主机:端口');
  }

  // Explicitly empty variables remove a channel. Omitting a variable keeps
  // the previously deployed value, including on a Headscale key refresh.
  const releaseSettings = [];
  for (const key of releaseKeys) {
    const value = String(process.env[key] ?? existing.get(key) ?? '').trim();
    if (/[\r\n]/.test(value)) throw new Error(key + ' 只能设置单行文本');
    if (value) releaseSettings.push([key, value]);
  }
  clientReleasesFromEnvironment(Object.fromEntries(releaseSettings), serverVersion);

  const databaseUrl = `postgres://desk:${encodeURIComponent(pgPassword)}@desk-postgres:5432/desk`;
  const shardsJson = JSON.stringify({
    default: {
      url: meshOrigin,
      internalUrl: 'http://desk-headscale:8080',
      user: 'desk-infra',
      apiKey: headscaleApiKey,
    },
  });

  // 1. Secret manifest (`desk-secrets.yaml`)
  const secretEntries = [
    ['POSTGRES_PASSWORD', pgPassword],
    ['DATABASE_URL', databaseUrl],
    ['REDIS_PASSWORD', redisPassword],
    ['REDIS_URL', `redis://:${encodeURIComponent(redisPassword)}@desk-redis:6379/0`],
    ['DESK_ADMIN_KEY', adminKey],
    ['DESK_DATA_KEY', dataKey],
    ['DESK_METRICS_TOKEN', metricsToken],
    ['DESK_BILLING_WEBHOOK_SECRET', billingWebhookSecret],
    ['DESK_HEADSCALE_SHARDS', shardsJson],
    ['DESK_ALLOW_SELF_SIGNUP', allowSelfSignup],
    ...releaseSettings,
    ['DESK_MAIL_FROM', mailFrom],
    ['DESK_BACKUP_PASSPHRASE', backupPassphrase],
  ];
  const smsProvider = opts.smsProvider || existing.get('DESK_SMS_PROVIDER') || '';
  const aliyunKeyId = opts.aliyunAccessKeyId || existing.get('DESK_ALIYUN_ACCESS_KEY_ID') || '';
  const aliyunKeySecret = opts.aliyunAccessKeySecret || existing.get('DESK_ALIYUN_ACCESS_KEY_SECRET') || '';
  const aliyunSignName = opts.aliyunSmsSignName || existing.get('DESK_ALIYUN_SMS_SIGN_NAME') || '';
  const aliyunTemplateCode = opts.aliyunSmsTemplateCode || existing.get('DESK_ALIYUN_SMS_TEMPLATE_CODE') || '';
  const smsWebhookUrl = opts.smsWebhookUrl || existing.get('DESK_SMS_WEBHOOK_URL') || '';
  const smsWebhookToken = opts.smsWebhookToken || existing.get('DESK_SMS_WEBHOOK_TOKEN') || '';

  if (baseDomain) secretEntries.push(['DESK_BASE_DOMAIN', baseDomain]);
  if (icp) secretEntries.push(['DESK_ICP_NUMBER', icp]);
  if (psb) secretEntries.push(['DESK_PSB_NUMBER', psb]);
  if (mailWebhookUrl) secretEntries.push(['DESK_MAIL_WEBHOOK_URL', mailWebhookUrl]);
  if (mailWebhookToken) secretEntries.push(['DESK_MAIL_WEBHOOK_TOKEN', mailWebhookToken]);
  if (smsProvider) secretEntries.push(['DESK_SMS_PROVIDER', smsProvider]);
  if (aliyunKeyId) secretEntries.push(['DESK_ALIYUN_ACCESS_KEY_ID', aliyunKeyId]);
  if (aliyunKeySecret) secretEntries.push(['DESK_ALIYUN_ACCESS_KEY_SECRET', aliyunKeySecret]);
  if (aliyunSignName) secretEntries.push(['DESK_ALIYUN_SMS_SIGN_NAME', aliyunSignName]);
  if (aliyunTemplateCode) secretEntries.push(['DESK_ALIYUN_SMS_TEMPLATE_CODE', aliyunTemplateCode]);
  if (smsWebhookUrl) secretEntries.push(['DESK_SMS_WEBHOOK_URL', smsWebhookUrl]);
  if (smsWebhookToken) secretEntries.push(['DESK_SMS_WEBHOOK_TOKEN', smsWebhookToken]);
  if (s3AccessKey) secretEntries.push(['AWS_ACCESS_KEY_ID', s3AccessKey]);
  if (s3SecretKey) secretEntries.push(['AWS_SECRET_ACCESS_KEY', s3SecretKey]);
  if (backupAgeRecipient) secretEntries.push(['DESK_BACKUP_AGE_RECIPIENT', backupAgeRecipient]);

  const secretYaml = [
    '# Generated by scripts/render-k3s-config.mjs — DO NOT COMMIT TO GIT',
    'apiVersion: v1',
    'kind: Secret',
    'metadata:',
    '  name: desk-secrets',
    '  namespace: desk-remote',
    'type: Opaque',
    'stringData:',
    ...secretEntries.map(([k, v]) => `  ${k}: ${yamlQuote(v)}`),
    '',
  ].join('\n');
  writePrivateFile(resolve(outDir, 'desk-secrets.yaml'), secretYaml);

  // 2. Headscale + STUN-only ConfigMap (`headscale-config.yaml`)
  const regionId = opts.region === 'cn' ? 901 : 902;
  const regionCode = opts.region === 'cn' ? 'desk-cn' : 'desk-global';
  const regionName = opts.region === 'cn' ? 'Desk Remote Mainland China' : 'Desk Remote Global';
  const stunHosts = [stunDomain, ...opts.extraStuns];
  const stunNodesYaml = stunHosts.map((host, idx) => {
    const lines = [
      `          - name: ${yamlQuote(`${regionCode}-${idx + 1}`)}`,
      `            regionid: ${regionId}`,
      `            hostname: ${yamlQuote(host)}`,
      `            stunport: ${stunPort}`,
      `            stunonly: true`,
      `            ipv4: ${yamlQuote(idx === 0 ? stunIpv4 : '')}`,
      '            ipv6: ""',
    ];
    return lines.join('\n');
  }).join('\n');

  const headscaleConfigMapYaml = `# Generated by scripts/render-k3s-config.mjs
apiVersion: v1
kind: ConfigMap
metadata:
  name: desk-headscale-config
  namespace: desk-remote
data:
  config.yaml: |
    server_url: ${meshOrigin}
    listen_addr: 0.0.0.0:8080
    metrics_listen_addr: 0.0.0.0:9090
    grpc_listen_addr: 127.0.0.1:50443
    grpc_allow_insecure: false
    noise:
      private_key_path: /var/lib/headscale/noise_private.key
    prefixes:
      v4: 100.64.0.0/10
      v6: fd7a:115c:a1e0::/48
      allocation: sequential
    derp:
      server:
        enabled: false
      urls: []
      paths:
        - /etc/headscale/derp.yaml
      auto_update_enabled: false
    disable_check_updates: true
    ephemeral_node_inactivity_timeout: 30m
    database:
      type: sqlite
      sqlite:
        path: /var/lib/headscale/db.sqlite
        write_ahead_log: true
    policy:
      mode: database
    dns:
      magic_dns: false
      override_local_dns: false
  derp.yaml: |
    regions:
      ${regionId}:
        regionid: ${regionId}
        regioncode: ${yamlQuote(regionCode)}
        regionname: ${yamlQuote(regionName)}
        nodes:
${stunNodesYaml}
`;
  writePrivateFile(resolve(outDir, 'headscale-config.yaml'), headscaleConfigMapYaml);

  // 3. Live regional patch (`patch-live.yaml`)
  const backupEnv = [
    '                - name: DESK_REGION',
    `                  value: ${yamlQuote(opts.region)}`,
    '                - name: DESK_BACKUP_S3_URI',
    `                  value: ${yamlQuote(s3Uri)}`,
  ];
  const headscaleBackupEnv = [
    '                - name: DESK_REGION',
    `                  value: ${yamlQuote(opts.region)}`,
    '                - name: DESK_BACKUP_S3_URI',
    `                  value: ${yamlQuote(headscaleS3Uri)}`,
  ];
  if (s3Endpoint) {
    for (const list of [backupEnv, headscaleBackupEnv]) {
      list.push(
        '                - name: DESK_BACKUP_S3_ENDPOINT',
        `                  value: ${yamlQuote(s3Endpoint)}`,
      );
    }
  }

  // Only the Tailscale client/control endpoints of Headscale are published. Its admin REST API (/api/*) and
  // /swagger stay cluster-internal (desk-api uses internalUrl http://desk-headscale:8080). Exact matches for
  // /health and /verify so they cannot shadow desk-api routes such as /healthz in the multiplexed rule.
  const headscalePublicPaths = [
    ['/ts2021', 'Prefix'],
    ['/key', 'Prefix'],
    ['/machine', 'Prefix'],
    ['/register', 'Prefix'],
    ['/noise', 'Prefix'],
    ['/health', 'Exact'],
    ['/verify', 'Exact'],
    ['/windows', 'Prefix'],
    ['/apple', 'Prefix'],
  ];
  const pathYaml = (path, pathType, service, port) => `          - path: ${path}
            pathType: ${pathType}
            backend:
              service:
                name: ${service}
                port:
                  name: ${port}`;
  const headscalePathsYaml = headscalePublicPaths
    .map(([path, pathType]) => pathYaml(path, pathType, 'desk-headscale', 'http'))
    .join('\n');

  // Hostless path-multiplexed rule lets pure-IP access (bypassing Mainland China IDC unfiled-domain SNI blocks)
  // serve Desk Remote (/admin, /mobile, /status, /v1/*), Headscale client endpoints (/key, /ts2021, /machine,
  // /register, /noise, ...) simultaneously on one TCP port!
  const multiplexedPathsYaml = `        paths:
${headscalePathsYaml}
${pathYaml('/', 'Prefix', 'desk-api', 'http')}`;

  const hostRulesYaml = ipMode
    ? `    - http:\n${multiplexedPathsYaml}`
    : `    - host: ${yamlQuote(opts.domain)}
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: desk-api
                port:
                  name: http
    - host: ${yamlQuote(meshDomain)}
      http:
        paths:
${headscalePathsYaml}
    - http:
${multiplexedPathsYaml}`;

  const tlsHosts = [...new Set([opts.domain, meshDomain])].filter(h => !isIpv4(h));
  const tlsSectionYaml = tlsHosts.length
    ? `  tls:
    - hosts:
${tlsHosts.map(h => `        - ${yamlQuote(h)}`).join('\n')}
      secretName: ${yamlQuote(tlsSecret)}`
    : `  tls:
    - secretName: ${yamlQuote(tlsSecret)}`;

  const patchLiveYaml = `# Generated by scripts/render-k3s-config.mjs
apiVersion: apps/v1
kind: Deployment
metadata:
  name: desk-api
  namespace: desk-remote
spec:
  replicas: ${replicas}
  template:
    metadata:
      annotations:
        desk.remote/releases-digest: "${createHash('sha256').update(JSON.stringify(releaseSettings)).digest('hex')}"
    spec:
      initContainers:
        - name: migrate
          image: ${yamlQuote(image)}
      containers:
        - name: api
          image: ${yamlQuote(image)}
          env:
            - name: DESK_REGION
              value: ${yamlQuote(opts.region)}
            - name: DESK_PUBLIC_URL
              value: ${yamlQuote(publicOrigin)}
            - name: DESK_REDIS_PREFIX
              value: ${yamlQuote(`desk-${opts.region}`)}
            - name: DESK_STUN_URLS
              value: ${yamlQuote(rtcStun.join(','))}
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: desk-headscale
  namespace: desk-remote
spec:
  template:
    metadata:
      annotations:
        desk.remote/config-digest: "${createHash('sha256').update(headscaleConfigMapYaml).digest('hex')}"
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: desk-stun
  namespace: desk-remote
spec:
  replicas: ${stunPort === -1 ? 0 : 1}
  template:
    spec:
      containers:
        - name: stun
          image: ${yamlQuote(image)}
---
apiVersion: batch/v1
kind: CronJob
metadata:
  name: desk-postgres-backup
  namespace: desk-remote
spec:
  jobTemplate:
    spec:
      template:
        spec:
          containers:
            - name: pg-backup
              image: ${yamlQuote(image)}
              env:
${backupEnv.join('\n')}
---
apiVersion: batch/v1
kind: CronJob
metadata:
  name: desk-headscale-backup
  namespace: desk-remote
spec:
  jobTemplate:
    spec:
      template:
        spec:
          containers:
            - name: headscale-backup
              image: ${yamlQuote(image)}
              env:
${headscaleBackupEnv.join('\n')}
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: desk-ingress
  namespace: desk-remote
spec:
  defaultBackend:
    service:
      name: desk-api
      port:
        name: http
${tlsSectionYaml}
  rules:
${hostRulesYaml}
`;
  writePrivateFile(resolve(outDir, 'patch-live.yaml'), patchLiveYaml);

  // 4. Kustomization (`kustomization.yaml`)
  // kubectl resolves symlinks before traversing relative paths (e.g. macOS /var -> /private/var).
  const relBase = relative(realpathSync(outDir), realpathSync(resolve(repoRoot, 'deploy/k8s/base'))).replaceAll('\\', '/');
  const kustomizationYaml = `# Generated by scripts/render-k3s-config.mjs
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: desk-remote
resources:
  - ${relBase}
  - desk-secrets.yaml
  - headscale-config.yaml
patches:
  - path: patch-live.yaml
`;
  writePrivateFile(resolve(outDir, 'kustomization.yaml'), kustomizationYaml);

  // 5. Operator Summary (`credentials.env`, mode 0600)
  const credentialsEnv = [
    `# Desk Remote (${opts.region}) 生产环境核心凭据 — 请立即备份至企业密码库，切勿提交到 Git`,
    `DESK_REGION=${opts.region}`,
    `DESK_PUBLIC_URL=${publicOrigin}`,
    `DESK_ADMIN_CONSOLE_URL=${publicOrigin}/admin`,
    `DESK_PLATFORM_CONSOLE_URL=${publicOrigin}/admin#platform`,
    `DESK_MOBILE_URL=${publicOrigin}/mobile`,
    `DESK_STATUS_URL=${publicOrigin}/status`,
    `DESK_MESH_URL=${meshOrigin}`,
    `DESK_HTTPS_PORT=${opts.httpsPort}`,
    `DESK_STUN_PORT=${stunPort}`,
    `DESK_TLS_SECRET=${tlsSecret}`,
    `POSTGRES_PASSWORD=${pgPassword}`,
    `DESK_ADMIN_KEY=${adminKey}`,
    `DESK_DATA_KEY=${dataKey}`,
    `DESK_METRICS_TOKEN=${metricsToken}`,
    `DESK_BILLING_WEBHOOK_SECRET=${billingWebhookSecret}`,
    `DESK_BACKUP_PASSPHRASE=${backupPassphrase}`,
    `REDIS_PASSWORD=${redisPassword}`,
    `HEADSCALE_API_KEY=${headscaleApiKey}`,
  ];
  // Operator-supplied settings: persisted so re-runs (e.g. bootstrap-k3s.sh re-rendering after minting keys)
  // never silently drop them from desk-secrets.
  const persisted = [
    ['DESK_IMAGE', image],
    ['DESK_ALLOW_SELF_SIGNUP', allowSelfSignup],
    ...releaseSettings,
    ['DESK_STUN_URLS', rtcStun.join(',')],
    ['DESK_BACKUP_AGE_RECIPIENT', backupAgeRecipient],
    ['DESK_BASE_DOMAIN', baseDomain],
    ['DESK_ICP_NUMBER', icp],
    ['DESK_PSB_NUMBER', psb],
    ['DESK_MAIL_WEBHOOK_URL', mailWebhookUrl],
    ['DESK_MAIL_WEBHOOK_TOKEN', mailWebhookToken],
    ['DESK_BACKUP_S3_ENDPOINT', s3Endpoint],
    ['DESK_BACKUP_S3_URI', s3Uri],
    ['AWS_ACCESS_KEY_ID', s3AccessKey],
    ['AWS_SECRET_ACCESS_KEY', s3SecretKey],
    ['DESK_SMS_PROVIDER', smsProvider],
    ['DESK_ALIYUN_ACCESS_KEY_ID', aliyunKeyId],
    ['DESK_ALIYUN_ACCESS_KEY_SECRET', aliyunKeySecret],
    ['DESK_ALIYUN_SMS_SIGN_NAME', aliyunSignName],
    ['DESK_ALIYUN_SMS_TEMPLATE_CODE', aliyunTemplateCode],
    ['DESK_SMS_WEBHOOK_URL', smsWebhookUrl],
    ['DESK_SMS_WEBHOOK_TOKEN', smsWebhookToken],
  ];
  for (const [key, value] of persisted) {
    if (value) credentialsEnv.push(envLine(key, value));
  }
  credentialsEnv.push('');
  writePrivateFile(credentialsPath, credentialsEnv.join('\n'));

  console.log(JSON.stringify({
    ok: true,
    region: opts.region,
    image,
    httpsPort: opts.httpsPort,
    stunPort,
    stunNodePort: stunPort === -1 ? null : stunNodePort,
    outputDir: outDir,
    endpoints: {
      adminConsole: `${publicOrigin}/admin`,
      platformOps: `${publicOrigin}/admin#platform`,
      mobileWorkspace: `${publicOrigin}/mobile`,
      statusPage: `${publicOrigin}/status`,
      meshServer: meshOrigin,
      derpRelay: null,
      stun: stunPort === -1 ? null : `${stunDomain}:${stunPort}`,
    },
    files: [
      'kustomization.yaml',
      'desk-secrets.yaml',
      'headscale-config.yaml',
      'patch-live.yaml',
      'credentials.env',
    ],
  }, null, 2));
}

try {
  main();
} catch (error) {
  console.error(`错误: ${error.message}`);
  process.exit(1);
}
