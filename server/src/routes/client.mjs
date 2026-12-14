import { issue } from '../errors.mjs';
import { compareSemver, validSemver } from '../util.mjs';
import { matchesWindowsPackage } from '../releases.mjs';

function windowsDownload(releases, format) {
  // Existing clients have no package parameter. Preserve their configured
  // endpoint verbatim, then prefer the ordinary single-file installer.
  if (!format) return releases.windowsDownloadUrl ?? releases.windowsExeDownloadUrl ?? releases.windowsMsiDownloadUrl;
  const configured = format === 'msi' ? releases.windowsMsiDownloadUrl : releases.windowsExeDownloadUrl;
  const candidate = configured ?? releases.windowsDownloadUrl;
  return matchesWindowsPackage(candidate, format) ? candidate : null;
}

const escapeXml = text => String(text ?? '')
  .replaceAll('&', '&amp;')
  .replaceAll('<', '&lt;')
  .replaceAll('>', '&gt;')
  .replaceAll('"', '&quot;')
  .replaceAll("'", '&apos;');

/** Rejects callers that report a client version older than the server's configured minimum. */
export function enforceMinClientVersion(app, request) {
  const version = request.headers['x-desk-client-version'];
  if (typeof version !== 'string' || !version.trim()) return;
  const { minVersion } = app.desk.clientReleases;
  if (!validSemver(version.trim())) throw issue(400, 'INVALID_CLIENT_VERSION', '客户端版本号格式无效');
  if (minVersion && compareSemver(version.trim(), minVersion) < 0) {
    throw issue(426, 'UPGRADE_REQUIRED', `客户端版本过低（最低要求 ${minVersion}），请先升级 Desk Remote`,
      { minVersion, latestVersion: app.desk.clientReleases.latestVersion });
  }
}

/** Public client version discovery and Sparkle 2.x appcast feed (compatible with hosted and on-prem update servers). */
export default async function clientRoutes(app) {
  const tags = ['client'];

  app.get('/v1/client/version', {
    schema: {
      tags, summary: 'Check client update availability and minimum supported version', security: [],
      querystring: {
        type: 'object',
        properties: {
          platform: { type: 'string', enum: ['macos', 'windows'] },
          package: { type: 'string', enum: ['exe', 'msi'], description: 'Windows installation format. Omit for legacy Windows or macOS clients.' },
          version: { type: 'string', maxLength: 40 },
        },
      },
    },
  }, async request => {
    const releases = app.desk.clientReleases;
    const { platform = 'macos', version = null, package: format } = request.query;
    if (format && platform !== 'windows') throw issue(400, 'INVALID_CLIENT_PACKAGE', '仅 Windows 支持指定安装包格式');
    if (version !== null && !validSemver(version)) {
      throw issue(400, 'INVALID_CLIENT_VERSION', '客户端版本号格式无效');
    }
    const base = app.desk.publicUrl ?? `${request.protocol}://${request.host}`;
    const downloadUrl = platform === 'windows' ? windowsDownload(releases, format) : releases.macosDownloadUrl;
    const feedUrl = platform === 'macos'
      ? (releases.macosSparkleFeedUrl ?? (releases.enabled && releases.macosDownloadUrl ? `${base}/v1/client/appcast.xml` : null))
      : downloadUrl;
    // Legacy clients can use an independently provisioned enterprise URL.
    // New Windows clients explicitly handle that managed-policy exception.
    const updateAvailable = Boolean(releases.enabled && (!format || downloadUrl) &&
      version && compareSemver(version, releases.latestVersion) < 0);
    const forceUpdate = Boolean(version && releases.minVersion && compareSemver(version, releases.minVersion) < 0);
    return {
      enabled: releases.enabled,
      platform,
      currentVersion: version,
      latestVersion: releases.latestVersion,
      minVersion: releases.minVersion,
      updateAvailable,
      forceUpdate,
      downloadUrl: releases.enabled || forceUpdate ? downloadUrl : null,
      feedUrl: releases.enabled ? feedUrl : null,
      notes: releases.releaseNotes,
    };
  });

  app.get('/v1/client/appcast.xml', {
    schema: { tags, summary: 'Sparkle 2.x appcast feed for macOS auto-updates', security: [] },
  }, async (request, reply) => {
    const releases = app.desk.clientReleases;
    const items = releases.enabled && releases.macosDownloadUrl ? `
    <item>
      <title>Desk Remote ${escapeXml(releases.latestVersion)}</title>
      <pubDate>${new Date(app.desk.now()).toUTCString()}</pubDate>
      <sparkle:version>${escapeXml(releases.latestVersion)}</sparkle:version>
      <sparkle:shortVersionString>${escapeXml(releases.latestVersion)}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      ${releases.releaseNotes ? `<description>${escapeXml(releases.releaseNotes)}</description>` : ''}
      <enclosure
        url="${escapeXml(releases.macosDownloadUrl)}"
        type="application/octet-stream"
        ${releases.macosDownloadLength ? `length="${Number(releases.macosDownloadLength)}"` : 'length="0"'}
        ${releases.sparkleEdSignature ? `sparkle:edSignature="${escapeXml(releases.sparkleEdSignature)}"` : ''}
      />
    </item>` : '';
    const xml = `<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>${escapeXml(app.desk.productName)} Updates</title>${items}
  </channel>
</rss>
`;
    reply.header('content-type', 'application/rss+xml; charset=utf-8').send(xml);
  });
}
