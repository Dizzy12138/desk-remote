import { issue } from '../errors.mjs';

const networkIP = /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}$/;
export const nodeTag = (role, id) => `tag:desk-${role}-${id}`;

/**
 * Single Headscale instance client with short-TTL tag indexing so concurrent session starts do not re-fetch the
 * full node list on every request.
 */
export function createHeadscaleClient({ url, apiKey, nodeCacheMs = 2_000 }) {
  if (!url || !apiKey) throw new Error('Headscale 分片需要同时提供 url 和 apiKey。');
  const origin = new URL(url);
  if (origin.protocol !== 'https:' || origin.username || origin.password ||
      origin.pathname !== '/' || origin.search || origin.hash) {
    throw new Error('Headscale 地址必须为可验证的 HTTPS 服务根地址。');
  }

  let cache = null;
  let inflight = null;

  async function call(path, method = 'GET', body) {
    const headers = { authorization: `Bearer ${apiKey}` };
    if (body) headers['content-type'] = 'application/json';
    const res = await fetch(new URL('/api/v1/' + path, origin), {
      method, headers, body: body && JSON.stringify(body),
      redirect: 'error', signal: AbortSignal.timeout(6000),
    });
    if (!res.ok) throw new Error(`Headscale ${method} ${path} HTTP ${res.status}`);
    return res.json();
  }

  function indexNodes(nodes) {
    const onlineByTag = new Map();
    const countsByTag = new Map();
    const allTags = new Set();
    for (const node of nodes) {
      for (const tag of node.tags ?? []) {
        allTags.add(tag);
        if (node.online) {
          countsByTag.set(tag, (countsByTag.get(tag) ?? 0) + 1);
          const ip = node.ipAddresses?.find(value => networkIP.test(value)) ?? null;
          onlineByTag.set(tag, ip);
        }
      }
    }
    for (const [tag, count] of countsByTag) {
      if (count !== 1) onlineByTag.set(tag, null);
    }
    return { nodes, onlineByTag, allTags };
  }

  async function loadSnapshot(force = false) {
    const now = Date.now();
    if (!force && cache && cache.expires > now) return cache;
    if (!force && inflight) return inflight;
    inflight = call('node')
      .then(({ nodes }) => {
        const indexed = indexNodes(nodes ?? []);
        cache = { ...indexed, expires: Date.now() + nodeCacheMs };
        return cache;
      })
      .finally(() => { inflight = null; });
    return inflight;
  }

  return {
    server: origin.origin,
    invalidateCache() {
      cache = null;
    },
    async publish(tags, assignments, controllerTag) {
      const owners = Object.fromEntries(tags.map(tag => [tag, []]));
      // Only GameStream ports are reachable. The Sunshine administration API stays local.
      const grants = assignments.map(({ controller, device }) => ({
        src: [controllerTag(controller)], dst: [nodeTag('host', device)],
        ip: ['tcp:47984', 'tcp:47989', 'tcp:48010', 'udp:47998', 'udp:47999', 'udp:48000', 'udp:48002', 'udp:48010'],
      }));
      await call('policy', 'PUT', { policy: JSON.stringify({ tagOwners: owners, grants }) });
    },
    async nodes() {
      return (await loadSnapshot()).nodes;
    },
    address(nodes, tag) {
      const matched = nodes.filter(node => node.tags?.includes(tag) && node.online);
      if (matched.length !== 1) return null;
      return matched[0].ipAddresses?.find(value => networkIP.test(value)) ?? null;
    },
    async addressForTag(tag) {
      const snapshot = await loadSnapshot();
      return snapshot.onlineByTag.get(tag) ?? null;
    },
    async hasTag(tag) {
      const snapshot = await loadSnapshot(true);
      return snapshot.allTags.has(tag);
    },
    async enroll(tag) {
      const result = await call('preauthkey', 'POST', {
        aclTags: [tag], reusable: false, ephemeral: false,
        expiration: new Date(Date.now() + 300_000).toISOString(),
      });
      const key = result.preAuthKey?.key;
      if (!key) throw new Error('Headscale 没有返回入网凭据。');
      cache = null;
      return { server: origin.origin, key };
    },
    async removeNodes(tag) {
      const { nodes } = await call('node');
      const matched = (nodes ?? []).filter(node => node.tags?.includes(tag));
      for (const node of matched) await call(`node/${encodeURIComponent(node.id)}`, 'DELETE');
      cache = null;
      return matched.length;
    },
  };
}

/**
 * Wraps one or more shard providers into a sharded NetworkProvider (Plan §5 Option B).
 * Accepts either `{ shards: Map | Record }` or a single legacy NetworkProvider object (mapped to shard `'default'`).
 */
export function normalizeNetworkProvider(network) {
  if (!network) return null;
  if (typeof network.forShard === 'function' && typeof network.shardIds === 'function') return network;

  const entries = network.shards instanceof Map
    ? [...network.shards.entries()]
    : (network.shards && typeof network.shards === 'object' && !Array.isArray(network.shards)
      ? Object.entries(network.shards)
      : [['default', network]]);

  if (!entries.length) return null;
  const shards = new Map(entries.map(([id, shard]) => [id, enhanceShard(shard)]));
  const primary = shards.get('default') ?? shards.values().next().value;

  return {
    isSharded: true,
    server: primary.server,
    shardIds() {
      return [...shards.keys()];
    },
    hasShard(shardId) {
      return shards.has(shardId);
    },
    forShard(shardId = 'default') {
      const target = shards.get(shardId);
      if (!target) throw issue(503, 'NETWORK_SHARD_UNAVAILABLE', `组网分片 ${shardId} 未配置或不可用`);
      return target;
    },
    publish: (...args) => primary.publish(...args),
    nodes: () => primary.nodes(),
    address: (...args) => primary.address(...args),
    enroll: (...args) => primary.enroll(...args),
    removeNodes: (...args) => primary.removeNodes?.(...args),
  };
}

function enhanceShard(shard) {
  if (typeof shard.addressForTag === 'function' && typeof shard.hasTag === 'function') return shard;
  return {
    ...shard,
    async addressForTag(tag) {
      const snapshot = await shard.nodes();
      return shard.address(snapshot, tag) ?? null;
    },
    async hasTag(tag) {
      const snapshot = await shard.nodes();
      return snapshot.some(node => node.tags?.includes(tag));
    },
  };
}

/**
 * Builds a single-shard or multi-shard Headscale provider from environment variables:
 * - Multi-shard: `DESK_HEADSCALE_SHARDS='{"default":{"url":"https://mesh1.example.com","apiKey":"..."},"vip":{"url":"...","apiKey":"..."}}'`
 * - Single-shard (default / on-prem): `DESK_HEADSCALE_URL` + `DESK_HEADSCALE_API_KEY`
 */
export function headscaleFromEnvironment(environment) {
  const nodeCacheMs = Number(environment.DESK_HEADSCALE_NODE_CACHE_MS ?? '2000');
  if (environment.DESK_HEADSCALE_SHARDS) {
    let parsed;
    try {
      parsed = JSON.parse(environment.DESK_HEADSCALE_SHARDS);
    } catch {
      throw new Error('DESK_HEADSCALE_SHARDS 必须是有效的 JSON 对象。');
    }
    const entries = Object.entries(parsed ?? {});
    if (!entries.length || !parsed.default) {
      throw new Error('DESK_HEADSCALE_SHARDS 至少需要包含 "default" 分片。');
    }
    const shards = new Map(entries.map(([id, cfg]) => [
      id,
      createHeadscaleClient({ url: cfg.url, apiKey: cfg.apiKey, nodeCacheMs }),
    ]));
    return normalizeNetworkProvider({ shards });
  }

  const { DESK_HEADSCALE_URL: server, DESK_HEADSCALE_API_KEY: apiKey } = environment;
  if (!server && !apiKey) return null;
  if (!server || !apiKey) throw new Error('同时设置 DESK_HEADSCALE_URL 和 DESK_HEADSCALE_API_KEY。');
  return normalizeNetworkProvider(createHeadscaleClient({ url: server, apiKey, nodeCacheMs }));
}
