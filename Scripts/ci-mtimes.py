#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Date every Swift source by its content, for builds that start from a restored cache.

A checkout dates every file now, and SwiftPM rebuilds a file whose date differs from the last
build's, so a restored .build would compile everything again. Here the date comes from the file's
Git blob hash: the same content always has the same date, and changed content a different one.
CI only (.github/workflows/ci.yml), before `swift build`, on a clean checkout.
"""
import os
import subprocess

listing = subprocess.run(
    ["git", "ls-files", "-s", "-z", "--", "Package.swift", "Sources", "Tests"], check=True, capture_output=True
).stdout
for entry in filter(None, listing.split(b"\0")):
    meta, path = entry.split(b"\t", 1)
    mode, blob, _stage = meta.split()
    if mode.startswith(b"100"):  # regular files: no symlinks, no submodules
        date = 1_000_000_000 + int(blob[:7], 16)  # seconds, 2001 to 2010
        os.utime(path, (date, date))
