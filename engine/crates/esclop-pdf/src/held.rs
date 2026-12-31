// SPDX-License-Identifier: MPL-2.0
//! That every reservation covers what its path allocates: malloc's logging hook sees each
//! allocation of the thread at work, libjpeg's and libdeflate's included, and compares what is
//! live with what the `Budget` holds at that moment.

use crate::budget::{Budget, MAX_IMAGE};
use crate::images::{ImagePlan, recompress};
use crate::jpeg::{self, EncodeOptions, Layout};
use crate::{deflate, mono, rewrite};
use lopdf::{Dictionary, Document, Object, Stream};
use std::collections::HashMap;
use std::sync::atomic::{AtomicUsize, Ordering};

type Logger = extern "C" fn(u32, usize, usize, usize, usize, u32);

unsafe extern "C" {
    static mut malloc_logger: Option<Logger>;
}

/// The thread measured (`pthread_self`), 0 for none. Not a thread-local: the hook runs on threads
/// whose thread-locals are being allocated.
static THREAD: AtomicUsize = AtomicUsize::new(0);
/// What only that thread touches while it is measured.
static mut SEEN: Option<Seen> = None;

struct Seen {
    budget: *const Budget,
    sizes: HashMap<usize, usize>,
    live: usize,
    /// (live, held) where the reservation was tightest.
    tightest: Option<(usize, usize)>,
    /// The most that was held, and what was at the last allocation under a reservation.
    most: usize,
    last: usize,
    /// The most that was live under a reservation.
    peak: usize,
}

/// `kind`'s bits: 2 allocates, 4 frees, 8 the first argument is the zone.
extern "C" fn log(kind: u32, zone: usize, a: usize, b: usize, result: usize, _: u32) {
    let me = unsafe { libc::pthread_self() } as usize;
    if THREAD.load(Ordering::Relaxed) != me {
        return;
    }
    // What this function allocates is not counted.
    THREAD.store(0, Ordering::Relaxed);
    let seen = &raw mut SEEN;
    let seen = unsafe { (*seen).as_mut() }.expect("set by `tightest`");
    let (a, b) = if kind & 8 != 0 { (a, b) } else { (zone, a) };
    if kind & 4 != 0 {
        seen.live -= seen.sizes.remove(&a).unwrap_or(0);
    }
    if kind & 2 != 0 && result != 0 {
        let size = if kind & 4 != 0 { b } else { a };
        seen.live += size;
        seen.sizes.insert(result, size);
        // Nothing is held yet while the headers are read. (`None`: the budget is being changed.)
        let held = unsafe { &*seen.budget }.in_flight().unwrap_or(0);
        let margin = |(live, held): (usize, usize)| held as i64 - live as i64;
        if held > 0 && seen.tightest.is_none_or(|t| margin((seen.live, held)) < margin(t)) {
            seen.tightest = Some((seen.live, held));
        }
        if held > 0 {
            seen.most = seen.most.max(held);
            seen.last = held;
            seen.peak = seen.peak.max(seen.live);
        }
    }
    THREAD.store(me, Ordering::Relaxed);
}

/// The live bytes and the reservation where they came closest while `f` ran.
fn tightest<T>(budget: &Budget, f: impl FnOnce() -> T) -> (T, usize, usize) {
    let (r, live, held, ..) = watched(budget, f);
    (r, live, held)
}

/// `tightest`, then the most that was live, the most that was reserved and what still was at the end.
fn watched<T>(budget: &Budget, f: impl FnOnce() -> T) -> (T, usize, usize, usize, usize, usize) {
    // One at a time: the hook watches one thread.
    static ONE: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _one = ONE.lock().unwrap_or_else(|e| e.into_inner());
    unsafe {
        SEEN = Some(Seen { budget, sizes: HashMap::new(), live: 0, tightest: None, most: 0, last: 0, peak: 0 });
        malloc_logger = Some(log);
    }
    THREAD.store(unsafe { libc::pthread_self() } as usize, Ordering::Relaxed);
    let r = f();
    THREAD.store(0, Ordering::Relaxed);
    let seen = &raw mut SEEN;
    let seen = unsafe { (*seen).take() }.expect("set above");
    let (live, held) = seen.tightest.unwrap_or((usize::MAX, 0));
    (r, live, held, seen.peak, seen.most, seen.last)
}

/// A page of strokes on paper with `noise`, or noise alone from 128 up.
fn pixels(w: u32, h: u32, comps: usize, noise: i32) -> Vec<u8> {
    let mut seed = 7u32;
    (0..w as usize * h as usize * comps)
        .map(|i| {
            let (x, y) = (i / comps % w as usize, i / comps / w as usize);
            seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            let n = ((seed >> 24) as i32 - 128) * noise / 128;
            let ink = (y / 4).is_multiple_of(3) && (x / 3 + y / 12).is_multiple_of(4);
            ((if noise >= 128 {
                128
            } else if ink {
                40
            } else {
                235
            }) + n)
                .clamp(0, 255) as u8
        })
        .collect()
}

fn image(w: u32, h: u32, space: &str, bpc: i64, filter: &str, data: Vec<u8>) -> Stream {
    let mut d = Dictionary::new();
    d.set("Width", i64::from(w));
    d.set("Height", i64::from(h));
    d.set("BitsPerComponent", bpc);
    let name = Object::Name(space.into());
    d.set("ColorSpace", if space == "Lab" { Object::Array(vec![name]) } else { name });
    d.set("Filter", Object::Name(filter.into()));
    Stream::new(d, data)
}

fn plan(dpi: Option<f64>, drawn: f64) -> ImagePlan {
    ImagePlan {
        jpeg_quality: 66,
        dpi,
        drawn_dpi: Some(drawn),
        is_mask: false,
        reencode_jpeg: dpi.is_some(),
        min_ssim: 0.98,
    }
}

#[test]
fn pages_short_of_room_come_out_as_they_do_alone() {
    // Noisy scans wanted at 72 dpi: the gate refuses the reduction, so each asks for more room for
    // full size after its downsampled try, and most of the time there is none.
    let (w, h) = (700, 600);
    let opts = EncodeOptions {
        quality: 95,
        progressive: false,
        fast_scans: true,
        trellis: true,
        chroma_full: false,
        markers: &[],
        limit: usize::MAX,
    };
    let pages: Vec<Stream> = (0..6)
        .map(|i| {
            let jpg = jpeg::codec().encode(&pixels(w, h, 3, 10 + 4 * i), w, h, Layout::Rgb, &opts).unwrap().unwrap();
            image(w, h, "DeviceRGB", 8, "DCTDecode", jpg)
        })
        .collect();
    let (doc, plan) = (Document::new(), ImagePlan { min_ssim: 0.95, ..plan(Some(72.0), 300.0) });
    let run =
        |s: &Stream, budget: &Budget| recompress(&doc, s, &plan, budget).unwrap().map(|(s, _)| (s.dict, s.content));
    let alone: Vec<_> = pages.iter().map(|s| run(s, &Budget::new(0))).collect();
    assert!(alone.iter().any(|p| p.is_some()));
    for pool in [1, 16 << 20] {
        let budget = Budget::with_pool(pool);
        let together = rewrite::on_threads(&pages, |s| Ok(run(s, &budget))).unwrap();
        assert!(together == alone, "pool of {pool}");
        assert_eq!(budget.in_flight(), Some(0));
    }
}

#[test]
fn every_reservation_covers_what_its_path_allocates() {
    let doc = Document::new();
    let mut under = Vec::new();
    let mut check = |name: String, s: &Stream, plan: &ImagePlan| {
        let budget = Budget::new(0);
        let (r, live, held) = tightest(&budget, || recompress(&doc, s, plan, &budget));
        assert!(r.is_ok(), "{name}");
        if live > held {
            under.push(format!("{name}: {live} of {held}"));
        }
    };
    // Noise is the worst case: nothing compresses. Large enough for what grows with the image to
    // outweigh the fixed part; and the shapes whose blocks are mostly padding.
    let large = if cfg!(debug_assertions) { (500, 600) } else { (800, 1000) };
    let every = [(None, 200.0), (Some(250.0), 120.0), (Some(150.0), 300.0), (Some(72.0), 300.0)];
    let (gray, rgb, cmyk) = (("DeviceGray", Layout::Gray), ("DeviceRGB", Layout::Rgb), ("DeviceCMYK", Layout::Cmyk));
    for ((w, h), noise, (space, layout), plans) in [
        (large, 128, rgb, &every[..]),
        (large, 12, rgb, &every[2..]),
        (large, 128, gray, &every[..2]),
        (large, 128, cmyk, &every[..2]),
        ((9, 6000), 128, rgb, &every[1..3]),
        ((6000, 9), 128, rgb, &every[1..3]),
    ] {
        let px = pixels(w, h, layout.components(), noise);
        for &(dpi, drawn) in plans {
            let plan = plan(dpi, drawn);
            let name = |kind: &str| format!("{kind} {w}x{h} {space} noise {noise}, {dpi:?} dpi drawn at {drawn}");
            for (quality, progressive, chroma_full) in [(95, false, false), (92, true, true), (70, false, false)] {
                let opts = EncodeOptions {
                    quality,
                    progressive,
                    fast_scans: true,
                    trellis: true,
                    chroma_full,
                    markers: &[],
                    limit: usize::MAX,
                };
                let jpg = jpeg::codec().encode(&px, w, h, layout, &opts).unwrap().unwrap();
                // The PDF may call a colour JPEG gray: it is decoded before that shows.
                check(name("mislabelled"), &image(w, h, "DeviceGray", 8, "DCTDecode", jpg.clone()), &plan);
                check(name(&format!("jpeg q{quality}")), &image(w, h, space, 8, "DCTDecode", jpg), &plan);
            }
            check(name("flate"), &image(w, h, space, 8, "FlateDecode", deflate::zlib(&px, 4)), &plan);
        }
    }
    let (w, h) = large;
    let px = pixels(w, h, 3, 128);
    check("lab".into(), &image(w, h, "Lab", 8, "FlateDecode", deflate::zlib(&px, 4)), &plan(None, 200.0));
    let deep: Vec<u8> = px.iter().flat_map(|v| [*v, 0]).collect();
    check("16-bit".into(), &image(w, h, "DeviceRGB", 16, "FlateDecode", deflate::zlib(&deep, 4)), &plan(None, 200.0));
    let bits: Vec<u8> = pixels(w * 2, h * 2, 1, 128).iter().map(|v| u8::from(*v > 128)).collect();
    let (w, h) = (w * 2, h * 2);
    for (dpi, drawn) in [(None, 600.0), (Some(250.0), 600.0), (Some(250.0), 320.0)] {
        let flate = image(w, h, "DeviceGray", 1, "FlateDecode", deflate::zlib(&mono::pack(&bits, w), 4));
        check(format!("1-bit flate, {dpi:?} dpi drawn at {drawn}"), &flate, &plan(dpi, drawn));
        let mut g4 = image(w, h, "DeviceGray", 1, "CCITTFaxDecode", mono::encode_g4(&bits, w, h, 1 << 24).unwrap());
        g4.dict.set("DecodeParms", lopdf::dictionary! { "K" => -1, "Columns" => i64::from(w) });
        check(format!("1-bit G4, {dpi:?} dpi drawn at {drawn}"), &g4, &plan(dpi, drawn));
    }
    // Other streams: text, zeros that inflate a hundredfold and past their room, and noise.
    for (name, data) in [
        ("text", b"BT (abc) Tj ET\n".repeat(200_000)),
        ("zeros", vec![0; 30 << 20]),
        ("noise", pixels(2000, 1000, 1, 128)),
        ("small", b"q Q".to_vec()),
    ] {
        for level in [1, 9] {
            let s = Stream::new(lopdf::dictionary! { "Filter" => "FlateDecode" }, deflate::zlib(&data, level));
            let budget = Budget::new(0);
            let (_, live, held) = tightest(&budget, || rewrite::recompress_stream(&s, &budget).unwrap());
            if live > held {
                under.push(format!("stream {name}: {live} of {held}"));
            }
        }
    }
    assert!(under.is_empty(), "allocated more than reserved:\n{}", under.join("\n"));
}

/// A flat JPEG 2000 image: every packet is empty, but the decoder allocates what it would for a
/// picture. With `reordered`, in a JP2 file whose `cdef` box names the channels.
fn jpx(w: u32, h: u32, comps: u16, reordered: bool) -> Vec<u8> {
    crafted_jpx(w, h, comps, reordered, &Coding { tile: (w, h), block: 4, layers: 1, precincts: None, steps: 16 })
}

/// How a JPEG 2000 file is cut up, which is what its decoder's bookkeeping grows with.
struct Coding {
    tile: (u32, u32),
    /// The code blocks' side, as the file stores it: 4 for 64 pixels, 0 for 4.
    block: u8,
    layers: u16,
    /// The precincts' side, as an exponent of two.
    precincts: Option<u8>,
    /// Quantisation steps listed, 16 needed.
    steps: usize,
}

fn crafted_jpx(w: u32, h: u32, comps: u16, reordered: bool, coding: &Coding) -> Vec<u8> {
    let marker =
        |code: u16, body: &[u8]| [&code.to_be_bytes()[..], &(body.len() as u16 + 2).to_be_bytes(), body].concat();
    let mut siz = vec![0, 0];
    for n in [w, h, 0, 0, coding.tile.0, coding.tile.1, 0, 0] {
        siz.extend(n.to_be_bytes());
    }
    siz.extend(comps.to_be_bytes());
    siz.extend([7, 1, 1].repeat(usize::from(comps)));
    // Five decompositions, 64x64 code blocks, reversible; the exponents of 16 sub-bands.
    let levels = 5u8;
    let mut cod = vec![u8::from(coding.precincts.is_some()), 0];
    cod.extend(coding.layers.to_be_bytes());
    cod.extend([0, levels, coding.block, coding.block, 0, 1]);
    cod.extend(coding.precincts.iter().flat_map(|p| vec![p << 4 | p; usize::from(levels) + 1]));
    let qcd = [&[0x40][..], &vec![8 << 3; coding.steps]].concat();
    let packets = vec![0u8; (usize::from(levels) + 1) * usize::from(comps)];
    let tile_part = (12 + 2 + packets.len()) as u32;
    let sot = [&[0, 0][..], &tile_part.to_be_bytes(), &[0, 1]].concat();
    let codestream = [
        &[0xFF, 0x4F][..],
        &marker(0xFF51, &siz),
        &marker(0xFF52, &cod),
        &marker(0xFF5C, &qcd),
        &marker(0xFF90, &sot),
        &[0xFF, 0x93],
        &packets,
        &[0xFF, 0xD9],
    ]
    .concat();
    if !reordered {
        return codestream;
    }
    let bx = |kind: &[u8], body: &[u8]| [&(body.len() as u32 + 8).to_be_bytes()[..], kind, body].concat();
    let ihdr = [&h.to_be_bytes()[..], &w.to_be_bytes(), &comps.to_be_bytes(), &[7, 7, 0, 0]].concat();
    let colr = [1, 0, 0, 0, 0, 0, if comps == 1 { 17 } else { 16 }];
    let mut cdef = comps.to_be_bytes().to_vec();
    for c in 0..comps {
        for n in [c, 0, c + 1] {
            cdef.extend(n.to_be_bytes());
        }
    }
    let header = [bx(b"ihdr", &ihdr), bx(b"colr", &colr), bx(b"cdef", &cdef)].concat();
    [
        bx(b"jP  ", &[0x0D, 0x0A, 0x87, 0x0A]),
        bx(b"ftyp", b"jp2 \0\0\0\0jp2 "),
        bx(b"jp2h", &header),
        bx(b"jp2c", &codestream),
    ]
    .concat()
}

#[test]
fn a_jpeg_2000_page_holds_what_its_decoder_takes_and_only_while_it_decodes() {
    let doc = Document::new();
    let (w, h) = (1200, 1600);
    for (comps, space) in [(3u16, "DeviceRGB"), (1, "DeviceGray")] {
        for reordered in [false, true] {
            for (dpi, drawn) in [(None, 150.0), (Some(72.0), 150.0), (None, 300.0), (Some(150.0), 300.0)] {
                let name = format!("{space}, cdef {reordered}, {dpi:?} dpi drawn at {drawn}");
                let s = image(w, h, space, 8, "JPXDecode", jpx(w, h, comps, reordered));
                let budget = Budget::new(0);
                let (r, live, held, peak, most, last) =
                    watched(&budget, || recompress(&doc, &s, &plan(dpi, drawn), &budget));
                assert!(r.is_ok() && budget.decoded() > 0, "{name}: not decoded");
                assert!(live <= held, "{name}: {live} of {held}");
                // Reserving much more, or keeping it while the page is encoded, leaves pages waiting.
                // (Not counting the fixed megabyte, which outweighs a small gray one.)
                assert!(peak * 4 > (most - (1 << 20)) * 3, "{name}: only {peak} of {most}");
                assert!(last * 5 < most * 4, "{name}: still {last} of {most}");
            }
        }
    }
}

#[test]
fn extreme_shapes_reserve_what_they_allocate() {
    let doc = Document::new();
    let mut under = Vec::new();
    let mut check = |name: String, s: &Stream, plan: &ImagePlan| {
        let budget = Budget::new(0);
        let (_, live, held) = tightest(&budget, || recompress(&doc, s, plan, &budget));
        if live != usize::MAX && (live > held || held > MAX_IMAGE) {
            under.push(format!("{name}: {live} of {held}"));
        }
    };
    // One row and one column, two where a mask, a depth or a channel count changes the path; a
    // few rows, for what keeps lines of its window; and both flat and noisy samples.
    let long = if cfg!(debug_assertions) { 120_000 } else { 600_000 };
    let plans = [(None, 200.0), (Some(150.0), 300.0), (Some(72.0), 1200.0)];
    for (w, h) in [(long, 1), (1, long), (long / 8, 8), (8, long / 8)] {
        for (space, comps, noise) in [("DeviceRGB", 3, 0), ("DeviceRGB", 3, 128), ("DeviceCMYK", 4, 0), ("Lab", 3, 128)]
        {
            let px = pixels(w, h, comps, noise);
            let deep: Vec<u8> = px.iter().flat_map(|v| [*v, 0]).collect();
            for (bpc, data) in [(8, &px), (16, &deep)] {
                let mut s = image(w, h, space, bpc, "FlateDecode", deflate::zlib(data, 4));
                for (dpi, drawn) in plans {
                    check(format!("{bpc}-bit {w}x{h} {space} {noise}, {dpi:?} at {drawn}"), &s, &plan(dpi, drawn));
                }
                let mask = ImagePlan { is_mask: true, ..plan(Some(72.0), 300.0) };
                check(format!("{bpc}-bit {w}x{h} {space} {noise}, a mask"), &s, &mask);
                s.dict.set("Mask", Object::Array(vec![0.into(); 2 * comps]));
                check(format!("{bpc}-bit {w}x{h} {space} {noise}, a colour key"), &s, &plan(None, 200.0));
            }
        }
        // 1 bit: rows alternating with white cost Group 4 the most.
        let bits: Vec<u8> =
            (0..w as usize * h as usize).map(|i| u8::from(i / w as usize % 2 == 1 || i % 2 == 0)).collect();
        for stencil in [false, true] {
            let mut s = image(w, h, "DeviceGray", 1, "FlateDecode", deflate::zlib(&mono::pack(&bits, w), 4));
            if stencil {
                s.dict.set("ImageMask", true);
            }
            for (dpi, drawn) in plans {
                check(format!("1-bit {w}x{h}, stencil {stencil}, {dpi:?} at {drawn}"), &s, &plan(dpi, drawn));
            }
        }
        for comps in [1, 3] {
            let s = image(
                w,
                h,
                if comps == 1 { "DeviceGray" } else { "DeviceRGB" },
                8,
                "JPXDecode",
                jpx(w, h, comps, false),
            );
            for (dpi, drawn) in plans {
                check(format!("JPEG 2000 {w}x{h}x{comps}, {dpi:?} at {drawn}"), &s, &plan(dpi, drawn));
            }
        }
    }
    // JPEG stops at 65,500 pixels a side, Group 4 here at 32,767.
    for (w, h) in [(65_500, 1), (1, 65_500), (65_500, 9), (9, 65_500)] {
        for (space, layout) in [("DeviceRGB", Layout::Rgb), ("DeviceCMYK", Layout::Cmyk)] {
            let px = pixels(w, h, layout.components(), 128);
            for chroma_full in [false, true] {
                let opts = EncodeOptions {
                    quality: 95,
                    progressive: chroma_full,
                    fast_scans: true,
                    trellis: true,
                    chroma_full,
                    markers: &[],
                    limit: usize::MAX,
                };
                let jpg = jpeg::codec().encode(&px, w, h, layout, &opts).unwrap().unwrap();
                let s = image(w, h, space, 8, "DCTDecode", jpg);
                for (dpi, drawn) in plans {
                    check(format!("JPEG {w}x{h} {space} {chroma_full}, {dpi:?} at {drawn}"), &s, &plan(dpi, drawn));
                }
            }
        }
        let (w, h) = (w.min(32_767), h);
        let bits: Vec<u8> =
            (0..w as usize * h as usize).map(|i| u8::from(i / w as usize % 2 == 1 || i % 2 == 0)).collect();
        let mut g4 = image(w, h, "DeviceGray", 1, "CCITTFaxDecode", mono::encode_g4(&bits, w, h, 1 << 24).unwrap());
        g4.dict.set("DecodeParms", lopdf::dictionary! { "K" => -1, "Columns" => i64::from(w) });
        for (dpi, drawn) in plans {
            check(format!("G4 {w}x{h}, {dpi:?} at {drawn}"), &g4, &plan(dpi, drawn));
        }
    }
    // Rows where nothing predicts the next: Group 4 grows past the samples it codes.
    let (w, h) = (2000, 2000);
    let bits: Vec<u8> = (0..w as usize * h as usize).map(|i| u8::from(i / w as usize % 2 == 1 || i % 2 == 0)).collect();
    check(
        "1-bit stripes".into(),
        &image(w, h, "DeviceGray", 1, "FlateDecode", deflate::zlib(&mono::pack(&bits, w), 1)),
        &plan(None, 200.0),
    );
    // Filters in a chain hold one another's output.
    let px = pixels(1000, 1000, 1, 0);
    let mut chain = image(1000, 1000, "DeviceGray", 8, "x", deflate::zlib(&deflate::zlib(&px, 1), 1));
    chain.dict.set("Filter", Object::Array(vec![Object::Name(b"FlateDecode".to_vec()); 2]));
    check("two filters".into(), &chain, &plan(None, 200.0));
    assert!(under.is_empty(), "allocated more than reserved:\n{}", under.join("\n"));
}

#[test]
fn a_jpeg_2000_files_own_bookkeeping_is_reserved_or_refused() {
    // What the decoder keeps grows with how the file cuts itself up, not with its pixels.
    let doc = Document::new();
    let plain = Coding { tile: (512, 512), block: 4, layers: 1, precincts: None, steps: 16 };
    for (name, coding) in [
        ("tiles of a pixel", Coding { tile: (2, 2), ..plain }),
        ("a long table copied for every tile", Coding { tile: (8, 8), steps: 60_000, ..plain }),
        ("small blocks in 32 layers", Coding { block: 0, layers: 32, ..plain }),
        ("precincts of two pixels", Coding { precincts: Some(1), layers: 32, ..plain }),
        ("many ordinary tiles", Coding { tile: (128, 128), ..plain }),
    ] {
        for comps in [1, 3] {
            let s = image(
                512,
                512,
                if comps == 1 { "DeviceGray" } else { "DeviceRGB" },
                8,
                "JPXDecode",
                crafted_jpx(512, 512, comps, false, &coding),
            );
            let budget = Budget::new(0);
            let (_, live, held) = tightest(&budget, || recompress(&doc, &s, &plan(None, 150.0), &budget));
            // `usize::MAX`: refused before anything was held.
            assert!(
                live == usize::MAX || (live <= held && held <= MAX_IMAGE),
                "{name}, {comps} channels: {live} of {held}"
            );
        }
    }
}

#[test]
fn work_on_streams_that_fail_is_counted() {
    // A megabyte and a bit, just past the room a small stream has: inflated that far, then left.
    let s = Stream::new(lopdf::dictionary! { "Filter" => "FlateDecode" }, deflate::zlib(&vec![0; (1 << 20) + 1], 9));
    let budget = Budget::new(0);
    assert!(rewrite::recompress_stream(&s, &budget).unwrap().is_none());
    assert!(budget.decoded() >= 1 << 20, "{}", budget.decoded());
    // So with a small budget a few of them are the end, as the same bytes decoded would be.
    let small = Budget::with_total(10 << 20);
    assert_eq!((0..100).take_while(|_| rewrite::recompress_stream(&s, &small).is_ok()).count(), 10);
    assert!(small.exhausted());
    // Data that breaks at once is not charged for the room it had.
    let broken = Stream::new(lopdf::dictionary! { "Filter" => "FlateDecode" }, b"not zlib at all".to_vec());
    let budget = Budget::new(0);
    assert!(rewrite::recompress_stream(&broken, &budget).unwrap().is_none());
    assert!(budget.decoded() < 1 << 10, "{}", budget.decoded());
    // An image one row high may inflate to twice what it declares before it is refused.
    let row = image(1_000_000, 1, "DeviceGray", 8, "FlateDecode", deflate::zlib(&vec![0; 3_000_000], 9));
    let budget = Budget::new(0);
    recompress(&Document::new(), &row, &plan(None, 200.0), &budget).unwrap();
    assert!(budget.decoded() >= 2_000_000, "{}", budget.decoded());
}

/// Bytes malloc has handed out in this process.
fn in_use() -> usize {
    #[repr(C)]
    #[derive(Default)]
    struct Statistics {
        blocks: u32,
        in_use: usize,
        max: usize,
        allocated: usize,
    }
    unsafe extern "C" {
        fn malloc_zone_statistics(zone: *mut std::ffi::c_void, stats: *mut Statistics);
    }
    let mut s = Statistics::default();
    unsafe { malloc_zone_statistics(std::ptr::null_mut(), &mut s) };
    s.in_use
}

#[test]
fn repeated_jobs_leave_nothing_behind() {
    // Alone in a process of its own: the other tests allocate too.
    const ALONE: &str = "ESCLOP_PDF_TEST_ALONE";
    if std::env::var_os(ALONE).is_none() {
        let mut me = std::process::Command::new(std::env::current_exe().unwrap());
        let me = me.args(["--exact", "held::repeated_jobs_leave_nothing_behind", "--nocapture"]).env(ALONE, "1");
        let out = me.output().unwrap();
        assert!(
            out.status.success(),
            "{}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        return;
    }
    let items = vec![(); rayon::current_num_threads() * 2];
    let px = pixels(300, 300, 3, 0);
    let resized = |_: &()| {
        let view = crate::images::view_of(&px, 300, 300, 3, 100, 100);
        Ok(view.map(|v| v.len()))
    };
    let run = |n: usize| (0..n).for_each(|_| assert!(rewrite::on_threads(&items, resized).is_ok()));
    run(20);
    let before = in_use();
    run(200);
    // A thread pool left behind each time was 35 kB a job.
    assert!(in_use() < before + (512 << 10), "{} more bytes in use", in_use() - before);
}

#[test]
fn a_page_for_every_thread_resizes_on_its_own() {
    let threads = rayon::current_num_threads();
    let seen = |items: usize| rewrite::on_threads(&vec![(); items], |_| Ok(rayon::current_num_threads())).unwrap();
    assert!(seen(threads * 2).iter().all(|n| *n == 1));
    // Fewer leave threads free to share a resize.
    assert!(threads == 1 || seen(1) == [threads]);
}
