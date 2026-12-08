#!/bin/bash
# Builds the universal Windows client (single-file EXE and, when WiX / Windows SDK is present, MSI installer).
# Unlike pre-0.7 builds, release packages embed NO server URL or enrollment ticket; runtime enrollment uses
# deskremote:// deep links, MSI properties (SERVER=... TICKET=...), GPO/Registry, or JSON import.
#
# Optional EV / Authenticode code signing:
#   DESK_SIGNTOOL         Path to signtool.exe (default: signtool)
#   DESK_CERT_SHA1        Certificate thumbprint in Windows Certificate Store / hardware token
#   DESK_TIMESTAMP_URL    RFC 3161 timestamp server (default: http://timestamp.digicert.com)
#   DESK_SIGNTOOL_ARGS    Full custom arguments to `signtool sign` (overrides DESK_CERT_SHA1)
#   DESK_BUILD_MSI        Set to 1 on Windows with WiX v5 (`dotnet build installer/windows/DeskRemote.wixproj`) to emit MSI
set -euo pipefail
cd "$(dirname "$0")/.."

dotnet="${DESK_DOTNET:-dotnet}"
version="${DESK_VERSION:-0.7.0}"
vendor="${DESK_WINDOWS_VENDOR:-$PWD/local/windows-vendor}"
output="${DESK_WINDOWS_OUTPUT:-$PWD/local/Desk Remote ${version} Windows x64.exe}"
msi_output="${DESK_WINDOWS_MSI_OUTPUT:-$PWD/local/DeskRemote-${version}-x64.msi}"
network="${DESK_WINDOWS_NETWORK_DIR:-$PWD/local/windows-network-bin}"
profile="${DESK_WINDOWS_PROFILE:-}"
certificate="${DESK_WINDOWS_CA:-}"
signtool="${DESK_SIGNTOOL:-signtool}"
timestamp_url="${DESK_TIMESTAMP_URL:-http://timestamp.digicert.com}"

sign_binary() {
    local target="$1"
    if [[ -n "${DESK_SIGNTOOL_ARGS:-}" ]]; then
        # shellcheck disable=SC2086
        "$signtool" sign $DESK_SIGNTOOL_ARGS "$target"
    elif [[ -n "${DESK_CERT_SHA1:-}" ]]; then
        "$signtool" sign /sha1 "$DESK_CERT_SHA1" /fd SHA256 /tr "$timestamp_url" /td SHA256 "$target"
    fi
}

stage="$(mktemp -d "${TMPDIR:-/tmp}/desk-windows.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
umask 077
assets="$stage/assets"
mkdir "$assets"

(
    cd "$vendor"
    shasum -a 256 -c <<'HASHES'
233008e46f4c0e501a586cbfd6c4fd4a4c0d414a0b5fc7f13c070eb92ec3824b  Sunshine.zip
6f91d268b41ed5ca8066d9d7578dc403b8db190991ff48f00b1700465f8f7ebf  Moonlight.zip
HASHES
    cp Sunshine.zip Moonlight.zip "$assets/"
)
cp scripts/THIRD-PARTY.txt "$assets/"
for name in tailscale.exe tailscaled.exe wintun.dll LICENSE WINTUN-LICENSE.txt; do
    test -s "$network/$name"
    cp "$network/$name" "$assets/"
done
sign_binary "$assets/tailscale.exe"
sign_binary "$assets/tailscaled.exe"

python3 - "$assets" <<'HASHES'
import hashlib, json, sys
from pathlib import Path
assets = Path(sys.argv[1])
names = ('tailscale.exe', 'tailscaled.exe', 'wintun.dll', 'LICENSE', 'WINTUN-LICENSE.txt')
(assets / 'network-hashes.json').write_text(json.dumps({
    name: hashlib.sha256((assets / name).read_bytes()).hexdigest() for name in names
}))
HASHES
if [[ -n "$profile" ]]; then
    install -m 600 "$profile" "$assets/enrollment.json"
fi
if [[ -n "$certificate" ]]; then
    install -m 644 "$certificate" "$assets/certificate.pem"
fi

# 1) Standalone universal single-file executable
"$dotnet" publish Sources/DeskWindows/DeskWindows.csproj -c Release -r win-x64 --self-contained true \
    -p:Version="$version" -p:DeskResourceDirectory="$assets" -o "$stage/publish" --nologo "$@"
test -s "$stage/publish/Desk Remote.exe"
[[ "$(find "$stage/publish" -maxdepth 1 -type f | wc -l | tr -d ' ')" == 1 ]]
sign_binary "$stage/publish/Desk Remote.exe"
mkdir -p "$(dirname "$output")"
cp "$stage/publish/Desk Remote.exe" "$output"
chmod 644 "$output"
printf '%s\n' "$output"

# 2) Enterprise MSI installer (Program Files layout, no embedded extraction resources needed)
if [[ "${DESK_BUILD_MSI:-0}" == "1" ]]; then
    msi_stage="$stage/msi-stage"
    mkdir -p "$msi_stage/Moonlight"
    "$dotnet" publish Sources/DeskWindows/DeskWindows.csproj -c Release -r win-x64 --self-contained true \
        -p:Version="$version" -o "$stage/msi-app" --nologo "$@"
    cp "$stage/msi-app/Desk Remote.exe" "$msi_stage/Desk Remote.exe"
    sign_binary "$msi_stage/Desk Remote.exe"
    python3 - "$assets" "$msi_stage" <<'UNZIP'
import sys, zipfile
from pathlib import Path
assets, dst = Path(sys.argv[1]), Path(sys.argv[2])
with zipfile.ZipFile(assets / 'Sunshine.zip') as zf:
    zf.extractall(dst)
with zipfile.ZipFile(assets / 'Moonlight.zip') as zf:
    zf.extractall(dst / 'Moonlight')
UNZIP
    "$dotnet" build installer/windows/DeskRemote.wixproj -c Release \
        -p:ProductVersion="$version" \
        -p:RepoRoot="$PWD" \
        -p:StageDir="$msi_stage" \
        -p:NetworkDir="$assets" \
        -o "$stage/msi-out" --nologo
    built_msi="$(find "$stage/msi-out" -maxdepth 1 -name '*.msi' | head -n 1)"
    test -s "$built_msi"
    sign_binary "$built_msi"
    mkdir -p "$(dirname "$msi_output")"
    mv "$built_msi" "$msi_output"
    printf '%s\n' "$msi_output"
fi
