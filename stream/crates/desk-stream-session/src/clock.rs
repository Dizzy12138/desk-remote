//! The core's monotonic clock. Stage events, access units and statistics carry timestamps in
//! nanoseconds on this clock so the platform layer can compare them with [`now_ns`] (exported as
//! `ds_clock_now_ns`), e.g. to measure the time from AU completion to display.
//!
//! The epoch is fixed the first time the clock is used in the process; values only make sense
//! relative to each other.

use std::sync::OnceLock;
use std::time::Instant;

static EPOCH: OnceLock<Instant> = OnceLock::new();

/// The process-wide epoch (set on first use).
pub fn epoch() -> Instant {
    *EPOCH.get_or_init(Instant::now)
}

/// Nanoseconds from the epoch to `t` (0 if `t` precedes it).
pub fn to_ns(t: Instant) -> u64 {
    u64::try_from(t.saturating_duration_since(epoch()).as_nanos()).unwrap_or(u64::MAX)
}

/// Nanoseconds since the epoch, now.
pub fn now_ns() -> u64 {
    // Initialise the epoch before reading the time so the first call returns ~0, not a huge value.
    let e = epoch();
    u64::try_from(Instant::now().saturating_duration_since(e).as_nanos()).unwrap_or(u64::MAX)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn monotonic_and_consistent() {
        let a = now_ns();
        let t = Instant::now();
        let b = now_ns();
        assert!(a <= to_ns(t) && to_ns(t) <= b);
        std::thread::sleep(std::time::Duration::from_millis(2));
        assert!(now_ns() >= b + 1_000_000);
    }
}
