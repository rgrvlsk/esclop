// SPDX-License-Identifier: MPL-2.0
//! JPEG through mozjpeg, for the images of a PDF: decode to samples, encode at a libjpeg-scale
//! quality, recode losslessly (`jpeg_read_coefficients`/`jpeg_write_coefficients`), estimate the
//! quality a file was saved at, and read the header segments.
//!
//! `mozjpeg-sys` is used directly: the safe `mozjpeg` wrapper exposes neither lossless
//! transcoding nor sequential mode with trellis quantisation. libjpeg reports fatal errors
//! through `error_exit`, which here unwinds (mozjpeg-sys builds the C code with unwinding
//! support); every entry point catches that and turns it into a `Failure`.

// ponytail: This standalone crate and esclop-engine/src/codec/jpeg.rs each wrap mozjpeg.
// Check both when changing callbacks or unwinding until a shared crate covers those APIs.
use crate::error::{Failure, Result};
use mozjpeg_sys::*;
use std::os::raw::{c_int, c_uint, c_ulong};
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

#[derive(Debug, Clone)]
pub struct EncodeOptions<'a> {
    pub quality: u8,
    pub progressive: bool,
    /// Progressive with the standard scan script instead of mozjpeg's scan search: within a few
    /// percent of the final size at a fraction of the memory (used by `fit`'s probes).
    pub fast_scans: bool,
    /// Trellis quantisation: smaller files, most of the encoding time.
    pub trellis: bool,
    /// No chroma subsampling (4:4:4): colour edges between saturated areas stay sharp.
    pub chroma_full: bool,
    /// APPn/COM markers written after the JFIF header: (marker code, payload).
    pub markers: &'a [(u8, Vec<u8>)],
    /// Stop once the JPEG reaches this many bytes, and give `None`: the output then never takes
    /// more memory than this.
    pub limit: usize,
}

#[derive(Debug, Clone)]
pub struct TranscodeOptions<'a> {
    pub progressive: bool,
    /// APPn/COM markers to write instead of the source's (the caller filters them).
    pub markers: &'a [(u8, Vec<u8>)],
}

pub trait JpegCodec: Send + Sync {
    /// Encodes 8-bit RGB or gray pixels; `None` when the JPEG would not be under the limit.
    fn encode(
        &self,
        pixels: &[u8],
        width: u32,
        height: u32,
        layout: Layout,
        opts: &EncodeOptions,
    ) -> Result<Option<Vec<u8>>>;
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
    ) -> Result<Option<Vec<u8>>> {
        let comps = layout.components();
        if width == 0 || height == 0 || pixels.len() < (width as usize) * (height as usize) * comps {
            return Err(Failure::internal("jpeg encode: pixel buffer does not match the size"));
        }
        if width > 65500 || height > 65500 {
            return Err(Failure::unsupported("JPEG is limited to 65500 pixels per side"));
        }
        let encode = || guarded(|| unsafe { encode_unchecked(pixels, width, height, layout, opts) });
        match catch_unwind(AssertUnwindSafe(encode)) {
            Ok(jpg) => jpg.map(|j| Some(j).filter(|j| j.len() < opts.limit)),
            Err(p) if p.is::<AtLimit>() => Ok(None),
            Err(p) => std::panic::resume_unwind(p),
        }
    }
}

impl JpegCodec for Mozjpeg {
    /// `opts.quality` is on the libjpeg scale.
    fn encode(
        &self,
        pixels: &[u8],
        width: u32,
        height: u32,
        layout: Layout,
        opts: &EncodeOptions,
    ) -> Result<Option<Vec<u8>>> {
        let native = EncodeOptions { quality: Self::native_quality(opts.quality), ..opts.clone() };
        self.encode_native(pixels, width, height, layout, &native)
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
        Err(payload) if payload.is::<AtLimit>() => std::panic::resume_unwind(payload),
        Err(payload) => {
            let msg = payload
                .downcast_ref::<String>()
                .cloned()
                .or_else(|| payload.downcast_ref::<&str>().map(|s| s.to_string()))
                .unwrap_or_else(|| "libjpeg error".into());
            Err(Failure::decode(msg))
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

fn error_mgr() -> Box<jpeg_error_mgr> {
    unsafe {
        let mut err: Box<jpeg_error_mgr> = Box::new(std::mem::zeroed());
        jpeg_std_error(&mut err);
        err.error_exit = Some(error_exit);
        err.emit_message = Some(emit_message);
        err
    }
}

/// What `at_limit` unwinds with.
struct AtLimit;

/// Called when the output buffer is full: with a limit, the end.
extern "C-unwind" fn at_limit(_: &mut jpeg_compress_struct) -> boolean {
    std::panic::resume_unwind(Box::new(AtLimit));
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

    /// Writes into one buffer of `limit` bytes instead of one that doubles, and ends at `at_limit`
    /// when that is full. A limit past the largest JPEG is none.
    unsafe fn limit(&mut self, limit: usize) {
        if limit == 0 || limit > u32::MAX as usize {
            return;
        }
        unsafe {
            let buffer = libc::malloc(limit).cast::<u8>();
            if buffer.is_null() {
                return;
            }
            libc::free(self.out.0.cast());
            *self.out = (buffer, limit as c_ulong);
            jpeg_mem_dest(&mut self.cinfo, &mut self.out.0, &mut self.out.1);
            (*self.cinfo.dest).empty_output_buffer = Some(at_limit);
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

unsafe fn encode_unchecked(
    pixels: &[u8],
    width: u32,
    height: u32,
    layout: Layout,
    opts: &EncodeOptions,
) -> Result<Vec<u8>> {
    unsafe {
        let mut c = Compressor::new();
        c.limit(opts.limit);
        let comps = layout.components();
        c.cinfo.image_width = width;
        c.cinfo.image_height = height;
        c.cinfo.input_components = comps as c_int;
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
        if !opts.trellis {
            jpeg_c_set_bool_param(&mut c.cinfo, J_BOOLEAN_PARAM::JBOOLEAN_TRELLIS_QUANT, 0);
            jpeg_c_set_bool_param(&mut c.cinfo, J_BOOLEAN_PARAM::JBOOLEAN_TRELLIS_QUANT_DC, 0);
            c.cinfo.optimize_coding = opts.progressive as boolean;
        }
        jpeg_start_compress(&mut c.cinfo, 1);
        c.write_markers(opts.markers);
        let stride = width as usize * comps;
        while c.cinfo.next_scanline < c.cinfo.image_height {
            let row = pixels[c.cinfo.next_scanline as usize * stride..].as_ptr();
            let rows = [row];
            jpeg_write_scanlines(&mut c.cinfo, rows.as_ptr(), 1);
        }
        jpeg_finish_compress(&mut c.cinfo);
        Ok(c.bytes())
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
            return Err(Failure::unsupported("JPEG image too large"));
        }
        let layout = match d.dinfo.num_components {
            1 => Layout::Gray,
            3 => Layout::Rgb,
            4 => Layout::Cmyk,
            n => return Err(Failure::unsupported(format!("JPEG with {n} components"))),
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
            return Err(Failure::decode("JPEG: could not read coefficients"));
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

#[derive(Debug, Clone)]
pub struct Segment<'a> {
    pub marker: u8,
    pub data: &'a [u8],
}

fn read_u16(b: &[u8], off: usize, le: bool) -> Option<u16> {
    let s: [u8; 2] = b.get(off..off + 2)?.try_into().ok()?;
    Some(if le { u16::from_le_bytes(s) } else { u16::from_be_bytes(s) })
}

const SOS: u8 = 0xDA;

const ZIGZAG: [usize; 64] = [
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21,
    28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54,
    47, 55, 62, 63,
];

/// How many scans a JPEG has, told by its markers: a comment or a profile can hold a scan's bytes.
pub fn scans(b: &[u8]) -> usize {
    let (mut pos, mut count) = (2, 0);
    while let Some(next) = b.get(pos..).and_then(|rest| rest.iter().position(|b| *b == 0xFF)) {
        pos += next;
        match b.get(pos + 1) {
            None | Some(0xD9) => break,
            // Fill, a stuffed zero in coded data, and the markers without a length.
            Some(0xFF) => pos += 1,
            Some(0x00 | 0x01 | 0xD0..=0xD8) => pos += 2,
            Some(&marker) => {
                count += usize::from(marker == SOS);
                pos += 2 + read_u16(b, pos + 2, false).map_or(0, usize::from);
            }
        }
    }
    count
}

/// A JPEG's header segments, up to its first scan.
#[derive(Debug)]
pub struct JpegParts<'a> {
    pub segments: Vec<Segment<'a>>,
}

impl<'a> JpegParts<'a> {
    pub fn parse(b: &'a [u8]) -> Result<Self> {
        if !b.starts_with(&[0xFF, 0xD8]) {
            return Err(Failure::unsupported("not a JPEG"));
        }
        let mut pos = 2;
        let mut segments = Vec::new();
        loop {
            // markers may be preceded by any number of 0xFF fill bytes
            while b.get(pos) == Some(&0xFF) && b.get(pos + 1) == Some(&0xFF) {
                pos += 1;
            }
            if b.get(pos) != Some(&0xFF) {
                return Err(Failure::decode("corrupt JPEG: expected a marker"));
            }
            let marker = *b.get(pos + 1).ok_or_else(|| Failure::decode("truncated JPEG"))?;
            if marker == SOS {
                return Ok(Self { segments });
            }
            if matches!(marker, 0x01 | 0xD0..=0xD7) {
                pos += 2;
                continue;
            }
            if marker == 0xD9 {
                return Err(Failure::decode("JPEG has no image data"));
            }
            let len = read_u16(b, pos + 2, false).ok_or_else(|| Failure::decode("truncated JPEG"))? as usize;
            if len < 2 || pos + 2 + len > b.len() {
                return Err(Failure::decode("truncated JPEG segment"));
            }
            segments.push(Segment { marker, data: &b[pos + 4..pos + 2 + len] });
            pos += 2 + len;
        }
    }

    /// The start-of-frame segment.
    pub fn sof(&self) -> Option<&Segment<'a>> {
        self.segments.iter().find(|s| matches!(s.marker, 0xC0..=0xCF) && !matches!(s.marker, 0xC4 | 0xC8 | 0xCC))
    }

    pub fn progressive(&self) -> bool {
        self.sof().is_some_and(|s| matches!(s.marker, 0xC2 | 0xC6 | 0xCA | 0xCE))
    }

    /// Width and height from the start-of-frame segment.
    pub fn dimensions(&self) -> Option<(u32, u32)> {
        let d = self.sof()?.data;
        let h = u16::from_be_bytes([*d.get(1)?, *d.get(2)?]);
        let w = u16::from_be_bytes([*d.get(3)?, *d.get(4)?]);
        Some((u32::from(w), u32::from(h)))
    }

    /// The number of components in the start-of-frame segment.
    pub fn components(&self) -> Option<usize> {
        self.sof()?.data.get(5).map(|n| usize::from(*n))
    }

    /// Bytes the image's DCT coefficients take: two for each sample of each component, at the
    /// component's own sampling, in whole MCUs.
    pub fn coefficient_bytes(&self) -> Option<usize> {
        let (w, h) = self.dimensions()?;
        let factors: Vec<(usize, usize)> = self
            .sof()?
            .data
            .get(6..)?
            .as_chunks::<3>()
            .0
            .iter()
            .map(|c| (usize::from(c[1] >> 4).max(1), usize::from(c[1] & 15).max(1)))
            .collect();
        let (hm, vm) = (factors.iter().map(|f| f.0).max()?, factors.iter().map(|f| f.1).max()?);
        let (mw, mh) = ((w as usize).div_ceil(8 * hm), (h as usize).div_ceil(8 * vm));
        Some(factors.iter().map(|(fh, fv)| mw * fh * mh * fv * 128).sum())
    }

    /// Luminance quantisation table (table 0) in natural order.
    pub fn luma_qtable(&self) -> Option<[u16; 64]> {
        for s in self.segments.iter().filter(|s| s.marker == 0xDB) {
            let mut d = s.data;
            while let Some(&pq_tq) = d.first() {
                let sixteen = pq_tq >> 4 != 0;
                let n = if sixteen { 128 } else { 64 };
                let body = d.get(1..1 + n)?;
                if pq_tq & 0x0F == 0 {
                    let mut t = [0u16; 64];
                    for (i, &z) in ZIGZAG.iter().enumerate() {
                        t[z] =
                            if sixteen { u16::from_be_bytes([body[2 * i], body[2 * i + 1]]) } else { body[i] as u16 };
                    }
                    return Some(t);
                }
                d = &d[1 + n..];
            }
        }
        None
    }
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
                        trellis: true,
                        chroma_full: false,
                        markers: &[],
                        limit: usize::MAX,
                    },
                )
                .unwrap()
                .unwrap();
            let parts = JpegParts::parse(&out).unwrap();
            assert!(parts.progressive());
            let est = codec().estimate_quality(&parts.luma_qtable().unwrap());
            // never above (no re-encode loop), never far below (no needless lossless-only)
            assert!(est <= q && est + 3 >= q, "estimate {est} for q{q}");
        }
    }

    #[test]
    fn coefficients_follow_the_sampling() {
        let encode = |layout, px: &[u8], chroma_full| {
            let opts = EncodeOptions {
                quality: 80,
                progressive: false,
                fast_scans: true,
                trellis: true,
                chroma_full,
                markers: &[],
                limit: usize::MAX,
            };
            codec().encode(px, 100, 50, layout, &opts).unwrap().unwrap()
        };
        let bytes = |jpg: &[u8]| JpegParts::parse(jpg).unwrap().coefficient_bytes();
        let px = gradient(100, 50);
        // 4:2:0: 7 x 4 MCUs of six blocks; 4:4:4 and gray: 13 x 7 of three and of one.
        assert_eq!(bytes(&encode(Layout::Rgb, &px, false)), Some(7 * 4 * 6 * 128));
        assert_eq!(bytes(&encode(Layout::Rgb, &px, true)), Some(13 * 7 * 3 * 128));
        assert_eq!(bytes(&encode(Layout::Gray, &px[..5000], false)), Some(13 * 7 * 128));
    }

    #[test]
    fn a_limit_only_decides_whether_there_is_a_jpeg() {
        let px = gradient(300, 200);
        for progressive in [false, true] {
            let encode = |limit| {
                let opts = EncodeOptions {
                    quality: 90,
                    progressive,
                    fast_scans: true,
                    trellis: true,
                    chroma_full: true,
                    markers: &[],
                    limit,
                };
                codec().encode(&px, 300, 200, Layout::Rgb, &opts).unwrap()
            };
            let free = encode(usize::MAX).unwrap();
            for over in [1, 2, 3, 100, 5000] {
                assert_eq!(encode(free.len() + over).as_ref(), Some(&free));
            }
            for limit in [0, 1, 20, 700, free.len() - 2, free.len() - 1, free.len()] {
                assert_eq!(encode(limit), None, "{limit} of {}", free.len());
            }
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
            let parts = JpegParts::parse(&out).unwrap();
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
                &EncodeOptions {
                    quality: 90,
                    progressive: false,
                    fast_scans: false,
                    trellis: true,
                    chroma_full: false,
                    markers: &[],
                    limit: usize::MAX,
                },
            )
            .unwrap()
            .unwrap();
        let t = codec().transcode(&base, &TranscodeOptions { progressive: true, markers: &[] }).unwrap();
        let a = image::load_from_memory(&base).unwrap().to_rgb8();
        let b = image::load_from_memory(&t).unwrap().to_rgb8();
        assert_eq!(a.as_raw(), b.as_raw());
        let err = codec().transcode(b"\xFF\xD8\xFF\xE0garbage", &TranscodeOptions { progressive: true, markers: &[] });
        assert!(err.is_err());
    }
}
