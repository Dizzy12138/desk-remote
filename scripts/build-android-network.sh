#!/bin/bash
# Builds the Android app's embedded mesh node (mobile/android/network) into an AAR.
#
# Same pinned tailscale source and the same direct-only patch as the desktop
# daemon: the tailscale version and the patch are read from
# scripts/build-desktop-network.sh, so there is one source of truth.
#
#   build-android-network.sh          patch, check, then gomobile bind (needs the Android SDK and NDK)
#   build-android-network.sh check    patch, go vet, go test and go build only (no SDK or NDK needed)
#
# Output (gitignored): mobile/android/network/build/deskmesh.aar, its SHA-256 and the licence notices.
# Environment: DESK_GO (go binary), DESK_ANDROID_NETWORK_DIR (output directory), DESK_ANDROID_TARGETS
# (gomobile targets), DESK_NETWORK_CA (optional private control-server CA, as for desktop),
# ANDROID_HOME/ANDROID_SDK_ROOT and ANDROID_NDK_HOME (or ANDROID_NDK_LATEST_HOME on GitHub runners).
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077

mode="${1:-aar}"
case "$mode" in aar|check) ;; *) echo "usage: build-android-network.sh [aar|check]" >&2; exit 2 ;; esac
go="${DESK_GO:-go}"
module="$PWD/mobile/android/network"
output="${DESK_ANDROID_NETWORK_DIR:-$module/build}"
targets="${DESK_ANDROID_TARGETS:-android/arm64,android/amd64,android/arm}"
package=deskremote.local/mobile/network/deskmesh
tags=ts_omit_logtail # never upload node logs to Tailscale's log service

# One pin for every platform.
version="$(sed -n 's/^version=\(v[0-9][0-9.]*\)$/\1/p' scripts/build-desktop-network.sh)"
[[ "$version" == v1.* ]] || { echo "tailscale version not found in scripts/build-desktop-network.sh" >&2; exit 1; }
if ! grep -qE "^[[:space:]]+tailscale.com $version\$" "$module/go.mod"; then
    echo "mobile/android/network/go.mod must require tailscale.com $version (the desktop pin)" >&2
    exit 1
fi
# gomobile and gobind are `tool` dependencies of the binding module: pinned by its go.mod/go.sum to the
# golang.org/x/mobile version the binding requires, and built with the x/tools that tailscale's requirements select
# (the x/tools of x/mobile's own go.mod does not build with Go 1.27), as the Tailscale Android app does.
grep -qE '^[[:space:]]+golang.org/x/mobile v' "$module/go.mod" || { echo "golang.org/x/mobile is not pinned in go.mod" >&2; exit 1; }
grep -qE '^[[:space:]]+golang.org/x/mobile/cmd/gomobile$' "$module/go.mod" || { echo "gomobile is not a tool of go.mod" >&2; exit 1; }

sha256_tool() {
    if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$@"; else sha256sum "$@"; fi
}
mod="$("$go" mod download -json "tailscale.com@$version" | python3 -c 'import json, sys; print(json.load(sys.stdin)["Dir"])')"
build="$(mktemp -d "${TMPDIR:-/tmp}/desk-android-net.XXXXXX")"
trap 'chmod -R u+w "$build"; rm -rf "$build"' EXIT
# Never patch the read-only module cache: work on a copy.
cp -R "$mod" "$build/tailscale"
chmod -R u+w "$build/tailscale"

# Apply the desktop direct-only patch: the magicsock and ipnlocal part, taken verbatim from
# build-desktop-network.sh (as scripts/interop and server/test/headscale-acl do). The daemon (cmd/tailscaled)
# and Windows parts that follow it do not apply to an embedded node. The assertions catch drift in either file.
python3 - "$build/tailscale" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
source = Path("scripts/build-desktop-network.sh").read_text()
start = source.index("def replace(file, before, after):")
end = source.index("replace(main, 'sys.SocketPath", start)
fragment = source[start:end]
for gate in ["wantDerpLocked() bool { return false }", "if !udpAddr.isDirect()", "wantUDPRelayPathDiscoveryLocked",
             "isGeneveEncap", "netMap.GetAddresses().Len() > 0"]:
    assert gate in fragment, f"direct-only patch fragment changed: {gate}"
exec(compile(fragment, "scripts/build-desktop-network.sh", "exec"))
# Prove the patch landed in the sources this build compiles.
assert "return false }" in (root / "wgengine/magicsock/derp.go").read_text().split("func (c *Conn) wantDerpLocked() bool", 1)[1][:40]
PY

# Build from a copy of the binding module that points at the patched source.
mkdir -p "$build/network"
cp "$module/go.mod" "$module/go.sum" "$build/network/"
cp -R "$module/deskmesh" "$build/network/deskmesh"
(cd "$build/network" && "$go" mod edit -replace "tailscale.com=$build/tailscale")

stamp="-X tailscale.com/version.shortStamp=${version#v} -X tailscale.com/version.longStamp=${version#v}-deskremote-direct-only"
if [[ -n "${DESK_NETWORK_CA:-}" ]]; then
    stamp="$stamp -X $package.pilotCA=$(base64 < "$DESK_NETWORK_CA" | tr -d '\r\n')"
fi

# Checks that need no Android toolchain: vet and build for Linux and (without cgo) for Android, unit tests on Linux.
(
    cd "$build/network"
    GOOS=linux GOARCH=amd64 CGO_ENABLED=0 "$go" vet -tags "$tags" ./...
    GOOS=android GOARCH=arm64 CGO_ENABLED=0 "$go" vet -tags "$tags" ./...
    GOOS=linux GOARCH=amd64 CGO_ENABLED=0 "$go" build -trimpath -tags "$tags" -ldflags "$stamp" ./...
    GOOS=android GOARCH=arm64 CGO_ENABLED=0 "$go" build -trimpath -tags "$tags" -ldflags "$stamp" ./...
    if [[ "$(uname -s)" == Linux ]]; then "$go" test -tags "$tags" ./...; fi
    GOBIN="$build/bin" "$go" install tool # gomobile and gobind
)
if [[ "$mode" == check ]]; then
    echo "OK: direct-only patch applied to tailscale $version; binding vetted, tested and built; gomobile built (no AAR in check mode)"
    exit 0
fi

sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
[[ -n "$sdk" && -d "$sdk" ]] || { echo "Android SDK not found: set ANDROID_HOME" >&2; exit 1; }
ndk="${ANDROID_NDK_HOME:-${ANDROID_NDK_LATEST_HOME:-}}"
[[ -n "$ndk" && -d "$ndk" ]] || { echo "Android NDK not found: set ANDROID_NDK_HOME" >&2; exit 1; }
export ANDROID_HOME="$sdk" ANDROID_NDK_HOME="$ndk"

export PATH="$build/bin:$PATH"
mkdir -p "$output"
(
    cd "$build/network"
    # minSdk 26 of the app. 16 KB ELF alignment for Android 15+ devices (as the Tailscale app builds it).
    gomobile bind -target "$targets" -androidapi 26 -javapkg com.deskremote.network -tags "$tags" -trimpath \
        -ldflags "$stamp -extldflags=-Wl,-z,max-page-size=16384" -o "$build/deskmesh.aar" ./deskmesh
)

# Every requested ABI is present and carries the direct-only stamp.
python3 - "$build/deskmesh.aar" "$targets" <<'PY'
import sys, zipfile
abi = {"android/arm64": "arm64-v8a", "android/amd64": "x86_64", "android/arm": "armeabi-v7a", "android/386": "x86"}
with zipfile.ZipFile(sys.argv[1]) as aar:
    names = set(aar.namelist())
    assert "classes.jar" in names, "classes.jar missing"
    for target in sys.argv[2].split(","):
        lib = f"jni/{abi[target]}/libgojni.so"
        assert lib in names, f"{lib} missing"
        assert b"-deskremote-direct-only" in aar.read(lib), f"{lib} lacks the direct-only version stamp"
PY
install -m 644 "$build/deskmesh.aar" "$output/deskmesh.aar"
mkdir -p "$output/notices"
install -m 644 "$mod/LICENSE" "$output/notices/tailscale-LICENSE.txt"
install -m 644 "$("$go" env GOROOT)/LICENSE" "$output/notices/go-LICENSE.txt"
(cd "$output" && sha256_tool deskmesh.aar > deskmesh.aar.sha256)
echo "OK: $output/deskmesh.aar (tailscale $version, direct-only, $targets)"
