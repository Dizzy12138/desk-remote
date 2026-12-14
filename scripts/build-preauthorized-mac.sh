#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "${DESK_BUILD_MODE:-release}" != test ]]; then
    echo '仅允许将预授权试点包用于内部测试（DESK_BUILD_MODE=test）。正式分发请使用 package-mac.sh。' >&2
    exit 1
fi
umask 077
temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/desk-enrollment.XXXXXX")"
trap 'rm -rf "$temp_dir"' EXIT
export DESK_DEFAULT_SERVER="${DESK_DEFAULT_SERVER:-http://127.0.0.1:8787}"
# Every installed copy of the package carries the same invitation, so keep its device limit small by default.
export DESK_DEPLOY_LIMIT="${DESK_DEPLOY_LIMIT:-3}"
export DESK_ENROLLMENT_PROFILE="$temp_dir/enrollment.json"
export DESK_APP_OUTPUT="${DESK_APP_OUTPUT:-$PWD/local/Desk Remote.app}"
vendor="${DESK_VENDOR_DIR:-}"
network="${DESK_MAC_NETWORK_DIR:-$PWD/local/direct-mac}"
if [[ -n "$vendor" && -n "${DESK_PKG_OUTPUT:-}" ]]; then
    python3 scripts/verify-direct-network.py "$network" macos
    test -x "$network/tailscale" && test -x "$network/tailscaled" && test -s "$network/LICENSE"
fi
for component in Sunshine Moonlight; do
    if [[ -n "$vendor" ]]; then
        /usr/bin/codesign --verify --deep --strict "$vendor/$component.app"
    fi
done

node --input-type=module <<'JS'
import { readFile, writeFile } from 'node:fs/promises';
const base = new URL(process.env.DESK_DEFAULT_SERVER);
if ((base.protocol !== 'https:' && !(base.protocol === 'http:' && base.hostname === '127.0.0.1')) ||
    base.username || base.password || base.pathname !== '/' || base.search || base.hash) {
  throw new Error('请提供设备可访问的 HTTPS 管理地址。本机可使用 http://127.0.0.1:8787。');
}
const key = (process.env.DESK_ADMIN_KEY ?? await readFile('local/admin.key', 'utf8')).trim();
const limit = Number(process.env.DESK_DEPLOY_LIMIT);
if (!Number.isInteger(limit) || limit < 1 || limit > 1000) throw new Error('DESK_DEPLOY_LIMIT 必须为 1 到 1000。');
const response = await fetch(new URL('/v1/admin/deployments', base), {
  method: 'POST',
  headers: { authorization: `Bearer ${key}`, 'content-type': 'application/json' },
  body: JSON.stringify({ limit }),
  redirect: 'error',
  signal: AbortSignal.timeout(8000),
});
if (!response.ok) throw new Error(`无法签发安装票据（HTTP ${response.status}）。`);
const { invitation, expires } = await response.json();
await writeFile(process.env.DESK_ENROLLMENT_PROFILE, JSON.stringify({
  server: process.env.DESK_DEFAULT_SERVER, invitation, expires, deployment: true,
}), { mode: 0o600, flag: 'wx' });

JS

scripts/build-mac.sh "$@"

if [[ -n "${DESK_PKG_OUTPUT:-}" ]]; then
    stage_root="$temp_dir/desk-payload"
    mkdir -m 755 "$stage_root"
    stage="$stage_root/Desk Remote.app"
    desk_pkg="$temp_dir/DeskRemote.pkg"
    /usr/bin/ditto "$DESK_APP_OUTPUT" "$stage"
    # The invitation is a bearer credential: ship it root-owned 0600 so other local accounts cannot read it.
    # scripts/host-package/postinstall hands it to the console user that performs enrollment.
    chmod 600 "$stage/Contents/Resources/enrollment.json"
    # Re-seal with the same identity build-mac.sh used: an unconditional ad-hoc re-sign would strip a Developer ID
    # signature (and hardened runtime) and make Gatekeeper reject the packaged app.
    sign_identity="${DESK_CODESIGN_IDENTITY:--}"
    if [[ "$sign_identity" == "-" ]]; then
        /usr/bin/codesign --force --sign - "$stage"
    else
        /usr/bin/codesign --force --options runtime --timestamp --sign "$sign_identity" "$stage"
        /usr/bin/codesign --verify --deep --strict "$stage"
    fi
    mkdir -p "$(dirname "$DESK_PKG_OUTPUT")"
    version="$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$stage/Contents/Info.plist")"
    build="$(/usr/bin/plutil -extract CFBundleVersion raw "$stage/Contents/Info.plist")"
    hooks="$temp_dir/hooks"
    for part in host-package network-package; do
        python3 -I scripts/mac-installer/stage-scripts.py "scripts/$part" "$hooks/$part" "$version" "$build"
    done
    components="$temp_dir/desk-components.plist"
    /usr/bin/pkgbuild --analyze --root "$stage_root" "$components"
    /usr/bin/plutil -replace 0.BundleIsRelocatable -bool NO "$components"
    /usr/bin/plutil -replace 0.BundleHasStrictIdentifier -bool NO "$components"
    /usr/bin/plutil -replace 0.BundleOverwriteAction -string upgrade "$components"
    /usr/bin/pkgbuild --root "$stage_root" --component-plist "$components" --install-location /Applications \
      --ownership recommended --identifier local.deskremote.app --version "$version" --scripts "$hooks/host-package" "$desk_pkg"
    if [[ -z "$vendor" ]]; then
        mv "$desk_pkg" "$DESK_PKG_OUTPUT"
    else
        network_pkg="$temp_dir/DeskNetwork.pkg"
        network_root="$temp_dir/network-payload"
        /usr/bin/install -d -m 755 "$network_root/PrivilegedHelperTools" "$network_root/LaunchDaemons" \
          "$network_root/Application Support/DeskRemoteNetwork"
        /usr/bin/install -m 755 "$network/tailscale" "$network_root/PrivilegedHelperTools/local.deskremote.tailscale"
        /usr/bin/install -m 755 "$network/tailscaled" "$network_root/PrivilegedHelperTools/local.deskremote.tailscaled"
        /usr/bin/install -m 644 "$network/LICENSE" "$network_root/Application Support/DeskRemoteNetwork/LICENSE"
        /usr/bin/install -m 644 scripts/network-package/local.deskremote.network.plist \
          "$network_root/LaunchDaemons/local.deskremote.network.plist"
        /usr/bin/install -m 755 "$hooks/network-package/operator.sh" "$network_root/PrivilegedHelperTools/local.deskremote.operator"
        /usr/bin/install -m 755 "$hooks/network-package/maintenance.sh" "$network_root/PrivilegedHelperTools/local.deskremote.maintenance"
        /usr/bin/install -m 644 scripts/network-package/local.deskremote.operator.plist "$network_root/LaunchDaemons/local.deskremote.operator.plist"
        /usr/bin/plutil -lint "$network_root/LaunchDaemons/local.deskremote.network.plist"
        /usr/bin/pkgbuild --root "$network_root" --install-location /Library --ownership recommended \
          --identifier local.deskremote.network-agent --version "$version" --scripts "$hooks/network-package" "$network_pkg"
        /usr/bin/productbuild --synthesize --package "$network_pkg" --package "$desk_pkg" "$temp_dir/Distribution"
        /usr/bin/productbuild --distribution "$temp_dir/Distribution" --package-path "$temp_dir" "$DESK_PKG_OUTPUT"
    fi
    chmod 600 "$DESK_PKG_OUTPUT"
fi
