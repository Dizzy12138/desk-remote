//! Reed-Solomon reconstruction with arbitrary shapes and erasure patterns.
#![no_main]
use desk_stream_proto::fec;
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    if data.len() < 4 {
        return;
    }
    let d = usize::from(data[0] % 64) + 1;
    let p = usize::from(data[1] % 32) + 1;
    let len = usize::from(data[2] % 64) + 1;
    let mask = &data[3..];
    let payload: Vec<u8> = mask.iter().cycle().take(d * len).copied().collect();
    if payload.len() < d * len || d + p > fec::MAX_TOTAL_SHARDS {
        return;
    }
    let data_shards: Vec<&[u8]> = payload.chunks(len).collect();
    let mut parity = vec![vec![0u8; len]; p];
    {
        let mut pr: Vec<&mut [u8]> = parity.iter_mut().map(Vec::as_mut_slice).collect();
        if fec::encode(&data_shards, &mut pr).is_err() {
            return;
        }
    }
    let present: Vec<bool> = (0..d + p).map(|i| mask.get(i % mask.len()).is_some_and(|b| b & 1 == 1)).collect();
    let mut work: Vec<Vec<u8>> = data_shards.iter().map(|s| s.to_vec()).chain(parity).collect();
    for (w, &ok) in work.iter_mut().zip(&present) {
        if !ok {
            w.fill(0);
        }
    }
    let mut refs: Vec<&mut [u8]> = work.iter_mut().map(Vec::as_mut_slice).collect();
    let r = fec::reconstruct(&mut refs, &present, d, &mut fec::Scratch::default());
    if present.iter().filter(|&&x| x).count() >= d {
        assert!(r.is_ok());
        for (i, s) in data_shards.iter().enumerate() {
            assert_eq!(&work[i][..], *s);
        }
    }
});
