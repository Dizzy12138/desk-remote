//! One-shot HTTP and HTTPS (mutual TLS, certificate pinned by SHA-256) GET requests.

use std::io::{ErrorKind, Read, Write};
use std::net::{SocketAddr, TcpStream, ToSocketAddrs};
use std::sync::Arc;
use std::time::Duration;

use desk_stream_proto::http::{self, Response};
use desk_stream_proto::identity::{sha256, ClientIdentity};
use desk_stream_proto::{Error, ErrorCode, Result};
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{verify_tls12_signature, verify_tls13_signature, WebPkiSupportedAlgorithms};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, ServerName, UnixTime};
use rustls::{ClientConfig, ClientConnection, DigitallySignedStruct, SignatureScheme, StreamOwned};

use crate::cancel::{Cancel, Registration};
use crate::io_err;

/// Default timeout for ordinary requests.
pub const DEFAULT_TIMEOUT: Duration = Duration::from_secs(10);

/// Resolves `host:port` (IP literal or DNS name) to the first address.
pub fn resolve(host: &str, port: u16) -> Result<SocketAddr> {
    (host, port)
        .to_socket_addrs()
        .map_err(|e| io_err(&e, "resolve host"))?
        .next()
        .ok_or_else(|| Error::new(ErrorCode::Io, format!("host {host} did not resolve")))
}

fn host_header(addr: SocketAddr) -> String {
    match addr {
        SocketAddr::V4(a) => a.to_string(),
        SocketAddr::V6(a) => format!("[{}]:{}", a.ip(), a.port()),
    }
}

/// Connects; with a `cancel` token the socket is registered so cancellation interrupts it.
fn connect(addr: SocketAddr, timeout: Duration, cancel: Option<&Cancel>) -> Result<(TcpStream, Option<Registration>)> {
    if let Some(c) = cancel {
        c.check()?;
    }
    let s = TcpStream::connect_timeout(&addr, timeout.min(DEFAULT_TIMEOUT)).map_err(|e| io_err(&e, "connect"))?;
    s.set_read_timeout(Some(timeout)).map_err(|e| io_err(&e, "set timeout"))?;
    s.set_write_timeout(Some(DEFAULT_TIMEOUT)).map_err(|e| io_err(&e, "set timeout"))?;
    s.set_nodelay(true).map_err(|e| io_err(&e, "nodelay"))?;
    let reg = cancel.map(|c| c.register(&s)).transpose()?;
    Ok((s, reg))
}

/// Reads until EOF (the host closes after each response), tolerating a TLS peer that closes
/// without `close_notify`, and stopping early once `Content-Length` bytes are in.
fn read_response<R: Read>(r: &mut R) -> Result<Response> {
    let mut buf = Vec::with_capacity(4096);
    let mut chunk = [0u8; 16 * 1024];
    loop {
        if let Some(total) = http::complete_len(&buf) {
            if buf.len() >= total {
                break;
            }
        }
        match r.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                buf.extend_from_slice(chunk.get(..n).unwrap_or_default());
                if buf.len() > http::MAX_RESPONSE_LEN {
                    return Err(Error::too_large("HTTP response too large"));
                }
            }
            Err(e) if e.kind() == ErrorKind::UnexpectedEof && !buf.is_empty() => break,
            Err(e) if e.kind() == ErrorKind::Interrupted => {}
            Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => {
                return Err(Error::new(ErrorCode::Timeout, "HTTP response timed out"));
            }
            Err(e) => return Err(io_err(&e, "HTTP read")),
        }
    }
    http::parse_response(&buf)
}

/// Plain HTTP GET.
pub fn get_http(addr: SocketAddr, path_and_query: &str, timeout: Duration) -> Result<Response> {
    get_http_cancellable(addr, path_and_query, timeout, None)
}

/// Plain HTTP GET that `cancel` can interrupt (any failure after cancellation is `Cancelled`).
pub fn get_http_cancellable(
    addr: SocketAddr,
    path_and_query: &str,
    timeout: Duration,
    cancel: Option<&Cancel>,
) -> Result<Response> {
    let run = || {
        let (mut s, _reg) = connect(addr, timeout, cancel)?;
        s.write_all(&http::build_get(&host_header(addr), path_and_query)).map_err(|e| io_err(&e, "HTTP write"))?;
        let r = read_response(&mut s)?;
        if let Some(c) = cancel {
            c.check()?; // a shut-down socket can look like a clean EOF
        }
        Ok(r)
    };
    run().map_err(|e| match cancel {
        Some(c) => c.map_err(e),
        None => e,
    })
}

/// Verifies the server certificate by SHA-256 fingerprint only (the host's certificate is
/// self-signed; hostname and CA checks do not apply, [01 §1.2]). Handshake signatures are still
/// verified with the certificate's key.
#[derive(Debug)]
struct PinnedVerifier {
    fingerprint: [u8; 32],
    algs: WebPkiSupportedAlgorithms,
}

impl ServerCertVerifier for PinnedVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        if sha256(end_entity.as_ref()) == self.fingerprint {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(rustls::Error::InvalidCertificate(rustls::CertificateError::ApplicationVerificationFailure))
        }
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls12_signature(message, cert, dss, &self.algs)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls13_signature(message, cert, dss, &self.algs)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.algs.supported_schemes()
    }
}

/// A reusable TLS configuration: our client certificate plus a pinned server fingerprint.
#[derive(Debug, Clone)]
pub struct TlsClient {
    config: Arc<ClientConfig>,
}

impl TlsClient {
    /// Builds the configuration.
    pub fn new(identity: &ClientIdentity, server_fingerprint: [u8; 32]) -> Result<Self> {
        // ring is deprecated in rustls only for lacking post-quantum key exchange. We keep it:
        // aws-lc-rs carries an OpenSSL-licensed component and needs CMake/NASM on every target,
        // and the host certificate is pinned anyway.
        #[allow(deprecated)]
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let verifier = Arc::new(PinnedVerifier {
            fingerprint: server_fingerprint,
            algs: provider.signature_verification_algorithms,
        });
        let config = ClientConfig::builder_with_provider(Arc::clone(&provider))
            .with_safe_default_protocol_versions()
            .map_err(|e| Error::new(ErrorCode::Tls, format!("TLS config: {e}")))?
            .dangerous()
            .with_custom_certificate_verifier(verifier)
            .with_client_auth_cert(
                vec![CertificateDer::from(identity.cert_der().to_vec())],
                PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(identity.key_pkcs8_der().to_vec())),
            )
            .map_err(|e| Error::new(ErrorCode::Tls, format!("client certificate rejected by TLS stack: {e}")))?;
        let mut config = config;
        // Observed (resolutions.md R-6): the host answers a resumed TLS session with an
        // `internal_error` alert, so every connection does a full handshake.
        config.resumption = rustls::client::Resumption::disabled();
        Ok(Self { config: Arc::new(config) })
    }

    /// HTTPS GET with mutual TLS.
    pub fn get(&self, addr: SocketAddr, path_and_query: &str, timeout: Duration) -> Result<Response> {
        self.get_with(addr, path_and_query, timeout, &mut || {})
    }

    /// Like [`Self::get`]; `on_connected` runs once the TCP connection is up (before TLS).
    pub fn get_with(
        &self,
        addr: SocketAddr,
        path_and_query: &str,
        timeout: Duration,
        on_connected: &mut dyn FnMut(),
    ) -> Result<Response> {
        self.get_cancellable(addr, path_and_query, timeout, on_connected, None)
    }

    /// Like [`Self::get_with`], interruptible by `cancel`.
    pub fn get_cancellable(
        &self,
        addr: SocketAddr,
        path_and_query: &str,
        timeout: Duration,
        on_connected: &mut dyn FnMut(),
        cancel: Option<&Cancel>,
    ) -> Result<Response> {
        let r = self.get_inner(addr, path_and_query, timeout, on_connected, cancel);
        match cancel {
            Some(c) => r.map_err(|e| c.map_err(e)).and_then(|r| c.check().map(|()| r)),
            None => r,
        }
    }

    fn get_inner(
        &self,
        addr: SocketAddr,
        path_and_query: &str,
        timeout: Duration,
        on_connected: &mut dyn FnMut(),
        cancel: Option<&Cancel>,
    ) -> Result<Response> {
        let (sock, _reg) = connect(addr, timeout, cancel)?;
        on_connected();
        let name = ServerName::IpAddress(addr.ip().into());
        let conn = ClientConnection::new(Arc::clone(&self.config), name)
            .map_err(|e| Error::new(ErrorCode::Tls, format!("TLS setup: {e}")))?;
        let mut tls = StreamOwned::new(conn, sock);
        let req = http::build_get(&host_header(addr), path_and_query);
        if let Err(e) = tls.write_all(&req).and_then(|()| tls.flush()) {
            return Err(map_tls_io(&e));
        }
        read_response(&mut tls).map_err(|e| {
            if e.code() == ErrorCode::Io {
                Error::new(ErrorCode::Tls, e.message().to_owned())
            } else {
                e
            }
        })
    }
}

fn map_tls_io(e: &std::io::Error) -> Error {
    if let Some(inner) = e.get_ref().and_then(|i| i.downcast_ref::<rustls::Error>()) {
        if matches!(inner, rustls::Error::InvalidCertificate(_)) {
            return Error::new(
                ErrorCode::CertificateMismatch,
                "host certificate does not match the pinned fingerprint",
            );
        }
        return Error::new(ErrorCode::Tls, format!("TLS: {inner}"));
    }
    io_err(e, "TLS")
}
