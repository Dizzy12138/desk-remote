const networkIP = /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}$/;
export const nodeTag = (role, id) => `tag:desk-${role}-${id}`;

/**
 * Headscale-backed NetworkProvider.
 *
 * Interface used by the server:
 *   server: string                                     public coordination URL
 *   publish(tags, assignments, controllerTag): Promise  replace the access policy
 *   nodes(): Promise<Node[]>
 *   address(nodes, tag): string | null                  tailnet IPv4 of the single online node with `tag`
 *   enroll(tag): Promise<{ server, key }>               one-time pre-auth key bound to `tag`
 *   removeNodes(tag): Promise<number>                   delete nodes carrying `tag`
 */
export function headscaleFromEnvironment(environment) {
  const { DESK_HEADSCALE_URL: server, DESK_HEADSCALE_API_KEY: apiKey } = environment;
  if (!server && !apiKey) return null;
  if (!server || !apiKey) throw new Error('同时设置 DESK_HEADSCALE_URL 和 DESK_HEADSCALE_API_KEY。');
  const origin = new URL(server);
  if (origin.protocol !== 'https:' || origin.username || origin.password ||
      origin.pathname !== '/' || origin.search || origin.hash) {
    throw new Error('Headscale 地址必须为可验证的 HTTPS 服务根地址。');
  }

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

  return {
    server: origin.origin,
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
      const { nodes } = await call('node');
      return nodes ?? [];
    },
    address(nodes, tag) {
      const matched = nodes.filter(node => node.tags?.includes(tag) && node.online);
      if (matched.length !== 1) return null;
      return matched[0].ipAddresses?.find(value => networkIP.test(value)) ?? null;
    },
    async enroll(tag) {
      const result = await call('preauthkey', 'POST', {
        aclTags: [tag], reusable: false, ephemeral: false,
        expiration: new Date(Date.now() + 300_000).toISOString(),
      });
      const key = result.preAuthKey?.key;
      if (!key) throw new Error('Headscale 没有返回入网凭据。');
      return { server: origin.origin, key };
    },
    async removeNodes(tag) {
      const { nodes } = await call('node');
      const matched = (nodes ?? []).filter(node => node.tags?.includes(tag));
      for (const node of matched) await call(`node/${encodeURIComponent(node.id)}`, 'DELETE');
      return matched.length;
    },
  };
}
