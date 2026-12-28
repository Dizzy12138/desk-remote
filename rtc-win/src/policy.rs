//! Pure rules shared with the Mac helper (rtc-mac/Sources/TransportPolicy). Keep the numbers in step.

/// Accepts UDP host/srflx/prflx candidates only. Desk Remote never relays.
pub fn direct_candidate(line: &str) -> bool {
    let lower = line.to_ascii_lowercase();
    let fields: Vec<&str> = lower.split(' ').collect();
    !line.contains(['\r', '\n'])
        && fields.len() >= 8
        && fields[0].starts_with("candidate:")
        && fields[2] == "udp"
        && fields[6] == "typ"
        && matches!(fields[7], "host" | "srflx" | "prflx")
}

/// The viewer's answer: DTLS with SHA-256, one video section, data channels, and no embedded candidates.
pub fn acceptable_answer(sdp: &str) -> bool {
    let sdp = sdp.to_ascii_lowercase();
    !sdp.contains("a=candidate:")
        && !sdp.contains("m=audio")
        && sdp.contains("a=fingerprint:sha-256 ")
        && sdp.contains("udp/tls/rtp/savpf")
        && sdp.contains("m=application 9 udp/dtls/sctp webrtc-datachannel")
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Quality {
    Auto,
    Hd,
    FullHd,
    Ultra,
}

impl Quality {
    pub fn from_code(code: i64) -> Option<Self> {
        Some(match code {
            0 => Self::Auto,
            1 => Self::Hd,
            2 => Self::FullHd,
            3 => Self::Ultra,
            _ => return None,
        })
    }

    pub fn height(self) -> u32 {
        match self {
            Self::Hd => 720,
            Self::Ultra => 2160,
            Self::Auto | Self::FullHd => 1080,
        }
    }
}

/// Bitrate ceiling on top of the congestion estimate, with slow recovery after loss.
pub struct Ceiling {
    pub bps: u64,
    maximum: u64,
    clean: u32,
    cooldown: u32,
}

impl Ceiling {
    pub fn new(ultra: bool) -> Self {
        Self {
            bps: if ultra { 24_000_000 } else { 8_000_000 },
            maximum: if ultra { 48_000_000 } else { 16_000_000 },
            clean: 0,
            cooldown: 0,
        }
    }

    pub fn maximum(&self) -> u64 {
        self.maximum
    }

    /// One receiver report. Returns whether the ceiling changed.
    pub fn sample(&mut self, loss: f64, rtt: f64, available: Option<f64>) -> bool {
        if !(0.0..=1.0).contains(&loss) || !rtt.is_finite() || rtt < 0.0 {
            return false;
        }
        let old = self.bps;
        self.cooldown = self.cooldown.saturating_sub(1);
        if loss >= 0.03 || rtt > 0.25 {
            self.clean = 0;
            if self.cooldown == 0 {
                let factor = if loss >= 0.10 { 0.55 } else { 0.8 };
                self.bps = ((self.bps as f64 * factor) as u64).max(1_500_000);
                self.cooldown = 3;
            }
        } else if loss < 0.01 && rtt < 0.15 {
            self.clean += 1;
            if self.clean >= 5 {
                let maximum = self.maximum as f64;
                let room = maximum.min((available.unwrap_or(maximum) * 1.1).max(0.0));
                self.bps = old.max((room as u64).min(old + 500_000));
                self.clean = 0;
            }
        } else {
            self.clean = 0;
        }
        self.bps != old
    }
}

/// Automatic quality: waits for sustained headroom before changing the resolution.
pub struct Resolution {
    pub current: Quality,
    votes: u32,
}

impl Resolution {
    pub fn new() -> Self {
        Self {
            current: Quality::FullHd,
            votes: 0,
        }
    }

    pub fn choose(&mut self, quality: Quality) {
        self.votes = 0;
        self.current = if quality == Quality::Auto {
            Quality::FullHd
        } else {
            quality
        };
    }

    /// One estimate per second. Returns whether the resolution changed.
    pub fn update(&mut self, bps: Option<f64>) -> bool {
        let Some(bps) = bps.filter(|b| b.is_finite() && *b > 0.0) else {
            self.votes = 0;
            return false;
        };
        let vote = (self.current == Quality::FullHd && bps < 3_000_000.0)
            || (self.current == Quality::Hd && bps > 6_000_000.0);
        self.votes = if vote { self.votes + 1 } else { 0 };
        if self.votes < if self.current == Quality::Hd { 8 } else { 3 } {
            return false;
        }
        self.current = if self.current == Quality::Hd {
            Quality::FullHd
        } else {
            Quality::Hd
        };
        self.votes = 0;
        true
    }
}

/// Encoded size for a display: its own shape, never enlarged, at most `height` high, even in both directions.
#[cfg(any(windows, test))]
pub fn encoded_size(width: u32, height: u32, limit: u32) -> (u32, u32) {
    let even = |v: f64| ((v / 2.0).round() as u32 * 2).max(2);
    let (w, h) = (f64::from(width.max(2)), f64::from(height.max(2)));
    // H.264 level 5.2 and hardware encoders stop at 4096 pixels.
    let scale = (f64::from(limit) / w.min(h))
        .min(4096.0 / w.max(h))
        .min(1.0);
    (even(w * scale), even(h * scale))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn candidates_are_direct_udp() {
        assert!(direct_candidate(
            "candidate:1 1 udp 5 192.0.2.1 4567 typ host"
        ));
        assert!(direct_candidate(
            "candidate:1 1 UDP 5 a.local 4567 typ srflx raddr 0.0.0.0 rport 0"
        ));
        for bad in [
            "",
            "candidate:1 1 tcp 5 192.0.2.1 9 typ host",
            "candidate:1 1 udp 5 192.0.2.1 4567 typ relay",
            "candidate:1 1 udp 5 192.0.2.1 4567 typ host\r\na=x",
        ] {
            assert!(!direct_candidate(bad), "{bad}");
        }
    }

    #[test]
    fn answers_are_checked() {
        let good = "v=0\r\nm=video 9 UDP/TLS/RTP/SAVPF 96\r\na=fingerprint:sha-256 AA\r\n\
                    m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n";
        assert!(acceptable_answer(good));
        assert!(!acceptable_answer(&format!(
            "{good}a=candidate:1 1 udp 1 1.1.1.1 1 typ relay\r\n"
        )));
        assert!(!acceptable_answer(&format!(
            "{good}m=audio 9 UDP/TLS/RTP/SAVPF 0\r\n"
        )));
        assert!(!acceptable_answer(&good.replace("sha-256", "sha-1")));
    }

    #[test]
    fn ceiling_backs_off_and_recovers() {
        let mut cap = Ceiling::new(false);
        assert!(cap.sample(0.2, 0.02, None));
        assert_eq!(cap.bps, 4_400_000);
        assert!(!cap.sample(0.2, 0.02, None), "cooldown");
        for _ in 0..4 {
            assert!(!cap.sample(0.0, 0.02, Some(20e6)));
        }
        assert!(cap.sample(0.0, 0.02, Some(20e6)));
        assert_eq!(cap.bps, 4_900_000);
        assert!(!cap.sample(f64::NAN, 0.0, None));
    }

    #[test]
    fn resolution_needs_sustained_change() {
        let mut r = Resolution::new();
        assert!(!r.update(Some(1e6)));
        assert!(!r.update(Some(1e6)));
        assert!(r.update(Some(1e6)));
        assert_eq!(r.current, Quality::Hd);
        for _ in 0..7 {
            assert!(!r.update(Some(9e6)));
        }
        assert!(r.update(Some(9e6)));
        assert_eq!(r.current, Quality::FullHd);
    }

    #[test]
    fn sizes_keep_the_display_shape() {
        assert_eq!(encoded_size(3840, 2160, 1080), (1920, 1080));
        assert_eq!(encoded_size(1024, 768, 1080), (1024, 768));
        assert_eq!(encoded_size(1366, 768, 720), (1280, 720));
        assert_eq!(encoded_size(1080, 1920, 720), (720, 1280));
        assert_eq!(encoded_size(5120, 1440, 2160), (4096, 1152));
    }
}
