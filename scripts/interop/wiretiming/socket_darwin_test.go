package wiretiming

import (
	"net"
	"testing"
	"time"
)

func TestClock(t *testing.T) {
	dst, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer dst.Close()
	Enable(dst)
	src, err := net.DialUDP("udp4", nil, dst.LocalAddr().(*net.UDPAddr))
	if err != nil {
		t.Fatal(err)
	}
	defer src.Close()
	before := time.Now().UnixMicro()
	if _, err := src.Write([]byte("test")); err != nil {
		t.Fatal(err)
	}
	time.Sleep(30 * time.Millisecond)
	var b, oob [128]byte
	dst.SetReadDeadline(time.Now().Add(time.Second))
	_, k, _, _, err := dst.ReadMsgUDPAddrPort(b[:], oob[:])
	if err != nil {
		t.Fatal(err)
	}
	stamp := timeval(oob[:k])
	if stamp < before || time.Now().UnixMicro()-stamp < 20000 {
		t.Fatalf("unexpected timestamp or queue delay %d", time.Now().UnixMicro()-stamp)
	}
}
