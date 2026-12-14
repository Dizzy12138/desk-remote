"""Prepare a private build for the two disposable tsnet nodes only.

Never modify cached Tailscale sources. Apply the release direct-only changes,
scope packet listeners to loopback and suppress external endpoint discovery.
"""
from pathlib import Path
import sys

root = Path(sys.argv[1])

# Same pinned direct-only path as both desktop packages. Exclude all daemon
# setup, UI and OS integration. Assert boundaries to detect source drift.
source = Path("scripts/build-desktop-network.sh").read_text()
start = source.index("def replace(file, before, after):")
end = source.index("replace(main, 'sys.SocketPath", start)
fragment = source[start:end]
assert all(gate in fragment for gate in ["if !udpAddr.isDirect()", "wantDerpLocked", "isGeneveEncap"])
exec(compile(fragment, "scripts/build-desktop-network.sh", "exec"))

# Only endpoints created inside the test can be advertised. Do not run
# STUN, cloud discovery, interface discovery, or probe the local router.
replace(magicsock, 'func NewConn(opts Options) (*Conn, error) {',
        '''type loopbackOnly struct{}
func (loopbackOnly) ListenPacket(ctx context.Context, network, address string) (net.PacketConn, error) {
    if network == "udp4" { return net.ListenPacket("udp4", "127.0.0.1:0") }
    if network == "udp6" { return net.ListenPacket("udp6", "[::1]:0") }
    return nil, fmt.Errorf("unsupported network")
}
func NewConn(opts Options) (*Conn, error) {
    opts.TestOnlyPacketListener = loopbackOnly{}''')
replace(magicsock, 'func (c *Conn) determineEndpoints(ctx context.Context) ([]tailcfg.Endpoint, error) {',
        '''func (c *Conn) determineEndpoints(ctx context.Context) ([]tailcfg.Endpoint, error) {
    ap := c.pconn4.LocalAddr().AddrPort()
    if !ap.Addr().IsLoopback() { return nil, fmt.Errorf("non-loopback endpoint") }
    return []tailcfg.Endpoint{{Addr: ap, Type: tailcfg.EndpointLocal}}, nil
}
func (c *Conn) unusedDiscovery(ctx context.Context) ([]tailcfg.Endpoint, error) {''')
replace('tsnet/tsnet.go', 's.netMon, err = netmon.New(sys.Bus.Get(), tsLogf)',
        's.netMon = netmon.NewStatic()')
# Without this test-only restriction a dial after peer removal can fall back
# to the host OS. Stick to the userspace stack even for absent addresses.
replace('tsnet/tsnet.go', 's.dialer.UseNetstackForIP = func(ip netip.Addr) bool {',
        '''s.dialer.UseNetstackForIP = func(ip netip.Addr) bool {
        if netip.MustParsePrefix("100.64.0.0/10").Contains(ip.Unmap()) { return true }''')
