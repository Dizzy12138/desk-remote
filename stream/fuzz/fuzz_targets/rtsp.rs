//! RTSP responses, DESCRIBE bodies, transport headers and the encrypted framing.
#![no_main]
use desk_stream_proto::crypto::GcmKey;
use desk_stream_proto::rtsp;
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    if let Ok(r) = rtsp::parse_response(data) {
        let _ = r.cseq();
        if let Some(t) = r.header("Transport") {
            let _ = rtsp::parse_server_port(t);
        }
        let _ = rtsp::parse_describe(&r.body);
    }
    if let Ok(s) = std::str::from_utf8(data) {
        let _ = rtsp::parse_describe(s);
    }
    let _ = rtsp::parse_encrypted_header(data);
    if let Ok(k) = GcmKey::new(&[7u8; 16]) {
        let _ = rtsp::decrypt_message(&k, data);
    }
});
