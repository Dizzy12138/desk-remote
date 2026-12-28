//! The WebRTC session: one H.264 video section and the negotiated data channels, over direct UDP only.

use crate::files::{Files, Message};
use crate::net::{Discovery, Sockets};
use crate::policy::{Ceiling, Quality, Resolution, acceptable_answer, direct_candidate};
use crate::protocol::{
    Action, FILE_CHANNEL, INPUT_CHANNEL, Kind, SOUND_CHANNEL, Signal, sound_packet,
};
use crate::{Event, Input, Shared, log};
use std::net::ToSocketAddrs;
use std::sync::Arc;
use std::sync::atomic::Ordering::Relaxed;
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender};
use std::time::{Duration, Instant};
use str0m::bwe::{Bitrate, BweKind};
use str0m::change::{SdpAnswer, SdpPendingOffer};
use str0m::channel::{ChannelConfig, ChannelId, Reliability};
use str0m::format::Codec;
use str0m::media::{Direction, MediaKind, MediaTime, Mid, Pt};
use str0m::net::{Protocol, Receive};
use str0m::rtp::{Extension, ExtensionMap};
use str0m::{Candidate, CandidateKind, IceConnectionState, Output, Rtc};

const INITIAL_BPS: u64 = 6_000_000;
/// ICE recovers from short interruptions such as a Wi-Fi handover.
const LOST: Duration = Duration::from_secs(12);

struct Peer {
    rtc: Rtc,
    sockets: Sockets,
    discovery: Discovery,
    shared: Arc<Shared>,
    events: Sender<Event>,
    input: Box<dyn Input>,
    pending: Option<SdpPendingOffer>,
    /// Viewer candidates that arrived before its answer.
    early: Vec<String>,
    offered: Vec<Candidate>,
    mid: Mid,
    pt: Option<Pt>,
    control: ChannelId,
    sound: ChannelId,
    transfer: Option<ChannelId>,
    files: Option<Files>,
    open: Vec<ChannelId>,
    start: Instant,
    connected: bool,
    finished: bool,
    lost: Option<Instant>,
    started: bool,
    sequence: u32,
    quality: Quality,
    resolution: Resolution,
    ceiling: Ceiling,
    estimate: Option<u64>,
    /// A quality change waiting for the previous one to settle.
    wanted: Option<Quality>,
    changed: Instant,
}

pub fn run(
    events: Sender<Event>,
    queue: Receiver<Event>,
    shared: Arc<Shared>,
    input: Box<dyn Input>,
) -> Result<(), String> {
    let mut peer = Peer::new(events, shared, input)?;
    let result = peer.serve(&queue);
    // Never leave a key or button held on this computer.
    peer.input.apply(Action::new(Kind::Reset));
    peer.shared.stop.store(true, Relaxed);
    if let Some(files) = &mut peer.files {
        files.stop();
    }
    std::thread::sleep(Duration::from_millis(50));
    result
}

fn channel(label: &str, id: u16) -> ChannelConfig {
    ChannelConfig {
        label: label.into(),
        negotiated: Some(id),
        ..Default::default()
    }
}

fn emit(kind: &str, value: String) {
    use std::io::Write;
    let line = serde_json::to_string(&Signal {
        kind: kind.into(),
        value,
    })
    .expect("plain structure");
    let mut out = std::io::stdout().lock();
    let _ = writeln!(out, "{line}").and_then(|()| out.flush());
}

impl Peer {
    fn new(
        events: Sender<Event>,
        shared: Arc<Shared>,
        input: Box<dyn Input>,
    ) -> Result<Self, String> {
        let sockets = Sockets::open(&events).map_err(|e| format!("network: {e}"))?;
        let mut extensions = ExtensionMap::standard();
        extensions.set(5, Extension::PlayoutDelay);
        let mut config = Rtc::builder()
            .clear_codecs()
            .set_extension_map(extensions)
            .enable_bwe(Some(Bitrate::bps(INITIAL_BPS)))
            .set_bwe_smoothing(false)
            .set_send_buffer_video(4096)
            .set_stats_interval(Some(Duration::from_secs(1)));
        // Constrained baseline, level 5.2: 4K at 60 frames, decoded by every browser.
        config
            .codec_config()
            .add_h264(96.into(), Some(97.into()), true, 0x42e034);
        let mut rtc = config.build(Instant::now());
        let mut changes = rtc.sdp_api();
        let mid = changes.add_media(
            MediaKind::Video,
            Direction::SendOnly,
            Some("desk".into()),
            Some("desktop".into()),
            None,
        );
        let control = changes.add_channel_with_config(channel("desk.input.v1", INPUT_CHANNEL));
        let sound = changes.add_channel_with_config(ChannelConfig {
            ordered: false,
            reliability: Reliability::MaxRetransmits { retransmits: 0 },
            ..channel("desk.sound.v1", SOUND_CHANNEL)
        });
        let limit = std::env::var("DESK_FILE_MB")
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
            .filter(|v| (1..=102_400).contains(v));
        let files = limit
            .zip(std::env::var_os("DESK_RECEIVE_DIR"))
            .map(|(mb, folder)| Files::new(folder.into(), mb << 20));
        let transfer = files
            .is_some()
            .then(|| changes.add_channel_with_config(channel("desk.files.v1", FILE_CHANNEL)));
        let (offer, pending) = changes.apply().ok_or("SDP creation failed")?;
        // The description goes first and carries no candidates; they follow one by one.
        emit("offer", offer.to_sdp_string());
        let mut peer = Self {
            rtc,
            sockets,
            discovery: Discovery::new(),
            shared,
            events,
            input,
            pending: Some(pending),
            early: Vec::new(),
            offered: Vec::new(),
            mid,
            pt: None,
            control,
            sound,
            transfer,
            files,
            open: Vec::new(),
            start: Instant::now(),
            connected: false,
            finished: false,
            lost: None,
            started: false,
            sequence: 0,
            quality: Quality::Auto,
            resolution: Resolution::new(),
            ceiling: Ceiling::new(false),
            estimate: None,
            wanted: None,
            changed: Instant::now(),
        };
        let hosts: Vec<_> = peer
            .sockets
            .addresses()
            .filter_map(|a| Candidate::host(a, "udp").ok())
            .collect();
        for candidate in hosts {
            peer.offer_candidate(candidate);
        }
        Discovery::resolve(
            &std::env::var("DESK_STUN").unwrap_or_default(),
            &peer.events,
        );
        peer.retarget();
        Ok(peer)
    }

    fn offer_candidate(&mut self, candidate: Candidate) {
        if self.offered.len() >= 60 || self.offered.contains(&candidate) {
            return;
        }
        let line = candidate.to_sdp_string();
        self.rtc.add_local_candidate(candidate.clone());
        self.offered.push(candidate);
        if direct_candidate(&line) {
            emit("ice", line);
        }
    }

    fn serve(&mut self, queue: &Receiver<Event>) -> Result<(), String> {
        let mut second = Instant::now();
        loop {
            let mut until = self.pump()?;
            if self.finished {
                return Ok(());
            }
            if let Some(next) = self.discovery.poll(&self.sockets) {
                until = until.min(next);
            }
            let now = Instant::now();
            if self.lost.is_some_and(|at| now - at > LOST) {
                return Err("connection lost".into());
            }
            if let Some(quality) = self
                .wanted
                .filter(|_| now - self.changed >= Duration::from_millis(500))
            {
                self.wanted = None;
                self.choose(quality);
            }
            if now - second >= Duration::from_secs(1) {
                second = now;
                if let Some(reply) = self.files.as_mut().and_then(Files::expire) {
                    self.answer_file(&reply);
                }
            }
            let wait = until
                .saturating_duration_since(now)
                .min(Duration::from_millis(250));
            match queue.recv_timeout(wait) {
                Ok(event) => {
                    if !self.handle(event)? {
                        return Ok(());
                    }
                }
                Err(RecvTimeoutError::Timeout) => {}
                Err(RecvTimeoutError::Disconnected) => return Ok(()),
            }
            self.rtc
                .handle_input(str0m::Input::Timeout(Instant::now()))
                .map_err(|e| format!("transport: {e}"))?;
        }
    }

    /// Sends everything the session has to send and returns when it next needs time.
    fn pump(&mut self) -> Result<Instant, String> {
        loop {
            match self
                .rtc
                .poll_output()
                .map_err(|e| format!("transport: {e}"))?
            {
                Output::Timeout(at) => return Ok(at),
                Output::Transmit(t) => self.sockets.send(t.source, t.destination, &t.contents),
                Output::Event(event) => self.session(event)?,
            }
        }
    }

    /// Returns false when the session is over.
    fn handle(&mut self, event: Event) -> Result<bool, String> {
        match event {
            Event::Packet {
                local,
                source,
                data,
                at,
            } => {
                if let Some((base, public)) = self.discovery.answer(source, &data) {
                    if public != base
                        && let Ok(candidate) = Candidate::server_reflexive(public, base, "udp")
                    {
                        self.offer_candidate(candidate);
                    }
                    return Ok(true);
                }
                if let Ok(receive) = Receive::new(Protocol::Udp, source, local, &data) {
                    let input = str0m::Input::Receive(at, receive);
                    if self.rtc.accepts(&input) {
                        self.rtc
                            .handle_input(input)
                            .map_err(|e| format!("transport: {e}"))?;
                    }
                }
            }
            Event::Stun(server) => self.discovery.add(&self.sockets, server),
            Event::Signal(signal) => self.signal(signal)?,
            Event::Frame { data, at } => {
                self.shared.queued.fetch_sub(1, Relaxed);
                self.picture(data, at)?;
            }
            Event::Sound(samples) => {
                // Late sound is worthless, so drop it while other messages are waiting.
                if self.open.contains(&self.sound)
                    && let Some(mut channel) = self.rtc.channel(self.sound)
                    && channel.buffered_amount() < 16_384
                {
                    self.sequence = self.sequence.wrapping_add(1);
                    let _ = channel.write(true, &sound_packet(self.sequence, &samples));
                }
            }
            Event::Broken(reason) => return Err(format!("capture: {reason}")),
            Event::Closed => return Ok(false),
        }
        Ok(true)
    }

    fn signal(&mut self, signal: Signal) -> Result<(), String> {
        match signal.kind.as_str() {
            "ice" if direct_candidate(&signal.value) => {
                if self.pending.is_some() {
                    if self.early.len() < 128 {
                        self.early.push(signal.value);
                    }
                } else {
                    self.add_candidate(&signal.value);
                }
                Ok(())
            }
            "answer" if acceptable_answer(&signal.value) => {
                let pending = self.pending.take().ok_or("unexpected SDP")?;
                let answer =
                    SdpAnswer::from_sdp_string(&signal.value).map_err(|_| "unexpected SDP")?;
                self.rtc
                    .sdp_api()
                    .accept_answer(pending, answer)
                    .map_err(|_| "unexpected SDP")?;
                for line in std::mem::take(&mut self.early) {
                    self.add_candidate(&line);
                }
                Ok(())
            }
            _ => Err("unexpected signal".into()),
        }
    }

    fn add_candidate(&mut self, line: &str) {
        let fields: Vec<&str> = line.split(' ').collect();
        if fields[4].ends_with(".local") {
            // Browsers hide local addresses behind mDNS names. Windows resolves them; elsewhere the viewer's own
            // checks reach this computer first. Never wait for a name here.
            let (host, port) = (fields[4].to_owned(), fields[5].parse::<u16>().unwrap_or(0));
            let (line, events) = (line.to_owned(), self.events.clone());
            std::thread::spawn(move || {
                let Ok(mut found) = (host.as_str(), port).to_socket_addrs() else {
                    return;
                };
                if let Some(address) = found.find(|a| !a.ip().is_loopback()) {
                    let value = line.replacen(&host, &address.ip().to_string(), 1);
                    let _ = events.send(Event::Signal(Signal {
                        kind: "ice".into(),
                        value,
                    }));
                }
            });
            return;
        }
        if let Ok(candidate) = Candidate::from_sdp_string(line)
            && candidate.kind() != CandidateKind::Relayed
        {
            self.rtc.add_remote_candidate(candidate);
        }
    }

    fn picture(&mut self, data: Vec<u8>, at: Instant) -> Result<(), String> {
        let (Some(pt), true) = (self.pt, self.connected) else {
            // Nothing before the connection can be decoded later, so start with a fresh key frame.
            self.shared.keyframe.store(true, Relaxed);
            return Ok(());
        };
        let Some(writer) = self.rtc.writer(self.mid) else {
            return Ok(());
        };
        if !self.started {
            self.started = true;
            log("first_frame_sent");
        }
        let time = MediaTime::from_90khz(
            (at.saturating_duration_since(self.start).as_micros() * 9 / 100) as u64,
        );
        writer
            .playout_delay(MediaTime::from_millis(0), MediaTime::from_millis(0))
            .write(pt, at, time, data)
            .map_err(|e| format!("video: {e}"))
    }

    fn session(&mut self, event: str0m::Event) -> Result<(), String> {
        use str0m::Event as E;
        match event {
            E::Connected => {
                self.connected = true;
                self.pt = self.rtc.writer(self.mid).and_then(|w| {
                    w.payload_params()
                        .find(|p| p.spec().codec == Codec::H264)
                        .map(|p| p.pt())
                });
                if self.pt.is_none() {
                    return Err("viewer has no H.264".into());
                }
                self.shared.keyframe.store(true, Relaxed);
                log("connected");
            }
            E::IceConnectionStateChange(state) => {
                self.lost = (self.connected && state == IceConnectionState::Disconnected)
                    .then(Instant::now);
            }
            E::KeyframeRequest(_) => self.shared.keyframe.store(true, Relaxed),
            E::EgressBitrateEstimate(BweKind::Twcc { estimate, .. }) => {
                self.estimate = Some(estimate.as_u64());
                self.retarget();
            }
            E::PeerStats(stats) => self.report(&stats)?,
            E::ChannelOpen(id, _) => {
                self.open.push(id);
                if id == self.control {
                    // Windows sessions are approved on this computer before this process starts, input included.
                    self.send(id, true, &Action::new(Kind::Allowed).bytes());
                    log("input_channel_ready");
                }
            }
            E::ChannelClose(id) => {
                self.open.retain(|open| *open != id);
                if id == self.control {
                    self.input.apply(Action::new(Kind::Reset));
                }
            }
            E::ChannelData(message) => {
                if message.id == self.control && message.binary {
                    if let Some(action) = Action::parse(&message.data) {
                        self.act(action);
                    }
                } else if Some(message.id) == self.transfer
                    && let Some(reply) = self
                        .files
                        .as_mut()
                        .and_then(|f| f.receive(message.binary, &message.data))
                {
                    log(format!("file={}", reply.kind));
                    self.answer_file(&reply);
                }
            }
            // The viewer hung up, unless there never was a connection.
            E::Closed if self.connected => self.finished = true,
            E::Closed => return Err("P2P failed".into()),
            _ => {}
        }
        Ok(())
    }

    fn act(&mut self, action: Action) {
        match action.kind {
            Kind::Quality => {
                if let Some(quality) = Quality::from_code(action.code) {
                    self.wanted = Some(quality);
                }
            }
            // Only the host sends these.
            Kind::Allowed | Kind::ViewOnly => {}
            _ => self.input.apply(action),
        }
    }

    fn send(&mut self, id: ChannelId, binary: bool, data: &[u8]) {
        if let Some(mut channel) = self.rtc.channel(id)
            && !channel.write(binary, data).unwrap_or(false)
        {
            log("channel_full");
        }
    }

    fn answer_file(&mut self, reply: &Message) {
        if let Some(id) = self.transfer {
            self.send(
                id,
                false,
                &serde_json::to_vec(reply).expect("plain structure"),
            );
        }
    }

    fn choose(&mut self, quality: Quality) {
        self.changed = Instant::now();
        if quality == self.quality {
            return;
        }
        self.quality = quality;
        self.resolution.choose(quality);
        self.ceiling = Ceiling::new(quality == Quality::Ultra);
        self.retarget();
    }

    fn retarget(&mut self) {
        // Leave room for retransmissions, sound and input.
        let room = self.estimate.unwrap_or(INITIAL_BPS) * 9 / 10;
        self.shared
            .bitrate
            .store(room.min(self.ceiling.bps).max(300_000), Relaxed);
        self.shared
            .limit
            .store(self.resolution.current.height(), Relaxed);
        self.rtc
            .bwe()
            .set_bitrate(Bitrate::ZERO, Bitrate::bps(self.ceiling.maximum()));
    }

    fn report(&mut self, stats: &str0m::stats::PeerStats) -> Result<(), String> {
        let Some(pair) = &stats.selected_candidate_pair else {
            return Ok(());
        };
        let rtt = stats
            .rtt
            .or(pair.current_round_trip_time)
            .map_or(0.0, |r| r.as_secs_f64());
        let available = self.estimate.map(|e| e as f64);
        if self.quality == Quality::Auto && self.resolution.update(available) {
            self.retarget();
        }
        if let Some(loss) = stats.egress_loss_fraction
            && self.ceiling.sample(f64::from(loss), rtt, available)
        {
            self.retarget();
        }
        log(format!(
            "ice=direct rtt_ms={:.0} available={} loss={:.3} target={} limit={} sent={}",
            rtt * 1000.0,
            self.estimate.unwrap_or(0),
            stats.egress_loss_fraction.unwrap_or(0.0),
            self.shared.bitrate.load(Relaxed),
            self.shared.limit.load(Relaxed),
            stats.peer_bytes_tx,
        ));
        Ok(())
    }
}
