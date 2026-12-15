//! Encrypted control-stream messages ([05 §C-3, §C-4]). The ENet transport lives in the session
//! layer; this module turns messages into ENet payloads and back.

use crate::crypto::{control_nonce, Direction, GcmKey, TAG_LEN};
use crate::error::{Error, ErrorCode, Result};
use crate::util::Reader;

/// Envelope type for encrypted messages.
pub const ENVELOPE_TYPE: u16 = 0x0001;
/// Envelope header size (`type`, `length`, `seq`, `tag`).
pub const ENVELOPE_HEADER_LEN: usize = 24;
/// Largest control message we accept from the host (the largest known one is 29 bytes).
pub const MAX_MESSAGE_LEN: usize = 4096;

/// Client → host message ids ([05 §C-4.1]).
pub mod client_id {
    /// Start A.
    pub const START_A: u16 = 0x0305;
    /// Start B.
    pub const START_B: u16 = 0x0307;
    /// Periodic ping (keep-alive).
    pub const PING: u16 = 0x0200;
    /// Loss statistics.
    pub const LOSS_STATS: u16 = 0x0201;
    /// Invalidate reference frames.
    pub const INVALIDATE_REF_FRAMES: u16 = 0x0301;
    /// Request IDR.
    pub const REQUEST_IDR: u16 = 0x0302;
    /// Input.
    pub const INPUT: u16 = 0x0206;
}

/// Host → client message ids ([05 §C-4.2]).
pub mod host_id {
    /// Rumble.
    pub const RUMBLE: u16 = 0x010b;
    /// Trigger rumble.
    pub const TRIGGER_RUMBLE: u16 = 0x5500;
    /// Motion event rate.
    pub const MOTION_EVENT: u16 = 0x5501;
    /// RGB LED.
    pub const RGB_LED: u16 = 0x5502;
    /// Adaptive triggers.
    pub const ADAPTIVE_TRIGGERS: u16 = 0x5503;
    /// Player LEDs.
    pub const PLAYER_LEDS: u16 = 0x5504;
    /// HDR mode.
    pub const HDR_MODE: u16 = 0x010e;
    /// Termination.
    pub const TERMINATION: u16 = 0x0109;
}

/// The graceful termination reason ([05 §C-4.8]).
pub const TERMINATION_GRACEFUL: u32 = 0x8003_0023;

/// Client → host messages phase 0 sends.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClientMessage {
    /// Start A (`0x0305`).
    StartA,
    /// Start B (`0x0307`).
    StartB,
    /// Keep-alive (`0x0200`).
    Ping,
    /// Request an IDR (`0x0302`).
    RequestIdr,
    /// Invalidate reference frames `first..=last` (`0x0301`).
    InvalidateRefFrames {
        /// First frame index.
        first: i64,
        /// Last frame index.
        last: i64,
    },
    /// Loss statistics (`0x0201`).
    LossStats {
        /// Packets lost since the last report.
        lost_packets: i32,
        /// Milliseconds since the last report.
        interval_ms: i32,
        /// Last frame index received intact.
        last_good_frame: i32,
    },
}

impl ClientMessage {
    /// Inner type and payload.
    pub fn encode_inner(&self, out: &mut Vec<u8>) {
        let (ty, start) = (self.type_id(), out.len());
        out.extend_from_slice(&ty.to_le_bytes());
        out.extend_from_slice(&[0, 0]);
        match *self {
            Self::StartA | Self::StartB | Self::Ping | Self::RequestIdr => {}
            Self::InvalidateRefFrames { first, last } => {
                out.extend_from_slice(&first.to_le_bytes());
                out.extend_from_slice(&last.to_le_bytes());
            }
            Self::LossStats { lost_packets, interval_ms, last_good_frame } => {
                for v in [lost_packets, interval_ms, 0, last_good_frame] {
                    out.extend_from_slice(&v.to_le_bytes());
                }
            }
        }
        let payload_len = (out.len() - start - 4) as u16;
        if let Some(l) = out.get_mut(start + 2..start + 4) {
            l.copy_from_slice(&payload_len.to_le_bytes());
        }
    }

    /// Message id.
    pub const fn type_id(&self) -> u16 {
        match self {
            Self::StartA => client_id::START_A,
            Self::StartB => client_id::START_B,
            Self::Ping => client_id::PING,
            Self::RequestIdr => client_id::REQUEST_IDR,
            Self::InvalidateRefFrames { .. } => client_id::INVALIDATE_REF_FRAMES,
            Self::LossStats { .. } => client_id::LOSS_STATS,
        }
    }
}

/// Host → client messages.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HostMessage {
    /// Termination with a reason code.
    Termination {
        /// Reason (`0x80030023` = graceful).
        reason: u32,
    },
    /// HDR mode change.
    HdrMode {
        /// HDR on.
        enabled: bool,
        /// Raw metadata (layout `UNRESOLVED U-10`).
        metadata: Vec<u8>,
    },
    /// Rumble.
    Rumble {
        /// Controller number.
        controller: u16,
        /// Low-frequency motor.
        low: u16,
        /// High-frequency motor.
        high: u16,
    },
    /// Any other message (controller feedback phase 0 does not act on).
    Other {
        /// Message id.
        type_id: u16,
        /// Payload.
        payload: Vec<u8>,
    },
}

/// Seals client messages with an incrementing sequence number and opens host messages.
#[derive(Debug)]
pub struct ControlCipher {
    key: GcmKey,
    send_seq: u32,
    last_recv_seq: Option<u32>,
    scratch: Vec<u8>,
}

impl ControlCipher {
    /// Uses the session `rikey`.
    pub fn new(key: &[u8; 16]) -> Result<Self> {
        Ok(Self { key: GcmKey::new(key)?, send_seq: 0, last_recv_seq: None, scratch: Vec::with_capacity(64) })
    }

    /// Next sequence number that will be used.
    pub fn send_seq(&self) -> u32 {
        self.send_seq
    }

    /// Builds the ENet payload for a message.
    pub fn seal(&mut self, msg: &ClientMessage) -> Result<Vec<u8>> {
        self.scratch.clear();
        msg.encode_inner(&mut self.scratch);
        let seq = self.send_seq;
        self.send_seq =
            self.send_seq.checked_add(1).ok_or_else(|| Error::new(ErrorCode::Control, "control sequence exhausted"))?;
        let n = self.scratch.len();
        let length = u16::try_from(4 + TAG_LEN + n).map_err(|_| Error::too_large("control message too large"))?;
        let mut out = Vec::with_capacity(ENVELOPE_HEADER_LEN + n);
        out.extend_from_slice(&ENVELOPE_TYPE.to_le_bytes());
        out.extend_from_slice(&length.to_le_bytes());
        out.extend_from_slice(&seq.to_le_bytes());
        out.extend_from_slice(&[0u8; TAG_LEN]);
        out.extend_from_slice(&self.scratch);
        let tag = self.key.seal(
            control_nonce(seq, Direction::ClientToHost),
            out.get_mut(ENVELOPE_HEADER_LEN..).unwrap_or_default(),
        )?;
        if let Some(t) = out.get_mut(8..ENVELOPE_HEADER_LEN) {
            t.copy_from_slice(&tag);
        }
        Ok(out)
    }

    /// Opens a host ENet payload.
    pub fn open(&mut self, payload: &[u8]) -> Result<HostMessage> {
        if payload.len() > MAX_MESSAGE_LEN {
            return Err(Error::too_large("control message too large"));
        }
        let mut r = Reader::new(payload);
        if r.u16_le()? != ENVELOPE_TYPE {
            return Err(Error::malformed("control: unencrypted message in encrypted mode"));
        }
        let length = usize::from(r.u16_le()?);
        let seq = r.u32_le()?;
        let tag = r.array::<TAG_LEN>()?;
        let ct_len = length.checked_sub(4 + TAG_LEN).ok_or_else(|| Error::malformed("control: runt envelope"))?;
        let mut inner = r.take(ct_len)?.to_vec();
        self.key.open(control_nonce(seq, Direction::HostToClient), &tag, &mut inner)?;
        if let Some(prev) = self.last_recv_seq {
            if seq <= prev {
                return Err(Error::crypto("control: replayed or reordered host sequence number"));
            }
        }
        self.last_recv_seq = Some(seq);
        decode_inner(&inner)
    }
}

/// Decodes an inner (decrypted) host message.
pub fn decode_inner(inner: &[u8]) -> Result<HostMessage> {
    let mut r = Reader::new(inner);
    let type_id = r.u16_le()?;
    let _declared_len = r.u16_le()?;
    let payload = r.rest();
    let mut p = Reader::new(payload);
    Ok(match type_id {
        ENVELOPE_TYPE => return Err(Error::malformed("control: nested envelope")),
        host_id::TERMINATION => HostMessage::Termination { reason: p.u32_be()? },
        host_id::HDR_MODE => HostMessage::HdrMode { enabled: p.u8()? != 0, metadata: p.rest().to_vec() },
        host_id::RUMBLE => {
            let _filler = p.u32_le()?;
            HostMessage::Rumble { controller: p.u16_le()?, low: p.u16_le()?, high: p.u16_le()? }
        }
        _ => HostMessage::Other { type_id, payload: payload.to_vec() },
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::crypto::control_nonce;

    fn host_seal(key: &[u8; 16], seq: u32, inner: &[u8]) -> Vec<u8> {
        let k = GcmKey::new(key).unwrap();
        let mut ct = inner.to_vec();
        let tag = k.seal(control_nonce(seq, Direction::HostToClient), &mut ct).unwrap();
        let mut out = Vec::new();
        out.extend_from_slice(&1u16.to_le_bytes());
        out.extend_from_slice(&((20 + ct.len()) as u16).to_le_bytes());
        out.extend_from_slice(&seq.to_le_bytes());
        out.extend_from_slice(&tag);
        out.extend_from_slice(&ct);
        out
    }

    #[test]
    fn seal_layout_and_inner() {
        let mut c = ControlCipher::new(&[3; 16]).unwrap();
        let m = c.seal(&ClientMessage::InvalidateRefFrames { first: 5, last: 9 }).unwrap();
        assert_eq!(m.len(), 24 + 4 + 16);
        assert_eq!(&m[0..2], &[1, 0]);
        assert_eq!(u16::from_le_bytes([m[2], m[3]]), 4 + 16 + 20);
        assert_eq!(&m[4..8], &0u32.to_le_bytes());
        // Decrypt as the host would.
        let k = GcmKey::new(&[3; 16]).unwrap();
        let mut inner = m[24..].to_vec();
        k.open(control_nonce(0, Direction::ClientToHost), &m[8..24], &mut inner).unwrap();
        assert_eq!(&inner[..4], &[0x01, 0x03, 16, 0]);
        assert_eq!(i64::from_le_bytes(inner[4..12].try_into().unwrap()), 5);
        let m2 = c.seal(&ClientMessage::Ping).unwrap();
        assert_eq!(&m2[4..8], &1u32.to_le_bytes());
    }

    #[test]
    fn open_host_messages() {
        let key = [9u8; 16];
        let mut c = ControlCipher::new(&key).unwrap();
        let mut inner = vec![0x09, 0x01, 4, 0];
        inner.extend_from_slice(&TERMINATION_GRACEFUL.to_be_bytes());
        assert_eq!(
            c.open(&host_seal(&key, 0, &inner)).unwrap(),
            HostMessage::Termination { reason: TERMINATION_GRACEFUL }
        );
        // Replay is rejected.
        assert!(c.open(&host_seal(&key, 0, &inner)).is_err());
        // Tampering is rejected.
        let mut bad = host_seal(&key, 5, &inner);
        let last = bad.len() - 1;
        bad[last] ^= 0x80;
        assert!(c.open(&bad).is_err());
        // Truncated / runt input never panics.
        for n in 0..30 {
            let _ = c.open(&host_seal(&key, 7, &inner)[..n.min(28)]);
        }
        assert!(decode_inner(&[1, 0, 0, 0]).is_err());
    }
}
