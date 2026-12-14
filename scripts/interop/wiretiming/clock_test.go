package wiretiming

import (
	"net/netip"
	"testing"
	"time"
)

func TestSamples(t *testing.T) {
	ip := netip.MustParseAddr("192.168.1.8")
	v := meter{peer: ip}
	now := time.Unix(1000, 0)
	v.observe(ip, 200, now, 0)
	v.observe(ip.Next(), 1200, now, 0)
	v.observe(ip, 1200, now, now.UnixMicro()-200)
	v.observe(ip, 1200, now.Add(120*time.Millisecond), now.UnixMicro()+100000)
	if v.c != (Counters{Packets: 2, Stamped: 2, MaxGap: 120000, Stalls: 1, KernelGap: 100200, KernelStalls: 1, MaxQueue: 20000}) {
		t.Fatal(v.c)
	}
	v.observe(ip, 1200, now.Add(121*time.Millisecond), now.UnixMicro()+500000)
	if v.c.ClockErrors != 1 || v.c.Stamped != 2 {
		t.Fatal(v.c)
	}
}
