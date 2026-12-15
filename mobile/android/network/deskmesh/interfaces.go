package deskmesh

import (
	"errors"
	"net"
	"net/netip"
	"strconv"
	"strings"

	"tailscale.com/net/netmon"
)

// Android denies apps the netlink route socket, so Go's net.Interfaces fails
// there (tailscale/tailscale#2293). The app lists interfaces with
// java.net.NetworkInterface instead and hands them over as text, one interface
// per line, fields separated by single spaces:
//
//	name index mtu flags addr/bits [addr/bits ...]
//
// flags is a comma-separated subset of up, loopback, multicast and p2p, or "-".
// Malformed lines and addresses are skipped; magicsock only needs the usable
// local addresses to advertise LAN endpoints.
func parseInterfaces(text string) ([]netmon.Interface, error) {
	var out []netmon.Interface
	for _, line := range strings.Split(text, "\n") {
		fields := strings.Fields(line)
		if len(fields) < 4 {
			continue
		}
		index, err1 := strconv.Atoi(fields[1])
		mtu, err2 := strconv.Atoi(fields[2])
		if err1 != nil || err2 != nil || index < 0 || mtu < 0 {
			continue
		}
		var flags net.Flags
		for _, flag := range strings.Split(fields[3], ",") {
			switch flag {
			case "up":
				flags |= net.FlagUp | net.FlagRunning
			case "loopback":
				flags |= net.FlagLoopback
			case "multicast":
				flags |= net.FlagMulticast
			case "p2p":
				flags |= net.FlagPointToPoint
			}
		}
		// Never nil: a nil AltAddrs makes netmon ask the OS, which Android refuses.
		addrs := []net.Addr{}
		for _, field := range fields[4:] {
			prefix, err := netip.ParsePrefix(field)
			if err != nil {
				continue
			}
			addr := prefix.Addr().Unmap()
			bits := prefix.Bits()
			if addr.Is4() && bits > 32 {
				continue
			}
			addrs = append(addrs, &net.IPNet{IP: addr.AsSlice(), Mask: net.CIDRMask(bits, addr.BitLen())})
		}
		out = append(out, netmon.Interface{
			Interface: &net.Interface{Index: index, MTU: mtu, Name: fields[0], Flags: flags},
			AltAddrs:  addrs,
		})
	}
	if len(out) == 0 {
		return nil, errors.New("no network interfaces reported")
	}
	return out, nil
}
