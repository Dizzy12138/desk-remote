//! Encrypted control envelopes and inner messages.
#![no_main]
use desk_stream_proto::control::{decode_inner, ControlCipher};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    let _ = decode_inner(data);
    if let Ok(mut c) = ControlCipher::new(&[1u8; 16]) {
        let _ = c.open(data);
    }
});
