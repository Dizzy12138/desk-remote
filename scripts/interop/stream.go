package main

// Optional short-lived Mac controller / Windows host lab. Neither peer
// accepts a destination, protocol or port from a request.
import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/netip"
	"os"
	"runtime"
	"sync"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/tsnet"
)

const loopback = "127.0.0.1"

// Hooked only by the disposable streaming build. The other test profiles
// neither modify the UDP reader nor enable socket timestamping.
var startWire = func(netip.Addr) {}
var takeWire = func() [9]uint32 { return [9]uint32{} }
var wireProfile = func(int) int { return 0 }

// Both local applications use Sunshine's +1000 offset. These are the only
// mappings, kept separate from the unchanged ACL on each mesh node.
type streamPort struct{ mesh, local string }

var streamTCP = []streamPort{{":47984", ":48984"}, {":47989", ":48989"}, {":48010", ":49010"}}
var streamUDP = []streamPort{{":47998", ":48998"}, {":47999", ":48999"}, {":48000", ":49000"}, {":48002", ":49002"}, {":48010", ":49010"}}

// Sunshine v2026.914.233613 src/stream.cpp, video_packet_enc_prefix_t
// and video_packet_raw_t; Moonlight common-c src/Video.h. Read only the
// fixed header marker and frame number. Never inspect or retain the payload.
// A frame here means at least one shard observed, not a decoded frame.
func videoFrame(b []byte) (uint32, bool) {
	if len(b) >= 64 && binary.BigEndian.Uint32(b[8:12]) == 'V' {
		return binary.LittleEndian.Uint32(b[12:16]), true
	}
	if len(b) >= 32 && b[0] == 0x90 {
		return binary.LittleEndian.Uint32(b[20:24]), true
	}
	return 0, false
}

type videoSample struct {
	Profile    int       `json:"socketProfile"`
	Side       string    `json:"side"`
	IntervalMs int64     `json:"intervalMs"`
	ElapsedMs  int64     `json:"elapsedMs"`
	Packets    int       `json:"packets"`
	Frames     int       `json:"frames"`
	Unknown    int       `json:"unknown"`
	FPS        float64   `json:"fps"`
	MaxGapMs   float64   `json:"maxGapMs"`
	Wire       [9]uint32 `json:"wire"`
}

type videoStats struct {
	mu           sync.Mutex
	start, since time.Time
	sample       videoSample
	lossTest     bool
	firstVideo   time.Time
}

// Disposable Mac test receiver only. Never drop control/audio or modify system networking.
// The window is shared across restarts so a replacement player sees a clean link.
func (v *videoStats) dropForTest(packet []byte, now time.Time) bool {
	id, known := videoFrame(packet)
	if !known || !v.lossTest {
		return false
	}
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.firstVideo.IsZero() {
		v.firstVideo = now
		fmt.Println("ADAPT TEST: dropping alternate incoming video frames from seconds 4 to 21.")
	}
	elapsed := now.Sub(v.firstVideo)
	return elapsed >= 4*time.Second && elapsed < 21*time.Second && id%2 == 1
}

// Each connected video socket has a single reader and its own frame sequence.
// Retain the last 4096 distinct IDs across sample boundaries to deduplicate
// both FEC shards and late packets with bounded storage.
type videoFlow struct {
	seen [4096]uint64
	last time.Time
}

func (v *videoStats) observe(flow *videoFlow, packet []byte, now time.Time) {
	id, ok := videoFrame(packet)
	v.mu.Lock()
	defer v.mu.Unlock()
	v.sample.Packets++
	if !ok {
		v.sample.Unknown++
		return
	}
	slot := &flow.seen[id%uint32(len(flow.seen))]
	if *slot == uint64(id)+1 {
		return
	}
	*slot = uint64(id) + 1
	v.sample.Frames++
	if !flow.last.IsZero() {
		gap := rounded(now.Sub(flow.last).Seconds() * 1000)
		v.sample.MaxGapMs = max(v.sample.MaxGapMs, gap)
	}
	flow.last = now
}

func (v *videoStats) take(now time.Time) videoSample {
	v.mu.Lock()
	defer v.mu.Unlock()
	s := v.sample
	d := now.Sub(v.since)
	s.IntervalMs, s.ElapsedMs = d.Milliseconds(), now.Sub(v.start).Milliseconds()
	if d > 0 {
		s.FPS = rounded(float64(s.Frames) / d.Seconds())
	}
	v.since, v.sample = now, videoSample{Side: s.Side}
	return s
}

func (s videoSample) print() {
	b, _ := json.Marshal(s)
	fmt.Printf("VIDEO %s\n", b)
}

// One 64-byte numeric record per existing heartbeat, Windows to Mac only.
// A zero record means no window closed since the last heartbeat. No strings,
// addresses, frame IDs or video bytes travel on the control connection.
type videoRecord [16]uint32

func sendVideoSample(w io.Writer, pending <-chan videoSample) error {
	var record videoRecord
	select {
	case s := <-pending:
		record = videoRecord{uint32(s.IntervalMs), uint32(s.ElapsedMs), uint32(s.Packets),
			uint32(s.Frames), uint32(s.Unknown), uint32(math.Round(s.FPS * 100)), uint32(math.Round(s.MaxGapMs * 100))}
		copy(record[7:], s.Wire[:])
	default:
	}
	return binary.Write(w, binary.BigEndian, record)
}

func receiveVideoSample(r io.Reader) (videoSample, error) {
	var record videoRecord
	if err := binary.Read(r, binary.BigEndian, &record); err != nil {
		return videoSample{}, err
	}
	if record == (videoRecord{}) {
		return videoSample{}, nil
	}
	s := videoSample{Side: "win_tx", IntervalMs: int64(record[0]), ElapsedMs: int64(record[1]),
		Packets: int(record[2]), Frames: int(record[3]), Unknown: int(record[4]),
		FPS: float64(record[5]) / 100, MaxGapMs: float64(record[6]) / 100}
	copy(s.Wire[:], record[7:])
	if s.Wire[2] > s.Wire[0] || s.Wire[3] > s.Wire[0] || s.Wire[5] > s.Wire[3] {
		return videoSample{}, errors.New("invalid wire counters")
	}
	if s.IntervalMs == 0 || s.IntervalMs > s.ElapsedMs || s.Frames+s.Unknown > s.Packets ||
		s.MaxGapMs > float64(s.ElapsedMs)+1 || (s.Frames == 0 && (s.FPS != 0 || s.MaxGapMs != 0)) {
		return videoSample{}, errors.New("invalid stream sample")
	}
	return s, nil
}

func (v *videoStats) report(ctx context.Context, pending chan<- videoSample) {
	tick := time.NewTicker(5 * time.Second)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
			s := v.take(time.Now())
			s.Wire = takeWire()
			s.Profile = wireProfile(s.Frames)
			select {
			case pending <- s:
			default:
			}
			s.print()
		}
	}
}

func writePairFile(proof []byte) (func(), error) {
	const path = "pair-once.txt"
	derive := hmac.New(sha256.New, proof)
	derive.Write([]byte("desk-stream-1/moonlight-pin"))
	pin := 1000 + binary.BigEndian.Uint32(derive.Sum(nil))%9000
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return nil, errors.New("private PIN file unavailable or already present")
	}
	original, statErr := file.Stat()
	_, writeErr := fmt.Fprintf(file, "%04d", pin)
	closeErr := file.Close()
	cleanup := func() {
		if st, e := os.Lstat(path); e == nil && original != nil && os.SameFile(st, original) {
			os.Remove(path)
		}
	}
	if statErr != nil || writeErr != nil || closeErr != nil {
		cleanup()
		return nil, errors.New("PIN file write failed")
	}
	return cleanup, nil
}

func fromIP(remote net.Addr, expected netip.Addr) bool {
	src, err := netip.ParseAddrPort(remote.String())
	return err == nil && src.Addr().Unmap() == expected && src.Port() > 0
}

// Port 47900 is the lab's private control connection only. Each side must
// validate the direct path and the one-use Windows enrollment before binding
// any streaming sockets. No Sunshine bytes are carried on this connection.
func streamControl(ctx context.Context, node *tsnet.Server, lc *local.Client, self, peer, expected netip.Addr, secret []byte) (net.Conn, error) {
	host := runtime.GOOS == "windows"
	macIP, winIP, name := self, peer, "desk-win"
	var listener net.Listener
	if host {
		macIP, winIP, name = peer, self, "desk-mac"
		var err error
		listener, err = node.Listen("tcp", self.String()+tcpPort)
		if err != nil {
			return nil, errors.New("stream control listener unavailable")
		}
		defer listener.Close()
		stop := context.AfterFunc(ctx, func() { listener.Close() })
		defer stop()
	}
	if !confirmEndpoint(ctx, lc, peer, name, expected, 12) {
		return nil, errors.New("expected direct LAN endpoint not verified")
	}
	var c net.Conn
	var err error
	if host {
		c, err = listener.Accept()
	} else {
		c, err = node.Dial(ctx, "tcp", peer.String()+tcpPort)
	}
	if err != nil {
		return nil, errors.New("stream control unavailable")
	}
	sign := func(windows bool) []byte {
		h := hmac.New(sha256.New, secret)
		fmt.Fprintf(h, "desk-stream-1 %s %s %t", macIP, winIP, windows)
		return h.Sum(nil)
	}
	c.SetDeadline(time.Now().Add(12 * time.Second))
	var received [sha256.Size]byte
	n, writeErr := c.Write(sign(host))
	_, readErr := io.ReadFull(c, received[:])
	if !fromIP(c.RemoteAddr(), peer) || writeErr != nil || n != len(received) ||
		readErr != nil || !hmac.Equal(received[:], sign(!host)) {
		c.Close()
		return nil, errors.New("wrong stream participant or test session")
	}
	return c, nil
}

// Listen only on the Mac's loopback or on this Windows node's private
// userspace address. Dial only the pinned Windows peer or its local Sunshine.
type streamSide struct {
	node                 *tsnet.Server
	bind, source, target netip.Addr
	host                 bool
}

func (s streamSide) dial(ctx context.Context, proto, port string) (net.Conn, error) {
	dest := s.target.String() + port
	dialCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	if s.host {
		return (&net.Dialer{}).DialContext(dialCtx, proto+"4", dest)
	}
	return s.node.Dial(dialCtx, proto, dest)
}

func (s streamSide) tcp(ctx context.Context, listener net.Listener, port string) {
	for {
		client, err := listener.Accept()
		if err != nil {
			return
		}
		if !fromIP(client.RemoteAddr(), s.source) {
			client.Close()
			continue
		}
		go func() {
			defer client.Close()
			other, err := s.dial(ctx, "tcp", port)
			if err != nil {
				return
			}
			defer other.Close()
			stop := context.AfterFunc(ctx, func() { client.Close(); other.Close() })
			defer stop()
			go func() {
				io.Copy(other, client)
				if half, ok := other.(interface{ CloseWrite() error }); ok {
					half.CloseWrite()
				} else {
					other.Close()
				}
			}()
			io.Copy(client, other)
		}()
	}
}

// One live Moonlight flow per UDP port. Preserve datagram boundaries and
// return traffic only to the local socket (or verified mesh peer) that sent it.
func (s streamSide) udp(ctx context.Context, pc net.PacketConn, port string, video *videoStats) {
	var remote net.Conn
	var active string
	defer func() {
		if remote != nil {
			remote.Close()
		}
	}()
	reply := func(conn net.Conn, dst net.Addr) {
		defer conn.Close()
		buf := make([]byte, 65535)
		var flow videoFlow
		for {
			n, err := conn.Read(buf)
			if err != nil {
				return
			}
			if video != nil {
				now := time.Now()
				if video.lossTest && video.dropForTest(buf[:n], now) {
					continue
				}
				video.observe(&flow, buf[:n], now)
			}
			if _, err = pc.WriteTo(buf[:n], dst); err != nil {
				return
			}
		}
	}
	buf := make([]byte, 65535)
	for ctx.Err() == nil {
		n, src, err := pc.ReadFrom(buf)
		if err != nil {
			return
		}
		if !fromIP(src, s.source) {
			continue
		}
		if remote == nil || active != src.String() {
			if remote != nil {
				remote.Close()
			}
			remote, err = s.dial(ctx, "udp", port)
			if err != nil {
				remote = nil
				continue
			}
			active = src.String()
			go reply(remote, src)
		}
		if _, err = remote.Write(buf[:n]); err != nil {
			remote.Close()
			remote = nil
		}
	}
}

func stream(parent context.Context, node *tsnet.Server, lc *local.Client, self, peer netip.Addr, peerFile, auth string, expected netip.Addr) error {
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	localIP := netip.MustParseAddr(loopback)
	side := streamSide{node: node, bind: localIP, source: localIP, target: peer}
	name := "desk-win"
	hash := sha256.Sum256([]byte(auth))
	proof := hash[:]
	if runtime.GOOS == "windows" {
		side = streamSide{node: node, bind: self, source: peer, target: localIP, host: true}
		name = "desk-mac"
	} else {
		var cfg struct{ LAN, Proof string }
		raw, err := os.ReadFile(peerFile + ".stream")
		if err != nil || json.Unmarshal(raw, &cfg) != nil {
			return errors.New("missing stream confirmation")
		}
		proof, err = hex.DecodeString(cfg.Proof)
		expected, _ = netip.ParseAddr(cfg.LAN)
		if err != nil || len(proof) != sha256.Size || !expected.Is4() || !expected.IsPrivate() {
			return errors.New("invalid stream confirmation")
		}
	}
	dialCtx, stopDial := context.WithTimeout(ctx, 45*time.Second)
	c, err := streamControl(dialCtx, node, lc, self, peer, expected, proof)
	stopDial()
	if err != nil {
		return err
	}
	defer c.Close()
	stop := context.AfterFunc(ctx, func() { c.Close() })
	defer stop()
	start := []func(){}
	ports := func(p streamPort) (string, string) {
		if side.host {
			return side.bind.String() + p.mesh, p.local
		}
		return side.bind.String() + p.local, p.mesh
	}
	for _, mapping := range streamTCP {
		var ln net.Listener
		addr, port := ports(mapping)
		if side.host {
			ln, err = node.Listen("tcp", addr)
		} else {
			ln, err = net.Listen("tcp4", addr)
		}
		if err != nil {
			return fmt.Errorf("stream TCP %s unavailable", addr)
		}
		defer ln.Close()
		start = append(start, func() { go side.tcp(ctx, ln, port) })
	}
	var stats videoStats
	stats.sample.Side = "mac_rx"
	stats.lossTest = !side.host && runtime.GOOS == "darwin" && os.Getenv("DESK_LAB_ADAPT") == "1"
	if side.host {
		stats.sample.Side = "win_tx"
	}
	for _, mapping := range streamUDP {
		var pc net.PacketConn
		addr, port := ports(mapping)
		if side.host {
			pc, err = node.ListenPacket("udp4", addr)
		} else {
			pc, err = net.ListenPacket("udp4", addr)
		}
		if err != nil {
			return fmt.Errorf("stream UDP %s unavailable", addr)
		}
		defer pc.Close()
		var video *videoStats
		if mapping.mesh == udpPort {
			video = &stats
		}
		start = append(start, func() { go side.udp(ctx, pc, port, video) })
	}
	if _, err = c.Write([]byte("READY")); err != nil || !readFixed(c, "READY") {
		return errors.New("peer stream ports not ready")
	}
	cleanup, err := writePairFile(proof)
	if err != nil {
		return err
	}
	defer cleanup()
	if _, err = c.Write([]byte("PIN")); err != nil || !readFixed(c, "PIN") {
		return errors.New("peer PIN file not ready")
	}
	startWire(expected)
	stats.start = time.Now()
	stats.since = stats.start
	var pending chan videoSample
	if side.host {
		pending = make(chan videoSample, 1)
	}
	go stats.report(ctx, pending)
	for _, run := range start {
		run()
	}
	fmt.Println("STREAM READY: direct peer confirmed; fixed Sunshine ports only, no management port.")
	tick := time.NewTicker(2 * time.Second)
	defer tick.Stop()
	for round := 1; ; round++ {
		select {
		case <-ctx.Done():
			return nil
		case <-tick.C:
			c.SetDeadline(time.Now().Add(5 * time.Second))
			if _, err = c.Write([]byte("S")); err != nil || !readFixed(c, "S") {
				return errors.New("stream peer disconnected")
			}
			if side.host {
				if sendVideoSample(c, pending) != nil {
					return errors.New("stream sample write failed")
				}
			} else {
				s, err := receiveVideoSample(c)
				if err != nil {
					return errors.New("stream sample unavailable")
				}
				if s.IntervalMs > 0 {
					s.print()
				}
			}
			if round%2 == 0 && !confirmEndpoint(ctx, lc, peer, name, expected, 1) {
				return errors.New("stream direct path lost")
			}
		}
	}
}
