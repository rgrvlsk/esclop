// SPDX-License-Identifier: GPL-3.0-or-later
//! JPEG encoding behind a trait, so the codec can change (mozjpeg today; jpegli is the candidate).
//!
//! The mozjpeg implementation talks to `mozjpeg-sys` directly: the safe `mozjpeg` wrapper exposes
//! neither lossless transcoding (`jpeg_read_coefficients`/`jpeg_write_coefficients`) nor
//! sequential mode with trellis quantisation. libjpeg reports fatal errors through `error_exit`,
//! which here unwinds (mozjpeg-sys builds the C code with unwinding support); every entry point
//! catches that and turns it into an engine error.

// ponytail: Check the standalone esclop-pdf/src/jpeg.rs wrapper too when changing mozjpeg
// callbacks or unwinding until both crates can use the same implementation.
use crate::error::{EngineError, Result};
use mozjpeg_sys::*;
use rayon::prelude::*;
use std::os::raw::{c_int, c_long, c_uint, c_ulong};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;
use std::sync::OnceLock;

/// Pixel layout handed to the encoder.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Layout {
    Rgb,
    Gray,
    /// Four components, CMYK as stored (no inversion), encoded as YCCK: PDF CMYK images.
    Cmyk,
}

impl Layout {
    pub fn components(self) -> usize {
        match self {
            Layout::Rgb => 3,
            Layout::Gray => 1,
            Layout::Cmyk => 4,
        }
    }
}

/// Samples decoded from a JPEG as a PDF reader sees them: YCbCr becomes RGB, YCCK becomes CMYK,
/// and CMYK values are left as stored (a PDF's `/Decode` array, not the decoder, inverts them).
pub struct RawSamples {
    pub pixels: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub layout: Layout,
}

/// Decodes a baseline or progressive JPEG to 8-bit samples. Refuses images over `max_pixels`.
pub fn decode_samples(jpeg: &[u8], max_pixels: u64) -> Result<RawSamples> {
    guarded(|| unsafe { decode_unchecked(jpeg, max_pixels) })
}

/// Whether libjpeg decodes every row of `jpeg` from data that is there: no warning but the one
/// for data that ends without an end-of-image marker (JWRN_JPEG_EOF). A scan cut short also
/// warns that its data ran out (JWRN_HIT_MARKER), and its missing rows come out grey.
/// ponytail: a progressive file cut exactly between two scans decodes whole at a lower quality
/// and passes; compare its scans with the frame's components if such a file is ever seen.
pub fn decodes_every_row(jpeg: &[u8]) -> bool {
    guarded(|| unsafe { damage_warnings(jpeg) }).is_ok_and(|warnings| warnings == 0)
}

#[derive(Debug, Clone)]
pub struct EncodeOptions<'a> {
    pub quality: u8,
    pub progressive: bool,
    /// Progressive with the standard scan script instead of mozjpeg's scan search: within a few
    /// percent of the final size at a fraction of the memory (used by `fit`'s probes).
    pub fast_scans: bool,
    /// No chroma subsampling (4:4:4): colour edges between saturated areas stay sharp.
    pub chroma_full: bool,
    /// APPn/COM markers written after the JFIF header: (marker code, payload).
    pub markers: &'a [(u8, Vec<u8>)],
}

#[derive(Debug, Clone)]
pub struct TranscodeOptions<'a> {
    pub progressive: bool,
    /// APPn/COM markers to write instead of the source's (the caller filters them).
    pub markers: &'a [(u8, Vec<u8>)],
}

pub trait JpegCodec: Send + Sync {
    fn name(&self) -> &'static str;
    /// Encodes 8-bit RGB or gray pixels.
    fn encode(&self, pixels: &[u8], width: u32, height: u32, layout: Layout, opts: &EncodeOptions) -> Result<Vec<u8>>;
    /// Like `encode` with `fast_scans`, on every core: the image is quantised in strips and written
    /// as one ordinary scan sequence. The bytes depend on the image alone, not on the machine.
    /// `check` runs before each strip, and its error stops the encode.
    fn encode_strips(
        &self,
        pixels: &[u8],
        width: u32,
        height: u32,
        layout: Layout,
        opts: &EncodeOptions,
        check: &(dyn Fn() -> Result<()> + Sync),
    ) -> Result<Vec<u8>>;
    /// Recompresses without touching the DCT coefficients.
    fn transcode(&self, jpeg: &[u8], opts: &TranscodeOptions) -> Result<Vec<u8>>;
    /// Estimates the quality a file was saved at, on this codec's 0..=100 scale.
    fn estimate_quality(&self, luma_table: &[u16; 64]) -> u8;
}

/// The codec the engine uses.
pub fn codec() -> &'static dyn JpegCodec {
    static C: Mozjpeg = Mozjpeg;
    &C
}

pub struct Mozjpeg;

/// libjpeg (jpegoptim) quality -> mozjpeg quality giving the same SSIMULACRA2, the median over
/// the calibration corpus (bench/calibrate_jpeg.py). mozjpeg's trellis quantisation removes
/// fine texture at a given nominal quality, so it needs a higher number to look the same.
/// Between rows the mapping is linear; it is monotonic, so the inverse is well defined.
/// Calibrated on photo-like content (the 95 row is extrapolated: the corpus had no source above
/// q92 to re-encode at 95). Screenshots need less than this; JPEG is for photos.
const LIBJPEG_TO_MOZJPEG: &[(u8, u8)] = &[
    (1, 1),
    (18, 18),
    (25, 25),
    (35, 39),
    (42, 49),
    (50, 58),
    (58, 68),
    (65, 71),
    (70, 74),
    (75, 80),
    (80, 83),
    (85, 90),
    (90, 95),
    (100, 100),
];

impl Mozjpeg {
    /// The mozjpeg quality used for a libjpeg-scale quality.
    pub fn native_quality(q: u8) -> u8 {
        let q = q.clamp(1, 100);
        let t = LIBJPEG_TO_MOZJPEG;
        let i = t.iter().position(|r| r.0 >= q).unwrap_or(t.len() - 1);
        if t[i].0 == q || i == 0 {
            return t[i].1;
        }
        let ((a, na), (b, nb)) = (t[i - 1], t[i]);
        let f = (q - a) as f64 / (b - a) as f64;
        (na as f64 + f * (nb as f64 - na as f64)).round().clamp(1.0, 100.0) as u8
    }

    /// The lowest libjpeg-scale quality that maps to at least `native`: never above the quality
    /// a file was written at, so a re-optimised file is never re-encoded at the same ceiling.
    pub fn libjpeg_equivalent(native: u8) -> u8 {
        (1..=100).find(|&q| Self::native_quality(q) >= native).unwrap_or(100)
    }

    /// Encodes at a mozjpeg-scale quality (calibration and tests).
    pub fn encode_native(
        &self,
        pixels: &[u8],
        width: u32,
        height: u32,
        layout: Layout,
        opts: &EncodeOptions,
    ) -> Result<Vec<u8>> {
        check_buffer(pixels, width, height, layout)?;
        guarded(|| unsafe { encode_unchecked(pixels, width, height, layout, opts) })
    }
}

fn check_buffer(pixels: &[u8], width: u32, height: u32, layout: Layout) -> Result<()> {
    if width == 0 || height == 0 || pixels.len() < (width as usize) * (height as usize) * layout.components() {
        return Err(EngineError::internal("jpeg encode: pixel buffer does not match the size"));
    }
    if width > 65500 || height > 65500 {
        return Err(EngineError::unsupported("JPEG is limited to 65500 pixels per side"));
    }
    Ok(())
}

impl JpegCodec for Mozjpeg {
    fn name(&self) -> &'static str {
        "mozjpeg"
    }

    /// `opts.quality` is on the libjpeg scale.
    fn encode(&self, pixels: &[u8], width: u32, height: u32, layout: Layout, opts: &EncodeOptions) -> Result<Vec<u8>> {
        let native = EncodeOptions { quality: Self::native_quality(opts.quality), ..opts.clone() };
        self.encode_native(pixels, width, height, layout, &native)
    }

    fn encode_strips(
        &self,
        pixels: &[u8],
        width: u32,
        height: u32,
        layout: Layout,
        opts: &EncodeOptions,
        check: &(dyn Fn() -> Result<()> + Sync),
    ) -> Result<Vec<u8>> {
        check_buffer(pixels, width, height, layout)?;
        let native = EncodeOptions { quality: Self::native_quality(opts.quality), fast_scans: true, ..opts.clone() };
        if height <= strip_rows(width) {
            check()?;
            return self.encode_native(pixels, width, height, layout, &native);
        }
        guarded(|| unsafe { encode_strips_unchecked(pixels, width, height, layout, &native, check) })
    }

    fn transcode(&self, jpeg: &[u8], opts: &TranscodeOptions) -> Result<Vec<u8>> {
        guarded(|| unsafe { transcode_unchecked(jpeg, opts) })
    }

    /// On the libjpeg scale: a file with IJG tables (cameras, most apps, jpegoptim) estimates as
    /// its libjpeg quality; one with mozjpeg's tables (what this engine writes) is translated
    /// back through the calibration.
    fn estimate_quality(&self, luma: &[u16; 64]) -> u8 {
        let [ijg, moz] = reference_tables();
        let best = |family: &Vec<[u16; 64]>| {
            let mut best = (u64::MAX, 100u8);
            for (i, t) in family.iter().enumerate() {
                let err: u64 = t.iter().zip(luma).map(|(a, b)| (*a as i64 - *b as i64).unsigned_abs()).sum();
                let q = i as u8 + 1;
                // ties go to the higher quality, so a re-optimised file is never judged worse
                if err < best.0 || (err == best.0 && q > best.1) {
                    best = (err, q);
                }
            }
            best
        };
        let (ei, qi) = best(ijg);
        let (em, qm) = best(moz);
        if em < ei { Self::libjpeg_equivalent(qm) } else { qi }
    }
}

/// Runs libjpeg code, turning its unwinding fatal errors into `EngineError`s.
fn guarded<T>(f: impl FnOnce() -> Result<T>) -> Result<T> {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(r) => r,
        Err(payload) => {
            let msg = payload
                .downcast_ref::<String>()
                .cloned()
                .or_else(|| payload.downcast_ref::<&str>().map(|s| s.to_string()))
                .unwrap_or_else(|| "libjpeg error".into());
            Err(EngineError::decode(msg))
        }
    }
}

extern "C-unwind" fn error_exit(cinfo: &mut jpeg_common_struct) {
    let msg = unsafe {
        let mut buf = [0u8; 80];
        let err = &*cinfo.err;
        match err.format_message {
            Some(fmt) => {
                let f: unsafe extern "C-unwind" fn(&mut jpeg_common_struct, &mut [u8; 80]) = std::mem::transmute(fmt);
                f(cinfo, &mut buf);
                let end = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
                String::from_utf8_lossy(&buf[..end]).into_owned()
            }
            None => format!("libjpeg error {}", err.msg_code),
        }
    };
    std::panic::resume_unwind(Box::new(format!("JPEG: {msg}")));
}

extern "C-unwind" fn emit_message(_cinfo: &mut jpeg_common_struct, _level: c_int) {}

/// Counts the warnings (level -1) other than a missing end-of-image marker in `num_warnings`.
extern "C-unwind" fn count_damage(cinfo: &mut jpeg_common_struct, level: c_int) {
    let err = unsafe { &mut *cinfo.err };
    if level < 0 && err.msg_code != JWRN_JPEG_EOF {
        err.num_warnings += 1;
    }
}

fn error_mgr() -> Box<jpeg_error_mgr> {
    unsafe {
        let mut err: Box<jpeg_error_mgr> = Box::new(std::mem::zeroed());
        jpeg_std_error(&mut err);
        err.error_exit = Some(error_exit);
        err.emit_message = Some(emit_message);
        err
    }
}

/// Owns a compress struct and its malloc'd memory destination; cleans up on drop, which also
/// runs while unwinding out of a libjpeg error.
struct Compressor {
    cinfo: Box<jpeg_compress_struct>,
    _err: Box<jpeg_error_mgr>,
    out: Box<(*mut u8, c_ulong)>,
}

impl Compressor {
    unsafe fn new() -> Self {
        unsafe {
            let mut err = error_mgr();
            let mut cinfo: Box<jpeg_compress_struct> = Box::new(std::mem::zeroed());
            cinfo.common.err = &mut *err;
            jpeg_create_compress(&mut *cinfo);
            let mut out = Box::new((ptr::null_mut::<u8>(), 0 as c_ulong));
            jpeg_mem_dest(&mut cinfo, &mut out.0, &mut out.1);
            Self { cinfo, _err: err, out }
        }
    }

    fn bytes(&self) -> Vec<u8> {
        if self.out.0.is_null() {
            return Vec::new();
        }
        unsafe { std::slice::from_raw_parts(self.out.0, self.out.1 as usize).to_vec() }
    }

    unsafe fn set_scans(&mut self, progressive: bool, search: bool) {
        unsafe {
            if progressive {
                // the scan script mozjpeg generates depends on this flag: set it first
                jpeg_c_set_bool_param(&mut self.cinfo, J_BOOLEAN_PARAM::JBOOLEAN_OPTIMIZE_SCANS, search as boolean);
                jpeg_simple_progression(&mut self.cinfo);
            } else {
                self.cinfo.num_scans = 0;
                self.cinfo.scan_info = ptr::null();
                jpeg_c_set_bool_param(&mut self.cinfo, J_BOOLEAN_PARAM::JBOOLEAN_OPTIMIZE_SCANS, 0);
            }
            self.cinfo.optimize_coding = 1;
        }
    }

    unsafe fn write_markers(&mut self, markers: &[(u8, Vec<u8>)]) {
        for (m, d) in markers {
            if d.len() <= 65533 {
                unsafe { jpeg_write_marker(&mut self.cinfo, *m as c_int, d.as_ptr(), d.len() as c_uint) };
            }
        }
    }
}

impl Drop for Compressor {
    fn drop(&mut self) {
        unsafe {
            jpeg_destroy_compress(&mut self.cinfo);
            if !self.out.0.is_null() {
                libc::free(self.out.0.cast());
            }
        }
    }
}

struct Decompressor {
    dinfo: Box<jpeg_decompress_struct>,
    _err: Box<jpeg_error_mgr>,
}

impl Drop for Decompressor {
    fn drop(&mut self) {
        unsafe { jpeg_destroy_decompress(&mut self.dinfo) };
    }
}

/// A compressor set up for `layout` and `opts`, not started.
unsafe fn configured(width: u32, height: u32, layout: Layout, opts: &EncodeOptions) -> Compressor {
    unsafe {
        let mut c = Compressor::new();
        c.cinfo.image_width = width;
        c.cinfo.image_height = height;
        c.cinfo.input_components = layout.components() as c_int;
        c.cinfo.in_color_space = match layout {
            Layout::Rgb => J_COLOR_SPACE::JCS_RGB,
            Layout::Gray => J_COLOR_SPACE::JCS_GRAYSCALE,
            Layout::Cmyk => J_COLOR_SPACE::JCS_CMYK,
        };
        jpeg_set_defaults(&mut c.cinfo);
        if layout == Layout::Cmyk {
            // YCCK (Adobe transform 2): CMY become luma and chroma, so the chroma can be
            // subsampled like a colour photo's; K stays at full resolution. Decoding gives back
            // the stored CMYK values, which is what a PDF reader then applies `/Decode` to.
            jpeg_set_colorspace(&mut c.cinfo, J_COLOR_SPACE::JCS_YCCK);
        }
        jpeg_set_quality(&mut c.cinfo, opts.quality.clamp(1, 100) as c_int, 1);
        if opts.chroma_full && layout != Layout::Gray {
            for i in 0..c.cinfo.num_components as usize {
                let ci = &mut *c.cinfo.comp_info.add(i);
                ci.h_samp_factor = 1;
                ci.v_samp_factor = 1;
            }
        }
        c.set_scans(opts.progressive, !opts.fast_scans);
        c
    }
}

unsafe fn encode_unchecked(
    pixels: &[u8],
    width: u32,
    height: u32,
    layout: Layout,
    opts: &EncodeOptions,
) -> Result<Vec<u8>> {
    unsafe {
        let mut c = configured(width, height, layout, opts);
        jpeg_start_compress(&mut c.cinfo, 1);
        c.write_markers(opts.markers);
        let stride = width as usize * layout.components();
        while c.cinfo.next_scanline < c.cinfo.image_height {
            let row = pixels[c.cinfo.next_scanline as usize * stride..].as_ptr();
            let rows = [row];
            jpeg_write_scanlines(&mut c.cinfo, rows.as_ptr(), 1);
        }
        jpeg_finish_compress(&mut c.cinfo);
        Ok(c.bytes())
    }
}

/// Rows per strip of `encode_strips`: about a quarter of a megapixel, in whole MCU rows (at most
/// 16 pixels high). It depends on the width alone, so every machine writes the same bytes.
fn strip_rows(width: u32) -> u32 {
    (STRIP_PIXELS / width.max(1)).div_ceil(16).max(1) * 16
}

const STRIP_PIXELS: u32 = 1 << 18;

/// A component's coefficient rows inside libjpeg's whole-image array.
struct Plane {
    rows: JBLOCKARRAY,
    height: usize,
    /// Blocks per row, padded to whole MCUs.
    width: usize,
    /// Block rows per MCU row.
    v: usize,
}

// SAFETY: strips write disjoint rows, and the compressor that owns them is not used meanwhile.
unsafe impl Sync for Plane {}

unsafe fn encode_strips_unchecked(
    pixels: &[u8],
    width: u32,
    height: u32,
    layout: Layout,
    opts: &EncodeOptions,
    check: &(dyn Fn() -> Result<()> + Sync),
) -> Result<Vec<u8>> {
    unsafe {
        let mut c = configured(width, height, layout, opts);
        // the strips already chose the coefficients
        jpeg_c_set_bool_param(&mut c.cinfo, J_BOOLEAN_PARAM::JBOOLEAN_TRELLIS_QUANT, 0);
        let comps = std::slice::from_raw_parts(c.cinfo.comp_info, c.cinfo.num_components as usize);
        let factors: Vec<(u32, u32)> = comps.iter().map(|i| (i.h_samp_factor as u32, i.v_samp_factor as u32)).collect();
        let max_h = factors.iter().map(|f| f.0).max().unwrap_or(1);
        let max_v = factors.iter().map(|f| f.1).max().unwrap_or(1);
        let sizes: Vec<(u32, u32)> = factors
            .iter()
            .map(|&(h, v)| {
                (
                    (width * h).div_ceil(max_h * 8).next_multiple_of(h),
                    (height * v).div_ceil(max_v * 8).next_multiple_of(v),
                )
            })
            .collect();
        let mem = c.cinfo.common.mem;
        let request = (*mem).request_virt_barray.expect("set by libjpeg");
        let access = (*mem).access_virt_barray.expect("set by libjpeg");
        const IMAGE_POOL: c_int = 1;
        // maxaccess is the whole height, so all rows can be held at once and filled in parallel
        let mut arrays: Vec<*mut jvirt_barray_control> =
            sizes.iter().map(|&(w, h)| request(&mut c.cinfo.common, IMAGE_POOL, 1, w, h, h)).collect();
        jpeg_write_coefficients(&mut c.cinfo, arrays.as_mut_ptr());
        c.write_markers(opts.markers);
        let planes: Vec<Plane> = arrays
            .iter()
            .zip(&sizes)
            .zip(&factors)
            .map(|((&a, &(w, h)), &(_, v))| Plane {
                rows: access(&mut c.cinfo.common, a, 0, h, 1),
                height: h as usize,
                width: w as usize,
                v: v as usize,
            })
            .collect();

        let stride = width as usize * layout.components();
        let rows = strip_rows(width) as usize;
        let baseline = EncodeOptions { progressive: false, markers: &[], ..opts.clone() };
        pixels[..stride * height as usize].par_chunks(stride * rows).enumerate().try_for_each(|(i, strip)| {
            check()?;
            guarded(|| {
                let jpeg = encode_unchecked(strip, width, (strip.len() / stride) as u32, layout, &baseline)?;
                read_strip(&jpeg, &planes, i * rows / (max_v as usize * 8))
            })
        })?;
        jpeg_finish_compress(&mut c.cinfo);
        Ok(c.bytes())
    }
}

/// Copies the coefficients of `jpeg`, a strip that starts at MCU row `first`, into `planes`.
unsafe fn read_strip(jpeg: &[u8], planes: &[Plane], first: usize) -> Result<()> {
    unsafe {
        let mut err = error_mgr();
        let mut dinfo: Box<jpeg_decompress_struct> = Box::new(std::mem::zeroed());
        dinfo.common.err = &mut *err;
        jpeg_create_decompress(&mut *dinfo);
        let mut d = Decompressor { dinfo, _err: err };
        jpeg_mem_src(&mut d.dinfo, jpeg.as_ptr(), jpeg.len() as c_ulong);
        jpeg_read_header(&mut d.dinfo, 1);
        let arrays = jpeg_read_coefficients(&mut d.dinfo);
        if arrays.is_null() || d.dinfo.num_components as usize != planes.len() {
            return Err(EngineError::internal("JPEG strip: could not read coefficients"));
        }
        let access = (*d.dinfo.common.mem).access_virt_barray.expect("set by libjpeg");
        for (i, p) in planes.iter().enumerate() {
            let info = &*d.dinfo.comp_info.add(i);
            let width = info.width_in_blocks.next_multiple_of(info.h_samp_factor as u32) as usize;
            let height = info.height_in_blocks.next_multiple_of(info.v_samp_factor as u32) as usize;
            if width != p.width || first * p.v + height > p.height {
                return Err(EngineError::internal("JPEG strip: does not line up with the image"));
            }
            for y in (0..height).step_by(p.v) {
                let from = access(&mut d.dinfo.common, *arrays.add(i), y as u32, p.v as u32, 0);
                for k in 0..p.v {
                    ptr::copy_nonoverlapping(*from.add(k), *p.rows.add(first * p.v + y + k), width);
                }
            }
        }
        jpeg_finish_decompress(&mut d.dinfo);
        Ok(())
    }
}

unsafe fn decode_unchecked(jpeg: &[u8], max_pixels: u64) -> Result<RawSamples> {
    unsafe {
        let mut err = error_mgr();
        let mut dinfo: Box<jpeg_decompress_struct> = Box::new(std::mem::zeroed());
        dinfo.common.err = &mut *err;
        jpeg_create_decompress(&mut *dinfo);
        let mut d = Decompressor { dinfo, _err: err };
        jpeg_mem_src(&mut d.dinfo, jpeg.as_ptr(), jpeg.len() as c_ulong);
        jpeg_read_header(&mut d.dinfo, 1);
        let (w, h) = (d.dinfo.image_width, d.dinfo.image_height);
        if w as u64 * h as u64 > max_pixels {
            return Err(EngineError::unsupported("JPEG image too large"));
        }
        let layout = match d.dinfo.num_components {
            1 => Layout::Gray,
            3 => Layout::Rgb,
            4 => Layout::Cmyk,
            n => return Err(EngineError::unsupported(format!("JPEG with {n} components"))),
        };
        d.dinfo.out_color_space = match layout {
            Layout::Gray => J_COLOR_SPACE::JCS_GRAYSCALE,
            Layout::Rgb => J_COLOR_SPACE::JCS_RGB,
            Layout::Cmyk => J_COLOR_SPACE::JCS_CMYK,
        };
        jpeg_start_decompress(&mut d.dinfo);
        let stride = w as usize * layout.components();
        let mut pixels = vec![0u8; stride * h as usize];
        while d.dinfo.output_scanline < d.dinfo.output_height {
            let row = pixels[d.dinfo.output_scanline as usize * stride..].as_mut_ptr();
            let mut rows = [row];
            jpeg_read_scanlines(&mut d.dinfo, rows.as_mut_ptr(), 1);
        }
        jpeg_finish_decompress(&mut d.dinfo);
        Ok(RawSamples { pixels, width: w, height: h, layout })
    }
}

/// Decodes `jpeg` a row at a time into one row's memory and returns `count_damage`'s count.
unsafe fn damage_warnings(jpeg: &[u8]) -> Result<c_long> {
    unsafe {
        let mut err = error_mgr();
        err.emit_message = Some(count_damage);
        let mut dinfo: Box<jpeg_decompress_struct> = Box::new(std::mem::zeroed());
        dinfo.common.err = &mut *err;
        jpeg_create_decompress(&mut *dinfo);
        let mut d = Decompressor { dinfo, _err: err };
        jpeg_mem_src(&mut d.dinfo, jpeg.as_ptr(), jpeg.len() as c_ulong);
        jpeg_read_header(&mut d.dinfo, 1);
        if d.dinfo.image_width as u64 * d.dinfo.image_height as u64 > crate::pixels::MAX_PIXELS {
            return Err(EngineError::unsupported("JPEG image too large"));
        }
        jpeg_start_decompress(&mut d.dinfo);
        let mut row = vec![0u8; d.dinfo.output_width as usize * d.dinfo.output_components as usize];
        while d.dinfo.output_scanline < d.dinfo.output_height {
            let mut rows = [row.as_mut_ptr()];
            jpeg_read_scanlines(&mut d.dinfo, rows.as_mut_ptr(), 1);
        }
        jpeg_finish_decompress(&mut d.dinfo);
        Ok(d._err.num_warnings)
    }
}

unsafe fn transcode_unchecked(jpeg: &[u8], opts: &TranscodeOptions) -> Result<Vec<u8>> {
    unsafe {
        let mut err = error_mgr();
        let mut dinfo: Box<jpeg_decompress_struct> = Box::new(std::mem::zeroed());
        dinfo.common.err = &mut *err;
        jpeg_create_decompress(&mut *dinfo);
        let mut d = Decompressor { dinfo, _err: err };
        jpeg_mem_src(&mut d.dinfo, jpeg.as_ptr(), jpeg.len() as c_ulong);
        jpeg_read_header(&mut d.dinfo, 1);
        let coefs = jpeg_read_coefficients(&mut d.dinfo);
        if coefs.is_null() {
            return Err(EngineError::decode("JPEG: could not read coefficients"));
        }
        let mut c = Compressor::new();
        jpeg_copy_critical_parameters(&d.dinfo, &mut c.cinfo);
        c.set_scans(opts.progressive, true);
        jpeg_write_coefficients(&mut c.cinfo, coefs);
        c.write_markers(opts.markers);
        jpeg_finish_compress(&mut c.cinfo);
        jpeg_finish_decompress(&mut d.dinfo);
        Ok(c.bytes())
    }
}

/// Luminance tables mozjpeg produces at qualities 1..=100, for the IJG (Annex K) base table and
/// for mozjpeg's default base table, read from the library rather than copied.
fn reference_tables() -> &'static [Vec<[u16; 64]>; 2] {
    static T: OnceLock<[Vec<[u16; 64]>; 2]> = OnceLock::new();
    T.get_or_init(|| {
        let family = |base: c_int| -> Vec<[u16; 64]> {
            guarded(|| unsafe {
                let mut c = Compressor::new();
                c.cinfo.in_color_space = J_COLOR_SPACE::JCS_RGB;
                c.cinfo.input_components = 3;
                jpeg_set_defaults(&mut c.cinfo);
                let mut v = Vec::with_capacity(100);
                for q in 1..=100 {
                    if base >= 0 {
                        jpeg_c_set_int_param(&mut c.cinfo, J_INT_PARAM::JINT_BASE_QUANT_TBL_IDX, base);
                    }
                    jpeg_set_quality(&mut c.cinfo, q, 1);
                    let t = &*c.cinfo.quant_tbl_ptrs[0];
                    v.push(t.quantval);
                }
                Ok(v)
            })
            .unwrap_or_default()
        };
        [family(0), family(-1)]
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn gradient(w: u32, h: u32) -> Vec<u8> {
        (0..w * h).flat_map(|i| [(i % w * 255 / w) as u8, (i / w * 255 / h) as u8, 128]).collect()
    }

    #[test]
    fn encode_and_estimate_round_trip() {
        let px = gradient(64, 48);
        for q in [18u8, 40, 58, 85, 95] {
            let out = codec()
                .encode(
                    &px,
                    64,
                    48,
                    Layout::Rgb,
                    &EncodeOptions {
                        quality: q,
                        progressive: true,
                        fast_scans: false,
                        chroma_full: false,
                        markers: &[],
                    },
                )
                .unwrap();
            let parts = crate::meta::JpegParts::parse(&out).unwrap();
            assert!(parts.progressive());
            let est = codec().estimate_quality(&parts.luma_qtable().unwrap());
            // never above (no re-encode loop), never far below (no needless lossless-only)
            assert!(est <= q && est + 3 >= q, "estimate {est} for q{q}");
        }
    }

    #[test]
    fn calibration_is_monotonic_and_invertible() {
        for q in 2..=100u8 {
            assert!(Mozjpeg::native_quality(q) >= Mozjpeg::native_quality(q - 1));
        }
        for q in 1..=100u8 {
            assert!(Mozjpeg::libjpeg_equivalent(Mozjpeg::native_quality(q)) <= q);
        }
    }

    #[test]
    fn ijg_tables_estimate_exactly() {
        // what libjpeg, cameras and jpegoptim write
        for q in [50u8, 75, 85, 92] {
            let mut out = Vec::new();
            image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, q)
                .encode(&gradient(32, 32), 32, 32, image::ExtendedColorType::Rgb8)
                .unwrap();
            let parts = crate::meta::JpegParts::parse(&out).unwrap();
            assert_eq!(codec().estimate_quality(&parts.luma_qtable().unwrap()), q);
        }
    }

    #[test]
    fn transcode_is_lossless_and_survives_garbage() {
        let px = gradient(80, 60);
        let base = codec()
            .encode(
                &px,
                80,
                60,
                Layout::Rgb,
                &EncodeOptions { quality: 90, progressive: false, fast_scans: false, chroma_full: false, markers: &[] },
            )
            .unwrap();
        let t = codec().transcode(&base, &TranscodeOptions { progressive: true, markers: &[] }).unwrap();
        let a = image::load_from_memory(&base).unwrap().to_rgb8();
        let b = image::load_from_memory(&t).unwrap().to_rgb8();
        assert_eq!(a.as_raw(), b.as_raw());
        let err = codec().transcode(b"\xFF\xD8\xFF\xE0garbage", &TranscodeOptions { progressive: true, markers: &[] });
        assert!(err.is_err());
    }

    /// A file missing only its end marker decodes whole; one cut inside its scan does not.
    #[test]
    fn every_row_decodes_only_when_only_the_end_marker_is_missing() {
        for progressive in [false, true] {
            let opts = EncodeOptions { quality: 90, progressive, fast_scans: false, chroma_full: false, markers: &[] };
            let whole = codec().encode(&gradient(96, 64), 96, 64, Layout::Rgb, &opts).unwrap();
            assert!(whole.ends_with(&[0xFF, 0xD9]));
            assert!(decodes_every_row(&whole));
            assert!(decodes_every_row(&whole[..whole.len() - 2]), "progressive: {progressive}");
        }
        let opts =
            EncodeOptions { quality: 90, progressive: false, fast_scans: false, chroma_full: false, markers: &[] };
        let baseline = codec().encode(&gradient(96, 64), 96, 64, Layout::Rgb, &opts).unwrap();
        assert!(!decodes_every_row(&baseline[..baseline.len() / 2]));
        let parts = crate::meta::JpegParts::parse(&baseline[..baseline.len() - 2]).unwrap();
        assert!(parts.check_complete(&baseline[..baseline.len() - 2]).is_ok());
        let cut = &baseline[..baseline.len() / 2];
        assert!(crate::meta::JpegParts::parse(cut).unwrap().check_complete(cut).is_err());
    }

    /// Busy pixels with sharp colour edges that cross every strip boundary.
    fn busy(w: u32, h: u32, comps: usize) -> Vec<u8> {
        let wave = |x: u32, y: u32, c: usize| (x * (3 + c as u32) + y * 5 + (x / 40 + y / 24) % 2 * 90) as u8 / 2 + 40;
        (0..h).flat_map(|y| (0..w).flat_map(move |x| (0..comps).map(move |c| wave(x, y, c)))).collect()
    }

    fn strips(px: &[u8], w: u32, h: u32, layout: Layout, opts: &EncodeOptions) -> Vec<u8> {
        codec().encode_strips(px, w, h, layout, opts, &|| Ok(())).unwrap()
    }

    fn mean_error(a: &[u8], b: &[u8]) -> f64 {
        assert_eq!(a.len(), b.len());
        a.iter().zip(b).map(|(a, b)| a.abs_diff(*b) as f64).sum::<f64>() / a.len() as f64
    }

    /// Heights around a strip and an MCU boundary, odd widths, every layout and both chroma
    /// modes: the joined file is as close to the pixels as one encoded in one go, row by row.
    #[test]
    fn strips_join_into_one_ordinary_jpeg() {
        let w = 2047;
        let strip = strip_rows(w);
        assert_eq!(strip % 16, 0);
        for h in [strip + 1, strip + 8, 2 * strip - 1, 2 * strip, 2 * strip + 17] {
            for (layout, chroma_full) in
                [(Layout::Rgb, false), (Layout::Rgb, true), (Layout::Gray, false), (Layout::Cmyk, false)]
            {
                let n = layout.components();
                let px = busy(w, h, n);
                let markers = [(0xE1u8, b"Exif\0\0payload".to_vec())];
                let opts =
                    EncodeOptions { quality: 80, progressive: true, fast_scans: true, chroma_full, markers: &markers };
                let joined = strips(&px, w, h, layout, &opts);
                let whole = codec().encode(&px, w, h, layout, &opts).unwrap();
                assert!(decodes_every_row(&joined), "{w}x{h} {layout:?}");
                assert!(crate::meta::JpegParts::parse(&joined).unwrap().progressive());
                assert!(joined.windows(12).any(|b| b == b"Exif\0\0payloa"), "markers are written");
                assert!(joined.len().abs_diff(whole.len()) * 50 < whole.len(), "{} vs {}", joined.len(), whole.len());
                let (a, b) = (decode_samples(&joined, 1 << 30).unwrap(), decode_samples(&whole, 1 << 30).unwrap());
                assert_eq!((a.width, a.height, a.layout), (w, h, layout));
                let row = w as usize * n;
                for y in 0..h as usize {
                    let r = y * row..(y + 1) * row;
                    let (new, old) =
                        (mean_error(&a.pixels[r.clone()], &px[r.clone()]), mean_error(&b.pixels[r.clone()], &px[r]));
                    assert!(new < old + 1.0, "row {y} of {w}x{h} {layout:?}: error {new:.2}, in one go {old:.2}");
                }
                // a decoder that is not libjpeg reads the same picture
                if layout != Layout::Cmyk {
                    let other = image::load_from_memory(&joined).unwrap();
                    assert!(mean_error(other.as_bytes(), &a.pixels) < 1.0, "{w}x{h} {layout:?}");
                }
            }
        }
    }

    #[test]
    fn strips_write_the_same_bytes_on_any_number_of_cores_and_stop_when_asked() {
        let (w, h) = (1000, 1100);
        let px = busy(w, h, 3);
        let opts = EncodeOptions { quality: 70, progressive: true, fast_scans: true, chroma_full: false, markers: &[] };
        let on = |threads| {
            let pool = rayon::ThreadPoolBuilder::new().num_threads(threads).build().unwrap();
            pool.install(|| strips(&px, w, h, Layout::Rgb, &opts))
        };
        assert_eq!(on(1), on(7));

        let left = std::sync::atomic::AtomicI32::new(2);
        let check = || match left.fetch_sub(1, std::sync::atomic::Ordering::Relaxed) {
            n if n > 0 => Ok(()),
            _ => Err(EngineError::cancelled()),
        };
        let stopped = codec().encode_strips(&px, w, h, Layout::Rgb, &opts, &check);
        assert_eq!(stopped.unwrap_err().code, crate::error::ErrorCode::Cancelled);
    }

    #[test]
    fn an_image_of_one_strip_is_encoded_as_before() {
        let px = busy(300, 200, 3);
        let opts = EncodeOptions { quality: 70, progressive: true, fast_scans: true, chroma_full: false, markers: &[] };
        assert_eq!(
            strips(&px, 300, 200, Layout::Rgb, &opts),
            codec().encode(&px, 300, 200, Layout::Rgb, &opts).unwrap()
        );
    }

    /// `fit` runs the scan search on a finished file instead of encoding the pixels again.
    #[test]
    fn the_scan_search_on_a_finished_file_equals_a_new_encode() {
        for (w, h, layout) in [(301, 203, Layout::Rgb), (640, 480, Layout::Rgb), (333, 250, Layout::Gray)] {
            let px = busy(w, h, layout.components());
            for quality in [10, 50, 90] {
                let markers = [(0xE1u8, b"Exif\0\0payload".to_vec())];
                let mut opts = EncodeOptions {
                    quality,
                    progressive: true,
                    fast_scans: true,
                    chroma_full: false,
                    markers: &markers,
                };
                let fast = codec().encode(&px, w, h, layout, &opts).unwrap();
                opts.fast_scans = false;
                let searched = codec().encode(&px, w, h, layout, &opts).unwrap();
                let t = TranscodeOptions { progressive: true, markers: &markers };
                assert!(codec().transcode(&fast, &t).unwrap() == searched, "{w}x{h} {layout:?} q{quality}");
            }
        }
    }
}
