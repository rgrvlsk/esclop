#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Date every Swift source by its content, for builds that start from a restored cache.

A checkout dates every file now, and SwiftPM rebuilds a file whose date differs from the last
build's, so a restored .build would compile everything again. Here the date comes from the file's
Git blob hash (56 bits of it): the same content always has the same date, and changed content
another one.

SwiftPM copies resources into the package's resource bundles and never takes one out, so a resource
deleted since the cached build would still be there: the restored bundles go, and the build makes
them again.
CI only (.github/workflows/ci.yml), before `swift build`, on a clean checkout.
"""
import glob
import os
import shutil
import subprocess

listing = subprocess.run(
    ["git", "ls-files", "-s", "-z", "--", "Package.swift", "Sources", "Tests"], check=True, capture_output=True
).stdout
for entry in filter(None, listing.split(b"\0")):
    meta, path = entry.split(b"\t", 1)
    mode, blob, _stage = meta.split()
    if mode.startswith(b"100"):  # regular files: no symlinks, no submodules
        seconds = 1_000_000_000 + int(blob[:7], 16)  # 2001 to 2010
        date = seconds * 1_000_000_000 + int(blob[7:14], 16)
        os.utime(path, ns=(date, date))

for bundle in glob.glob(".build/*/debug/esclop_*.bundle"):
    shutil.rmtree(bundle)
