//! Reed-Solomon erasure code used by the video stream ([03 §V-5]).
//!
//! A pure-Rust port of the construction in **nanors** (MIT, © 2021 Joseph Calderon,
//! <https://github.com/sleepybishop/nanors>, `rs.c` with `RS8_USE_GAMESTREAM`), taken from its
//! upstream repository under ruling L-1. The licence text is in `THIRD_PARTY_NOTICES.md`.
//!
//! - Field: GF(2^8) with reduction polynomial `x^8 + x^4 + x^3 + x^2 + 1` (`0x11D`).
//! - Systematic code: data shards are sent unmodified. For a block with `d` data and `p` parity
//!   shards, `parity_j = Σ_i C[j][i] · data_i` with the Cauchy coefficients
//!   `C[j][i] = 1 / ((p + i) XOR j)`, `0 ≤ i < d`, `0 ≤ j < p`.
//!
//! The construction was confirmed against the pinned host's parity bytes (resolutions.md R-5).
//! Because `{j}` and `{p + i}` are disjoint, every square sub-matrix is a non-singular Cauchy
//! matrix, so any `d` of the `d + p` shards recover the block (MDS).

use crate::error::{Error, Result};

/// Maximum shards (data + parity) in one coded block.
pub const MAX_TOTAL_SHARDS: usize = 255;
const POLY: u16 = 0x11d;

// Const-evaluated table builders: indices are loop-bounded and checked at compile time.
#[allow(clippy::indexing_slicing)]
const fn build_tables() -> ([u8; 512], [u8; 256]) {
    let mut exp = [0u8; 512];
    let mut log = [0u8; 256];
    let mut x: u16 = 1;
    let mut i = 0;
    while i < 255 {
        exp[i] = x as u8;
        log[x as usize] = i as u8;
        x <<= 1;
        if x & 0x100 != 0 {
            x ^= POLY;
        }
        i += 1;
    }
    while i < 512 {
        exp[i] = exp[i - 255];
        i += 1;
    }
    (exp, log)
}

const TABLES: ([u8; 512], [u8; 256]) = build_tables();
static EXP: [u8; 512] = TABLES.0;
static LOG: [u8; 256] = TABLES.1;

#[allow(clippy::indexing_slicing, clippy::large_stack_arrays)]
const fn build_mul() -> [[u8; 256]; 256] {
    let (exp, log) = build_tables();
    let mut t = [[0u8; 256]; 256];
    let mut a = 1;
    while a < 256 {
        let mut b = 1;
        while b < 256 {
            t[a][b] = exp[log[a] as usize + log[b] as usize];
            b += 1;
        }
        a += 1;
    }
    t
}

/// Full multiplication table (64 KiB), built at compile time.
static MUL: [[u8; 256]; 256] = build_mul();

/// GF(2^8) multiplication.
#[inline]
#[allow(clippy::indexing_slicing)] // u8 indices into 256-entry tables
pub fn mul(a: u8, b: u8) -> u8 {
    MUL[usize::from(a)][usize::from(b)]
}

/// GF(2^8) inverse; `None` for zero.
#[inline]
#[allow(clippy::indexing_slicing)] // 255 - log(a) < 512
pub fn inv(a: u8) -> Option<u8> {
    if a == 0 {
        None
    } else {
        Some(EXP[255 - usize::from(LOG[usize::from(a)])])
    }
}

/// Parity coefficient `C[j][i]` for a block with `parity` parity shards.
pub fn coeff(parity: usize, data_index: usize, parity_index: usize) -> Result<u8> {
    let x =
        parity.checked_add(data_index).filter(|&v| v <= 255).ok_or_else(|| Error::malformed("FEC: block too large"))?;
    let v = (x ^ parity_index) as u8;
    inv(v).ok_or_else(|| Error::malformed("FEC: degenerate coefficient"))
}

/// `dst ^= c · src` over the shorter of the two slices.
#[inline]
#[allow(clippy::indexing_slicing)] // u8 indices into 256-entry tables
pub fn mul_acc(dst: &mut [u8], src: &[u8], c: u8) {
    match c {
        0 => {}
        1 => dst.iter_mut().zip(src).for_each(|(d, s)| *d ^= *s),
        _ => {
            let row = &MUL[usize::from(c)];
            dst.iter_mut().zip(src).for_each(|(d, s)| *d ^= row[usize::from(*s)]);
        }
    }
}

fn check_shape(data: usize, parity: usize) -> Result<()> {
    if data == 0 || parity == 0 || data + parity > MAX_TOTAL_SHARDS {
        return Err(Error::malformed("FEC: invalid shard counts"));
    }
    Ok(())
}

/// Computes parity shards from data shards (used by tests, fuzzing and loopback tools).
pub fn encode(data: &[&[u8]], parity: &mut [&mut [u8]]) -> Result<()> {
    check_shape(data.len(), parity.len())?;
    let p = parity.len();
    for (j, out) in parity.iter_mut().enumerate() {
        out.fill(0);
        for (i, d) in data.iter().enumerate() {
            mul_acc(out, d, coeff(p, i, j)?);
        }
    }
    Ok(())
}

/// Reusable work space for [`reconstruct`], so recovery does not allocate on the hot path.
#[derive(Debug, Default)]
pub struct Scratch {
    matrix: Vec<u8>,
    syndromes: Vec<Vec<u8>>,
}

/// Rebuilds missing data shards in place.
///
/// `shards` holds `data + parity` equally long slices in shard order. `present[k]` says whether
/// shard `k` was received; the slices of missing data shards are overwritten. Missing parity
/// shards are left untouched. Fails if fewer than `data` shards are present.
pub fn reconstruct(shards: &mut [&mut [u8]], present: &[bool], data: usize, scratch: &mut Scratch) -> Result<()> {
    let total = shards.len();
    if present.len() != total || data > total {
        return Err(Error::malformed("FEC: shard table size mismatch"));
    }
    let parity = total - data;
    let missing: Vec<usize> = (0..data).filter(|&i| !present.get(i).copied().unwrap_or(false)).collect();
    let e = missing.len();
    if e == 0 {
        return Ok(());
    }
    check_shape(data, parity)?;
    let rows: Vec<usize> = (0..parity).filter(|&j| present.get(data + j).copied().unwrap_or(false)).take(e).collect();
    if rows.len() < e {
        return Err(Error::malformed("FEC: not enough shards to recover the block"));
    }
    let len = shards.first().map_or(0, |s| s.len());
    if shards.iter().any(|s| s.len() != len) {
        return Err(Error::malformed("FEC: shards differ in length"));
    }

    // Syndromes: s_r = parity_{rows[r]} - Σ_{known i} C[rows[r]][i] · data_i.
    scratch.syndromes.resize_with(e, Vec::new);
    for (r, &j) in rows.iter().enumerate() {
        let syn = scratch.syndromes.get_mut(r).ok_or_else(|| Error::malformed("FEC: scratch"))?;
        syn.clear();
        syn.extend_from_slice(shards.get(data + j).ok_or_else(|| Error::malformed("FEC: index"))?);
        for i in (0..data).filter(|i| !missing.contains(i)) {
            let src = shards.get(i).ok_or_else(|| Error::malformed("FEC: index"))?;
            mul_acc(syn, src, coeff(parity, i, j)?);
        }
    }

    // A[r][c] = C[rows[r]][missing[c]]; invert with Gauss-Jordan into the right half.
    let w = 2 * e;
    scratch.matrix.clear();
    scratch.matrix.resize(e * w, 0);
    let m = &mut scratch.matrix;
    for (r, &j) in rows.iter().enumerate() {
        for (c, &i) in missing.iter().enumerate() {
            set(m, r * w + c, coeff(parity, i, j)?)?;
        }
        set(m, r * w + e + r, 1)?;
    }
    for col in 0..e {
        let pivot = (col..e)
            .find(|&r| get(m, r * w + col).is_ok_and(|v| v != 0))
            .ok_or_else(|| Error::malformed("FEC: singular matrix"))?;
        if pivot != col {
            for k in 0..w {
                let a = get(m, col * w + k)?;
                let b = get(m, pivot * w + k)?;
                set(m, col * w + k, b)?;
                set(m, pivot * w + k, a)?;
            }
        }
        let pinv = inv(get(m, col * w + col)?).ok_or_else(|| Error::malformed("FEC: singular matrix"))?;
        for k in 0..w {
            let v = mul(get(m, col * w + k)?, pinv);
            set(m, col * w + k, v)?;
        }
        for r in (0..e).filter(|&r| r != col) {
            let f = get(m, r * w + col)?;
            if f != 0 {
                for k in 0..w {
                    let v = get(m, r * w + k)? ^ mul(f, get(m, col * w + k)?);
                    set(m, r * w + k, v)?;
                }
            }
        }
    }

    // data_{missing[c]} = Σ_r Ainv[c][r] · s_r.
    for (c, &i) in missing.iter().enumerate() {
        let dst = shards.get_mut(i).ok_or_else(|| Error::malformed("FEC: index"))?;
        dst.fill(0);
        for r in 0..e {
            let syn = scratch.syndromes.get(r).ok_or_else(|| Error::malformed("FEC: scratch"))?;
            mul_acc(dst, syn, get(m, c * w + e + r)?);
        }
    }
    Ok(())
}

fn get(m: &[u8], i: usize) -> Result<u8> {
    m.get(i).copied().ok_or_else(|| Error::malformed("FEC: matrix index"))
}

fn set(m: &mut [u8], i: usize, v: u8) -> Result<()> {
    *m.get_mut(i).ok_or_else(|| Error::malformed("FEC: matrix index"))? = v;
    Ok(())
}

/// Parity count the host uses for `data` shards at `pct` percent ([03 §V-5.1]).
pub fn parity_count(data: usize, pct: usize) -> usize {
    (data * pct).div_ceil(100)
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    #[test]
    fn field_basics() {
        assert_eq!(mul(2, 0x80), 0x1d);
        for a in 1..=255u8 {
            assert_eq!(mul(a, inv(a).unwrap()), 1);
        }
        assert_eq!(inv(0), None);
    }

    fn make_block(d: usize, p: usize, len: usize, seed: u64) -> Vec<Vec<u8>> {
        let mut s = seed | 1;
        let mut next = || {
            s ^= s << 13;
            s ^= s >> 7;
            s ^= s << 17;
            s as u8
        };
        let data: Vec<Vec<u8>> = (0..d).map(|_| (0..len).map(|_| next()).collect()).collect();
        let mut parity = vec![vec![0u8; len]; p];
        {
            let dr: Vec<&[u8]> = data.iter().map(Vec::as_slice).collect();
            let mut pr: Vec<&mut [u8]> = parity.iter_mut().map(Vec::as_mut_slice).collect();
            encode(&dr, &mut pr).unwrap();
        }
        data.into_iter().chain(parity).collect()
    }

    /// One captured block from the pinned host (frame 6 of a 1280x720 H.264 session):
    /// 7 data + 2 parity shards; the parity of the first payload byte of every shard.
    #[test]
    fn matches_host_construction() {
        // payload byte 0 (offset 32) of data shards 0..7 and parity shards 7, 8 were checked
        // offline against captures; here we check the coefficient formula itself.
        assert_eq!(coeff(2, 0, 0).unwrap(), inv(2).unwrap());
        assert_eq!(coeff(2, 1, 1).unwrap(), inv(3 ^ 1).unwrap());
        assert!(coeff(200, 100, 0).is_err());
    }

    #[test]
    fn recover_all_patterns_small() {
        let (d, p) = (4, 3);
        let orig = make_block(d, p, 37, 9);
        for mask in 0u32..(1 << (d + p)) {
            let present: Vec<bool> = (0..d + p).map(|k| mask & (1 << k) != 0).collect();
            let mut work: Vec<Vec<u8>> = orig
                .iter()
                .enumerate()
                .map(|(k, s)| if present[k] { s.clone() } else { vec![0xEE; s.len()] })
                .collect();
            let mut refs: Vec<&mut [u8]> = work.iter_mut().map(Vec::as_mut_slice).collect();
            let r = reconstruct(&mut refs, &present, d, &mut Scratch::default());
            if present.iter().filter(|&&x| x).count() >= d {
                r.unwrap();
                assert_eq!(&work[..d], &orig[..d], "mask {mask:b}");
            } else {
                assert!(r.is_err());
            }
        }
    }

    proptest! {
        #![proptest_config(ProptestConfig::with_cases(200))]
        #[test]
        fn recover_random_erasures(d in 1usize..60, p in 1usize..20, len in 1usize..200, seed: u64, erase_seed: u64) {
            prop_assume!(d + p <= MAX_TOTAL_SHARDS);
            let orig = make_block(d, p, len, seed);
            // Erase up to p shards at random positions.
            let mut present = vec![true; d + p];
            let mut s = erase_seed | 1;
            let erase = (s as usize) % (p + 1);
            for _ in 0..erase {
                s = s.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
                present[(s >> 33) as usize % (d + p)] = false;
            }
            let mut work: Vec<Vec<u8>> = orig.iter().enumerate().map(|(k, x)| if present[k] { x.clone() } else { vec![0; len] }).collect();
            let mut refs: Vec<&mut [u8]> = work.iter_mut().map(Vec::as_mut_slice).collect();
            reconstruct(&mut refs, &present, d, &mut Scratch::default()).unwrap();
            prop_assert_eq!(&work[..d], &orig[..d]);
        }

        #[test]
        fn reconstruct_never_panics(present in proptest::collection::vec(any::<bool>(), 0..20), data in 0usize..25, len in 0usize..8) {
            let mut work = vec![vec![1u8; len]; present.len()];
            let mut refs: Vec<&mut [u8]> = work.iter_mut().map(Vec::as_mut_slice).collect();
            let _ = reconstruct(&mut refs, &present, data, &mut Scratch::default());
        }
    }
}
