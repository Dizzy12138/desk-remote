//! Small helpers: hex, URL query encoding, bounded byte reading.

use crate::error::{Error, Result};

/// Upper-case hex encoding (the host emits upper case; it accepts either).
#[allow(clippy::indexing_slicing)] // nibble indices into a 16-entry table
pub fn hex_encode(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(char::from(DIGITS[usize::from(b >> 4)]));
        out.push(char::from(DIGITS[usize::from(b & 0x0f)]));
    }
    out
}

fn hex_val(c: u8) -> Option<u8> {
    match c {
        b'0'..=b'9' => Some(c - b'0'),
        b'a'..=b'f' => Some(c - b'a' + 10),
        b'A'..=b'F' => Some(c - b'A' + 10),
        _ => None,
    }
}

/// Decodes hex, ignoring ASCII whitespace. Any other non-hex character is an error.
/// `max_len` bounds the decoded size.
pub fn hex_decode(text: &str, max_len: usize) -> Result<Vec<u8>> {
    let mut out = Vec::with_capacity((text.len() / 2).min(max_len));
    let mut high: Option<u8> = None;
    for c in text.bytes() {
        if c.is_ascii_whitespace() {
            continue;
        }
        let v = hex_val(c).ok_or_else(|| Error::malformed("invalid hex character"))?;
        match high.take() {
            None => high = Some(v),
            Some(h) => {
                if out.len() >= max_len {
                    return Err(Error::too_large("hex value too long"));
                }
                out.push((h << 4) | v);
            }
        }
    }
    if high.is_some() {
        return Err(Error::malformed("odd number of hex digits"));
    }
    Ok(out)
}

/// Percent-encodes a query parameter value (RFC 3986 unreserved characters pass through).
pub fn url_encode(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for b in value.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(char::from(b));
        } else {
            out.push('%');
            out.push_str(&hex_encode(&[b]));
        }
    }
    out
}

/// Builds `path?k=v&k=v` with encoded values.
pub fn build_query(path: &str, params: &[(&str, &str)]) -> String {
    let mut out = String::from(path);
    for (i, (k, v)) in params.iter().enumerate() {
        out.push(if i == 0 { '?' } else { '&' });
        out.push_str(k);
        out.push('=');
        out.push_str(&url_encode(v));
    }
    out
}

/// A bounds-checked little/big-endian reader over a byte slice. Never panics.
#[derive(Debug, Clone)]
pub struct Reader<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    /// Wraps a slice.
    pub fn new(buf: &'a [u8]) -> Self {
        Self { buf, pos: 0 }
    }

    /// Bytes left.
    pub fn remaining(&self) -> usize {
        self.buf.len().saturating_sub(self.pos)
    }

    /// The unread tail.
    pub fn rest(&self) -> &'a [u8] {
        self.buf.get(self.pos..).unwrap_or(&[])
    }

    /// Takes `n` bytes.
    pub fn take(&mut self, n: usize) -> Result<&'a [u8]> {
        let end = self.pos.checked_add(n).ok_or_else(|| Error::malformed("length overflow"))?;
        let s = self.buf.get(self.pos..end).ok_or_else(|| Error::malformed("truncated data"))?;
        self.pos = end;
        Ok(s)
    }

    /// Takes a fixed-size array.
    pub fn array<const N: usize>(&mut self) -> Result<[u8; N]> {
        let s = self.take(N)?;
        let mut a = [0u8; N];
        a.copy_from_slice(s);
        Ok(a)
    }

    /// Reads a u8.
    pub fn u8(&mut self) -> Result<u8> {
        Ok(self.array::<1>()?[0])
    }

    /// Reads a little-endian u16.
    pub fn u16_le(&mut self) -> Result<u16> {
        Ok(u16::from_le_bytes(self.array()?))
    }

    /// Reads a big-endian u16.
    pub fn u16_be(&mut self) -> Result<u16> {
        Ok(u16::from_be_bytes(self.array()?))
    }

    /// Reads a little-endian u32.
    pub fn u32_le(&mut self) -> Result<u32> {
        Ok(u32::from_le_bytes(self.array()?))
    }

    /// Reads a big-endian u32.
    pub fn u32_be(&mut self) -> Result<u32> {
        Ok(u32::from_be_bytes(self.array()?))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hex_roundtrip() {
        let data = [0u8, 1, 0xab, 0xff];
        let h = hex_encode(&data);
        assert_eq!(h, "0001ABFF");
        assert_eq!(hex_decode(&h, 16).unwrap(), data);
        assert_eq!(hex_decode("ab cd\n", 16).unwrap(), [0xab, 0xcd]);
        assert!(hex_decode("abc", 16).is_err());
        assert!(hex_decode("zz", 16).is_err());
        assert!(hex_decode("abcd", 1).is_err());
    }

    #[test]
    fn query() {
        assert_eq!(build_query("/pair", &[("a", "x y"), ("b", "1")]), "/pair?a=x%20y&b=1");
    }

    #[test]
    fn reader_bounds() {
        let mut r = Reader::new(&[1, 2, 3]);
        assert_eq!(r.u16_le().unwrap(), 0x0201);
        assert!(r.u16_le().is_err());
        assert_eq!(r.u8().unwrap(), 3);
        assert_eq!(r.remaining(), 0);
    }
}
