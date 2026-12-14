// Package wiretiming measures only large datagram timing in the disposable
// two-node test. No packet data or endpoints are exported or stored in logs.
package wiretiming

import (
	"net/netip"
	"sync"
	"time"
)

type Counters struct {
	Packets      uint32 `json:"packets"`
	MaxGap       uint32 `json:"maxGapUs"`
	Stalls       uint32 `json:"gapsOver80ms"`
	Stamped      uint32 `json:"stamped"`
	KernelGap    uint32 `json:"kernelMaxGapUs"`
	KernelStalls uint32 `json:"kernelGapsOver80ms"`
	MaxQueue     uint32 `json:"kernelMaxToReadUs"`
	ClockErrors  uint32 `json:"invalidClock"`
	ReadErrors   uint32 `json:"readErrors"`
}

type meter struct {
	sync.Mutex
	peer  netip.Addr
	read  time.Time
	stamp int64
	c     Counters
}

var m meter

func Start(addr netip.Addr) {
	m.Lock()
	defer m.Unlock()
	if addr.Is4() && addr.IsPrivate() {
		m.peer = addr
	}
}

func Take() [9]uint32 {
	m.Lock()
	defer m.Unlock()
	c := m.c
	m.c = Counters{}
	return [9]uint32{c.Packets, c.MaxGap, c.Stalls, c.Stamped, c.KernelGap, c.KernelStalls, c.MaxQueue, c.ClockErrors, c.ReadErrors}
}

func (v *meter) observe(addr netip.Addr, length int, now time.Time, stamp int64) {
	if length < 1000 {
		return
	}
	v.Lock()
	defer v.Unlock()
	if !v.peer.IsValid() || addr.Unmap() != v.peer {
		return
	}
	c := &v.c
	c.Packets++
	if !v.read.IsZero() {
		gap := now.Sub(v.read).Microseconds()
		if gap >= 0 {
			c.MaxGap = max(c.MaxGap, uint32(gap))
			if gap > 80000 {
				c.Stalls++
			}
		}
	}
	v.read = now
	if stamp != 0 {
		queue := now.UnixMicro() - stamp
		if queue < 0 || queue > 5000000 || stamp < v.stamp {
			c.ClockErrors++
			v.stamp = 0
			return
		}
		c.Stamped++
		c.MaxQueue = max(c.MaxQueue, uint32(queue))
		if v.stamp != 0 {
			delta := stamp - v.stamp
			c.KernelGap = max(c.KernelGap, uint32(delta))
			if delta > 80000 {
				c.KernelStalls++
			}
		}
	}
	v.stamp = stamp
}

func ReadError() {
	m.Lock()
	defer m.Unlock()
	m.c.ReadErrors++
}
