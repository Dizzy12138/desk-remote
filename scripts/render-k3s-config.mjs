#!/usr/bin/env node
/**
 * Desk Remote Production k3s Manifest & Secret Generator (`cn` bare-metal / `global` cloud VM).
 *
 * Generates an isolated, 0600-protected Kustomize overlay directory with cryptographically random
 * secrets (preserving existing keys across re-runs so DESK_DATA_KEY and POSTGRES_PASSWORD are never
 * accidentally rotated), Headscale database-policy ConfigMap, self-hosted authenticated DERP map,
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
 */
import { randomBytes } from 'node:crypto';
import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), '..');

function urlSafeSecret(bytes = 32) {
  return randomBytes(bytes).toString('base64url');
}

function parseArgs(argv) {
  const opts = {
    region: 'cn',
    domain: '',
    meshDomain: '',
    derpDomain: '',
    baseDomain: '',
    extraDerps: [],
    httpsPort: 443,
    stunPort: 3478,
    derpIpv4: '',
    derpInsecureTls: false,
    replicas: null,
    image: 'ghcr.io/dizzy12138/desk-remote-server:1.0.0',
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
    headscaleApiKey: 'PENDING_HEADSCALE_BOOTSTRAP',
    allowSelfSignup: 'true',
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
      case '--derp-domain': opts.derpDomain = next().trim().toLowerCase(); break;
      case '--base-domain': opts.baseDomain = next().trim().toLowerCase(); break;
      case '--extra-derp': opts.extraDerps.push(next().trim().toLowerCase()); break;
      case '--https-port': opts.httpsPort = Number(next()); break;
      case '--stun-port': opts.stunPort = Number(next()); break;
      case '--derp-ipv4': opts.derpIpv4 = next().trim(); break;
      case '--derp-insecure-tls': opts.derpInsecureTls = true; break;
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
      case '--allow-self-signup': opts.allowSelfSignup = next().trim(); break;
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
  --derp-domain <host>          本区主 DERP 中继域名（默认 derp.<domain>；纯 IP 模式下同 <domain> 按路径复用）
  --extra-derp <host>           追加同区域备用 DERP 域名（可多次传入，如国内多线云主机）
  --https-port <1..65535>       公网 HTTPS 映射端口（默认 443，支持非标公网 NAT 端口如 44205）
  --stun-port <-1|1..65535>     公网 DERP STUN UDP 端口（默认 3478；未映射 UDP 时传 -1 禁用 STUN）
  --derp-ipv4 <ip>              可选指定主 DERP 节点公网 IPv4（避免 DNS 尚未生效时中继解析失败）
  --derp-insecure-tls           允许客户端信任自签名 DERP 引导证书（纯 IP / 未签发公网 CA 证书过渡期使用）
  --base-domain <host>          组织专属子域根域名（例如 deskremote.cn -> <slug>.deskremote.cn）
  --replicas <N>                desk-api Pod 副本数（默认 cn=3, global=2）
  --image <repo:tag>            服务端镜像（默认 ghcr.io/dizzy12138/desk-remote-server:1.0.0）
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
  --output <dir>                输出目录（默认 local/k3s-<region>）`);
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
    if ((val.startsWith('"') && val.endsWith('"')) || (val.startsWith("'") && val.endsWith("'"))) {
      val = val.slice(1, -1);
    }
    if (val) map.set(key, val);
  }
  return map;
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
  const derpDomain = opts.derpDomain || (ipMode ? opts.domain : `derp.${opts.domain}`);
  for (const h of [meshDomain, derpDomain, ...opts.extraDerps]) {
    if (!validHostname(h)) throw new Error(`域名或 IP 格式无效：${h}`);
  }
  if (!Number.isInteger(opts.httpsPort) || opts.httpsPort < 1 || opts.httpsPort > 65535) {
    throw new Error('--https-port 必须为 1..65535 之间的整数');
  }
  const stunPort = opts.stunPort === 0 ? -1 : opts.stunPort;
  if (!Number.isInteger(stunPort) || (stunPort !== -1 && (stunPort < 1 || stunPort > 65535))) {
    throw new Error('--stun-port 必须为 -1（禁用 STUN）或 1..65535 之间的整数');
  }
  const derpIpv4 = opts.derpIpv4 || (ipMode ? opts.domain : '');
  if (derpIpv4 && !isIpv4(derpIpv4)) {
    throw new Error('--derp-ipv4 必须为有效的 IPv4 地址');
  }

  const portSuffix = opts.httpsPort === 443 ? '' : `:${opts.httpsPort}`;
  const publicOrigin = `https://${opts.domain}${portSuffix}`;
  const meshOrigin = `https://${meshDomain}${portSuffix}`;
  const derpOrigin = `https://${derpDomain}${portSuffix}`;

  const replicas = Number.isInteger(opts.replicas) && opts.replicas >= 1
    ? opts.replicas
    : (opts.region === 'cn' ? 3 : 2);
  const tlsSecret = opts.tlsSecret || `desk-${opts.region}-tls`;
  const mailFrom = opts.mailFrom || `noreply@${opts.baseDomain || (ipMode ? 'deskremote.local' : opts.domain)}`;
  const s3Uri = opts.s3Uri || `s3://desk-remote-backups-${opts.region}/postgres`;
  const outDir = resolve(process.cwd(), opts.output || `local/k3s-${opts.region}`);
  mkdirSync(outDir, { recursive: true, mode: 0o700 });
  chmodSync(outDir, 0o700);

  const credentialsPath = resolve(outDir, 'credentials.env');
  const existing = loadExistingEnv(credentialsPath);

  const pgPassword = existing.get('POSTGRES_PASSWORD') || urlSafeSecret(24);
  const adminKey = existing.get('DESK_ADMIN_KEY') || urlSafeSecret(36);
  const dataKey = existing.get('DESK_DATA_KEY') || urlSafeSecret(36);
  const metricsToken = existing.get('DESK_METRICS_TOKEN') || urlSafeSecret(28);
  const billingWebhookSecret = existing.get('DESK_BILLING_WEBHOOK_SECRET') || urlSafeSecret(32);
  const backupPassphrase = existing.get('DESK_BACKUP_PASSPHRASE') || urlSafeSecret(36);
  const headscaleApiKey = opts.headscaleApiKey !== 'PENDING_HEADSCALE_BOOTSTRAP'
    ? opts.headscaleApiKey
    : (existing.get('HEADSCALE_API_KEY') || 'PENDING_HEADSCALE_BOOTSTRAP');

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
    ['REDIS_URL', 'redis://desk-redis:6379/0'],
    ['DESK_ADMIN_KEY', adminKey],
    ['DESK_DATA_KEY', dataKey],
    ['DESK_METRICS_TOKEN', metricsToken],
    ['DESK_BILLING_WEBHOOK_SECRET', billingWebhookSecret],
    ['DESK_HEADSCALE_SHARDS', shardsJson],
    ['DESK_ALLOW_SELF_SIGNUP', opts.allowSelfSignup],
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

  if (opts.baseDomain) secretEntries.push(['DESK_BASE_DOMAIN', opts.baseDomain]);
  if (opts.icp) secretEntries.push(['DESK_ICP_NUMBER', opts.icp]);
  if (opts.psb) secretEntries.push(['DESK_PSB_NUMBER', opts.psb]);
  if (opts.mailWebhookUrl) secretEntries.push(['DESK_MAIL_WEBHOOK_URL', opts.mailWebhookUrl]);
  if (opts.mailWebhookToken) secretEntries.push(['DESK_MAIL_WEBHOOK_TOKEN', opts.mailWebhookToken]);
  if (smsProvider) secretEntries.push(['DESK_SMS_PROVIDER', smsProvider]);
  if (aliyunKeyId) secretEntries.push(['DESK_ALIYUN_ACCESS_KEY_ID', aliyunKeyId]);
  if (aliyunKeySecret) secretEntries.push(['DESK_ALIYUN_ACCESS_KEY_SECRET', aliyunKeySecret]);
  if (aliyunSignName) secretEntries.push(['DESK_ALIYUN_SMS_SIGN_NAME', aliyunSignName]);
  if (aliyunTemplateCode) secretEntries.push(['DESK_ALIYUN_SMS_TEMPLATE_CODE', aliyunTemplateCode]);
  if (smsWebhookUrl) secretEntries.push(['DESK_SMS_WEBHOOK_URL', smsWebhookUrl]);
  if (smsWebhookToken) secretEntries.push(['DESK_SMS_WEBHOOK_TOKEN', smsWebhookToken]);
  if (opts.s3AccessKey) secretEntries.push(['AWS_ACCESS_KEY_ID', opts.s3AccessKey]);
  if (opts.s3SecretKey) secretEntries.push(['AWS_SECRET_ACCESS_KEY', opts.s3SecretKey]);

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

  // 2. Headscale + Regional Authenticated DERP ConfigMap (`headscale-config.yaml`)
  const regionId = opts.region === 'cn' ? 901 : 902;
  const regionCode = opts.region === 'cn' ? 'desk-cn' : 'desk-global';
  const regionName = opts.region === 'cn' ? 'Desk Remote Mainland China' : 'Desk Remote Global';
  const allDerpHosts = [derpDomain, ...opts.extraDerps];
  const derpNodesYaml = allDerpHosts.map((host, idx) => {
    const lines = [
      `          - name: ${yamlQuote(`${regionCode}-${idx + 1}`)}`,
      `            regionid: ${regionId}`,
      `            hostname: ${yamlQuote(host)}`,
      `            stunport: ${stunPort}`,
      `            derpport: ${opts.httpsPort}`,
      `            ipv4: ${yamlQuote(idx === 0 ? derpIpv4 : '')}`,
      '            ipv6: ""',
    ];
    if (opts.derpInsecureTls) {
      lines.push('            insecurefortests: true');
    }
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
${derpNodesYaml}
`;
  writePrivateFile(resolve(outDir, 'headscale-config.yaml'), headscaleConfigMapYaml);

  // 3. Live regional patch (`patch-live.yaml`)
  const backupEnv = [
    '                - name: DESK_REGION',
    `                  value: ${yamlQuote(opts.region)}`,
    '                - name: DESK_BACKUP_S3_URI',
    `                  value: ${yamlQuote(s3Uri)}`,
  ];
  if (opts.s3Endpoint) {
    backupEnv.push(
      '                - name: DESK_BACKUP_S3_ENDPOINT',
      `                  value: ${yamlQuote(opts.s3Endpoint)}`,
    );
  }

  // Hostless path-multiplexed rule lets pure-IP access (bypassing Mainland China IDC unfiled-domain SNI blocks)
  // serve Desk Remote (/admin, /mobile, /status, /v1/*), Headscale (/key, /ts2021, /machine, /register, /noise, /api/*),
  // and DERP (/derp*) simultaneously on one TCP port!
  const multiplexedPathsYaml = `        paths:
          - path: /derp
            pathType: Prefix
            backend:
              service:
                name: desk-derp
                port:
                  name: derp-https
          - path: /key
            pathType: Prefix
            backend:
              service:
                name: desk-headscale
                port:
                  name: http
          - path: /ts2021
            pathType: Prefix
            backend:
              service:
                name: desk-headscale
                port:
                  name: http
          - path: /machine
            pathType: Prefix
            backend:
              service:
                name: desk-headscale
                port:
                  name: http
          - path: /register
            pathType: Prefix
            backend:
              service:
                name: desk-headscale
                port:
                  name: http
          - path: /noise
            pathType: Prefix
            backend:
              service:
                name: desk-headscale
                port:
                  name: http
          - path: /api
            pathType: Prefix
            backend:
              service:
                name: desk-headscale
                port:
                  name: http
          - path: /
            pathType: Prefix
            backend:
              service:
                name: desk-api
                port:
                  name: http`;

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
          - path: /
            pathType: Prefix
            backend:
              service:
                name: desk-headscale
                port:
                  name: http
    - host: ${yamlQuote(derpDomain)}
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: desk-derp
                port:
                  name: derp-https
    - http:
${multiplexedPathsYaml}`;

  const tlsHosts = [...new Set([opts.domain, meshDomain, derpDomain])].filter(h => !isIpv4(h));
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
    spec:
      initContainers:
        - name: migrate
          image: ${yamlQuote(opts.image)}
      containers:
        - name: api
          image: ${yamlQuote(opts.image)}
          env:
            - name: DESK_REGION
              value: ${yamlQuote(opts.region)}
            - name: DESK_PUBLIC_URL
              value: ${yamlQuote(publicOrigin)}
            - name: DESK_REDIS_PREFIX
              value: ${yamlQuote(`desk-${opts.region}`)}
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
              image: ${yamlQuote(opts.image)}
              env:
${backupEnv.join('\n')}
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
  const relBase = relative(outDir, resolve(repoRoot, 'deploy/k8s/base')).replaceAll('\\', '/');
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
    `DESK_DERP_URL=${derpOrigin}`,
    `DESK_HTTPS_PORT=${opts.httpsPort}`,
    `DESK_STUN_PORT=${stunPort}`,
    `DESK_TLS_SECRET=${tlsSecret}`,
    `POSTGRES_PASSWORD=${pgPassword}`,
    `DESK_ADMIN_KEY=${adminKey}`,
    `DESK_DATA_KEY=${dataKey}`,
    `DESK_METRICS_TOKEN=${metricsToken}`,
    `DESK_BILLING_WEBHOOK_SECRET=${billingWebhookSecret}`,
    `DESK_BACKUP_PASSPHRASE=${backupPassphrase}`,
    `HEADSCALE_API_KEY=${headscaleApiKey}`,
    '',
  ].join('\n');
  writePrivateFile(credentialsPath, credentialsEnv);

  console.log(JSON.stringify({
    ok: true,
    region: opts.region,
    httpsPort: opts.httpsPort,
    stunPort,
    outputDir: outDir,
    endpoints: {
      adminConsole: `${publicOrigin}/admin`,
      platformOps: `${publicOrigin}/admin#platform`,
      mobileWorkspace: `${publicOrigin}/mobile`,
      statusPage: `${publicOrigin}/status`,
      meshServer: meshOrigin,
      derpRelay: derpOrigin,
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
