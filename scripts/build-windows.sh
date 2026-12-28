#!/bin/bash
# Builds the universal Windows client (single-file EXE and, when WiX / Windows SDK is present, MSI installer).
# Unlike pre-0.7 builds, release packages carry no enrollment ticket; runtime enrollment uses
# deskremote:// deep links, MSI properties (SERVER=... TICKET=...), GPO/Registry, or JSON import.
#
# Authenticode code signing (required for release):
#   DESK_DEFAULT_SERVER   Required release HTTPS origin, never read from the user's runtime environment.
#   DESK_SIGNTOOL         Path to signtool.exe (default: signtool)
#   DESK_CERT_SHA1        Certificate thumbprint in Windows Certificate Store / hardware token
#   DESK_TIMESTAMP_URL    RFC 3161 timestamp server (default: http://timestamp.digicert.com)
#   DESK_SIGNTOOL_ARGS    Full custom arguments to `signtool sign` (overrides DESK_CERT_SHA1)
#   DESK_BUILD_MSI        Set to 1 on Windows with WiX v5 (`dotnet build installer/windows/DeskRemote.wixproj`) to emit MSI
#
# 2.0 (WebRTC): set DESK_RTC2=1 and put DeskRTC.exe with its notices in local/rtc-win (scripts/build-rtc-win.sh, any
# system with Rust and mingw-w64). None of the 1.x inputs below are used then.
#
# Inputs: run scripts/fetch-windows-vendor.sh (Sunshine.zip, Moonlight.zip -> local/windows-vendor) and
# scripts/build-desktop-network.sh windows (-> local/direct-win) first.
set -euo pipefail
cd "$(dirname "$0")/.."

dotnet="${DESK_DOTNET:-dotnet}"
rtc="${DESK_RTC2:-0}"
case "$rtc" in
    0) version="${DESK_VERSION:-1.0.1}" ;;
    1) version="${DESK_VERSION:-2.0.0}" ;;
    *) echo "DESK_RTC2 必须是 0 或 1" >&2; exit 1 ;;
esac
rtc_dir="${DESK_RTC_DIR:-$PWD/local/rtc-win}"
vendor="${DESK_WINDOWS_VENDOR:-$PWD/local/windows-vendor}"
output="${DESK_WINDOWS_OUTPUT:-$PWD/local/Desk Remote ${version} Windows x64.exe}"
msi_output="${DESK_WINDOWS_MSI_OUTPUT:-$PWD/local/DeskRemote-${version}-x64.msi}"
network="${DESK_WINDOWS_NETWORK_DIR:-$PWD/local/direct-win}"
profile="${DESK_WINDOWS_PROFILE:-}"
certificate="${DESK_WINDOWS_CA:-}"
signtool="${DESK_SIGNTOOL:-signtool}"
timestamp_url="${DESK_TIMESTAMP_URL:-http://timestamp.digicert.com}"

mode="${DESK_BUILD_MODE:-release}"
default_server="$(python3 -I scripts/desktop-origin.py "${DESK_DEFAULT_SERVER:-}" "$mode")"
build_properties=("-p:DeskBuildMode=$mode" "-p:DeskDefaultServer=$default_server")
if [[ "$rtc" == 1 ]]; then
    build_properties+=("-p:DeskRtc2=true")
fi
case "$mode" in
    release)
        if [[ -z "${DESK_CERT_SHA1:-}" && -z "${DESK_SIGNTOOL_ARGS:-}" ]] || ! command -v "$signtool" >/dev/null; then
            echo "正式发布必须配置 SignTool、签名证书和时间戳。仅本地测试可使用 DESK_BUILD_MODE=test。" >&2
            exit 1
        fi
        if [[ -n "$profile" || -n "$certificate" ]]; then
            echo "禁止把部署票据或试点证书写入正式分发包。" >&2
            exit 1
        fi
        ;;
    test)
        output="${DESK_WINDOWS_OUTPUT:-$PWD/local/Desk Remote ${version} Windows x64 TEST.exe}"
        msi_output="${DESK_WINDOWS_MSI_OUTPUT:-$PWD/local/DeskRemote-${version}-x64-TEST.msi}"
        echo "仅供内部测试，未验证正式签名。" >&2
        ;;
    *) echo "DESK_BUILD_MODE 必须是 release 或 test" >&2; exit 1 ;;
esac
case "${DESK_BUILD_MSI:-0}" in
    0|1) ;;
    *) echo "DESK_BUILD_MSI 必须是 0 或 1" >&2; exit 1 ;;
esac

# Under Git Bash, preserve SignTool switches instead of converting them to Windows paths.
export MSYS2_ARG_CONV_EXCL="/pa;/all;/tw;/sha1;/fd;/tr;/td${MSYS2_ARG_CONV_EXCL:+;$MSYS2_ARG_CONV_EXCL}"

verify_signature() {
    # /tw makes a missing timestamp a warning; SignTool returns exit 2 on warnings.
    "$signtool" verify /pa /all /tw "$1"
}

sign_binary() {
    local target="$1"
    if [[ -n "${DESK_SIGNTOOL_ARGS:-}" ]]; then
        local -a custom_args
        read -r -a custom_args <<< "$DESK_SIGNTOOL_ARGS"
        "$signtool" sign "${custom_args[@]}" "$target"
    elif [[ -n "${DESK_CERT_SHA1:-}" ]]; then
        "$signtool" sign /sha1 "$DESK_CERT_SHA1" /fd SHA256 /tr "$timestamp_url" /td SHA256 "$target"
    fi
    if [[ "$mode" == release ]]; then
        verify_signature "$target"
    fi
}

stage="$(mktemp -d "${TMPDIR:-/tmp}/desk-windows.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
umask 077
assets="$stage/assets"
mkdir "$assets"

if [[ "$rtc" == 1 ]]; then
    for name in DeskRTC.exe NOTICES.txt; do
        if [[ ! -s "$rtc_dir/$name" ]]; then
            echo "缺少 $rtc_dir/$name。请先运行 scripts/build-rtc-win.sh。" >&2
            exit 1
        fi
    done
    cp "$rtc_dir/DeskRTC.exe" "$assets/"
    sign_binary "$assets/DeskRTC.exe"
    python3 scripts/package-notices.py "$mode" "$assets/THIRD-PARTY.txt" --rtc "$rtc_dir/NOTICES.txt"
else
for name in Sunshine.zip Moonlight.zip; do
    if [[ ! -s "$vendor/$name" ]]; then
        echo "缺少 $vendor/$name。请先运行 scripts/fetch-windows-vendor.sh 下载并核对官方 Sunshine / Moonlight 组件。" >&2
        exit 1
    fi
done
cp "$vendor/Sunshine.zip" "$vendor/Moonlight.zip" "$assets/"
for name in tailscale.exe tailscaled.exe wintun.dll LICENSE WINTUN-LICENSE.txt; do
    if [[ ! -s "$network/$name" ]]; then
        echo "缺少 $network/$name。请先运行 scripts/build-desktop-network.sh windows 生成仅直连组网组件。" >&2
        exit 1
    fi
    cp "$network/$name" "$assets/"
done
# Check the staged bytes, not an earlier snapshot of the shared vendor directory.
cp "$network/direct-only.sha256" "$assets/"
python3 scripts/verify-direct-network.py "$assets" windows
rm "$assets/direct-only.sha256"
if [[ "$mode" == release ]]; then
    python3 scripts/verify-distribution.py windows-assets "$assets" --verify-dir "$stage/check"
    verify_signature "$stage/check/Moonlight.exe"
    verify_signature "$assets/wintun.dll"
else
    python3 scripts/verify-distribution.py windows-assets "$assets"
fi
python3 scripts/package-notices.py "$mode" "$assets/THIRD-PARTY.txt"
if [[ -n "${DESK_TEST_SUNSHINE_EXE:-}${DESK_TEST_SUNSHINE_SHA256:-}" ]]; then
    if [[ "$mode" != test || "${DESK_BUILD_MSI:-0}" != 0 ]]; then
        echo "自编译采集组件仅供内部单文件测试。" >&2
        exit 1
    fi
    python3 -I scripts/sunshine/stage-test.py "$assets" "$DESK_TEST_SUNSHINE_EXE" "$DESK_TEST_SUNSHINE_SHA256"
fi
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
fi
if [[ -n "$profile" ]]; then
    install -m 600 "$profile" "$assets/enrollment.json"
fi
if [[ -n "$certificate" ]]; then
    install -m 644 "$certificate" "$assets/certificate.pem"
fi

# 1) Standalone universal single-file executable
"$dotnet" publish Sources/DeskWindows/DeskWindows.csproj -c Release -r win-x64 --self-contained true \
    -p:Version="$version" -p:DeskResourceDirectory="$assets" -o "$stage/publish" --nologo "$@" "${build_properties[@]}"
test -s "$stage/publish/Desk Remote.exe"
[[ "$(find "$stage/publish" -maxdepth 1 -type f | wc -l | tr -d ' ')" == 1 ]]
sign_binary "$stage/publish/Desk Remote.exe"
python3 scripts/verify-distribution.py windows-exe "$stage/publish/Desk Remote.exe" \
    --assets "$assets" --mode "$mode"

# 2) Enterprise MSI installer (Program Files layout, no embedded extraction resources needed)
if [[ "${DESK_BUILD_MSI:-0}" == "1" ]]; then
    msi_stage="$stage/msi-stage"
    mkdir -p "$msi_stage"
    "$dotnet" publish Sources/DeskWindows/DeskWindows.csproj -c Release -r win-x64 --self-contained true \
        -p:Version="$version" -o "$stage/msi-app" --nologo "$@" "${build_properties[@]}"
    cp "$stage/msi-app/Desk Remote.exe" "$msi_stage/Desk Remote.exe"
    sign_binary "$msi_stage/Desk Remote.exe"
    python3 scripts/verify-distribution.py windows-exe "$msi_stage/Desk Remote.exe" --mode "$mode"
    if [[ "$rtc" == 1 ]]; then
        cp "$assets/DeskRTC.exe" "$msi_stage/DeskRTC.exe"
    else
        python3 - "$assets" "$msi_stage" <<'UNZIP'
import sys, zipfile
from pathlib import Path
assets, dst = Path(sys.argv[1]), Path(sys.argv[2])
with zipfile.ZipFile(assets / 'Sunshine.zip') as zf:
    zf.extractall(dst)
with zipfile.ZipFile(assets / 'Moonlight.zip') as zf:
    zf.extractall(dst / 'Moonlight')
UNZIP
    fi
    "$dotnet" build installer/windows/DeskRemote.wixproj -c Release \
        -p:ProductVersion="$version" \
        -p:RepoRoot="$PWD" \
        -p:StageDir="$msi_stage" \
        -p:NetworkDir="$assets" \
        -p:DeskRtc2="$rtc" \
        -o "$stage/msi-out" --nologo
    built_msi="$(find "$stage/msi-out" -maxdepth 1 -name '*.msi' | head -n 1)"
    test -s "$built_msi"
    sign_binary "$built_msi"
fi

# Avoid publishing a new standalone EXE if signing or verifying its requested MSI failed.
mkdir -p "$(dirname "$output")"
artifact="$(mktemp "$(dirname "$output")/.desk-exe.XXXXXX")"
trap 'rm -rf "$stage"; rm -f "$artifact"' EXIT
cp "$stage/publish/Desk Remote.exe" "$artifact"
chmod 644 "$artifact"
mv -f "$artifact" "$output"
printf '%s\n' "$output"
if [[ "${DESK_BUILD_MSI:-0}" == "1" ]]; then
    mkdir -p "$(dirname "$msi_output")"
    mv "$built_msi" "$msi_output"
    printf '%s\n' "$msi_output"
fi
