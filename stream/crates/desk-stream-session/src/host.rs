//! nvhttp operations against one host: serverinfo, pairing, applist, launch, resume, cancel.

use std::net::SocketAddr;
use std::time::Duration;

use desk_stream_proto::identity::sha256;
use desk_stream_proto::identity::ClientIdentity;
use desk_stream_proto::nvhttp::{self, App, LaunchParams, LaunchResult, ServerInfo};
use desk_stream_proto::pairing::{Pairing, PairingRandom, Transport};
use desk_stream_proto::util::hex_encode;
use desk_stream_proto::{x509, Error, ErrorCode, Result};
use ring::rand::SystemRandom;

use crate::cancel::Cancel;
use crate::https::{get_http, get_http_cancellable, resolve, TlsClient, DEFAULT_TIMEOUT};

/// Default nvhttp base port `P`.
pub const DEFAULT_HTTP_PORT: u16 = 47989;
/// `getservercert` waits up to 5 minutes for the operator ([01 §3.3]).
pub const PAIR_LONG_POLL: Duration = Duration::from_secs(5 * 60 + 15);

/// The stable `uniqueid` we send: derived from the certificate, so it is the same on every call.
pub fn unique_id(identity: &ClientIdentity) -> String {
    hex_encode(identity.fingerprint().get(..8).unwrap_or_default())
}

/// Plain-HTTP `serverinfo` (no pairing needed).
pub fn serverinfo_http(host: &str, http_port: u16) -> Result<ServerInfo> {
    let addr = resolve(host, http_port)?;
    let r = get_http(addr, "/serverinfo", DEFAULT_TIMEOUT)?;
    ServerInfo::parse(&r.body)
}

/// SHA-256 fingerprint of a PEM certificate (the value pinned for HTTPS). Checks that the PEM
/// holds a structurally valid X.509 certificate.
pub fn fingerprint_from_pem(pem: &[u8]) -> Result<[u8; 32]> {
    let der = x509::pem_decode(pem, "CERTIFICATE")?;
    x509::parse_cert(&der).map_err(|e| e.context("server certificate"))?;
    Ok(sha256(&der))
}

/// Outcome of a successful pairing.
#[derive(Debug, Clone)]
pub struct PairOutcome {
    /// SHA-256 of the host certificate DER: pin it for all later HTTPS connections.
    pub server_fingerprint: [u8; 32],
    /// Host certificate DER.
    pub server_cert_der: Vec<u8>,
    /// HTTPS port reported by the host.
    pub https_port: u16,
}

impl PairOutcome {
    /// The host certificate as PEM (persist it per host; [01 §4]).
    pub fn server_cert_pem(&self) -> String {
        x509::pem_encode(&self.server_cert_der, "CERTIFICATE")
    }
}

/// Runs the full PIN pairing handshake. Blocks for up to five minutes while the operator enters
/// the PIN. Trust on first use: the certificate received in phase 1 is the one pinned, and
/// phase 5 proves (over pinned mutual TLS) that the host accepted our certificate.
pub fn pair(
    identity: &ClientIdentity,
    host: &str,
    http_port: u16,
    pin: &str,
    device_name: &str,
) -> Result<PairOutcome> {
    pair_cancellable(identity, host, http_port, pin, device_name, &Cancel::new())
}

/// [`pair`] that `cancel` can interrupt at any point, including the long poll: the request's
/// socket is shut down and the call returns `Cancelled` promptly. The host may keep its pending
/// pairing request until it expires or the operator cancels it.
pub fn pair_cancellable(
    identity: &ClientIdentity,
    host: &str,
    http_port: u16,
    pin: &str,
    device_name: &str,
    cancel: &Cancel,
) -> Result<PairOutcome> {
    desk_stream_proto::pairing::validate_pin(pin)?;
    cancel.check()?;
    let rng = SystemRandom::new();
    let http_addr = resolve(host, http_port)?;
    cancel.check()?;
    let r = get_http_cancellable(http_addr, "/serverinfo", DEFAULT_TIMEOUT, Some(cancel))?;
    let info = ServerInfo::parse(&r.body)?;
    let https_port = if info.https_port == 0 { http_port.saturating_sub(5) } else { info.https_port };
    let https_addr = SocketAddr::new(http_addr.ip(), https_port);
    let mut flow =
        Pairing::new(identity.clone(), &unique_id(identity), device_name, pin, PairingRandom::generate(&rng)?)?;
    let mut tls: Option<TlsClient> = None;
    while let Some(req) = flow.next_request_signed(&rng)? {
        cancel.check()?;
        let timeout = if req.long_poll { PAIR_LONG_POLL } else { DEFAULT_TIMEOUT };
        let resp = match req.transport {
            Transport::Http => get_http_cancellable(http_addr, &req.path_and_query, timeout, Some(cancel))?,
            Transport::Https => {
                if tls.is_none() {
                    let fp = flow
                        .server_cert_fingerprint()
                        .ok_or_else(|| Error::new(ErrorCode::Internal, "no server cert"))?;
                    tls = Some(TlsClient::new(identity, fp)?);
                }
                let client = tls.as_ref().ok_or_else(|| Error::new(ErrorCode::Internal, "no TLS client"))?;
                client.get_cancellable(https_addr, &req.path_and_query, timeout, &mut || {}, Some(cancel))?
            }
        };
        flow.handle_response(&resp.body)?;
    }
    cancel.check()?;
    if !flow.is_done() {
        return Err(Error::new(ErrorCode::PairingRejected, "pairing did not complete"));
    }
    Ok(PairOutcome {
        server_fingerprint: flow
            .server_cert_fingerprint()
            .ok_or_else(|| Error::new(ErrorCode::Internal, "no fingerprint"))?,
        server_cert_der: flow.server_cert_der().unwrap_or_default().to_vec(),
        https_port,
    })
}

/// A paired host reached over pinned mutual TLS.
#[derive(Debug, Clone)]
pub struct HostClient {
    tls: TlsClient,
    https_addr: SocketAddr,
    unique_id: String,
}

impl HostClient {
    /// Connects lazily (each call is one TLS connection). `https_port` 0 → `http_port - 5`.
    pub fn new(
        identity: &ClientIdentity,
        host: &str,
        http_port: u16,
        https_port: u16,
        server_fingerprint: [u8; 32],
    ) -> Result<Self> {
        let port = if https_port == 0 { http_port.saturating_sub(5) } else { https_port };
        Ok(Self {
            tls: TlsClient::new(identity, server_fingerprint)?,
            https_addr: resolve(host, port)?,
            unique_id: unique_id(identity),
        })
    }

    /// Host address used for HTTPS.
    pub fn addr(&self) -> SocketAddr {
        self.https_addr
    }

    /// Our `uniqueid`.
    pub fn unique_id(&self) -> &str {
        &self.unique_id
    }

    fn get(&self, path: &str) -> Result<Vec<u8>> {
        Ok(self.tls.get(self.https_addr, path, DEFAULT_TIMEOUT)?.body)
    }

    /// HTTPS `serverinfo` (reports `PairStatus=1` when paired).
    pub fn serverinfo(&self) -> Result<ServerInfo> {
        self.serverinfo_with(&mut || {})
    }

    /// `serverinfo`, calling `on_connected` when the TCP connection is established.
    pub fn serverinfo_with(&self, on_connected: &mut dyn FnMut()) -> Result<ServerInfo> {
        let r = self.tls.get_with(
            self.https_addr,
            &format!("/serverinfo?uniqueid={}", self.unique_id),
            DEFAULT_TIMEOUT,
            on_connected,
        )?;
        ServerInfo::parse(&r.body)
    }

    /// `applist`.
    pub fn applist(&self) -> Result<Vec<App>> {
        nvhttp::parse_applist(&self.get(&format!("/applist?uniqueid={}", self.unique_id))?)
    }

    /// `launch` or `resume`. Launch encoder probing can take several seconds, so allow 30 s.
    pub fn launch(&self, params: &LaunchParams, resume: bool) -> Result<LaunchResult> {
        let r = self.tls.get(self.https_addr, &params.query(resume), Duration::from_secs(30))?;
        nvhttp::parse_launch(&r.body)
    }

    /// `cancel`: stops all sessions and quits the app (for every client, [01 §6.5]).
    pub fn cancel(&self) -> Result<bool> {
        nvhttp::parse_cancel(&self.get(&format!("/cancel?uniqueid={}", self.unique_id))?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::time::Instant;

    #[test]
    fn long_poll_exceeds_five_minutes() {
        assert!(PAIR_LONG_POLL > Duration::from_secs(300));
    }

    #[test]
    fn fingerprint_from_pem_matches_der() {
        let id = crate::identity::generate("t").unwrap();
        assert_eq!(fingerprint_from_pem(id.cert_pem().as_bytes()).unwrap(), id.fingerprint());
        assert!(fingerprint_from_pem(b"-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n").is_err());
        assert!(fingerprint_from_pem(b"junk").is_err());
    }

    #[test]
    fn bad_pin_is_rejected_before_any_io() {
        let id = crate::identity::generate("t").unwrap();
        let e = pair(&id, "256.0.0.1", 1, "12a4", "n").unwrap_err();
        assert_eq!(e.code(), ErrorCode::InvalidArgument);
    }

    #[test]
    fn cancel_interrupts_a_silent_host() {
        // A host that accepts but never answers: the first request would block for 10 s.
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = l.local_addr().unwrap().port();
        let _acceptor = std::thread::spawn(move || {
            let held: Vec<_> = l.incoming().take(1).collect();
            std::thread::sleep(Duration::from_secs(3));
            drop(held);
        });
        let id = crate::identity::generate("t").unwrap();
        let cancel = Cancel::new();
        let c2 = cancel.clone();
        let t0 = Instant::now();
        let h = std::thread::spawn(move || pair_cancellable(&id, "127.0.0.1", port, "1234", "n", &c2));
        std::thread::sleep(Duration::from_millis(100));
        cancel.cancel();
        let r = h.join().unwrap();
        assert_eq!(r.unwrap_err().code(), ErrorCode::Cancelled);
        assert!(t0.elapsed() < Duration::from_secs(2), "{:?}", t0.elapsed());
    }
}
