#!/bin/bash
# Builds a universal, ticket-free macOS installer (.pkg) ready for distribution, MDM, or deep-link enrollment.
# Unlike legacy build-preauthorized-mac.sh, no server URL or enrollment ticket is written inside the signed .app bundle.
#
# Environment variables for release signing & Apple notarization:
#   DESK_CODESIGN_IDENTITY     "Developer ID Application: Your Org (TEAMID)"  (defaults to ad-hoc "-" for local dev)
#   DESK_INSTALLER_IDENTITY    "Developer ID Installer: Your Org (TEAMID)"    (optional; signs .pkg)
#   DESK_NOTARY_PROFILE        xcrun notarytool keychain profile name         (optional; notarizes & staples .pkg)
#   DESK_VENDOR_DIR            Directory containing signed Sunshine.app and Moonlight.app
#   DESK_MAC_NETWORK_DIR       Directory containing tailscale, tailscaled, and LICENSE (default: local/network-bin)
#   DESK_PKG_OUTPUT            Output .pkg path (default: local/Desk Remote.pkg)
set -euo pipefail
cd "$(dirname "$0")/.."

umask 022
temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/desk-mac-pkg.XXXXXX")"
trap 'rm -rf "$temp_dir"' EXIT

export DESK_ENROLLMENT_PROFILE=""
export DESK_CONTROLLER_PROFILE=""
export DESK_APP_OUTPUT="${DESK_APP_OUTPUT:-$PWD/local/Desk Remote.app}"
pkg_output="${DESK_PKG_OUTPUT:-$PWD/local/Desk Remote.pkg}"
vendor="${DESK_VENDOR_DIR:-}"
network="${DESK_MAC_NETWORK_DIR:-$PWD/local/network-bin}"
sign_identity="${DESK_CODESIGN_IDENTITY:--}"
installer_identity="${DESK_INSTALLER_IDENTITY:-}"
notary_profile="${DESK_NOTARY_PROFILE:-}"

if [[ -n "$vendor" ]]; then
    test -x "$network/tailscale" && test -x "$network/tailscaled" && test -s "$network/LICENSE"
fi

scripts/build-mac.sh -c release "$@"

stage_root="$temp_dir/desk-payload"
mkdir -m 755 "$stage_root"
/usr/bin/ditto "$DESK_APP_OUTPUT" "$stage_root/Desk Remote.app"

version="$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$stage_root/Desk Remote.app/Contents/Info.plist")"
components="$temp_dir/desk-components.plist"
/usr/bin/pkgbuild --analyze --root "$stage_root" "$components"
/usr/bin/plutil -replace 0.BundleIsRelocatable -bool NO "$components"

desk_pkg="$temp_dir/DeskRemoteApp.pkg"
/usr/bin/pkgbuild --root "$stage_root" --component-plist "$components" --install-location /Applications \
  --identifier com.deskremote.app --version "$version" --scripts scripts/host-package "$desk_pkg"

mkdir -p "$(dirname "$pkg_output")"
unsigned_pkg="$temp_dir/DeskRemote-unsigned.pkg"

if [[ -z "$vendor" ]]; then
    cp "$desk_pkg" "$unsigned_pkg"
else
    network_pkg="$temp_dir/DeskNetwork.pkg"
    network_root="$temp_dir/network-payload"
    /usr/bin/install -d -m 755 "$network_root/PrivilegedHelperTools" "$network_root/LaunchDaemons" \
      "$network_root/Application Support/DeskRemoteNetwork"
    /usr/bin/install -m 755 "$network/tailscale" "$network_root/PrivilegedHelperTools/local.deskremote.tailscale"
    /usr/bin/install -m 755 "$network/tailscaled" "$network_root/PrivilegedHelperTools/local.deskremote.tailscaled"
    if [[ "$sign_identity" != "-" ]]; then
        /usr/bin/codesign --force --options runtime --timestamp --sign "$sign_identity" \
          "$network_root/PrivilegedHelperTools/local.deskremote.tailscale" \
          "$network_root/PrivilegedHelperTools/local.deskremote.tailscaled"
    fi
    /usr/bin/install -m 644 "$network/LICENSE" "$network_root/Application Support/DeskRemoteNetwork/LICENSE"
    /usr/bin/install -m 644 scripts/network-package/local.deskremote.network.plist \
      "$network_root/LaunchDaemons/local.deskremote.network.plist"
    /usr/bin/plutil -lint "$network_root/LaunchDaemons/local.deskremote.network.plist"
    /usr/bin/pkgbuild --root "$network_root" --install-location /Library --ownership recommended \
      --identifier com.deskremote.network-agent --version "$version" --scripts scripts/network-package "$network_pkg"
    /usr/bin/productbuild --synthesize --package "$network_pkg" --package "$desk_pkg" "$temp_dir/Distribution"
    /usr/bin/productbuild --distribution "$temp_dir/Distribution" --package-path "$temp_dir" "$unsigned_pkg"
fi

if [[ -n "$installer_identity" ]]; then
    /usr/bin/productsign --sign "$installer_identity" --timestamp "$unsigned_pkg" "$pkg_output"
    /usr/sbin/pkgutil --check-signature "$pkg_output"
else
    mv "$unsigned_pkg" "$pkg_output"
fi

if [[ -n "$notary_profile" ]]; then
    /usr/bin/xcrun notarytool submit "$pkg_output" --keychain-profile "$notary_profile" --wait
    /usr/bin/xcrun stapler staple "$pkg_output"
    /usr/sbin/spctl --assess --type install --verbose "$pkg_output"
fi

printf '%s\n' "$pkg_output"
