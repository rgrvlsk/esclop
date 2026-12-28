// SPDX-License-Identifier: MPL-2.0
//! That every reservation covers what its path allocates: malloc's logging hook sees each
//! allocation of the thread at work, libjpeg's and libdeflate's included, and compares what is
//! live with what the `Budget` holds at that moment.

use crate::budget::Budget;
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
        }
    }
    THREAD.store(me, Ordering::Relaxed);
}

/// The live bytes and the reservation where they came closest while `f` ran.
fn tightest<T>(budget: &Budget, f: impl FnOnce() -> T) -> (T, usize, usize) {
    let (r, live, held, ..) = watched(budget, f);
    (r, live, held)
}

/// `tightest`, then the most that was reserved and what still was at the end.
fn watched<T>(budget: &Budget, f: impl FnOnce() -> T) -> (T, usize, usize, usize, usize) {
    // One at a time: the hook watches one thread.
    static ONE: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _one = ONE.lock().unwrap_or_else(|e| e.into_inner());
    unsafe {
        SEEN = Some(Seen { budget, sizes: HashMap::new(), live: 0, tightest: None, most: 0, last: 0 });
        malloc_logger = Some(log);
    }
    THREAD.store(unsafe { libc::pthread_self() } as usize, Ordering::Relaxed);
    let r = f();
    THREAD.store(0, Ordering::Relaxed);
    let seen = &raw mut SEEN;
    let seen = unsafe { (*seen).take() }.expect("set above");
    let (live, held) = seen.tightest.unwrap_or((usize::MAX, 0));
    (r, live, held, seen.most, seen.last)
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
        let mut g4 = image(w, h, "DeviceGray", 1, "CCITTFaxDecode", mono::encode_g4(&bits, w, h).unwrap());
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
    let marker =
        |code: u16, body: &[u8]| [&code.to_be_bytes()[..], &(body.len() as u16 + 2).to_be_bytes(), body].concat();
    let mut siz = vec![0, 0];
    for n in [w, h, 0, 0, w, h, 0, 0] {
        siz.extend(n.to_be_bytes());
    }
    siz.extend(comps.to_be_bytes());
    siz.extend([7, 1, 1].repeat(usize::from(comps)));
    // Five decompositions, 64x64 code blocks, reversible; the exponents of 16 sub-bands.
    let levels = 5u8;
    let cod = [0, 0, 0, 1, 0, levels, 4, 4, 0, 1];
    let qcd = [&[0x40][..], &[8 << 3; 16]].concat();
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
                let (r, live, held, most, last) = watched(&budget, || recompress(&doc, &s, &plan(dpi, drawn), &budget));
                assert!(r.is_ok() && budget.decoded() > 0, "{name}: not decoded");
                assert!(live <= held, "{name}: {live} of {held}");
                // Reserving much more, or keeping it while the page is encoded, leaves pages waiting.
                // (Not counting the fixed megabyte, which outweighs a small gray one.)
                assert!(live * 4 > (held - (1 << 20)) * 3, "{name}: only {live} of {held}");
                assert!(last * 5 < most * 4, "{name}: still {last} of {most}");
            }
        }
    }
}

#[test]
fn a_page_for_every_thread_resizes_on_its_own() {
    let threads = rayon::current_num_threads();
    let seen = |items: usize| rewrite::on_threads(&vec![(); items], |_| Ok(rayon::current_num_threads())).unwrap();
    assert!(seen(threads * 2).iter().all(|n| *n == 1));
    // Fewer leave threads free to share a resize.
    assert!(threads == 1 || seen(1) == [threads]);
}
