import { all } from '../db.mjs';
import { issue } from '../errors.mjs';
import { nodeTag } from '../providers/headscale.mjs';
import { hash } from '../util.mjs';
import { controllerHostMap } from './devices.mjs';

const policyLockNamespace = 7_315_202;
// Policy is refreshed every 30 s. A stuck publisher must eventually cease
// reporting a synchronized mesh even if its request never rejects.
const syncLifetimeMs = 75_000;

/**
 * Publishes network access policies per Headscale shard.
 * - Serialized per shard across instances via two-key PostgreSQL advisory lock `(7315202, hashtext(shardId))`.
 * - Coalesces concurrent requests (with optional `debounceMs` window) so bursts of session changes produce one write.
 * - Skips redundant Headscale HTTP writes when the policy digest last written to the shard by any instance is unchanged
 *   (`force` overrides).
 */
export function createPolicyPublisher({ db, network, now, log, metrics = null, debounceMs = 0 }) {
  const shardStates = new Map();

  function stateFor(shardId) {
    let state = shardStates.get(shardId);
    if (!state) {
      state = { running: Promise.resolve(), queued: null, readyUntil: 0 };
      shardStates.set(shardId, state);
    }
    return state;
  }

  async function publishShardOnce(shardId, { force = false } = {}) {
    const shard = network.forShard(shardId);
    const state = stateFor(shardId);
    const client = await db.connect();
    try {
      await client.query('SELECT pg_advisory_lock($1, hashtext($2))', [policyLockNamespace, shardId]);
      const hostMap = await controllerHostMap(client);
      const controllerTag = id => (hostMap.has(id) ? nodeTag('host', hostMap.get(id)) : nodeTag('controller', id));

      const controllers = (await all(client, `
        SELECT c.id FROM controllers c JOIN organizations o ON o.id = c.org_id WHERE o.network_shard = $1 ORDER BY c.id
      `, [shardId])).map(({ id }) => controllerTag(id));

      const hosts = (await all(client, `
        SELECT d.id FROM devices d JOIN organizations o ON o.id = d.org_id WHERE o.network_shard = $1 ORDER BY d.id
      `, [shardId])).map(({ id }) => nodeTag('host', id));

      const tags = [...new Set([...controllers, ...hosts])].sort();
      // Assignment permits requesting a lease, never permanent access to a
      // previously paired host. The first direct probe needs this grant, so
      // NULL (not measured yet) is allowed while a reported relay never is.
      const assignments = await all(client, `
        SELECT l.controller_id AS controller, l.device_id AS device FROM leases l
        JOIN controllers c ON c.id = l.controller_id JOIN devices d ON d.id = l.device_id
        JOIN organizations co ON co.id = c.org_id JOIN organizations dor ON dor.id = d.org_id
        WHERE co.network_shard = $1 AND dor.network_shard = $1
          AND l.state = 'active' AND l.expires > $2 AND NOT c.disabled AND NOT d.disabled
          AND l.source_address IS NOT NULL AND l.stream_path IS DISTINCT FROM 'relay'
          AND c.id <> d.id AND (l.temporary OR EXISTS (
            SELECT 1 FROM effective_assignments a WHERE a.controller_id = c.id AND a.device_id = d.id
          ))
          AND NOT co.disabled AND NOT dor.disabled
          AND (c.user_id IS NULL OR NOT EXISTS (SELECT 1 FROM users lu WHERE lu.id = c.user_id AND lu.disabled))
          AND NOT ((dor.expires_at IS NOT NULL AND COALESCE(dor.grace_until, dor.expires_at) <= $2)
            OR (dor.billing_status = 'canceled' AND (dor.expires_at IS NULL OR dor.expires_at <= $2)))
        ORDER BY 1, 2
      `, [shardId, now()]);

      const digest = hash(JSON.stringify({
        tags,
        grants: assignments.map(({ controller, device }) => [controllerTag(controller), device]),
      }));
      const timestamp = now();
      // Compare against what any instance last wrote to this shard (shared row, read under the advisory lock), not
      // this pod's own last write: otherwise pod A can skip withdrawing a grant that pod B published in between.
      const shared = (await client.query(
        'SELECT digest, published_at FROM network_policy_state WHERE shard_id = $1', [shardId])).rows[0];
      if (!force && state.readyUntil > Date.now() && shared?.digest === digest &&
          timestamp - Number(shared.published_at) < 25_000) {
        metrics?.recordPolicyPublish(shardId, 'unchanged');
        return;
      }

      await shard.publish(tags, assignments, controllerTag);
      await client.query(`
        INSERT INTO network_policy_state (shard_id, digest, published_at) VALUES ($1, $2, $3)
        ON CONFLICT (shard_id) DO UPDATE SET digest = excluded.digest, published_at = excluded.published_at
      `, [shardId, digest, timestamp]);
      state.readyUntil = Date.now() + syncLifetimeMs;
      metrics?.recordPolicyPublish(shardId, 'published');
    } catch (error) {
      metrics?.recordPolicyPublish(shardId, 'failed');
      log.error({ err: error, shard: shardId }, 'network policy publish failed');
      throw issue(503, 'NETWORK_SYNC_FAILED', '无法同步 Headscale 网络权限');
    } finally {
      // The lock is session-scoped: a connection that could not unlock must not go back to the pool still holding it,
      // or every later publish for this shard (on any instance) would block forever.
      const unlocked = await client.query('SELECT pg_advisory_unlock($1, hashtext($2))', [policyLockNamespace, shardId])
        .then(() => true, () => false);
      client.release(!unlocked);
    }
  }

  function scheduleShard(shardId, options = {}) {
    const state = stateFor(shardId);
    if (state.queued && !options.force) return state.queued;
    const next = state.running.catch(() => {}).then(async () => {
      if (debounceMs > 0 && !options.force) {
        await new Promise(resolve => setTimeout(resolve, debounceMs));
      }
      state.queued = null;
      try {
        await publishShardOnce(shardId, options);
      } catch (error) {
        // A previous digest in PostgreSQL cannot prove this pod still has a
        // valid API key, or that Headscale accepted the latest withdrawal.
        state.readyUntil = 0;
        throw error;
      }
    });
    state.queued = next;
    state.running = next;
    return next;
  }

  /**
   * Publishes policies for a specific shard, or all configured shards when `shardId` is omitted.
   */
  async function publishPolicy(shardId = null, options = {}) {
    if (!network) return;
    const targets = shardId ? [shardId] : network.shardIds();
    await Promise.all(targets.map(id => scheduleShard(id, options)));
  }
  publishPolicy.isReady = () => !network || network.shardIds().every(id => stateFor(id).readyUntil > Date.now());
  return publishPolicy;
}
