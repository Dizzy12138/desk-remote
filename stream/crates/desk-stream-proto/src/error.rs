//! Error type shared by every Desk Stream layer.
//!
//! [`ErrorCode`] values are **stable**: they are exported unchanged through the C ABI as
//! `ds_status`, so never renumber an existing variant; only append.

use std::borrow::Cow;
use std::fmt;

/// Stable error codes. The numeric value is part of the C ABI (`ds_status`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(i32)]
#[non_exhaustive]
pub enum ErrorCode {
    /// A caller passed an invalid argument (bad PIN format, zero resolution, null pointer...).
    InvalidArgument = 1,
    /// Data received from the host does not follow the protocol (bad XML, short packet...).
    Malformed = 2,
    /// Data received from the host exceeds a protocol or safety limit.
    TooLarge = 3,
    /// The host requires or offers something this client does not implement.
    Unsupported = 4,
    /// Authentication or decryption failed (AES-GCM tag, RSA signature, hash mismatch).
    Crypto = 5,
    /// Socket or file I/O error.
    Io = 6,
    /// A protocol deadline passed.
    Timeout = 7,
    /// TLS handshake or record error.
    Tls = 8,
    /// The host's certificate does not match the pinned fingerprint.
    CertificateMismatch = 9,
    /// The host rejected our client certificate (HTTP-level 401): not paired or disabled.
    NotPaired = 10,
    /// Pairing failed: wrong PIN (`paired=0`), cancelled by the operator, or expired.
    PairingRejected = 11,
    /// The host is busy (pairing already pending for this id, too many sessions, app running).
    Busy = 12,
    /// The host answered with an error status not covered by a more specific code.
    HostError = 13,
    /// The RTSP handshake failed (non-200 status, closed connection).
    Rtsp = 14,
    /// The control channel failed (ENet connect refused, disconnect).
    Control = 15,
    /// The session was terminated by the host.
    Terminated = 16,
    /// An internal invariant failed. Always a bug.
    Internal = 17,
    /// The operation was cancelled by the caller (`ds_session_stop`).
    Cancelled = 18,
}

impl ErrorCode {
    /// Stable numeric value (same as the C `ds_status`).
    pub const fn as_i32(self) -> i32 {
        self as i32
    }

    /// Short stable identifier, useful in logs and JSON.
    pub const fn name(self) -> &'static str {
        match self {
            Self::InvalidArgument => "invalid_argument",
            Self::Malformed => "malformed",
            Self::TooLarge => "too_large",
            Self::Unsupported => "unsupported",
            Self::Crypto => "crypto",
            Self::Io => "io",
            Self::Timeout => "timeout",
            Self::Tls => "tls",
            Self::CertificateMismatch => "certificate_mismatch",
            Self::NotPaired => "not_paired",
            Self::PairingRejected => "pairing_rejected",
            Self::Busy => "busy",
            Self::HostError => "host_error",
            Self::Rtsp => "rtsp",
            Self::Control => "control",
            Self::Terminated => "terminated",
            Self::Internal => "internal",
            Self::Cancelled => "cancelled",
        }
    }
}

/// An error with a stable [`ErrorCode`] and a human-readable (English) message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Error {
    code: ErrorCode,
    message: Cow<'static, str>,
}

impl Error {
    /// Creates an error from a code and a message.
    pub fn new(code: ErrorCode, message: impl Into<Cow<'static, str>>) -> Self {
        Self { code, message: message.into() }
    }

    /// Malformed host data.
    pub fn malformed(message: impl Into<Cow<'static, str>>) -> Self {
        Self::new(ErrorCode::Malformed, message)
    }

    /// Host data over a limit.
    pub fn too_large(message: impl Into<Cow<'static, str>>) -> Self {
        Self::new(ErrorCode::TooLarge, message)
    }

    /// Crypto failure.
    pub fn crypto(message: impl Into<Cow<'static, str>>) -> Self {
        Self::new(ErrorCode::Crypto, message)
    }

    /// Invalid caller argument.
    pub fn invalid_argument(message: impl Into<Cow<'static, str>>) -> Self {
        Self::new(ErrorCode::InvalidArgument, message)
    }

    /// The stable code.
    pub fn code(&self) -> ErrorCode {
        self.code
    }

    /// The message.
    pub fn message(&self) -> &str {
        &self.message
    }

    /// Prefixes the message with context, keeping the code.
    #[must_use]
    pub fn context(self, context: &str) -> Self {
        Self { code: self.code, message: Cow::Owned(format!("{context}: {}", self.message)) }
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{} ({})", self.message, self.code.name())
    }
}

impl std::error::Error for Error {}

/// Result alias.
pub type Result<T, E = Error> = std::result::Result<T, E>;
