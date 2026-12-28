//! UDP sockets on every usable interface, and address discovery through plain STUN. There is no TURN client here.

use crate::Event;
use socket2::{Domain, Protocol, SockRef, Socket, Type};
use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr, ToSocketAddrs, UdpSocket};
use std::sync::Arc;
use std::sync::mpsc::Sender;
use std::time::{Duration, Instant};

const COOKIE: u32 = 0x2112_a442;
const PUBLIC_STUN: [&str; 2] = [
    "stun:stun.l.google.com:19302",
    "stun:stun.cloudflare.com:3478",
];

pub struct Sockets {
    list: Vec<(SocketAddr, Arc<UdpSocket>)>,
}

/// Interfaces that cannot carry a direct connection to another device: loopback, link-local, mesh VPN (100.64/10)
/// and the synthetic ranges of local proxies (198.18/15).
fn usable(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v) => {
            let o = v.octets();
            !(v.is_loopback()
                || v.is_link_local()
                || v.is_unspecified()
                || (o[0] == 100 && o[1] & 0xc0 == 64)
                || (o[0] == 198 && o[1] & 0xfe == 18))
        }
        IpAddr::V6(v) => {
            let s = v.segments();
            !(v.is_loopback()
                || v.is_unspecified()
                || s[0] & 0xffc0 == 0xfe80
                || s[..3] == [0xfd7a, 0x115c, 0xa1e0])
        }
    }
}

impl Sockets {
    /// Binds one socket per address and starts a reader for each.
    pub fn open(events: &Sender<Event>) -> std::io::Result<Self> {
        let mut addresses: Vec<IpAddr> = if_addrs::get_if_addrs()?
            .iter()
            .map(|i| i.ip())
            .filter(|ip| usable(*ip))
            .collect();
        addresses.sort_by_key(|ip| (ip.is_ipv6(), *ip));
        addresses.dedup();
        let mut list = Vec::new();
        // The lease mailbox holds 65 messages per direction, so keep room for the offer and discovered addresses.
        for ip in addresses.into_iter().take(16) {
            let Ok(socket) = bind(ip) else { continue };
            let Ok(local) = socket.local_addr() else {
                continue;
            };
            let socket = Arc::new(socket);
            let (reader, events) = (socket.clone(), events.clone());
            std::thread::spawn(move || {
                let mut buffer = [0u8; 2048];
                loop {
                    match reader.recv_from(&mut buffer) {
                        Ok((n, source)) => {
                            let data = buffer[..n].to_vec();
                            if events
                                .send(Event::Packet {
                                    local,
                                    source,
                                    data,
                                    at: Instant::now(),
                                })
                                .is_err()
                            {
                                return;
                            }
                        }
                        // Windows reports an ICMP "port unreachable" for an earlier send here. It is not fatal.
                        Err(_) => std::thread::sleep(Duration::from_millis(1)),
                    }
                }
            });
            list.push((local, socket));
        }
        if list.is_empty() {
            return Err(std::io::Error::other("no usable network interface"));
        }
        Ok(Self { list })
    }

    pub fn addresses(&self) -> impl Iterator<Item = SocketAddr> + '_ {
        self.list.iter().map(|(a, _)| *a)
    }

    pub fn send(&self, local: SocketAddr, to: SocketAddr, data: &[u8]) {
        if let Some((_, socket)) = self.list.iter().find(|(a, _)| *a == local) {
            // A lost packet is repaired by ICE, NACK or SCTP.
            let _ = socket.send_to(data, to);
        }
    }
}

fn bind(ip: IpAddr) -> std::io::Result<UdpSocket> {
    let socket = Socket::new(
        Domain::for_address((ip, 0).into()),
        Type::DGRAM,
        Some(Protocol::UDP),
    )?;
    socket.bind(&SocketAddr::new(ip, 0).into())?;
    let socket: UdpSocket = socket.into();
    // A 4K key frame is several hundred packets.
    let _ = SockRef::from(&socket).set_send_buffer_size(4 << 20);
    let _ = SockRef::from(&socket).set_recv_buffer_size(1 << 20);
    Ok(socket)
}

/// Finds the public address of each IPv4 socket. Servers are the deployment's own first, then public ones.
pub struct Discovery {
    pending: HashMap<[u8; 12], (SocketAddr, SocketAddr)>,
    next: Instant,
    round: u32,
}

impl Discovery {
    pub fn new() -> Self {
        Self {
            pending: HashMap::new(),
            next: Instant::now(),
            round: 0,
        }
    }

    /// Resolves the servers without holding up the connection; the addresses arrive as an event.
    pub fn resolve(assigned: &str, events: &Sender<Event>) {
        let servers: Vec<String> = assigned
            .split(',')
            .filter(|s| s.starts_with("stun:"))
            .take(4)
            .chain(PUBLIC_STUN)
            .map(|s| s["stun:".len()..].to_owned())
            .map(|s| {
                if s.rsplit_once(':').is_some() {
                    s
                } else {
                    format!("{s}:3478")
                }
            })
            .collect();
        for server in servers {
            let events = events.clone();
            std::thread::spawn(move || {
                let Ok(mut found) = server.to_socket_addrs() else {
                    return;
                };
                if let Some(address) = found.find(|a| a.is_ipv4() && usable(a.ip())) {
                    let _ = events.send(Event::Stun(address));
                }
            });
        }
    }

    pub fn add(&mut self, sockets: &Sockets, server: SocketAddr) {
        for local in sockets.addresses().filter(SocketAddr::is_ipv4) {
            let mut id = [0u8; 12];
            if getrandom::fill(&mut id).is_err() {
                continue;
            }
            self.pending.insert(id, (local, server));
        }
        self.round = 0;
        self.next = Instant::now();
    }

    /// Sends due requests and returns when to call again.
    pub fn poll(&mut self, sockets: &Sockets) -> Option<Instant> {
        if self.pending.is_empty() || self.round >= 7 {
            return None;
        }
        if Instant::now() >= self.next {
            for (id, (local, server)) in &self.pending {
                sockets.send(*local, *server, &request(id));
            }
            self.next = Instant::now() + Duration::from_millis(200 << self.round.min(4));
            self.round += 1;
        }
        Some(self.next)
    }

    /// The public address in a reply to one of our requests, with the socket it belongs to.
    pub fn answer(&mut self, source: SocketAddr, data: &[u8]) -> Option<(SocketAddr, SocketAddr)> {
        let id: [u8; 12] = data.get(8..20)?.try_into().ok()?;
        let (local, server) = *self.pending.get(&id)?;
        if server != source {
            return None;
        }
        let public = mapped_address(data)?;
        self.pending.remove(&id);
        Some((local, public))
    }
}

fn request(id: &[u8; 12]) -> [u8; 20] {
    let mut packet = [0u8; 20];
    packet[1] = 1; // Binding request, no attributes
    packet[4..8].copy_from_slice(&COOKIE.to_be_bytes());
    packet[8..].copy_from_slice(id);
    packet
}

fn mapped_address(data: &[u8]) -> Option<SocketAddr> {
    let mut rest = data.get(20..)?;
    if data[..2] != [1, 1] || data[4..8] != COOKIE.to_be_bytes() {
        return None;
    }
    while rest.len() >= 4 {
        let kind = u16::from_be_bytes([rest[0], rest[1]]);
        let length = usize::from(u16::from_be_bytes([rest[2], rest[3]]));
        let value = rest.get(4..4 + length)?;
        if kind == 0x20 && length == 8 && value[1] == 1 {
            let port = u16::from_be_bytes([value[2], value[3]]) ^ (COOKIE >> 16) as u16;
            let ip = u32::from_be_bytes(value[4..8].try_into().ok()?) ^ COOKIE;
            return Some(SocketAddr::new(Ipv4Addr::from(ip).into(), port));
        }
        rest = rest.get(4 + length.next_multiple_of(4)..)?;
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_a_binding_reply() {
        let id = [9u8; 12];
        assert_eq!(request(&id)[..8], [0, 1, 0, 0, 0x21, 0x12, 0xa4, 0x42]);
        let mut reply = vec![1, 1, 0, 20, 0x21, 0x12, 0xa4, 0x42];
        reply.extend(id);
        reply.extend([0x80, 0x22, 0, 3, b'a', b'b', b'c', 0]); // SOFTWARE, padded
        reply.extend([0, 0x20, 0, 8, 0, 1, 0x32, 0x46, 0xe1, 0x12, 0xa6, 0x43]);
        assert_eq!(
            mapped_address(&reply),
            Some("192.0.2.1:4948".parse().unwrap())
        );
        for n in 0..reply.len() {
            assert_eq!(mapped_address(&reply[..n]), None);
        }
    }

    #[test]
    fn skips_addresses_that_cannot_be_direct() {
        for ip in [
            "127.0.0.1",
            "169.254.1.1",
            "100.100.1.1",
            "198.18.0.1",
            "::1",
            "fe80::1",
            "fd7a:115c:a1e0::1",
        ] {
            assert!(!usable(ip.parse().unwrap()), "{ip}");
        }
        for ip in ["192.168.1.2", "10.0.0.1", "100.1.1.1", "2001:db8::1"] {
            assert!(usable(ip.parse().unwrap()), "{ip}");
        }
    }
}
