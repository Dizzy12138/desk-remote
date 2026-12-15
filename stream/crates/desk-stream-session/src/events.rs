//! Configuration, callbacks and the values passed through them.

use std::time::Duration;

use desk_stream_proto::identity::ClientIdentity;
use desk_stream_proto::rtsp::Codec;
use desk_stream_proto::Error;

/// Everything needed to start a stream.
#[derive(Debug, Clone)]
pub struct SessionConfig {
    /// Host address (IP literal or name).
    pub host: String,
    /// nvhttp base port `P` (default 47989).
    pub http_port: u16,
    /// HTTPS port (0 → `http_port - 5`).
    pub https_port: u16,
    /// Pinned SHA-256 of the host certificate, from pairing.
    pub server_fingerprint: [u8; 32],
    /// Our identity.
    pub identity: ClientIdentity,
    /// App id to launch; `None` → the first app in `applist`.
    pub app_id: Option<u32>,
    /// Encoded stream width.
    pub width: u32,
    /// Encoded stream height.
    pub height: u32,
    /// Frames per second.
    pub fps: u32,
    /// Video bitrate (kbit/s).
    pub bitrate_kbps: u32,
    /// Codec preference, best first. The first one the host advertises is used.
    pub codecs: Vec<Codec>,
    /// Video packet size `S` (1392 on a LAN).
    pub packet_size: u32,
    /// Minimum FEC parity packets per block.
    pub min_fec_packets: u32,
    /// Ask for 10-bit / HDR (phase 1; phase 0 always streams SDR).
    pub hdr: bool,
    /// Audio channels (2, 6, 8). Phase 0 receives and discards audio.
    pub audio_channels: u32,
    /// Also play audio on the host.
    pub local_audio: bool,
    /// Let the host change its display mode to match.
    pub sops: bool,
    /// Attach to a running app with `/resume` instead of failing.
    pub resume_running_app: bool,
    /// End the session if no video arrives for this long.
    pub video_timeout: Duration,
}

impl SessionConfig {
    /// Defaults for a paired host: 1920x1080@60, 20 Mbit/s, HEVC then H.264.
    pub fn new(host: &str, identity: ClientIdentity, server_fingerprint: [u8; 32]) -> Self {
        Self {
            host: host.to_owned(),
            http_port: crate::host::DEFAULT_HTTP_PORT,
            https_port: 0,
            server_fingerprint,
            identity,
            app_id: None,
            width: 1920,
            height: 1080,
            fps: 60,
            bitrate_kbps: 20_000,
            codecs: vec![Codec::Hevc, Codec::H264],
            packet_size: 1392,
            min_fec_packets: 2,
            hdr: false,
            audio_channels: 2,
            local_audio: false,
            sops: false,
            resume_running_app: true,
            video_timeout: Duration::from_secs(10),
        }
    }
}

/// Connection stages, reported once each in this order (`DESK-TIMING`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(i32)]
pub enum Stage {
    /// TCP connection to the host's HTTPS port established.
    Network = 1,
    /// Pinned mutual-TLS `serverinfo` confirmed we are paired.
    Paired = 2,
    /// `/launch` or `/resume` succeeded.
    Launched = 3,
    /// RTSP handshake finished (PLAY answered).
    Rtsp = 4,
    /// Control stream (ENet) connected.
    Control = 5,
    /// First video datagram received.
    FirstPacket = 6,
    /// First complete access unit delivered.
    FirstAu = 7,
}

impl Stage {
    /// Stable lower-case name.
    pub const fn name(self) -> &'static str {
        match self {
            Self::Network => "network",
            Self::Paired => "paired",
            Self::Launched => "launched",
            Self::Rtsp => "rtsp",
            Self::Control => "control",
            Self::FirstPacket => "first_packet",
            Self::FirstAu => "first_au",
        }
    }
}

/// One stage event; `elapsed` is measured on a monotonic clock from `Session::start`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StageEvent {
    /// Stage.
    pub stage: Stage,
    /// Time since start.
    pub elapsed: Duration,
    /// When it happened on the core clock ([`crate::clock::now_ns`]).
    pub at_ns: u64,
}

/// A complete access unit handed to the decoder.
#[derive(Debug)]
pub struct VideoFrame<'a> {
    /// Codec of the stream.
    pub codec: Codec,
    /// Host frame index (+1 per frame).
    pub frame_index: u32,
    /// IDR (decoder refresh point).
    pub is_idr: bool,
    /// Raw `frameType` (1 P, 2 IDR, 5 after RFI).
    pub frame_type: u8,
    /// RTP timestamp, 90 kHz host clock.
    pub rtp_timestamp: u32,
    /// Host capture-to-send latency (0 = unknown).
    pub host_latency: Duration,
    /// When the AU completed, monotonic since start.
    pub received: Duration,
    /// When the AU completed on the core clock ([`crate::clock::now_ns`]).
    pub received_ns: u64,
    /// Annex-B (H.264/HEVC) or OBU (AV1) bytes, valid only during the callback.
    pub data: &'a [u8],
}

/// Statistics snapshot (counters are totals since start; rates cover the last interval).
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Stats {
    /// Time since start.
    pub elapsed: Duration,
    /// Video datagrams received.
    pub packets_received: u64,
    /// Video datagrams rejected (malformed, failed authentication).
    pub packets_invalid: u64,
    /// Data shards rebuilt by FEC.
    pub packets_recovered: u64,
    /// Shards that never arrived (estimated from RTP sequence gaps).
    pub packets_lost: u64,
    /// Access units delivered to the decoder.
    pub frames_delivered: u64,
    /// Frames the host sent that could not be rebuilt.
    pub frames_lost: u64,
    /// Complete frames withheld while waiting for an IDR/RFI after a loss.
    pub frames_dropped: u64,
    /// IDR requests sent.
    pub idr_requests: u64,
    /// RFI requests sent.
    pub rfi_requests: u64,
    /// Bytes of delivered access units.
    pub au_bytes: u64,
    /// Video datagram bytes.
    pub video_bytes: u64,
    /// Audio datagrams received (phase 0 discards them).
    pub audio_packets: u64,
    /// Delivered frames per second over the last interval.
    pub fps: f64,
    /// Received video bitrate over the last interval (kbit/s, datagram bytes).
    pub bitrate_kbps: f64,
    /// ENet round-trip time.
    pub rtt_ms: u32,
    /// Session start on the core clock ([`crate::clock::now_ns`]).
    pub start_ns: u64,
    /// Decoder failures reported by the platform layer (`Session::report_decode_failure`).
    pub decode_failures: u64,
}

/// Why a session ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Termination {
    /// `stop()` was called.
    Stopped,
    /// The host ended the stream gracefully (app exited or host shutting down).
    HostEnded {
        /// Reason code from the termination message (`0x80030023` graceful).
        reason: u32,
    },
    /// The control stream disconnected without a termination message.
    ConnectionLost,
    /// No video for `video_timeout`.
    VideoTimeout,
    /// Setup or streaming failed.
    Failed(Error),
}

impl Termination {
    /// Stable numeric reason for the C ABI.
    pub fn code(&self) -> i32 {
        match self {
            Self::Stopped => 0,
            Self::HostEnded { .. } => 1,
            Self::ConnectionLost => 2,
            Self::VideoTimeout => 3,
            Self::Failed(_) => 4,
        }
    }
}

/// Receiver of session events. Called on core threads; implementations must not block.
///
/// - `on_video_au`: on the video receive thread.
/// - `on_stage`: on the session thread, except `FirstPacket`/`FirstAu` (video thread).
/// - `on_stats`, `on_terminated`: on the session thread. `on_terminated` is called exactly once.
pub trait Handler: Send + Sync + 'static {
    /// A complete access unit.
    fn on_video_au(&self, frame: &VideoFrame<'_>);
    /// A connection stage was reached.
    fn on_stage(&self, event: StageEvent);
    /// Periodic statistics (about once per second).
    fn on_stats(&self, stats: &Stats);
    /// The session ended.
    fn on_terminated(&self, reason: &Termination);
}
