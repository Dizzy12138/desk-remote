//! HTTP responses and nvhttp XML documents.
#![no_main]
use desk_stream_proto::{http, nvhttp};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    let _ = http::complete_len(data);
    if let Ok(r) = http::parse_response(data) {
        let _ = nvhttp::ServerInfo::parse(&r.body);
    }
    let _ = nvhttp::ServerInfo::parse(data);
    let _ = nvhttp::parse_applist(data);
    if let Ok(l) = nvhttp::parse_launch(data) {
        let _ = nvhttp::parse_rtsp_url(&l.session_url);
    }
    if let Ok(s) = std::str::from_utf8(data) {
        let _ = nvhttp::parse_rtsp_url(s);
    }
});
