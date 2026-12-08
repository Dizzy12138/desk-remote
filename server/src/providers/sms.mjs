import { createHmac, randomUUID } from 'node:crypto';
import { issue } from '../errors.mjs';

function percentEncodeAliyun(str) {
  return encodeURIComponent(String(str))
    .replace(/\+/g, '%20')
    .replace(/\*/g, '%2A')
    .replace(/%7E/g, '~');
}

/**
 * Normalizes a Mainland China 11-digit mobile number (`13800138000` / `+8613800138000` / `86-138-0013-8000`)
 * into canonical `+8613800138000`, or an international E.164 phone number (`+<7..15 digits>`).
 * Returns `null` if the string is not a valid phone number.
 */
export function normalizePhone(raw) {
  if (typeof raw !== 'string') return null;
  const cleaned = raw.trim().replace(/[\s()-]/g, '');
  if (/^1[3-9]\d{9}$/.test(cleaned)) {
    return `+86${cleaned}`;
  }
  const cnPrefixed = cleaned.match(/^(?:\+?86)(1[3-9]\d{9})$/);
  if (cnPrefixed) {
    return `+86${cnPrefixed[1]}`;
  }
  if (/^\+[1-9]\d{6,14}$/.test(cleaned)) {
    return cleaned;
  }
  return null;
}

/**
 * Pluggable SMS verification code sender.
 * Supports:
 *  - Aliyun Dysmsapi (`DESK_SMS_PROVIDER=aliyun`, pure Node HMAC-SHA1 signature, zero external SDK needed)
 *  - Generic HTTP JSON Webhook (`DESK_SMS_PROVIDER=webhook` + `DESK_SMS_WEBHOOK_URL`)
 *  - Disabled (`enabled: false`) until credentials are configured, allowing password-based phone/email auth immediately.
 */
export function createSmsProvider({
  provider = null,
  aliyunAccessKeyId = null,
  aliyunAccessKeySecret = null,
  aliyunSignName = null,
  aliyunTemplateCode = null,
  aliyunEndpoint = 'https://dysmsapi.aliyuncs.com/',
  webhookUrl = null,
  webhookToken = null,
  fetchImpl = fetch,
  log = null,
} = {}) {
  const mode = (provider || '').trim().toLowerCase() || (
    (aliyunAccessKeyId && aliyunAccessKeySecret && aliyunSignName && aliyunTemplateCode) ? 'aliyun'
      : (webhookUrl ? 'webhook' : 'disabled')
  );

  if (mode === 'aliyun' && aliyunAccessKeyId && aliyunAccessKeySecret && aliyunSignName && aliyunTemplateCode) {
    return {
      enabled: true,
      mode: 'aliyun',
      async send({ phone, code, purpose }) {
        // Aliyun Domestic SMS expects bare 11-digit number for +86 mobiles.
        const aliyunPhone = phone.startsWith('+86') ? phone.slice(3) : phone.replace(/^\+/, '');
        const params = {
          AccessKeyId: aliyunAccessKeyId,
          Action: 'SendSms',
          Format: 'JSON',
          PhoneNumbers: aliyunPhone,
          RegionId: 'cn-hangzhou',
          SignName: aliyunSignName,
          SignatureMethod: 'HMAC-SHA1',
          SignatureNonce: randomUUID(),
          SignatureVersion: '1.0',
          TemplateCode: aliyunTemplateCode,
          TemplateParam: JSON.stringify({ code }),
          Timestamp: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
          Version: '2017-05-25',
        };
        const canonical = Object.keys(params)
          .sort()
          .map(k => `${percentEncodeAliyun(k)}=${percentEncodeAliyun(params[k])}`)
          .join('&');
        const stringToSign = `POST&%2F&${percentEncodeAliyun(canonical)}`;
        const signature = createHmac('sha1', `${aliyunAccessKeySecret}&`).update(stringToSign, 'utf8').digest('base64');
        const body = `Signature=${percentEncodeAliyun(signature)}&${canonical}`;

        const res = await fetchImpl(aliyunEndpoint, {
          method: 'POST',
          headers: { 'content-type': 'application/x-www-form-urlencoded' },
          body,
          signal: AbortSignal.timeout(8_000),
        });
        const data = await res.json().catch(() => ({}));
        if (!res.ok || data.Code !== 'OK') {
          log?.error?.({ status: res.status, aliyunCode: data.Code, message: data.Message, purpose }, 'aliyun sms send failed');
          throw issue(502, 'SMS_SEND_FAILED', '短信发送失败，请稍后重试或改用密码登录');
        }
        return { ok: true };
      },
    };
  }

  if (mode === 'webhook' && webhookUrl) {
    return {
      enabled: true,
      mode: 'webhook',
      async send({ phone, code, purpose }) {
        const headers = { 'content-type': 'application/json' };
        if (webhookToken) headers.authorization = `Bearer ${webhookToken}`;
        const res = await fetchImpl(webhookUrl, {
          method: 'POST',
          headers,
          body: JSON.stringify({ phone, code, purpose }),
          signal: AbortSignal.timeout(8_000),
        });
        if (!res.ok) {
          log?.error?.({ status: res.status, purpose }, 'webhook sms send failed');
          throw issue(502, 'SMS_SEND_FAILED', '短信网关响应异常，请稍后重试');
        }
        return { ok: true };
      },
    };
  }

  return {
    enabled: false,
    mode: 'disabled',
    async send() {
      throw issue(503, 'SMS_NOT_CONFIGURED', '短信验证码通道尚未开启，请使用手机号或邮箱加密码登录');
    },
  };
}

export function smsFromEnvironment(environment, log = null) {
  return createSmsProvider({
    provider: environment.DESK_SMS_PROVIDER || null,
    aliyunAccessKeyId: environment.DESK_ALIYUN_ACCESS_KEY_ID || null,
    aliyunAccessKeySecret: environment.DESK_ALIYUN_ACCESS_KEY_SECRET || null,
    aliyunSignName: environment.DESK_ALIYUN_SMS_SIGN_NAME || null,
    aliyunTemplateCode: environment.DESK_ALIYUN_SMS_TEMPLATE_CODE || null,
    aliyunEndpoint: environment.DESK_ALIYUN_SMS_ENDPOINT || 'https://dysmsapi.aliyuncs.com/',
    webhookUrl: environment.DESK_SMS_WEBHOOK_URL || null,
    webhookToken: environment.DESK_SMS_WEBHOOK_TOKEN || null,
    log,
  });
}
