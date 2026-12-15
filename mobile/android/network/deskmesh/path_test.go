package deskmesh

import (
	"errors"
	"net/netip"
	"testing"

	"tailscale.com/ipn/ipnstate"
)

func TestClassify(t *testing.T) {
	target := netip.MustParseAddr("100.64.0.5")
	pong := func(edit func(*ipnstate.PingResult)) *ipnstate.PingResult {
		r := &ipnstate.PingResult{IP: "100.64.0.5", NodeIP: "100.64.0.5", Endpoint: "203.0.113.9:41641", LatencySeconds: 0.007}
		if edit != nil {
			edit(r)
		}
		return r
	}
	cases := []struct {
		name     string
		result   *ipnstate.PingResult
		err      error
		direct   bool
		relay    string
		latency  int64
		endpoint string
	}{
		{name: "direct IPv4", result: pong(nil), direct: true, latency: 7, endpoint: "203.0.113.9:41641"},
		{name: "direct LAN IPv6", result: pong(func(r *ipnstate.PingResult) { r.Endpoint = "[2001:db8::1]:4189"; r.LatencySeconds = 1.2014 }),
			direct: true, latency: 1201, endpoint: "[2001:db8::1]:4189"},
		{name: "DERP", result: pong(func(r *ipnstate.PingResult) { r.Endpoint = ""; r.DERPRegionID = 900; r.DERPRegionCode = "sha" }),
			relay: "DERP(sha)", latency: 7},
		{name: "peer relay", result: pong(func(r *ipnstate.PingResult) { r.PeerRelay = "203.0.113.1:7777:vni:3" }),
			relay: "peer-relay(203.0.113.1:7777:vni:3)", latency: 7},
		{name: "other node", result: pong(func(r *ipnstate.PingResult) { r.NodeIP = "100.64.0.4" }), latency: 7},
		{name: "unspecified endpoint", result: pong(func(r *ipnstate.PingResult) { r.Endpoint = "0.0.0.0:1" }), latency: 7},
		{name: "zero port", result: pong(func(r *ipnstate.PingResult) { r.Endpoint = "203.0.113.9:0" }), latency: 7},
		{name: "no endpoint", result: pong(func(r *ipnstate.PingResult) { r.Endpoint = "" }), latency: 7},
		{name: "own address", result: pong(func(r *ipnstate.PingResult) { r.IsLocalIP = true }), latency: 7},
		{name: "ping error", result: pong(func(r *ipnstate.PingResult) { r.Err = "timeout"; r.LatencySeconds = 0 }), latency: -1},
		{name: "local API error", err: errors.New("context deadline exceeded"), latency: -1},
		{name: "nil result", latency: -1},
		{name: "absurd latency", result: pong(func(r *ipnstate.PingResult) { r.LatencySeconds = 120 }), direct: true, latency: -1,
			endpoint: "203.0.113.9:41641"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := classify(target, c.result, c.err)
			if got.Direct != c.direct || got.Relay != c.relay || got.LatencyMillis != c.latency || got.Endpoint != c.endpoint {
				t.Fatalf("classify = %+v", got)
			}
			if !got.Direct && got.Error == "" {
				t.Fatalf("a non-direct result needs a reason: %+v", got)
			}
		})
	}
}
