//! Windows side: screen capture, H.264 encoding, system sound and input injection.

mod capture;
mod encode;
mod input;
mod sound;
mod video;

use crate::{Event, Input, Shared};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex};
use windows::Win32::Foundation::RECT;
use windows::Win32::Media::timeBeginPeriod;
use windows::Win32::System::StationsAndDesktops::{
    CloseDesktop, DESKTOP_ACCESS_FLAGS, DESKTOP_CONTROL_FLAGS, HDESK, OpenInputDesktop,
    SetThreadDesktop,
};
use windows::Win32::UI::HiDpi::{
    DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext,
};

/// Position of the shared display on the virtual desktop, written by capture and read by input.
pub type Area = Arc<Mutex<RECT>>;

/// Moves this thread to the desktop the user currently sees. The sign-in screen, the lock screen and elevation prompts
/// are separate desktops, reachable only when the service starts this process as SYSTEM.
pub struct ThreadDesktop(HDESK);

impl ThreadDesktop {
    pub fn attach() -> Option<Self> {
        const GENERIC_ALL: u32 = 0x1000_0000;
        unsafe {
            let desktop = OpenInputDesktop(
                DESKTOP_CONTROL_FLAGS(0),
                false,
                DESKTOP_ACCESS_FLAGS(GENERIC_ALL),
            )
            .ok()?;
            if SetThreadDesktop(desktop).is_err() {
                let _ = CloseDesktop(desktop);
                return None;
            }
            Some(Self(desktop))
        }
    }
}

impl Drop for ThreadDesktop {
    fn drop(&mut self) {
        // Fails while still in use by the thread; the handle then lives as long as the process.
        let _ = unsafe { CloseDesktop(self.0) };
    }
}

pub fn start(events: Sender<Event>, shared: Arc<Shared>) -> Box<dyn Input> {
    unsafe {
        // Real pixels for capture and pointer positions, and timers precise enough for packet pacing.
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        timeBeginPeriod(1);
    }
    let area = Area::default();
    video::start(events.clone(), shared.clone(), area.clone());
    sound::start(events, shared);
    Box::new(input::Injector::start(area))
}

/// Uses the named pipes `<name>-in`, `<name>-out` and `<name>-err` as standard input and output. The Windows service
/// starts this process in the console session, and standard handles cannot be inherited across sessions.
pub fn use_pipes(name: &str) -> std::io::Result<()> {
    use std::os::windows::io::IntoRawHandle;
    use windows::Win32::Foundation::HANDLE;
    use windows::Win32::System::Console::{
        STD_ERROR_HANDLE, STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, SetStdHandle,
    };
    for (suffix, input, standard) in [
        ("in", true, STD_INPUT_HANDLE),
        ("out", false, STD_OUTPUT_HANDLE),
        ("err", false, STD_ERROR_HANDLE),
    ] {
        let pipe = std::fs::OpenOptions::new()
            .read(input)
            .write(!input)
            .open(format!(r"\\.\pipe\{name}-{suffix}"))?;
        // The handle stays open for the life of the process.
        unsafe { SetStdHandle(standard, HANDLE(pipe.into_raw_handle())) }
            .map_err(std::io::Error::other)?;
    }
    Ok(())
}
