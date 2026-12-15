//! nvhttp operations against one host: serverinfo, pairing, applist, launch, resume, cancel.

use std::net::SocketAddr;
use std::time::Duration;

use desk_stream_proto::identity::ClientIdentity;
use desk_stream_proto::nvhttp::{self, App, LaunchParams, LaunchResult, ServerInfo};
use desk_stream_proto::pairing::{Pairing, PairingRandom, Transport};
use desk_stream_proto::util::hex_encode;
use desk_stream_proto::{Error, ErrorCode, Result};
use ring::rand::SystemRandom;

use crate::https::{get_http, resolve, TlsClient, DEFAULT_TIMEOUT};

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
    let rng = SystemRandom::new();
    let http_addr = resolve(host, http_port)?;
    let info = serverinfo_http(host, http_port)?;
    let https_port = if info.https_port == 0 { http_port.saturating_sub(5) } else { info.https_port };
    let https_addr = SocketAddr::new(http_addr.ip(), https_port);
    let mut flow =
        Pairing::new(identity.clone(), &unique_id(identity), device_name, pin, PairingRandom::generate(&rng)?)?;
    let mut tls: Option<TlsClient> = None;
    while let Some(req) = flow.next_request_signed(&rng)? {
        let timeout = if req.long_poll { PAIR_LONG_POLL } else { DEFAULT_TIMEOUT };
        let resp = match req.transport {
            Transport::Http => get_http(http_addr, &req.path_and_query, timeout)?,
            Transport::Https => {
                if tls.is_none() {
                    let fp = flow
                        .server_cert_fingerprint()
                        .ok_or_else(|| Error::new(ErrorCode::Internal, "no server cert"))?;
                    tls = Some(TlsClient::new(identity, fp)?);
                }
                let client = tls.as_ref().ok_or_else(|| Error::new(ErrorCode::Internal, "no TLS client"))?;
                client.get(https_addr, &req.path_and_query, timeout)?
            }
        };
        flow.handle_response(&resp.body)?;
    }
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
    #[test]
    fn long_poll_exceeds_five_minutes() {
        assert!(super::PAIR_LONG_POLL > std::time::Duration::from_secs(300));
    }
}
