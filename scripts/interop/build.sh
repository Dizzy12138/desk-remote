#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
umask 077
base="$PWD"
export GOROOT="$base/local/go-toolchain/go"
export GOMODCACHE="$base/local/go-toolchain/modcache" GOCACHE="$base/local/go-toolchain/buildcache"
export GOENV=off GOTOOLCHAIN=local GOWORK=off GOPROXY=off GOTELEMETRY=off
profile="${DESK_SAMPLE_PROFILE:-baseline}"
case "$profile" in
    baseline|hevc-4k) ;;
    stream) [[ "${DESK_PROBE_ROLE:-}" == host && -n "${DESK_PROBE_OUT:-}" ]] || exit 2 ;;
    *) exit 2 ;;
esac
out="${DESK_PROBE_OUT:-$base/local/interop}"
[[ "$out" == /* ]] || exit 2
mkdir -p "$out"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/desk-interop-build.XXXXXXXX")"
trap 'chmod -R u+w "$scratch"; rm -rf "$scratch"' EXIT
ditto "$GOMODCACHE/tailscale.com@v1.106.4" "$scratch/src"
chmod -R u+w "$scratch/src"
# Reuse the pinned daemon source patch, including Windows interface selection.
# Neither daemon command nor its OS integration is built into these probes.
python3 - "$scratch/src" "$profile" <<'PY'
from pathlib import Path
import sys
streaming = sys.argv.pop() == "stream"
source = Path("scripts/build-desktop-network.sh").read_text()
start = source.index("from pathlib import Path\nimport sys\n\nroot = Path(sys.argv[1])")
end = source.index("\nPY\n", start)
patch = source[start:end]
assert all(s in patch for s in ["if !udpAddr.isDirect()", "wantDerpLocked", "isGeneveEncap", "netns_windows.go"])
sys.argv.append("windows")
exec(compile(patch, "scripts/build-desktop-network.sh", "exec"))
# tsnet normally selects netstack only for a currently known peer. A peer
# can disappear between the direct-path check and Dial. Keep all lab mesh
# destinations inside the userspace stack even then, never the OS dialer.
# This applies only to the disposable probe sources, not the shipped daemon.
replace("tsnet/tsnet.go", "s.dialer.UseNetstackForIP = func(ip netip.Addr) bool {",
        'deskLabMesh := netip.MustParsePrefix("100.64.0.0/10")\n'
        '\ts.dialer.UseNetstackForIP = func(ip netip.Addr) bool {\n'
        '\t\tif deskLabMesh.Contains(ip.Unmap()) { return true }')
if streaming:
    # Instrument the two temporary nodes only. Never patch the source cache
    # or the shipped daemon. Mac records kernel arrival and application read.
    import shutil
    wire = root / "desktransport"
    wire.mkdir()
    for f in Path("scripts/interop/wiretiming").glob("*.go"):
        if not f.name.endswith("_test.go"):
            shutil.copyfile(f, wire/f.name)
    sock = "wgengine/magicsock/rebinding_conn.go"
    replace(sock, 'import (\n', 'import (\n\t"tailscale.com/desktransport"\n\t"runtime"\n')
    replace(sock, 'ps[i] = batching.TryUpgradeToConn(',
            'if c,ok:=ps[i].(*net.UDPConn); ok && runtime.GOOS=="darwin" { wiretiming.Enable(c) }\n\t\t\tps[i] = batching.TryUpgradeToConn(')
    replace(sock, 'n, addr, err := pconn.ReadFromUDPAddrPort(b)',
            'n, addr, err := wiretiming.Read(pconn,b)')
    replace(sock, 'n, err := pconn.WriteToUDPAddrPort(b, addr)',
            'n, err := pconn.WriteToUDPAddrPort(b, addr)\n\t\tif err==nil && runtime.GOOS=="windows" { wiretiming.Sent(addr,n) }')
    replace(magicsock, 'import (\n', 'import (\n\t"tailscale.com/desktransport"\n')
    replace(magicsock, 'metricRecvUDPError.Add(1)', 'wiretiming.ReadError()\n\t\t\t\tmetricRecvUDPError.Add(1)')
PY
cd "$scratch/src"
mkdir -p cmd/deskprobe
cp "$base/scripts/interop/probe.go" cmd/deskprobe/
cp "$base/scripts/interop/bootstrap.go" cmd/deskprobe/
cp "$base/scripts/interop/stream.go" cmd/deskprobe/
if [[ "$profile" == stream ]]; then
    cat > cmd/deskprobe/timing.go <<'GO'
package main
import "tailscale.com/desktransport"
func init() { startWire = wiretiming.Start; takeWire = wiretiming.Take; wireProfile = wiretiming.Profile }
GO
fi
build_probe() {
    local platform=$1 arch=$2 name=$3
    export GOOS="$platform" GOARCH="$arch" CGO_ENABLED=0
    if [[ "${1:-}" == darwin ]]; then export CGO_ENABLED=1 MACOSX_DEPLOYMENT_TARGET=14.0; fi
    local flags=""
    if [[ "$platform" == windows && -n "${DESK_PROBE_URL:-}" ]]; then
        [[ -s "$base/scripts/interop/bootstrap.go" && -n "${DESK_PROBE_PIN:-}" ]] || return 1
        flags="-X main.bootstrapURL=${DESK_PROBE_URL} -X main.bootstrapPin=${DESK_PROBE_PIN} -X main.bootstrapRole=${DESK_PROBE_ROLE:-controller}"
    fi
    "$GOROOT/bin/go" build -p 4 -trimpath -tags ts_omit_logtail,ts_omit_portmapper,ts_omit_useproxy -ldflags "-s -w $flags -X main.sampleProfile=$profile -X tailscale.com/version.shortStamp=1.106.4 -X tailscale.com/version.longStamp=1.106.4-deskremote-direct-only" -o "$out/$name" ./cmd/deskprobe
    shasum -a 256 "$out/$name"
}
build_probe darwin arm64 mac-probe & mac_pid=$!
build_probe windows amd64 deskprobe.exe & win_pid=$!
status=0
wait "$mac_pid" || status=1
wait "$win_pid" || status=1
exit "$status"
