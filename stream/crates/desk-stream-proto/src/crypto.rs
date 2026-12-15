//! AES-128-GCM with the per-stream nonce layouts of [02 §2], [03 §V-6] and [05 §C-3].

use ring::aead::{Aad, LessSafeKey, Nonce, Tag, UnboundKey, AES_128_GCM};

use crate::error::{Error, Result};

/// GCM tag length.
pub const TAG_LEN: usize = 16;

/// Direction byte used in RTSP and control nonces.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Direction {
    /// Client → host (`'C'`).
    ClientToHost,
    /// Host → client (`'H'`).
    HostToClient,
}

impl Direction {
    const fn byte(self) -> u8 {
        match self {
            Self::ClientToHost => b'C',
            Self::HostToClient => b'H',
        }
    }
}

/// RTSP nonce: `seq LE ‖ 00×6 ‖ dir ‖ 'R'`.
pub fn rtsp_nonce(seq: u32, dir: Direction) -> [u8; 12] {
    let mut n = [0u8; 12];
    n[..4].copy_from_slice(&seq.to_le_bytes());
    n[10] = dir.byte();
    n[11] = b'R';
    n
}

/// Control nonce: `seq LE ‖ 00×6 ‖ dir ‖ 'C'`.
pub fn control_nonce(seq: u32, dir: Direction) -> [u8; 12] {
    let mut n = [0u8; 12];
    n[..4].copy_from_slice(&seq.to_le_bytes());
    n[10] = dir.byte();
    n[11] = b'C';
    n
}

/// An AES-128-GCM key (the session `rikey`).
pub struct GcmKey {
    key: LessSafeKey,
}

impl std::fmt::Debug for GcmKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("GcmKey(..)")
    }
}

impl GcmKey {
    /// Wraps a 16-byte key.
    pub fn new(key: &[u8; 16]) -> Result<Self> {
        let unbound = UnboundKey::new(&AES_128_GCM, key).map_err(|_| Error::crypto("AES-128-GCM key rejected"))?;
        Ok(Self { key: LessSafeKey::new(unbound) })
    }

    /// Encrypts `data` in place and returns the tag.
    pub fn seal(&self, nonce: [u8; 12], data: &mut [u8]) -> Result<[u8; TAG_LEN]> {
        let tag = self
            .key
            .seal_in_place_separate_tag(Nonce::assume_unique_for_key(nonce), Aad::empty(), data)
            .map_err(|_| Error::crypto("AES-GCM seal failed"))?;
        let mut out = [0u8; TAG_LEN];
        out.copy_from_slice(tag.as_ref());
        Ok(out)
    }

    /// Decrypts `data` in place, verifying `tag`.
    pub fn open(&self, nonce: [u8; 12], tag: &[u8], data: &mut [u8]) -> Result<()> {
        let tag: [u8; TAG_LEN] = tag.try_into().map_err(|_| Error::malformed("bad GCM tag length"))?;
        self.key
            .open_in_place_separate_tag(Nonce::assume_unique_for_key(nonce), Aad::empty(), Tag::from(tag), data, 0..)
            .map(|_| ())
            .map_err(|_| Error::crypto("AES-GCM authentication failed"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nonces() {
        assert_eq!(rtsp_nonce(0x0102_0304, Direction::ClientToHost), [4, 3, 2, 1, 0, 0, 0, 0, 0, 0, b'C', b'R']);
        assert_eq!(control_nonce(1, Direction::HostToClient), [1, 0, 0, 0, 0, 0, 0, 0, 0, 0, b'H', b'C']);
    }

    #[test]
    fn roundtrip_and_tamper() {
        let k = GcmKey::new(&[5; 16]).unwrap();
        let mut d = b"hello world".to_vec();
        let n = rtsp_nonce(1, Direction::ClientToHost);
        let tag = k.seal(n, &mut d).unwrap();
        let mut d2 = d.clone();
        k.open(n, &tag, &mut d2).unwrap();
        assert_eq!(d2, b"hello world");
        d[0] ^= 1;
        assert!(k.open(n, &tag, &mut d).is_err());
        assert!(k.open(n, &tag[..3], &mut d2).is_err());
    }
}
