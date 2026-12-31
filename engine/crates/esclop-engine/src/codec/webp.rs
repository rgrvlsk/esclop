// SPDX-License-Identifier: GPL-3.0-or-later
//! WebP through libwebp (the `webp` crate), still and animated, with ICC/EXIF carried in a
//! correctly flagged VP8X container.

use crate::error::{EngineError, Result};
use crate::meta::{self, WebpChunks};
use crate::pixels::Animation;
use image::DynamicImage;

#[derive(Debug, Clone, Copy)]
pub struct WebpOptions {
    pub quality: u8,
    pub lossless: bool,
    pub method: u8,
}

/// Above this many pixels sharp YUV is skipped: its temporaries alone take ~230 MB on a
/// 24-megapixel image (cwebp -sharp_yuv peaks at 359 MB there), and its benefit, crisp colour
/// edges in UI screenshots, is for images well below this size.
const SHARP_YUV_MAX_PIXELS: u64 = 16_000_000;

fn config(o: &WebpOptions, pixels: u64) -> Result<webp::WebPConfig> {
    let mut c = webp::WebPConfig::new().map_err(|_| EngineError::internal("libwebp config"))?;
    c.quality = o.quality as f32;
    c.lossless = o.lossless as i32;
    c.method = o.method.min(6) as i32;
    // cwebp -sharp_yuv, as the reference does: sharper colour edges for screenshots
    c.use_sharp_yuv = (!o.lossless && pixels <= SHARP_YUV_MAX_PIXELS) as i32;
    c.thread_level = 1;
    if o.lossless {
        c.exact = 0;
    }
    Ok(c)
}

/// Encodes a still image. `icc`/`exif` (TIFF payload)/`xmp` are embedded when given.
pub fn encode_still(
    img: &DynamicImage,
    o: &WebpOptions,
    icc: Option<&[u8]>,
    exif: Option<&[u8]>,
    xmp: Option<&[u8]>,
) -> Result<Vec<u8>> {
    let (w, h) = (img.width(), img.height());
    if w > 16383 || h > 16383 {
        return Err(EngineError::unsupported("WebP is limited to 16383 pixels per side"));
    }
    let cfg = config(o, w as u64 * h as u64)?;
    let mem = match img {
        DynamicImage::ImageRgba8(rgba) => webp::Encoder::from_rgba(rgba.as_raw(), w, h).encode_advanced(&cfg),
        DynamicImage::ImageRgb8(rgb) => webp::Encoder::from_rgb(rgb.as_raw(), w, h).encode_advanced(&cfg),
        other => {
            let rgb = other.to_rgb8();
            webp::Encoder::from_rgb(rgb.as_raw(), w, h).encode_advanced(&cfg)
        }
    }
    .map_err(|e| EngineError::encode(format!("libwebp: {e:?}")))?;
    with_metadata(&mem, icc, exif, xmp)
}

pub fn encode_animation(
    a: &Animation,
    o: &WebpOptions,
    icc: Option<&[u8]>,
    exif: Option<&[u8]>,
    xmp: Option<&[u8]>,
) -> Result<Vec<u8>> {
    if a.width > 16383 || a.height > 16383 {
        return Err(EngineError::unsupported("WebP is limited to 16383 pixels per side"));
    }
    let cfg = config(o, a.width as u64 * a.height as u64)?;
    let mut enc = webp::AnimEncoder::new(a.width, a.height, &cfg);
    enc.set_loop_count(a.repeat as i32);
    let mut t = 0i32;
    for f in &a.frames {
        enc.add_frame(webp::AnimFrame::from_rgba(f.image.as_raw(), a.width, a.height, t));
        t += f.delay_ms.max(10) as i32;
    }
    let mem = enc.try_encode().map_err(|e| EngineError::encode(format!("libwebp animation: {e:?}")))?;
    let mut bytes = mem.to_vec();
    set_length(&mut bytes, t);
    with_metadata(&bytes, icc, exif, xmp)
}

/// Gives the last frame the time the others leave of `total` (ms). libwebp is only told when each
/// frame starts, and shows the last one for the average length. It may have joined equal frames.
fn set_length(webp: &mut [u8], total: i32) {
    let (mut at, mut last, mut before) = (12, None, 0i32);
    while let Some(head) = webp.get(at..at + 8) {
        let len = u32::from_le_bytes([head[4], head[5], head[6], head[7]]) as usize;
        // Three bytes each: x, y, width, height, then the duration.
        if &head[..4] == b"ANMF"
            && let Some(d) = webp.get(at + 20..at + 23)
        {
            let duration = i32::from_le_bytes([d[0], d[1], d[2], 0]);
            before = before.saturating_add(last.replace((at + 20, duration)).map_or(0, |(_, d)| d));
        }
        at += 8 + len.next_multiple_of(2);
    }
    if let Some((at, _)) = last {
        webp[at..at + 3].copy_from_slice(&total.saturating_sub(before).clamp(0, 0xFF_FFFF).to_le_bytes()[..3]);
    }
}

fn with_metadata(webp: &[u8], icc: Option<&[u8]>, exif: Option<&[u8]>, xmp: Option<&[u8]>) -> Result<Vec<u8>> {
    if icc.is_none() && exif.is_none() && xmp.is_none() {
        return Ok(webp.to_vec());
    }
    let chunks = WebpChunks::parse(webp)?;
    meta::webp_build(&chunks.chunks, icc, exif, xmp)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pixels::Frame;

    /// The durations in the file of an animation whose frames have `shades` and `delays`.
    fn durations(shades: &[u8], delays: &[u32]) -> Vec<u32> {
        let frames = shades.iter().zip(delays).map(|(shade, delay_ms)| Frame {
            image: image::RgbaImage::from_fn(32, 32, |x, _| image::Rgba([*shade, x as u8, 0, 255])),
            delay_ms: *delay_ms,
        });
        let a = Animation { width: 32, height: 32, frames: frames.collect(), repeat: 0 };
        let bytes = encode_animation(&a, &WebpOptions { quality: 80, lossless: true, method: 0 }, None, None, None);
        let bytes = bytes.unwrap();
        let chunks = WebpChunks::parse(&bytes).unwrap().chunks;
        let frames = chunks.iter().filter(|(name, _)| name == b"ANMF");
        frames.map(|(_, d)| u32::from_le_bytes([d[12], d[13], d[14], 0])).collect()
    }

    #[test]
    fn the_last_frame_keeps_its_length() {
        assert_eq!(durations(&[10, 90, 200], &[50, 250, 950]), [50, 250, 950]);
        assert_eq!(durations(&[10, 90], &[2000, 20]), [2000, 20]);
        assert_eq!(durations(&[10, 90, 90], &[50, 250, 950]), [50, 1200], "libwebp joins equal frames");
        assert_eq!(durations(&[10], &[950]).len(), 0, "a still");
    }
}
