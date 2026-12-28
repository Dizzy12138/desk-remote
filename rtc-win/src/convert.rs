//! BGRA to NV12 (BT.709, limited range) with bilinear scaling, for computers without a usable graphics driver.

/// Fills `out` with `width`×`height` NV12. Both must be even.
pub fn nv12(source: &[u8], stride: usize, from: (u32, u32), to: (u32, u32), out: &mut Vec<u8>) {
    let (width, height) = (to.0 as usize, to.1 as usize);
    out.resize(width * height * 3 / 2, 0);
    let (luma, chroma) = out.split_at_mut(width * height);
    let threads = std::thread::available_parallelism()
        .map_or(1, |n| n.get())
        .min(8);
    // Whole pairs of rows per band, because one chroma row covers two luma rows.
    let band = (height / 2).div_ceil(threads).max(1);
    let columns: Vec<(usize, usize, u32)> = (0..width)
        .map(|x| position(x, width, from.0 as usize))
        .collect();
    std::thread::scope(|scope| {
        for (index, (luma, chroma)) in luma
            .chunks_mut(band * 2 * width)
            .zip(chroma.chunks_mut(band * width))
            .enumerate()
        {
            let columns = &columns;
            scope.spawn(move || {
                let mut rgb = vec![[0u16; 3]; width * 2];
                for (pair, (luma, chroma)) in luma
                    .chunks_mut(2 * width)
                    .zip(chroma.chunks_mut(width))
                    .enumerate()
                {
                    let y = (index * band + pair) * 2;
                    for (row, line) in rgb.chunks_mut(width).enumerate() {
                        let (top, bottom, weight) = position(y + row, height, from.1 as usize);
                        scale_row(
                            &source[top * stride..],
                            &source[bottom * stride..],
                            weight,
                            columns,
                            line,
                        );
                    }
                    for (y, [b, g, r]) in luma.iter_mut().zip(&rgb) {
                        let (r, g, b) = (i32::from(*r), i32::from(*g), i32::from(*b));
                        *y = ((47 * r + 157 * g + 16 * b + 128 + (16 << 8)) >> 8) as u8;
                    }
                    let (first, second) = rgb.split_at(width);
                    for x in (0..width).step_by(2) {
                        let sum = |c: usize| {
                            i32::from(first[x][c])
                                + i32::from(first[x + 1][c])
                                + i32::from(second[x][c])
                                + i32::from(second[x + 1][c])
                        };
                        let (b, g, r) = (sum(0), sum(1), sum(2));
                        chroma[x] = ((-26 * r - 86 * g + 112 * b + 512 + (128 << 10)) >> 10) as u8;
                        chroma[x + 1] =
                            ((112 * r - 102 * g - 10 * b + 512 + (128 << 10)) >> 10) as u8;
                    }
                }
            });
        }
    });
}

/// The two source positions around the centre of an output pixel, and the weight (0–256) of the second.
fn position(index: usize, output: usize, input: usize) -> (usize, usize, u32) {
    let centre = ((2 * index as u64 + 1) * input as u64 * 128 / output as u64).saturating_sub(128);
    let first = ((centre >> 8) as usize).min(input - 1);
    (first, (first + 1).min(input - 1), (centre & 255) as u32)
}

fn scale_row(
    top: &[u8],
    bottom: &[u8],
    weight: u32,
    columns: &[(usize, usize, u32)],
    out: &mut [[u16; 3]],
) {
    for (pixel, (left, right, across)) in out.iter_mut().zip(columns) {
        for (channel, value) in pixel.iter_mut().enumerate() {
            let at = |row: &[u8], x: usize| u32::from(row[x * 4 + channel]);
            let upper = at(top, *left) * (256 - across) + at(top, *right) * across;
            let lower = at(bottom, *left) * (256 - across) + at(bottom, *right) * across;
            *value = ((upper * (256 - weight) + lower * weight + (1 << 15)) >> 16) as u16;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn solid(pixel: [u8; 4], width: usize, height: usize, stride: usize) -> Vec<u8> {
        let mut image = vec![0; stride * height];
        for row in image.chunks_mut(stride) {
            for p in row[..width * 4].chunks_mut(4) {
                p.copy_from_slice(&pixel);
            }
        }
        image
    }

    #[test]
    fn colours_follow_bt709() {
        for (bgra, expected) in [
            ([255, 255, 255, 0], (235, 128, 128)),
            ([0, 0, 0, 0], (16, 128, 128)),
            ([0, 0, 255, 0], (63, 102, 240)),
            ([255, 0, 0, 0], (32, 240, 118)),
        ] {
            let image = solid(bgra, 10, 6, 48);
            let mut out = Vec::new();
            nv12(&image, 48, (10, 6), (4, 4), &mut out);
            assert_eq!(out.len(), 24);
            assert!(
                out[..16].iter().all(|y| y.abs_diff(expected.0) <= 1),
                "{out:?}"
            );
            assert!(
                out[16..]
                    .chunks(2)
                    .all(|c| c[0].abs_diff(expected.1) <= 1 && c[1].abs_diff(expected.2) <= 1),
                "{out:?}"
            );
        }
    }

    #[test]
    fn same_size_keeps_every_pixel() {
        let mut image = solid([0, 0, 0, 0], 4, 2, 16);
        image[4..8].copy_from_slice(&[255, 255, 255, 0]);
        let mut out = Vec::new();
        nv12(&image, 16, (4, 2), (4, 2), &mut out);
        assert_eq!(out[..8], [16, 235, 16, 16, 16, 16, 16, 16]);
    }
}
