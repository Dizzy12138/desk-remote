import { issue } from '../errors.mjs';

const networkIP = /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}$/;
export const nodeTag = (role, id) => `tag:desk-${role}-${id}`;
/** TCP port the host listens on (mesh address only) for peer-to-peer session file transfer. */
export const p2pFilePort = 47900;

/**
 * Single Headscale instance client with short-TTL tag indexing so concurrent session starts do not re-fetch the
 * full node list on every request.
 */
export function createHeadscaleClient({ url, internalUrl = null, apiKey, user = 'desk-infra', nodeCacheMs = 2_000 }) {
  if (!url || !apiKey) throw new Error('Headscale 分片需要同时提供 url 和 apiKey。');
  const origin = new URL(url);
  if (origin.protocol !== 'https:' || origin.username || origin.password ||
      origin.pathname !== '/' || origin.search || origin.hash) {
    throw new Error('Headscale 地址必须为可验证的 HTTPS 服务根地址。');
  }
  const apiOrigin = internalUrl ? new URL(internalUrl) : origin;
  if (!['http:', 'https:'].includes(apiOrigin.protocol) || apiOrigin.username || apiOrigin.password ||
      apiOrigin.pathname !== '/' || apiOrigin.search || apiOrigin.hash) {
    throw new Error('Headscale 内部通信地址必须为有效的 HTTP/HTTPS 服务根地址。');
  }

  let cache = null;
  let inflight = null;
  let userEnsured = false;

  async function call(path, method = 'GET', body) {
    const headers = { authorization: `Bearer ${apiKey}` };
    if (body) headers['content-type'] = 'application/json';
    const res = await fetch(new URL('/api/v1/' + path, apiOrigin), {
      method, headers, body: body && JSON.stringify(body),
      redirect: 'error', signal: AbortSignal.timeout(6000),
    });
    if (!res.ok) {
      const detail = await res.text().catch(() => '');
      throw new Error(`Headscale ${method} ${path} HTTP ${res.status}${detail ? `: ${detail.slice(0, 200)}` : ''}`);
    }
    return res.json();
  }

  async function ensureInfraUser() {
    if (userEnsured) return;
    await call('user', 'POST', { name: user }).catch(() => {});
    userEnsured = true;
  }

  function indexNodes(nodes) {
    const onlineByTag = new Map();
    const countsByTag = new Map();
    const allTags = new Set();
    for (const node of nodes) {
      const nodeTags = [...new Set([...(node.tags ?? []), ...(node.forcedTags ?? []), ...(node.validTags ?? [])])];
      for (const tag of nodeTags) {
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

  function nodeHasTag(node, tag) {
    return (node.tags?.includes(tag)) || (node.forcedTags?.includes(tag)) || (node.validTags?.includes(tag));
  }

  return {
    server: origin.origin,
    invalidateCache() {
      cache = null;
    },
    async publish(tags, assignments, controllerTag) {
      await ensureInfraUser();
      const owners = Object.fromEntries(tags.map(tag => [tag, [user]]));
      // Only GameStream TCP/UDP ports and the Desk P2P file port are reachable. Sunshine's admin API (47990) stays local.
      const acls = [];
      for (const { controller, device } of assignments) {
        const src = [controllerTag(controller)];
        const host = nodeTag('host', device);
        acls.push(
          { action: 'accept', proto: 'tcp', src, dst: [`${host}:47984,47989,48010,${p2pFilePort}`] },
          { action: 'accept', proto: 'udp', src, dst: [`${host}:47998,47999,48000,48002,48010`] },
        );
      }
      // Headscale v0.23 rejects policies whose `acls` list is completely empty ("empty policy").
      // Keep a non-routable loopback placeholder when zero sessions are active so all peer traffic stays blocked.
      if (!acls.length) {
        acls.push({ action: 'accept', proto: 'tcp', src: ['127.0.0.1/32'], dst: ['127.0.0.1/32:9'] });
      }
      await call('policy', 'PUT', { policy: JSON.stringify({ tagOwners: owners, acls }) });
    },
    async nodes() {
      return (await loadSnapshot()).nodes;
    },
    address(nodes, tag) {
      const matched = nodes.filter(node => nodeHasTag(node, tag) && node.online);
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
      await ensureInfraUser();
      const payload = {
        user,
        aclTags: [tag],
        reusable: false,
        ephemeral: false,
        expiration: new Date(Date.now() + 300_000).toISOString(),
      };
      let result;
      try {
        result = await call('preauthkey', 'POST', payload);
      } catch (err) {
        if (String(err?.message).includes('user not found')) {
          userEnsured = false;
          await ensureInfraUser();
          result = await call('preauthkey', 'POST', payload);
        } else {
          throw err;
        }
      }
      const key = result.preAuthKey?.key;
      if (!key) throw new Error('Headscale 没有返回入网凭据。');
      cache = null;
      return { server: origin.origin, key };
    },
    async removeNodes(tag) {
      const { nodes } = await call('node');
      const matched = (nodes ?? []).filter(node => nodeHasTag(node, tag));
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
  const defaultUser = environment.DESK_HEADSCALE_USER || 'desk-infra';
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
      createHeadscaleClient({
        url: cfg.url,
        internalUrl: cfg.internalUrl ?? null,
        apiKey: cfg.apiKey,
        user: cfg.user || defaultUser,
        nodeCacheMs,
      }),
    ]));
    return normalizeNetworkProvider({ shards });
  }

  const {
    DESK_HEADSCALE_URL: server,
    DESK_HEADSCALE_INTERNAL_URL: internalUrl,
    DESK_HEADSCALE_API_KEY: apiKey,
  } = environment;
  if (!server && !apiKey) return null;
  if (!server || !apiKey) throw new Error('同时设置 DESK_HEADSCALE_URL 和 DESK_HEADSCALE_API_KEY。');
  return normalizeNetworkProvider(createHeadscaleClient({
    url: server,
    internalUrl: internalUrl ?? null,
    apiKey,
    user: defaultUser,
    nodeCacheMs,
  }));
}
