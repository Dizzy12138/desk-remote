import { controllerContext, hostContext } from '../auth.mjs';
import { one } from '../db.mjs';
import { DeskError } from '../errors.mjs';
import { inspectControllerSession } from '../services/sessions.mjs';
import { uuidPattern } from '../util.mjs';
import { loadLocalDeviceSnapshot } from './host.mjs';

function openSse(request, reply, openStreams) {
  request.raw.socket?.setTimeout?.(0);
  request.raw.socket?.setNoDelay?.(true);
  reply.hijack();
  reply.raw.writeHead(200, {
    'content-type': 'text/event-stream; charset=utf-8',
    'cache-control': 'no-store',
    connection: 'keep-alive',
    'x-accel-buffering': 'no',
  });
  const writable = () => !reply.raw.writableEnded && !reply.raw.destroyed;
  let closed = false;
  let cleanup = () => {};
  const finish = () => {
    if (closed) return;
    closed = true;
    openStreams.delete(stream);
    cleanup();
  };
  const stream = {
    send(event, data) {
      if (writable()) reply.raw.write(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
    },
    keepAlive() {
      if (writable()) reply.raw.write(': keepalive\n\n');
    },
    /** Ends the stream; the client reconnects (and re-authenticates) if it still wants updates. */
    end() {
      if (writable()) reply.raw.end();
      finish();
    },
    /**
     * Registers the teardown. The client may already have gone away while the route awaited its first snapshot, in
     * which case 'close' has been emitted already and would never fire again, leaking the subscription and timer.
     */
    onClose(teardown) {
      if (closed) {
        teardown();
        return;
      }
      cleanup = teardown;
      request.raw.on('close', finish);
      reply.raw.on('close', finish);
      if (reply.raw.destroyed || request.raw.socket?.destroyed || !request.raw.socket) finish();
    },
  };
  openStreams.add(stream);
  return stream;
}

/**
 * Real-time Server-Sent Events (SSE) push channels replacing high-frequency polling.
 * Events are fanned out across all API pods through `app.desk.bus` (Redis Pub/Sub in multi-pod k3s).
 */
export default async function eventRoutes(app) {
  const { db, now, bus, metrics } = app.desk;
  // Open streams on this pod, ended on shutdown so a rolling update does not wait for every client to time out and
  // clients reconnect to a pod that is still serving.
  const openStreams = new Set();
  app.addHook('preClose', async () => {
    for (const stream of [...openStreams]) stream.end();
  });

  /** True while the device may still use its stream (not deleted, paused, or in a paused organization). */
  async function hostStillValid(host) {
    return Boolean(await one(db, `
      SELECT 1 FROM devices d JOIN organizations o ON o.id = d.org_id WHERE d.id = $1 AND NOT d.disabled AND NOT o.disabled
    `, [host.id]));
  }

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
    const stream = openSse(request, reply, openStreams);
    metrics.trackSse('host', 1);
    stream.send('snapshot', initial);

    const unsubscribe = bus.subscribe(`host:${host.id}`, async (event = {}) => {
      try {
        if (event.type === 'device-deleted' || event.type === 'device-disabled' || !await hostStillValid(host)) {
          stream.send('ended', { type: event.type ?? 'device-unavailable', code: 'DEVICE_UNAUTHORIZED', status: 401,
            message: '设备凭据无效或已暂停' });
          stream.end();
          return;
        }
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
    const stream = openSse(request, reply, openStreams);
    metrics.trackSse('controller', 1);
    stream.send('session', initial);

    const unsubscribe = bus.subscribe(`lease:${leaseId}`, async (event = {}) => {
      if (['clipboard-updated', 'file-transferred', 'file-offered', 'file-delivered'].includes(event.type)) {
        stream.send('update', event);
        return;
      }
      try {
        const current = await inspectControllerSession(app, { controllerId: controller.id, leaseId });
        stream.send('session', current);
      } catch (error) {
        // Only a definite answer about the lease ends the stream; a transient failure (database hiccup) does not.
        if (!(error instanceof DeskError) || error.status >= 500) return;
        stream.send('ended', {
          lease: leaseId,
          code: error.code ?? 'SESSION_EXPIRED',
          status: error.status ?? 409,
          message: error.message ?? '会话已结束',
        });
        // The lease is gone for good; keeping the stream open would hold the subscription until the client gives up.
        stream.end();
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
