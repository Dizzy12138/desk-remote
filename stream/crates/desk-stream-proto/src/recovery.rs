//! Loss recovery policy ([03 §V-8]): decides when to ask the host for an IDR or a
//! reference-frame invalidation, and which frames may be handed to the decoder.
//!
//! The host never retransmits. After a loss every later P-frame references missing data, so
//! frames are withheld until a frame that does not depend on the loss arrives: an IDR
//! (`frameType` 2) or, after RFI, a frame of type 5 newer than the invalidated range.

use crate::video::frame_type;

/// Something the session must send on the control stream.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Action {
    /// Send *Request IDR* (`0x0302`).
    RequestIdr,
    /// Send *Invalidate Reference Frames* (`0x0301`).
    InvalidateRefFrames {
        /// First lost frame.
        first: u32,
        /// Last lost frame.
        last: u32,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum State {
    /// No frame seen yet: the first delivered frame must be an IDR.
    Start,
    Healthy,
    /// Waiting for an IDR (or a type-5 frame newer than `last_lost` when RFI was sent).
    Recovering {
        last_lost: u32,
        since_ms: u64,
        rfi: bool,
        idr_sent_ms: Option<u64>,
    },
}

/// Recovery state machine. Time is injected in milliseconds.
#[derive(Debug, Clone)]
pub struct Recovery {
    rfi_supported: bool,
    state: State,
    /// Fall back to an IDR request after this long without recovery (spec: about 1 s).
    pub fallback_ms: u64,
    /// Minimum spacing between repeated IDR requests.
    pub idr_retry_ms: u64,
    dropped: u64,
}

impl Recovery {
    /// `rfi_supported`: DESCRIBE advertised `refPicInvalidation`.
    pub fn new(rfi_supported: bool) -> Self {
        Self { rfi_supported, state: State::Start, fallback_ms: 1000, idr_retry_ms: 1000, dropped: 0 }
    }

    /// Frames withheld from the decoder so far.
    pub fn dropped_frames(&self) -> u64 {
        self.dropped
    }

    /// Whether frames are currently being withheld.
    pub fn is_recovering(&self) -> bool {
        matches!(self.state, State::Recovering { .. })
    }

    /// Frames `first..=last` were lost.
    pub fn on_frames_lost(&mut self, first: u32, last: u32, now_ms: u64) -> Option<Action> {
        match self.state {
            State::Recovering { last_lost, since_ms, rfi, idr_sent_ms } => {
                // Already recovering: widen the range; an RFI for the new range keeps the
                // host's references consistent, otherwise the pending IDR covers it.
                let last_lost = if last.wrapping_sub(last_lost) as i32 > 0 { last } else { last_lost };
                self.state = State::Recovering { last_lost, since_ms, rfi, idr_sent_ms };
                if rfi && self.rfi_supported {
                    return Some(Action::InvalidateRefFrames { first, last });
                }
                None
            }
            State::Start | State::Healthy => {
                if self.rfi_supported && self.state == State::Healthy {
                    self.state = State::Recovering { last_lost: last, since_ms: now_ms, rfi: true, idr_sent_ms: None };
                    Some(Action::InvalidateRefFrames { first, last })
                } else {
                    self.state =
                        State::Recovering { last_lost: last, since_ms: now_ms, rfi: false, idr_sent_ms: Some(now_ms) };
                    Some(Action::RequestIdr)
                }
            }
        }
    }

    /// A complete frame arrived. Returns whether it may be decoded, and maybe an action.
    pub fn on_frame(&mut self, frame_index: u32, ftype: u8, now_ms: u64) -> (bool, Option<Action>) {
        match self.state {
            State::Healthy => (true, None),
            State::Start => {
                if ftype == frame_type::IDR {
                    self.state = State::Healthy;
                    (true, None)
                } else {
                    self.dropped += 1;
                    self.state = State::Recovering {
                        last_lost: frame_index,
                        since_ms: now_ms,
                        rfi: false,
                        idr_sent_ms: Some(now_ms),
                    };
                    (false, Some(Action::RequestIdr))
                }
            }
            State::Recovering { last_lost, rfi, .. } => {
                let newer = frame_index.wrapping_sub(last_lost) as i32 > 0;
                if ftype == frame_type::IDR || (rfi && ftype == frame_type::AFTER_RFI && newer) {
                    self.state = State::Healthy;
                    (true, None)
                } else {
                    self.dropped += 1;
                    (false, self.poll(now_ms))
                }
            }
        }
    }

    /// Periodic check: the IDR fallback and retries.
    pub fn poll(&mut self, now_ms: u64) -> Option<Action> {
        if let State::Recovering { last_lost, since_ms, rfi, idr_sent_ms } = self.state {
            let due = match idr_sent_ms {
                None => now_ms.saturating_sub(since_ms) >= self.fallback_ms,
                Some(t) => now_ms.saturating_sub(t) >= self.idr_retry_ms,
            };
            if due {
                self.state = State::Recovering { last_lost, since_ms, rfi, idr_sent_ms: Some(now_ms) };
                return Some(Action::RequestIdr);
            }
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn first_frame_must_be_idr() {
        let mut r = Recovery::new(false);
        assert_eq!(r.on_frame(1, frame_type::P, 0), (false, Some(Action::RequestIdr)));
        assert_eq!(r.on_frame(2, frame_type::P, 10), (false, None));
        assert_eq!(r.on_frame(3, frame_type::IDR, 20), (true, None));
        assert_eq!(r.on_frame(4, frame_type::P, 30), (true, None));
        assert_eq!(r.dropped_frames(), 2);
    }

    #[test]
    fn loss_without_rfi_requests_idr_and_retries() {
        let mut r = Recovery::new(false);
        assert!(r.on_frame(1, frame_type::IDR, 0).0);
        assert_eq!(r.on_frames_lost(2, 2, 100), Some(Action::RequestIdr));
        assert_eq!(r.on_frames_lost(3, 3, 120), None);
        assert_eq!(r.on_frame(4, frame_type::P, 130), (false, None));
        assert_eq!(r.poll(1099), None);
        assert_eq!(r.poll(1100), Some(Action::RequestIdr));
        assert_eq!(r.on_frame(9, frame_type::IDR, 1200), (true, None));
        assert!(!r.is_recovering());
    }

    #[test]
    fn rfi_path_and_fallback() {
        let mut r = Recovery::new(true);
        r.on_frame(1, frame_type::IDR, 0);
        assert_eq!(r.on_frames_lost(5, 6, 100), Some(Action::InvalidateRefFrames { first: 5, last: 6 }));
        // A type-5 frame inside the lost range does not end recovery.
        assert!(!r.on_frame(6, frame_type::AFTER_RFI, 110).0);
        assert!(r.on_frame(8, frame_type::AFTER_RFI, 120).0);
        // No recovery frame within 1 s → IDR fallback.
        assert_eq!(r.on_frames_lost(10, 10, 200), Some(Action::InvalidateRefFrames { first: 10, last: 10 }));
        assert_eq!(r.poll(1199), None);
        assert_eq!(r.poll(1200), Some(Action::RequestIdr));
        assert!(r.on_frame(30, frame_type::IDR, 1300).0);
    }
}
