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
    }
    THREAD.store(me, Ordering::Relaxed);
}

/// The live bytes and the reservation where they came closest while `f` ran.
fn tightest<T>(budget: &Budget, f: impl FnOnce() -> T) -> (T, usize, usize) {
    unsafe {
        SEEN = Some(Seen { budget, sizes: HashMap::new(), live: 0, tightest: None });
        malloc_logger = Some(log);
    }
    THREAD.store(unsafe { libc::pthread_self() } as usize, Ordering::Relaxed);
    let r = f();
    THREAD.store(0, Ordering::Relaxed);
    let seen = &raw mut SEEN;
    let (live, held) = unsafe { (*seen).take() }.and_then(|s| s.tightest).unwrap_or((usize::MAX, 0));
    (r, live, held)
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
