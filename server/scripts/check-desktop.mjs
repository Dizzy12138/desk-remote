// Read-only, unauthenticated preflight. Keep this standalone: bootstrap-k3s.sh
// also sends it to each running API container's Node via stdin.
import { parseArgs } from 'node:util';
import { pathToFileURL } from 'node:url';

class CheckFailure extends Error {}
function requireCheck(ok, code, message) {
  if (!ok) throw new CheckFailure(code + ' ' + message);
}

export async function checkDesktop({ url, channels = ['macos', 'exe', 'msi'], version }) {
  requireCheck(URL.canParse(url), 'INVALID_ORIGIN', '请指定服务根地址 --url https://desk.example.org');
  const origin = new URL(url);
  requireCheck((origin.protocol === 'https:' || (origin.protocol === 'http:' && origin.hostname === '127.0.0.1')) &&
    !origin.username && !origin.password && origin.pathname === '/' && !origin.search && !origin.hash,
  'INVALID_ORIGIN', '服务必须使用 HTTPS 根地址，仅本机测试可用 http://127.0.0.1');
  requireCheck(channels.every(name => ['macos', 'exe', 'msi'].includes(name)), 'INVALID_CHANNEL', '渠道应为 macos、exe 或 msi');
  async function get(path, expected = 200) {
    let res, data;
    try {
      res = await fetch(new URL(path, origin), { signal: AbortSignal.timeout(5000), redirect: 'error' });
      data = await res.json();
    } catch {
      throw new CheckFailure('SERVICE_UNREACHABLE 无法读取 ' + path + '，请核对域名、证书和代理路由。');
    }
    requireCheck(res.status === expected, 'HTTP_' + res.status, path + ' 响应与预期不一致。');
    return data;
  }
  const status = await get('/v1/public/status');
  const cap = status?.capabilities;
  requireCheck(cap?.directOnly === true && cap.relayAllowed === false && cap.leaseScopedAccess === true &&
    cap.fileRelay === false && cap.clipboardRelay === false && ['exe', 'msi'].every(name => cap.windowsPackages?.includes(name)),
  'COORDINATOR_UPGRADE_REQUIRED', '服务端缺少租约直连策略或分渠道更新接口。请先升级全部 API 副本。');
  requireCheck(status.components?.managedNetwork !== 'disabled', 'MESH_DISABLED', '未配置受管组网，无法确认跨设备直连。');
  requireCheck(status.components?.managedNetwork === 'operational', 'MESH_UNSYNCED', 'Headscale 尚未确认当前访问策略。');
  requireCheck(status.ok && (await get('/readyz')).ok === true, 'SERVICE_UNREADY', '协调服务未就绪。');
  const auth = await get('/v1/auth/options');
  requireCheck(typeof auth.emailCodeRequired === 'boolean' && typeof auth.smsEnabled === 'boolean',
    'AUTH_OPTIONS_MISSING', '缺少客户端登记所需的验证码策略。');
  for (const route of ['files', 'clipboard']) {
    const data = await get('/v1/sessions/00000000-0000-4000-8000-000000000000/' + route, 410);
    requireCheck(data?.code === 'RELAY_DISABLED', 'RELAY_NOT_DISABLED', route + ' 未停用服务器中转。');
  }
  for (const channel of channels) {
    const platform = channel === 'macos' ? 'macos' : 'windows&package=' + channel;
    const update = await get('/v1/client/version?platform=' + platform + '&version=0.0.0');
    requireCheck(update?.enabled === true && update.updateAvailable === true && update.downloadUrl,
      'MISSING_UPDATE_CHANNEL', channel + ' 更新未启用或尚未提供安装包地址。');
    requireCheck(update.latestVersion === (version ?? status.version), 'WRONG_RELEASE', channel + ' 最新版本与目标版本不一致。');
    const ext = channel === 'macos' ? 'pkg' : channel;
    const link = URL.canParse(update.downloadUrl) && new URL(update.downloadUrl);
    requireCheck(link && link.protocol === 'https:' && !link.username && !link.password && !link.hash &&
      link.pathname.toLowerCase().endsWith('.' + ext), 'WRONG_INSTALLER', channel + ' 更新地址与安装格式不符。');
  }
  return { ok: true, version: status.version, directOnly: true, leaseScopedAccess: true, channels };
}

// stdin execution supports k3s inspection without requiring a new tool in old images.
if (process.argv[1] === '-' || (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href)) {
  try {
    const { values } = parseArgs({ options: {
      url: { type: 'string' }, version: { type: 'string' }, channels: { type: 'string' }, 'service-only': { type: 'boolean' },
    } });
    requireCheck(!values['service-only'] || !values.channels, 'INVALID_CHANNEL', '--service-only 与 --channels 不能同时使用。');
    const channels = values['service-only'] ? [] : values.channels?.split(',');
    console.log(JSON.stringify(await checkDesktop({ url: values.url, channels, version: values.version })));
  } catch (error) {
    console.error(error instanceof CheckFailure ? error.message : '请检查 --url、--channels 和 --version 参数。');
    process.exitCode = 1;
  }
}
