# Changelog

All notable changes to esclop-pdf are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and versions follow
[Semantic Versioning](https://semver.org/).

## [Unreleased]

### Changed
- Images reserve the most their own path allocates instead of five decoded copies, so more
  scanned pages are recompressed at once. The output is the same.
- A JPEG 2000 page reserves what its decoder takes, and gives that back before it is encoded.
- With a page for every thread, each resizes on its own thread instead of a shared pool.
- JPEGs with more than 200 scans, and JPEG 2000 images cut into so many tiles or blocks that
  decoding them would take over 576 MB, are left as stored.
- After a quality that misses the fidelity gate by far, a draft encode rules out the next ones.

### Fixed
- The 16 GB limit on decoded data counts each image and stream once, by its decoded size: long
  colour scans were refused near 130 A4 pages at 300 dpi. Streams that fail to inflate count
  too, and page content counts for every page that shares it.
- Very long or narrow images, 1-bit ones downsampled and JPEG 2000 files with unusual tiles or
  blocks reserve what they allocate.

## [0.1.0]

The PDF engine of L'Esclop 0.1.1 as a library, with the same output.

### Added
- `optimise` and `optimise_with`: bytes in, `Outcome` out (`Rewritten { bytes, report }` or
  `Kept { reason, detail }`), one `Error` type with an `ErrorKind`.
- `Options` through `Options::builder()`: compression 0 to 100, `max_dpi`, `strip_metadata`,
  `memory_budget`.
- `Observer`: progress by `Stage` and cancellation.
- Images downsampled and re-encoded under a per-page and per-image SSIM gate; JPEG 2000, CCITT,
  16-bit, CMYK, indexed and masked images; TrueType and CFF font subsetting with glyph ids kept;
  inline images moved to objects; streams recompressed and deduplicated; object streams.
- Signed, Reader-extended and password-protected files, and encryption that cannot be written
  again, left as they are; other encrypted files encrypted again with the same keys.
- cargo-fuzz targets for the whole rewrite, the loader, the CFF and TrueType subsetters and
  inline-image extraction.
