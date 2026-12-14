package main

import (
	"bytes"
	"encoding/binary"
	"testing"
	"testing/iotest"
	"time"
)

// Offline only. From the cached tailscale module with the environment
// exported by build.sh: go test -trimpath "$base"/scripts/interop/*.go
func TestVideoHeader(t *testing.T) {
	var header [64]byte
	header[0] = 0x90 // Also possible in the low byte of the AES counter.
	binary.LittleEndian.PutUint32(header[20:24], 0x89abcdef)
	if got, ok := videoFrame(header[:]); !ok || got != 0x89abcdef {
		t.Fatalf("RTP frame %#x, valid %t", got, ok)
	}
	header[11] = 'V'
	binary.LittleEndian.PutUint32(header[12:16], 0xfedcba98)
	if got, ok := videoFrame(header[:]); !ok || got != 0xfedcba98 {
		t.Fatalf("AES frame %#x, valid %t", got, ok)
	}
	header[0] = 0
	for _, data := range [][]byte{nil, header[:11], header[:31], header[:63], make([]byte, 64)} {
		if _, ok := videoFrame(data); ok {
			t.Errorf("accepted unknown or incomplete header (%d bytes)", len(data))
		}
	}
}

func TestVideoHeartbeat(t *testing.T) {
	pending := make(chan videoSample, 1)
	var wire bytes.Buffer
	want := []videoSample{
		{},
		{Side: "win_tx", IntervalMs: 5002, ElapsedMs: 5002, Packets: 6090, Frames: 300, Unknown: 1, FPS: 59.98, MaxGapMs: 29.33, Wire: [9]uint32{6200, 20000}},
		{},
		{Side: "win_tx", IntervalMs: 4999, ElapsedMs: 10001},
	}
	for _, s := range want {
		if s.IntervalMs != 0 {
			pending <- s
		}
		if err := sendVideoSample(&wire, pending); err != nil {
			t.Fatal(err)
		}
	}
	if wire.Len() != 64*len(want) || !bytes.Equal(wire.Bytes()[:64], make([]byte, 64)) {
		t.Fatal("invalid heartbeat framing")
	}
	wire.WriteByte('S')
	for _, s := range want {
		got, err := receiveVideoSample(iotest.OneByteReader(&wire))
		if err != nil || got != s {
			t.Fatalf("want %+v, got %+v: %v", s, got, err)
		}
	}
	if !readFixed(&wire, "S") {
		t.Fatal("next heartbeat desynchronized")
	}
}

func TestVideoHeartbeatRejectsMalformed(t *testing.T) {
	for _, record := range []videoRecord{{0, 5000}, {5000, 4000}, {5000, 5000, 5, 4, 2}, {5000, 5000, 0, 0, 0, 1}} {
		var b bytes.Buffer
		if err := binary.Write(&b, binary.BigEndian, record); err != nil {
			t.Fatal(err)
		}
		if _, err := receiveVideoSample(&b); err == nil {
			t.Fatal("accepted invalid counter record")
		}
	}
	if _, err := receiveVideoSample(bytes.NewReader(make([]byte, 27))); err == nil {
		t.Fatal("accepted truncated heartbeat")
	}
}

func TestVideoSamples(t *testing.T) {
	start := time.Unix(1, 0)
	v := videoStats{start: start, since: start, sample: videoSample{Side: "mac_rx"}}
	var flow videoFlow
	var packet [64]byte
	packet[11] = 'V'
	for i := 0; i < 300; i++ {
		now := start.Add(time.Second * time.Duration(i) / 60)
		binary.LittleEndian.PutUint32(packet[12:16], uint32(i))
		for shard := 0; shard < 12; shard++ {
			v.observe(&flow, packet[:], now)
		}
	}
	s := v.take(start.Add(5 * time.Second))
	if s.Packets != 3600 || s.Frames != 300 || s.Unknown != 0 || s.FPS != 60 || s.MaxGapMs != 16.67 {
		t.Fatalf("five seconds of 60 FPS with FEC: %+v", s)
	}
	now := start.Add(5 * time.Second)
	v.observe(&flow, packet[:], now) // Same frame straddles window boundary.
	binary.LittleEndian.PutUint32(packet[12:16], 1)
	v.observe(&flow, packet[:], now)        // Late shard.
	v.observe(&flow, nil, now)              // Unknown datagrams count only as packets.
	v.observe(&videoFlow{}, packet[:], now) // New socket starts fresh.
	s = v.take(start.Add(10 * time.Second))
	if s.Side != "mac_rx" || s.Packets != 4 || s.Unknown != 1 || s.Frames != 1 || s.FPS != 0.2 || s.IntervalMs != 5000 || s.ElapsedMs != 10000 {
		t.Fatalf("window rollover: %+v", s)
	}
}

func TestLossWindowIsLocalAndBounded(t *testing.T) {
	var p [64]byte
	p[0] = 0x90
	p[20] = 1
	start := time.Now()
	var stats videoStats
	if stats.dropForTest(p[:], start) || !stats.firstVideo.IsZero() {
		t.Fatal("normal measurements changed")
	}
	stats.lossTest = true
	if stats.dropForTest(p[:], start) || stats.dropForTest(nil, start.Add(10*time.Second)) ||
		!stats.dropForTest(p[:], start.Add(4*time.Second)) || stats.dropForTest(p[:], start.Add(21*time.Second)) {
		t.Fatal("incorrect controlled-loss boundary")
	}
	p[20] = 2
	if stats.dropForTest(p[:], start.Add(10*time.Second)) {
		t.Fatal("all media blocked")
	}
}
