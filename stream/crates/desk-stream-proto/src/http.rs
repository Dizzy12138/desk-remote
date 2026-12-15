//! HTTP/1.1 request building and response parsing for the nvhttp endpoints ([01 §1]).
//!
//! The host closes the connection after every response, so the session layer reads until EOF
//! and hands the complete bytes to [`parse_response`].

use crate::error::{Error, Result};

/// Upper bound on an nvhttp response (XML documents are a few KiB; app assets are PNGs).
pub const MAX_RESPONSE_LEN: usize = 8 * 1024 * 1024;
const MAX_HEADER_LEN: usize = 16 * 1024;

/// Builds a `GET` request. `host` is the `Host` header value (`addr:port`).
pub fn build_get(host: &str, path_and_query: &str) -> Vec<u8> {
    format!(
        "GET {path_and_query} HTTP/1.1\r\nHost: {host}\r\nUser-Agent: DeskStream/{}\r\nAccept: */*\r\nConnection: close\r\n\r\n",
        env!("CARGO_PKG_VERSION")
    )
    .into_bytes()
}

/// A parsed response.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Response {
    /// HTTP status (nvhttp always sends 200; the real status is in the XML).
    pub status: u16,
    /// Header pairs, names as received.
    pub headers: Vec<(String, String)>,
    /// Decoded body.
    pub body: Vec<u8>,
}

impl Response {
    /// Case-insensitive header lookup.
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(k, _)| k.eq_ignore_ascii_case(name)).map(|(_, v)| v.as_str())
    }
}

/// Finds the end of the header block. Returns the index just past the blank line.
pub fn header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n").map(|p| p + 4)
}

/// Returns `Some(total_len)` once `buf` holds a complete response whose length is known from
/// `Content-Length`; `None` if more data is needed or the length is delimited by EOF/chunking.
pub fn complete_len(buf: &[u8]) -> Option<usize> {
    let end = header_end(buf)?;
    let head = std::str::from_utf8(buf.get(..end)?).ok()?;
    for line in head.split("\r\n").skip(1) {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("content-length") {
                return v.trim().parse::<usize>().ok().and_then(|n| end.checked_add(n));
            }
        }
    }
    None
}

/// Parses a complete response (read until EOF).
pub fn parse_response(buf: &[u8]) -> Result<Response> {
    if buf.len() > MAX_RESPONSE_LEN {
        return Err(Error::too_large("HTTP response too large"));
    }
    let end = header_end(buf).ok_or_else(|| Error::malformed("HTTP: incomplete header"))?;
    if end > MAX_HEADER_LEN {
        return Err(Error::too_large("HTTP header too large"));
    }
    let head = std::str::from_utf8(buf.get(..end - 4).unwrap_or_default())
        .map_err(|_| Error::malformed("HTTP: header is not UTF-8"))?;
    let mut lines = head.split("\r\n");
    let status_line = lines.next().unwrap_or_default();
    let mut parts = status_line.splitn(3, ' ');
    let version = parts.next().unwrap_or_default();
    if !version.starts_with("HTTP/1.") {
        return Err(Error::malformed("HTTP: bad status line"));
    }
    let status =
        parts.next().and_then(|s| s.parse::<u16>().ok()).ok_or_else(|| Error::malformed("HTTP: bad status code"))?;
    let mut headers = Vec::new();
    for line in lines {
        let (k, v) = line.split_once(':').ok_or_else(|| Error::malformed("HTTP: bad header line"))?;
        headers.push((k.trim().to_owned(), v.trim().to_owned()));
    }
    let raw_body = buf.get(end..).unwrap_or_default();
    let mut resp = Response { status, headers, body: Vec::new() };
    if resp.header("transfer-encoding").is_some_and(|v| v.eq_ignore_ascii_case("chunked")) {
        resp.body = decode_chunked(raw_body)?;
    } else if let Some(len) = resp.header("content-length") {
        let len: usize = len.parse().map_err(|_| Error::malformed("HTTP: bad Content-Length"))?;
        let body = raw_body.get(..len).ok_or_else(|| Error::malformed("HTTP: body shorter than Content-Length"))?;
        resp.body = body.to_vec();
    } else {
        resp.body = raw_body.to_vec();
    }
    Ok(resp)
}

fn decode_chunked(mut data: &[u8]) -> Result<Vec<u8>> {
    let mut out = Vec::new();
    loop {
        let line_end =
            data.windows(2).position(|w| w == b"\r\n").ok_or_else(|| Error::malformed("HTTP: truncated chunk size"))?;
        let size_text = std::str::from_utf8(data.get(..line_end).unwrap_or_default())
            .map_err(|_| Error::malformed("HTTP: bad chunk size"))?;
        let size_text = size_text.split(';').next().unwrap_or_default().trim();
        let size = usize::from_str_radix(size_text, 16).map_err(|_| Error::malformed("HTTP: bad chunk size"))?;
        data = data.get(line_end + 2..).unwrap_or_default();
        if size == 0 {
            return Ok(out);
        }
        if out.len().saturating_add(size) > MAX_RESPONSE_LEN {
            return Err(Error::too_large("HTTP chunked body too large"));
        }
        let chunk = data.get(..size).ok_or_else(|| Error::malformed("HTTP: truncated chunk"))?;
        out.extend_from_slice(chunk);
        data = data.get(size + 2..).unwrap_or_default();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn content_length() {
        let r = parse_response(b"HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabcdef").unwrap();
        assert_eq!(r.status, 200);
        assert_eq!(r.body, b"abc");
        assert_eq!(complete_len(b"HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nab"), Some(41));
    }

    #[test]
    fn chunked() {
        let r =
            parse_response(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n")
                .unwrap();
        assert_eq!(r.body, b"abcde");
    }

    #[test]
    fn eof_delimited_and_errors() {
        assert_eq!(parse_response(b"HTTP/1.1 200 OK\r\n\r\nxyz").unwrap().body, b"xyz");
        assert!(parse_response(b"HTTP/1.1 200 OK\r\n").is_err());
        assert!(parse_response(b"FOO 200\r\n\r\n").is_err());
        assert!(parse_response(b"HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nab").is_err());
    }
}
