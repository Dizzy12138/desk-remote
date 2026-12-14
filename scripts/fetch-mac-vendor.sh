#!/bin/bash
# Downloads the official Moonlight and Sunshine macOS releases that the build
# expects into local/vendor (or DESK_VENDOR_DIR), verifying the disk image and
# executable SHA-256 values pinned in scripts/verify-distribution.py.
#
#   scripts/fetch-mac-vendor.sh                 download, verify and unpack (macOS)
#   scripts/fetch-mac-vendor.sh --download-only download and verify the images (any OS)
#
# Only the official builds are fetched. The internal-test Sunshine with
# scripts/sunshine/videotoolbox-idr.patch is built locally from source
# (scripts/sunshine/README.md) and is accepted by DESK_BUILD_MODE=test only.
#
# The pinned Sunshine is the arm64-only official build; Moonlight is universal.
# An Intel Mac can therefore control other devices but cannot host.
set -euo pipefail
cd "$(dirname "$0")/.."

vendor="${DESK_VENDOR_DIR:-$PWD/local/vendor}"
cache="${DESK_VENDOR_CACHE:-$PWD/local/vendor-downloads}"
download_only=0
case "${1:-}" in
    "") ;;
    --download-only) download_only=1 ;;
    *) echo "用法：$0 [--download-only]" >&2; exit 2 ;;
esac

sha256() {
    if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1"; else sha256sum "$1"; fi | cut -d ' ' -f 1
}

if [[ "$download_only" == 0 && "$(uname -s)" != Darwin ]]; then
    echo "解包和签名校验需要 macOS（hdiutil、ditto、codesign）。在其他系统上可使用 --download-only 仅下载并核对磁盘映像。" >&2
    exit 1
fi

mkdir -p "$cache"
downloads="$(python3 -I scripts/verify-distribution.py mac-downloads)"

fetch() {
    local name="$1" url="$2" expected="$3" image
    image="$cache/${url##*/}"
    if [[ -f "$image" && "$(sha256 "$image")" == "$expected" ]]; then
        printf '%s：已缓存 %s\n' "$name" "${image##*/}"
        return 0
    fi
    rm -f "$image" "$image.part"
    printf '%s：下载 %s\n' "$name" "$url"
    curl -fL# --retry 3 --proto '=https' --tlsv1.2 -o "$image.part" "$url"
    local actual
    actual="$(sha256 "$image.part")"
    if [[ "$actual" != "$expected" ]]; then
        rm -f "$image.part"
        printf '%s 的 SHA-256 不符：%s，预期 %s。已删除下载文件。\n' "${url##*/}" "$actual" "$expected" >&2
        return 1
    fi
    mv "$image.part" "$image"
}

copy_app() {
    local name="$1" app="$2" staging="$vendor/.$1.app.new"
    if [[ ! -d "$app" || -L "$app" ]]; then
        printf '磁盘映像中未找到 %s.app。\n' "$name" >&2
        return 1
    fi
    mkdir -p "$vendor" && rm -rf "$staging" &&
        /usr/bin/ditto "$app" "$staging" &&
        /usr/bin/codesign --verify --deep --strict "$staging" &&
        rm -rf "${vendor:?}/$name.app" &&
        mv "$staging" "$vendor/$name.app"
}

unpack() {
    local name="$1" image="$2" mount status=0
    mount="$(mktemp -d "${TMPDIR:-/tmp}/desk-vendor-mount.XXXXXX")"
    /usr/bin/hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$mount" "$image" >/dev/null < /dev/null
    copy_app "$name" "$mount/$name.app" || status=$?
    # Always detach, even when the copy failed.
    /usr/bin/hdiutil detach -quiet "$mount" || /usr/bin/hdiutil detach -force -quiet "$mount" || true
    rmdir "$mount" 2>/dev/null || true
    if [[ "$status" != 0 ]]; then
        rm -rf "$vendor/.$name.app.new"
        printf '%s 解包或签名校验失败。\n' "$name" >&2
        return "$status"
    fi
    printf '%s：已复制到 %s\n' "$name" "$vendor/$name.app"
}

while read -r name url image_sha _executable_sha; do
    fetch "$name" "$url" "$image_sha"
    if [[ "$download_only" == 0 ]]; then
        unpack "$name" "$cache/${url##*/}"
    fi
done <<< "$downloads"

if [[ "$download_only" == 1 ]]; then
    printf '%s\n' "磁盘映像已核对，位于 $cache。请在 Mac 上运行本脚本（不带参数）解包到 $vendor。"
    exit 0
fi
# Checks bundle identifier, version and the executable digest pinned for release.
python3 -I scripts/verify-distribution.py mac-apps "$vendor" --mode release
printf '%s\n' "串流组件已就绪：$vendor" \
    "内部测试如需使用带 IDR 补丁的 Sunshine，请按 scripts/sunshine/README.md 从源码构建后替换 $vendor/Sunshine.app（仅 DESK_BUILD_MODE=test 接受）。"
