//! Turns checked viewer actions into Windows input.

use super::{Area, ThreadDesktop};
use crate::keys::{MODIFIERS, holders, is_modifier, scan_code};
use crate::protocol::{Action, Kind};
use crate::{Input, log};
use std::collections::HashSet;
use std::sync::mpsc::{Receiver, Sender, channel};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    INPUT, INPUT_0, INPUT_KEYBOARD, INPUT_MOUSE, KEYBDINPUT, KEYEVENTF_EXTENDEDKEY,
    KEYEVENTF_KEYUP, KEYEVENTF_SCANCODE, MOUSE_EVENT_FLAGS, MOUSEEVENTF_ABSOLUTE,
    MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP, MOUSEEVENTF_MOVE, MOUSEEVENTF_RIGHTDOWN,
    MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_VIRTUALDESK, MOUSEEVENTF_WHEEL, MOUSEINPUT, SendInput,
};
use windows::Win32::UI::WindowsAndMessaging::{
    GetSystemMetrics, SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN, SM_SWAPBUTTON, SM_XVIRTUALSCREEN,
    SM_YVIRTUALSCREEN,
};

pub struct Injector {
    queue: Option<Sender<Action>>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl Injector {
    pub fn start(area: Area) -> Self {
        let (queue, actions) = channel();
        // Its own thread: SetThreadDesktop applies per thread, and a slow injection must not delay video.
        let worker = std::thread::spawn(move || Worker::new(area).run(&actions));
        Self {
            queue: Some(queue),
            worker: Some(worker),
        }
    }
}

impl Input for Injector {
    fn apply(&mut self, action: Action) {
        if let Some(queue) = &self.queue {
            let _ = queue.send(action);
        }
    }
}

impl Drop for Injector {
    fn drop(&mut self) {
        self.queue = None;
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

struct Worker {
    area: Area,
    desktop: Option<ThreadDesktop>,
    keys: HashSet<i64>,
    buttons: HashSet<i64>,
    /// Modifiers held only because an action's flags asked for them (on-screen keyboards send no modifier keys).
    borrowed: HashSet<i64>,
}

impl Worker {
    fn new(area: Area) -> Self {
        Self {
            area,
            desktop: ThreadDesktop::attach(),
            keys: HashSet::new(),
            buttons: HashSet::new(),
            borrowed: HashSet::new(),
        }
    }

    fn run(mut self, actions: &Receiver<Action>) {
        for action in actions {
            self.apply(action);
        }
        self.reset();
    }

    fn apply(&mut self, action: Action) {
        match action.kind {
            Kind::Reset => self.reset(),
            Kind::KeyDown | Kind::KeyUp => {
                if scan_code(action.code).is_none() {
                    return;
                }
                let down = action.kind == Kind::KeyDown;
                if !is_modifier(action.code) {
                    self.borrow_modifiers(action.flags);
                }
                if down {
                    self.keys.insert(action.code);
                } else if !self.keys.remove(&action.code) {
                    self.borrow_modifiers(0);
                    return;
                }
                self.key(action.code, down);
                if !down {
                    self.borrow_modifiers(0);
                }
            }
            Kind::Move => self.point(&action, MOUSE_EVENT_FLAGS(0), 0),
            Kind::Down | Kind::Up => {
                let down = action.kind == Kind::Down;
                self.borrow_modifiers(action.flags);
                if down {
                    self.buttons.insert(action.code);
                } else if !self.buttons.remove(&action.code) {
                    self.borrow_modifiers(0);
                    return;
                }
                self.point(&action, button(action.code, down), 0);
                if !down {
                    self.borrow_modifiers(0);
                }
            }
            Kind::Scroll => {
                self.borrow_modifiers(action.flags);
                // Browsers report 100 pixels for one wheel notch, Windows 120 units.
                self.point(
                    &action,
                    MOUSEEVENTF_WHEEL,
                    (action.delta * 120 / 100) as i32,
                );
                self.borrow_modifiers(0);
            }
            Kind::Quality | Kind::Allowed | Kind::ViewOnly => {}
        }
    }

    fn borrow_modifiers(&mut self, flags: i64) {
        for (flag, key) in MODIFIERS {
            let held = holders(flag).iter().any(|k| self.keys.contains(k));
            let wanted = flags & flag != 0 && !held;
            if wanted && self.borrowed.insert(key) {
                self.key(key, true);
            } else if !wanted && self.borrowed.remove(&key) && !held {
                self.key(key, false);
            }
        }
    }

    fn reset(&mut self) {
        for code in std::mem::take(&mut self.keys) {
            self.key(code, false);
        }
        self.borrow_modifiers(0);
        for code in std::mem::take(&mut self.buttons) {
            self.mouse(button(code, false), 0, 0, 0);
        }
    }

    fn key(&mut self, mac: i64, down: bool) {
        let Some(code) = scan_code(mac) else { return };
        let mut flags = KEYEVENTF_SCANCODE;
        if code & 0x100 != 0 {
            flags |= KEYEVENTF_EXTENDEDKEY;
        }
        if !down {
            flags |= KEYEVENTF_KEYUP;
        }
        let ki = KEYBDINPUT {
            wScan: code & 0xff,
            dwFlags: flags,
            ..Default::default()
        };
        self.inject(INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 { ki },
        });
    }

    fn point(&mut self, action: &Action, event: MOUSE_EVENT_FLAGS, data: i32) {
        let area = *self.area.lock().unwrap_or_else(|e| e.into_inner());
        let (width, height) = (
            f64::from(area.right - area.left),
            f64::from(area.bottom - area.top),
        );
        if width < 1.0 || height < 1.0 {
            return;
        }
        let x = f64::from(area.left) + (action.x * width).min(width - 1.0);
        let y = f64::from(area.top) + (action.y * height).min(height - 1.0);
        let screen = |index| f64::from(unsafe { GetSystemMetrics(index) });
        // Absolute coordinates run from 0 to 65535 over all displays; aim at the middle of the pixel.
        let scale = |v: f64, origin: f64, size: f64| {
            ((v.floor() - origin + 0.5) * 65536.0 / size.max(1.0)) as i32
        };
        let dx = scale(x, screen(SM_XVIRTUALSCREEN), screen(SM_CXVIRTUALSCREEN));
        let dy = scale(y, screen(SM_YVIRTUALSCREEN), screen(SM_CYVIRTUALSCREEN));
        self.mouse(
            event | MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
            dx,
            dy,
            data,
        );
    }

    fn mouse(&mut self, flags: MOUSE_EVENT_FLAGS, dx: i32, dy: i32, data: i32) {
        let mi = MOUSEINPUT {
            dx,
            dy,
            mouseData: data as u32,
            dwFlags: flags,
            ..Default::default()
        };
        self.inject(INPUT {
            r#type: INPUT_MOUSE,
            Anonymous: INPUT_0 { mi },
        });
    }

    fn inject(&mut self, input: INPUT) {
        let send = || unsafe { SendInput(&[input], size_of::<INPUT>() as i32) } == 1;
        if send() {
            return;
        }
        // The visible desktop changed (lock screen, elevation prompt). Follow it and try once more.
        self.desktop = ThreadDesktop::attach();
        if !send() {
            log("input_blocked");
        }
    }
}

/// Viewer button 0 is the primary button, wherever this computer's owner has put it.
fn button(code: i64, down: bool) -> MOUSE_EVENT_FLAGS {
    let right = (code == 1) != (unsafe { GetSystemMetrics(SM_SWAPBUTTON) } != 0);
    match (right, down) {
        (false, true) => MOUSEEVENTF_LEFTDOWN,
        (false, false) => MOUSEEVENTF_LEFTUP,
        (true, true) => MOUSEEVENTF_RIGHTDOWN,
        (true, false) => MOUSEEVENTF_RIGHTUP,
    }
}
