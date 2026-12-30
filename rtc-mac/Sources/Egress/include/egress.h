#ifndef DESK_EGRESS_H
#define DESK_EGRESS_H

// A proxy or VPN in "TUN" mode takes over the routing table. WebRTC leaves the tunnel out of its addresses, but on
// macOS a socket bound to the address of en0 is still routed into the tunnel. These keep direct media on the
// network card whose address it uses. Nothing outside this process changes.

// Some routers and carrier gateways remember a packet that arrives before this side has sent anything to its
// sender, and then never let the two talk on those ports, although both public addresses are right. So the side
// that answers first sends a few packets that end a few routers away: they open its own routers and never reach
// the other one. Until the other side is heard, or the pause ends, everything WebRTC sends there ends as near.

// Hooks bind(), sendto() and recvmsg() of the loaded image whose path ends in `image`. Returns the number of
// replaced pointers.
int desk_egress_install(const char *image);
// Sockets held to a network card so far, and attempts the system refused.
int desk_egress_bound(void);
int desk_egress_refused(void);
// Opens the way to a public IPv4 address of the other side from every socket on a network card, with packets
// that live for `hops` routers. Returns 0 when the address is not usable or eight are already known.
int desk_egress_open(const char *address, int port, int hops);
// Ends the pause this many milliseconds from now. It is three seconds from the first address otherwise.
void desk_egress_within(int ms);
// Opening packets sent, packets of WebRTC shortened, addresses heard from, addresses still waited for.
int desk_egress_opened(void);
int desk_egress_shortened(void);
int desk_egress_heard(void);
int desk_egress_waiting(void);
// Whether other internet traffic of this Mac leaves through a tunnel: 1 yes, 0 no, -1 unknown. Sends nothing.
int desk_egress_tunnel(void);

#endif
