//! Cancellation of blocking network operations (pairing's 5-minute long poll).
//!
//! Sockets opened on behalf of a cancellable operation are registered here; [`Cancel::cancel`]
//! sets the flag and shuts every registered socket down, which wakes a thread blocked in
//! `read`/`write` at once. `connect` itself is bounded by its own timeout (10 s at most) and the
//! flag is checked right after it.

use std::net::{Shutdown, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use desk_stream_proto::{Error, ErrorCode, Result};

#[derive(Debug, Default)]
struct Inner {
    cancelled: AtomicBool,
    next_id: AtomicU64,
    sockets: Mutex<Vec<(u64, TcpStream)>>,
}

/// A cancellation token. Cheap to clone; all clones share the state.
#[derive(Debug, Clone, Default)]
pub struct Cancel {
    inner: Arc<Inner>,
}

impl Cancel {
    /// A token that is not cancelled.
    pub fn new() -> Self {
        Self::default()
    }

    /// Cancels: sets the flag and shuts down every registered socket. Idempotent, never blocks
    /// beyond a short mutex.
    pub fn cancel(&self) {
        self.inner.cancelled.store(true, Ordering::SeqCst);
        if let Ok(socks) = self.inner.sockets.lock() {
            for (_, s) in socks.iter() {
                let _ = s.shutdown(Shutdown::Both);
            }
        }
    }

    /// Whether [`Self::cancel`] was called.
    pub fn is_cancelled(&self) -> bool {
        self.inner.cancelled.load(Ordering::SeqCst)
    }

    /// `Err(Cancelled)` once cancelled.
    pub fn check(&self) -> Result<()> {
        if self.is_cancelled() {
            Err(cancelled())
        } else {
            Ok(())
        }
    }

    /// Registers a connected socket so that cancellation interrupts blocking I/O on it. The
    /// returned guard unregisters it. Fails with `Cancelled` (and shuts the socket down) if the
    /// token is already cancelled.
    pub fn register(&self, s: &TcpStream) -> Result<Registration> {
        let clone = s.try_clone().map_err(|e| crate::io_err(&e, "socket clone"))?;
        let id = self.inner.next_id.fetch_add(1, Ordering::Relaxed);
        if let Ok(mut socks) = self.inner.sockets.lock() {
            socks.push((id, clone));
        }
        // Re-check after publishing the socket: a concurrent cancel either saw it or set the flag
        // before this load.
        if self.is_cancelled() {
            let _ = s.shutdown(Shutdown::Both);
            drop(Registration { token: self.clone(), id });
            return Err(cancelled());
        }
        Ok(Registration { token: self.clone(), id })
    }

    /// Maps an error that happened while the token was cancelled to `Cancelled`.
    pub fn map_err(&self, e: Error) -> Error {
        if self.is_cancelled() {
            cancelled()
        } else {
            e
        }
    }
}

fn cancelled() -> Error {
    Error::new(ErrorCode::Cancelled, "cancelled")
}

/// Unregisters a socket from its [`Cancel`] on drop.
#[derive(Debug)]
pub struct Registration {
    token: Cancel,
    id: u64,
}

impl Drop for Registration {
    fn drop(&mut self) {
        if let Ok(mut socks) = self.token.inner.sockets.lock() {
            socks.retain(|(id, _)| *id != self.id);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Read;
    use std::net::TcpListener;
    use std::time::{Duration, Instant};

    #[test]
    fn cancel_wakes_a_blocked_read() {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let mut c = TcpStream::connect(l.local_addr().unwrap()).unwrap();
        let _server = l.accept().unwrap();
        let token = Cancel::new();
        let reg = token.register(&c).unwrap();
        let t2 = token.clone();
        let h = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(50));
            t2.cancel();
        });
        let t0 = Instant::now();
        let mut b = [0u8; 4];
        let _ = c.read(&mut b); // returns 0 or an error once shut down
        assert!(t0.elapsed() < Duration::from_secs(5));
        assert!(token.is_cancelled());
        assert_eq!(token.check().unwrap_err().code(), ErrorCode::Cancelled);
        h.join().unwrap();
        drop(reg);
        assert!(token.inner.sockets.lock().unwrap().is_empty());
        // Registering after cancellation fails.
        assert_eq!(token.register(&c).unwrap_err().code(), ErrorCode::Cancelled);
    }
}
