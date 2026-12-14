#!/bin/bash
# Builds an integrated, ticket-free macOS installer (.pkg) ready for distribution, MDM, or deep-link enrollment.
# Unlike legacy build-preauthorized-mac.sh, no per-device enrollment ticket is written inside the signed .app bundle.
#
# Environment variables for release signing & Apple notarization:
#   DESK_CODESIGN_IDENTITY     "Developer ID Application: Your Org (TEAMID)"  (defaults to ad-hoc "-" for local dev)
#   DESK_INSTALLER_IDENTITY    "Developer ID Installer: Your Org (TEAMID)"    (required in release mode)
#   DESK_NOTARY_PROFILE        xcrun notarytool keychain profile name         (required in release mode)
#   DESK_VENDOR_DIR            Directory containing signed Sunshine.app and Moonlight.app
#                              (default: local/vendor, filled by scripts/fetch-mac-vendor.sh)
#   DESK_MAC_NETWORK_DIR       Directory containing tailscale, tailscaled, and LICENSE (default: local/direct-mac)
#   DESK_PKG_OUTPUT            Output .pkg path (default: local/Desk Remote.pkg)
set -euo pipefail
cd "$(dirname "$0")/.."

umask 022
temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/desk-mac-pkg.XXXXXX")"
trap 'rm -rf "$temp_dir"' EXIT

export DESK_ENROLLMENT_PROFILE=""
export DESK_CONTROLLER_PROFILE=""
export DESK_APP_OUTPUT="${DESK_APP_OUTPUT:-$temp_dir/Desk Remote.app}"
pkg_output="${DESK_PKG_OUTPUT:-$PWD/local/Desk Remote.pkg}"
vendor="${DESK_VENDOR_DIR:-$PWD/local/vendor}"
export DESK_VENDOR_DIR="$vendor"
network="${DESK_MAC_NETWORK_DIR:-$PWD/local/direct-mac}"
sign_identity="${DESK_CODESIGN_IDENTITY:--}"
installer_identity="${DESK_INSTALLER_IDENTITY:-}"
notary_profile="${DESK_NOTARY_PROFILE:-}"

export DESK_BUILD_MODE="${DESK_BUILD_MODE:-release}"
case "$DESK_BUILD_MODE" in
    release)
        if [[ "$sign_identity" != "Developer ID Application: "* || "$installer_identity" != "Developer ID Installer: "* || -z "$notary_profile" ]]; then
            echo "正式发布需要 Developer ID Application、Developer ID Installer 和公证配置。仅本地测试可使用 DESK_BUILD_MODE=test。" >&2
            exit 1
        fi
        team_pattern='\(([A-Z0-9]{10})\)$'
        if [[ ! "$sign_identity" =~ $team_pattern || "$installer_identity" != *"(${BASH_REMATCH[1]})" ]]; then
            echo "应用和安装包签名必须使用同一 Developer ID 团队。" >&2
            exit 1
        fi
        team="${BASH_REMATCH[1]}"
        ;;
    test)
        release_version="$(/usr/bin/plutil -extract CFBundleShortVersionString raw scripts/controller-info.plist)"
        pkg_output="${DESK_PKG_OUTPUT:-$PWD/local/Desk Remote $release_version Mac universal TEST.pkg}"
        notary_profile=""
        echo "仅供内部测试，不提交公证。" >&2
        ;;
    *) echo "DESK_BUILD_MODE 必须是 release 或 test" >&2; exit 1 ;;
esac
for component in Sunshine Moonlight; do
    if [[ ! -x "$vendor/$component.app/Contents/MacOS/$component" ]]; then
        printf '%s\n' "缺少 $vendor/$component.app。" \
            "请先运行 scripts/fetch-mac-vendor.sh 下载并核对官方 Sunshine 和 Moonlight，或用 DESK_VENDOR_DIR 指向已有目录。" >&2
        exit 1
    fi
done
if [[ ! -x "$network/tailscale" || ! -x "$network/tailscaled" ]]; then
    echo "缺少直连组网组件 $network。请先运行 scripts/build-mac-network.sh。" >&2
    exit 1
fi
mkdir "$temp_dir/network-input"
cp "$network/tailscale" "$network/tailscaled" "$network/direct-only.sha256" "$network/LICENSE" "$temp_dir/network-input/"
network="$temp_dir/network-input"
python3 scripts/verify-direct-network.py "$network" macos
cmp "$network/LICENSE" scripts/licenses/Tailscale.txt

scripts/build-mac.sh -c release "$@"

stage_root="$temp_dir/desk-payload"
mkdir -m 755 "$stage_root"
/usr/bin/ditto "$DESK_APP_OUTPUT" "$stage_root/Desk Remote.app"

version="$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$stage_root/Desk Remote.app/Contents/Info.plist")"
build="$(/usr/bin/plutil -extract CFBundleVersion raw "$stage_root/Desk Remote.app/Contents/Info.plist")"
# Write this release into the installer hooks (downgrade guard, post-install check).
hooks="$temp_dir/hooks"
for part in host-package network-package; do
    python3 -I scripts/mac-installer/stage-scripts.py "scripts/$part" "$hooks/$part" "$version" "$build"
done
components="$temp_dir/desk-components.plist"
/usr/bin/pkgbuild --analyze --root "$stage_root" "$components"
/usr/bin/plutil -replace 0.BundleIsRelocatable -bool NO "$components"
# PackageKit chooses a destination before preinstall. The legacy controller
# has a different ID at this exact path. Both preinstall scripts check the
# existing application against the product allowlist before any replacement.
/usr/bin/plutil -replace 0.BundleHasStrictIdentifier -bool NO "$components"
/usr/bin/plutil -replace 0.BundleOverwriteAction -string upgrade "$components"

desk_pkg="$temp_dir/DeskRemoteApp.pkg"
/usr/bin/pkgbuild --root "$stage_root" --component-plist "$components" --install-location /Applications \
  --ownership recommended --identifier com.deskremote.app --version "$version" --scripts "$hooks/host-package" "$desk_pkg"

mkdir -p "$(dirname "$pkg_output")"
unsigned_pkg="$temp_dir/DeskRemote-unsigned.pkg"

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
if [[ "$DESK_BUILD_MODE" == release ]]; then
    for exe in "$stage_root/Desk Remote.app" "$stage_root/Desk Remote.app/Contents/Resources/desk-agent" \
               "$network_root"/PrivilegedHelperTools/local.deskremote.tailscale{,d}; do
        /usr/bin/codesign --verify --strict \
          -R="anchor apple generic and certificate leaf[subject.OU] = \"$team\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists" "$exe"
    done
fi
/usr/bin/install -m 644 "$network/LICENSE" "$network_root/Application Support/DeskRemoteNetwork/LICENSE"
/usr/bin/install -m 644 scripts/network-package/local.deskremote.network.plist \
  "$network_root/LaunchDaemons/local.deskremote.network.plist"
/usr/bin/install -m 755 "$hooks/network-package/operator.sh" "$network_root/PrivilegedHelperTools/local.deskremote.operator"
/usr/bin/install -m 755 "$hooks/network-package/maintenance.sh" "$network_root/PrivilegedHelperTools/local.deskremote.maintenance"
/usr/bin/install -m 644 scripts/network-package/local.deskremote.operator.plist "$network_root/LaunchDaemons/local.deskremote.operator.plist"
/usr/bin/plutil -lint "$network_root"/LaunchDaemons/*.plist
for binary in "$stage_root/Desk Remote.app/Contents/MacOS/DeskController" \
              "$stage_root/Desk Remote.app/Contents/Resources/desk-agent" \
              "$network_root"/PrivilegedHelperTools/local.deskremote.tailscale{,d}; do
    # Universal: one installer for Apple silicon and Intel Macs.
    /usr/bin/lipo "$binary" -verify_arch arm64 x86_64
done
/usr/bin/pkgbuild --root "$network_root" --install-location /Library --ownership recommended \
  --identifier com.deskremote.network-agent --version "$version" --scripts "$hooks/network-package" "$network_pkg"
/usr/bin/productbuild --synthesize --package "$network_pkg" --package "$desk_pkg" "$temp_dir/Distribution"
mkdir "$temp_dir/pages"
/usr/bin/install -m 644 scripts/mac-installer/{welcome,conclusion}.html "$temp_dir/pages/"
python3 scripts/mac-installer/distribution.py "$temp_dir/Distribution" "$DESK_BUILD_MODE"
/usr/bin/productbuild --distribution "$temp_dir/Distribution" --resources "$temp_dir/pages" \
  --package-path "$temp_dir" "$unsigned_pkg"

if [[ -n "$installer_identity" ]]; then
    candidate="$temp_dir/signed.pkg"
    /usr/bin/productsign --sign "$installer_identity" --timestamp "$unsigned_pkg" "$candidate"
    /usr/sbin/pkgutil --check-signature "$candidate"
else
    candidate="$unsigned_pkg"
fi

if [[ -n "$notary_profile" ]]; then
    /usr/bin/xcrun notarytool submit "$candidate" --keychain-profile "$notary_profile" --wait \
      --output-format json > "$temp_dir/notary.json"
    python3 scripts/verify-distribution.py mac-notary "$temp_dir/notary.json"
    /usr/bin/xcrun stapler staple "$candidate"
    /usr/bin/xcrun stapler validate "$candidate"
    /usr/sbin/spctl --assess --type install --verbose "$candidate"
fi

/usr/sbin/pkgutil --expand-full "$candidate" "$temp_dir/expanded"
for page in welcome conclusion; do
    cmp "$temp_dir/pages/$page.html" "$temp_dir/expanded/Resources/$page.html"
done
python3 scripts/verify-distribution.py mac-package "$temp_dir/expanded" "$stage_root" "$network_root" --hooks "$hooks"

mv -f "$candidate" "$pkg_output"
printf '%s\n' "$pkg_output"
