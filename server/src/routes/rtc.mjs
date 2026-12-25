import { controllerContext, hostContext } from '../auth.mjs';
import { one, transaction } from '../db.mjs';
import { issue } from '../errors.mjs';

const invalid = () => issue(400, 'BAD_SIGNAL', '直连协商数据无效');
const limit = 65;

function validate(message, host) {
  const { kind, value } = message;
  if (kind === 'ice') {
    if (value.length > 1024 || /[\r\n]/.test(value) ||
        !/^candidate:\S+ 1 udp \d+ \S+ \d+ typ (host|srflx|prflx)( |$)/i.test(value)) throw invalid();
    return;
  }
  if (kind !== (host ? 'offer' : 'answer') || !value.startsWith('v=0') ||
      !/^a=fingerprint:sha-256 /im.test(value) || /a=candidate:|a=ice-lite|m=audio|m=application (?!9 UDP\/DTLS\/SCTP webrtc-datachannel)/i.test(value) ||
      !/^m=video \d+ UDP\/TLS\/RTP\/SAVPF /im.test(value)) throw invalid();
}

// Only setup metadata. One bounded mailbox per direction, deleted atomically with the lease.
export default async function rtcRoutes(app) {
  for (const role of ['host', 'controller']) {
    const host = role === 'host';
    const mine = host ? 'rtc_host' : 'rtc_controller';
    const other = host ? 'rtc_controller' : 'rtc_host';
    const owner = host ? 'device_id' : 'controller_id';
    app.post('/v1/' + role + '/sessions/:id/rtc', {
      bodyLimit: 98304,
      config: { rateLimit: { max: 600, timeWindow: '1 minute', keyGenerator: r => r.ip + ':' + r.params.id } },
      schema: { tags: [role], body: {
        type: 'object', required: ['after', 'offset', 'messages'], additionalProperties: false,
        properties: {
          after: { type: 'integer', minimum: 0, maximum: limit },
          offset: { type: 'integer', minimum: 0, maximum: limit },
          messages: { type: 'array', maxItems: limit, items: {
            type: 'object', required: ['kind', 'value'], additionalProperties: false,
            properties: { kind: { type: 'string', enum: ['offer', 'answer', 'ice'] },
              value: { type: 'string', maxLength: 32768 } },
          } },
        },
      } },
    }, async request => {
      const identity = await (host ? hostContext : controllerContext)(app, request);
      const { after, offset, messages } = request.body;
      for (const message of messages) validate(message, host);
      const { db, now } = app.desk;
      return transaction(db, async client => {
        const row = await one(client, `
          SELECT ${mine} AS sent, ${other} AS received, expires FROM leases
          WHERE id = $1 AND ${owner} = $2 AND rtc AND state = 'active'
            AND stream_path IS DISTINCT FROM 'relay' FOR UPDATE
        `, [request.params.id, identity.id]);
        if (!row || row.expires <= now()) throw issue(403, 'RTC_CLOSED', '直连会话已结束或尚未批准');
        if (after > row.received.length || offset > row.sent.length || offset + messages.length > limit) throw invalid();
        // A lost response can be retried verbatim without duplicating SDP or ICE.
        for (const [i, message] of messages.entries()) {
          const existing = row.sent[offset + i];
          if (existing) {
            if (existing.kind !== message.kind || existing.value !== message.value) throw invalid();
          } else {
            if (message.kind !== 'ice' && row.sent.some(s => s.kind !== 'ice')) throw invalid();
            row.sent.push(message);
          }
        }
        if (messages.length) {
          await client.query(`UPDATE leases SET ${mine} = $1::jsonb WHERE id = $2`,
            [JSON.stringify(row.sent), request.params.id]);
        }
        return { messages: row.received.slice(after), sent: row.sent.length };
      });
    });
  }
}
