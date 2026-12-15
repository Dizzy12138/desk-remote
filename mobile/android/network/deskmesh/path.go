package deskmesh

import (
	"math"
	"net/netip"
	"strings"

	"tailscale.com/ipn/ipnstate"
)

// PingResult is the outcome of a disco ping to a peer: the equivalent of
// `tailscale ping`, which the desktop clients run before and during a stream.
//
// Direct is true only for a pong that came straight back over a numeric UDP
// endpoint of the pinged peer. A DERP or peer-relay pong, a pong from another
// node, a timeout and partial results are never direct (see classify).
type PingResult struct {
	Direct bool
	// Endpoint is the peer's UDP endpoint ("ip:port") when Direct.
	Endpoint string
	// Relay names the relay when the pong was relayed ("DERP(sha)",
	// "peer-relay(...)"). The direct-only build never opens DERP, so this is
	// expected to stay empty; it is reported so the caller can refuse it.
	Relay string
	// LatencyMillis is the round trip in milliseconds, or -1 when unknown.
	LatencyMillis int64
	// Error is a human-readable reason when there was no usable pong.
	Error string
}

// classify turns a local API ping result into a PingResult. It mirrors
// DeskNetworkPath.parse of the desktop clients (Sources/DeskCore/DeskAPI.swift):
// only a successful pong from the target over a non-zero UDP endpoint counts
// as direct.
func classify(target netip.Addr, r *ipnstate.PingResult, err error) *PingResult {
	out := &PingResult{LatencyMillis: -1}
	if err != nil {
		out.Error = err.Error()
		return out
	}
	if r == nil {
		out.Error = "no ping result"
		return out
	}
	if r.LatencySeconds > 0 && r.LatencySeconds <= 60 {
		out.LatencyMillis = int64(math.Round(r.LatencySeconds * 1000))
	}
	switch {
	case r.DERPRegionID != 0:
		out.Relay = "DERP(" + r.DERPRegionCode + ")"
	case r.PeerRelay != "":
		out.Relay = "peer-relay(" + r.PeerRelay + ")"
	}
	if r.Err != "" {
		out.Error = r.Err
		return out
	}
	if out.Relay != "" {
		out.Error = "relayed pong"
		return out
	}
	if r.IsLocalIP {
		out.Error = "target is this node"
		return out
	}
	if node, perr := netip.ParseAddr(strings.TrimSpace(r.NodeIP)); perr != nil || node.Unmap() != target.Unmap() {
		out.Error = "pong from another node"
		return out
	}
	endpoint, perr := netip.ParseAddrPort(r.Endpoint)
	if perr != nil || endpoint.Port() == 0 || !endpoint.Addr().IsValid() || endpoint.Addr().IsUnspecified() {
		out.Error = "no UDP endpoint"
		return out
	}
	out.Direct = true
	out.Endpoint = endpoint.String()
	return out
}
