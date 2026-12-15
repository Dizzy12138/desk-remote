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
    /// Last frame handed to the decoder.
    last_delivered: Option<u32>,
}

/// A decoder failure further back than this many frames is answered with an IDR, not an RFI.
pub const MAX_RFI_SPAN: u32 = 120;

impl Recovery {
    /// `rfi_supported`: DESCRIBE advertised `refPicInvalidation`.
    pub fn new(rfi_supported: bool) -> Self {
        Self {
            rfi_supported,
            state: State::Start,
            fallback_ms: 1000,
            idr_retry_ms: 1000,
            dropped: 0,
            last_delivered: None,
        }
    }

    /// The decoder failed on `frame_index` (reported by the platform layer). Every frame from
    /// it up to the last one delivered may be corrupt, so this is handled like the loss of that
    /// range: an RFI when supported and the range is short, otherwise an IDR. Frames are withheld
    /// until the recovery frame arrives.
    pub fn on_decode_failure(&mut self, frame_index: u32, now_ms: u64) -> Option<Action> {
        let Some(last) = self.last_delivered else {
            // Nothing was delivered yet (or the index is meaningless): only an IDR helps.
            return self.force_idr(frame_index, now_ms);
        };
        let behind = last.wrapping_sub(frame_index);
        // A failure "ahead" of the last delivered frame cannot be; treat the index as unknown.
        if behind as i32 >= 0 && behind <= MAX_RFI_SPAN {
            self.on_frames_lost(frame_index, last, now_ms)
        } else {
            self.force_idr(last, now_ms)
        }
    }

    fn force_idr(&mut self, last_lost: u32, now_ms: u64) -> Option<Action> {
        if let State::Recovering { rfi: false, .. } = self.state {
            return None; // an IDR request is already pending (and retried by `poll`)
        }
        self.state = State::Recovering { last_lost, since_ms: now_ms, rfi: false, idr_sent_ms: Some(now_ms) };
        Some(Action::RequestIdr)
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
        let r = self.classify(frame_index, ftype, now_ms);
        if r.0 {
            self.last_delivered = Some(frame_index);
        }
        r
    }

    fn classify(&mut self, frame_index: u32, ftype: u8, now_ms: u64) -> (bool, Option<Action>) {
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

    #[test]
    fn decode_failure_before_any_frame_requests_idr_once() {
        let mut r = Recovery::new(true);
        assert_eq!(r.on_decode_failure(0, 0), Some(Action::RequestIdr));
        assert_eq!(r.on_decode_failure(0, 10), None);
        assert_eq!(r.poll(1000), Some(Action::RequestIdr));
        assert!(r.on_frame(3, frame_type::IDR, 1100).0);
    }

    #[test]
    fn decode_failure_with_rfi_invalidates_up_to_last_delivered() {
        let mut r = Recovery::new(true);
        for (i, t) in [(1, frame_type::IDR), (2, frame_type::P), (3, frame_type::P), (4, frame_type::P)] {
            assert!(r.on_frame(i, t, 0).0);
        }
        assert_eq!(r.on_decode_failure(2, 50), Some(Action::InvalidateRefFrames { first: 2, last: 4 }));
        // P-frames are withheld until a type-5 frame newer than 4.
        assert!(!r.on_frame(5, frame_type::P, 60).0);
        assert!(r.on_frame(6, frame_type::AFTER_RFI, 70).0);
        assert!(!r.is_recovering());
    }

    #[test]
    fn decode_failure_without_rfi_or_far_back_requests_idr() {
        let mut r = Recovery::new(false);
        assert!(r.on_frame(10, frame_type::IDR, 0).0);
        assert_eq!(r.on_decode_failure(10, 5), Some(Action::RequestIdr));
        assert!(!r.on_frame(11, frame_type::P, 6).0);
        assert!(r.on_frame(12, frame_type::IDR, 7).0);

        let mut r = Recovery::new(true);
        assert!(r.on_frame(500, frame_type::IDR, 0).0);
        // Too far back for an RFI, or "ahead" of the last delivered frame: IDR.
        assert_eq!(r.on_decode_failure(500 - MAX_RFI_SPAN - 1, 5), Some(Action::RequestIdr));
        let mut r = Recovery::new(true);
        assert!(r.on_frame(500, frame_type::IDR, 0).0);
        assert_eq!(r.on_decode_failure(501, 5), Some(Action::RequestIdr));
    }
}
