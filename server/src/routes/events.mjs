import { controllerContext, hostContext } from '../auth.mjs';
import { one } from '../db.mjs';
import { inspectControllerSession } from '../services/sessions.mjs';
import { uuidPattern } from '../util.mjs';
import { loadLocalDeviceSnapshot } from './host.mjs';

function openSse(request, reply) {
  request.raw.socket?.setTimeout?.(0);
  request.raw.socket?.setNoDelay?.(true);
  reply.hijack();
  reply.raw.writeHead(200, {
    'content-type': 'text/event-stream; charset=utf-8',
    'cache-control': 'no-store',
    connection: 'keep-alive',
    'x-accel-buffering': 'no',
  });
  return {
    send(event, data) {
      if (reply.raw.writableEnded || reply.raw.destroyed) return;
      reply.raw.write(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
    },
    keepAlive() {
      if (reply.raw.writableEnded || reply.raw.destroyed) return;
      reply.raw.write(': keepalive\n\n');
    },
    onClose(cleanup) {
      let closed = false;
      const finish = () => {
        if (closed) return;
        closed = true;
        cleanup();
      };
      request.raw.on('close', finish);
      reply.raw.on('close', finish);
    },
  };
}

/**
 * Real-time Server-Sent Events (SSE) push channels replacing high-frequency polling.
 * Events are fanned out across all API pods through `app.desk.bus` (Redis Pub/Sub in multi-pod k3s).
 */
export default async function eventRoutes(app) {
  const { db, now, bus, metrics } = app.desk;

  async function hostBundle(host) {
    const localDevice = await loadLocalDeviceSnapshot(app, host);
    const job = await one(db, `
      SELECT p.lease, p.pin, p.source, p.expires FROM pairing_jobs p JOIN leases l ON l.id = p.lease
      WHERE p.device_id = $1 AND p.expires > $2 AND l.state = 'active' AND l.expires > $2
    `, [host.id, now()]);
    return { localDevice, pairingJob: job ?? null };
  }

  app.get('/v1/host/events', {
    schema: { tags: ['host'], summary: 'Real-time SSE push stream for host pairing, consent and disconnect events' },
  }, async (request, reply) => {
    const host = await hostContext(app, request);
    const initial = await hostBundle(host);
    const stream = openSse(request, reply);
    metrics.trackSse('host', 1);
    stream.send('snapshot', initial);

    const unsubscribe = bus.subscribe(`host:${host.id}`, async (event = {}) => {
      try {
        const snapshot = await hostBundle(host);
        stream.send('update', { ...event, type: event.type ?? 'changed', ...snapshot });
      } catch {
        // Ignore transient read errors; periodic fallback or next event will resync.
      }
    });
    const heartbeat = setInterval(() => stream.keepAlive(), 20_000);
    heartbeat.unref();

    stream.onClose(() => {
      clearInterval(heartbeat);
      unsubscribe();
      metrics.trackSse('host', -1);
    });
  });

  app.get('/v1/controller/events', {
    schema: {
      tags: ['controller'],
      summary: 'Real-time SSE push stream for controller session consent and lifecycle updates',
      querystring: {
        type: 'object', required: ['lease'],
        properties: { lease: { type: 'string', pattern: uuidPattern } },
      },
    },
  }, async (request, reply) => {
    const controller = await controllerContext(app, request);
    const leaseId = request.query.lease;
    const initial = await inspectControllerSession(app, { controllerId: controller.id, leaseId });
    const stream = openSse(request, reply);
    metrics.trackSse('controller', 1);
    stream.send('session', initial);

    const unsubscribe = bus.subscribe(`lease:${leaseId}`, async (event = {}) => {
      if (event.type === 'clipboard-updated' || event.type === 'file-transferred') {
        stream.send('update', event);
        return;
      }
      try {
        const current = await inspectControllerSession(app, { controllerId: controller.id, leaseId });
        stream.send('session', current);
      } catch (error) {
        stream.send('ended', {
          lease: leaseId,
          code: error.code ?? 'SESSION_EXPIRED',
          status: error.status ?? 409,
          message: error.message ?? '会话已结束',
        });
      }
    });
    const heartbeat = setInterval(() => stream.keepAlive(), 20_000);
    heartbeat.unref();

    stream.onClose(() => {
      clearInterval(heartbeat);
      unsubscribe();
      metrics.trackSse('controller', -1);
    });
  });
}
