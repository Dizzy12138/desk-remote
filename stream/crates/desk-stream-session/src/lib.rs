//! Desk Stream session layer: blocking I/O on dedicated threads, no async runtime.
#![forbid(unsafe_code)]

pub mod cancel;
pub mod clock;
pub mod events;
pub mod host;
pub mod https;
pub mod identity;
pub mod rtsp;
pub mod session;
pub mod video;

use desk_stream_proto::{Error, ErrorCode};

pub use cancel::Cancel;
pub use desk_stream_proto::rtsp::Codec;
pub use events::{Handler, SessionConfig, Stage, StageEvent, Stats, Termination, VideoFrame};
pub use session::Session;

/// Maps an I/O error to a stable code.
pub(crate) fn io_err(e: &std::io::Error, what: &str) -> Error {
    use std::io::ErrorKind;
    let code = match e.kind() {
        ErrorKind::TimedOut | ErrorKind::WouldBlock => ErrorCode::Timeout,
        _ => ErrorCode::Io,
    };
    Error::new(code, format!("{what}: {e}"))
}
