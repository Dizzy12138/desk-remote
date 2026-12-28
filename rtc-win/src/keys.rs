//! The wire carries macOS virtual key codes. This maps them to PC set 1 scan codes.
//!
//! The viewer sends the platform's main shortcut key as Command: ⌘ on a Mac, Ctrl elsewhere. So Command becomes Ctrl
//! here, and Control (the Windows key on a PC keyboard) becomes the Windows key. Ctrl+C works from every viewer.

/// Scan code, with bit 8 set for extended (E0) keys.
pub fn scan_code(mac: i64) -> Option<u16> {
    const E0: u16 = 0x100;
    Some(match mac {
        0 => 0x1E,
        1 => 0x1F,
        2 => 0x20,
        3 => 0x21,
        4 => 0x23,
        5 => 0x22,
        6 => 0x2C,
        7 => 0x2D,
        8 => 0x2E,
        9 => 0x2F,
        10 => 0x56,
        11 => 0x30,
        12 => 0x10,
        13 => 0x11,
        14 => 0x12,
        15 => 0x13,
        16 => 0x15,
        17 => 0x14,
        18 => 0x02,
        19 => 0x03,
        20 => 0x04,
        21 => 0x05,
        22 => 0x07,
        23 => 0x06,
        24 => 0x0D,
        25 => 0x0A,
        26 => 0x08,
        27 => 0x0C,
        28 => 0x09,
        29 => 0x0B,
        30 => 0x1B,
        31 => 0x18,
        32 => 0x16,
        33 => 0x1A,
        34 => 0x17,
        35 => 0x19,
        36 => 0x1C,
        37 => 0x26,
        38 => 0x24,
        39 => 0x28,
        40 => 0x25,
        41 => 0x27,
        42 => 0x2B,
        43 => 0x33,
        44 => 0x35,
        45 => 0x31,
        46 => 0x32,
        47 => 0x34,
        48 => 0x0F,
        49 => 0x39,
        50 => 0x29,
        51 => 0x0E,
        53 => 0x01,
        54 => 0x1D | E0, // right Command: right Ctrl
        55 => 0x1D,      // left Command: left Ctrl
        56 => 0x2A,
        57 => 0x3A,
        58 => 0x38,
        59 => 0x5B | E0, // left Control: left Windows key
        60 => 0x36,
        61 => 0x38 | E0,
        62 => 0x5C | E0,
        65 => 0x53,
        67 => 0x37,
        69 => 0x4E,
        75 => 0x35 | E0,
        76 => 0x1C | E0,
        78 => 0x4A,
        82 => 0x52,
        83 => 0x4F,
        84 => 0x50,
        85 => 0x51,
        86 => 0x4B,
        87 => 0x4C,
        88 => 0x4D,
        89 => 0x47,
        91 => 0x48,
        92 => 0x49,
        96 => 0x3F,
        97 => 0x40,
        98 => 0x41,
        99 => 0x3D,
        100 => 0x42,
        101 => 0x43,
        103 => 0x57,
        109 => 0x44,
        111 => 0x58,
        115 => 0x47 | E0,
        116 => 0x49 | E0,
        117 => 0x53 | E0,
        118 => 0x3E,
        119 => 0x4F | E0,
        120 => 0x3C,
        121 => 0x51 | E0,
        122 => 0x3B,
        123 => 0x4B | E0,
        124 => 0x4D | E0,
        125 => 0x50 | E0,
        126 => 0x48 | E0,
        _ => return None,
    })
}

/// Modifier bit in an action's `flags` and the Mac key that stands for it.
pub const MODIFIERS: [(i64, i64); 4] =
    [(0x20000, 56), (0x40000, 59), (0x80000, 58), (0x100000, 55)];

/// Whether `mac` is itself a modifier key (left or right).
pub fn is_modifier(mac: i64) -> bool {
    matches!(mac, 54..=56 | 58..=62)
}

/// Keys that already hold a modifier down.
pub fn holders(flag: i64) -> [i64; 2] {
    match flag {
        0x20000 => [56, 60],
        0x40000 => [59, 62],
        0x80000 => [58, 61],
        _ => [55, 54],
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    #[test]
    fn every_key_maps_to_a_distinct_scan_code() {
        let mut seen = HashMap::new();
        for mac in 0..128 {
            if let Some(code) = scan_code(mac) {
                assert_eq!(
                    seen.insert(code, mac),
                    None,
                    "scan code {code:#x} is used twice"
                );
            }
        }
        assert!(seen.len() > 95);
    }

    /// Every key the browser viewer can send must do something on Windows.
    #[test]
    fn covers_the_browser_key_table() {
        let source = include_str!("../../server/web/viewer.js");
        let table = source
            .split("Object.entries({")
            .nth(1)
            .unwrap()
            .split("}));")
            .next()
            .unwrap();
        let mut count = 0;
        for entry in table.split(',').filter(|e| e.contains(':')) {
            let code: i64 = entry.split(':').nth(1).unwrap().trim().parse().unwrap();
            assert!(scan_code(code).is_some(), "{entry}");
            count += 1;
        }
        assert!(count > 90);
    }
}
