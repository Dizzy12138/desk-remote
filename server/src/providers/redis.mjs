import { EventEmitter } from 'node:events';
import Redis from 'ioredis';

/**
 * Multi-instance coordination & real-time event bus.
 * - With `redisUrl`: uses Redis Pub/Sub for cross-pod SSE push, Redis KV for short-TTL caches, and exposes `client`
 *   for cluster-wide `@fastify/rate-limit`.
 * - Without `redisUrl` (single-instance / lightweight on-prem): falls back to an in-memory bus with zero Redis dependency.
 */
export async function createClusterBus({ redisUrl = null, keyPrefix = 'desk', log = null } = {}) {
  const listeners = new EventEmitter();
  listeners.setMaxListeners(0);

  if (!redisUrl) {
    const memoryCache = new Map();
    return {
      mode: 'memory',
      rateLimitClient: null,
      async ping() { return true; },
      async emit(topic, payload = {}) {
        listeners.emit(topic, payload);
      },
      subscribe(topic, handler) {
        listeners.on(topic, handler);
        return () => listeners.off(topic, handler);
      },
      async cacheGet(key) {
        const entry = memoryCache.get(key);
        if (!entry) return null;
        if (entry.expires <= Date.now()) {
          memoryCache.delete(key);
          return null;
        }
        return entry.value;
      },
      async cacheSet(key, value, ttlMs) {
        memoryCache.set(key, { value, expires: Date.now() + ttlMs });
      },
      async cacheDel(key) {
        memoryCache.delete(key);
      },
      async close() {
        memoryCache.clear();
        listeners.removeAllListeners();
      },
    };
  }

  const channel = `${keyPrefix}:events`;
  const client = new Redis(redisUrl, { maxRetriesPerRequest: 2, lazyConnect: true, enableReadyCheck: true });
  const subscriber = new Redis(redisUrl, { maxRetriesPerRequest: null, lazyConnect: true, enableReadyCheck: true });

  client.on('error', err => log?.warn?.({ err }, 'redis client error'));
  subscriber.on('error', err => log?.warn?.({ err }, 'redis subscriber error'));

  await Promise.all([client.connect(), subscriber.connect()]);
  await subscriber.subscribe(channel);

  subscriber.on('message', (incomingChannel, raw) => {
    if (incomingChannel !== channel) return;
    try {
      const { topic, payload } = JSON.parse(raw);
      if (typeof topic === 'string') listeners.emit(topic, payload);
    } catch (err) {
      log?.warn?.({ err }, 'invalid cluster event message');
    }
  });

  return {
    mode: 'redis',
    rateLimitClient: client,
    async ping() {
      return (await client.ping()) === 'PONG';
    },
    // Realtime delivery is best effort and always follows a committed database change: a Redis outage must not turn
    // that change into a client-visible 500 (clients resynchronise from the database on reconnect).
    async emit(topic, payload = {}) {
      try {
        await client.publish(channel, JSON.stringify({ topic, payload }));
      } catch (err) {
        log?.warn?.({ err, topic, type: payload?.type }, 'realtime event delivery failed');
      }
    },
    subscribe(topic, handler) {
      listeners.on(topic, handler);
      return () => listeners.off(topic, handler);
    },
    async cacheGet(key) {
      const raw = await client.get(`${keyPrefix}:cache:${key}`);
      return raw ? JSON.parse(raw) : null;
    },
    async cacheSet(key, value, ttlMs) {
      await client.set(`${keyPrefix}:cache:${key}`, JSON.stringify(value), 'PX', Math.max(1, Math.round(ttlMs)));
    },
    async cacheDel(key) {
      await client.del(`${keyPrefix}:cache:${key}`);
    },
    async close() {
      listeners.removeAllListeners();
      await subscriber.unsubscribe(channel).catch(() => {});
      await Promise.all([subscriber.quit().catch(() => subscriber.disconnect()), client.quit().catch(() => client.disconnect())]);
    },
  };
}
