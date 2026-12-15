//! Session orchestration: launch → RTSP → control + video threads → teardown.

use std::net::{SocketAddr, UdpSocket};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicU8, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use desk_stream_proto::control::{ClientMessage, ControlCipher, HostMessage};
use desk_stream_proto::nvhttp::{parse_rtsp_url, LaunchParams, ServerInfo};
use desk_stream_proto::rtsp::{self, AnnounceParams, Codec, Describe, Step, ML_FEATURE_SESSION_ID_V1};
use desk_stream_proto::{Error, ErrorCode, Result};
use ring::rand::{SecureRandom, SystemRandom};
use rusty_enet as enet;

use crate::clock;
use crate::events::{Handler, SessionConfig, Stage, StageEvent, Stats, Termination};
use crate::host::HostClient;
use crate::io_err;
use crate::rtsp::RtspClient;
use crate::video::{self, VideoCounters, VideoParams};

/// Keep-alive period for control pings ([05 §C-5]: 100–500 ms).
const CONTROL_PING: Duration = Duration::from_millis(100);
const CONTROL_CONNECT_TIMEOUT: Duration = Duration::from_secs(5);
const STATS_PERIOD: Duration = Duration::from_secs(1);
const AUDIO_PING_FAST: Duration = Duration::from_millis(500);
const AUDIO_PING_SLOW: Duration = Duration::from_secs(5);
/// Retries of `/resume` + RTSP when another client's pending launch is in the way ([01 §6.6]).
const RTSP_ATTEMPTS: u32 = 3;

/// Commands to the session (control) thread.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Command {
    /// Send a Request-IDR.
    RequestIdr,
    /// Send an RFI.
    InvalidateRefFrames { first: u32, last: u32 },
    /// Stop; `quit_app` also sends `/cancel`.
    Stop { quit_app: bool },
}

/// State shared by the session's threads.
#[derive(Debug)]
pub struct Shared {
    start: Instant,
    start_ns: u64,
    stages: AtomicU8,
}

impl Shared {
    fn new(start: Instant) -> Self {
        Self { start, start_ns: clock::to_ns(start), stages: AtomicU8::new(0) }
    }

    /// Session start on the core clock.
    pub fn start_ns(&self) -> u64 {
        self.start_ns
    }

    /// Converts a time since start to the core clock.
    pub fn to_clock_ns(&self, since_start: Duration) -> u64 {
        self.start_ns.saturating_add(u64::try_from(since_start.as_nanos()).unwrap_or(u64::MAX))
    }

    /// Monotonic time since start.
    pub fn elapsed(&self) -> Duration {
        self.start.elapsed()
    }

    /// Milliseconds since start.
    pub fn elapsed_ms(&self) -> u64 {
        u64::try_from(self.start.elapsed().as_millis()).unwrap_or(u64::MAX)
    }

    /// Reports a stage once.
    pub fn stage(&self, handler: &dyn Handler, stage: Stage) {
        let bit = 1u8 << ((stage as u8) & 7);
        if self.stages.fetch_or(bit, Ordering::AcqRel) & bit == 0 {
            let elapsed = self.elapsed();
            handler.on_stage(StageEvent { stage, elapsed, at_ns: self.to_clock_ns(elapsed) });
        }
    }
}

/// Live counters readable at any time ([`Session::stats`]).
#[derive(Debug, Default)]
pub struct Live {
    /// Video thread counters, set once streaming starts.
    video: OnceLock<Arc<VideoCounters>>,
    idr_requests: AtomicU64,
    rfi_requests: AtomicU64,
    audio_packets: AtomicU64,
    rtt_ms: AtomicU32,
    /// Rates of the last stats interval (`f64` bits).
    fps_bits: AtomicU64,
    kbps_bits: AtomicU64,
    decode_failures: AtomicU64,
}

impl Live {
    fn stats(&self, shared: &Shared) -> Stats {
        let ld = |a: &AtomicU64| a.load(Ordering::Relaxed);
        let mut s = Stats {
            elapsed: shared.elapsed(),
            idr_requests: ld(&self.idr_requests),
            rfi_requests: ld(&self.rfi_requests),
            audio_packets: ld(&self.audio_packets),
            fps: f64::from_bits(ld(&self.fps_bits)),
            bitrate_kbps: f64::from_bits(ld(&self.kbps_bits)),
            rtt_ms: self.rtt_ms.load(Ordering::Relaxed),
            start_ns: shared.start_ns(),
            decode_failures: ld(&self.decode_failures),
            ..Stats::default()
        };
        if let Some(vc) = self.video.get() {
            let frames = ld(&vc.frames);
            let dropped = ld(&vc.frames_dropped);
            s.packets_received = ld(&vc.packets);
            s.packets_invalid = ld(&vc.invalid);
            s.packets_recovered = ld(&vc.recovered);
            s.packets_lost = ld(&vc.missing);
            s.frames_delivered = frames.saturating_sub(dropped);
            s.frames_lost = ld(&vc.frames_lost);
            s.frames_dropped = dropped;
            s.au_bytes = ld(&vc.au_bytes);
            s.video_bytes = ld(&vc.video_bytes);
        }
        s
    }
}

/// Reads a session's statistics independently of the [`Session`] value.
#[derive(Debug, Clone)]
pub struct StatsSource {
    shared: Arc<Shared>,
    live: Arc<Live>,
}

impl StatsSource {
    /// Same as [`Session::stats`].
    pub fn stats(&self) -> Stats {
        self.live.stats(&self.shared)
    }
}

/// A running stream. Dropping it stops the stream (keeping the host app running).
#[derive(Debug)]
pub struct Session {
    commands: Sender<Command>,
    decode_failures: Sender<u32>,
    thread: Option<JoinHandle<()>>,
    stop_flag: Arc<AtomicBool>,
    shared: Arc<Shared>,
    live: Arc<Live>,
}

impl Session {
    /// Starts a session. Returns at once; progress arrives through `handler`.
    pub fn start(config: SessionConfig, handler: Arc<dyn Handler>) -> Result<Self> {
        validate(&config)?;
        let _ = clock::epoch(); // fix the clock's epoch no later than the session start
        let start = Instant::now();
        let (tx, rx) = mpsc::channel();
        let (decode_tx, decode_rx) = mpsc::channel();
        let stop_flag = Arc::new(AtomicBool::new(false));
        let shared = Arc::new(Shared::new(start));
        let live = Arc::new(Live::default());
        let ctx = Ctx {
            shared: Arc::clone(&shared),
            handler,
            commands_tx: tx.clone(),
            stop_flag: Arc::clone(&stop_flag),
            live: Arc::clone(&live),
            decode_failures: Mutex::new(Some(decode_rx)),
        };
        let thread = std::thread::Builder::new()
            .name("desk-stream-session".into())
            .spawn(move || {
                let reason = run(&config, &ctx, &rx);
                ctx.stop_flag.store(true, Ordering::SeqCst);
                ctx.handler.on_terminated(&reason);
            })
            .map_err(|e| io_err(&e, "spawn session thread"))?;
        Ok(Self { commands: tx, decode_failures: decode_tx, thread: Some(thread), stop_flag, shared, live })
    }

    /// Asks the host for an IDR frame.
    pub fn request_idr(&self) {
        let _ = self.commands.send(Command::RequestIdr);
    }

    /// The platform decoder failed on `frame_index`. The video thread feeds it to the loss
    /// recovery policy, which sends an RFI or an IDR request and withholds frames until the
    /// stream is decodable again.
    pub fn report_decode_failure(&self, frame_index: u32) {
        self.live.decode_failures.fetch_add(1, Ordering::Relaxed);
        let _ = self.decode_failures.send(frame_index);
    }

    /// A statistics snapshot: counters are live, rates cover the last one-second interval.
    pub fn stats(&self) -> Stats {
        self.live.stats(&self.shared)
    }

    /// A handle that keeps reading this session's statistics, also after it stopped.
    pub fn stats_source(&self) -> StatsSource {
        StatsSource { shared: Arc::clone(&self.shared), live: Arc::clone(&self.live) }
    }

    /// Stops the session and waits for its threads (at most a few hundred ms, plus `/cancel`
    /// when `quit_app`). Safe to call more than once. When called from inside a callback it
    /// only signals the stop and returns without waiting.
    pub fn stop(&mut self, quit_app: bool) {
        let _ = self.commands.send(Command::Stop { quit_app });
        self.stop_flag.store(true, Ordering::SeqCst);
        if let Some(t) = self.thread.take() {
            if t.thread().id() == std::thread::current().id() || is_core_thread() {
                return;
            }
            let _ = t.join();
        }
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        self.stop(false);
    }
}

fn is_core_thread() -> bool {
    std::thread::current().name().is_some_and(|n| n.starts_with("desk-stream-"))
}

fn validate(c: &SessionConfig) -> Result<()> {
    let bad = |m: &'static str| Err(Error::invalid_argument(m));
    if c.width == 0 || c.height == 0 || c.width > 7680 || c.height > 4320 || c.width % 2 != 0 || c.height % 2 != 0 {
        return bad("width/height must be even and within 2..=7680x4320");
    }
    if !(1..=240).contains(&c.fps) {
        return bad("fps must be 1..=240");
    }
    if !(500..=500_000).contains(&c.bitrate_kbps) {
        return bad("bitrate must be 500..=500000 kbit/s");
    }
    if !(256..=1392).contains(&c.packet_size) {
        return bad("packet size must be 256..=1392");
    }
    if c.codecs.is_empty() {
        return bad("at least one codec is required");
    }
    if ![2, 6, 8].contains(&c.audio_channels) {
        return bad("audio channels must be 2, 6 or 8");
    }
    Ok(())
}

struct Ctx {
    shared: Arc<Shared>,
    handler: Arc<dyn Handler>,
    commands_tx: Sender<Command>,
    stop_flag: Arc<AtomicBool>,
    live: Arc<Live>,
    /// Handed to the video thread when streaming starts.
    decode_failures: Mutex<Option<Receiver<u32>>>,
}

impl Ctx {
    fn stopped(&self) -> bool {
        self.stop_flag.load(Ordering::SeqCst)
    }
    fn check_stop(&self) -> Result<()> {
        if self.stopped() {
            Err(Error::new(ErrorCode::Cancelled, "stopped during setup"))
        } else {
            Ok(())
        }
    }
}

/// Everything negotiated during setup.
struct Negotiated {
    rikey: [u8; 16],
    rtsp_host: SocketAddr,
    describe: Describe,
    codec: Codec,
    ping_payload: String,
    connect_data: u32,
    video_port: u16,
    audio_port: u16,
    control_port: u16,
    video_socket: Option<UdpSocket>,
    audio_socket: UdpSocket,
}

fn run(cfg: &SessionConfig, ctx: &Ctx, rx: &Receiver<Command>) -> Termination {
    let host = match HostClient::new(&cfg.identity, &cfg.host, cfg.http_port, cfg.https_port, cfg.server_fingerprint) {
        Ok(h) => h,
        Err(e) => return Termination::Failed(e),
    };
    let mut quit_app = false;
    let result = setup_and_stream(cfg, ctx, rx, &host, &mut quit_app);
    if quit_app {
        // `/cancel` ends every session on the host and quits the app ([01 §6.5]).
        let _ = host.cancel();
    }
    match result {
        Ok(t) => t,
        Err(e) if e.code() == ErrorCode::Cancelled => Termination::Stopped,
        Err(e) => Termination::Failed(e),
    }
}

fn setup_and_stream(
    cfg: &SessionConfig,
    ctx: &Ctx,
    rx: &Receiver<Command>,
    host: &HostClient,
    quit_app: &mut bool,
) -> Result<Termination> {
    let handler = &*ctx.handler;
    // Network + paired: one pinned mutual-TLS serverinfo.
    let info = host.serverinfo_with(&mut || ctx.shared.stage(handler, Stage::Network))?;
    if !info.pair_status {
        return Err(Error::new(ErrorCode::NotPaired, "host reports this client as not paired"));
    }
    ctx.shared.stage(handler, Stage::Paired);
    ctx.check_stop()?;

    let mut last_err = None;
    for attempt in 0..RTSP_ATTEMPTS {
        ctx.check_stop()?;
        match negotiate(cfg, ctx, host, &info, attempt > 0) {
            Ok(n) => return stream(cfg, ctx, rx, n, quit_app),
            Err(e) if e.code() == ErrorCode::Rtsp && attempt + 1 < RTSP_ATTEMPTS => {
                last_err = Some(e);
                std::thread::sleep(Duration::from_millis(1500));
            }
            Err(e) => return Err(e),
        }
    }
    Err(last_err.unwrap_or_else(|| Error::new(ErrorCode::Rtsp, "RTSP failed")))
}

fn launch_params(cfg: &SessionConfig, host: &HostClient, app_id: u32, rikey: [u8; 16], rikey_id: i32) -> LaunchParams {
    LaunchParams {
        app_id,
        ri_key: rikey,
        ri_key_id: rikey_id,
        mode: (cfg.width, cfg.height, cfg.fps),
        local_audio: cfg.local_audio,
        sops: cfg.sops,
        hdr: cfg.hdr,
        surround_audio_info: match cfg.audio_channels {
            6 => 0x003f_0006,
            8 => 0x063f_0008,
            _ => 0x0003_0002,
        },
        unique_id: host.unique_id().to_owned(),
    }
}

fn negotiate(
    cfg: &SessionConfig,
    ctx: &Ctx,
    host: &HostClient,
    info: &ServerInfo,
    force_resume: bool,
) -> Result<Negotiated> {
    let rng = SystemRandom::new();
    let mut rikey = [0u8; 16];
    let mut id = [0u8; 4];
    rng.fill(&mut rikey).map_err(|_| Error::crypto("RNG failed"))?;
    rng.fill(&mut id).map_err(|_| Error::crypto("RNG failed"))?;
    let rikey_id = i32::from_le_bytes(id);

    let running = info.current_game != 0;
    let resume = force_resume || (running && cfg.resume_running_app);
    if running && !cfg.resume_running_app {
        return Err(Error::new(ErrorCode::Busy, "an app is already running on the host"));
    }
    let app_id = match cfg.app_id {
        Some(a) => a,
        None if resume => 0,
        None => {
            host.applist()?.first().map(|a| a.id).ok_or_else(|| Error::new(ErrorCode::HostError, "host has no apps"))?
        }
    };
    let params = launch_params(cfg, host, app_id, rikey, rikey_id);
    let launched = match host.launch(&params, resume) {
        Err(e) if e.code() == ErrorCode::Busy && cfg.resume_running_app => host.launch(&params, true)?,
        r => r?,
    };
    ctx.shared.stage(&*ctx.handler, Stage::Launched);
    ctx.check_stop()?;

    let url = parse_rtsp_url(&launched.session_url)?;
    // Connect RTSP to the address in sessionUrl0; if it is a wildcard use the HTTPS peer.
    let ip = url.host.parse::<std::net::IpAddr>().ok().filter(|ip| !ip.is_unspecified()).unwrap_or(host.addr().ip());
    let rtsp_addr = SocketAddr::new(ip, url.port);
    let mut rtsp = RtspClient::new(rtsp_addr, url.encrypted.then_some(&rikey))?;
    let rhost = ip.to_string();
    let mut cseq = 0u32;
    let mut req = |step: Step, body: &str| {
        cseq += 1;
        let r = rtsp.request(&rtsp::build_request(step, &rhost, url.port, cseq, body))?;
        r.check(&format!("{step:?}"))?;
        Ok::<_, Error>(r)
    };
    req(Step::Options, "")?;
    let describe = rtsp::parse_describe(&req(Step::Describe, "")?.body)?;
    let setup =
        |r: &rtsp::Response| -> Result<u16> { rtsp::parse_server_port(r.header("Transport").unwrap_or_default()) };
    let ra = req(Step::SetupAudio, "")?;
    let audio_port = setup(&ra)?;
    let rv = req(Step::SetupVideo, "")?;
    let video_port = setup(&rv)?;
    let ping_payload = rv
        .header("X-SS-Ping-Payload")
        .or_else(|| ra.header("X-SS-Ping-Payload"))
        .filter(|p| p.len() == 16 && p.bytes().all(|b| b.is_ascii_alphanumeric()))
        .ok_or_else(|| Error::malformed("SETUP: missing or bad X-SS-Ping-Payload"))?
        .to_owned();
    let rc = req(Step::SetupControl, "")?;
    let control_port = setup(&rc)?;
    let connect_data = rc
        .header("X-SS-Connect-Data")
        .and_then(|v| v.trim().parse::<u32>().ok())
        .ok_or_else(|| Error::malformed("SETUP: missing X-SS-Connect-Data"))?;

    let codec = cfg
        .codecs
        .iter()
        .copied()
        .find(|c| match c {
            Codec::H264 => true,
            Codec::Hevc => describe.hevc,
            Codec::Av1 => describe.av1,
        })
        .ok_or_else(|| Error::new(ErrorCode::Unsupported, "none of the requested codecs is offered by the host"))?;
    let required = describe.encryption_requested;
    let offered = describe.encryption_supported;
    if required & !offered != 0 || offered & rtsp::encryption::CONTROL_V2 == 0 {
        return Err(Error::new(ErrorCode::Unsupported, "host encryption flags are inconsistent or lack control v2"));
    }
    let announce = rtsp::build_announce(&AnnounceParams {
        width: cfg.width,
        height: cfg.height,
        fps: cfg.fps,
        packet_size: cfg.packet_size,
        bitrate_kbps: cfg.bitrate_kbps,
        codec,
        hdr: false,
        min_fec_packets: cfg.min_fec_packets,
        audio_channels: cfg.audio_channels,
        // Enable everything offered ([02 §4.2] client policy).
        encryption_enabled: offered,
        audio_packet_ms: 5,
        max_ref_frames: 0,
        ml_feature_flags: ML_FEATURE_SESSION_ID_V1,
    })?;
    // Sockets exist before ANNOUNCE so pings can follow its response immediately.
    let video_socket = video::bind_socket(rtsp_addr, video::RECV_BUFFER)?;
    let audio_socket = video::bind_socket(rtsp_addr, 256 * 1024)?;
    req(Step::Announce, &announce)?;
    req(Step::Play, "")?;
    ctx.shared.stage(&*ctx.handler, Stage::Rtsp);
    Ok(Negotiated {
        rikey,
        rtsp_host: rtsp_addr,
        describe,
        codec,
        ping_payload,
        connect_data,
        video_port,
        audio_port,
        control_port,
        video_socket: Some(video_socket),
        audio_socket,
    })
}

fn stream(
    cfg: &SessionConfig,
    ctx: &Ctx,
    rx: &Receiver<Command>,
    mut n: Negotiated,
    quit_app: &mut bool,
) -> Result<Termination> {
    let ip = n.rtsp_host.ip();
    let video_counters = Arc::new(VideoCounters::default());
    let _ = ctx.live.video.set(Arc::clone(&video_counters));
    let video_stop = Arc::new(AtomicBool::new(false));
    let decode_failures = ctx
        .decode_failures
        .lock()
        .ok()
        .and_then(|mut g| g.take())
        .ok_or_else(|| Error::new(ErrorCode::Internal, "decode failure channel"))?;
    let video_key = (n.describe.encryption_supported & rtsp::encryption::VIDEO != 0).then_some(n.rikey);
    let video_thread = video::spawn(
        VideoParams {
            socket: n.video_socket.take().ok_or_else(|| Error::new(ErrorCode::Internal, "video socket"))?,
            host: SocketAddr::new(ip, n.video_port),
            ping_payload: n.ping_payload.clone(),
            packet_size: cfg.packet_size as usize,
            key: video_key,
            codec: n.codec,
            rfi_supported: n.describe.ref_pic_invalidation,
        },
        Arc::clone(&ctx.handler),
        Arc::clone(&ctx.shared),
        Arc::clone(&video_counters),
        ctx.commands_tx.clone(),
        decode_failures,
        Arc::clone(&video_stop),
    )?;
    let result = control_loop(
        cfg,
        ctx,
        rx,
        &n,
        &video_counters,
        SocketAddr::new(ip, n.control_port),
        SocketAddr::new(ip, n.audio_port),
        &n.audio_socket,
        quit_app,
    );
    video_stop.store(true, Ordering::SeqCst);
    let _ = video_thread.join();
    result
}

struct ControlLink {
    host: enet::Host<UdpSocket>,
    peer: enet::PeerID,
    cipher: ControlCipher,
}

impl ControlLink {
    fn send(&mut self, msg: &ClientMessage) -> Result<()> {
        let data = self.cipher.seal(msg)?;
        self.host
            .get_peer_mut(self.peer)
            .ok_or_else(|| Error::new(ErrorCode::Control, "control peer gone"))?
            .send(0, &enet::Packet::reliable(data.as_slice()))
            .map_err(|e| Error::new(ErrorCode::Control, format!("ENet send: {e:?}")))
    }
}

#[allow(clippy::too_many_arguments)]
fn control_loop(
    cfg: &SessionConfig,
    ctx: &Ctx,
    rx: &Receiver<Command>,
    n: &Negotiated,
    vc: &VideoCounters,
    control_addr: SocketAddr,
    audio_addr: SocketAddr,
    audio: &UdpSocket,
    quit_app: &mut bool,
) -> Result<Termination> {
    let handler = &*ctx.handler;
    let any: SocketAddr =
        if control_addr.is_ipv6() { SocketAddr::from(([0u16; 8], 0)) } else { SocketAddr::from(([0u8; 4], 0)) };
    let sock = UdpSocket::bind(any).map_err(|e| io_err(&e, "control socket"))?;
    let mut host = enet::Host::<UdpSocket>::new(
        sock,
        enet::HostSettings { peer_limit: 1, channel_limit: 1, ..Default::default() },
    )
    .map_err(|e| Error::new(ErrorCode::Control, format!("ENet host: {e:?}")))?;
    let peer = host
        .connect(control_addr, 1, n.connect_data)
        .map_err(|e| Error::new(ErrorCode::Control, format!("ENet connect: {e:?}")))?
        .id();
    let mut link = ControlLink { host, peer, cipher: ControlCipher::new(&n.rikey)? };
    audio.set_nonblocking(true).map_err(|e| io_err(&e, "audio socket"))?;

    let connect_deadline = Instant::now() + CONTROL_CONNECT_TIMEOUT;
    let mut connected = false;
    let mut last_ping = Instant::now();
    let mut last_stats = Instant::now();
    let mut last_audio_ping: Option<Instant> = None;
    let mut audio_seq = 1u32;
    let mut audio_packets = 0u64;
    let mut prev = (0u64, 0u64, Instant::now());
    let mut buf = [0u8; 2048];
    let mut last_rtt = 0u32;
    let termination;
    loop {
        // ENet events.
        let mut ended = None;
        loop {
            match link.host.service() {
                Ok(Some(enet::Event::Connect { .. })) => {
                    connected = true;
                    ctx.shared.stage(handler, Stage::Control);
                    // Optional "start" messages; harmless, logged by the host.
                    link.send(&ClientMessage::StartA)?;
                    link.send(&ClientMessage::StartB)?;
                }
                Ok(Some(enet::Event::Disconnect { .. })) => {
                    ended = Some(Termination::ConnectionLost);
                    break;
                }
                Ok(Some(enet::Event::Receive { packet, .. })) => match link.cipher.open(packet.data()) {
                    Ok(HostMessage::Termination { reason }) => ended = Some(Termination::HostEnded { reason }),
                    Ok(_) => {} // HDR/rumble/LEDs: phase 1
                    Err(e) => ended = Some(Termination::Failed(e.context("control message"))),
                },
                Ok(None) => break,
                Err(e) => return Err(io_err(&e, "ENet service")),
            }
            if ended.is_some() {
                break;
            }
        }
        if let Some(t) = ended {
            termination = t;
            break;
        }
        if !connected && Instant::now() > connect_deadline {
            return Err(Error::new(ErrorCode::Control, "control stream did not connect"));
        }
        // Commands (doubles as the loop's sleep).
        match rx.recv_timeout(Duration::from_millis(2)) {
            Ok(Command::Stop { quit_app: q }) => {
                *quit_app = q;
                termination = Termination::Stopped;
                break;
            }
            Ok(Command::RequestIdr) if connected => {
                link.send(&ClientMessage::RequestIdr)?;
                ctx.live.idr_requests.fetch_add(1, Ordering::Relaxed);
            }
            Ok(Command::InvalidateRefFrames { first, last }) if connected => {
                link.send(&ClientMessage::InvalidateRefFrames { first: i64::from(first), last: i64::from(last) })?;
                ctx.live.rfi_requests.fetch_add(1, Ordering::Relaxed);
            }
            Ok(_) | Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => {
                termination = Termination::Stopped;
                break;
            }
        }
        if ctx.stopped() {
            termination = Termination::Stopped;
            break;
        }
        if connected && last_ping.elapsed() >= CONTROL_PING {
            link.send(&ClientMessage::Ping)?;
            last_ping = Instant::now();
        }
        // Audio: keep the host's audio stream bound (T4) and drain it. Phase 1 decodes it.
        let audio_interval = if audio_packets > 0 { AUDIO_PING_SLOW } else { AUDIO_PING_FAST };
        if last_audio_ping.is_none_or(|t| t.elapsed() >= audio_interval) {
            let _ = audio.send_to(&video::ping_packet(&n.ping_payload, audio_seq), audio_addr);
            audio_seq = audio_seq.wrapping_add(1);
            last_audio_ping = Some(Instant::now());
        }
        while let Ok((_, from)) = audio.recv_from(&mut buf) {
            if from.ip() == audio_addr.ip() {
                audio_packets += 1;
            }
        }
        ctx.live.audio_packets.store(audio_packets, Ordering::Relaxed);
        // Video watchdog.
        let last_pkt = vc.last_packet_ms.load(Ordering::Relaxed);
        let now_ms = ctx.shared.elapsed_ms();
        let since = if last_pkt == 0 { now_ms } else { now_ms.saturating_sub(last_pkt) };
        if connected && Duration::from_millis(since) > cfg.video_timeout {
            termination = Termination::VideoTimeout;
            break;
        }
        if last_stats.elapsed() >= STATS_PERIOD {
            last_stats = Instant::now();
            last_rtt = link.host.get_peer(link.peer).map_or(0, |p| p.round_trip_time().as_millis() as u32);
            let s = snapshot(ctx, vc, last_rtt, &mut prev);
            handler.on_stats(&s);
        }
    }
    // Graceful ENet disconnect: wait briefly for the acknowledgement.
    if let Some(p) = link.host.get_peer_mut(link.peer) {
        p.disconnect(0);
    }
    let deadline = Instant::now() + Duration::from_millis(300);
    while Instant::now() < deadline {
        match link.host.service() {
            Ok(Some(enet::Event::Disconnect { .. })) | Err(_) => break,
            Ok(_) => std::thread::sleep(Duration::from_millis(2)),
        }
    }
    // (The peer resets its RTT to the ENet default on disconnect; report the last live value.)
    handler.on_stats(&snapshot(ctx, vc, last_rtt, &mut prev));
    Ok(termination)
}

/// Updates the interval rates and RTT in [`Live`] and returns the full snapshot.
fn snapshot(ctx: &Ctx, vc: &VideoCounters, rtt_ms: u32, prev: &mut (u64, u64, Instant)) -> Stats {
    let ld = |a: &AtomicU64| a.load(Ordering::Relaxed);
    let delivered = ld(&vc.frames).saturating_sub(ld(&vc.frames_dropped));
    let bytes = ld(&vc.video_bytes);
    let dt = prev.2.elapsed().as_secs_f64().max(1e-3);
    let fps = delivered.saturating_sub(prev.0) as f64 / dt;
    let kbps = bytes.saturating_sub(prev.1) as f64 * 8.0 / 1000.0 / dt;
    *prev = (delivered, bytes, Instant::now());
    ctx.live.fps_bits.store(fps.to_bits(), Ordering::Relaxed);
    ctx.live.kbps_bits.store(kbps.to_bits(), Ordering::Relaxed);
    ctx.live.rtt_ms.store(rtt_ms, Ordering::Relaxed);
    ctx.live.stats(&ctx.shared)
}
