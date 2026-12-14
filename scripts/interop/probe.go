// One-shot Desk interoperability check. Only a dedicated, mutually approved
// stream build can expose the fixed loopback game streaming ports.
package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"math"
	"net"
	"net/netip"
	"net/url"
	"os"
	"os/signal"
	"runtime"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/ipn/store/mem"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
)

var mesh = netip.MustParsePrefix("100.64.0.0/10")
var bootstrapRole string

const fileSize = 8 << 20
const packets = 20
const batches = 600

// Fixed test profiles. Do not accept arbitrary packet rates or durations over the network.
var sampleProfile = "baseline"
var perBatch = 15

const loadRequest = "DESK-UDP-SAMPLE"
const tcpPort = ":47900"
const udpPort = ":47998"
const hello = "DESK-PROBE-01"

type result struct {
	Side                                       string
	Direct                                     bool
	BytesEachWay                               int
	SentSHA256, ReceivedSHA256                 string
	ReceiveMbps                                float64
	UDPReplies                                 int
	UDPMeanMS, UDPJitterMS                     float64
	SamplePackets, CompleteBatches             int
	PacketsPerBatch                            int
	SampleSpanMS, BatchGapP95MS, BatchGapMaxMS float64
}

func rounded(f float64) float64 { return math.Round(f*100) / 100 }
func payload(seed byte) ([]byte, string) {
	data := make([]byte, fileSize)
	for i := range data {
		data[i] = byte(i*31 + i/4096 + int(seed))
	}
	return data, fmt.Sprintf("%x", sha256.Sum256(data))
}
func confirmed(ctx context.Context, lc *local.Client, addr netip.Addr, name string) bool {
	return confirmEndpoint(ctx, lc, addr, name, netip.Addr{}, 12)
}
func confirmEndpoint(ctx context.Context, lc *local.Client, addr netip.Addr, name string, expected netip.Addr, attempts int) bool {
	known := false
	start := time.Now()
	for attempt := 0; attempt < attempts && ctx.Err() == nil; attempt++ {
		probe, cancel := context.WithTimeout(ctx, 2*time.Second)
		who, err := lc.WhoIs(probe, addr.String())
		if err == nil && who.Node != nil && who.Node.Hostinfo.Valid() && who.Node.Hostinfo.Hostname() == name {
			known = true
			pong, e := lc.Ping(probe, addr, tailcfg.PingDisco)
			if e == nil && pong != nil {
				if pong.PeerRelay != "" || pong.DERPRegionID != 0 || pong.DERPRegionCode != "" {
					cancel()
					return false
				}
				ep, e := netip.ParseAddrPort(pong.Endpoint)
				if e == nil && ep.Port() > 0 && !ep.Addr().IsUnspecified() && pong.Err == "" && !pong.IsLocalIP && pong.NodeIP == addr.String() {
					if expected.IsValid() && ep.Addr().Unmap() != expected {
						cancel()
						return false
					}
					if attempts > 1 {
						fmt.Printf("Direct path verified, private endpoint=%t, attempts=%d, %.2fs\n", ep.Addr().Unmap().IsPrivate(), attempt+1, time.Since(start).Seconds())
					}
					cancel()
					return true
				}
			}
		}
		cancel()
		select {
		case <-ctx.Done():
			return false
		case <-time.After(400 * time.Millisecond):
		}
	}
	fmt.Println("Expected peer visible:", known)
	return false
}
func token(i int) []byte { return []byte(fmt.Sprintf("DESK-UDP-%02d", i)) }
func echo(pc net.PacketConn, peer netip.Addr) {
	b := make([]byte, 64)
	previous := -1
	var source string
	for {
		n, remote, err := pc.ReadFrom(b)
		if err != nil {
			return
		}
		addr, e := netip.ParseAddrPort(remote.String())
		if e != nil || addr.Addr().Unmap() != peer {
			continue
		}
		if previous >= 0 && remote.String() == source && string(b[:n]) == loadRequest {
			// A single bounded synthetic sample on the previously verified flow.
			data := make([]byte, 1200)
			copy(data, "DSK1")
			ticker := time.NewTicker(time.Second / 60)
			defer ticker.Stop()
			for i := 0; i < batches; i++ {
				<-ticker.C
				for j := 0; j < perBatch; j++ {
					binary.BigEndian.PutUint32(data[4:], uint32(i*perBatch+j))
					if _, err := pc.WriteTo(data, remote); err != nil {
						return
					}
				}
			}
			return
		}
		for i := previous + 1; i < packets; i++ {
			if bytes.Equal(b[:n], token(i)) {
				previous = i
				source = remote.String()
				_, _ = pc.WriteTo(token(i), remote)
				break
			}
		}
	}
}
func measure(ctx context.Context, node *tsnet.Server, peer netip.Addr, r *result) {
	conn, err := node.Dial(ctx, "udp", peer.String()+udpPort)
	if err != nil {
		return
	}
	defer conn.Close()
	var sum, jitter, prev float64
	b := make([]byte, 64)
	for i := 0; i < packets && ctx.Err() == nil; i++ {
		ping := token(i)
		start := time.Now()
		conn.SetDeadline(start.Add(500 * time.Millisecond))
		if _, err := conn.Write(ping); err != nil {
			continue
		}
		n, e := conn.Read(b)
		if e != nil || !bytes.Equal(b[:n], ping) {
			continue
		}
		ms := float64(time.Since(start)) / float64(time.Millisecond)
		if r.UDPReplies > 0 {
			jitter += math.Abs(ms - prev)
		}
		sum += ms
		prev = ms
		r.UDPReplies++
		time.Sleep(20 * time.Millisecond)
	}
	if r.UDPReplies > 0 {
		r.UDPMeanMS = rounded(sum / float64(r.UDPReplies))
	}
	if r.UDPReplies > 1 {
		r.UDPJitterMS = rounded(jitter / float64(r.UDPReplies-1))
	}
	if r.UDPReplies == 0 {
		return
	}
	fmt.Println("Receiving 10s synthetic UDP sample", sampleProfile)
	r.PacketsPerBatch = perBatch
	var first, last time.Time
	gaps := make([]float64, 0, batches)
	buf := make([]byte, 1500)
	seen := make([]bool, batches*perBatch)
	count := make([]int, batches)
	conn.SetDeadline(time.Now().Add(12 * time.Second))
	if _, err = conn.Write([]byte(loadRequest)); err != nil {
		return
	}
	for r.SamplePackets < len(seen) && ctx.Err() == nil {
		n, e := conn.Read(buf)
		if e != nil {
			break
		}
		if n != 1200 || string(buf[:4]) != "DSK1" {
			continue
		}
		k := int(binary.BigEndian.Uint32(buf[4:]))
		if k >= len(seen) || seen[k] {
			continue
		}
		now := time.Now()
		if first.IsZero() {
			first = now
		}
		r.SampleSpanMS = rounded(now.Sub(first).Seconds() * 1000)
		seen[k] = true
		r.SamplePackets++
		count[k/perBatch]++
		if count[k/perBatch] == perBatch {
			r.CompleteBatches++
			if !last.IsZero() {
				gaps = append(gaps, now.Sub(last).Seconds()*1000)
			}
			last = now
		}
	}
	if len(gaps) > 0 {
		sort.Float64s(gaps)
		r.BatchGapP95MS = rounded(gaps[(95*len(gaps)-1)/100])
		r.BatchGapMaxMS = rounded(gaps[len(gaps)-1])
	}
}
func readFixed(rd io.Reader, text string) bool {
	b := make([]byte, len(text))
	_, err := io.ReadFull(rd, b)
	return err == nil && string(b) == text
}
func waitForMapping(ctx context.Context, path string, self netip.Addr) (netip.Addr, error) {
	fmt.Println("Waiting for verified Windows mapping")
	for {
		select {
		case <-ctx.Done():
			return netip.Addr{}, errors.New("peer mapping timed out")
		case <-time.After(250 * time.Millisecond):
		}
		data, err := os.ReadFile(path)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		addr, e := netip.ParseAddr(string(data))
		if err != nil || e != nil || !mesh.Contains(addr) || addr == self {
			return netip.Addr{}, errors.New("invalid peer mapping")
		}
		return addr, nil
	}
}
func transfer(ctx context.Context, node *tsnet.Server, lc *local.Client, self, peer netip.Addr, peerFile string, listen bool) error {
	var c net.Conn
	var err error
	remote, side := "desk-mac", "desk-win"
	seed := byte(1)
	if runtime.GOOS == "darwin" {
		remote, side = "desk-win", "desk-mac"
		seed = 2
	}
	if listen {
		listener, e := node.Listen("tcp", self.String()+tcpPort)
		if e != nil {
			return errors.New("mesh TCP listener unavailable")
		}
		defer listener.Close()
		stop := context.AfterFunc(ctx, func() { listener.Close() })
		defer stop()
		udp, e := node.ListenPacket("udp4", self.String()+udpPort)
		if e != nil {
			return errors.New("mesh UDP listener unavailable")
		}
		defer udp.Close()
		fmt.Println("READY", self.String())
		// Both shipped agents initiate discovery for the authorized peer.
		// A passive listener alone may never receive the first UDP datagram.
		if peerFile != "" {
			peer, err = waitForMapping(ctx, peerFile, self)
			if err != nil {
				return err
			}
		}
		if !confirmed(ctx, lc, peer, remote) {
			return errors.New("controller path not ready")
		}
		c, err = listener.Accept()
		if err != nil {
			return errors.New("waiting for controller timed out")
		}
		defer c.Close()
		endpoint, e := netip.ParseAddrPort(c.RemoteAddr().String())
		if e != nil || peer != endpoint.Addr().Unmap() {
			return errors.New("unexpected source")
		}
		go echo(udp, peer)
	} else {
		if !confirmed(ctx, lc, peer, remote) {
			return errors.New("cannot confirm direct host path")
		}
		c, err = node.Dial(ctx, "tcp", peer.String()+tcpPort)
		if err != nil {
			return errors.New("direct TCP dial failed")
		}
		defer c.Close()
	}
	deadline, _ := ctx.Deadline()
	if d := time.Now().Add(90 * time.Second); d.Before(deadline) {
		deadline = d
	}
	c.SetDeadline(deadline)
	stop := context.AfterFunc(ctx, func() { c.Close() })
	defer stop()
	if _, err = c.Write([]byte(hello)); err != nil || !readFixed(c, hello) {
		return errors.New("handshake failed")
	}
	send, hash := payload(seed)
	_, expected := payload(3 - seed)
	r := result{Side: side, Direct: true, BytesEachWay: fileSize, SentSHA256: hash}
	if !listen {
		measure(ctx, node, peer, &r)
		if r.UDPReplies == 0 {
			return errors.New("no UDP replies")
		}
		if r.SamplePackets == 0 {
			return errors.New("no UDP sample received")
		}
	}
	for i := 0; i < 2; i++ {
		if (i == 0) == listen {
			if _, e := c.Write([]byte("R")); e != nil || !readFixed(c, "S") {
				return errors.New("receive header failed")
			}
			buf := make([]byte, fileSize)
			t := time.Now()
			if _, e := io.ReadFull(c, buf); e != nil {
				return errors.New("incomplete payload")
			}
			r.ReceiveMbps = rounded(fileSize * 8 / time.Since(t).Seconds() / 1e6)
			r.ReceivedSHA256 = fmt.Sprintf("%x", sha256.Sum256(buf))
			if r.ReceivedSHA256 != expected {
				return errors.New("SHA-256 mismatch")
			}
		} else {
			if !readFixed(c, "R") {
				return errors.New("no receiver")
			}
			if _, e := c.Write([]byte("S")); e != nil {
				return errors.New("send header failed")
			}
			if n, e := c.Write(send); n != fileSize || e != nil {
				return errors.New("send failed")
			}
		}
	}
	if !confirmed(ctx, lc, peer, remote) {
		return errors.New("direct route no longer confirmed")
	}
	if runtime.GOOS == "windows" {
		c.SetDeadline(time.Now().Add(10 * time.Second))
		if json.NewEncoder(c).Encode(r) != nil || !readFixed(c, "OK") {
			return errors.New("missing Mac confirmation")
		}
		if _, e := c.Write([]byte("ACK")); e != nil {
			return errors.New("acknowledgment failed")
		}
		// Give the userspace stack time to deliver its last queued segment.
		time.Sleep(time.Second)
	} else {
		var win result
		if json.NewDecoder(io.LimitReader(c, 1024)).Decode(&win) != nil || win.Side != remote || !win.Direct ||
			win.BytesEachWay != fileSize || win.SentSHA256 != expected || win.ReceivedSHA256 != hash ||
			(listen && (win.PacketsPerBatch != perBatch || win.UDPReplies < 1 || win.UDPReplies > packets || win.SamplePackets < 1 || win.SamplePackets > batches*perBatch ||
				win.CompleteBatches < 0 || win.CompleteBatches > win.SamplePackets/perBatch)) {
			return errors.New("Windows verification failed")
		}
		json.NewEncoder(os.Stdout).Encode(win)
		c.SetDeadline(time.Now().Add(10 * time.Second))
		if _, e := c.Write([]byte("OK")); e != nil || !readFixed(c, "ACK") {
			return errors.New("confirmation failed")
		}
		fmt.Println("Windows acknowledged final result")
	}
	json.NewEncoder(os.Stdout).Encode(r)
	return nil
}
func run(ctx context.Context) error {
	switch sampleProfile {
	case "hevc-4k":
		perBatch = 87 // 60 x 87 x 1,200 B x 8 = 50.112 Mbit/s
	case "stream", "baseline":
	default:
		return errors.New("invalid sample profile")
	}
	var server, peer, auth, authFile, peerFile string
	var listen bool
	if runtime.GOOS == "windows" {
		if sampleProfile == "stream" {
			if bootstrapRole != "host" || len(os.Args) != 2 || os.Args[1] != "--accept-stream" {
				return errors.New("streaming requires explicit --accept-stream")
			}
			fmt.Println("Temporary Mac-to-Windows stream accepted. Press Ctrl+C to stop.")
		} else if len(os.Args) != 1 {
			return errors.New("unexpected arguments")
		}
		listen = bootstrapRole == "host"
		var err error
		server, peer, auth, err = bootstrap()
		if err != nil {
			return errors.New("bootstrap unavailable")
		}
	} else {
		fs := flag.NewFlagSet("deskprobe", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		fs.StringVar(&server, "server", "", "")
		fs.StringVar(&peerFile, "peer-file", "", "")
		fs.StringVar(&authFile, "auth-file", "", "")
		fs.BoolVar(&listen, "listen", false, "")
		if fs.Parse(os.Args[1:]) != nil || fs.NArg() != 0 || authFile == "" {
			return errors.New("arguments required")
		}
		file, e := os.Open(authFile)
		if e != nil {
			return errors.New("missing enrollment file")
		}
		data, e := io.ReadAll(io.LimitReader(file, 4097))
		file.Close()
		if e != nil || len(data) > 4096 {
			return errors.New("invalid enrollment file")
		}
		auth = string(data)
	}
	auth = strings.TrimSpace(auth)
	addr, _ := netip.ParseAddr(peer)
	u, e := url.Parse(server)
	if e != nil || u.User != nil || u.RawQuery != "" || u.Fragment != "" || (u.Path != "" && u.Path != "/") ||
		(u.Scheme != "http" && u.Scheme != "https") || auth == "" || len(auth) > 4096 || strings.ContainsAny(auth, " \r\n\t") {
		return errors.New("invalid session configuration")
	}
	control, e := netip.ParseAddr(u.Hostname())
	if e != nil || !control.Is4() || !control.IsPrivate() || u.Port() == "" {
		return errors.New("a private LAN coordinator is required")
	}
	if (runtime.GOOS == "windows" && !mesh.Contains(addr)) || (runtime.GOOS == "darwin" && peerFile == "") ||
		(sampleProfile == "stream" && (runtime.GOOS == "darwin" && listen || runtime.GOOS != "windows" && runtime.GOOS != "darwin")) {
		return errors.New("invalid role or peer")
	}
	dir, e := os.MkdirTemp("", "desk-interop-*")
	if e != nil {
		return errors.New("temporary directory unavailable")
	}
	defer os.RemoveAll(dir)
	name := "desk-win"
	if runtime.GOOS == "darwin" {
		name = "desk-mac"
	}
	// Never print raw errors or library messages. They may contain enrollment
	// material, authorization URLs or host-specific identifiers.
	started := time.Now()
	var seen sync.Map
	diagnose := func(pattern string, args ...any) {
		msg := strings.ToLower(fmt.Sprintf(pattern, args...))
		for _, tag := range []string{"needslogin", "nostate", "registerreq", "registerre", "dial tcp", "deadline exceeded", "timeout", "no such host", "connection refused", "access is denied", "not valid in its context", "unreachable", "connectex", "certificate", "not authorized", "bindsocket", "defaultinterfaceindex", "invalid parameter", "clearing serve config", "newlocalbackend", "starting backend", "netstack.create", "no ip", "ignoring authkey", "backend:", "forbidden", "invalid key", "unexpected eof"} {
			if strings.Contains(msg, tag) {
				if _, printed := seen.LoadOrStore(tag, true); !printed {
					fmt.Printf("stage %.1fs %s\n", time.Since(started).Seconds(), tag)
				}
			}
		}
	}
	node := &tsnet.Server{Dir: dir, Store: new(mem.Store), Hostname: name, Ephemeral: true, ControlURL: server, AuthKey: auth, Logf: diagnose, UserLogf: diagnose}
	defer node.Close()
	up, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()
	if _, e = node.Up(up); e != nil {
		diagnose("%v", e)
		return errors.New("temporary network enrollment failed")
	}
	fmt.Println("Temporary network enrolled")
	self, _ := node.TailscaleIPs()
	lc, e := node.LocalClient()
	if e != nil || !mesh.Contains(self) || self == addr {
		return errors.New("mesh not ready")
	}
	if peerFile != "" && !listen {
		addr, e = waitForMapping(ctx, peerFile, self)
		if e != nil {
			return e
		}
	}
	if sampleProfile == "stream" {
		return stream(ctx, node, lc, self, addr, peerFile, auth, control)
	}
	return transfer(ctx, node, lc, self, addr, peerFile, listen)
}
func main() {
	log.SetOutput(io.Discard)
	// Only this process should reach the two private lab endpoints.
	os.Setenv("NO_PROXY", "*")
	os.Unsetenv("ALL_PROXY")
	os.Unsetenv("all_proxy")
	limit := 2 * time.Minute
	if runtime.GOOS == "darwin" {
		limit = 15 * time.Minute
	}
	if sampleProfile == "stream" {
		limit = 12 * time.Minute
	}
	time.AfterFunc(limit, func() { os.Exit(2) })
	sig, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	ctx, cancel := context.WithTimeout(sig, limit-5*time.Second)
	defer cancel()
	if err := run(ctx); err != nil {
		fmt.Fprintln(os.Stderr, "FAIL", err)
		os.Exit(1)
	}
}
