import { all } from '../db.mjs';
import { issue } from '../errors.mjs';
import { nodeTag } from '../providers/headscale.mjs';
import { controllerHostMap } from './devices.mjs';

const policyLock = 7_315_202;

/**
 * Publishes the network access policy for every organization on the shard.
 * Calls are serialized in-process and across instances (PostgreSQL advisory lock); concurrent callers share one run
 * when one is already queued.
 */
export function createPolicyPublisher({ db, network, now, log }) {
  let running = Promise.resolve();
  let queued = null;

  async function publishOnce() {
    const client = await db.connect();
    try {
      await client.query('SELECT pg_advisory_lock($1)', [policyLock]);
      const hostMap = await controllerHostMap(client);
      const controllerTag = id => (hostMap.has(id) ? nodeTag('host', hostMap.get(id)) : nodeTag('controller', id));
      const controllers = (await all(client, 'SELECT id FROM controllers')).map(({ id }) => controllerTag(id));
      const hosts = (await all(client, 'SELECT id FROM devices')).map(({ id }) => nodeTag('host', id));
      const assignments = await all(client, `
        SELECT c.id AS controller, d.id AS device FROM effective_assignments a
        JOIN controllers c ON c.id = a.controller_id JOIN devices d ON d.id = a.device_id
        JOIN organizations co ON co.id = c.org_id JOIN organizations dor ON dor.id = d.org_id
        LEFT JOIN users u ON u.id = c.user_id
        WHERE NOT c.disabled AND NOT d.disabled AND NOT co.disabled AND NOT dor.disabled AND c.id <> d.id
          AND (c.user_id IS NULL OR NOT u.disabled) AND NOT dor.require_host_consent
        UNION
        SELECT l.controller_id, l.device_id FROM leases l
        JOIN controllers c ON c.id = l.controller_id JOIN devices d ON d.id = l.device_id
        WHERE l.state = 'active' AND l.expires > $1 AND NOT c.disabled AND NOT d.disabled
        ORDER BY 1, 2
      `, [now()]);
      await network.publish([...new Set([...controllers, ...hosts])], assignments, controllerTag);
    } catch (error) {
      log.error({ err: error }, 'network policy publish failed');
      throw issue(503, 'NETWORK_SYNC_FAILED', '无法同步 Headscale 网络权限');
    } finally {
      await client.query('SELECT pg_advisory_unlock($1)', [policyLock]).catch(() => {});
      client.release();
    }
  }

  return function publishPolicy() {
    if (!network) return Promise.resolve();
    if (queued) return queued;
    const next = running.catch(() => {}).then(() => {
      queued = null;
      return publishOnce();
    });
    queued = next;
    running = next;
    return next;
  };
}
