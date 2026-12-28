# Acceptance: two versions, the same real files

Runs two checkouts of L'Esclop over public photos, scans and animations, compares what they
made, and prints pass or fail per check. Exit code 1 when anything failed.

```
Scripts/acceptance/fetch.py inputs                 # about 2 GB, listed in manifest.json with licence and SHA-256
Scripts/acceptance/accept.py <before> <candidate> inputs out
```

`<before>` and `<candidate>` are checkouts, each with its own `Binaries/` (`Scripts/build-engine.sh`
in each: the engine is part of what is compared). Xcode is needed for the app's sources.
Every check of every file is in `out/results-*.tsv`; the files made stay in `out/`.

| Section | What it asks |
|---|---|
| `crop` | Same region and size, upright, colours, SSIM and PSNR against the source, metadata kept or gone, frames and duration |
| `fit` | JPEG and WebP under 100 KB to 2 MB: never over, still fits, quality, decodes in ImageIO, ffmpeg, and djpeg or dwebp |
| `pdf` | Four settings: byte-identical, every page against the source in PDFKit, memory, a time limit |
| `pdfrepeat` | The largest scans and a JPEG 2000 book, five times each |
| `pdfspeed` | Only when asked for: every scan at every setting, five runs each, to find one that got slower |
| `watch` | Screenshots landing in a watched folder: alone, close together, replaced, edited, slow, 5K, and `screencapture` itself |
| `batch` | The batch window over 1, 50 and 1,000 files: pause, close, reopen, retry, restore, figures against the disk |
| `speed` | Medians of a typical case per change, one version at a time |

`--only crop,fit` runs some sections, `--no-build` keeps the probes of an earlier run and
`--files scan-02,photo-61` limits the inputs.
`--reuse` judges again what an earlier run made.

`Probe.swift` is built into each version (through a package of links, so the checkout is not
changed) and only reports. `Measure.swift` judges files with Apple's decoders and knows nothing of
L'Esclop. `accept.py` holds the rules. A `note` is a difference that is no fault by itself.

Runs are isolated: each has its own `ESCLOP_SUPPORT_DIR` and temporary folder, the watched folder
is made for the test, and the screenshot folder is given to that process alone. Screenshots are
taken of the probe's own window, never of the screen; `screencapture` needs the screen recording
permission of the terminal. Windows of the test appear for a moment.

Optional tools: `exiftool` (all orientations), `gs` (fax-coded and grey scans), `djpeg` and `dwebp`,
and an `ffmpeg` on the PATH that reads WebP (the bundled one does not).
