//! RTSP request building, response and DESCRIBE parsing, ANNOUNCE building and the encrypted
//! framing of [02].

use std::fmt::Write as _;

use crate::crypto::{rtsp_nonce, Direction, GcmKey, TAG_LEN};
use crate::error::{Error, ErrorCode, Result};
use crate::util::Reader;

/// The host's receive buffer: a request must fit ([02 §1]).
pub const MAX_REQUEST_LEN: usize = 2048;
/// Largest encrypted request ciphertext the host accepts.
pub const MAX_ENCRYPTED_REQUEST_LEN: usize = 2023;
/// Largest response we accept (DESCRIBE is the largest, well under 4 KiB).
pub const MAX_RESPONSE_LEN: usize = 64 * 1024;
/// Encrypted frame header size.
pub const ENCRYPTED_HEADER_LEN: usize = 24;
const ENCRYPTED_FLAG: u32 = 0x8000_0000;

/// An RTSP request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Request {
    /// Method.
    pub method: &'static str,
    /// Request target.
    pub target: String,
    /// `CSeq`.
    pub cseq: u32,
    /// Extra headers in order.
    pub headers: Vec<(&'static str, String)>,
    /// Body (`Content-length` added automatically when non-empty).
    pub body: String,
}

impl Request {
    /// Serialises the request (CRLF line endings, `Content-length` spelled as the host requires).
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut s = format!("{} {} RTSP/1.0\r\nCSeq: {}\r\n", self.method, self.target, self.cseq);
        for (k, v) in &self.headers {
            s.push_str(k);
            s.push_str(": ");
            s.push_str(v);
            s.push_str("\r\n");
        }
        if !self.body.is_empty() {
            let _ = write!(s, "Content-length: {}\r\n", self.body.len());
        }
        s.push_str("\r\n");
        s.push_str(&self.body);
        s.into_bytes()
    }
}

/// Target URL for OPTIONS/DESCRIBE (`rtsp://host:port`, IPv6 bracketed).
pub fn base_url(host: &str, port: u16) -> String {
    if host.contains(':') {
        format!("rtsp://[{host}]:{port}")
    } else {
        format!("rtsp://{host}:{port}")
    }
}

/// The seven requests of [02 §3], in order.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Step {
    /// OPTIONS.
    Options,
    /// DESCRIBE.
    Describe,
    /// SETUP audio.
    SetupAudio,
    /// SETUP video.
    SetupVideo,
    /// SETUP control.
    SetupControl,
    /// ANNOUNCE.
    Announce,
    /// PLAY.
    Play,
}

/// Builds the request for one step. `announce_body` is used only for [`Step::Announce`].
pub fn build_request(step: Step, host: &str, port: u16, cseq: u32, announce_body: &str) -> Request {
    let url = base_url(host, port);
    let host_hdr = host.to_owned();
    let (method, target, mut headers): (&'static str, String, Vec<(&'static str, String)>) = match step {
        Step::Options => ("OPTIONS", url, vec![]),
        Step::Describe => ("DESCRIBE", url, vec![("Accept", "application/sdp".into())]),
        Step::SetupAudio => {
            ("SETUP", "streamid=audio/0/0".into(), vec![("Transport", "unicast;X-GS-ClientPort=50000-50001".into())])
        }
        Step::SetupVideo => {
            ("SETUP", "streamid=video/0/0".into(), vec![("Transport", "unicast;X-GS-ClientPort=50000-50001".into())])
        }
        Step::SetupControl => {
            ("SETUP", "streamid=control/0/0".into(), vec![("Transport", "unicast;X-GS-ClientPort=50000-50001".into())])
        }
        Step::Announce => ("ANNOUNCE", "streamid=control/0/0".into(), vec![("Content-type", "application/sdp".into())]),
        Step::Play => ("PLAY", "/".into(), vec![]),
    };
    headers.push(("Host", host_hdr));
    Request {
        method,
        target,
        cseq,
        headers,
        body: if step == Step::Announce { announce_body.to_owned() } else { String::new() },
    }
}

/// A parsed RTSP response.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Response {
    /// Status code.
    pub status: u16,
    /// Reason phrase.
    pub reason: String,
    /// Headers as received.
    pub headers: Vec<(String, String)>,
    /// Body text.
    pub body: String,
}

impl Response {
    /// Case-insensitive header lookup.
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(k, _)| k.eq_ignore_ascii_case(name)).map(|(_, v)| v.as_str())
    }

    /// `CSeq` header.
    pub fn cseq(&self) -> Option<u32> {
        self.header("CSeq").and_then(|v| v.trim().parse().ok())
    }

    /// Errors unless the status is 200, mapping known statuses ([02 §5.4]).
    pub fn check(&self, what: &str) -> Result<()> {
        if self.status == 200 {
            Ok(())
        } else {
            Err(Error::new(ErrorCode::Rtsp, format!("RTSP {what}: {} {}", self.status, self.reason)))
        }
    }
}

/// Parses a complete plaintext response. Accepts CRLF or bare LF line endings.
pub fn parse_response(buf: &[u8]) -> Result<Response> {
    if buf.len() > MAX_RESPONSE_LEN {
        return Err(Error::too_large("RTSP response too large"));
    }
    let text = std::str::from_utf8(buf).map_err(|_| Error::malformed("RTSP response is not UTF-8"))?;
    let (head, body) = match text.find("\r\n\r\n") {
        Some(p) => (text.get(..p).unwrap_or_default(), text.get(p + 4..).unwrap_or_default()),
        None => match text.find("\n\n") {
            Some(p) => (text.get(..p).unwrap_or_default(), text.get(p + 2..).unwrap_or_default()),
            None => (text, ""),
        },
    };
    let mut lines = head.lines();
    let status_line = lines.next().ok_or_else(|| Error::malformed("RTSP: empty response"))?;
    let mut parts = status_line.splitn(3, ' ');
    if parts.next() != Some("RTSP/1.0") {
        return Err(Error::malformed("RTSP: bad status line"));
    }
    let status =
        parts.next().and_then(|s| s.parse::<u16>().ok()).ok_or_else(|| Error::malformed("RTSP: bad status code"))?;
    let reason = parts.next().unwrap_or_default().trim().to_owned();
    let mut headers = Vec::new();
    for line in lines {
        if line.is_empty() {
            continue;
        }
        let (k, v) = line.split_once(':').ok_or_else(|| Error::malformed("RTSP: bad header line"))?;
        if headers.len() >= 64 {
            return Err(Error::too_large("RTSP: too many headers"));
        }
        headers.push((k.trim().to_owned(), v.trim().to_owned()));
    }
    Ok(Response { status, reason, headers, body: body.to_owned() })
}

/// Encrypts a message into the `rtspenc` framing ([02 §2]).
pub fn encrypt_message(key: &GcmKey, seq: u32, plaintext: &[u8]) -> Result<Vec<u8>> {
    if plaintext.len() > MAX_ENCRYPTED_REQUEST_LEN {
        return Err(Error::too_large("RTSP request exceeds the host's 2023-byte limit"));
    }
    let len = u32::try_from(plaintext.len()).map_err(|_| Error::too_large("RTSP message too large"))?;
    let mut out = Vec::with_capacity(ENCRYPTED_HEADER_LEN + plaintext.len());
    out.extend_from_slice(&(ENCRYPTED_FLAG | len).to_be_bytes());
    out.extend_from_slice(&seq.to_be_bytes());
    out.extend_from_slice(&[0u8; TAG_LEN]);
    out.extend_from_slice(plaintext);
    let tag =
        key.seal(rtsp_nonce(seq, Direction::ClientToHost), out.get_mut(ENCRYPTED_HEADER_LEN..).unwrap_or_default())?;
    if let Some(t) = out.get_mut(8..24) {
        t.copy_from_slice(&tag);
    }
    Ok(out)
}

/// Header of an encrypted message.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct EncryptedHeader {
    /// Ciphertext length.
    pub len: usize,
    /// Sender sequence number.
    pub seq: u32,
    /// Tag.
    pub tag: [u8; TAG_LEN],
}

/// Parses the 24-byte encrypted header.
pub fn parse_encrypted_header(buf: &[u8]) -> Result<EncryptedHeader> {
    let mut r = Reader::new(buf);
    let tl = r.u32_be()?;
    if tl & ENCRYPTED_FLAG == 0 {
        return Err(Error::malformed("RTSP: expected an encrypted message"));
    }
    let len = (tl & !ENCRYPTED_FLAG) as usize;
    if len > MAX_RESPONSE_LEN {
        return Err(Error::too_large("RTSP encrypted message too large"));
    }
    let seq = r.u32_be()?;
    let tag = r.array::<TAG_LEN>()?;
    Ok(EncryptedHeader { len, seq, tag })
}

/// Decrypts a complete host→client encrypted message (header + ciphertext).
pub fn decrypt_message(key: &GcmKey, buf: &[u8]) -> Result<(u32, Vec<u8>)> {
    let h = parse_encrypted_header(buf)?;
    let ct = buf
        .get(ENCRYPTED_HEADER_LEN..ENCRYPTED_HEADER_LEN + h.len)
        .ok_or_else(|| Error::malformed("RTSP: truncated encrypted message"))?;
    let mut plain = ct.to_vec();
    key.open(rtsp_nonce(h.seq, Direction::HostToClient), &h.tag, &mut plain)?;
    Ok((h.seq, plain))
}

/// Encryption feature bits (settled by observation, resolutions.md R-2).
pub mod encryption {
    /// Control stream v2 nonce.
    pub const CONTROL_V2: u32 = 0x01;
    /// Video AES-GCM.
    pub const VIDEO: u32 = 0x02;
    /// Audio AES-CBC.
    pub const AUDIO: u32 = 0x04;
}

/// Facts from the DESCRIBE body ([02 §4]).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Describe {
    /// `x-ss-general.featureFlags`.
    pub feature_flags: u32,
    /// `x-ss-general.encryptionSupported`.
    pub encryption_supported: u32,
    /// `x-ss-general.encryptionRequested`.
    pub encryption_requested: u32,
    /// Reference-frame invalidation supported.
    pub ref_pic_invalidation: bool,
    /// HEVC marker present.
    pub hevc: bool,
    /// AV1 marker present.
    pub av1: bool,
    /// `surround-params` values in order.
    pub surround_params: Vec<String>,
}

/// Parses a DESCRIBE body.
pub fn parse_describe(body: &str) -> Result<Describe> {
    let mut d = Describe::default();
    let mut seen = 0;
    for line in body.lines() {
        let line = line.trim_end_matches('\r');
        let num = |v: &str| v.trim().parse::<u32>().map_err(|_| Error::malformed("DESCRIBE: bad number"));
        if let Some(v) = line.strip_prefix("a=x-ss-general.featureFlags:") {
            d.feature_flags = num(v)?;
            seen |= 1;
        } else if let Some(v) = line.strip_prefix("a=x-ss-general.encryptionSupported:") {
            d.encryption_supported = num(v)?;
            seen |= 2;
        } else if let Some(v) = line.strip_prefix("a=x-ss-general.encryptionRequested:") {
            d.encryption_requested = num(v)?;
            seen |= 4;
        } else if line.starts_with("a=x-nv-video[0].refPicInvalidation:1") {
            d.ref_pic_invalidation = true;
        } else if line.starts_with("sprop-parameter-sets=AAAAAU") {
            d.hevc = true;
        } else if line.starts_with("a=rtpmap:98 AV1/90000") {
            d.av1 = true;
        } else if let Some(v) = line.strip_prefix("a=fmtp:97 surround-params=") {
            if d.surround_params.len() < 16 {
                d.surround_params.push(v.trim().to_owned());
            }
        }
    }
    if seen != 7 {
        return Err(Error::malformed("DESCRIBE: missing x-ss-general attributes"));
    }
    Ok(d)
}

/// Extracts `server_port=N` from a SETUP `Transport` header.
pub fn parse_server_port(transport: &str) -> Result<u16> {
    transport
        .split(';')
        .find_map(|p| p.trim().strip_prefix("server_port="))
        .and_then(|v| v.split('-').next())
        .and_then(|v| v.trim().parse().ok())
        .ok_or_else(|| Error::malformed("SETUP: no server_port in Transport"))
}

/// Codec selection for `x-nv-vqos[0].bitStreamFormat`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Codec {
    /// H.264.
    H264,
    /// HEVC.
    Hevc,
    /// AV1.
    Av1,
}

impl Codec {
    /// Wire value.
    pub const fn bitstream_format(self) -> u32 {
        match self {
            Self::H264 => 0,
            Self::Hevc => 1,
            Self::Av1 => 2,
        }
    }

    /// Lower-case name.
    pub const fn name(self) -> &'static str {
        match self {
            Self::H264 => "h264",
            Self::Hevc => "hevc",
            Self::Av1 => "av1",
        }
    }
}

/// Stream parameters sent in ANNOUNCE ([02 §5]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AnnounceParams {
    /// Width.
    pub width: u32,
    /// Height.
    pub height: u32,
    /// FPS.
    pub fps: u32,
    /// Video packet size `S` (header + payload, without RTP).
    pub packet_size: u32,
    /// Bitrate, kbit/s.
    pub bitrate_kbps: u32,
    /// Codec.
    pub codec: Codec,
    /// 10-bit / HDR.
    pub hdr: bool,
    /// Minimum parity packets per FEC block.
    pub min_fec_packets: u32,
    /// Audio channels (2, 6 or 8).
    pub audio_channels: u32,
    /// Encryption bits to enable.
    pub encryption_enabled: u32,
    /// Audio packet duration (ms).
    pub audio_packet_ms: u32,
    /// Max reference frames (0 = encoder default).
    pub max_ref_frames: u32,
    /// `x-ml-general.featureFlags` (see [`ML_FEATURE_SESSION_ID_V1`]).
    pub ml_feature_flags: u32,
}

/// `x-ml-general.featureFlags` bit "session id v1" ([02 §6]; value settled in resolutions.md R-3).
pub const ML_FEATURE_SESSION_ID_V1: u32 = 0x02;

/// Builds the ANNOUNCE body. Errors if it would not fit the host's buffer.
pub fn build_announce(p: &AnnounceParams) -> Result<String> {
    if p.width == 0 || p.height == 0 || p.fps == 0 || p.bitrate_kbps == 0 || p.packet_size < 64 {
        return Err(Error::invalid_argument("ANNOUNCE: zero width/height/fps/bitrate or tiny packet size"));
    }
    let mask = match p.audio_channels {
        2 => 3,
        6 => 63,
        8 => 1599,
        _ => return Err(Error::invalid_argument("audio channels must be 2, 6 or 8")),
    };
    let lines = [
        "v=0".to_owned(),
        "s=DeskStream".to_owned(),
        format!("a=x-nv-video[0].clientViewportWd:{}", p.width),
        format!("a=x-nv-video[0].clientViewportHt:{}", p.height),
        format!("a=x-nv-video[0].maxFPS:{}", p.fps),
        format!("a=x-nv-video[0].packetSize:{}", p.packet_size),
        format!("a=x-nv-vqos[0].bw.maximumBitrateKbps:{}", p.bitrate_kbps),
        format!("a=x-ml-video.configuredBitrateKbps:{}", p.bitrate_kbps),
        "a=x-nv-video[0].videoEncoderSlicesPerFrame:1".to_owned(),
        format!("a=x-nv-video[0].maxNumReferenceFrames:{}", p.max_ref_frames),
        "a=x-nv-video[0].encoderCscMode:2".to_owned(),
        format!("a=x-nv-vqos[0].bitStreamFormat:{}", p.codec.bitstream_format()),
        format!("a=x-nv-video[0].dynamicRangeMode:{}", u32::from(p.hdr)),
        "a=x-ss-video[0].chromaSamplingType:0".to_owned(),
        format!("a=x-nv-vqos[0].fec.minRequiredFecPackets:{}", p.min_fec_packets),
        format!("a=x-nv-audio.surround.numChannels:{}", p.audio_channels),
        format!("a=x-nv-audio.surround.channelMask:{mask}"),
        "a=x-nv-audio.surround.AudioQuality:1".to_owned(),
        format!("a=x-nv-aqos.packetDuration:{}", p.audio_packet_ms),
        "a=x-nv-general.useReliableUdp:13".to_owned(),
        format!("a=x-ss-general.encryptionEnabled:{}", p.encryption_enabled),
        format!("a=x-ml-general.featureFlags:{}", p.ml_feature_flags),
    ];
    let mut body = lines.join("\r\n");
    body.push_str("\r\n");
    // Leave room for the request line and headers (~150 bytes).
    if body.len() > MAX_ENCRYPTED_REQUEST_LEN - 200 {
        return Err(Error::too_large("ANNOUNCE body too large"));
    }
    Ok(body)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn request_format() {
        let r = build_request(Step::Options, "10.0.0.1", 48010, 1, "");
        assert_eq!(r.to_bytes(), b"OPTIONS rtsp://10.0.0.1:48010 RTSP/1.0\r\nCSeq: 1\r\nHost: 10.0.0.1\r\n\r\n");
        let a = build_request(Step::Announce, "h", 1, 6, "abc");
        let s = String::from_utf8(a.to_bytes()).unwrap();
        assert!(s.contains("Content-length: 3\r\n\r\nabc"));
        assert_eq!(base_url("::1", 5), "rtsp://[::1]:5");
    }

    #[test]
    fn response_parse() {
        let r = parse_response(b"RTSP/1.0 200 OK\r\nCSeq: 4\r\nTransport: server_port=47998\r\nX-SS-Ping-Payload: 0123456789ABCDEF\r\n\r\n").unwrap();
        assert_eq!(r.cseq(), Some(4));
        assert_eq!(parse_server_port(r.header("transport").unwrap()).unwrap(), 47998);
        assert!(parse_response(b"HTTP/1.1 200 OK\r\n\r\n").is_err());
        assert!(parse_response(b"").is_err());
        assert!(parse_server_port("unicast").is_err());
    }

    #[test]
    fn describe_parse() {
        let body = "a=x-ss-general.featureFlags:3\na=x-ss-general.encryptionSupported:5\na=x-ss-general.encryptionRequested:1\nsprop-parameter-sets=AAAAAU\na=fmtp:97 surround-params=21101\n";
        let d = parse_describe(body).unwrap();
        assert_eq!((d.feature_flags, d.encryption_supported, d.encryption_requested), (3, 5, 1));
        assert!(d.hevc && !d.av1 && !d.ref_pic_invalidation);
        assert_eq!(d.surround_params, vec!["21101"]);
        assert!(parse_describe("a=x-ss-general.featureFlags:x\n").is_err());
        assert!(parse_describe("").is_err());
    }

    #[test]
    fn encrypted_roundtrip() {
        let key = GcmKey::new(&[1; 16]).unwrap();
        let enc = encrypt_message(&key, 7, b"OPTIONS x RTSP/1.0\r\n\r\n").unwrap();
        let h = parse_encrypted_header(&enc).unwrap();
        assert_eq!((h.len, h.seq), (22, 7));
        // Host-direction decrypt must fail on a client-direction message (nonce separation).
        assert!(decrypt_message(&key, &enc).is_err());
        assert!(parse_encrypted_header(&[0; 24]).is_err());
        assert!(encrypt_message(&key, 1, &[0; 3000]).is_err());
    }

    #[test]
    fn announce_fits() {
        let p = AnnounceParams {
            width: 3840,
            height: 2160,
            fps: 120,
            packet_size: 1392,
            bitrate_kbps: 150_000,
            codec: Codec::Hevc,
            hdr: true,
            min_fec_packets: 2,
            audio_channels: 8,
            encryption_enabled: 7,
            audio_packet_ms: 5,
            max_ref_frames: 0,
            ml_feature_flags: ML_FEATURE_SESSION_ID_V1,
        };
        let b = build_announce(&p).unwrap();
        assert!(b.contains("a=x-nv-vqos[0].bitStreamFormat:1\r\n"));
        assert!(build_announce(&AnnounceParams { audio_channels: 3, ..p.clone() }).is_err());
        assert!(build_announce(&AnnounceParams { width: 0, ..p }).is_err());
    }
}
