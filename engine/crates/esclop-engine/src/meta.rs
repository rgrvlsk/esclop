// SPDX-License-Identifier: GPL-3.0-or-later
//! Container-level metadata, byte for byte: JPEG segments, PNG chunks, WebP RIFF chunks, GIF
//! blocks, and the EXIF orientation tag. Nothing here touches pixels, so `metadata.strip` is
//! lossless and the encoders can carry metadata across.

use crate::error::{EngineError, Result};
use crate::protocol::{Keep, PrivateData};

// MARK: EXIF orientation

/// The orientation tag (0x0112) of a TIFF/EXIF block (without the `Exif\0\0` prefix).
pub fn exif_orientation(tiff: &[u8]) -> Option<u8> {
    let (off, _) = orientation_entry(tiff)?;
    let v = read_u16(tiff, off + 8, tiff.get(0..2)? == b"II")?;
    (1..=8).contains(&v).then_some(v as u8)
}

/// Rewrites the orientation tag in place. Returns false when there is none.
pub fn exif_set_orientation(tiff: &mut [u8], value: u8) -> bool {
    let Some((off, le)) = orientation_entry(tiff) else { return false };
    let b = if le { (value as u16).to_le_bytes() } else { (value as u16).to_be_bytes() };
    tiff[off + 8] = b[0];
    tiff[off + 9] = b[1];
    true
}

/// A TIFF block holding only the orientation tag.
pub fn minimal_exif(orientation: u8) -> Vec<u8> {
    let mut v = Vec::with_capacity(26);
    v.extend_from_slice(b"MM\0\x2a\0\0\0\x08"); // big endian, IFD0 at 8
    v.extend_from_slice(&1u16.to_be_bytes()); // one entry
    v.extend_from_slice(&0x0112u16.to_be_bytes()); // Orientation
    v.extend_from_slice(&3u16.to_be_bytes()); // SHORT
    v.extend_from_slice(&1u32.to_be_bytes()); // count
    v.extend_from_slice(&(orientation as u16).to_be_bytes());
    v.extend_from_slice(&[0, 0]);
    v.extend_from_slice(&0u32.to_be_bytes()); // no next IFD
    v
}

/// What stripping keeps of an EXIF block: the orientation (`Some` and not 1), the resolution
/// (XResolution, YResolution, ResolutionUnit: describing the picture, like JFIF density and PNG
/// pHYs) and, with `colour`, the tags an Adobe RGB photo without a profile is read by
/// (ColorSpace, InteroperabilityIndex). A source without XResolution gets one from `density`
/// (dots per inch, X and Y: a PNG's pHYs or a JPEG's JFIF header), so a WebP or AVIF made from a
/// 144 dpi screenshot still reads 144 dpi. In the source's byte order; None when nothing is left.
pub fn kept_exif(
    source: Option<&[u8]>,
    orientation: Option<u8>,
    colour: bool,
    density: Option<(f64, f64)>,
) -> Option<Vec<u8>> {
    let src = source.and_then(|t| match t.get(0..4)? {
        b"II\x2a\0" => Some((t, true)),
        b"MM\0\x2a" => Some((t, false)),
        _ => None,
    });
    let le = src.is_some_and(|(_, le)| le);
    let ifd =
        |off: Option<u32>| src.zip(off).map(|((t, le), o)| ifd_entries(t, o as usize, le, 1024)).unwrap_or_default();
    let pointer = |entries: &[IfdEntry], tag: u16| ifd_pointer(entries, tag, le);
    let pick = |entries: Vec<IfdEntry>, tags: &[u16]| -> Vec<IfdEntry> {
        entries.into_iter().filter(|e| tags.contains(&e.tag)).collect()
    };
    let ifd0 = ifd(src.and_then(|(t, le)| read_u32(t, 4, le)));
    let exif = if colour { ifd(pointer(&ifd0, EXIF_IFD)) } else { Vec::new() };
    let interop = pick(ifd(pointer(&exif, INTEROP_IFD)), &[0x0001]);
    let mut exif = pick(exif, &[0xA001]);
    if !interop.is_empty() {
        exif.push(IfdEntry { tag: INTEROP_IFD, kind: 4, count: 1, value: vec![0; 4] });
    }
    let short = |v: u16| if le { v.to_le_bytes() } else { v.to_be_bytes() }.to_vec();
    let mut first: Vec<IfdEntry> = orientation
        .filter(|o| *o != 1)
        .map(|o| IfdEntry { tag: 0x0112, kind: 3, count: 1, value: short(o as u16) })
        .into_iter()
        .collect();
    first.extend(pick(ifd0, &[0x011A, 0x011B, 0x0128]));
    // 72 dpi is what a reader assumes without one: no EXIF for it.
    if let Some((x, y)) = density.filter(|(x, y)| x.round() != 72.0 || y.round() != 72.0)
        && !first.iter().any(|e| e.tag == 0x011A)
    {
        first.retain(|e| e.tag != 0x011B && e.tag != 0x0128);
        let u32b = |v: u32| if le { v.to_le_bytes() } else { v.to_be_bytes() };
        let rational = |dpi: f64| -> Vec<u8> {
            // pHYs counts dots per metre: 5669 is 143.99 dpi, written as 144.
            let (num, den) =
                if (dpi - dpi.round()).abs() < 0.02 { (dpi.round(), 1) } else { ((dpi * 100.0).round(), 100) };
            [u32b(num as u32), u32b(den)].concat()
        };
        first.push(IfdEntry { tag: 0x011A, kind: 5, count: 1, value: rational(x) });
        first.push(IfdEntry { tag: 0x011B, kind: 5, count: 1, value: rational(y) });
        first.push(IfdEntry { tag: 0x0128, kind: 3, count: 1, value: short(2) }); // inches
    }
    if !exif.is_empty() {
        first.push(IfdEntry { tag: EXIF_IFD, kind: 4, count: 1, value: vec![0; 4] });
    }
    if first.is_empty() {
        return None;
    }
    let mut chain = vec![first];
    if !exif.is_empty() {
        chain.push(exif);
        if !interop.is_empty() {
            chain.push(interop);
        }
    }
    Some(tiff_from_ifds(le, &chain))
}

/// `tiff` without anything that can show the picture as it was before a crop, for a cropped
/// result that keeps its metadata. The block is written anew from the [`harmless`] tags of the
/// main, EXIF, GPS and interoperability directories, so the thumbnail directory and any bytes no
/// tag names are gone. So is the maker note: most makers keep a preview in it, each in a layout of
/// its own.
/// None when the block cannot be read.
pub fn exif_without_previews(tiff: &[u8]) -> Option<Vec<u8>> {
    let le = match tiff.get(0..4)? {
        b"II\x2a\0" => true,
        b"MM\0\x2a" => false,
        _ => return None,
    };
    let ifd = |off: Option<u32>| off.map(|o| ifd_entries(tiff, o as usize, le, usize::MAX)).unwrap_or_default();
    let first = ifd(read_u32(tiff, 4, le));
    let exif = ifd(ifd_pointer(&first, EXIF_IFD, le));
    let gps = ifd(ifd_pointer(&first, GPS_IFD, le));
    let interop = ifd(ifd_pointer(&exif, INTEROP_IFD, le));
    // The directories a list of tags points to, if they have any tags left, in tag order.
    let clean = |mut entries: Vec<IfdEntry>, children: &[(u16, &[IfdEntry])]| {
        entries.retain(harmless);
        let pointers = children.iter().filter(|c| !c.1.is_empty());
        entries.extend(pointers.map(|c| IfdEntry { tag: c.0, kind: 4, count: 1, value: vec![0; 4] }));
        entries.sort_by_key(|e| e.tag);
        entries
    };
    let interop = clean(interop, &[]);
    let gps = clean(gps, &[]);
    let exif = clean(exif, &[(INTEROP_IFD, &interop)]);
    let first = clean(first, &[(EXIF_IFD, &exif), (GPS_IFD, &gps)]);
    if first.is_empty() {
        return None;
    }
    // In the order `tiff_from_ifds` meets their pointers.
    let chain: Vec<_> =
        std::iter::once(first).chain([exif, gps, interop].into_iter().filter(|entries| !entries.is_empty())).collect();
    Some(tiff_from_ifds(le, &chain))
}

/// Whether a cropped picture keeps an entry of its main, EXIF, GPS or interoperability directory:
/// the tags the EXIF standard (and Windows) gives a meaning that cannot be a picture, in a value of
/// the kind and length that meaning needs. No tag of an unknown meaning, no maker note, no other
/// block (XMP, IPTC, Photoshop, a camera profile) and nothing of a TIFF's image data.
fn harmless(e: &IfdEntry) -> bool {
    let known = matches!(
        e.tag,
        // Interoperability and GPS, whose numbers start at 0
        0x0000..=0x001F
        // Description, camera, orientation, resolution, software, date, author, colour
        | 0x010E..=0x0110 | 0x0112 | 0x011A | 0x011B | 0x0128 | 0x0131 | 0x0132 | 0x013B | 0x013C | 0x013E | 0x013F
        | 0x0211 | 0x0213 | 0x0214 | 0x4746 | 0x4749 | 0x8298 | 0x9C9B..=0x9C9F
        // Exposure, dates, lens
        | 0x829A | 0x829D | 0x8822 | 0x8824 | 0x8827 | 0x8830..=0x8835 | 0x9000 | 0x9003 | 0x9004 | 0x9010..=0x9012
        | 0x9101 | 0x9102 | 0x9201..=0x920A | 0x9214 | 0x9286 | 0x9290..=0x9292 | 0x9400..=0x9405
        | 0xA000..=0xA004 | 0xA20B | 0xA20E..=0xA210 | 0xA214 | 0xA215 | 0xA217 | 0xA300 | 0xA301
        | 0xA401..=0xA40A | 0xA40C | 0xA420 | 0xA430..=0xA43C | 0xA460 | 0xA461 | 0xA500
        | 0x1000..=0x1002
    );
    known
        && match (e.tag, e.kind) {
            // The comment and two GPS texts say their character set in 8 bytes; Windows' are UTF-16.
            (0x9286 | 0x001B | 0x001C, 7) => {
                let set = e.value.get(..8).unwrap_or_default();
                [&b"ASCII\0\0\0"[..], b"UNICODE\0", b"JIS\0\0\0\0\0", &[0; 8]].contains(&set)
                    && if set == b"UNICODE\0" { is_utf16_text(&e.value[8..]) } else { is_text(&e.value[8..]) }
            }
            (0x9C9B..=0x9C9F, 1 | 7) => is_utf16_text(&e.value),
            (_, 2) => is_text(&e.value),
            // The longest number is the six fractions of PrimaryChromaticities.
            _ => e.value.len() <= 48,
        }
}

/// Whether bytes said to be a text are one, without control characters no text has (an escape sets
/// the character set of a Japanese one) and without a picture.
fn is_text(b: &[u8]) -> bool {
    !b.iter().any(|b| matches!(b, 1..=8 | 14..=26 | 28..=31)) && !holds_picture(b)
}

/// The same for UTF-16, in the order that has its zeros where a text has them.
fn is_utf16_text(b: &[u8]) -> bool {
    let (pairs, _) = b.as_chunks::<2>();
    let zeros = |at: usize| pairs.iter().filter(|p| p[at] == 0).count();
    let big = zeros(0) > zeros(1);
    let units = pairs.iter().map(|p| if big { u16::from_be_bytes(*p) } else { u16::from_le_bytes(*p) });
    let text: Option<String> = char::decode_utf16(units).map(Result::ok).collect();
    !starts_picture(b) && text.is_some_and(|t| is_text(t.as_bytes()))
}

/// Whether a text has a picture in it, as bytes or written out. The app has the same rule.
fn holds_picture(b: &[u8]) -> bool {
    starts_picture(b) || crate::xmp::holds_picture(b)
}

fn starts_picture(b: &[u8]) -> bool {
    const STARTS: [&[u8]; 8] =
        [b"\xFF\xD8\xFF", b"\x89PNG", b"GIF87a", b"GIF89a", b"WEBPVP8", b"ftyp", b"II\x2a\0", b"MM\0\x2a"];
    STARTS.iter().any(|start| b.windows(start.len()).any(|w| w == *start))
}

const EXIF_IFD: u16 = 0x8769;
const GPS_IFD: u16 = 0x8825;
const INTEROP_IFD: u16 = 0xA005;

#[derive(Debug, Clone)]
struct IfdEntry {
    tag: u16,
    kind: u16,
    count: u32,
    /// The value bytes in the block's byte order, wherever they were stored.
    value: Vec<u8>,
}

/// The entries of the IFD at `off`, without values longer than `max` bytes. Together the values
/// are never longer than the block, however many entries of a hostile one share the same bytes.
fn ifd_entries(tiff: &[u8], off: usize, le: bool, max: usize) -> Vec<IfdEntry> {
    let n = read_u16(tiff, off, le).unwrap_or(0) as usize;
    let mut room = tiff.len();
    (0..n.min(512))
        .filter_map(|i| {
            let e = off + 2 + i * 12;
            let (tag, kind, count) = (read_u16(tiff, e, le)?, read_u16(tiff, e + 2, le)?, read_u32(tiff, e + 4, le)?);
            let unit = match kind {
                1 | 2 | 6 | 7 => 1,
                3 | 8 => 2,
                4 | 9 | 11 => 4,
                5 | 10 | 12 => 8,
                _ => return None,
            };
            let len = unit * count as usize;
            if len == 0 || len > max.min(room) {
                return None;
            }
            let at = if len <= 4 { e + 8 } else { read_u32(tiff, e + 8, le)? as usize };
            let value = tiff.get(at..at + len)?.to_vec();
            room -= len;
            Some(IfdEntry { tag, kind, count, value })
        })
        .collect()
}

/// Where the entry `tag` says its directory is.
fn ifd_pointer(entries: &[IfdEntry], tag: u16, le: bool) -> Option<u32> {
    entries.iter().find(|e| e.tag == tag && e.value.len() == 4).and_then(|e| read_u32(&e.value, 0, le))
}

/// A TIFF block of `chain`'s IFDs in order; the first EXIF, GPS or interoperability pointer entry
/// points to the second of them, the next pointer to the third, and so on.
fn tiff_from_ifds(le: bool, chain: &[Vec<IfdEntry>]) -> Vec<u8> {
    let data_len = |entries: &[IfdEntry]| -> usize {
        entries.iter().filter(|e| e.value.len() > 4).map(|e| e.value.len().next_multiple_of(2)).sum()
    };
    let mut end = 8;
    let mut starts = chain.iter().map(|entries| {
        let start = end;
        end += 2 + entries.len() * 12 + 4 + data_len(entries);
        start as u32
    });
    starts.next();
    let mut starts: std::collections::VecDeque<u32> = starts.collect();
    let u16b = |v: u16| if le { v.to_le_bytes() } else { v.to_be_bytes() };
    let u32b = |v: u32| if le { v.to_le_bytes() } else { v.to_be_bytes() };
    let mut out = if le { b"II\x2a\0".to_vec() } else { b"MM\0\x2a".to_vec() };
    out.extend_from_slice(&u32b(8));
    for entries in chain {
        let data_start = out.len() + 2 + entries.len() * 12 + 4;
        let mut data = Vec::with_capacity(data_len(entries));
        out.extend_from_slice(&u16b(entries.len() as u16));
        for e in entries {
            out.extend_from_slice(&u16b(e.tag));
            out.extend_from_slice(&u16b(e.kind));
            out.extend_from_slice(&u32b(e.count));
            if matches!(e.tag, EXIF_IFD | GPS_IFD | INTEROP_IFD) {
                out.extend_from_slice(&u32b(starts.pop_front().unwrap_or(0)));
            } else if e.value.len() <= 4 {
                let mut v = e.value.clone();
                v.resize(4, 0);
                out.extend_from_slice(&v);
            } else {
                out.extend_from_slice(&u32b((data_start + data.len()) as u32));
                data.extend_from_slice(&e.value);
                data.resize(data.len().next_multiple_of(2), 0);
            }
        }
        out.extend_from_slice(&u32b(0)); // no next IFD
        out.extend_from_slice(&data);
    }
    out
}

fn read_u16(b: &[u8], off: usize, le: bool) -> Option<u16> {
    let s: [u8; 2] = b.get(off..off + 2)?.try_into().ok()?;
    Some(if le { u16::from_le_bytes(s) } else { u16::from_be_bytes(s) })
}

fn read_u32(b: &[u8], off: usize, le: bool) -> Option<u32> {
    let s: [u8; 4] = b.get(off..off + 4)?.try_into().ok()?;
    Some(if le { u32::from_le_bytes(s) } else { u32::from_be_bytes(s) })
}

/// Offset of the orientation entry in IFD0 and the byte order.
fn orientation_entry(tiff: &[u8]) -> Option<(usize, bool)> {
    let le = match tiff.get(0..4)? {
        b"II\x2a\0" => true,
        b"MM\0\x2a" => false,
        _ => return None,
    };
    let ifd = read_u32(tiff, 4, le)? as usize;
    let n = read_u16(tiff, ifd, le)? as usize;
    (0..n.min(512)).map(|i| ifd + 2 + i * 12).find_map(|e| {
        (read_u16(tiff, e, le)? == 0x0112 && read_u16(tiff, e + 2, le)? == 3 && tiff.len() >= e + 12).then_some((e, le))
    })
}

/// Strips the `Exif\0\0` prefix JPEG and WebP writers sometimes include.
pub fn tiff_payload(exif: &[u8]) -> &[u8] {
    exif.strip_prefix(b"Exif\0\0").unwrap_or(exif)
}

// MARK: JPEG

pub const SOS: u8 = 0xDA;
pub const APP0: u8 = 0xE0;
pub const APP1: u8 = 0xE1;
pub const APP2: u8 = 0xE2;
pub const APP13: u8 = 0xED;
pub const APP14: u8 = 0xEE;
pub const COM: u8 = 0xFE;

const EXIF_ID: &[u8] = b"Exif\0\0";
pub const XMP_ID: &[u8] = b"http://ns.adobe.com/xap/1.0/\0";
/// The keyword and empty flags, language and translated keyword of a PNG `iTXt` XMP chunk.
pub const PNG_XMP_PREFIX: &[u8] = b"XML:com.adobe.xmp\0\0\0\0\0";
const XMP_EXT_ID: &[u8] = b"http://ns.adobe.com/xmp/extension/\0";
const ICC_ID: &[u8] = b"ICC_PROFILE\0";
const MPF_ID: &[u8] = b"MPF\0";

/// A marker segment before the first scan; `data` excludes the length bytes.
#[derive(Debug, Clone)]
pub struct Segment<'a> {
    pub marker: u8,
    pub data: &'a [u8],
}

impl Segment<'_> {
    pub fn is_exif(&self) -> bool {
        self.marker == APP1 && self.data.starts_with(EXIF_ID)
    }
    pub fn is_xmp(&self) -> bool {
        self.marker == APP1 && (self.data.starts_with(XMP_ID) || self.data.starts_with(XMP_EXT_ID))
    }
    pub fn is_icc(&self) -> bool {
        self.marker == APP2 && self.data.starts_with(ICC_ID)
    }
    pub fn is_mpf(&self) -> bool {
        self.marker == APP2 && self.data.starts_with(MPF_ID)
    }
    pub fn is_jfif(&self) -> bool {
        self.marker == APP0 && self.data.starts_with(b"JFIF\0")
    }
    pub fn is_adobe(&self) -> bool {
        self.marker == APP14 && self.data.starts_with(b"Adobe")
    }
    /// Metadata a person may want removed (as opposed to decoding parameters).
    pub fn is_metadata(&self) -> bool {
        matches!(self.marker, 0xE0..=0xEF | COM) && !self.is_jfif() && !self.is_adobe()
    }
}

/// A JPEG split into its header segments and the rest (first scan to end of file).
#[derive(Debug)]
pub struct JpegParts<'a> {
    pub segments: Vec<Segment<'a>>,
    /// From the first SOS marker to the end of the file.
    pub scan: &'a [u8],
}

impl<'a> JpegParts<'a> {
    pub fn parse(b: &'a [u8]) -> Result<Self> {
        if !b.starts_with(&[0xFF, 0xD8]) {
            return Err(EngineError::unsupported("not a JPEG"));
        }
        let mut pos = 2;
        let mut segments = Vec::new();
        loop {
            // markers may be preceded by any number of 0xFF fill bytes
            while b.get(pos) == Some(&0xFF) && b.get(pos + 1) == Some(&0xFF) {
                pos += 1;
            }
            if b.get(pos) != Some(&0xFF) {
                return Err(EngineError::decode("corrupt JPEG: expected a marker"));
            }
            let marker = *b.get(pos + 1).ok_or_else(|| EngineError::decode("truncated JPEG"))?;
            if marker == SOS {
                return Ok(Self { segments, scan: &b[pos..] });
            }
            if matches!(marker, 0x01 | 0xD0..=0xD7) {
                pos += 2;
                continue;
            }
            if marker == 0xD9 {
                return Err(EngineError::decode("JPEG has no image data"));
            }
            let len = read_u16(b, pos + 2, false).ok_or_else(|| EngineError::decode("truncated JPEG"))? as usize;
            if len < 2 || pos + 2 + len > b.len() {
                return Err(EngineError::decode("truncated JPEG segment"));
            }
            segments.push(Segment { marker, data: &b[pos + 4..pos + 2 + len] });
            pos += 2 + len;
        }
    }

    /// Fails when the image data stops before its end-of-image marker: a file cut short (a broken
    /// download or copy). Decoders fill the missing rows with grey and say nothing, so the result
    /// would look like a saving. Without the marker, a file whose rows all decode from data that
    /// is there (only the marker is missing, and Preview opens it) passes: `bytes` is the whole file.
    pub fn check_complete(&self, bytes: &[u8]) -> Result<()> {
        if JpegTail::parse(self.scan).is_ok_and(|t| t.complete) || crate::codec::jpeg::decodes_every_row(bytes) {
            Ok(())
        } else {
            Err(EngineError::decode("JPEG is cut short: it has no end-of-image marker"))
        }
    }

    pub fn exif(&self) -> Option<&'a [u8]> {
        self.segments.iter().find(|s| s.is_exif()).map(|s| &s.data[EXIF_ID.len()..])
    }

    pub fn orientation(&self) -> u8 {
        self.exif().and_then(exif_orientation).unwrap_or(1)
    }

    /// The ICC profile, reassembled from its APP2 chunks in sequence order.
    pub fn icc(&self) -> Option<Vec<u8>> {
        let mut parts: Vec<(u8, &[u8])> = self
            .segments
            .iter()
            .filter(|s| s.is_icc() && s.data.len() >= ICC_ID.len() + 2)
            .map(|s| (s.data[ICC_ID.len()], &s.data[ICC_ID.len() + 2..]))
            .collect();
        if parts.is_empty() {
            return None;
        }
        parts.sort_by_key(|p| p.0);
        Some(parts.into_iter().flat_map(|p| p.1.iter().copied()).collect())
    }

    pub fn has_xmp(&self) -> bool {
        self.segments.iter().any(|s| s.is_xmp())
    }

    /// The main XMP packet (not its extensions).
    pub fn xmp(&self) -> Option<&'a [u8]> {
        self.segments.iter().find_map(|s| (s.marker == APP1).then(|| s.data.strip_prefix(XMP_ID)).flatten())
    }

    pub fn has_mpf(&self) -> bool {
        self.segments.iter().any(|s| s.is_mpf())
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

    pub fn components(&self) -> u8 {
        self.sof().and_then(|s| s.data.get(5).copied()).unwrap_or(3)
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

/// Zigzag index → natural index.
const ZIGZAG: [usize; 64] = [
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21,
    28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54,
    47, 55, 62, 63,
];

/// APP markers a re-encoded JPEG should carry from its source.
///
/// JFIF and Adobe segments describe the old encoding and are written fresh by the encoder; MPF
/// indexes secondary images (gain maps) that a re-encode does not keep. With `strip`, only the
/// ICC chunks and what [`kept_exif`] keeps survive (as `keep` allows).
pub fn jpeg_markers_to_carry(
    parts: &JpegParts,
    strip: bool,
    keep: &[Keep],
    orientation_override: Option<u8>,
) -> Vec<(u8, Vec<u8>)> {
    let mut out = Vec::new();
    let keep_icc = keep.contains(&Keep::Icc);
    let keep_orientation = keep.contains(&Keep::Orientation);
    for s in &parts.segments {
        if !matches!(s.marker, 0xE1..=0xEF | COM) || s.is_adobe() || s.is_mpf() {
            continue;
        }
        if strip {
            if s.is_icc() && keep_icc {
                out.push((s.marker, s.data.to_vec()));
            }
            continue;
        }
        if s.is_exif() {
            let mut d = s.data.to_vec();
            if let Some(o) = orientation_override {
                exif_set_orientation(&mut d[EXIF_ID.len()..], o);
            }
            out.push((s.marker, d));
        } else {
            out.push((s.marker, s.data.to_vec()));
        }
    }
    if strip {
        let o = keep_orientation.then(|| orientation_override.unwrap_or_else(|| parts.orientation()));
        if let Some(exif) = kept_exif(parts.exif(), o, keep_icc, None) {
            out.insert(0, (APP1, exif_app1(&exif)));
        }
    }
    out
}

/// The JFIF density (unit, X, Y: the DPI) of a JPEG, as its five bytes.
pub fn jfif_density(parts: &JpegParts) -> Option<[u8; 5]> {
    parts.segments.iter().find(|s| s.is_jfif() && s.data.starts_with(b"JFIF\0"))?.data.get(7..12)?.try_into().ok()
}

/// The JFIF density in dots per inch (X, Y); None for an aspect ratio without a unit.
pub fn jfif_dpi(parts: &JpegParts) -> Option<(f64, f64)> {
    let [unit, x1, x0, y1, y0] = jfif_density(parts)?;
    let per_inch = match unit {
        1 => 1.0,
        2 => 2.54,
        _ => return None,
    };
    let (x, y) = (u16::from_be_bytes([x1, x0]), u16::from_be_bytes([y1, y0]));
    (x > 0 && y > 0).then(|| (f64::from(x) * per_inch, f64::from(y) * per_inch))
}

/// A PNG's pHYs density in dots per inch (X, Y); None without one or without a unit.
pub fn png_dpi(chunks: &[Chunk]) -> Option<(f64, f64)> {
    let d = chunks.iter().find(|c| &c.name == b"pHYs")?.data;
    let (x, y) = (read_u32(d, 0, false)?, read_u32(d, 4, false)?);
    (d.get(8) == Some(&1) && x > 0 && y > 0).then(|| (f64::from(x) * 0.0254, f64::from(y) * 0.0254))
}

/// Sets every `tiff:Orientation` in an XMP packet to `value`, attribute (`tiff:Orientation="6"`)
/// or element (`<tiff:Orientation>6</tiff:Orientation>`), in place. False when one is in a form
/// it cannot read; the caller then drops the packet rather than let a viewer turn upright pixels.
pub fn xmp_set_orientation(xmp: &mut [u8], value: u8) -> bool {
    const NAME: &[u8] = b"tiff:Orientation";
    let mut from = 0;
    while let Some(at) = xmp[from..].windows(NAME.len()).position(|w| w == NAME).map(|p| from + p) {
        let mut i = at + NAME.len();
        let skip = |xmp: &[u8], mut i: usize| {
            while xmp.get(i).is_some_and(u8::is_ascii_whitespace) {
                i += 1;
            }
            i
        };
        i = skip(xmp, i);
        let digit = match xmp.get(i) {
            // closing tag `</tiff:Orientation>`
            _ if at > 0 && xmp[at - 1] == b'/' => None,
            Some(b'=') => {
                i = skip(xmp, i + 1);
                matches!(xmp.get(i), Some(b'"' | b'\'')).then(|| skip(xmp, i + 1))
            }
            Some(b'>') => Some(skip(xmp, i + 1)),
            _ => return false,
        };
        if let Some(d) = digit {
            if !xmp.get(d).is_some_and(|c| (b'1'..=b'8').contains(c)) || xmp.get(d + 1).is_some_and(u8::is_ascii_digit)
            {
                return false;
            }
            xmp[d] = b'0' + value;
        }
        from = at + NAME.len();
    }
    true
}

/// Writes `density` into the JFIF header an encoder put first in `jpeg`.
pub fn set_jfif_density(jpeg: &mut [u8], density: [u8; 5]) {
    // FFD8, FFE0, length, "JFIF\0", version (2 bytes), then unit, X and Y density.
    if jpeg.len() > 18 && jpeg[2..4] == [0xFF, APP0] && &jpeg[6..11] == b"JFIF\0" {
        jpeg[13..18].copy_from_slice(&density);
    }
}

/// An APP1 payload for a TIFF/EXIF block.
pub fn exif_app1(tiff: &[u8]) -> Vec<u8> {
    let mut d = EXIF_ID.to_vec();
    d.extend_from_slice(tiff);
    d
}

/// APP2 payloads for an ICC profile (split in chunks of at most 65519 bytes).
pub fn icc_app2(icc: &[u8]) -> Vec<Vec<u8>> {
    const MAX: usize = 65533 - 14;
    let n = icc.len().div_ceil(MAX).max(1);
    if n > 255 {
        return Vec::new();
    }
    icc.chunks(MAX)
        .enumerate()
        .map(|(i, c)| {
            let mut d = ICC_ID.to_vec();
            d.push(i as u8 + 1);
            d.push(n as u8);
            d.extend_from_slice(c);
            d
        })
        .collect()
}

/// Rebuilds a JPEG with only the segments `keep_segment` accepts, before the first scan and
/// between scans; the coded picture stays byte for byte. What follows the end-of-image marker (MPF
/// secondary images) is dropped with the index, and so is a thumbnail in the JFIF header. Fails for
/// a file it cannot follow to its end, instead of cutting it short.
pub fn jpeg_rebuild(
    parts: &JpegParts,
    extra_app: &[(u8, Vec<u8>)],
    keep_segment: impl Fn(&Segment) -> bool,
) -> Result<Vec<u8>> {
    let tail = JpegTail::parse(parts.scan)?;
    let mut out = Vec::with_capacity(parts.scan.len() + 4096);
    out.extend_from_slice(&[0xFF, 0xD8]);
    let mut wrote_extra = extra_app.is_empty();
    for s in &parts.segments {
        // extras go right after JFIF/Adobe, before everything else
        if !wrote_extra && !s.is_jfif() {
            for (m, d) in extra_app {
                push_segment(&mut out, *m, d);
            }
            wrote_extra = true;
        }
        if keep_segment(s) {
            push_kept(&mut out, s);
        }
    }
    if !wrote_extra {
        for (m, d) in extra_app {
            push_segment(&mut out, *m, d);
        }
    }
    for piece in &tail.pieces {
        match piece {
            Piece::Picture(bytes) => out.extend_from_slice(bytes),
            Piece::Segment(s) if keep_segment(s) => push_kept(&mut out, s),
            Piece::Segment(_) => {}
        }
    }
    Ok(out)
}

/// The bytes of a JFIF and an Adobe header that mean something; a thumbnail or anything else follows.
const JFIF_LENGTH: usize = 14;
const ADOBE_LENGTH: usize = 12;

fn push_kept(out: &mut Vec<u8>, s: &Segment) {
    if s.is_jfif() && s.data.len() > JFIF_LENGTH {
        // Without its thumbnail: 0 by 0.
        push_segment(out, s.marker, &[&s.data[..JFIF_LENGTH - 2], &[0, 0]].concat());
    } else if s.is_adobe() {
        push_segment(out, s.marker, &s.data[..s.data.len().min(ADOBE_LENGTH)]);
    } else {
        push_segment(out, s.marker, s.data);
    }
}

fn push_segment(out: &mut Vec<u8>, marker: u8, data: &[u8]) {
    out.extend_from_slice(&[0xFF, marker]);
    out.extend_from_slice(&((data.len() + 2) as u16).to_be_bytes());
    out.extend_from_slice(data);
}

/// A JPEG from its first scan on: a progressive one has more scans, with tables and any other
/// segment between them.
struct JpegTail<'a> {
    pieces: Vec<Piece<'a>>,
    /// Whether it ends with the end-of-image marker; without it, it ends where the file does.
    complete: bool,
    /// Where the picture ends in the data.
    end: usize,
}

enum Piece<'a> {
    /// Scans and tables, as they are.
    Picture(&'a [u8]),
    /// An APPn or a comment.
    Segment(Segment<'a>),
}

impl<'a> JpegTail<'a> {
    /// `scan` starts at the first SOS marker. A segment is skipped by its length: it can hold any
    /// bytes, those of an end-of-image marker too.
    fn parse(scan: &'a [u8]) -> Result<Self> {
        let corrupt = || EngineError::decode("corrupt JPEG between its scans");
        let (mut pieces, mut from, mut pos) = (Vec::new(), 0, 0);
        let mut coded = false;
        let (complete, end) = loop {
            if coded {
                // In coded data 0xFF is stuffed with a zero, or a marker.
                pos = scan[pos..].iter().position(|b| *b == 0xFF).map_or(scan.len(), |n| pos + n);
            }
            let start = pos;
            while scan.get(pos) == Some(&0xFF) && scan.get(pos + 1) == Some(&0xFF) {
                pos += 1;
            }
            let (Some(0xFF), Some(&marker)) = (scan.get(pos).copied(), scan.get(pos + 1)) else {
                if pos + 1 < scan.len() {
                    return Err(corrupt());
                }
                break (false, scan.len());
            };
            match marker {
                0xD9 => break (true, pos + 2),
                0x00 | 0x01 | 0xD0..=0xD7 if coded => pos += 2,
                0xC0..=0xCF | 0xDA..=0xFE => {
                    let length = read_u16(scan, pos + 2, false).map_or(0, usize::from);
                    let end = pos + 2 + length;
                    let data = scan.get(pos + 4..end).ok_or_else(corrupt)?;
                    if matches!(marker, 0xE0..=0xEF | COM) {
                        pieces.push(Piece::Picture(&scan[from..start]));
                        pieces.push(Piece::Segment(Segment { marker, data }));
                        from = end;
                    }
                    coded = marker == SOS;
                    pos = end;
                }
                _ => return Err(corrupt()),
            }
        };
        pieces.push(Piece::Picture(&scan[from..end]));
        Ok(Self { pieces, complete, end })
    }
}

// MARK: Private data

/// What `b`, a JPEG, PNG or WebP, has that stripping removes and that says more than how to show the
/// picture. The same structures the strip rewrites, so it is also the check of its result. Not
/// counted: colour, density, orientation, a JPEG's gain map with its index and XMP, and Apple's index
/// of a PNG's data. None for other formats; an error for a file it cannot follow.
// ponytail: the pictures an MPF index lists are not looked into, though each can have metadata of its
// own. A strip drops them whole; read them with `JpegParts` if a camera writes a place only there.
pub fn private_data(b: &[u8]) -> Result<Option<PrivateData>> {
    let (private, after): (bool, &[u8]) = if b.starts_with(&[0xFF, 0xD8]) {
        let parts = JpegParts::parse(b)?;
        let tail = JpegTail::parse(parts.scan)?;
        let private = |s: &Segment| {
            if s.is_exif() {
                exif_is_private(&s.data[EXIF_ID.len()..])
            } else if let Some(packet) = s.data.strip_prefix(XMP_ID).filter(|_| s.marker == APP1) {
                crate::xmp::is_private(packet)
            } else if s.is_jfif() {
                // ImageIO marks a file with an index.
                s.data.len() > JFIF_LENGTH && &s.data[JFIF_LENGTH..] != b"AMPF"
            } else if s.is_adobe() {
                s.data.len() > ADOBE_LENGTH
            } else {
                let technical = s.is_icc() || s.is_mpf() || (s.marker == APP2 && s.data.starts_with(ISO_GAIN_MAP_ID));
                s.is_metadata() && !technical
            }
        };
        let between = tail.pieces.iter().any(|p| matches!(p, Piece::Segment(s) if s.is_xmp() || private(s)));
        let after = &parts.scan[tail.end..];
        // Other views of the scene, as a 3D camera takes them: pictures, not a map or a preview.
        let views = parts.segments.iter().any(|s| s.is_mpf() && mpf_has_views(&s.data[MPF_ID.len()..]));
        if views || holds_video(after) || (!parts.has_mpf() && after.windows(3).any(|w| w == b"\xFF\xD8\xFF")) {
            return Ok(Some(PrivateData::Attached));
        }
        (between || parts.segments.iter().any(private), if parts.has_mpf() { &[] } else { after })
    } else if b.starts_with(PNG_SIG) {
        let chunks = png_chunks(b)?;
        let length = PNG_SIG.len() + chunks.iter().map(|c| c.data.len() + 12).sum::<usize>();
        let private = |c: &Chunk| match &c.name {
            b"eXIf" => exif_is_private(c.data),
            b"iDOT" => false,
            _ => c.is_metadata(),
        };
        (chunks.iter().any(private), &b[length..])
    } else if b.starts_with(b"RIFF") && b.get(8..12) == Some(b"WEBP") {
        let end = read_u32(b, 4, true).unwrap_or(0) as usize + 8;
        let mut private = false;
        for (name, data) in &WebpChunks::parse(b)?.chunks {
            private |= match name {
                b"ICCP" => false,
                b"EXIF" => exif_is_private(tiff_payload(data)),
                b"ANMF" => anmf_shown(data)?.len() != data.len(),
                _ => !WEBP_SHOWN.contains(name),
            };
        }
        (private, b.get(end + (end & 1)..).unwrap_or_default())
    } else {
        return Ok(None);
    };
    Ok(Some(if holds_video(after) {
        PrivateData::Attached
    } else if private || after.iter().any(|b| *b != 0) {
        PrivateData::Removable
    } else {
        PrivateData::None
    }))
}

/// Whether data has a video in it, as a Motion Photo has after its picture: told by its first box.
fn holds_video(b: &[u8]) -> bool {
    b.windows(8).any(|w| w.ends_with(b"ftyp") && (16..=1024).contains(&u32::from_be_bytes([w[0], w[1], w[2], w[3]])))
}

/// Whether an MPF index lists a panorama's, a 3D pair's or other angles' pictures.
fn mpf_has_views(tiff: &[u8]) -> bool {
    let le = tiff.starts_with(b"II");
    let entries = read_u32(tiff, 4, le).map(|at| ifd_entries(tiff, at as usize, le, usize::MAX)).unwrap_or_default();
    let list = entries.iter().find(|e| e.tag == 0xB002).map_or(&[][..], |e| &e.value);
    list.as_chunks::<16>()
        .0
        .iter()
        .any(|e| read_u32(e, 0, le).is_some_and(|kind| matches!(kind & 0xFF_FFFF, 0x02_0001..=0x02_0003)))
}

const ISO_GAIN_MAP_ID: &[u8] = b"urn:iso:std:iso:ts:21496";

/// Whether an EXIF block has more than how the pixels are stored and shown: an allowlist, so a tag
/// nobody thought of is private. So are a place, a thumbnail, bytes no tag names and a block that cannot
/// be read.
fn exif_is_private(tiff: &[u8]) -> bool {
    let le = match tiff.get(0..4) {
        Some(b"II\x2a\0") => true,
        Some(b"MM\0\x2a") => false,
        _ => return !tiff.is_empty(),
    };
    let technical = |e: &IfdEntry| {
        e.value.len() <= 48
            && matches!(
                e.tag,
                0x0100..=0x0103 | 0x0106 | 0x0112 | 0x0115 | 0x011A..=0x011C | 0x0128 | 0x013E | 0x013F
                | 0x0211..=0x0214 | EXIF_IFD | GPS_IFD
                | 0x9000 | 0x9101 | 0x9102 | 0xA000..=0xA003 | INTEROP_IFD | 0xA500
            )
            // A standard scene, as ImageIO says of every picture it writes.
            || e.tag == 0xA406 && e.value == [0, 0]
    };
    let count = |at: usize| usize::from(read_u16(tiff, at, le).unwrap_or(0));
    // The bytes some directory or value has.
    let mut used = vec![false; tiff.len()];
    let mut mark = |at: usize, length: usize| {
        let end = at.saturating_add(length).min(tiff.len());
        used[at.min(end)..end].fill(true);
    };
    mark(0, 8);
    // As many as the directory says, or some were too many or could not be read.
    let mut ifd = |at: Option<u32>| {
        let Some(at) = at.map(|at| at as usize) else { return Some(Vec::new()) };
        let entries = ifd_entries(tiff, at, le, usize::MAX);
        mark(at, 2 + count(at) * 12 + 4);
        for (i, e) in entries.iter().enumerate().filter(|(_, e)| e.value.len() > 4) {
            mark(read_u32(tiff, at + 2 + i * 12 + 8, le)? as usize, e.value.len());
        }
        (entries.len() == count(at)).then_some(entries)
    };
    let first_at = read_u32(tiff, 4, le);
    let next = first_at.and_then(|at| read_u32(tiff, at as usize + 2 + count(at as usize) * 12, le));
    let Some(first) = first_at.and_then(|at| ifd(Some(at))) else { return true };
    let Some(exif) = ifd(ifd_pointer(&first, EXIF_IFD, le)) else { return true };
    let Some(gps) = ifd(ifd_pointer(&first, GPS_IFD, le)) else { return true };
    let Some(interop) = ifd(ifd_pointer(&exif, INTEROP_IFD, le)) else { return true };
    next.is_some_and(|n| n != 0)
        || !gps.is_empty()
        || !first.iter().chain(&exif).all(technical)
        || !interop.iter().all(|e| matches!(e.tag, 0x0001 | 0x0002) && e.value.len() <= 8)
        || tiff.iter().zip(&used).any(|(byte, used)| *byte != 0 && !used)
}

// MARK: PNG

pub const PNG_SIG: &[u8] = b"\x89PNG\r\n\x1a\n";

#[derive(Debug, Clone)]
pub struct Chunk<'a> {
    pub name: [u8; 4],
    pub data: &'a [u8],
}

impl Chunk<'_> {
    pub fn is_colour(&self) -> bool {
        matches!(&self.name, b"iCCP" | b"sRGB" | b"gAMA" | b"cHRM" | b"cICP" | b"mDCV" | b"cLLI")
    }
    /// Text, EXIF, timestamps, provenance and private chunks.
    pub fn is_metadata(&self) -> bool {
        let critical = self.name[0].is_ascii_uppercase();
        let structural = matches!(
            &self.name,
            b"tRNS" | b"bKGD" | b"sBIT" | b"hIST" | b"sPLT" | b"pHYs" | b"acTL" | b"fcTL" | b"fdAT"
        );
        !critical && !structural && !self.is_colour()
    }
}

pub fn png_chunks(b: &[u8]) -> Result<Vec<Chunk<'_>>> {
    if !b.starts_with(PNG_SIG) {
        return Err(EngineError::unsupported("not a PNG"));
    }
    let mut pos = PNG_SIG.len();
    let mut out = Vec::new();
    while pos + 8 <= b.len() {
        let len = read_u32(b, pos, false).unwrap_or(0) as usize;
        let name: [u8; 4] = b[pos + 4..pos + 8].try_into().unwrap();
        let end = pos + 8 + len + 4;
        if end > b.len() {
            return Err(EngineError::decode("truncated PNG chunk"));
        }
        out.push(Chunk { name, data: &b[pos + 8..pos + 8 + len] });
        pos = end;
        if &name == b"IEND" {
            break;
        }
    }
    if out.first().map(|c| &c.name) != Some(b"IHDR") {
        return Err(EngineError::decode("PNG without IHDR"));
    }
    Ok(out)
}

pub fn png_write(chunks: &[(&[u8; 4], &[u8])]) -> Vec<u8> {
    let mut out = PNG_SIG.to_vec();
    for (name, data) in chunks {
        push_png_chunk(&mut out, name, data);
    }
    out
}

fn push_png_chunk(out: &mut Vec<u8>, name: &[u8; 4], data: &[u8]) {
    out.extend_from_slice(&(data.len() as u32).to_be_bytes());
    out.extend_from_slice(name);
    out.extend_from_slice(data);
    let mut h = crc32fast::Hasher::new();
    h.update(name);
    h.update(data);
    out.extend_from_slice(&h.finalize().to_be_bytes());
}

/// PNG ancillary chunks a re-encoded PNG should carry: colour, density and (unless `strip`)
/// text and EXIF. Palette-dependent and encoding-dependent chunks are never carried.
pub fn png_chunks_to_carry(
    chunks: &[Chunk],
    strip: bool,
    keep: &[Keep],
    orientation_override: Option<u8>,
) -> Vec<([u8; 4], Vec<u8>)> {
    let keep_icc = !strip || keep.contains(&Keep::Icc);
    let mut out = Vec::new();
    let mut orientation = 1;
    for c in chunks {
        if &c.name == b"eXIf" {
            orientation = exif_orientation(c.data).unwrap_or(1);
        }
        let carry = if c.is_colour() {
            keep_icc
        } else if &c.name == b"pHYs" {
            true
        } else if c.is_metadata() {
            !strip && &c.name != b"iDOT" && &c.name != b"caBX"
        } else {
            false
        };
        if carry {
            let mut d = c.data.to_vec();
            if &c.name == b"eXIf"
                && let Some(o) = orientation_override
            {
                exif_set_orientation(&mut d, o);
            }
            out.push((c.name, d));
        }
    }
    if strip && keep.contains(&Keep::Orientation) {
        let o = orientation_override.unwrap_or(orientation);
        if o != 1 {
            out.push((*b"eXIf", minimal_exif(o)));
        }
    }
    out
}

/// The XMP packet of an uncompressed PNG `iTXt` chunk.
pub fn png_xmp<'a>(chunks: &[Chunk<'a>]) -> Option<&'a [u8]> {
    chunks.iter().find_map(|c| (&c.name == b"iTXt").then(|| c.data.strip_prefix(PNG_XMP_PREFIX)).flatten())
}

/// `metadata.strip` for PNG: drop metadata chunks (and Apple's iDOT, whose IDAT offsets would
/// no longer hold), keep pixels and structure byte for byte.
pub fn png_strip(b: &[u8], keep: &[Keep]) -> Result<Vec<u8>> {
    let chunks = png_chunks(b)?;
    let keep_icc = keep.contains(&Keep::Icc);
    let mut orientation = 1;
    let mut kept: Vec<(&[u8; 4], &[u8])> = Vec::new();
    let extra = keep.contains(&Keep::Orientation).then_some(());
    for c in &chunks {
        if &c.name == b"eXIf" {
            orientation = exif_orientation(c.data).unwrap_or(1);
        }
    }
    let min_exif = (extra.is_some() && orientation != 1).then(|| minimal_exif(orientation));
    for c in &chunks {
        let keep_it = if c.is_colour() { keep_icc } else { !c.is_metadata() };
        if (&c.name == b"IDAT" || &c.name == b"acTL")
            && let Some(e) = &min_exif
            && !kept.iter().any(|k| k.0 == b"eXIf")
        {
            kept.push((b"eXIf", e));
        }
        if keep_it {
            kept.push((&c.name, c.data));
        }
    }
    Ok(png_write(&kept))
}

pub fn png_is_animated(chunks: &[Chunk]) -> bool {
    chunks.iter().take_while(|c| &c.name != b"IDAT").any(|c| &c.name == b"acTL")
}

// MARK: WebP

/// RIFF chunks of a WebP file, in order.
#[derive(Debug, Clone)]
pub struct WebpChunks<'a> {
    pub chunks: Vec<([u8; 4], &'a [u8])>,
}

impl<'a> WebpChunks<'a> {
    pub fn parse(b: &'a [u8]) -> Result<Self> {
        if b.len() < 12 || &b[0..4] != b"RIFF" || &b[8..12] != b"WEBP" {
            return Err(EngineError::unsupported("not a WebP"));
        }
        let end = (read_u32(b, 4, true).unwrap_or(0) as usize + 8).min(b.len());
        let mut pos = 12;
        let mut chunks = Vec::new();
        while pos + 8 <= end {
            let id: [u8; 4] = b[pos..pos + 4].try_into().unwrap();
            let len = read_u32(b, pos + 4, true).unwrap_or(0) as usize;
            let data_end = pos + 8 + len;
            if data_end > end {
                return Err(EngineError::decode("truncated WebP chunk"));
            }
            chunks.push((id, &b[pos + 8..data_end]));
            pos = data_end + (len & 1);
        }
        Ok(Self { chunks })
    }

    pub fn get(&self, id: &[u8; 4]) -> Option<&'a [u8]> {
        self.chunks.iter().find(|c| &c.0 == id).map(|c| c.1)
    }

    pub fn is_animated(&self) -> bool {
        self.chunks.iter().any(|c| &c.0 == b"ANIM")
    }

    pub fn frames(&self) -> u32 {
        let n = self.chunks.iter().filter(|c| &c.0 == b"ANMF").count() as u32;
        n.max(1)
    }

    /// Canvas size.
    pub fn dimensions(&self) -> Option<(u32, u32)> {
        if let Some(x) = self.get(b"VP8X") {
            let w = u32::from_le_bytes([*x.get(4)?, x[5], x[6], 0]) + 1;
            let h = u32::from_le_bytes([*x.get(7)?, x[8], x[9], 0]) + 1;
            return Some((w, h));
        }
        if let Some(l) = self.get(b"VP8L") {
            let bits = u32::from_le_bytes(l.get(1..5)?.try_into().ok()?);
            return Some(((bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1));
        }
        let v = self.get(b"VP8 ")?;
        let w = u16::from_le_bytes([*v.get(6)?, v[7]]) as u32 & 0x3FFF;
        let h = u16::from_le_bytes([*v.get(8)?, v[9]]) as u32 & 0x3FFF;
        Some((w, h))
    }

    pub fn has_alpha(&self) -> bool {
        if let Some(x) = self.get(b"VP8X")
            && x.first().is_some_and(|f| f & 0x10 != 0)
        {
            return true;
        }
        if self.get(b"ALPH").is_some() {
            return true;
        }
        self.get(b"VP8L")
            .and_then(|l| l.get(1..5))
            .is_some_and(|h| (u32::from_le_bytes(h.try_into().unwrap()) >> 28) & 1 == 1)
    }
}

/// Builds a WebP file from image chunks (VP8/VP8L/ALPH or ANIM/ANMF) plus optional ICC, EXIF
/// and XMP, writing a correct VP8X header whenever anything beyond a plain bitstream is present.
pub fn webp_build(
    image: &[([u8; 4], &[u8])],
    icc: Option<&[u8]>,
    exif: Option<&[u8]>,
    xmp: Option<&[u8]>,
) -> Result<Vec<u8>> {
    let src = WebpChunks { chunks: image.to_vec() };
    let (w, h) = src.dimensions().ok_or_else(|| EngineError::encode("WebP without dimensions"))?;
    let animated = src.is_animated();
    let alpha = src.has_alpha() || image.iter().any(|c| &c.0 == b"ANMF" && anmf_has_alpha(c.1));
    let extended = icc.is_some() || exif.is_some() || xmp.is_some() || animated || src.get(b"ALPH").is_some();
    let mut body: Vec<u8> = Vec::new();
    let mut push = |id: &[u8; 4], d: &[u8]| {
        body.extend_from_slice(id);
        body.extend_from_slice(&(d.len() as u32).to_le_bytes());
        body.extend_from_slice(d);
        if d.len() & 1 == 1 {
            body.push(0);
        }
    };
    if extended {
        let mut flags = 0u8;
        if icc.is_some() {
            flags |= 0x20;
        }
        if alpha {
            flags |= 0x10;
        }
        if exif.is_some() {
            flags |= 0x08;
        }
        if xmp.is_some() {
            flags |= 0x04;
        }
        if animated {
            flags |= 0x02;
        }
        let mut x = vec![flags, 0, 0, 0];
        x.extend_from_slice(&(w - 1).to_le_bytes()[..3]);
        x.extend_from_slice(&(h - 1).to_le_bytes()[..3]);
        push(b"VP8X", &x);
        if let Some(icc) = icc {
            push(b"ICCP", icc);
        }
    }
    for (id, d) in image.iter().filter(|c| &c.0 != b"VP8X" && &c.0 != b"ICCP" && &c.0 != b"EXIF" && &c.0 != b"XMP ") {
        push(id, d);
    }
    if extended {
        if let Some(e) = exif {
            push(b"EXIF", e);
        }
        if let Some(x) = xmp {
            push(b"XMP ", x);
        }
    }
    let mut out = Vec::with_capacity(body.len() + 12);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&((body.len() + 4) as u32).to_le_bytes());
    out.extend_from_slice(b"WEBP");
    out.extend_from_slice(&body);
    Ok(out)
}

fn anmf_has_alpha(anmf: &[u8]) -> bool {
    // ANMF: 16 bytes of frame header, then sub-chunks
    let mut pos = 16;
    while pos + 8 <= anmf.len() {
        let id = &anmf[pos..pos + 4];
        let len = read_u32(anmf, pos + 4, true).unwrap_or(0) as usize;
        if id == b"ALPH" {
            return true;
        }
        if id == b"VP8L"
            && let Some(h) = anmf.get(pos + 9..pos + 13)
        {
            return (u32::from_le_bytes(h.try_into().unwrap()) >> 28) & 1 == 1;
        }
        pos += 8 + len + (len & 1);
    }
    false
}

/// `metadata.strip` for WebP.
pub fn webp_strip(b: &[u8], keep: &[Keep]) -> Result<Vec<u8>> {
    let w = WebpChunks::parse(b)?;
    let icc = if keep.contains(&Keep::Icc) { w.get(b"ICCP") } else { None };
    let orientation = w.get(b"EXIF").map(tiff_payload).and_then(exif_orientation).unwrap_or(1);
    let min = (keep.contains(&Keep::Orientation) && orientation != 1).then(|| minimal_exif(orientation));
    // Only what shows the picture: a chunk of an unknown kind can hold anything, in a frame too.
    let mut frames = Vec::new();
    for (_, data) in w.chunks.iter().filter(|c| &c.0 == b"ANMF") {
        frames.push(anmf_shown(data)?);
    }
    let mut frames = frames.iter();
    let image: Vec<_> = w
        .chunks
        .iter()
        .filter(|c| WEBP_SHOWN.contains(&c.0))
        .map(|c| (c.0, if &c.0 == b"ANMF" { frames.next().map_or(c.1, |f| f.as_slice()) } else { c.1 }))
        .collect();
    webp_build(&image, icc, min.as_deref(), None)
}

const WEBP_SHOWN: [[u8; 4]; 6] = [*b"VP8 ", *b"VP8L", *b"VP8X", *b"ALPH", *b"ANIM", *b"ANMF"];

/// A frame of an animation with its header and the chunks that show it.
fn anmf_shown(anmf: &[u8]) -> Result<Vec<u8>> {
    let cut = || EngineError::decode("truncated WebP frame");
    let mut out = anmf.get(..16).ok_or_else(cut)?.to_vec();
    let mut pos = 16;
    while pos < anmf.len() {
        let length = read_u32(anmf, pos + 4, true).ok_or_else(cut)? as usize;
        // The last one may lack its padding.
        let end = pos + 8 + length;
        let chunk = anmf.get(pos..end).ok_or_else(cut)?;
        let end = (end + (length & 1)).min(anmf.len());
        if [b"ALPH", b"VP8 ", b"VP8L"].iter().any(|name| chunk.starts_with(*name)) {
            out.extend_from_slice(&anmf[pos..end]);
        }
        pos = end;
    }
    Ok(out)
}

// MARK: GIF

/// Walks a GIF's blocks. `f` gets each extension (label, whole block bytes) and returns whether to
/// keep it; image descriptors and the header are always kept. Returns the rebuilt file and the
/// frame count.
pub fn gif_filter(b: &[u8], mut keep_ext: impl FnMut(u8, &[u8]) -> bool) -> Result<(Vec<u8>, u32)> {
    if !(b.starts_with(b"GIF87a") || b.starts_with(b"GIF89a")) {
        return Err(EngineError::unsupported("not a GIF"));
    }
    let bad = || EngineError::decode("truncated GIF");
    let mut out = Vec::with_capacity(b.len());
    let flags = *b.get(10).ok_or_else(bad)?;
    let mut pos = 13 + if flags & 0x80 != 0 { 3 << ((flags & 7) + 1) } else { 0 };
    out.extend_from_slice(b.get(..pos).ok_or_else(bad)?);
    let mut frames = 0;
    let skip_sub_blocks = |mut p: usize| -> Result<usize> {
        loop {
            let n = *b.get(p).ok_or_else(bad)? as usize;
            p += 1 + n;
            if n == 0 {
                return Ok(p);
            }
        }
    };
    loop {
        match b.get(pos) {
            Some(0x21) => {
                let label = *b.get(pos + 1).ok_or_else(bad)?;
                let end = skip_sub_blocks(pos + 2)?;
                let block = b.get(pos..end).ok_or_else(bad)?;
                if keep_ext(label, block) {
                    out.extend_from_slice(block);
                }
                pos = end;
            }
            Some(0x2C) => {
                let flags = *b.get(pos + 9).ok_or_else(bad)?;
                let lct = if flags & 0x80 != 0 { 3 << ((flags & 7) + 1) } else { 0 };
                let data = pos + 10 + lct + 1; // + LZW minimum code size
                let end = skip_sub_blocks(data)?;
                out.extend_from_slice(b.get(pos..end).ok_or_else(bad)?);
                frames += 1;
                pos = end;
            }
            Some(0x3B) | None => {
                out.push(0x3B);
                return Ok((out, frames));
            }
            Some(_) => return Err(EngineError::decode("corrupt GIF block")),
        }
    }
}

/// Whether an application extension is the loop-count block every browser reads.
pub fn gif_is_loop_ext(block: &[u8]) -> bool {
    block.len() >= 14 && block[1] == 0xFF && (&block[3..14] == b"NETSCAPE2.0" || &block[3..14] == b"ANIMEXTS1.0")
}

/// `metadata.strip` for GIF: drops comments and application extensions other than looping.
pub fn gif_strip(b: &[u8]) -> Result<Vec<u8>> {
    gif_filter(b, |label, block| match label {
        0xFE => false,
        0xFF => gif_is_loop_ext(block),
        _ => true,
    })
    .map(|r| r.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stripping_keeps_orientation_resolution_and_colour_space_only() {
        let e = |tag, kind, count, value: &[u8]| IfdEntry { tag, kind, count, value: value.to_vec() };
        let rational = [300u32.to_le_bytes(), 1u32.to_le_bytes()].concat();
        let source = tiff_from_ifds(
            true,
            &[
                vec![
                    e(0x010F, 2, 7, b"Camera\0"),
                    e(0x0112, 3, 1, &6u16.to_le_bytes()),
                    e(0x011A, 5, 1, &rational),
                    e(0x011B, 5, 1, &rational),
                    e(0x0128, 3, 1, &2u16.to_le_bytes()),
                    e(EXIF_IFD, 4, 1, &[0; 4]),
                ],
                vec![
                    e(0x9003, 2, 20, b"2026:01:02 03:04:05\0"),
                    e(0xA001, 3, 1, &0xFFFFu16.to_le_bytes()),
                    e(INTEROP_IFD, 4, 1, &[0; 4]),
                ],
                vec![e(0x0001, 2, 4, b"R03\0")],
            ],
        );
        let tags = |entries: &[IfdEntry]| entries.iter().map(|e| e.tag).collect::<Vec<_>>();
        let next = |entry: &IfdEntry| read_u32(&entry.value, 0, true).unwrap() as usize;

        let kept = kept_exif(Some(&source), Some(6), true, None).unwrap();
        let ifd0 = ifd_entries(&kept, 8, true, 1024);
        assert_eq!(tags(&ifd0), [0x0112, 0x011A, 0x011B, 0x0128, EXIF_IFD]);
        assert_eq!(exif_orientation(&kept), Some(6));
        assert_eq!(ifd0[1].value, rational);
        let exif = ifd_entries(&kept, next(&ifd0[4]), true, 1024);
        assert_eq!(tags(&exif), [0xA001, INTEROP_IFD]);
        assert_eq!(exif[0].value, 0xFFFFu16.to_le_bytes());
        assert_eq!(ifd_entries(&kept, next(&exif[1]), true, 1024)[0].value, b"R03\0");

        let plain = kept_exif(Some(&source), None, false, None).unwrap();
        assert_eq!(tags(&ifd_entries(&plain, 8, true, 1024)), [0x011A, 0x011B, 0x0128]);
        assert_eq!(kept_exif(None, Some(1), true, None), None);
        assert_eq!(kept_exif(None, Some(3), false, None).as_deref().and_then(exif_orientation), Some(3));
    }

    const PREVIEW: &[u8] = b"\xFF\xD8\xFF\xE0 a small copy of the picture";

    /// A camera's EXIF in either byte order, with a preview in its maker note and in its
    /// thumbnail directory.
    fn camera_exif(le: bool) -> Vec<u8> {
        let e = |tag, kind, count, value: &[u8]| IfdEntry { tag, kind, count, value: value.to_vec() };
        let short = |v: u16| if le { v.to_le_bytes() } else { v.to_be_bytes() };
        let long = |v: usize| if le { (v as u32).to_le_bytes() } else { (v as u32).to_be_bytes() };
        let note = [b"NOTE\0", PREVIEW].concat();
        let long_comment = [b"ASCII\0\0\0".to_vec(), b"a word ".repeat(286)[..2000].to_vec()].concat();
        let mut t = tiff_from_ifds(
            le,
            &[
                vec![
                    e(0x010F, 2, 7, b"Camera\0"),
                    e(0x0112, 3, 1, &short(6)),
                    e(0x8298, 2, 8, b"Someone\0"),
                    e(EXIF_IFD, 4, 1, &[0; 4]),
                    e(GPS_IFD, 4, 1, &[0; 4]),
                ],
                vec![
                    e(0x9003, 2, 20, b"2026:01:02 03:04:05\0"),
                    e(0x927C, 7, note.len() as u32, &note),
                    e(0x9286, 7, long_comment.len() as u32, &long_comment),
                    e(0xA000, 7, 1500, &[7; 1500]),
                    e(INTEROP_IFD, 4, 1, &[0; 4]),
                ],
                vec![e(0x0001, 2, 2, b"N\0"), e(0x0002, 5, 3, &[9; 24])],
                vec![e(0x0001, 2, 4, b"R98\0")],
            ],
        );
        // The main directory's link to the next one, which describes the thumbnail.
        let next = 8 + 2 + 5 * 12;
        let at = t.len();
        t[next..next + 4].copy_from_slice(&long(at));
        t.extend_from_slice(&short(2));
        for (tag, value) in [(0x0201u16, at + 2 + 24 + 4), (0x0202, PREVIEW.len())] {
            t.extend_from_slice(&[&short(tag)[..], &short(4), &long(1), &long(value)].concat());
        }
        t.extend_from_slice(&long(0));
        t.extend_from_slice(PREVIEW);
        t
    }

    #[test]
    fn exif_without_previews_keeps_the_rest_in_both_byte_orders() {
        for le in [true, false] {
            let source = camera_exif(le);
            assert_eq!(source.windows(PREVIEW.len()).filter(|w| *w == PREVIEW).count(), 2);
            let kept = exif_without_previews(&source).unwrap();
            assert!(!holds_picture(&kept[4..]), "little endian {le}");
            assert_eq!(kept[..2], source[..2], "the byte order stays");
            let tags = |entries: &[IfdEntry]| entries.iter().map(|e| e.tag).collect::<Vec<_>>();
            let next = |entries: &[IfdEntry], tag| ifd_pointer(entries, tag, le).unwrap() as usize;
            let all = |at| ifd_entries(&kept, at, le, usize::MAX);
            let first = all(8);
            assert_eq!(tags(&first), [0x010F, 0x0112, 0x8298, EXIF_IFD, GPS_IFD]);
            assert_eq!((&first[0].value[..], &first[2].value[..]), (&b"Camera\0"[..], &b"Someone\0"[..]));
            assert_eq!(exif_orientation(&kept), Some(6));
            assert_eq!(read_u32(&kept, 8 + 2 + 5 * 12, le), Some(0), "no thumbnail directory");
            let exif = all(next(&first, EXIF_IFD));
            assert_eq!(tags(&exif), [0x9003, 0x9286, INTEROP_IFD], "neither the maker note nor unnamed bytes");
            assert_eq!(exif[1].value.len(), 2008, "a long comment stays whole");
            assert_eq!(all(next(&first, GPS_IFD))[1].value, [9; 24]);
            assert_eq!(all(next(&exif, INTEROP_IFD))[0].value, b"R98\0");
            assert_eq!(exif_without_previews(&kept).as_ref(), Some(&kept), "nothing more to remove");
        }
    }

    /// The app's test has the same list.
    #[test]
    fn a_picture_of_any_kind_is_known_by_its_start() {
        let base64 = |b: &[u8]| -> String {
            const DIGITS: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
            let digit = |n: u32, by: u32| DIGITS[(n >> by & 63) as usize] as char;
            let group = |c: &[u8; 3]| [18, 12, 6, 0].map(|by| digit(u32::from_be_bytes([0, c[0], c[1], c[2]]), by));
            b.as_chunks::<3>().0.iter().flat_map(group).collect()
        };
        for bytes in [
            &b"\xFF\xD8\xFF\xE0\0\x10"[..],
            b"\x89PNG\r\n\x1A\n",
            b"GIF87a\x30\0",
            b"GIF89a\x30\0",
            b"RIFF\x09\x08\x07\0WEBPVP8 ",
            b"\0\0\0\x18ftypheic",
            b"\0\0\0\x20ftypavif",
            b"II\x2a\0\x08\0\0\0",
            b"MM\0\x2a\0\0\0\x08",
        ] {
            let hex: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
            let written = base64(&[bytes, &[0; 4]].concat());
            for text in [written.replace('/', "_"), written, hex.to_uppercase(), hex] {
                assert!(crate::xmp::holds_picture(format!("A note: {text}").as_bytes()), "{text}");
            }
            assert!(holds_picture(&[b"A note: ", bytes].concat()), "{bytes:?}");
        }
        for text in ["Harbour wall at dusk, 2026-01-02 03:04", "GIF, RIFF and TIFF", "Barcelona 41.38, 2.17"] {
            assert!(!holds_picture(text.as_bytes()), "{text}");
        }
    }

    #[test]
    fn utf16_is_judged_as_the_text_it_is() {
        let wide = |t: &str| t.encode_utf16().flat_map(u16::to_le_bytes).collect::<Vec<u8>>();
        assert!(is_utf16_text(&wide(&"みなとのかべのゆうぐれ".repeat(12))));
        assert!(!is_utf16_text(&wide(&format!("みなと：{}", "Qk02AAAAAAAAADYAAAAo".repeat(5)))));
        assert!(!is_utf16_text(b"\0\xD8a\0"));
    }

    #[test]
    fn damaged_or_hostile_exif_neither_crashes_nor_grows() {
        for le in [true, false] {
            let source = camera_exif(le);
            for end in 0..source.len() {
                if let Some(kept) = exif_without_previews(&source[..end]) {
                    assert!(!holds_picture(&kept[4..]), "cut at {end}");
                }
            }
            for at in 0..source.len().min(400) {
                for value in [0, 1, 0x7F, 0xFF] {
                    let mut broken = source.clone();
                    broken[at] = value;
                    if let Some(kept) = exif_without_previews(&broken) {
                        assert!(kept.len() <= source.len() * 4 + 64, "byte {at} set to {value}");
                    }
                }
            }
        }
        assert_eq!(exif_without_previews(b""), None);
        assert_eq!(exif_without_previews(b"nonsense that is no TIFF"), None);
        // Every directory is the first one, and 500 tags share one long value.
        let mut hostile = b"MM\0\x2a\0\0\0\x08".to_vec();
        hostile.extend_from_slice(&502u16.to_be_bytes());
        for tag in (0..500u16).chain([EXIF_IFD, GPS_IFD]) {
            let pointer = tag == EXIF_IFD || tag == GPS_IFD;
            let (kind, count, at) = if pointer { (4u16, 1u32, 8u32) } else { (2, 20_000, 7000) };
            hostile.extend_from_slice(&[&tag.to_be_bytes()[..], &kind.to_be_bytes(), &count.to_be_bytes()].concat());
            hostile.extend_from_slice(&at.to_be_bytes());
        }
        hostile.extend(b"a word ".iter().cycle().take(30_000 - hostile.len()));
        assert!(exif_without_previews(&hostile).unwrap().len() < hostile.len() * 4);
    }

    #[test]
    fn density_fills_a_missing_resolution_only() {
        let tags = |t: &[u8]| ifd_entries(t, 8, false, 1024).iter().map(|e| e.tag).collect::<Vec<_>>();
        // A 144 dpi PNG's pHYs (5669 dots per metre) without EXIF: resolution in inches.
        let made = kept_exif(None, Some(6), false, Some((5669.0 * 0.0254, 5669.0 * 0.0254))).unwrap();
        assert_eq!(tags(&made), [0x0112, 0x011A, 0x011B, 0x0128]);
        let ifd0 = ifd_entries(&made, 8, false, 1024);
        assert_eq!(ifd0[1].value, [144u32.to_be_bytes(), 1u32.to_be_bytes()].concat());
        assert_eq!(ifd0[3].value, 2u16.to_be_bytes());
        // An EXIF resolution wins over the density.
        let rational = [300u32.to_be_bytes(), 1u32.to_be_bytes()].concat();
        let e = |tag, kind, value: &[u8]| IfdEntry { tag, kind, count: 1, value: value.to_vec() };
        let source = tiff_from_ifds(false, &[vec![e(0x011A, 5, &rational), e(0x011B, 5, &rational)]]);
        let kept = kept_exif(Some(&source), None, false, Some((72.0, 72.0))).unwrap();
        assert_eq!(ifd_entries(&kept, 8, false, 1024)[0].value, rational);
        assert_eq!(kept_exif(None, None, false, None), None);
        assert_eq!(kept_exif(None, None, false, Some((72.0, 72.0))), None);
    }

    #[test]
    fn xmp_orientation_is_rewritten_in_both_forms() {
        let mut attr = br#"<rdf:Description tiff:Orientation="6" dc:title="x"/>"#.to_vec();
        assert!(xmp_set_orientation(&mut attr, 1));
        assert_eq!(attr, br#"<rdf:Description tiff:Orientation="1" dc:title="x"/>"#);
        let mut element = b"<tiff:Orientation> 8 </tiff:Orientation>".to_vec();
        assert!(xmp_set_orientation(&mut element, 1));
        assert_eq!(element, b"<tiff:Orientation> 1 </tiff:Orientation>");
        let mut none = b"<dc:subject>Holiday</dc:subject>".to_vec();
        assert!(xmp_set_orientation(&mut none, 1));
        assert!(!xmp_set_orientation(&mut b"tiff:Orientation=\"Rotate 90\"".to_vec(), 1));
    }

    #[test]
    fn jfif_density_survives_a_fresh_header() {
        use crate::codec::jpeg::{EncodeOptions, Layout, codec};
        let opts =
            EncodeOptions { quality: 80, progressive: false, fast_scans: false, chroma_full: false, markers: &[] };
        let mut jpeg = codec().encode(&[128; 8 * 8 * 3], 8, 8, Layout::Rgb, &opts).unwrap();
        let dpi300 = [1, 1, 44, 1, 44];
        assert_ne!(jfif_density(&JpegParts::parse(&jpeg).unwrap()), Some(dpi300));
        set_jfif_density(&mut jpeg, dpi300);
        assert_eq!(jfif_density(&JpegParts::parse(&jpeg).unwrap()), Some(dpi300));
    }

    #[test]
    fn orientation_roundtrip() {
        let mut t = minimal_exif(6);
        assert_eq!(exif_orientation(&t), Some(6));
        assert!(exif_set_orientation(&mut t, 1));
        assert_eq!(exif_orientation(&t), Some(1));
        assert_eq!(exif_orientation(b"nonsense"), None);
    }

    #[test]
    fn icc_split_and_join() {
        let icc: Vec<u8> = (0..150_000u32).map(|i| i as u8).collect();
        let app2 = icc_app2(&icc);
        assert_eq!(app2.len(), 3);
        let segs: Vec<Segment> = app2.iter().map(|d| Segment { marker: APP2, data: d }).collect();
        let parts = JpegParts { segments: segs, scan: &[] };
        assert_eq!(parts.icc().unwrap(), icc);
    }
}
