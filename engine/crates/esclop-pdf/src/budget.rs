// SPDX-License-Identifier: MPL-2.0
//! Memory limits for one `pdf.optimise`, whatever the input: a file can declare a 600-megapixel
//! JPEG behind a small `/Width`, or a stream that inflates a thousandfold.
//!
//! - **Input**: files over `MAX_INPUT` are refused (`unsupported`).
//! - **One stream**: decoding a stream may hold at most `MAX_STREAM` bytes, and working on an
//!   image `MAX_IMAGE`; one that needs more is left exactly as stored.
//! - **In flight**: the streams recompressed in parallel hold at most `MAX_IN_FLIGHT` bytes
//!   between them (less for an input over 128 MB, down to 64 MB); a stream waits for room
//!   before it decodes. Each reserves the most its own path allocates (`held` measures that in
//!   the tests); one that needs more than all of it runs alone.
//! - **Decoded in total**: past `MAX_DECODED` (or 64 times the input) the operation is refused
//!   (`unsupported`). Every image counts what decoding it may give before it is tried, every
//!   other stream what it inflated to, whether that was of use or not.
//! - **Written**: the output may not pass `max_output` (twice the input plus 64 MB): the writer
//!   stops and the operation is refused (`unsupported`).
//! - **Held**: the objects lopdf parses (object streams included; a stream's stored bytes are not
//!   counted, they are the input's, held once) and the font programs decoded for subsetting stay
//!   in memory together; past the `Options` memory budget the file is left as it is. Object and cross-reference streams decode to at most `MAX_LOAD_STREAM`
//!   (the largest in the benchmark corpus is 12.4 MB): their objects parse into several times
//!   their size before the filter sees them.

use crate::Ctx;
use crate::error::{Failure, Result};
use lopdf::Object;
use std::io::Write;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Condvar, Mutex};

pub const MAX_INPUT: usize = 1 << 30;
pub const MAX_STREAM: usize = 384 << 20;
/// The most working on one image may allocate. More than `MAX_STREAM`, by which images are taken
/// (five times their samples): encoding one near that limit needs this much, and an A3 page
/// scanned in colour at 300 dpi already passes 384 MB.
pub const MAX_IMAGE: usize = 576 << 20;
pub const MAX_IN_FLIGHT: usize = 256 << 20;
pub const MAX_DECODED: u64 = 16 << 30;
pub const MAX_LOAD_STREAM: usize = 16 << 20;

/// What a document may still hold (the `Options` memory budget, `limit`), shared by the stages
/// that keep decoded data.
pub struct Held {
    used: AtomicUsize,
    limit: usize,
}

impl Held {
    pub fn new(used: usize, limit: usize) -> Self {
        Self { used: AtomicUsize::new(used), limit }
    }

    /// The most the document may hold.
    pub fn limit(&self) -> usize {
        self.limit
    }

    /// What is left.
    pub fn room(&self) -> usize {
        self.limit.saturating_sub(self.used.load(Ordering::Relaxed))
    }

    /// Takes `bytes` more; an error once the document would hold more than the limit.
    pub fn take(&self, bytes: usize) -> Result<()> {
        if self.used.fetch_add(bytes, Ordering::Relaxed).saturating_add(bytes) > self.limit {
            return Err(too_much(self.limit));
        }
        Ok(())
    }
}

pub fn too_much(limit: usize) -> Failure {
    Failure::left_as_is(
        crate::KeptReason::MemoryBudget,
        format!("rewriting this PDF would hold more than {} MB in memory", limit >> 20),
    )
}

thread_local! {
    /// Bytes the objects parsed so far by `load_filter` hold, on this thread's load, and the
    /// most they may.
    static LOADED: std::cell::Cell<(usize, usize)> = const { std::cell::Cell::new((0, usize::MAX)) };
}

/// Starts counting a load on this thread, which may hold `limit` bytes.
pub fn start_load(limit: usize) {
    LOADED.with(|l| l.set((0, limit)));
}

/// What the load counted: the bytes its objects hold, more than the limit when it stopped
/// keeping them.
pub fn loaded() -> usize {
    LOADED.with(|l| l.get().0)
}

/// lopdf's load filter: counts what each object holds and drops objects past the limit, so a
/// file whose object streams parse into gigabytes stops growing (the load is then refused).
/// lopdf ignores the returned object for top-level objects and keeps it for those of object
/// streams, which never hold streams.
pub fn load_filter(id: (u32, u16), o: &mut Object) -> Option<((u32, u16), Object)> {
    let (total, limit) = LOADED.with(|l| {
        let (t, limit) = l.get();
        let t = t.saturating_add(held(o, 0));
        l.set((t, limit));
        (t, limit)
    });
    if total > limit {
        return None;
    }
    Some((id, if matches!(o, Object::Stream(_)) { Object::Null } else { o.clone() }))
}

/// Counts what `o` holds into this thread's load.
pub fn count(o: &Object) {
    LOADED.with(|l| {
        let (t, limit) = l.get();
        l.set((t.saturating_add(held(o, 0)), limit));
    });
}

/// Roughly what an object holds in memory.
fn held(o: &Object, depth: usize) -> usize {
    const NODE: usize = std::mem::size_of::<Object>();
    if depth > 64 {
        return NODE;
    }
    NODE + match o {
        Object::String(s, _) | Object::Name(s) => s.len(),
        Object::Array(a) => a.iter().map(|o| held(o, depth + 1)).sum(),
        Object::Dictionary(d) => d.iter().map(|(k, v)| k.len() + 16 + held(v, depth + 1)).sum(),
        // The stored bytes are the input's (dropped once loaded): only the dictionary counts.
        Object::Stream(s) => s.dict.iter().map(|(k, v)| k.len() + 16 + held(v, depth + 1)).sum::<usize>(),
        _ => 0,
    }
}

pub fn max_output(input: usize) -> usize {
    input.saturating_mul(2).saturating_add(64 << 20)
}

pub struct Budget {
    /// `MAX_IN_FLIGHT`, less for a large input (whose streams are held already).
    max_in_flight: usize,
    /// `MAX_DECODED`, or 64 times the input when that is more (a 340 MB scanned book decodes
    /// 140 full pages).
    max_decoded: u64,
    in_flight: Mutex<usize>,
    room: Condvar,
    decoded: AtomicU64,
    exhausted: AtomicBool,
}

/// Bytes held until dropped.
pub struct Hold<'a> {
    budget: &'a Budget,
    bytes: usize,
}

impl Hold<'_> {
    /// Changes the hold to `bytes`: always when that is less, else if there is room now. It never
    /// waits: two holders waiting for each other's bytes would wait forever.
    pub fn resize(&mut self, bytes: usize) -> bool {
        let mut used = self.budget.in_flight.lock().unwrap_or_else(|e| e.into_inner());
        let others = *used - self.bytes;
        if bytes > self.bytes && others > 0 && others + bytes > self.budget.max_in_flight {
            return false;
        }
        *used = others + bytes;
        self.bytes = bytes;
        self.budget.room.notify_all();
        true
    }
}

impl Drop for Hold<'_> {
    fn drop(&mut self) {
        let mut used = self.budget.in_flight.lock().unwrap_or_else(|e| e.into_inner());
        *used -= self.bytes;
        self.budget.room.notify_all();
    }
}

impl Budget {
    /// For an input of `input` bytes.
    pub fn new(input: usize) -> Self {
        Self {
            max_in_flight: (384usize << 20).saturating_sub(input).clamp(64 << 20, MAX_IN_FLIGHT),
            max_decoded: MAX_DECODED.max(input as u64 * 64),
            in_flight: Mutex::new(0),
            room: Condvar::new(),
            decoded: AtomicU64::new(0),
            exhausted: AtomicBool::new(false),
        }
    }

    /// One with a pool of `max_in_flight` bytes.
    #[cfg(test)]
    pub fn with_pool(max_in_flight: usize) -> Self {
        Self { max_in_flight, ..Self::new(0) }
    }

    /// One that may decode `max_decoded` bytes in total.
    #[cfg(test)]
    pub fn with_total(max_decoded: u64) -> Self {
        Self { max_decoded, ..Self::new(0) }
    }

    /// Bytes held now; `None` while that is changing.
    #[cfg(test)]
    pub fn in_flight(&self) -> Option<usize> {
        self.in_flight.try_lock().ok().map(|n| *n)
    }

    /// Bytes counted so far.
    #[cfg(test)]
    pub fn decoded(&self) -> u64 {
        self.decoded.load(Ordering::Relaxed)
    }

    /// Whether the operation decoded more than `MAX_DECODED` (the one image error that stops
    /// the whole file; any other leaves that image as stored).
    pub fn exhausted(&self) -> bool {
        self.exhausted.load(Ordering::Relaxed)
    }

    /// Counts `bytes` of decoded data: an error when the operation has decoded too much in total.
    pub fn count(&self, bytes: usize) -> Result<()> {
        let total = self.decoded.fetch_add(bytes as u64, Ordering::Relaxed) + bytes as u64;
        if total > self.max_decoded {
            self.exhausted.store(true, Ordering::Relaxed);
            return Err(Failure::left_as_is(
                crate::KeptReason::MemoryBudget,
                format!("decoding this PDF needs more than {} GB", self.max_decoded >> 30),
            ));
        }
        Ok(())
    }

    /// Waits for room to allocate `bytes`; more than the pool has only while nothing else is held.
    /// Never call it on a thread that holds something: it could wait for itself.
    pub fn hold(&self, bytes: usize) -> Hold<'_> {
        let mut used = self.in_flight.lock().unwrap_or_else(|e| e.into_inner());
        while *used > 0 && *used + bytes > self.max_in_flight {
            used = self.room.wait(used).unwrap_or_else(|e| e.into_inner());
        }
        *used += bytes;
        Hold { budget: self, bytes }
    }
}

/// A buffered writer over `W` that fails past `limit` bytes, or once cancelled.
pub struct CappedWriter<'a, W: Write> {
    out: std::io::BufWriter<W>,
    written: usize,
    limit: usize,
    ctx: Ctx<'a>,
}

impl<'a, W: Write> CappedWriter<'a, W> {
    pub fn new(out: W, limit: usize, ctx: Ctx<'a>) -> Self {
        Self { out: std::io::BufWriter::with_capacity(1 << 20, out), written: 0, limit, ctx }
    }

    pub fn written(&self) -> usize {
        self.written
    }
}

impl CappedWriter<'_, std::fs::File> {
    /// Everything written, read back from the file.
    pub fn into_bytes(self) -> std::io::Result<Vec<u8>> {
        use std::io::{Read, Seek};
        let mut file = self.out.into_inner().map_err(|e| e.into_error())?;
        file.rewind()?;
        let mut out = Vec::with_capacity(self.written);
        file.read_to_end(&mut out)?;
        Ok(out)
    }
}

impl<W: Write> Write for CappedWriter<'_, W> {
    fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
        if self.written + data.len() > self.limit {
            return Err(std::io::Error::other("output limit reached"));
        }
        if self.ctx.is_cancelled() {
            return Err(std::io::Error::other("cancelled"));
        }
        self.out.write_all(data)?;
        self.written += data.len();
        Ok(data.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        self.out.flush()
    }
}

/// A load filter keeping every object but no stream's data: enough to count pages and read
/// the encryption. (lopdf keeps the returned object for those of object streams, which are
/// never streams, and the one it passed in for the others: see `load_filter`.)
pub fn drop_stream_data(id: (u32, u16), o: &mut Object) -> Option<((u32, u16), Object)> {
    if let Object::Stream(s) = o {
        // lopdf unpacks object streams after the filter has seen them: their data stays.
        // One byte, not none: lopdf reads an empty stream's data again from the file.
        if !matches!(s.dict.get(b"Type").and_then(|t| t.as_name()).ok(), Some(b"ObjStm" | b"XRef")) {
            s.content = vec![0];
        }
        return Some((id, Object::Null));
    }
    Some((id, o.clone()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn limits() {
        let b = Budget::new(0);
        // Over the pool: only alone.
        drop(b.hold(MAX_STREAM + 1));
        assert_eq!(b.in_flight(), Some(0));
        let mut w = CappedWriter::new(Vec::new(), 4, Ctx::silent());
        assert!(w.write_all(b"abcd").is_ok());
        assert!(w.write_all(b"e").is_err());
    }

    #[test]
    fn decoded_bytes_are_limited_whatever_is_held() {
        let page = 2480 * 3508 * 3;
        let b = Budget::new(0);
        let fits = MAX_DECODED as usize / page;
        for _ in 0..fits {
            let _hold = b.hold(page * 7);
            b.count(page).unwrap();
        }
        assert!(!b.exhausted());
        assert!(b.count(page).is_err() && b.exhausted());
        // An input large enough raises the limit to 64 times itself, no further.
        let large = Budget::new(MAX_INPUT);
        assert!(large.count(MAX_INPUT * 64).is_ok());
        assert!(large.count(1).is_err() && large.exhausted());
    }

    #[test]
    fn a_hold_grows_only_into_free_room() {
        let b = Budget::new(0);
        let mut a = b.hold(MAX_IN_FLIGHT / 2);
        let c = b.hold(MAX_IN_FLIGHT / 4);
        assert!(!a.resize(MAX_IN_FLIGHT));
        assert_eq!(b.in_flight(), Some(MAX_IN_FLIGHT / 4 * 3));
        assert!(a.resize(MAX_IN_FLIGHT / 4 * 3));
        drop(c);
        assert!(a.resize(MAX_STREAM));
        drop(a);
        assert_eq!(b.in_flight(), Some(0));
    }
}

#[cfg(test)]
mod load_tests {
    use super::*;
    use std::sync::Mutex;

    static THREADS: Mutex<Vec<std::thread::ThreadId>> = Mutex::new(Vec::new());

    fn recording(id: (u32, u16), o: &mut Object) -> Option<((u32, u16), Object)> {
        THREADS.lock().unwrap().push(std::thread::current().id());
        load_filter(id, o)
    }

    /// `LOADED` is thread-local: it only adds up while lopdf calls the filter on the loading
    /// thread, which it does as long as its `rayon` feature is off (with it, a file over 16
    /// entries or 1 MB is parsed on rayon's pool). This fails if that ever changes.
    #[test]
    fn lopdf_loads_on_the_calling_thread() {
        let mut objs = crate::rewrite::tests::one_page("<< >>", b"q Q");
        for i in 0..2000 {
            objs.push(crate::rewrite::tests::obj(&format!("<< /N {i} /Pad ({}) >>", "x".repeat(600))));
        }
        let pdf = crate::rewrite::tests::build(&objs);
        assert!(pdf.len() > 1 << 20 && objs.len() > 16, "big enough for a parallel load");
        THREADS.lock().unwrap().clear();
        start_load(usize::MAX);
        let options = lopdf::LoadOptions { filter: Some(recording), ..Default::default() };
        let doc = lopdf::Document::load_mem_with_options(&pdf, options).unwrap();
        let me = std::thread::current().id();
        let threads = THREADS.lock().unwrap();
        assert!(threads.len() >= objs.len(), "the filter saw {} of {} objects", threads.len(), objs.len());
        assert!(threads.iter().all(|t| *t == me), "lopdf called the load filter from another thread");
        // And the count saw every object.
        let expected: usize = doc.objects.values().map(|o| held(o, 0)).sum();
        assert!(loaded() >= expected, "{} < {expected}", loaded());
    }
}
