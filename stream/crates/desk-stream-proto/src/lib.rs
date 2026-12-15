//! Desk Stream wire protocol, sans-I/O.
//!
//! Everything here turns bytes into typed values and back. Nothing opens sockets, reads clocks
//! or spawns threads: time is passed in by the caller ([`Instant`](std::time::Instant) values or
//! plain milliseconds) and randomness through [`ring::rand::SecureRandom`]. Every parser takes
//! untrusted input, returns [`Result`], never panics, and bounds its allocations by the protocol
//! maxima in `docs/stream/protocol/`.
#![forbid(unsafe_code)]
#![warn(clippy::indexing_slicing)]

pub mod control;
pub mod crypto;
pub mod error;
pub mod fec;
pub mod http;
pub mod identity;
pub mod nvhttp;
pub mod pairing;
pub mod recovery;
pub mod rtsp;
pub mod sim;
pub mod util;
pub mod video;
pub mod x509;

pub use error::{Error, ErrorCode, Result};
