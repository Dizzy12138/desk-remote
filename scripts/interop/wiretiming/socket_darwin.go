package wiretiming

import (
	"encoding/binary"
	"net"
	"net/netip"
	"os"
	"sync/atomic"
	"syscall"
	"time"
)

func Sent(peer netip.AddrPort, n int) {}

var active atomic.Pointer[net.UDPConn]
var compare = os.Getenv("DESK_LAB_SOCKET_COMPARE") == "1"
var fullWindows int

// Darwin sys/socket.h: default and responsive multimedia (screen sharing).
// Only affects this transient user-mode probe's own UDP socket.
func Profile(frames int) int {
	c := active.Load()
	if c == nil {
		return -1
	}
	raw, err := c.SyscallConn()
	if err != nil {
		return -1
	}
	current := -1
	if compare && frames >= 250 {
		fullWindows++
	}
	if err = raw.Control(func(fd uintptr) {
		const service = 0x1116
		value, e := syscall.GetsockoptInt(int(fd), syscall.SOL_SOCKET, service)
		if e != nil {
			return
		}
		current = value
		if compare && (value == 0 || value == 5) {
			target := 5 * ((fullWindows / 6) % 2)
			if value != target {
				if syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, service, target) != nil {
					current = -2
				}
			}
		}
	}); err != nil {
		return -1
	}
	return current
}

func Enable(c *net.UDPConn) {
	raw, err := c.SyscallConn()
	if err != nil {
		return
	}
	// Best effort, on this application's test socket only. Absence of
	// timestamps is recorded as missing coverage in every report.
	_ = raw.Control(func(fd uintptr) {
		_ = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_TIMESTAMP, 1)
	})
}

func timeval(oob []byte) int64 {
	msgs, err := syscall.ParseSocketControlMessage(oob)
	if err != nil {
		return 0
	}
	for _, msg := range msgs {
		if msg.Header.Level == syscall.SOL_SOCKET && msg.Header.Type == syscall.SCM_TIMESTAMP && len(msg.Data) >= 12 {
			sec := int64(binary.NativeEndian.Uint64(msg.Data))
			micros := binary.NativeEndian.Uint32(msg.Data[8:])
			if sec > 0 && sec < 1<<36 && micros < 1000000 {
				return sec*1000000 + int64(micros)
			}
		}
	}
	return 0
}

type reader interface {
	ReadFromUDPAddrPort([]byte) (int, netip.AddrPort, error)
}

func Read(pc reader, buf []byte) (int, netip.AddrPort, error) {
	c, ok := pc.(*net.UDPConn)
	if !ok {
		return pc.ReadFromUDPAddrPort(buf)
	}
	var oob [128]byte
	n, k, _, addr, err := c.ReadMsgUDPAddrPort(buf, oob[:])
	if err == nil && n >= 1000 {
		if active.Load() != c {
			active.Store(c)
		}
		m.observe(addr.Addr(), n, time.Now(), timeval(oob[:k]))
	}
	return n, addr, err
}
