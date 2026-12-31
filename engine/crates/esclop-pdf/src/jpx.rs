// SPDX-License-Identifier: MPL-2.0
//! What decoding a JPEG 2000 file allocates besides pixels. The decoder (hayro-jpeg2000) builds
//! records for every tile, code block, precinct and layer the headers describe, so 200 bytes can
//! ask for gigabytes. The headers are read here as it reads them, before it is called.

/// The most components a file may have: no image kept as gray or RGB has more.
const MAX_COMPONENTS: usize = 4;

/// The most ways of cutting up a component that one file may use. Encoders write one, or one a
/// component; every tile may name its own, so without a limit the list grows with the file.
const MAX_STYLES: usize = 64;

/// Largest sizes of the decoder's records, in bytes.
const TILE: u64 = 256;
const COMPONENT: u64 = 320;
const TILE_PART: u64 = 384;
const CODE_BLOCK: u64 = 72;
const LAYER: u64 = 24;
const PRECINCT: u64 = 72;
const TAG_NODE: u64 = 48;
const SEGMENT: u64 = 32;
/// A packet in a list of them, and in the set that a change of order needs.
const PACKET: u64 = 40;
/// A vector that doubles holds up to twice its length, and its old self while it moves.
const GROWTH: u64 = 3;

/// See the module's comment.
#[derive(Default)]
pub struct Bookkeeping {
    /// Held at once.
    pub bytes: u64,
    /// Written in all: the records of one tile are built again for the next.
    pub work: u64,
    components: usize,
    /// Components a palette is resolved to, beside those stored.
    mapped: usize,
    palette: bool,
    /// Whether a `cdef` box has the components sorted, which copies them.
    reordered: bool,
}

/// A big-endian reader that ends where the data does.
#[derive(Clone, Copy)]
struct Reader<'a> {
    data: &'a [u8],
    at: usize,
}

impl<'a> Reader<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self { data, at: 0 }
    }

    fn number(&mut self, bytes: usize) -> Option<u64> {
        let b = self.data.get(self.at..self.at.checked_add(bytes)?)?;
        self.at += bytes;
        Some(b.iter().fold(0, |n, b| n << 8 | u64::from(*b)))
    }

    fn skip(&mut self, bytes: u64) -> Option<()> {
        let to = self.at.checked_add(usize::try_from(bytes).ok()?)?;
        self.data.get(self.at..to)?;
        self.at = to;
        Some(())
    }

    fn marker(&self) -> Option<u8> {
        match self.data.get(self.at..self.at + 2)? {
            [0xFF, code] => Some(*code),
            _ => None,
        }
    }

    /// The next box: its type and contents, cut short where the file is.
    fn next_box(&mut self) -> Option<([u8; 4], &'a [u8])> {
        let length = self.number(4)?;
        let kind = (self.number(4)? as u32).to_be_bytes();
        let rest = &self.data[self.at..];
        let length = match length {
            0 => rest.len() as u64,
            1 => self.number(8)?.checked_sub(16)?,
            n => n.checked_sub(8)?,
        };
        let rest = &self.data[self.at..];
        let body = &rest[..rest.len().min(usize::try_from(length).unwrap_or(usize::MAX))];
        self.at += body.len();
        Some((kind, body))
    }
}

/// How a component is cut up. Sides are exponents of two.
#[derive(PartialEq)]
struct Style {
    levels: u32,
    block: (u32, u32),
    /// By resolution.
    precincts: Vec<(u32, u32)>,
}

/// What the markers of a codestream say about how it is cut up: the worst of each.
#[derive(Default)]
struct Coding {
    /// Each once, and at most [`MAX_STYLES`].
    styles: Vec<Style>,
    /// There were more: the file is refused.
    too_many: bool,
    layers: u64,
    steps: u64,
    order_changes: u64,
    /// Coding passes that end a segment each.
    terminated: bool,
    parts: u64,
}

impl Coding {
    fn style(&mut self, r: &mut Reader, own_precincts: bool) -> Option<()> {
        let levels = r.number(1)? as u32;
        let (w, h) = (r.number(1)? as u32 + 2, r.number(1)? as u32 + 2);
        let flags = r.number(1)?;
        r.skip(1)?;
        if levels > 32 || w > 10 || h > 10 {
            return None;
        }
        let mut precincts = vec![(15, 15); levels as usize + 1];
        if own_precincts {
            for p in &mut precincts {
                let b = r.number(1)? as u32;
                *p = (b & 15, b >> 4);
            }
        }
        self.terminated |= flags & 0b101 != 0;
        let style = Style { levels, block: (w, h), precincts };
        if !self.styles.contains(&style) {
            if self.styles.len() == MAX_STYLES {
                self.too_many = true;
                return None;
            }
            self.styles.push(style);
        }
        Some(())
    }

    /// Reads one marker segment of a header; `None` where the decoder gives up.
    fn segment(&mut self, r: &mut Reader, code: u8) -> Option<()> {
        r.skip(2)?;
        // Markers without parameters.
        if matches!(code, 0x30..=0x3F) {
            return Some(());
        }
        let start = *r;
        let length = r.number(2)?;
        match code {
            0x52 => {
                let flags = r.number(1)?;
                r.skip(1)?;
                self.layers = self.layers.max(r.number(2)?);
                r.skip(1)?;
                self.style(r, flags & 1 != 0)
            }
            0x53 => {
                r.skip(1)?;
                let flags = r.number(1)?;
                self.style(r, flags & 1 != 0)
            }
            0x5C | 0x5D => {
                let of = u64::from(code == 0x5D);
                r.skip(of)?;
                let style = r.number(1)? & 0x1F;
                let listed = length.checked_sub(3 + of)?;
                self.steps = self.steps.max(listed);
                r.skip(match style {
                    0 => listed,
                    1 => 2,
                    2 => listed / 2 * 2,
                    _ => return None,
                })
            }
            0x5E => r.skip(3),
            0x5F => {
                self.order_changes += length / 7;
                *r = start;
                r.skip(length.max(2))
            }
            0x55 | 0x58 | 0x60 | 0x61 | 0x63 | 0x64 => {
                *r = start;
                r.skip(length.max(2))
            }
            _ => None,
        }
    }

    /// Reads a tile-part, header and data; `None` where the decoder gives up.
    fn tile_part(&mut self, r: &mut Reader) -> Option<()> {
        r.skip(6)?;
        let length = r.number(4)?;
        r.skip(2)?;
        self.parts += 1;
        let start = r.at as u64;
        let length = if length == 0 { r.data.len() as u64 - start } else { length.checked_sub(12)? };
        loop {
            if r.at as u64 - start >= length {
                return Some(());
            }
            match r.marker() {
                None => return Some(()),
                Some(0x93) => {
                    r.skip(2)?;
                    break;
                }
                Some(0xD9) => break,
                Some(code) => self.segment(r, code)?,
            }
        }
        let Some(rest) = length.checked_sub(r.at as u64 - start) else { return Some(()) };
        if r.skip(rest).is_none() {
            r.at = r.data.len();
        }
        Some(())
    }
}

/// `None` for a file the decoder refuses, or with more components than any image kept here.
fn codestream(data: &[u8]) -> Option<Bookkeeping> {
    let mut r = Reader::new(data);
    if r.number(4)? != 0xFF4F_FF51 {
        return None;
    }
    r.skip(4)?;
    let mut n = [0; 8];
    for n in &mut n {
        *n = r.number(4)?;
    }
    let [w, h, _, _, tile_w, tile_h, tile_x, tile_y] = n;
    let components = r.number(2)?;
    if tile_w == 0 || tile_h == 0 || tile_x >= w || tile_y >= h || !(1..=MAX_COMPONENTS as u64).contains(&components) {
        return None;
    }
    r.skip(3 * components)?;
    let mut coding = Coding::default();
    while r.marker()? != 0x90 {
        let code = r.marker()?;
        coding.segment(&mut r, code)?;
    }
    while r.marker() == Some(0x90) && coding.tile_part(&mut r).is_some() {}
    if coding.too_many {
        return None;
    }

    let tiles = (w - tile_x).div_ceil(tile_w).saturating_mul((h - tile_y).div_ceil(tile_h));
    let (tile_w, tile_h) = (tile_w.min(w), tile_h.min(h));
    let (mut blocks, mut precincts) = (0u64, 0u64);
    for Style { levels, block, precincts: sizes } in &coding.styles {
        let (mut b, mut p) = (0u64, 0u64);
        for (i, (pw, ph)) in sizes.iter().enumerate() {
            let below = levels - i as u32;
            // (`+ 2`: a grid of blocks need not start where the tile does.)
            let along = |side: u64, by: u32| (side >> by.min(63)) + 2;
            let bands = if i == 0 { 1 } else { 3 };
            let half = u32::from(i > 0);
            let band = |side: u64, by: u32| along(along(side, below + half), by);
            p = p.saturating_add(
                bands * along(along(tile_w, below), *pw).saturating_mul(along(along(tile_h, below), *ph)),
            );
            let (bw, bh) = (block.0.min(pw.saturating_sub(half)), block.1.min(ph.saturating_sub(half)));
            b = b.saturating_add(bands * band(tile_w, bw).saturating_mul(band(tile_h, bh)));
        }
        blocks = blocks.max(b.saturating_mul(components));
        precincts = precincts.max(p.saturating_mul(components));
    }
    // Two tag trees a precinct, of at most twice their leaves and one node a level.
    let layers = coding.layers;
    let of_block = CODE_BLOCK + LAYER * layers + 4 * TAG_NODE;
    let sets = if coding.order_changes > 0 { layers } else { 0 };
    let of_precinct = PRECINCT + 4 * TAG_NODE + PACKET * (coding.order_changes.max(1) + sets);
    // A segment takes five bits of the file at least, three where every pass ends one.
    let stored = data.len() as u64;
    let segments = if coding.terminated {
        (stored * 3).min(blocks.saturating_mul(94))
    } else {
        (stored * 2).min(blocks.saturating_mul(layers))
    };
    let tile = (blocks.saturating_mul(of_block))
        .saturating_add(precincts.saturating_mul(of_precinct))
        .saturating_add(segments * SEGMENT)
        .saturating_mul(GROWTH);
    let component = components * (COMPONENT + 4 * coding.steps);
    let lists = tiles.saturating_mul(TILE + component).saturating_add(coding.parts * TILE_PART + 6 * component);
    Some(Bookkeeping {
        bytes: tile.saturating_add(lists),
        work: tile.saturating_mul(tiles).saturating_add(lists),
        components: components as usize,
        ..Default::default()
    })
}

impl Bookkeeping {
    /// Of the JPEG 2000 file `data`: a codestream, or boxes around one.
    pub fn of(data: &[u8]) -> Option<Self> {
        if data.starts_with(&[0xFF, 0x4F]) {
            return codestream(data);
        }
        let mut found: Option<Self> = None;
        let (mut mapped, mut columns, mut palette, mut reordered) = (0, 0, false, false);
        let mut r = Reader::new(data);
        while let Some((kind, body)) = r.next_box() {
            match &kind {
                // The decoder reads every codestream and decodes the last.
                b"jp2c" => {
                    let one = codestream(body)?;
                    found = Some(match found {
                        Some(f) if f.bytes > one.bytes => f,
                        _ => one,
                    });
                }
                b"jp2h" => {
                    let mut r = Reader::new(body);
                    while let Some((kind, body)) = r.next_box() {
                        match &kind {
                            b"cdef" => reordered = true,
                            b"cmap" => mapped = mapped.max(body.len() / 4),
                            b"pclr" => {
                                palette = true;
                                columns = columns.max(body.get(2).map_or(0, |n| usize::from(*n)));
                            }
                            _ => {}
                        }
                    }
                }
                _ => {}
            }
        }
        let mapped = if palette { mapped.max(columns) } else { 0 };
        found.map(|f| Self { mapped, palette, reordered, ..f })
    }

    /// The most reading the headers of a file of `stored` bytes allocates.
    pub fn to_open(&self, stored: usize) -> usize {
        stored * if self.palette { 20 } else { 4 } + (1 << 20)
    }

    /// The most decoding it at `w` x `h` allocates: 32-bit samples of every component, one
    /// component's coefficients, wavelet output and scratch, the 8-bit samples, and the records.
    pub fn to_decode(&self, w: u32, h: u32, stored: usize) -> usize {
        let (w, h) = (u64::from(w), u64::from(h));
        let area = w * h;
        let planes = (self.components + self.mapped) as u64 * if self.reordered { 2 } else { 1 };
        let wavelet = area + (w + 1) * (h + 1) + (w / 2 + 2) * (h / 2 + 2);
        let bytes = 4 * (area.saturating_mul(planes) + wavelet) + area * self.components.max(self.mapped) as u64;
        usize::try_from(bytes.saturating_add(self.bytes)).unwrap_or(usize::MAX).saturating_add(self.to_open(stored))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A codestream whose one tile-part has a `COC` marker for each of `blocks`.
    fn with_styles(blocks: impl Iterator<Item = (u8, u8)>) -> Vec<u8> {
        let mut data = b"\xFF\x4F\xFF\x51\0\x29\0\0".to_vec();
        for n in [64u32, 64, 0, 0, 64, 64, 0, 0] {
            data.extend(n.to_be_bytes());
        }
        data.extend(b"\0\x01\x07\x01\x01\xFF\x52\0\x0C\0\0\0\x01\0\x05\x04\x04\0\x01");
        data.extend(b"\xFF\x90\0\x0A\0\0\0\0\0\0\0\x01");
        for (levels, block) in blocks {
            data.extend([0xFF, 0x53, 0, 9, 0, 0, levels, block, 4, 0, 1]);
        }
        data.extend(b"\xFF\x93\0\0\xFF\xD9");
        data
    }

    #[test]
    fn the_list_of_styles_does_not_grow_with_the_file() {
        let different = |n: usize| (0..n).map(|i| ((i / 8) as u8, (i % 8) as u8));
        let repeated = with_styles(different(20).cycle().take(200_000));
        assert!(Bookkeeping::of(&repeated).is_some(), "the same few, however often");
        assert!(Bookkeeping::of(&with_styles(different(MAX_STYLES - 1))).is_some());
        assert!(
            Bookkeeping::of(&with_styles(different(MAX_STYLES + 1))).is_none(),
            "refused, not measured without the rest"
        );
    }
}
