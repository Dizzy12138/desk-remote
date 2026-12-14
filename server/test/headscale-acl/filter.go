// Two disposable Noise clients. No TUN, DNS setup, DERP, LAN discovery or
// system route. Probe only the filters Headscale sends on these live streams.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net/netip"
	"os"
	"time"

	"go4.org/netipx"
	"tailscale.com/control/tsp"
	"tailscale.com/tailcfg"
	"tailscale.com/types/ipproto"
	"tailscale.com/types/key"
	"tailscale.com/types/logger"
	"tailscale.com/wgengine/filter"
)

type node struct {
	address netip.Addr
	peers   map[tailcfg.NodeID]bool
	rules   map[string][]tailcfg.FilterRule
	inbound *filter.Filter
}

// Map streams carry incremental changes. Missing filters preserve the last
// values, an explicit empty list or named deletion removes them.
func (n *node) update(r *tailcfg.MapResponse) {
	if r.Node != nil {
		for _, addr := range r.Node.Addresses {
			if addr.Addr().Is4() {
				n.address = addr.Addr()
			}
		}
	}
	if n.peers == nil || len(r.Peers) > 0 {
		n.peers = make(map[tailcfg.NodeID]bool)
	}
	for _, p := range r.Peers {
		n.peers[p.ID] = true
	}
	for _, p := range r.PeersChanged {
		n.peers[p.ID] = true
	}
	for _, id := range r.PeersRemoved {
		delete(n.peers, id)
	}
	if n.rules == nil {
		n.rules = make(map[string][]tailcfg.FilterRule)
	}
	if r.PacketFilter != nil {
		n.rules["base"] = r.PacketFilter
	}
	if v, ok := r.PacketFilters["*"]; ok && v == nil {
		clear(n.rules)
	}
	for k, v := range r.PacketFilters {
		if k != "*" {
			n.rules[k] = v
		}
	}
	var rules []tailcfg.FilterRule
	for _, v := range n.rules {
		rules = append(rules, v...)
	}
	matches, err := filter.MatchesFromFilterRules(rules)
	if err != nil {
		fail("filter")
	}
	if !n.address.IsValid() {
		return
	}
	var ips netipx.IPSetBuilder
	ips.Add(n.address)
	local, _ := ips.IPSet()
	n.inbound = filter.New(matches, nil, local, nil, n.inbound, logger.Discard)
}

func fail(stage string) {
	fmt.Fprintln(os.Stderr, "probe failed:", stage)
	os.Exit(1)
}

type update struct {
	idx      int
	response *tailcfg.MapResponse
}

func poll(ctx context.Context, idx int, auth string, updates chan<- update) {
	client, err := tsp.NewClient(tsp.ClientOpts{ServerURL: "http://127.0.0.1:19632", MachineKey: key.NewMachine()})
	if err != nil {
		fail("client")
	}
	defer client.Close()
	k := key.NewNode()
	hi := &tailcfg.Hostinfo{Hostname: fmt.Sprintf("disposable-%d", idx), OS: "darwin", IPNVersion: "1.106.4"}
	reg, err := client.Register(ctx, tsp.RegisterOpts{NodeKey: k, Hostinfo: hi, AuthKey: auth})
	if err != nil || !reg.MachineAuthorized {
		fail("registration")
	}
	stream, err := client.Map(ctx, tsp.MapOpts{NodeKey: k, Stream: true, Hostinfo: hi})
	if err != nil {
		fail("stream")
	}
	defer stream.Close()
	for {
		r, err := stream.Next()
		if err != nil {
			fail("map")
		}
		updates <- update{idx, r}
	}
}

func main() {
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	input := bufio.NewScanner(os.Stdin)
	var creds [2]string
	if !input.Scan() || json.Unmarshal(input.Bytes(), &creds) != nil {
		fail("input")
	}
	updates := make(chan update)
	for idx, auth := range creds {
		go poll(ctx, idx, auth, updates)
	}
	var nodes [2]node
	for u := range updates {
		nodes[u.idx].update(u.response)
		if nodes[0].inbound == nil || nodes[1].inbound == nil {
			continue
		}
		for idx := range nodes {
			host, src := nodes[idx], nodes[1-idx]
			allowed := 0
			for _, port := range []uint16{47984, 47989, 48010, 47900} {
				if host.inbound.CheckTCP(src.address, host.address, port) == filter.Accept {
					allowed++
				}
			}
			for _, port := range []uint16{47998, 47999, 48000, 48002, 48010} {
				if host.inbound.Check(src.address, host.address, port, ipproto.UDP) == filter.Accept {
					allowed++
				}
			}
			if host.inbound.CheckTCP(src.address, host.address, 47990) == filter.Accept {
				fail("admin port")
			}
			fmt.Printf("%d %d %d\n", idx, len(host.peers), allowed)
		}
	}
}
