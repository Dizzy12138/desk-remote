import { issue } from '../errors.mjs';
import { compareSemver, validSemver } from '../util.mjs';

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
          version: { type: 'string', maxLength: 40 },
        },
      },
    },
  }, async request => {
    const releases = app.desk.clientReleases;
    const { platform = 'macos', version = null } = request.query;
    if (version !== null && !validSemver(version)) {
      throw issue(400, 'INVALID_CLIENT_VERSION', '客户端版本号格式无效');
    }
    const base = app.desk.publicUrl ?? `${request.protocol}://${request.host}`;
    const downloadUrl = platform === 'windows' ? releases.windowsDownloadUrl : releases.macosDownloadUrl;
    const feedUrl = platform === 'macos'
      ? (releases.macosSparkleFeedUrl ?? (releases.enabled && releases.macosDownloadUrl ? `${base}/v1/client/appcast.xml` : null))
      : releases.windowsDownloadUrl;
    const updateAvailable = Boolean(releases.enabled && version && compareSemver(version, releases.latestVersion) < 0);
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
