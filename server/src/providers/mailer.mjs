import { issue } from '../errors.mjs';

/**
 * Vendor-neutral transactional email dispatcher (self-service signup verification & trial reminders).
 * - With `webhookUrl` (`DESK_MAIL_WEBHOOK_URL`): delivers JSON `{ from, to, subject, text, html, category }` over HTTPS
 *   to any mail relay / transactional email adapter (Aliyun DirectMail, Tencent SES, Postmark, Resend, internal SMTP bridge)
 *   without locking the codebase to a cloud vendor SDK.
 * - Without `webhookUrl`: logs delivery metadata (`mode: 'log'`) so local development and air-gapped on-prem work out of the box.
 */
export function createMailer({
  webhookUrl = null,
  webhookToken = null,
  fromAddress = 'noreply@deskremote.example.com',
  log = null,
  fetchImpl = fetch,
} = {}) {
  if (!webhookUrl) {
    return {
      mode: 'log',
      async send({ to, subject, category = 'transactional' }) {
        log?.info?.({ to, subject, category }, 'mail delivery skipped (DESK_MAIL_WEBHOOK_URL not set)');
        return { delivered: false, mode: 'log' };
      },
    };
  }

  const endpoint = new URL(webhookUrl);
  if (endpoint.protocol !== 'https:' && endpoint.hostname !== '127.0.0.1') {
    throw new Error('DESK_MAIL_WEBHOOK_URL 必须为 HTTPS 地址（或本机 127.0.0.1 测试地址）。');
  }

  return {
    mode: 'webhook',
    async send({ to, subject, text, html, category = 'transactional' }) {
      const headers = { 'content-type': 'application/json' };
      if (webhookToken) headers.authorization = `Bearer ${webhookToken}`;
      let response;
      try {
        response = await fetchImpl(endpoint, {
          method: 'POST',
          headers,
          body: JSON.stringify({ from: fromAddress, to, subject, text, html, category }),
          redirect: 'error',
          signal: AbortSignal.timeout(6_000),
        });
      } catch (err) {
        log?.error?.({ err, to, category }, 'mail webhook request failed');
        throw issue(502, 'MAIL_DELIVERY_FAILED', '验证邮件发送失败，请稍后重试');
      }
      if (!response.ok) {
        log?.error?.({ status: response.status, to, category }, 'mail webhook returned non-2xx');
        throw issue(502, 'MAIL_DELIVERY_FAILED', '验证邮件发送失败，请稍后重试');
      }
      return { delivered: true, mode: 'webhook' };
    },
  };
}
