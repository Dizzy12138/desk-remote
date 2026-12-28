//! Messages exchanged with the viewer and with the process that started this one.

use serde::{Deserialize, Serialize};

/// One line on stdin/stdout, forwarded through the lease mailbox (server/src/routes/rtc.mjs).
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Signal {
    pub kind: String,
    pub value: String,
}

pub const INPUT_CHANNEL: u16 = 0;
pub const SOUND_CHANNEL: u16 = 2;
pub const FILE_CHANNEL: u16 = 4;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Kind {
    Quality,
    Allowed,
    ViewOnly,
    Move,
    Down,
    Up,
    Scroll,
    KeyDown,
    KeyUp,
    Reset,
}

/// Every field is required on the wire.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct Action {
    pub kind: Kind,
    pub x: f64,
    pub y: f64,
    pub code: i64,
    pub flags: i64,
    pub delta: i64,
}

impl Action {
    pub fn new(kind: Kind) -> Self {
        Self {
            kind,
            x: 0.0,
            y: 0.0,
            code: 0,
            flags: 0,
            delta: 0,
        }
    }

    pub fn parse(data: &[u8]) -> Option<Self> {
        if data.len() > 512 {
            return None;
        }
        serde_json::from_slice(data).ok().filter(Self::valid)
    }

    fn valid(&self) -> bool {
        let point = (0.0..=1.0).contains(&self.x) && (0.0..=1.0).contains(&self.y);
        match self.kind {
            Kind::Move | Kind::Down | Kind::Up => point && (0..=1).contains(&self.code),
            Kind::Scroll => point && (-500..=500).contains(&self.delta),
            Kind::KeyDown | Kind::KeyUp => (0..=127).contains(&self.code),
            _ => true,
        }
    }

    pub fn bytes(&self) -> Vec<u8> {
        serde_json::to_vec(self).expect("plain structure")
    }
}

/// Up to 5 ms of interleaved 16-bit stereo behind a sequence number.
pub fn sound_packet(sequence: u32, samples: &[i16]) -> Vec<u8> {
    let mut packet = Vec::with_capacity(4 + samples.len() * 2);
    packet.extend_from_slice(&sequence.to_le_bytes());
    for sample in samples {
        packet.extend_from_slice(&sample.to_le_bytes());
    }
    packet
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn actions_match_the_viewer() {
        let action =
            Action::parse(br#"{"kind":"keyDown","x":0,"y":0,"code":8,"flags":1048576,"delta":0}"#)
                .unwrap();
        assert_eq!(
            (action.kind, action.code, action.flags),
            (Kind::KeyDown, 8, 0x100000)
        );
        for bad in [
            r#"{"kind":"move","x":0.5,"y":0.5,"code":0,"flags":0}"#,
            r#"{"kind":"move","x":1.5,"y":0.5,"code":0,"flags":0,"delta":0}"#,
            r#"{"kind":"scroll","x":0.5,"y":0.5,"code":0,"flags":0,"delta":501}"#,
            r#"{"kind":"keyDown","x":0,"y":0,"code":300,"flags":0,"delta":0}"#,
            r#"{"kind":"run","x":0,"y":0,"code":0,"flags":0,"delta":0}"#,
        ] {
            assert!(Action::parse(bad.as_bytes()).is_none(), "{bad}");
        }
        let allowed = String::from_utf8(Action::new(Kind::ViewOnly).bytes()).unwrap();
        assert_eq!(
            allowed,
            r#"{"kind":"viewOnly","x":0.0,"y":0.0,"code":0,"flags":0,"delta":0}"#
        );
    }

    #[test]
    fn sound_is_little_endian() {
        assert_eq!(sound_packet(1, &[-2, 3]), [1, 0, 0, 0, 0xfe, 0xff, 3, 0]);
    }
}
