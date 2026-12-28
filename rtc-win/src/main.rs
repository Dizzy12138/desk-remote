//! Desk Remote 2.0 media host for Windows.
//!
//! Same process contract as the Mac helper (rtc-mac/Sources/DeskRTC): one process per approved lease, JSON signals on
//! stdin/stdout, plain diagnostics on stderr, no credentials anywhere. Closing stdin ends the session. With `--pipes`
//! (Windows only) named pipes take the place of the standard handles.
//!
//! Environment: DESK_STUN (comma separated stun: URLs), DESK_FILE_MB and DESK_RECEIVE_DIR (both enable receiving files).

#[cfg(any(windows, test))]
mod convert;
mod files;
#[cfg(any(windows, test))]
#[cfg_attr(not(windows), allow(dead_code))]
mod keys;
mod net;
mod peer;
mod policy;
mod protocol;
#[cfg(not(windows))]
mod replay;
#[cfg(windows)]
mod win;

#[cfg(not(windows))]
use replay as platform;
#[cfg(windows)]
use win as platform;

use protocol::{Action, Signal};
use std::io::BufRead;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize};
use std::sync::mpsc::{Sender, channel};
use std::sync::{Arc, OnceLock};
use std::time::Instant;

pub enum Event {
    Packet {
        local: SocketAddr,
        source: SocketAddr,
        data: Vec<u8>,
        at: Instant,
    },
    /// A resolved discovery server.
    Stun(SocketAddr),
    Signal(Signal),
    /// Encoded picture (Annex B) and when it was captured.
    Frame {
        data: Vec<u8>,
        at: Instant,
    },
    /// 48 kHz interleaved stereo, at most 5 ms.
    Sound(Vec<i16>),
    /// Capture or encoding cannot continue.
    Broken(String),
    Closed,
}

/// Settings the network side gives the video thread.
pub struct Shared {
    pub bitrate: AtomicU64,
    /// Limit for the shorter side of the picture.
    pub limit: AtomicU32,
    pub keyframe: AtomicBool,
    pub stop: AtomicBool,
    /// Pictures encoded but not yet handed to the transport.
    pub queued: AtomicUsize,
}

/// What a platform provides: it sends `Event::Frame`/`Event::Sound` and accepts checked viewer input.
pub trait Input: Send {
    fn apply(&mut self, action: Action);
}

static START: OnceLock<Instant> = OnceLock::new();

/// Diagnostics never include addresses, SDP, titles or input.
pub fn log(line: impl AsRef<str>) {
    let start = START.get_or_init(Instant::now);
    eprintln!("{} at_ms={}", line.as_ref(), start.elapsed().as_millis());
}

fn read_signals(events: Sender<Event>) {
    std::thread::spawn(move || {
        for line in std::io::stdin().lock().lines() {
            let signal = line
                .ok()
                .filter(|l| l.len() <= 65536)
                .and_then(|l| serde_json::from_str(&l).ok());
            let Some(signal) = signal else { break };
            if events.send(Event::Signal(signal)).is_err() {
                return;
            }
        }
        let _ = events.send(Event::Closed);
    });
}

fn main() {
    START.get_or_init(Instant::now);
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    match arguments.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        ["host", "session"] => {}
        #[cfg(windows)]
        ["host", "session", "--pipes", name] => {
            if win::use_pipes(name).is_err() {
                std::process::exit(65);
            }
        }
        _ => {
            eprintln!("usage: DeskRTC host session [--pipes <name>]");
            std::process::exit(64);
        }
    }
    let (sender, events) = channel();
    let shared = Arc::new(Shared {
        bitrate: AtomicU64::new(6_000_000),
        limit: AtomicU32::new(1080),
        keyframe: AtomicBool::new(true),
        stop: AtomicBool::new(false),
        queued: AtomicUsize::new(0),
    });
    read_signals(sender.clone());
    let input = platform::start(sender.clone(), shared.clone());
    let result = peer::run(sender, events, shared, input);
    if let Err(reason) = &result {
        // Unlike other diagnostics this line is matched by the parent process, so it stays bare.
        eprintln!("{reason}");
    }
    std::process::exit(if result.is_ok() { 0 } else { 1 });
}
