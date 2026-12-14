package wiretiming

import (
	"net"
	"net/netip"
	"time"
)

func Enable(c *net.UDPConn)  {}
func Profile(frames int) int { return 0 }
func Read(c interface {
	ReadFromUDPAddrPort([]byte) (int, netip.AddrPort, error)
}, b []byte) (int, netip.AddrPort, error) {
	return c.ReadFromUDPAddrPort(b)
}

func Sent(peer netip.AddrPort, n int) {
	if n >= 1000 {
		m.observe(peer.Addr(), n, time.Now(), 0)
	}
}
