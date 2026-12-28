# Contributing

## Build
`make help` lists the common targets; each is a thin wrapper around the commands below.
```
swift build                 # make build: CLI and libraries; includes the app when enabled
Scripts/test.sh             # make test: swift test, with a workaround for Command Line Tools only
ESCLOP_TEST_TIMEOUT=300 Scripts/test.sh   # as CI: a hang fails with the unfinished tests and stacks
Scripts/build-tools.sh      # make tools: ffmpeg, gs, gifsicle from pinned source into Binaries/ (not committed)
Scripts/build-engine.sh     # make engine: esclop-engine, universal, into Binaries/
Scripts/bundle-app.sh       # make bundle: dist/L'Esclop.app (needs Xcode for the app target)
Scripts/licence-gate.sh Binaries   # make gate: every bundled Mach-O has a licence record
Scripts/package-release.sh --dry-run   # make release-dry-run: every release artefact into dist/
```
The app's tests open real windows, which stay behind the desktop picture
(`Tests/BackgroundWindows`). `ESCLOP_SHOW_TEST_WINDOWS=1 Scripts/test.sh --filter <test>` shows them.

Record user-visible changes under `## [Unreleased]` in `CHANGELOG.md`.

To look at the running app without the screen recording permission, start it with
`ESCLOP_SNAPSHOT_DIR` set (`open -n --env ESCLOP_SNAPSHOT_DIR=/tmp/shots "dist/L'Esclop.app"`)
and post the distributed notification `dev.esclop.snapshot` with a label as its object: the app
writes each of its visible windows to `<label>-<n>-<kind>.png` and their frames to `<label>.json`
(`Sources/EsclopAppKit/Debug/WindowSnapshots.swift`). `ESCLOP_APPEARANCE=dark` and
`ESCLOP_LANGUAGE=ca` switch the appearance and the language for the app alone.

## Rules for every change
1. GPL-3.0-or-later. New source files include an SPDX header in the language's comment syntax,
   for example `// SPDX-License-Identifier: GPL-3.0-or-later` in Swift.
   The standalone PDF crate and its fuzz targets under `engine/crates/esclop-pdf/` use
   `SPDX-License-Identifier: MPL-2.0`. The app and engine adapter remain GPL-3.0-or-later.
2. Code derived from Clop keeps its copyright and gets a header naming the source file and the
   changes, and an entry in `docs/ATTRIBUTION.md`. Clop's name, bundle id, icon, images,
   website text and keys are never copied.
3. No personal data in the repository: no home paths, user names, emails, hostnames, device
   names, API keys or screenshots that show them. Use `~` or `$HOME` in docs and fixtures.
   Use your public GitHub handle and GitHub-provided `noreply` email for commits. Run
   `python3 Scripts/privacy-check.py` and `gitleaks git --redact` before pushing.
4. Tests for logic (parsers, size math, settings, IPC payloads). Fixtures are tiny generated
   files, never personal media.
5. `swift build` and `swift test` pass before a PR. UI changes include screenshots in light
   and dark appearance with any personal data cropped out.
6. Tests never assert speed. A timeout catches a hang (`eventually` waits up to 60 s) and a
   wall-clock bound keeps a wide margin, because CI runners are slow and shared. A suite that
   renders views (`ImageRenderer`) is named `…RenderTests`: it holds the main actor for seconds
   on a runner without a GPU, so CI runs those suites in a step of their own.
6. Module dependencies only point downward (see `docs/ARCHITECTURE.md`). Changes to
   `Sources/EsclopCore/Contracts.swift` are additive unless maintainers agree on a migration.
7. Commit messages: imperative subject under 72 characters, body says why.
