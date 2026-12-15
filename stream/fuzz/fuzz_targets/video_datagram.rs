//! Video datagram parsing and reassembly: arbitrary datagram sequences, plain and encrypted.
#![no_main]
use desk_stream_proto::video::{parse_header, Config, Reassembler};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    let _ = parse_header(data);
    let Some((&mode, rest)) = data.split_first() else { return };
    let key = (mode & 1 == 1).then_some([0x42u8; 16]);
    let Ok(mut r) = Reassembler::new(Config { pool_shards: 256, ..Config::new(1392, key) }) else { return };
    // Split the input into datagrams with a 2-byte length prefix each.
    let mut rest = rest;
    let mut now = 0u64;
    while rest.len() >= 2 {
        let n = usize::from(u16::from_le_bytes([rest[0], rest[1]])) % 1500;
        rest = &rest[2..];
        let take = n.min(rest.len());
        let buf = r.recv_buffer();
        let k = take.min(buf.len());
        buf[..k].copy_from_slice(&rest[..k]);
        rest = &rest[take..];
        now += 3;
        r.ingest(k, now, |_| {});
        if mode & 2 == 2 {
            r.poll(now, |_| {});
        }
    }
    r.poll(u64::MAX, |_| {});
});
