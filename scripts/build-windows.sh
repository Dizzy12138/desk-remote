#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

dotnet="${DESK_DOTNET:-dotnet}"
vendor="${DESK_WINDOWS_VENDOR:-$PWD/local/windows-vendor}"
output="${DESK_WINDOWS_OUTPUT:-$PWD/local/Desk Remote 0.6.0 Windows x64.exe}"
network="${DESK_WINDOWS_NETWORK_DIR:-$PWD/local/windows-network-bin}"
profile="${DESK_WINDOWS_PROFILE:-}"
certificate="${DESK_WINDOWS_CA:-}"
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

"$dotnet" publish Sources/DeskWindows/DeskWindows.csproj -c Release -r win-x64 --self-contained true \
    -p:DeskResourceDirectory="$assets" -o "$stage/publish" --nologo "$@"
test -s "$stage/publish/Desk Remote.exe"
[[ "$(find "$stage/publish" -maxdepth 1 -type f | wc -l | tr -d ' ')" == 1 ]]
mkdir -p "$(dirname "$output")"
mv "$stage/publish/Desk Remote.exe" "$output"
chmod 600 "$output"
printf '%s\n' "$output"
