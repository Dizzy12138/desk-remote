//! The video thread: captures, converts and encodes up to 60 pictures a second, only when something changed.

use super::capture::{self, Screen};
use super::encode::{Converter, Encoder, Picture};
use super::{Area, ThreadDesktop};
use crate::policy::encoded_size;
use crate::{Event, Shared, convert, log};
use std::sync::Arc;
use std::sync::atomic::Ordering::Relaxed;
use std::sync::mpsc::Sender;
use std::time::{Duration, Instant};
use windows::Win32::Media::MediaFoundation::{MF_VERSION, MFSTARTUP_LITE, MFStartup};
use windows::Win32::System::Com::{COINIT_MULTITHREADED, CoInitializeEx};
use windows::Win32::System::Threading::{
    GetCurrentThread, SetThreadPriority, THREAD_PRIORITY_HIGHEST,
};
use windows::core::Result;

/// Slightly under 1/60 s, so timer jitter does not halve the rate of a 60 Hz display.
const INTERVAL: Duration = Duration::from_micros(15_500);
/// Pictures sent after movement stops, so the last one becomes sharp.
const SETTLE: u32 = 20;
/// A software encoder cannot keep up beyond this.
const SOFTWARE_LIMIT: u32 = 1080;

/// What this computer turned out to support.
#[derive(Default)]
struct Avoid {
    hardware: bool,
    duplication: bool,
    /// Not a fault: capture has worked at least once.
    pictured: bool,
}

pub fn start(events: Sender<Event>, shared: Arc<Shared>, area: Area) {
    std::thread::spawn(move || {
        unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
            let _ = SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST);
            if let Err(error) = MFStartup(MF_VERSION, MFSTARTUP_LITE) {
                let _ = events.send(Event::Broken(format!("media {:#x}", error.code().0)));
                return;
            }
        }
        let mut avoid = Avoid::default();
        let mut desktop = ThreadDesktop::attach();
        let mut working = Instant::now();
        while !shared.stop.load(Relaxed) {
            match share(&events, &shared, &area, &mut avoid, &mut working) {
                Ok(()) => return,
                // Locking, elevation prompts and display changes all invalidate the capture. Start again on the desktop
                // that is visible now.
                Err(error) => {
                    log(format!("capture_restart={:#x}", error.code().0));
                    // Without the Windows service this process cannot see the lock screen or an elevation prompt.
                    // Keep the last picture and wait for the person at the computer.
                    let patience = Duration::from_secs(if avoid.pictured { 300 } else { 15 });
                    if working.elapsed() > patience {
                        let _ = events.send(Event::Broken(format!(
                            "display unavailable {:#x}",
                            error.code().0
                        )));
                        return;
                    }
                    std::thread::sleep(Duration::from_millis(100));
                    desktop = ThreadDesktop::attach().or(desktop);
                }
            }
        }
    });
}

fn share(
    events: &Sender<Event>,
    shared: &Shared,
    area: &Area,
    avoid: &mut Avoid,
    working: &mut Instant,
) -> Result<()> {
    let mut screen = capture::open(avoid.duplication)?;
    *area.lock().unwrap_or_else(|e| e.into_inner()) = screen.area();
    let size = screen.size();
    let mut stage: Option<Stage> = None;
    let mut settle = SETTLE;
    let mut have_picture = false;
    let mut next = Instant::now();
    let opened = Instant::now();
    while !shared.stop.load(Relaxed) {
        std::thread::sleep(next.saturating_duration_since(Instant::now()));
        next = Instant::now() + INTERVAL;
        let changed = screen.update(if have_picture { 16 } else { 100 })?;
        have_picture |= changed;
        if have_picture {
            avoid.pictured = true;
            *working = Instant::now();
        }
        if changed {
            settle = SETTLE;
        } else if !have_picture {
            // Some virtual displays accept duplication but never deliver a picture.
            if opened.elapsed() > Duration::from_secs(2) && matches!(screen, Screen::Duplicate(_)) {
                avoid.duplication = true;
                log("duplication_silent");
                return Err(windows::core::Error::empty());
            }
            continue;
        }
        let key = shared.keyframe.load(Relaxed);
        // Let the transport catch up instead of building delay.
        if shared.queued.load(Relaxed) >= 3 || (!changed && settle == 0 && !key) {
            continue;
        }
        settle = settle.saturating_sub(1);
        let at = Instant::now();
        let limit = shared.limit.load(Relaxed);
        let bitrate = shared.bitrate.load(Relaxed) as u32;
        if stage.as_ref().is_none_or(|s| s.limit != limit) {
            drop(stage.take()); // free the old encoder first: some cards allow only a few
            match Stage::new(&screen, size, limit, bitrate, avoid) {
                Ok(new) => stage = Some(new),
                Err(error) => return broken(events, &error),
            }
        }
        let current = stage.as_mut().expect("created above");
        current.encoder.set_bitrate(bitrate);
        let fresh = current.fresh;
        let data = match current.encode(&mut screen, size, key || fresh) {
            Ok(data) => data,
            Err(error) if current.encoder.is_hardware() => {
                log(format!("hardware_encoder_failed={:#x}", error.code().0));
                avoid.hardware = true;
                stage = None;
                settle = SETTLE;
                continue;
            }
            // The software encoder is the last resort, so trying again would not help.
            Err(error) => return broken(events, &error),
        };
        if data.is_empty() {
            continue;
        }
        current.fresh = false;
        if key || fresh {
            shared.keyframe.store(false, Relaxed);
        }
        shared.queued.fetch_add(1, Relaxed);
        if events.send(Event::Frame { data, at }).is_err() {
            return Ok(());
        }
    }
    Ok(())
}

fn broken(events: &Sender<Event>, error: &windows::core::Error) -> Result<()> {
    let _ = events.send(Event::Broken(format!("encoder {:#x}", error.code().0)));
    Ok(())
}

/// Conversion and encoding for one output size.
struct Stage {
    limit: u32,
    encoder: Encoder,
    converter: Option<Converter>,
    pixels: Vec<u8>,
    fresh: bool,
}

impl Stage {
    fn new(
        screen: &Screen,
        size: (u32, u32),
        limit: u32,
        bitrate: u32,
        avoid: &mut Avoid,
    ) -> Result<Self> {
        let stage = |encoder, converter| Self {
            limit,
            encoder,
            converter,
            pixels: Vec::new(),
            fresh: true,
        };
        if let (Screen::Duplicate(source), false) = (screen, avoid.hardware) {
            let target = encoded_size(size.0, size.1, limit);
            let attempt = Converter::new(&source.gpu, &source.canvas, size, target)
                .and_then(|c| Encoder::hardware(&source.gpu, target, bitrate).map(|e| (e, c)));
            match attempt {
                Ok((encoder, converter)) => {
                    log(format!("encoder=hardware size={}x{}", target.0, target.1));
                    return Ok(stage(encoder, Some(converter)));
                }
                Err(error) => {
                    log(format!("hardware_unavailable={:#x}", error.code().0));
                    avoid.hardware = true;
                }
            }
        }
        let target = encoded_size(size.0, size.1, limit.min(SOFTWARE_LIMIT));
        let encoder = Encoder::software(target, bitrate)?;
        let source = if matches!(screen, Screen::Gdi(_)) {
            "gdi"
        } else {
            "duplication"
        };
        log(format!(
            "encoder=software size={}x{} capture={source}",
            target.0, target.1
        ));
        Ok(stage(encoder, None))
    }

    fn encode(&mut self, screen: &mut Screen, size: (u32, u32), key: bool) -> Result<Vec<u8>> {
        if let Some(converter) = &mut self.converter {
            return self
                .encoder
                .encode(Picture::Texture(converter.convert()?), key);
        }
        let target = self.encoder.size();
        screen
            .read(|source, stride| convert::nv12(source, stride, size, target, &mut self.pixels))?;
        self.encoder.encode(Picture::Nv12(&self.pixels), key)
    }
}
