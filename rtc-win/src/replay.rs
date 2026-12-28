//! Stand-in for the Windows capture code so the transport can be tested on other systems: loops the access units of an
//! H.264 file (DESK_REPLAY) at 60 per second and prints the input it receives.

use crate::protocol::Action;
use crate::{Event, Input, Shared};
use std::sync::Arc;
use std::sync::atomic::Ordering::Relaxed;
use std::sync::mpsc::Sender;
use std::time::{Duration, Instant};

struct Printer;

impl Input for Printer {
    fn apply(&mut self, action: Action) {
        eprintln!(
            "input {}",
            serde_json::to_string(&action).expect("plain structure")
        );
    }
}

/// Splits at access unit delimiters, which the file must contain.
fn pictures(data: &[u8]) -> Vec<(bool, &[u8])> {
    let starts: Vec<usize> = (0..data.len().saturating_sub(5))
        .filter(|i| data[*i..*i + 4] == [0, 0, 0, 1] && data[*i + 4] & 31 == 9)
        .collect();
    starts
        .iter()
        .enumerate()
        .map(|(n, start)| {
            let unit = &data[*start..starts.get(n + 1).copied().unwrap_or(data.len())];
            (
                unit.windows(4)
                    .any(|w| w[..3] == [0, 0, 1] && w[3] & 31 == 5),
                unit,
            )
        })
        .collect()
}

pub fn start(events: Sender<Event>, shared: Arc<Shared>) -> Box<dyn Input> {
    std::thread::spawn(move || {
        let file = std::env::var_os("DESK_REPLAY")
            .and_then(|p| std::fs::read(p).ok())
            .unwrap_or_default();
        let units = pictures(&file);
        let mut sound = 0i16;
        let mut n = 0;
        let mut next = Instant::now();
        while !units.is_empty() && !shared.stop.load(Relaxed) {
            if shared.keyframe.swap(false, Relaxed) {
                n = 0;
                while !units[n].0 {
                    n += 1;
                }
            }
            shared.queued.fetch_add(1, Relaxed);
            let _ = events.send(Event::Frame {
                data: units[n].1.to_vec(),
                at: Instant::now(),
            });
            for _ in 0..3 {
                sound = sound.wrapping_add(97);
                let _ = events.send(Event::Sound(vec![sound; 480]));
            }
            n = (n + 1) % units.len();
            next += Duration::from_micros(16_667);
            std::thread::sleep(next.saturating_duration_since(Instant::now()));
        }
        if units.is_empty() {
            let _ = events.send(Event::Broken("DESK_REPLAY has no pictures".into()));
        }
    });
    Box::new(Printer)
}
