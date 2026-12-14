// Shared by the API and the deployment renderer. This module must not depend
// on installed npm packages: production manifests can be generated without them.
import { compareSemver, validSemver } from './util.mjs';

export const releaseKeys = [
  'DESK_UPDATE_ENABLED', 'DESK_CLIENT_LATEST_VERSION', 'DESK_CLIENT_MIN_VERSION',
  'DESK_MACOS_DOWNLOAD_URL', 'DESK_WINDOWS_DOWNLOAD_URL',
  'DESK_WINDOWS_EXE_DOWNLOAD_URL', 'DESK_WINDOWS_MSI_DOWNLOAD_URL',
  'DESK_MACOS_SPARKLE_FEED_URL', 'DESK_SPARKLE_EDDSA_SIGNATURE', 'DESK_MACOS_DOWNLOAD_LENGTH',
  'DESK_CLIENT_RELEASE_NOTES',
];

export function matchesWindowsPackage(value, format) {
  if (!value || !URL.canParse(value)) return false;
  const url = new URL(value);
  return url.protocol === 'https:' && !url.username && !url.password && !value.includes('#') &&
    url.pathname.toLowerCase().endsWith('.' + format);
}

export function clientReleasesFromEnvironment(env, defaultVersion) {
  const latestVersion = env.DESK_CLIENT_LATEST_VERSION || defaultVersion;
  const minVersion = env.DESK_CLIENT_MIN_VERSION || '0.6.0';
  if (!validSemver(latestVersion) || !validSemver(minVersion) || compareSemver(latestVersion, minVersion) < 0) {
    throw Error('请检查 DESK_CLIENT_LATEST_VERSION 和 DESK_CLIENT_MIN_VERSION，最低版本不能高于最新版本');
  }
  if (env.DESK_UPDATE_ENABLED && !['true', 'false'].includes(env.DESK_UPDATE_ENABLED)) {
    throw Error('DESK_UPDATE_ENABLED 仅支持 true 或 false');
  }
  for (const format of ['exe', 'msi']) {
    const name = 'DESK_WINDOWS_' + format.toUpperCase() + '_DOWNLOAD_URL';
    if (env[name] && !matchesWindowsPackage(env[name], format)) {
      throw Error(name + ' 必须为不含凭据的 HTTPS 地址且路径以 .' + format + ' 结尾');
    }
  }
  return {
    enabled: env.DESK_UPDATE_ENABLED !== 'false',
    latestVersion, minVersion,
    macosDownloadUrl: env.DESK_MACOS_DOWNLOAD_URL || null,
    windowsDownloadUrl: env.DESK_WINDOWS_DOWNLOAD_URL || null,
    windowsExeDownloadUrl: env.DESK_WINDOWS_EXE_DOWNLOAD_URL || null,
    windowsMsiDownloadUrl: env.DESK_WINDOWS_MSI_DOWNLOAD_URL || null,
    macosSparkleFeedUrl: env.DESK_MACOS_SPARKLE_FEED_URL || null,
    sparkleEdSignature: env.DESK_SPARKLE_EDDSA_SIGNATURE || null,
    macosDownloadLength: env.DESK_MACOS_DOWNLOAD_LENGTH || null,
    releaseNotes: env.DESK_CLIENT_RELEASE_NOTES || null,
  };
}
