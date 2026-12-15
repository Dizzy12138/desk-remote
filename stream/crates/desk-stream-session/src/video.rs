//! The dedicated video receive thread: blocking UDP receive straight into the reassembler's
//! pool, pings ([03 §V-2]), loss recovery and AU delivery.

use std::net::{SocketAddr, UdpSocket};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{Receiver, Sender};
use std::sync::Arc;
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use desk_stream_proto::recovery::{Action, Recovery};
use desk_stream_proto::rtsp::Codec;
use desk_stream_proto::video::{Config, Event, Reassembler};
use desk_stream_proto::{Error, ErrorCode, Result};

use crate::events::{Handler, Stage, VideoFrame};
use crate::io_err;
use crate::session::{Command, Shared};

/// Ping every 500 ms until video flows, then every 5 s as a NAT keep-alive.
const PING_FAST: Duration = Duration::from_millis(500);
const PING_SLOW: Duration = Duration::from_secs(5);
const RECV_TIMEOUT: Duration = Duration::from_millis(20);
/// Requested receive buffer (spec recommends ≥ 4 MiB, 8 MiB at 4K).
pub const RECV_BUFFER: usize = 8 * 1024 * 1024;

/// Live counters shared with the stats reporter.
#[derive(Debug, Default)]
pub struct VideoCounters {
    pub packets: AtomicU64,
    pub invalid: AtomicU64,
    pub recovered: AtomicU64,
    pub missing: AtomicU64,
    pub frames: AtomicU64,
    pub frames_lost: AtomicU64,
    pub frames_dropped: AtomicU64,
    pub au_bytes: AtomicU64,
    pub video_bytes: AtomicU64,
    /// Milliseconds since start of the last datagram (0 = none yet).
    pub last_packet_ms: AtomicU64,
}

/// Builds the ping datagram: payload string ‖ u32 BE counter ([03 §V-2], resolutions R-7).
pub fn ping_packet(payload: &str, seq: u32) -> Vec<u8> {
    let mut p = Vec::with_capacity(payload.len() + 4);
    p.extend_from_slice(payload.as_bytes());
    p.extend_from_slice(&seq.to_be_bytes());
    p
}

/// Binds a UDP socket for a stream with a large receive buffer.
pub fn bind_socket(peer: SocketAddr, recv_buffer: usize) -> Result<UdpSocket> {
    let domain = if peer.is_ipv6() { socket2::Domain::IPV6 } else { socket2::Domain::IPV4 };
    let s = socket2::Socket::new(domain, socket2::Type::DGRAM, Some(socket2::Protocol::UDP))
        .map_err(|e| io_err(&e, "UDP socket"))?;
    // Best effort: the OS may clamp it (Linux: net.core.rmem_max).
    let _ = s.set_recv_buffer_size(recv_buffer);
    let any: SocketAddr = if peer.is_ipv6() { "[::]:0".parse() } else { "0.0.0.0:0".parse() }
        .map_err(|_| Error::new(ErrorCode::Internal, "addr"))?;
    s.bind(&any.into()).map_err(|e| io_err(&e, "UDP bind"))?;
    Ok(s.into())
}

#[derive(Debug)]
pub struct VideoParams {
    pub socket: UdpSocket,
    pub host: SocketAddr,
    pub ping_payload: String,
    pub packet_size: usize,
    pub key: Option<[u8; 16]>,
    pub codec: Codec,
    pub rfi_supported: bool,
}

/// Starts the receive thread.
pub fn spawn(
    p: VideoParams,
    handler: Arc<dyn Handler>,
    shared: Arc<Shared>,
    counters: Arc<VideoCounters>,
    commands: Sender<Command>,
    decode_failures: Receiver<u32>,
    stop: Arc<AtomicBool>,
) -> Result<JoinHandle<()>> {
    let mut reasm = Reassembler::new(Config::new(p.packet_size, p.key))?;
    p.socket.set_read_timeout(Some(RECV_TIMEOUT)).map_err(|e| io_err(&e, "UDP timeout"))?;
    std::thread::Builder::new()
        .name("desk-stream-video".into())
        .spawn(move || run(&p, &mut reasm, &*handler, &shared, &counters, &commands, &decode_failures, &stop))
        .map_err(|e| io_err(&e, "spawn video thread"))
}

#[allow(clippy::too_many_arguments)]
fn run(
    p: &VideoParams,
    reasm: &mut Reassembler,
    handler: &dyn Handler,
    shared: &Shared,
    counters: &VideoCounters,
    commands: &Sender<Command>,
    decode_failures: &Receiver<u32>,
    stop: &AtomicBool,
) {
    let mut recovery = Recovery::new(p.rfi_supported);
    let mut ping_seq = 1u32;
    let mut last_ping: Option<Instant> = None;
    let mut got_packet = false;
    let mut got_au = false;
    let send_action = |a: Action| {
        let cmd = match a {
            Action::RequestIdr => Command::RequestIdr,
            Action::InvalidateRefFrames { first, last } => Command::InvalidateRefFrames { first, last },
        };
        let _ = commands.send(cmd);
    };
    while !stop.load(Ordering::Relaxed) {
        let interval = if got_packet { PING_SLOW } else { PING_FAST };
        if last_ping.is_none_or(|t| t.elapsed() >= interval) {
            let _ = p.socket.send_to(&ping_packet(&p.ping_payload, ping_seq), p.host);
            ping_seq = ping_seq.wrapping_add(1);
            last_ping = Some(Instant::now());
        }
        let received = match p.socket.recv_from(reasm.recv_buffer()) {
            Ok((n, from)) if from.ip() == p.host.ip() => Some(n),
            Ok(_) => None, // not from the host: ignore without touching the pool
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut | std::io::ErrorKind::Interrupted
                ) =>
            {
                None
            }
            Err(_) => {
                // ICMP port unreachable surfaces as ConnectionReset on some platforms; keep going.
                std::thread::sleep(RECV_TIMEOUT);
                None
            }
        };
        let now_ms = shared.elapsed_ms();
        let mut deliver = |ev: Event<'_>, recovery: &mut Recovery| match ev {
            Event::Frame(au) => {
                let (ok, action) = recovery.on_frame(au.frame_index, au.frame_type, now_ms);
                if let Some(a) = action {
                    send_action(a);
                }
                if ok {
                    counters.au_bytes.fetch_add(au.data.len() as u64, Ordering::Relaxed);
                    let received = shared.elapsed();
                    let frame = VideoFrame {
                        codec: p.codec,
                        frame_index: au.frame_index,
                        is_idr: au.is_idr(),
                        frame_type: au.frame_type,
                        rtp_timestamp: au.timestamp,
                        host_latency: Duration::from_micros(u64::from(au.host_latency_100us) * 100),
                        received,
                        received_ns: shared.to_clock_ns(received),
                        data: au.data,
                    };
                    if !got_au {
                        got_au = true;
                        shared.stage(handler, Stage::FirstAu);
                    }
                    handler.on_video_au(&frame);
                } else {
                    counters.frames_dropped.store(recovery.dropped_frames(), Ordering::Relaxed);
                }
            }
            Event::FramesLost { first, last } => {
                if let Some(a) = recovery.on_frames_lost(first, last, now_ms) {
                    send_action(a);
                }
            }
        };
        if let Some(n) = received {
            if !got_packet {
                got_packet = true;
                shared.stage(handler, Stage::FirstPacket);
            }
            counters.last_packet_ms.store(now_ms.max(1), Ordering::Relaxed);
            reasm.ingest(n, now_ms, |ev| deliver(ev, &mut recovery));
        } else {
            reasm.poll(now_ms, |ev| deliver(ev, &mut recovery));
        }
        // Decoder failures reported by the platform layer go through the same policy.
        while let Ok(frame) = decode_failures.try_recv() {
            if let Some(a) = recovery.on_decode_failure(frame, now_ms) {
                send_action(a);
            }
        }
        if let Some(a) = recovery.poll(now_ms) {
            send_action(a);
        }
        let c = reasm.counters();
        counters.packets.store(c.packets, Ordering::Relaxed);
        counters.invalid.store(c.invalid, Ordering::Relaxed);
        counters.recovered.store(c.recovered, Ordering::Relaxed);
        counters.missing.store(c.missing(), Ordering::Relaxed);
        counters.frames.store(c.frames, Ordering::Relaxed);
        counters.frames_lost.store(c.frames_lost, Ordering::Relaxed);
        counters.video_bytes.store(c.bytes, Ordering::Relaxed);
        counters.frames_dropped.store(recovery.dropped_frames(), Ordering::Relaxed);
    }
}
