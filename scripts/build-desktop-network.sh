#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077

target="${1:?usage: build-desktop-network.sh macos|windows}"
go="${DESK_GO:-go}"
version=v1.106.4
case "$target" in
  windows) output="${DESK_WINDOWS_NETWORK_DIR:-$PWD/local/direct-win}"; export GOOS=windows GOARCH=amd64 CGO_ENABLED=0 ;;
  macos)
    output="${DESK_MAC_NETWORK_DIR:-$PWD/local/direct-mac}"
    export CGO_ENABLED=1 MACOSX_DEPLOYMENT_TARGET=14.0
    # Include the deployment target in Go's cgo cache key as well as the link.
    export CGO_CFLAGS="${CGO_CFLAGS:--O2 -g} -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
    export CGO_LDFLAGS="${CGO_LDFLAGS:--O2 -g} -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
    ;;
  *) exit 2 ;;
esac
mkdir -p "$output"
# shasum ships with macOS; GNU coreutils sha256sum prints the same format.
sha256_tool() {
    if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$@"; else sha256sum "$@"; fi
}
mod="$("$go" mod download -json "tailscale.com@$version" | python3 -c 'import json, sys; print(json.load(sys.stdin)["Dir"])')"
build="$(mktemp -d "${TMPDIR:-/tmp}/desk-net-source.XXXXXX")"
trap 'chmod -R u+w "$build"; rm -rf "$build"' EXIT
# Portable copy (Linux and macOS). The module cache is read-only; made writable below.
cp -R "$mod" "$build/src"
chmod -R u+w "$build/src"
python3 - "$build/src" "$target" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
target = sys.argv[2]

def replace(file, before, after):
    path = root / file
    text = path.read_text()
    if text.count(before) != 1:
        raise RuntimeError(f"Unexpected pinned source: {file}")
    path.write_text(text.replace(before, after))

main = 'cmd/tailscaled/tailscaled.go'
windows = 'cmd/tailscaled/tailscaled_windows.go'
# Keep UDP discovery and STUN endpoint collection. Never open a DERP
# connection, even when an older control server advertises a full map.
derp = 'wgengine/magicsock/derp.go'
endpoint = 'wgengine/magicsock/endpoint.go'
magicsock = 'wgengine/magicsock/magicsock.go'
replace(derp, 'func (c *Conn) wantDerpLocked() bool { return c.derpMap != nil }',
        'func (c *Conn) wantDerpLocked() bool { return false }')
# WireGuard may mirror traffic while deciding whether an endpoint is
# trustworthy. Require a physical peer UDP endpoint on *each* send. Still
# let sendDiscoPingsLocked above this point look for a direct route.
def replace_section(file, start, end, new):
    text = (root / file).read_text()
    begin = text.index(start)
    replace(file, text[begin:text.index(end, begin)], new)

replace(endpoint, 'udpAddr, derpAddr, startWGPing := de.addrForSendLocked(now, forceMirror)',
        'udpAddr, _, startWGPing := de.addrForSendLocked(now, false)')
replace_section(endpoint, 'if !udpAddr.ap.IsValid() && !derpAddr.IsValid() {\n\t\t// Make a last ditch',
                'var err error', 'if !udpAddr.isDirect() { return errNoUDPOrDERP }\n\t')
replace_section(endpoint, 'if derpAddr.IsValid() {\n\t\tallOk := true', 'return err\n}', '')
replace_section(endpoint, 'func (de *endpoint) wantUDPRelayPathDiscoveryLocked(now mono.Time) bool {',
                '\n}', 'func (de *endpoint) wantUDPRelayPathDiscoveryLocked(now mono.Time) bool {\n\treturn false')
replace(magicsock, 'pt, isGeneveEncap := packetLooksLike(b)\n\tsrc := epAddr{ap: ipp}',
        'pt, isGeneveEncap := packetLooksLike(b)\n'
        '\tif isGeneveEncap || ipp.Addr() == tailcfg.DerpMagicIPAddr { return false, false }\n'
        '\tsrc := epAddr{ap: ipp}')
# For the first, still unpaired device there will never be a live DERP or
# peer. Use the authorized control-plane address after existing expiry,
# WantRunning and machine-authorization checks. This is not peer readiness.
replace('ipn/ipnlocal/local.go', 'if st.NumLive > 0 || st.LiveDERPs > 0 {',
        'if st.NumLive > 0 || netMap.GetAddresses().Len() > 0 {')
replace(main, 'sys.SocketPath = args.socketpath', 'sys.SocketPath = args.socketpath\n\tsetDeskRemoteRoots(sys)')
replace(windows, 'sys := tsd.NewSystem()', 'sys := tsd.NewSystem()\n\tsetDeskRemoteRoots(sys)')
if target == 'windows':
    replace(windows, 'const timeout = 5 * time.Minute', 'const timeout = 35 * time.Second')
    replace(windows, 'log.Printf("Program starting:', 'closeStartupLog := deskRemoteStartupLog()\n\tdefer closeStartupLog()\n\tlog.Printf("Program starting:')
    pipe = 'safesocket/pipe_windows.go'
    replace(pipe,
            'winio.DialPipeAccessImpLevel(ctx, path, windows.GENERIC_READ|windows.GENERIC_WRITE, winio.PipeImpLevelIdentification)',
            'winio.DialPipeAccessImpLevel(ctx, path, deskRemotePipeClientAccess, winio.PipeImpLevelIdentification)')
    replace(pipe, '// windowsSDDL is the Security Descriptor set on the namedpipe.',
            '// FILE_APPEND_DATA shares its bit with FILE_CREATE_PIPE_INSTANCE.\n'
            '// A client of the administrator-protected pipe only needs to open existing instances.\n'
            'const deskRemotePipeClientAccess = (windows.FILE_GENERIC_READ | windows.FILE_GENERIC_WRITE) &^ windows.FILE_APPEND_DATA\n\n'
            '// windowsSDDL is the Security Descriptor set on the namedpipe.')
    # The Users mask matches deskRemotePipeClientAccess. Only administrators
    # and SYSTEM receive the create-instance bit.
    replace(pipe, 'D:P(A;;GWGR;;;BU)(A;;GWGR;;;SY)', 'D:P(A;;0x12019b;;;BU)(A;;GWGR;;;BA)(A;;GWGR;;;SY)')
    (root / 'cmd/tailscaled/deskremote_startup_windows.go').write_text('''package main

import (
    "io"
    "log"
    "os"
    "path/filepath"
    "strings"
    "sync"
)

type deskRemoteStartupWriter struct {
    mu sync.Mutex
    file *os.File
    left int
}

func (w *deskRemoteStartupWriter) Write(b []byte) (int, error) {
    s := strings.ToLower(string(b))
    if !strings.Contains(s, "wintun") && !strings.Contains(s, "tstun") &&
        !strings.Contains(s, "creating tun") && !strings.Contains(s, "ipnserver:") &&
        !strings.Contains(s, "netsetupsvc") && !strings.Contains(s, "safesocket") {
        return len(b), nil
    }
    w.mu.Lock()
    defer w.mu.Unlock()
    if w.left > 0 {
        n, _ := w.file.Write(b[:min(len(b), w.left)])
        w.left -= n
    }
    return len(b), nil
}

func deskRemoteStartupLog() func() {
    executable, err := os.Executable()
    if err != nil { return func() {} }
    file, err := os.OpenFile(filepath.Join(filepath.Dir(executable), "startup.log"), os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0600)
    if err != nil { return func() {} }
    original := log.Writer()
    log.SetOutput(io.MultiWriter(original, &deskRemoteStartupWriter{file:file, left:32*1024}))
    return func() { log.SetOutput(original); file.Close() }
}
''')
    replace(windows, 'const serviceName = "Tailscale"', 'const serviceName = "DeskRemoteNetwork"')
    replace(main, 'case "windows":\n\t\treturn "Tailscale"', 'case "windows":\n\t\treturn "Desk Remote"')
    # Wintun uses the fixed GUID when it creates the adapter. A separate
    # display name alone does not let the two Windows services coexist.
    replace('tsconst/tsconst.go', '{37217669-42da-4657-a55b-0d995d328250}',
            '{d575128b-3ffd-42ad-b0d7-8f4752555ffc}')
    replace('net/tstun/tun_windows.go', 'tun.WintunTunnelType = "Tailscale"',
            'tun.WintunTunnelType = "Desk Remote"')
    # A VPN can own the Windows default route even when the LAN coordinator
    # is reachable through a more specific route on the physical adapter.
    netns = 'net/netns/netns_windows.go'
    replace(netns,
            'if useRoute := bindToInterfaceByRoute.Load() || bindToInterfaceByRouteEnv(); useRoute {\n\t\taddr, err := parseAddress(address)\n\t\tif err == nil {',
            'addr, parseErr := parseAddress(address)\n'
            '\tif bindToInterfaceByRoute.Load() || bindToInterfaceByRouteEnv() || (parseErr == nil && addr.Unmap().IsPrivate()) {\n'
            '\t\tif parseErr == nil {')
    replace(netns,
            'if err != errUnspecifiedHost {\n\t\t\t\tlogf("[unexpected] netns: error parsing address %q: %v", address, err)',
            'if parseErr != errUnspecifiedHost {\n\t\t\t\tlogf("[unexpected] netns: error parsing address %q: %v", address, parseErr)')
    replace(netns, 'strings.Contains(iface.Description(), tsconst.WintunInterfaceDesc)',
            '(strings.Contains(iface.Description(), tsconst.WintunInterfaceDesc) ||\n'
            '\t\t\tstrings.Contains(iface.Description(), "Desk Remote Tunnel"))')
    # The shared UDP sockets bind to :port, before any peer is known. Pinning
    # them to a default interface (often a VPN) ignores more specific LAN
    # routes. Let Windows select the egress for each datagram. Leave the
    # control-plane dialer and direct-only checks intact.
    replace(magicsock, 'pconns, boundPort, err := sockopts.BindUDPGroup(',
            'control := netns.Listener(c.logf, c.netMon).Control\n'
            '\tif runtime.GOOS == "windows" { control = nil }\n'
            '\tpconns, boundPort, err := sockopts.BindUDPGroup(')
    replace(magicsock, 'netns.Listener(c.logf, c.netMon).Control,', 'control,')
    replace(main, 'if envknob.GOOS() == "windows" {\n\t\treturn 41641\n\t}', '')
    replace('paths/paths.go', r'WindowsProtectedPipePrefix + `Tailscale\tailscaled`',
            r'WindowsProtectedPipePrefix + `DeskRemote\tailscaled`')
    replace('paths/paths.go', '"ProgramData"), "Tailscale", "server-state.conf"',
            '"ProgramData"), "DeskRemoteNetwork", "server-state.conf"')

(root / 'cmd/tailscaled/deskremote_roots.go').write_text('''package main

import (
    "crypto/x509"
    "encoding/base64"
    "log"
    "tailscale.com/tsd"
)

// Optional private pilot CA. Trust is limited to this daemon and leaves system roots intact.
var deskRemotePilotCA string

func setDeskRemoteRoots(sys *tsd.System) {
    if deskRemotePilotCA == "" {
        return
    }
    pem, err := base64.StdEncoding.DecodeString(deskRemotePilotCA)
    roots := x509.NewCertPool()
    if err != nil || !roots.AppendCertsFromPEM(pem) {
        log.Fatal("Desk Remote pilot CA is invalid")
    }
    sys.ExtraRootCAs = roots
}
''')
PY
stamp="-X tailscale.com/version.shortStamp=${version#v} -X tailscale.com/version.longStamp=${version#v}-deskremote-direct-only"
if [[ -n "${DESK_NETWORK_CA:-}" ]]; then
    stamp="$stamp -X main.deskRemotePilotCA=$(base64 < "$DESK_NETWORK_CA" | tr -d '\r\n')"
fi
case "$target" in windows) suffix=.exe ;; macos) suffix= ;; esac
compile() {
    local destination="$1"
    (
        cd "$build/src"
        "$go" build -trimpath -ldflags "$stamp" -o "$destination/tailscale$suffix" ./cmd/tailscale
        "$go" build -trimpath -ldflags "$stamp" -o "$destination/tailscaled$suffix" ./cmd/tailscaled
    )
}
if [[ "$target" == macos ]]; then
    # Universal binaries for Apple silicon and Intel. cgo needs the macOS SDK,
    # so this target is built on a Mac; Go passes -arch to clang per GOARCH.
    for arch in arm64 amd64; do
        GOARCH="$arch" compile "$build/out-$arch"
    done
    for name in tailscale tailscaled; do
        lipo -create "$build/out-arm64/$name" "$build/out-amd64/$name" -output "$output/$name"
        lipo "$output/$name" -verify_arch arm64 x86_64
    done
else
    compile "$output"
fi
install -m 644 "$mod/LICENSE" "$output/LICENSE"
if [[ "$target" == windows ]]; then
    curl -fsSL --retry 2 https://www.wintun.net/builds/wintun-0.14.1.zip -o "$build/wintun.zip"
    printf '%s  %s\n' 07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51 "$build/wintun.zip" | sha256_tool -c
    unzip -p "$build/wintun.zip" wintun/bin/amd64/wintun.dll > "$output/wintun.dll"
    unzip -p "$build/wintun.zip" wintun/LICENSE.txt > "$output/WINTUN-LICENSE.txt"
fi
(
    cd "$output"
    sha256_tool "tailscale$suffix" "tailscaled$suffix" > direct-only.sha256
)
