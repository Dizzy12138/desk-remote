#ifndef DESK_EGRESS_H
#define DESK_EGRESS_H

// A proxy or VPN in "TUN" mode takes over the routing table. WebRTC leaves the tunnel out of its addresses, but on
// macOS a socket bound to the address of en0 is still routed into the tunnel. These keep direct media on the
// network card whose address it uses. Nothing outside this process changes.

// Hooks bind() of the loaded image whose path ends in `image`. Returns the number of replaced pointers.
int desk_egress_install(const char *image);
// Sockets held to a network card so far, and attempts the system refused.
int desk_egress_bound(void);
int desk_egress_refused(void);
// Whether other internet traffic of this Mac leaves through a tunnel: 1 yes, 0 no, -1 unknown. Sends nothing.
int desk_egress_tunnel(void);

#endif
