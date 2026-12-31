// SPDX-License-Identifier: GPL-3.0-or-later
//! `fit`: the highest quality, then the largest scale, whose output is at most `target_bytes`.
//! Each probe encodes from the decoded original, so nothing compounds.
//!
//! Large JPEG and WebP images first take a shortcut (`quick` below): it narrows the quality on a
//! sample of the image and confirms it with full encodes. When those do not agree with the sample,
//! or the image has to shrink, the search over full encodes runs as for every other image. Either
//! way a result is a full encode that was measured against the target.

use super::geometry::{resized_copy, scaled};
use super::{Carry, Encoded, carry, default_format, encode_content, finish, jpeg_markers, open, parse_params};
use crate::codec::{self, jpeg::TranscodeOptions};
use crate::ctx::Ctx;
use crate::error::{EngineError, Result};
use crate::meta;
use crate::pixels;
use crate::pixels::Content;
use crate::protocol::{EncodeParams, Filter, FitParams, Format, OpResult, Request};
use image::DynamicImage;
use rayon::prelude::*;
use std::cell::RefCell;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};

pub fn fit(req: &Request, ctx: &Ctx) -> Result<OpResult> {
    let (p, ignored) = parse_params::<FitParams>(&req.params)?;
    if p.target_bytes == 0 {
        return Err(EngineError::invalid("`target_bytes` must be > 0"));
    }
    let min_q = p.min_quality.unwrap_or(10);
    let mut max_q = p.max_quality.unwrap_or(95);
    let min_scale = p.min_scale.unwrap_or(0.1);
    if min_q > 100 || max_q > 100 || min_q > max_q {
        return Err(EngineError::invalid("need 0 <= min_quality <= max_quality <= 100"));
    }
    if !(min_scale > 0.0 && min_scale <= 1.0) {
        return Err(EngineError::invalid("`min_scale` must be in (0, 1]"));
    }
    let (bytes, target) = open(req, &p.out)?;
    let in_fmt = pixels::detect(&bytes)?;
    let fmt = p.format.unwrap_or(default_format(in_fmt));
    if !fmt.encodable() {
        return Err(EngineError::unsupported(format!("the engine cannot encode {}", fmt.name())));
    }
    let goal = p.target_bytes;
    if fmt == in_fmt && bytes.len() as u64 <= goal {
        return Err(EngineError::new(
            crate::error::ErrorCode::AlreadySmaller,
            format!("the input ({} bytes) is already within {goal} bytes; nothing was written", bytes.len()),
        ));
    }
    // A JPEG never gets better by re-encoding above its own quality.
    if in_fmt == Format::Jpeg
        && fmt == Format::Jpeg
        && let Some(t) = meta::JpegParts::parse(&bytes).ok().and_then(|j| j.luma_qtable())
    {
        max_q = max_q.min(codec::jpeg::codec().estimate_quality(&t).max(min_q));
    }
    let decoded = pixels::decode(&bytes, matches!(fmt, Format::Gif | Format::Webp), &ctx.sub(0.0, 0.1))?;
    let content = pixels::orient_content(decoded.content, decoded.meta.orientation);
    let c_meta = carry(&decoded.meta, &p.out, true);
    let (w, h) = content.dimensions();

    const BUDGET: f32 = 24.0;
    let probes = AtomicU32::new(0);
    let quiet = Ctx::new(ctx.cancel_flag(), std::sync::Arc::new(|_, _| {}));
    let animated = matches!(fmt, Format::Gif | Format::Webp);
    // Large images do not keep the full-size pixels while probing smaller scales: each scale is
    // decoded afresh, so the original, a resized copy and an encoder never coexist.
    let big = w as u64 * h as u64 >= 8_000_000;
    let full: RefCell<Option<Content>> = RefCell::new(Some(content));
    // JPEG probes are progressive with the standard scan script: within a few percent of the
    // final size, without the memory of mozjpeg's scan search, whose buffers grow with quality.
    // The chosen file then goes through the search once, which can only come out smaller.
    let encode_with = |c: &Content, q: u8, strips: bool| -> Result<Encoded> {
        ctx.check()?;
        let n = probes.fetch_add(1, Ordering::Relaxed);
        ctx.progress(0.1 + 0.88 * (n as f32 / BUDGET).min(1.0), "search");
        let enc = EncodeParams {
            quality: Some(q),
            lossy: p.lossy,
            speed: p.speed,
            lossless: Some(false),
            jpeg_fast_scans: true,
            jpeg_strips: strips,
            ..Default::default()
        };
        let e = encode_content(c, fmt, &enc, &c_meta, &quiet)?;
        crate::log::debug(&format!(
            "fit probe q{q} {}x{} strips={strips}: {} bytes (target {goal}), peak {} MB",
            e.width,
            e.height,
            e.bytes.len(),
            crate::log::peak_rss_mb()
        ));
        Ok(e)
    };
    let encode_q = |c: &Content, q: u8| encode_with(c, q, false);
    let at_scale = |scale: f64| -> Result<Content> {
        let (nw, nh) = scaled(w, h, scale);
        if big {
            full.borrow_mut().take();
            let d = pixels::decode(&bytes, animated, &quiet)?;
            let original = pixels::orient_content(d.content, d.meta.orientation);
            resized_copy(&original, nw, nh, Filter::Lanczos3, &quiet)
        } else {
            resized_copy(full.borrow().as_ref().expect("kept for small images"), nw, nh, Filter::Lanczos3, &quiet)
        }
    };
    let fits = |e: &Encoded| e.bytes.len() as u64 <= goal;

    // Highest quality in [lo, hi] that fits `c`, given that `lo` fits (`lo_enc`).
    let best_quality = |c: &Content, lo: u8, lo_enc: Encoded, hi: u8| -> Result<(u8, Encoded)> {
        let (mut lo, mut best, mut hi) = (lo, lo_enc, hi);
        if lo == hi {
            return Ok((lo, best));
        }
        let top = encode_q(c, hi)?;
        if fits(&top) {
            return Ok((hi, top));
        }
        drop(top);
        while hi - lo > 1 {
            let mid = lo + (hi - lo) / 2;
            let e = encode_q(c, mid)?;
            if fits(&e) {
                lo = mid;
                best = e;
            } else {
                hi = mid;
            }
        }
        Ok((lo, best))
    };

    // The highest quality in [min_q, max_q] that fits the whole image, when a sample finds it and
    // full encodes confirm it: that one fits and the next does not. Otherwise `None`.
    let quick = |c: &Content| -> Result<Option<(u8, Encoded)>> {
        let Some(sample) = Sample::new(c, fmt) else { return Ok(None) };
        ctx.progress(0.1, "search");
        let carried = [&c_meta.icc, &c_meta.exif, &c_meta.xmp].into_iter().flatten().map(|m| m.len()).sum();
        let mut curve = sample.curve(min_q, max_q, goal, carried, |c, q| {
            let enc = EncodeParams { quality: Some(q), jpeg_fast_scans: true, ..Default::default() };
            Ok(encode_content(c, fmt, &enc, &Carry::default(), &quiet)?.bytes.len())
        })?;
        drop(sample);
        // At low quality strips choose coarser coefficients than one pass, which shows in the score.
        let confirm = |c: &Content, q: u8| encode_with(c, q, q >= STRIPS_MIN_QUALITY);
        // `lo` is known to fit, `hi` not to
        let (mut lo, mut hi) = (None, None);
        // the sample's guess, then guesses corrected by the sizes measured so far
        for _ in 0..4 {
            let from = lo.as_ref().map_or(min_q, |(q, _)| q + 1);
            let to = hi.map_or(max_q, |q: u8| q - 1);
            let Some(q) = curve.highest(from, to, goal) else { return Ok(None) };
            if fmt == Format::Webp && q < WEBP_STEADY_QUALITY {
                return Ok(None);
            }
            let above = (q < to).then_some(q + 1);
            let pair = above.and_then(|a| Some((a, SecondEncode::reserve(c, fmt)?)));
            let (first, second) = match &pair {
                Some((a, _)) => rayon::join(|| confirm(c, q), || confirm(c, *a).map(Some)),
                None => (confirm(c, q), Ok(None)),
            };
            drop(pair);
            let (first, second) = (first?, second?);
            curve.correct(q, first.bytes.len());
            if !fits(&first) {
                if q == from {
                    return Ok(lo);
                }
                hi = Some(q);
                continue;
            }
            lo = Some((q, first));
            let Some(a) = above else { return Ok(lo) };
            // encoded in turn when there was no memory for both, with the same outcome
            let second = second.map_or_else(|| confirm(c, a), Ok)?;
            if !fits(&second) {
                return Ok(lo);
            }
            curve.correct(a, second.bytes.len());
            lo = Some((a, second));
            if a == to {
                return Ok(lo);
            }
        }
        Ok(None)
    };

    let found = quick(full.borrow().as_ref().unwrap())?;
    let is_quick = found.is_some();
    // the floor of the full search, or the answer when the shortcut has it
    let (floor_q, floor) = match found {
        Some(f) => f,
        None => (min_q, encode_q(full.borrow().as_ref().unwrap(), min_q)?),
    };
    let (q, scale, enc, fitted) = if is_quick {
        (floor_q, 1.0, floor, true)
    } else if fits(&floor) {
        let f = full.borrow();
        let (q, e) = best_quality(f.as_ref().unwrap(), min_q, floor, max_q)?;
        (q, 1.0, e, true)
    } else if !p.allow_resize.unwrap_or(true) || fmt == Format::Gif && w.max(h) <= 16 {
        (min_q, 1.0, floor, false)
    } else {
        // Largest scale that fits at the lowest quality, from an area estimate, then bisection.
        let mut lo_s = min_scale;
        let mut hi_s = 1.0f64;
        let mut best: Option<(f64, Encoded)> = None;
        let mut guess = ((goal as f64 / floor.bytes.len() as f64).sqrt() * 0.95).clamp(min_scale, 0.99);
        drop(floor);
        for _ in 0..7 {
            let e = encode_q(&at_scale(guess)?, min_q)?;
            if fits(&e) {
                lo_s = guess;
                best = Some((guess, e));
            } else {
                hi_s = guess;
            }
            if hi_s / lo_s < 1.04 || (best.is_none() && guess <= min_scale) {
                break;
            }
            guess = if best.is_some() { (lo_s + hi_s) / 2.0 } else { (guess * 0.7).max(min_scale) };
        }
        match best {
            Some((s, e)) => {
                let (q, e) = best_quality(&at_scale(s)?, min_q, e, max_q)?;
                (q, s, e, true)
            }
            None => {
                let e = encode_q(&at_scale(min_scale)?, min_q)?;
                let ok = fits(&e);
                (min_q, min_scale, e, ok)
            }
        }
    };
    full.borrow_mut().take();
    let pixels = enc.width as u64 * enc.height as u64;
    let enc = if fmt == Format::Jpeg && (!is_quick || pixels <= QUICK_SCAN_SEARCH_MAX_PIXELS) {
        ctx.check()?;
        ctx.progress(0.98, "transcode");
        // the bytes a new encode of the pixels with the scan search would have, in half the time
        let opts = TranscodeOptions { progressive: true, markers: &jpeg_markers(&c_meta) };
        let bytes = codec::jpeg::codec().transcode(&enc.bytes, &opts)?;
        if bytes.len() <= enc.bytes.len() { Encoded { bytes, ..enc } } else { enc }
    } else {
        enc
    };
    ctx.check()?;
    let mut r = finish(&target, bytes.len() as u64, enc, true, ignored, ctx)?;
    r.quality = Some(q);
    r.scale = Some(scaled(w, h, scale).0 as f64 / w as f64);
    r.fitted = Some(fitted);
    Ok(r)
}

/// Largest JPEG from the shortcut whose scans are searched for the smallest file: 1 to 7 % smaller
/// for the same pixels, but on one core, so on larger images it would double the time.
const QUICK_SCAN_SEARCH_MAX_PIXELS: u64 = 4_000_000;

/// Below this quality WebP sizes go up and down by several percent from one step to the next, so
/// two neighbours do not prove a boundary.
const WEBP_STEADY_QUALITY: u8 = 30;

/// Lowest quality at which JPEG strips look the same as one pass.
const STRIPS_MIN_QUALITY: u8 = 30;

/// Below this many pixels full encodes are quick and a sample says little about the whole.
const SAMPLE_MIN_PIXELS: u64 = 1_000_000;

/// Memory for the second of two encodes that run together. It holds one encode of a 25-megapixel
/// JPEG, and every `fit` in the process shares it: larger images, and those that find it taken,
/// encode one after the other, with the same result.
const SECOND_ENCODE_BYTES: u64 = 100_000_000;

static RESERVED: AtomicU64 = AtomicU64::new(0);

struct SecondEncode(u64);

impl SecondEncode {
    fn reserve(c: &Content, fmt: Format) -> Option<SecondEncode> {
        let (w, h) = c.dimensions();
        // measured, per pixel; an image with alpha is also copied to flatten it
        let per_pixel = match (fmt, c) {
            (Format::Jpeg, Content::Still(DynamicImage::ImageRgba8(_))) => 11,
            (Format::Jpeg, _) => 4,
            _ => 16,
        };
        let bytes = w as u64 * h as u64 * per_pixel;
        let reserved = SecondEncode(bytes);
        let used = RESERVED.fetch_add(bytes, Ordering::AcqRel);
        // dropping `reserved` gives it back
        (used + bytes <= SECOND_ENCODE_BYTES).then_some(reserved)
    }
}

impl Drop for SecondEncode {
    fn drop(&mut self) {
        RESERVED.fetch_sub(self.0, Ordering::AcqRel);
    }
}

/// Whole bands of rows from all over an image, encoded in its place while the search is far from
/// the answer.
struct Sample {
    content: Content,
    /// Image rows per sampled row.
    scale: f64,
}

impl Sample {
    fn new(c: &Content, fmt: Format) -> Option<Sample> {
        // JPEG blocks do not look at their neighbours; WebP predicts from the row above.
        let band = match fmt {
            Format::Jpeg => 16,
            Format::Webp => 64,
            _ => return None,
        };
        let Content::Still(img) = c else { return None };
        let (w, h) = (img.width(), img.height());
        let bands = (h / band) as usize;
        if (w as u64 * h as u64) < SAMPLE_MIN_PIXELS {
            return None;
        }
        // half a megapixel or more: from half of a small image to an eighth of a large one
        let step = ((w as u64 * h as u64) >> 19).clamp(2, 8) as usize;
        let picked = bands / step;
        if picked < 4 {
            return None;
        }
        let size = img.as_bytes().len() / h as usize * band as usize;
        let mut data = Vec::with_capacity(size * picked);
        for i in 0..picked {
            // a different band of each group, so that evenly spaced content is not missed
            let at = i * step + i * 5 % step;
            data.extend_from_slice(&img.as_bytes()[at * size..][..size]);
        }
        let rows = picked as u32 * band;
        let sampled = match img {
            DynamicImage::ImageLuma8(_) => image::GrayImage::from_raw(w, rows, data)?.into(),
            DynamicImage::ImageRgb8(_) => image::RgbImage::from_raw(w, rows, data)?.into(),
            // WebP keeps alpha losslessly, at a size that does not follow the image's
            DynamicImage::ImageRgba8(_) if fmt == Format::Jpeg => image::RgbaImage::from_raw(w, rows, data)?.into(),
            _ => return None,
        };
        let content = Content::Still(pixels::flatten(sampled));
        Some(Sample { content, scale: h as f64 / rows as f64 })
    }

    /// The sample's size at a few qualities, close together around the one that meets `goal`.
    fn curve(
        &self,
        min: u8,
        max: u8,
        goal: u64,
        carried: usize,
        size: impl Fn(&Content, u8) -> Result<usize> + Sync,
    ) -> Result<Curve> {
        // headers and tables, which do not grow with the image
        const HEADER: f64 = 600.0;
        let mut k = Curve { sizes: Vec::new(), ratio: 1.0 };
        let (from, to) = (min as u32, max as u32);
        let mut qs: Vec<u8> = (0..6).map(|i| (from + (to - from) * i / 5) as u8).collect();
        // then around the boundary, until it lies between two sampled qualities: the encoder's
        // quality scale has steps, so a guess between distant ones is a few percent off
        for _ in 0..4 {
            qs.dedup();
            qs.retain(|&q| !k.sampled(q));
            if qs.is_empty() {
                break;
            }
            let new: Vec<(u8, f64)> = qs
                .par_iter()
                .map(|&q| {
                    let bytes = size(&self.content, q)? as f64;
                    Ok((q, (bytes - HEADER).max(1.0) * self.scale + HEADER + carried as f64))
                })
                .collect::<Result<_>>()?;
            k.sizes.extend(new);
            k.sizes.sort_by_key(|s| s.0);
            let Some(q) = k.highest(min, max, goal) else { break };
            if k.sampled(q) && (q == max || k.sampled(q + 1)) {
                break;
            }
            qs = (q.saturating_sub(1).max(min)..=(q + 2).min(max)).collect();
        }
        Ok(k)
    }
}

/// Estimated size of the whole image by quality.
struct Curve {
    /// (quality, bytes), by quality.
    sizes: Vec<(u8, f64)>,
    /// Real size over the sample's, from the last full encode.
    ratio: f64,
}

impl Curve {
    fn sampled(&self, q: u8) -> bool {
        self.sizes.iter().any(|s| s.0 == q)
    }

    /// Between two sampled qualities the size grows by a constant factor per step.
    fn at(&self, q: u8) -> f64 {
        let i = self.sizes.partition_point(|s| s.0 < q).min(self.sizes.len() - 1);
        let (b, size_b) = self.sizes[i];
        if b <= q || i == 0 {
            return size_b;
        }
        let (a, size_a) = self.sizes[i - 1];
        size_a * (size_b / size_a).powf((q - a) as f64 / (b - a) as f64)
    }

    /// The highest quality in [lo, hi] expected to fit.
    fn highest(&self, lo: u8, hi: u8, goal: u64) -> Option<u8> {
        (lo..=hi).rev().find(|&q| self.at(q) * self.ratio <= goal as f64)
    }

    fn correct(&mut self, q: u8, bytes: usize) {
        self.ratio = bytes as f64 / self.at(q);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::synth;
    use serde_json::json;

    fn run(img: &DynamicImage, params: serde_json::Value, ctx: &Ctx) -> Result<(OpResult, Vec<u8>)> {
        let d = tempfile::tempdir().unwrap();
        let (input, output) = (d.path().join("in.png"), d.path().join("out"));
        std::fs::write(&input, synth::encode_png(img)).unwrap();
        let req = json!({"id": "1", "op": "fit", "input": input, "output": output, "params": params});
        let r = fit(&serde_json::from_value(req).unwrap(), ctx);
        assert_eq!(output.exists(), r.is_ok());
        r.map(|r| (r, std::fs::read(&output).unwrap()))
    }

    fn encoded(img: &DynamicImage, fmt: Format, q: u8) -> usize {
        let p = EncodeParams { quality: Some(q), jpeg_fast_scans: true, ..Default::default() };
        encode_content(&Content::Still(img.clone()), fmt, &p, &Carry::default(), &Ctx::silent()).unwrap().bytes.len()
    }

    /// An image whose noisy bands are the ones `noisy` picks; the rest is flat.
    fn banded(w: u32, h: u32, noisy: impl Fn(u32) -> bool) -> DynamicImage {
        let mut rng = synth::Rng::new(5);
        image::RgbImage::from_fn(w, h, |_, y| {
            let v = rng.next_u64();
            image::Rgb(if noisy(y / 16) { [v as u8, (v >> 8) as u8, (v >> 16) as u8] } else { [120, 130, 140] })
        })
        .into()
    }

    /// The bands of a 1024 x 1152 image that `Sample` looks at.
    fn sampled(band: u32) -> bool {
        band % 2 == (band / 2) % 2
    }

    /// Whatever the sample says, the result fits and two steps more would not.
    #[test]
    fn finds_the_highest_quality_that_fits_even_when_the_sample_misleads() {
        let (w, h) = (1024, 1152);
        let photo = DynamicImage::ImageRgb8(synth::photo(w, h, 3));
        let images = [
            ("photo", photo.clone()),
            ("grey photo", DynamicImage::ImageLuma8(photo.to_luma8())),
            ("screenshot", DynamicImage::ImageRgb8(synth::screenshot(w, h, 3))),
            ("alpha art", DynamicImage::ImageRgba8(synth::alpha_art(w, h, 3))),
            ("noise", banded(w, h, |_| true)),
            ("noise the sample misses", banded(w, h, |b| !sampled(b))),
            ("noise only in the sample", banded(w, h, sampled)),
            ("one noisy corner", banded(w, h, |b| b < 5)),
        ];
        images.par_iter().for_each(|(name, img)| {
            for fmt in [Format::Jpeg, Format::Webp] {
                for q in [11u8, 45, 80] {
                    let goal = encoded(img, fmt, q);
                    let p = json!({"target_bytes": goal, "format": fmt, "allow_resize": false});
                    let (r, out) = run(img, p, &Ctx::silent()).unwrap();
                    let found = r.quality.unwrap();
                    assert_eq!(r.fitted, Some(true), "{name} {fmt:?} q{q}");
                    assert!(out.len() <= goal, "{name} {fmt:?} q{q}: {} > {goal}", out.len());
                    assert_eq!(r.scale, Some(1.0));
                    // within a step: strips and one pass differ by a few bytes at the same quality
                    assert!(
                        found + 1 >= q && (found >= 94 || encoded(img, fmt, found + 2) > goal),
                        "{name} {fmt:?}: q{found} for the size of q{q}"
                    );
                    assert_eq!(image::load_from_memory(&out).unwrap().width(), w);
                }
            }
        });
    }

    #[test]
    fn the_ends_of_the_quality_range_and_impossible_targets() {
        let img = DynamicImage::ImageRgb8(synth::photo(1025, 1153, 4));
        let fit = |p| run(&img, p, &Ctx::silent()).unwrap().0;
        let r = fit(json!({"target_bytes": 50_000_000, "format": "jpeg"}));
        assert_eq!((r.quality, r.fitted), (Some(95), Some(true)));
        let r = fit(json!({"target_bytes": 50_000_000, "format": "jpeg", "min_quality": 60, "max_quality": 60}));
        assert_eq!((r.quality, r.fitted), (Some(60), Some(true)));
        let r = fit(json!({"target_bytes": 100, "format": "jpeg", "allow_resize": false}));
        assert_eq!((r.quality, r.scale, r.fitted), (Some(10), Some(1.0), Some(false)));
        let r = fit(json!({"target_bytes": 100, "format": "jpeg", "min_scale": 0.5}));
        assert_eq!((r.quality, r.fitted), (Some(10), Some(false)));
        let goal = encoded(&img, Format::Jpeg, 10) as u64 * 9 / 10;
        let r = fit(json!({"target_bytes": goal, "format": "jpeg"}));
        assert_eq!(r.fitted, Some(true));
        assert!(r.scale.unwrap() < 1.0 && r.bytes_after <= goal, "{r:?}");
    }

    #[test]
    fn carried_metadata_counts_towards_the_target() {
        let d = tempfile::tempdir().unwrap();
        let photo = synth::encode_jpeg(&synth::photo(1024, 1152, 6), 95);
        // 60 kB of comment-like EXIF, more than the picture may take
        let exif = [b"\xFF\xE1\xEA\x60Exif\0\0MM\0*\0\0\0\x08\0\0\0\0\0\0".to_vec(), vec![7; 59_978]].concat();
        let input = d.path().join("in.jpg");
        std::fs::write(&input, [&photo[..2], &exif, &photo[2..]].concat()).unwrap();
        let output = d.path().join("out.jpg");
        let req = json!({"id": "1", "op": "fit", "input": input, "output": output,
            "params": {"target_bytes": 110_000, "strip": false}});
        let r = fit(&serde_json::from_value(req).unwrap(), &Ctx::silent()).unwrap();
        assert_eq!((r.fitted, r.scale), (Some(true), Some(1.0)));
        assert!((100_000..=110_000).contains(&r.bytes_after), "{}", r.bytes_after);
    }

    /// How many encodes run together depends on the memory left, the bytes written do not.
    #[test]
    fn one_encode_at_a_time_gives_the_same_file() {
        let img = DynamicImage::ImageRgb8(synth::photo(1024, 1152, 8));
        for fmt in ["jpeg", "webp"] {
            let p = json!({"target_bytes": 70_000, "format": fmt});
            let together = run(&img, p.clone(), &Ctx::silent()).unwrap().1;
            RESERVED.fetch_add(SECOND_ENCODE_BYTES, Ordering::AcqRel);
            assert!(SecondEncode::reserve(&Content::Still(img.clone()), Format::Jpeg).is_none());
            let in_turn = run(&img, p, &Ctx::silent()).unwrap().1;
            RESERVED.fetch_sub(SECOND_ENCODE_BYTES, Ordering::AcqRel);
            assert!(together == in_turn, "{fmt}");
        }
    }

    #[test]
    fn a_cancelled_search_writes_nothing() {
        let img = DynamicImage::ImageRgb8(synth::photo(1024, 1152, 3));
        for fmt in ["jpeg", "webp"] {
            let flag = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
            let stop = flag.clone();
            let ctx =
                Ctx::new(flag, std::sync::Arc::new(move |_, stage| stop.store(stage == "search", Ordering::Relaxed)));
            let r = run(&img, json!({"target_bytes": 60_000, "format": fmt}), &ctx);
            assert_eq!(r.unwrap_err().code, crate::error::ErrorCode::Cancelled);
        }
    }
}
