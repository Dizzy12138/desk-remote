#!/bin/bash
# Downloads the upstream Sunshine and Moonlight Windows archives that build-windows.sh embeds, into
# local/windows-vendor (override with DESK_WINDOWS_VENDOR), and checks them against the SHA-256 pinned in
# scripts/verify-distribution.py. Nothing is extracted or executed here.
#
# The default (release and test) package uses the official, unmodified Sunshine "lite" archive. The patched
# Sunshine from scripts/sunshine/build-windows.sh is a separate, test-only replacement that build-windows.sh
# takes through DESK_TEST_SUNSHINE_EXE / DESK_TEST_SUNSHINE_SHA256 (single-file test EXE only). This script does
# not build or fetch that patched binary; see scripts/sunshine/README.md.
#
# Re-running is cheap: files that already match their pin are kept.
set -euo pipefail
cd "$(dirname "$0")/.."

vendor="${DESK_WINDOWS_VENDOR:-$PWD/local/windows-vendor}"
curl_bin="${DESK_CURL:-curl}"

# name|upstream URL. The digests are read from verify-distribution.py, so the pin has one home.
assets=(
    "Sunshine.zip|https://github.com/LizardByte/Sunshine/releases/download/v2026.914.233613/Sunshine-Windows-AMD64-lite.zip"
    "Moonlight.zip|https://github.com/moonlight-stream/moonlight-qt/releases/download/v6.2.0/MoonlightPortable-x64-6.2.0.zip"
)

pinned() {
    python3 -I - "$PWD/scripts" "$1" <<'PY'
import ast, sys
from pathlib import Path
source = (Path(sys.argv[1]) / "verify-distribution.py").read_text(encoding="utf-8")
for node in ast.parse(source).body:
    if isinstance(node, ast.Assign) and any(getattr(t, "id", None) == "WIN_ASSETS" for t in node.targets):
        print(ast.literal_eval(node.value)[sys.argv[2]])
        break
else:
    sys.exit("verify-distribution.py 中没有 WIN_ASSETS")
PY
}

sha256_of() {
    python3 -I - "$1" <<'PY'
import hashlib, sys
digest = hashlib.sha256()
with open(sys.argv[1], "rb") as source:
    for block in iter(lambda: source.read(1 << 20), b""):
        digest.update(block)
print(digest.hexdigest())
PY
}

mkdir -p "$vendor"
for entry in "${assets[@]}"; do
    name="${entry%%|*}"
    url="${entry#*|}"
    expected="$(pinned "$name")"
    target="$vendor/$name"
    if [[ -f "$target" && "$(sha256_of "$target")" == "$expected" ]]; then
        echo "已存在且摘要一致：$name"
        continue
    fi
    partial="$(mktemp "$vendor/.$name.XXXXXX")"
    trap 'rm -f "$partial"' EXIT
    echo "下载 $name ← $url"
    "$curl_bin" -fsSL --retry 3 --retry-delay 2 --proto '=https' --tlsv1.2 -o "$partial" "$url"
    actual="$(sha256_of "$partial")"
    if [[ "$actual" != "$expected" ]]; then
        echo "$name 的 SHA-256 与固定版本不符（期望 $expected，实际 $actual）。已丢弃下载内容。" >&2
        exit 1
    fi
    chmod 644 "$partial"
    mv -f "$partial" "$target"
    trap - EXIT
    echo "已核对：$name  $expected"
done
printf '%s\n' "$vendor"
