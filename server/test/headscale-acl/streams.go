// End-to-end traffic probe. Built only by run.sh --streams against private
// loopback-only tsnet sources. Node identities and keys never leave this run.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"os"
	"sync"
	"sync/atomic"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/ipn/store/mem"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
	"tailscale.com/types/logger"
)

const (
	control = "127.0.0.1:19632"
	tcp     = ":47989"
	udp     = ":47998"
)

func fail(stage string) {
	fmt.Println("FAIL", stage)
	os.Exit(1)
}

func onlyControl(ctx context.Context, network, address string) (net.Conn, error) {
	if (network != "tcp" && network != "tcp4") || address != control {
		return nil, errors.New("off-lab dial rejected")
	}
	return (&net.Dialer{}).DialContext(ctx, "tcp4", control)
}

type machine struct {
	*tsnet.Server
	api *local.Client
	ip  netip.Addr
}

func start(ctx context.Context, name, auth string) machine {
	s := &tsnet.Server{Dir: os.TempDir() + "/" + name, Store: new(mem.Store), Hostname: name, Ephemeral: true, ControlURL: "http://" + control, AuthKey: auth,
		SystemDial: onlyControl, Logf: logger.Discard, UserLogf: logger.Discard}
	if _, err := s.Up(ctx); err != nil {
		fail("start")
	}
	api, err := s.LocalClient()
	self, _ := s.TailscaleIPs()
	if err != nil || !netip.MustParsePrefix("100.64.0.0/10").Contains(self) {
		fail("identity")
	}
	return machine{s, api, self}
}

func hasPeer(ctx context.Context, m machine) bool {
	st, err := m.api.Status(ctx)
	if err != nil || st.BackendState != "Running" || len(st.Peer) > 1 {
		fail("state")
	}
	for _, p := range st.Peer {
		return p.InNetworkMap
	}
	return false
}

func waitMaps(ctx context.Context, a, b machine, active bool) {
	deadline := time.Now().Add(6 * time.Second)
	for time.Now().Before(deadline) {
		if hasPeer(ctx, a) == active && hasPeer(ctx, b) == active {
			return
		}
		time.Sleep(25 * time.Millisecond)
	}
	fail("peer-map")
}

func direct(ctx context.Context, m machine, to netip.Addr) {
	for i := 0; i < 8; i++ {
		timeout, cancel := context.WithTimeout(ctx, 900*time.Millisecond)
		pong, err := m.api.Ping(timeout, to, tailcfg.PingDisco)
		cancel()
		if err == nil && pong != nil && pong.Err == "" && !pong.IsLocalIP && pong.NodeIP == to.String() && pong.DERPRegionID == 0 && pong.PeerRelay == "" {
			ep, err := netip.ParseAddrPort(pong.Endpoint)
			if err == nil && ep.Addr().IsLoopback() {
				return
			}
		}
		time.Sleep(70 * time.Millisecond)
	}
	fail("discovery")
}

// Counters are indexed by a one-byte marker chosen at send time. A late
// response to an earlier phase never counts as success in a later phase.
type counts struct{ sent, received, echo [256]atomic.Int64 }

var tcpCount, udpCount counts

// Close the accepted socket as well as the listeners. Revoking peer discovery
// alone leaves a TCP receive queue that can resume after reauthorization.
type receiver struct {
	sync.Mutex
	listener net.Listener
	packet   net.PacketConn
	clients  map[net.Conn]bool
}

func (r *receiver) stop() {
	r.Lock()
	defer r.Unlock()
	r.packet.Close()
	r.listener.Close()
	for c := range r.clients {
		c.Close()
	}
	r.clients = nil
}

func serve(m machine) *receiver {
	listener, err := m.Listen("tcp", m.ip.String()+tcp)
	if err != nil {
		fail("listen-tcp")
	}
	packet, err := m.ListenPacket("udp", m.ip.String()+udp)
	if err != nil {
		fail("listen-udp")
	}
	r := &receiver{listener: listener, packet: packet, clients: make(map[net.Conn]bool)}
	go func() {
		for {
			c, err := listener.Accept()
			if err != nil {
				return
			}
			r.Lock()
			if r.clients == nil {
				r.Unlock()
				c.Close()
				return
			}
			r.clients[c] = true
			r.Unlock()
			go func() {
				defer func() {
					c.Close()
					r.Lock()
					delete(r.clients, c)
					r.Unlock()
				}()
				var b [1]byte
				for {
					if _, err := io.ReadFull(c, b[:]); err != nil {
						return
					}
					tcpCount.received[b[0]].Add(1)
					if _, err := c.Write(b[:]); err != nil {
						return
					}
				}
			}()
		}
	}()
	go func() {
		var b [1]byte
		for {
			n, peer, err := packet.ReadFrom(b[:])
			if err != nil {
				return
			}
			if n == 1 {
				udpCount.received[b[0]].Add(1)
				packet.WriteTo(b[:], peer)
			}
		}
	}()
	return r
}

type flow struct {
	conn   net.Conn
	marker atomic.Uint32
}

func transmit(c net.Conn, stats *counts, id byte) *flow {
	f := &flow{conn: c}
	f.marker.Store(uint32(id))
	go func() {
		b := make([]byte, 1)
		for {
			if _, err := io.ReadFull(c, b); err != nil {
				return
			}
			stats.echo[b[0]].Add(1)
		}
	}()
	go func() {
		for {
			k := byte(f.marker.Load())
			if _, err := c.Write([]byte{k}); err != nil {
				return
			}
			stats.sent[k].Add(1)
			time.Sleep(25 * time.Millisecond)
		}
	}()
	return f
}

func establish(ctx context.Context, h, c machine, id byte) (*flow, *flow) {
	waitMaps(ctx, h, c, true)
	direct(ctx, h, c.ip)
	direct(ctx, c, h.ip)
	ttl, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	t, err := c.Dial(ttl, "tcp", h.ip.String()+tcp)
	if err != nil {
		fail("authorized-tcp")
	}
	u, err := c.Dial(ttl, "udp", h.ip.String()+udp)
	if err != nil {
		fail("authorized-udp")
	}
	ft, fu := transmit(t, &tcpCount, id), transmit(u, &udpCount, id)
	for tcpCount.echo[id].Load() < 8 || udpCount.echo[id].Load() < 8 {
		if ttl.Err() != nil {
			fail("authorized-echo")
		}
		time.Sleep(25 * time.Millisecond)
	}
	fmt.Println("LIVE", tcpCount.echo[id].Load(), udpCount.echo[id].Load())
	return ft, fu
}

func verifyRevoked(ctx context.Context, h, c machine, t, u *flow, id byte) {
	// The control API has returned, but endpoints need time to process their
	// final map. Count bytes during that gap separately from the blocked phase.
	changing, old, fresh := id+1, id+2, id+3
	start := time.Now()
	t.marker.Store(uint32(changing))
	u.marker.Store(uint32(changing))
	waitMaps(ctx, h, c, false)
	elapsed := time.Since(start).Milliseconds()
	t.marker.Store(uint32(old))
	u.marker.Store(uint32(old))
	timeout, cancel := context.WithTimeout(ctx, 900*time.Millisecond)
	defer cancel()
	unew, err := c.Dial(timeout, "udp", h.ip.String()+udp)
	if err == nil {
		if unew.LocalAddr().String() == u.conn.LocalAddr().String() {
			fail("udp-port")
		}
		defer unew.Close()
		transmit(unew, &udpCount, fresh)
	}
	if tnew, err := c.Dial(timeout, "tcp", h.ip.String()+tcp); err == nil {
		tnew.Close()
		fail("new-tcp-accepted")
	}
	<-timeout.Done()
	// An old socket may fail immediately or buffer writes for retransmission.
	// Only real receiver-side bytes prove that data crossed the revoked link.
	if tcpCount.received[old].Load() != 0 || udpCount.received[old].Load() != 0 || udpCount.received[fresh].Load() != 0 {
		fail("revoked-delivery")
	}
	t.conn.Close()
	u.conn.Close()
	fmt.Println("BLOCKED", elapsed, tcpCount.received[changing].Load(), udpCount.received[changing].Load(),
		tcpCount.sent[old].Load(), udpCount.sent[old].Load(), udpCount.sent[fresh].Load())
}

func main() {
	log.SetOutput(io.Discard)
	ctx, cancel := context.WithTimeout(context.Background(), 95*time.Second)
	defer cancel()
	time.AfterFunc(96*time.Second, func() { fail("timeout") })
	input := bufio.NewScanner(os.Stdin)
	var credentials [2]string
	if !input.Scan() || json.Unmarshal(input.Bytes(), &credentials) != nil {
		fail("input")
	}
	h := start(ctx, "test-host", credentials[0])
	defer h.Close()
	c := start(ctx, "test-controller", credentials[1])
	defer c.Close()
	if h.ip == c.ip {
		fail("duplicate-address")
	}
	guarded := len(os.Args) == 2 && os.Args[1] == "--streams"
	var r *receiver
	if !guarded {
		r = serve(h)
	}
	waitMaps(ctx, h, c, false)
	fmt.Println("READY")
	// SSE teardown is independent of the dial/traffic measurement loop.
	var receiverMu sync.Mutex
	commands := make(chan string, 8)
	go func() {
		defer close(commands)
		for input.Scan() {
			if input.Text() == "retire" {
				receiverMu.Lock()
				if !guarded || r == nil {
					fail("retirement")
				}
				r.stop()
				r = nil
				receiverMu.Unlock()
				fmt.Println("CLOSED")
				continue
			}
			commands <- input.Text()
		}
	}()
	var ft, fu *flow
	var id byte = 1
	for command := range commands {
		switch command {
		case "start":
			if guarded {
				receiverMu.Lock()
				if r != nil {
					fail("overlap")
				}
				r = serve(h)
				receiverMu.Unlock()
			}
			ft, fu = establish(ctx, h, c, id)
		case "revoke":
			if ft == nil || fu == nil {
				fail("sequence")
			}
			verifyRevoked(ctx, h, c, ft, fu, id)
			ft, fu = nil, nil
			id += 4
		case "finish":
			var lateTCP, lateUDP int64
			for base := byte(1); base < id; base += 4 {
				lateTCP += tcpCount.received[base+2].Load()
				lateUDP += udpCount.received[base+2].Load() + udpCount.received[base+3].Load()
			}
			fmt.Println("DELAYED", lateTCP, lateUDP)
		case "idle":
			if hasPeer(ctx, h) || hasPeer(ctx, c) {
				fail("unexpected-peer")
			}
			fmt.Println("IDLE")
		default:
			fail("unknown")
		}
	}
}
