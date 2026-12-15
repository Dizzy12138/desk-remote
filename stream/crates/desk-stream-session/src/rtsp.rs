//! RTSP over TCP, one request per connection ([02 §1]), plaintext or `rtspenc` framing.

use std::io::{ErrorKind, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::Duration;

use desk_stream_proto::crypto::GcmKey;
use desk_stream_proto::rtsp::{self, Request, Response, ENCRYPTED_HEADER_LEN, MAX_RESPONSE_LEN};
use desk_stream_proto::{Error, ErrorCode, Result};

use crate::io_err;

/// Per-request timeout (the whole handshake must fit in `ping_timeout` = 10 s).
pub const REQUEST_TIMEOUT: Duration = Duration::from_secs(4);

/// RTSP client for one launch.
#[derive(Debug)]
pub struct RtspClient {
    addr: SocketAddr,
    key: Option<GcmKey>,
    next_seq: u32,
    last_host_seq: Option<u32>,
}

impl RtspClient {
    /// `key` is `Some(rikey)` for `rtspenc://`.
    pub fn new(addr: SocketAddr, key: Option<&[u8; 16]>) -> Result<Self> {
        Ok(Self { addr, key: key.map(GcmKey::new).transpose()?, next_seq: 1, last_host_seq: None })
    }

    /// Performs one request.
    pub fn request(&mut self, req: &Request) -> Result<Response> {
        let plain = req.to_bytes();
        let wire = match &self.key {
            Some(k) => {
                let seq = self.next_seq;
                self.next_seq = self.next_seq.wrapping_add(1);
                rtsp::encrypt_message(k, seq, &plain)?
            }
            None => {
                if plain.len() > rtsp::MAX_REQUEST_LEN {
                    return Err(Error::too_large("RTSP request exceeds 2048 bytes"));
                }
                plain
            }
        };
        let mut s = TcpStream::connect_timeout(&self.addr, REQUEST_TIMEOUT).map_err(|e| io_err(&e, "RTSP connect"))?;
        s.set_read_timeout(Some(REQUEST_TIMEOUT)).map_err(|e| io_err(&e, "RTSP"))?;
        s.set_write_timeout(Some(REQUEST_TIMEOUT)).map_err(|e| io_err(&e, "RTSP"))?;
        s.set_nodelay(true).map_err(|e| io_err(&e, "RTSP"))?;
        // A single write: the host handles the message as soon as the header block arrives.
        s.write_all(&wire).map_err(|e| io_err(&e, "RTSP write"))?;
        let buf = read_all(&mut s, if self.key.is_some() { Some(ENCRYPTED_HEADER_LEN) } else { None })?;
        if buf.is_empty() {
            return Err(Error::new(
                ErrorCode::Rtsp,
                format!("RTSP {}: host closed the connection without a response (no pending launch?)", req.method),
            ));
        }
        let text = match &self.key {
            Some(k) => {
                let (seq, plain) =
                    rtsp::decrypt_message(k, &buf).map_err(|e| e.context(&format!("RTSP {} response", req.method)))?;
                if let Some(prev) = self.last_host_seq {
                    if seq <= prev {
                        return Err(Error::new(ErrorCode::Rtsp, "RTSP host sequence number did not increase"));
                    }
                }
                self.last_host_seq = Some(seq);
                plain
            }
            None => buf,
        };
        let resp = rtsp::parse_response(&text)?;
        if let Some(c) = resp.cseq() {
            if c != req.cseq {
                return Err(Error::new(ErrorCode::Rtsp, "RTSP CSeq mismatch"));
            }
        }
        Ok(resp)
    }
}

/// Reads until EOF, or (encrypted) until the framed length is complete.
fn read_all(s: &mut TcpStream, enc_header: Option<usize>) -> Result<Vec<u8>> {
    let mut buf = Vec::with_capacity(2048);
    let mut chunk = [0u8; 4096];
    loop {
        if let Some(h) = enc_header {
            if buf.len() >= h {
                let hdr = rtsp::parse_encrypted_header(&buf)?;
                if buf.len() >= h + hdr.len {
                    break;
                }
            }
        }
        match s.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                buf.extend_from_slice(chunk.get(..n).unwrap_or_default());
                if buf.len() > MAX_RESPONSE_LEN {
                    return Err(Error::too_large("RTSP response too large"));
                }
            }
            Err(e) if e.kind() == ErrorKind::Interrupted => {}
            Err(e) if e.kind() == ErrorKind::ConnectionReset && !buf.is_empty() => break,
            Err(e) => return Err(io_err(&e, "RTSP read")),
        }
    }
    Ok(buf)
}
