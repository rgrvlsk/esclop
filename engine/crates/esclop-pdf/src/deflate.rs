// SPDX-License-Identifier: MPL-2.0
//! Flate for PDF streams: libdeflate at its strongest level, and PNG row predictors for images
//! (`/DecodeParms << /Predictor 15 >>`), choosing each row's filter by the minimum sum of
//! absolute differences, as PNG encoders do.

use libdeflater::{CompressionLvl, Compressor};

/// zlib-wrapped deflate, what `/FlateDecode` reads, at libdeflate level 1..=12.
pub fn zlib(data: &[u8], level: i32) -> Vec<u8> {
    let lvl = CompressionLvl::new(level).unwrap_or_else(|_| CompressionLvl::best());
    let mut c = Compressor::new(lvl);
    let mut out = vec![0u8; c.zlib_compress_bound(data.len())];
    let n = c.zlib_compress(data, &mut out).expect("bound is large enough");
    out.truncate(n);
    out.shrink_to_fit();
    out
}

/// The most `zlib` allocates for `len` bytes: the output's bound, and libdeflate's tables (9 MB at
/// level 12).
pub fn zlib_need(len: usize) -> usize {
    len + len / 1000 + (10 << 20)
}

/// The part of a row `png_filter` works on at a time.
const PIECE: usize = 1 << 16;

/// Bytes `from..to` of `row` under each of the five filters, `up` giving the row above.
fn candidates(row: &[u8], up: impl Fn(usize) -> u8, bpp: usize, from: usize, to: usize, out: &mut [Vec<u8>; 5]) {
    for i in from..to {
        let a = if i >= bpp { row[i - bpp] } else { 0 };
        let b = up(i);
        let c = if i >= bpp { up(i - bpp) } else { 0 };
        let (x, at) = (row[i], i - from);
        out[0][at] = x;
        out[1][at] = x.wrapping_sub(a);
        out[2][at] = x.wrapping_sub(b);
        out[3][at] = x.wrapping_sub(((a as u16 + b as u16) / 2) as u8);
        out[4][at] = x.wrapping_sub(paeth(a, b, c));
    }
}

/// Rows of `bytes_per_row`, each prefixed with its PNG filter type. `bpp` is bytes per pixel
/// (at least 1), the distance the Sub, Average and Paeth filters look back. Rows are tried a piece
/// at a time: an image can be one row long, and five copies of it would outweigh everything else.
pub fn png_filter(data: &[u8], bytes_per_row: usize, bpp: usize) -> Vec<u8> {
    let rows = data.len() / bytes_per_row.max(1);
    let mut out = Vec::with_capacity(rows * (bytes_per_row + 1));
    let mut cand: [Vec<u8>; 5] = std::array::from_fn(|_| vec![0u8; bytes_per_row.min(PIECE)]);
    for r in 0..rows {
        let row = &data[r * bytes_per_row..(r + 1) * bytes_per_row];
        let fill = |from: usize, cand: &mut [Vec<u8>; 5]| {
            let to = (from + PIECE).min(bytes_per_row);
            match r.checked_sub(1).map(|r| &data[r * bytes_per_row..(r + 1) * bytes_per_row]) {
                Some(up) => candidates(row, |i| up[i], bpp, from, to, cand),
                None => candidates(row, |_| 0, bpp, from, to, cand),
            }
            to - from
        };
        let mut cost = [0u64; 5];
        for from in (0..bytes_per_row).step_by(PIECE) {
            let n = fill(from, &mut cand);
            for (cost, v) in cost.iter_mut().zip(&cand) {
                *cost += v[..n].iter().map(|&b| (b as i8).unsigned_abs() as u64).sum::<u64>();
            }
        }
        let best = (0..5).min_by_key(|&k| cost[k]).unwrap_or(0);
        out.push(best as u8);
        for from in (0..bytes_per_row).step_by(PIECE) {
            // A row of one piece is still there.
            let n = if bytes_per_row > PIECE { fill(from, &mut cand) } else { bytes_per_row };
            out.extend_from_slice(&cand[best][..n]);
        }
    }
    out
}

/// Reverses PNG row filters (predictors 10 to 15): `rows` rows of `row` bytes, each stored
/// after a filter-type byte. `None` when the data is short or a filter type is unknown.
pub fn png_unfilter(data: &[u8], row: usize, bpp: usize, rows: usize) -> Option<Vec<u8>> {
    if data.len() < rows * (row + 1) {
        return None;
    }
    let mut out = vec![0u8; rows * row];
    for y in 0..rows {
        let ty = data[y * (row + 1)];
        let src = &data[y * (row + 1) + 1..(y + 1) * (row + 1)];
        let (done, cur) = out.split_at_mut(y * row);
        let prev = if y > 0 { &done[(y - 1) * row..] } else { &[][..] };
        let cur = &mut cur[..row];
        for x in 0..row {
            let a = if x >= bpp { cur[x - bpp] } else { 0 };
            let b = prev.get(x).copied().unwrap_or(0);
            let c = if x >= bpp { prev.get(x - bpp).copied().unwrap_or(0) } else { 0 };
            cur[x] = src[x].wrapping_add(match ty {
                0 => 0,
                1 => a,
                2 => b,
                3 => ((u16::from(a) + u16::from(b)) / 2) as u8,
                4 => paeth(a, b, c),
                _ => return None,
            });
        }
    }
    Some(out)
}

fn paeth(a: u8, b: u8, c: u8) -> u8 {
    let p = a as i16 + b as i16 - c as i16;
    let (pa, pb, pc) = ((p - a as i16).abs(), (p - b as i16).abs(), (p - c as i16).abs());
    if pa <= pb && pa <= pc {
        a
    } else if pb <= pc {
        b
    } else {
        c
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_row_longer_than_a_piece_is_filtered_as_one() {
        // By the definition of each filter, for a row and a half of pieces and the row above it.
        let n = PIECE * 5 / 2;
        let data: Vec<u8> = (0..n * 2).map(|i| (i * i / 977 + i / 3) as u8).collect();
        let out = png_filter(&data, n, 3);
        for r in 0..2 {
            let at = |r: usize, i: usize| data[r * n + i];
            let by = |k: usize| -> Vec<u8> {
                (0..n)
                    .map(|i| {
                        let a = if i >= 3 { at(r, i - 3) } else { 0 };
                        let b = if r > 0 { at(r - 1, i) } else { 0 };
                        let c = if r > 0 && i >= 3 { at(r - 1, i - 3) } else { 0 };
                        let average = ((u16::from(a) + u16::from(b)) / 2) as u8;
                        at(r, i).wrapping_sub([0, a, b, average, paeth(a, b, c)][k])
                    })
                    .collect()
            };
            let cost = |k: &usize| by(*k).iter().map(|v| u64::from((*v as i8).unsigned_abs())).sum::<u64>();
            let best = (0..5).min_by_key(cost).unwrap();
            let row = &out[r * (n + 1)..(r + 1) * (n + 1)];
            assert!(usize::from(row[0]) == best && row[1..] == by(best));
        }
    }

    #[test]
    fn unfilter_reverses_filter() {
        let (row, bpp, rows) = (12, 3, 5);
        let raw: Vec<u8> = (0..row * rows).map(|i| ((i * 29) % 256) as u8).collect();
        let filtered = super::png_filter(&raw, row, bpp);
        assert_eq!(super::png_unfilter(&filtered, row, bpp, rows), Some(raw));
        assert_eq!(super::png_unfilter(&filtered[1..], row, bpp, rows), None);
    }

    use super::*;

    #[test]
    fn png_filter_round_trips() {
        let (w, h, bpp) = (37usize, 11usize, 3usize);
        let data: Vec<u8> = (0..w * h * bpp).map(|i| ((i * 7) ^ (i / 5)) as u8).collect();
        let f = png_filter(&data, w * bpp, bpp);
        // undo the filters
        let mut out = vec![0u8; data.len()];
        for r in 0..h {
            let t = f[r * (w * bpp + 1)];
            let src = &f[r * (w * bpp + 1) + 1..(r + 1) * (w * bpp + 1)];
            for i in 0..w * bpp {
                let a = if i >= bpp { out[r * w * bpp + i - bpp] } else { 0 };
                let b = if r > 0 { out[(r - 1) * w * bpp + i] } else { 0 };
                let c = if r > 0 && i >= bpp { out[(r - 1) * w * bpp + i - bpp] } else { 0 };
                let pred = match t {
                    0 => 0,
                    1 => a,
                    2 => b,
                    3 => ((a as u16 + b as u16) / 2) as u8,
                    _ => paeth(a, b, c),
                };
                out[r * w * bpp + i] = src[i].wrapping_add(pred);
            }
        }
        assert_eq!(out, data);
    }
}
