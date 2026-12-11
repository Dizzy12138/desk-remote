// Cross-replica forwarding for the session file spool.
//
// Each API replica keeps relayed session files on its own local disk. A request for an upload or file that
// another replica holds is streamed, unchanged, to that replica over the cluster network. The receiving
// replica authenticates the caller again; the shared key only marks the request as already forwarded so
// it is never forwarded twice.
import { createHash, timingSafeEqual } from 'node:crypto';
import { request as httpRequest } from 'node:http';

const forwardHeader = 'x-desk-spool-forward';
const hopByHop = new Set([
  'connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization', 'te', 'trailer', 'transfer-encoding',
  'upgrade', 'host', forwardHeader,
]);
const nodePattern = /^(?:10|127|172\.(?:1[6-9]|2\d|3[01])|192\.168)\.[\d.]+:\d{2,5}$|^\[[0-9a-fA-F:]+\]:\d{2,5}$/;

/**
 * Resolves the forwarding configuration. `node` is this replica's in-cluster `ip:port` (DESK_SPOOL_NODE, usually
 * the pod IP); `key` is DESK_INTERNAL_KEY, or derived from DESK_DATA_KEY so existing deployments need no new secret.
 */
export function spoolForwarding({ node = null, key = null, dataKey = null } = {}) {
  const secret = key || (dataKey ? createHash('sha256').update(`desk-spool-forward:${dataKey}`).digest('hex') : null);
  if (!node || !secret || !nodePattern.test(node)) return { node: null, enabled: false };
  return { node, secret, enabled: true };
}

/** True when the request was already forwarded by another replica (and must be served locally). */
export function wasForwarded(forwarding, request) {
  const supplied = request.headers[forwardHeader];
  if (!forwarding.enabled || typeof supplied !== 'string') return false;
  const a = Buffer.from(supplied);
  const b = Buffer.from(forwarding.secret);
  return a.length === b.length && timingSafeEqual(a, b);
}

/** Whether the spooled object recorded on `owner` must be served by another replica. */
export function needsForward(forwarding, request, owner) {
  return forwarding.enabled && Boolean(owner) && owner !== forwarding.node && nodePattern.test(owner) &&
    !wasForwarded(forwarding, request);
}

/**
 * Streams the request (method, path, headers and body) to `owner` and the response back to the client.
 * Resolves once the response has been fully relayed.
 */
export function forwardRequest(forwarding, request, reply, owner, { body = null } = {}) {
  const [host, port] = owner.startsWith('[')
    ? [owner.slice(1, owner.lastIndexOf(']')), owner.slice(owner.lastIndexOf(':') + 1)]
    : owner.split(':');
  const headers = {};
  for (const [name, value] of Object.entries(request.headers)) {
    if (!hopByHop.has(name.toLowerCase()) && value !== undefined) headers[name] = value;
  }
  headers[forwardHeader] = forwarding.secret;
  headers['x-forwarded-for'] = request.ip;

  reply.hijack();
  return new Promise(resolve => {
    const upstream = httpRequest({ host, port: Number(port), method: request.method, path: request.raw.url, headers });
    upstream.setTimeout(120_000, () => upstream.destroy(new Error('spool forward timed out')));
    const fail = error => {
      request.log.warn({ err: error, owner }, 'spool forward failed');
      if (!reply.raw.headersSent) {
        reply.raw.writeHead(503, { 'content-type': 'application/json; charset=utf-8' });
        reply.raw.end(JSON.stringify({ code: 'SPOOL_NODE_UNAVAILABLE', message: '文件所在的服务节点暂时不可用，请稍后重试' }));
      } else {
        reply.raw.destroy(error);
      }
      resolve();
    };
    upstream.on('error', fail);
    upstream.on('response', response => {
      const outgoing = {};
      for (const [name, value] of Object.entries(response.headers)) {
        if (!hopByHop.has(name.toLowerCase()) && value !== undefined) outgoing[name] = value;
      }
      reply.raw.writeHead(response.statusCode ?? 502, outgoing);
      response.pipe(reply.raw);
      response.on('end', resolve);
      response.on('error', fail);
    });
    request.raw.on('aborted', () => upstream.destroy());
    if (body && typeof body.pipe === 'function') {
      body.pipe(upstream);
    } else {
      upstream.end();
    }
  });
}
