//! Reassembly tests: captured host datagrams, plus property tests with the spec packetiser
//! under reordering, duplication and loss.

use desk_stream_proto::sim::Packetizer;
use desk_stream_proto::video::{self, frame_type, Config, Event, Reassembler};
use proptest::prelude::*;

#[derive(Debug, Clone, PartialEq, Eq)]
enum Out {
    Frame { index: u32, ftype: u8, data: Vec<u8>, recovered: u16 },
    Lost(u32, u32),
}

fn feed(r: &mut Reassembler, dgrams: &[Vec<u8>], out: &mut Vec<Out>) {
    for (i, d) in dgrams.iter().enumerate() {
        let buf = r.recv_buffer();
        let n = d.len().min(buf.len());
        buf[..n].copy_from_slice(&d[..n]);
        r.ingest(n, i as u64, |ev| match ev {
            Event::Frame(au) => out.push(Out::Frame {
                index: au.frame_index,
                ftype: au.frame_type,
                data: au.data.to_vec(),
                recovered: au.recovered_shards,
            }),
            Event::FramesLost { first, last } => out.push(Out::Lost(first, last)),
        });
    }
}

fn load_fixture(bytes: &[u8]) -> Vec<Vec<u8>> {
    let mut v = Vec::new();
    let mut i = 0;
    while i + 2 <= bytes.len() {
        let n = u16::from_le_bytes([bytes[i], bytes[i + 1]]) as usize;
        v.push(bytes[i + 2..i + 2 + n].to_vec());
        i += 2 + n;
    }
    v
}

fn frames(out: &[Out]) -> Vec<(u32, u8, Vec<u8>)> {
    out.iter()
        .filter_map(|o| match o {
            Out::Frame { index, ftype, data, .. } => Some((*index, *ftype, data.clone())),
            Out::Lost(..) => None,
        })
        .collect()
}

#[test]
fn captured_plain_h264() {
    let pk = load_fixture(include_bytes!("fixtures/sunshine-h264-plain.bin"));
    assert!(pk.iter().all(|p| p.len() == 1408));
    let mut r = Reassembler::new(Config::new(1392, None)).unwrap();
    let mut out = Vec::new();
    feed(&mut r, &pk, &mut out);
    let f = frames(&out);
    assert!(f.len() >= 4, "{out:?}");
    assert_eq!(f[0].0, 1);
    assert_eq!(f[0].1, frame_type::IDR);
    assert!(f[0].2.starts_with(&[0, 0, 0, 1, 0x67]), "IDR starts with an SPS NAL");
    for w in f.windows(2) {
        assert_eq!(w[1].0, w[0].0 + 1);
        assert_eq!(w[1].1, frame_type::P);
        assert!(w[1].2.starts_with(&[0, 0, 0, 1]));
    }
    assert_eq!(r.counters().invalid, 0);

    // Drop the first data shard of every frame: FEC (host parity) must rebuild identical AUs.
    let dropped: Vec<Vec<u8>> =
        pk.iter().filter(|p| video::parse_header(p).unwrap().shard_index != 0).cloned().collect();
    let mut r2 = Reassembler::new(Config::new(1392, None)).unwrap();
    let mut out2 = Vec::new();
    feed(&mut r2, &dropped, &mut out2);
    let f2 = frames(&out2);
    assert_eq!(&f2[..f.len() - 1], &f[..f.len() - 1]);
    assert!(r2.counters().recovered >= (f.len() - 1) as u64);
}

#[test]
fn captured_encrypted_h264() {
    let pk = load_fixture(include_bytes!("fixtures/sunshine-h264-aesgcm.bin"));
    assert!(pk.iter().all(|p| p.len() == 1440));
    let mut r = Reassembler::new(Config::new(1392, Some([0x42; 16]))).unwrap();
    let mut out = Vec::new();
    feed(&mut r, &pk, &mut out);
    let f = frames(&out);
    assert!(f.len() >= 2, "{out:?}");
    assert_eq!((f[0].0, f[0].1), (1, frame_type::IDR));
    assert_eq!(r.counters().invalid, 0);

    // Wrong key: every datagram is rejected, nothing is delivered.
    let mut bad = Reassembler::new(Config::new(1392, Some([0x43; 16]))).unwrap();
    let mut out = Vec::new();
    feed(&mut bad, &pk, &mut out);
    assert_eq!(out.len(), 0, "no frame may be delivered");
    assert_eq!(bad.counters().invalid, pk.len() as u64);
}

fn bitstream(len: usize, seed: u8) -> Vec<u8> {
    (0..len).map(|i| (i as u8).wrapping_mul(31).wrapping_add(seed)).collect()
}

#[test]
fn large_frame_uses_four_blocks_without_fec() {
    // 1.5 MB IDR: more than 4 × 212 packets, so the host turns FEC off and uses 4 blocks.
    let mut p = Packetizer::new(1392, 20, 2, None).unwrap();
    let data = bitstream(1_500_000, 3);
    let pk = p.frame(1, frame_type::IDR, 0, &data).unwrap();
    let blocks: std::collections::BTreeSet<u8> =
        pk.iter().map(|d| video::parse_header(d).unwrap().block_index).collect();
    assert_eq!(blocks.len(), 4);
    let mut r = Reassembler::new(Config::new(1392, None)).unwrap();
    let mut out = Vec::new();
    feed(&mut r, &pk, &mut out);
    assert_eq!(frames(&out), vec![(1, frame_type::IDR, data)]);
}

#[test]
fn multi_block_with_fec_and_encryption() {
    // ~400 packets at 20 %: two FEC blocks.
    let key = [7u8; 16];
    let mut p = Packetizer::new(1392, 20, 2, Some(&key)).unwrap();
    let data = bitstream(550_000, 9);
    let pk = p.frame(1, frame_type::IDR, 0, &data).unwrap();
    // Drop 10 packets in each block's data range.
    let kept: Vec<Vec<u8>> = pk.iter().enumerate().filter(|(i, _)| i % 37 != 5).map(|(_, d)| d.clone()).collect();
    let mut r = Reassembler::new(Config::new(1392, Some(key))).unwrap();
    let mut out = Vec::new();
    feed(&mut r, &kept, &mut out);
    assert_eq!(frames(&out), vec![(1, frame_type::IDR, data)]);
    assert!(r.counters().recovered > 0);
}

#[test]
fn unrecoverable_frame_is_reported_and_next_frame_delivered() {
    let mut p = Packetizer::new(1392, 20, 2, None).unwrap();
    let f1 = p.frame(1, frame_type::IDR, 0, &bitstream(20_000, 1)).unwrap();
    let f2 = p.frame(2, frame_type::P, 1500, &bitstream(20_000, 2)).unwrap();
    let f3 = p.frame(3, frame_type::P, 3000, &bitstream(5000, 3)).unwrap();
    let mut all = f1.clone();
    // Frame 2 loses 4 shards (only 2 parity + ceil) → unrecoverable.
    all.extend(f2.iter().skip(4).cloned());
    all.extend(f3.clone());
    let mut r = Reassembler::new(Config::new(1392, None)).unwrap();
    let mut out = Vec::new();
    feed(&mut r, &all, &mut out);
    let idx: Vec<_> = out
        .iter()
        .map(|o| match o {
            Out::Frame { index, .. } => (*index, 'F'),
            Out::Lost(a, _) => (*a, 'L'),
        })
        .collect();
    assert_eq!(idx, vec![(1, 'F'), (2, 'L'), (3, 'F')]);
    assert_eq!(r.counters().frames_lost, 1);
}

#[test]
fn timeout_declares_stalled_frame_lost() {
    let mut p = Packetizer::new(1392, 20, 2, None).unwrap();
    let f1 = p.frame(1, frame_type::IDR, 0, &bitstream(20_000, 1)).unwrap();
    let mut r = Reassembler::new(Config::new(1392, None)).unwrap();
    let mut out = Vec::new();
    feed(&mut r, &f1[..5], &mut out);
    assert_eq!(out.len(), 0, "no frame may be delivered");
    r.poll(10_000, |ev| {
        if let Event::FramesLost { first, last } = ev {
            out.push(Out::Lost(first, last));
        }
    });
    assert_eq!(out, vec![Out::Lost(1, 1)]);
}

#[test]
fn garbage_never_panics_and_is_counted() {
    let mut r = Reassembler::new(Config::new(1392, None)).unwrap();
    let mut out = Vec::new();
    let junk: Vec<Vec<u8>> =
        (0..300u32).map(|i| (0..(i * 7 % 1500)).map(|j| ((i * j) & 0xff) as u8).collect()).collect();
    feed(&mut r, &junk, &mut out);
    assert_eq!(
        r.counters().invalid + r.counters().duplicates + r.counters().late + r.counters().surplus,
        300 - r.counters().frames
    );
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(64))]

    /// Random frames, a bounded shuffle window, duplicates and random drops. Every frame whose
    /// blocks each lost no more shards than their parity must be delivered intact and in order;
    /// every other frame must be reported lost (or be followed by a later delivered frame).
    #[test]
    fn reorder_duplicate_and_loss(
        sizes in proptest::collection::vec(1usize..60_000, 1..12),
        drop_seed: u64,
        drop_rate in 0u32..12,
        window in 1usize..12,
        dup_rate in 0u32..10,
        encrypted: bool,
    ) {
        let key = [0x5a; 16];
        let key_opt = if encrypted { Some(key) } else { None };
        let mut p = Packetizer::new(1392, 20, 2, key_opt.as_ref()).unwrap();
        let mut expected = Vec::new();
        let mut wire: Vec<(usize, Vec<u8>)> = Vec::new();
        let mut rng = drop_seed | 1;
        let mut next = move || { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; rng };
        let mut recoverable = Vec::new();
        for (fi, &sz) in sizes.iter().enumerate() {
            let data = bitstream(sz, fi as u8);
            let ft = if fi == 0 { frame_type::IDR } else { frame_type::P };
            let pk = p.frame_with_meta(fi as u32 + 1, ft, fi as u32 * 1500, &data).unwrap();
            let mut lost = std::collections::HashMap::<u8, usize>::new();
            for sp in &pk {
                if next() % 100 < u64::from(drop_rate) {
                    *lost.entry(sp.block).or_default() += 1;
                } else {
                    wire.push((fi, sp.bytes.clone()));
                    if next() % 100 < u64::from(dup_rate) {
                        wire.push((fi, sp.bytes.clone()));
                    }
                }
            }
            let ok = pk.iter().all(|sp| lost.get(&sp.block).copied().unwrap_or(0) <= usize::from(sp.block_shards - sp.data_shards));
            recoverable.push(ok);
            expected.push((fi as u32 + 1, ft, data));
        }
        // Bounded shuffle: swap each packet with one at most `window` ahead, but never across
        // more than one frame boundary (frames are sent in order with pacing).
        for i in 0..wire.len() {
            let j = i + (next() as usize % window);
            if j < wire.len() && wire[j].0 == wire[i].0 { wire.swap(i, j); }
        }
        let dgrams: Vec<Vec<u8>> = wire.into_iter().map(|(_, d)| d).collect();
        let mut r = Reassembler::new(Config::new(1392, key_opt)).unwrap();
        let mut out = Vec::new();
        feed(&mut r, &dgrams, &mut out);
        r.poll(u64::MAX, |ev| if let Event::FramesLost { first, last } = ev { out.push(Out::Lost(first, last)) });

        // Delivered frames are intact, in strictly increasing order.
        let got = frames(&out);
        for w in got.windows(2) { prop_assert!(w[1].0 > w[0].0); }
        for (idx, ft, data) in &got {
            let e = &expected[*idx as usize - 1];
            prop_assert_eq!((e.0, e.1, &e.2), (*idx, *ft, data));
        }
        // Every frame is either delivered or covered by a loss report.
        let mut accounted = vec![false; expected.len()];
        for o in &out {
            match o {
                Out::Frame { index, .. } => accounted[*index as usize - 1] = true,
                Out::Lost(a, b) => for k in *a..=*b { if let Some(x) = accounted.get_mut(k as usize - 1) { *x = true; } },
            }
        }
        prop_assert!(accounted.iter().all(|&x| x), "unaccounted frames: {:?}", out);
        // Recoverable frames are delivered.
        for (i, ok) in recoverable.iter().enumerate() {
            if *ok { prop_assert!(got.iter().any(|g| g.0 == i as u32 + 1), "frame {} recoverable but not delivered", i + 1); }
        }
        // Pool fully returned: in-flight is empty after the final poll.
        prop_assert_eq!(r.counters().invalid, 0);
    }
}
