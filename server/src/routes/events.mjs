import { controllerContext, hostContext } from '../auth.mjs';
import { isDeepStrictEqual } from 'node:util';
import { DeskError } from '../errors.mjs';
import { inspectControllerSession } from '../services/sessions.mjs';
import { uuidPattern } from '../util.mjs';
import { loadHostBundle } from './host.mjs';

// A rolling upgrade can briefly share a Redis bus with an older replica.
// Never ask a client to retrieve, send or retry data through that replica.
const retiredEvents = new Set(['clipboard-updated', 'file-transferred', 'file-relay-requested', 'lock-requested']);
function retiredEvent(event) {
  if (retiredEvents.has(event.type)) return true;
  // Old replicas might send an enable command. Only deliver explicit full resets.
  return event.type === 'controls-changed' &&
    ['privacyScreen', 'blockInput', 'lockOnEnd'].some(key => event.controls?.[key] !== false);
}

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
  const { bus, metrics } = app.desk;
  // Open streams on this pod, ended on shutdown so a rolling update does not wait for every client to time out and
  // clients reconnect to a pod that is still serving.
  const openStreams = new Set();
  app.addHook('preClose', async () => {
    for (const stream of [...openStreams]) stream.end();
  });

  // Subscribe before reading the initial snapshot and serialize subsequent
  // reads: a disconnect in that window must not be lost or overtaken by an
  // earlier active snapshot. Redis is best effort, so the existing keepalive
  // timer also reconciles state when a publication was missed entirely.
  async function watch(request, reply, { kind, topic, read, initialEvent, update, ended }) {
    let stream;
    let closed = false;
    let current;
    const ready = Promise.withResolvers();
    let queue = ready.promise;
    const receive = (event = {}) => {
      if (closed || retiredEvent(event)) return;
      queue = queue.then(async () => {
        if (closed) return;
        try {
          const next = await read();
          if (closed || (event.type === 'resync' && isDeepStrictEqual(next, current))) return;
          current = next;
          update(stream, event, next);
        } catch (error) {
          // Only a definite answer ends the stream. Retry transient errors
          // on the next event or keepalive.
          if (closed || !(error instanceof DeskError) || error.status >= 500) return;
          stream.send('ended', ended(event, error));
          stream.end();
        }
      });
    };
    const unsubscribe = bus.subscribe(topic, receive);
    try {
      current = await read();
      stream = openSse(request, reply, openStreams);
      metrics.trackSse(kind, 1);
      stream.send(initialEvent, current);
      const heartbeat = setInterval(() => {
        stream.keepAlive();
        receive({ type: 'resync' });
      }, 20_000);
      heartbeat.unref();
      stream.onClose(() => {
        closed = true;
        clearInterval(heartbeat);
        unsubscribe();
        metrics.trackSse(kind, -1);
      });
    } catch (error) {
      closed = true;
      unsubscribe();
      throw error;
    } finally {
      ready.resolve();
    }
  }

  app.get('/v1/host/events', {
    schema: { tags: ['host'], summary: 'Real-time SSE push stream for host pairing, consent and disconnect events' },
  }, async (request, reply) => {
    const host = await hostContext(app, request);
    await watch(request, reply, {
      kind: 'host', topic: `host:${host.id}`, initialEvent: 'snapshot',
      read: () => loadHostBundle(app, host, request),
      update: (stream, event, snapshot) => stream.send('update', { ...event, type: event.type ?? 'changed', ...snapshot }),
      ended: (event, error) => ({ type: event.type ?? 'device-unavailable', ...error.toJSON(), status: error.status }),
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
    const leaseId = request.query.lease;
    await watch(request, reply, {
      kind: 'controller', topic: `lease:${leaseId}`, initialEvent: 'session',
      async read() {
        const controller = await controllerContext(app, request);
        return inspectControllerSession(app, { controllerId: controller.id, leaseId });
      },
      update(stream, event, snapshot) {
        if (['file-offered', 'file-delivered'].includes(event.type)) stream.send('update', event);
        else stream.send('session', snapshot);
      },
      ended: (_event, error) => ({ lease: leaseId, ...error.toJSON(), status: error.status }),
    });
  });
}
