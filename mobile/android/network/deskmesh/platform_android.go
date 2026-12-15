//go:build android

package deskmesh

import (
	"tailscale.com/net/netmon"
	"tailscale.com/net/netns"
)

// setProtect routes every socket the node opens (control, STUN, peer UDP)
// through VpnService.protect, so none of them can loop into the VPN.
func setProtect(p Platform) {
	if p == nil {
		netns.SetAndroidProtectFunc(nil)
		return
	}
	netns.SetAndroidProtectFunc(func(fd int) error {
		if !p.Protect(int32(fd)) {
			// Same policy as the Tailscale app: log and go on. The VPN only
			// routes the mesh ranges, which no control or peer socket targets.
			p.Log("deskmesh: VpnService.protect failed")
		}
		return nil
	})
}

func updateDefaultRoute(ifname, gateway string) {
	netmon.UpdateLastKnownDefaultRouteInterface(ifname)
	netmon.UpdateLastKnownDefaultGateway(gateway)
}
