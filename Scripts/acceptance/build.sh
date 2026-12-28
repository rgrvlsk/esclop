#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Builds the probe against one checkout of L'Esclop, without changing the checkout: a package of
# links to its sources, plus the probe, is made in <work>.
#
# usage: build.sh <checkout> <work>      -> <work>/probe, <work>/measure
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
checkout="$(cd "$1" && pwd)"
mkdir -p "$2/package/Sources/AcceptanceProbe"
work="$(cd "$2" && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

cd "$work/package"
for folder in "$checkout"/Sources/*; do ln -sfn "$folder" "Sources/$(basename "$folder")"; done
ln -sfn "$checkout/Tests" Tests
cp "$checkout/Package.resolved" Package.resolved
cp "$here/Probe.swift" Sources/AcceptanceProbe/Probe.swift
# Before the loop that turns strict concurrency on: the probe is not held to it.
cp "$checkout/Package.swift" Package.swift
cat >> Package.swift <<'SWIFT'

package.targets.append(.executableTarget(
    name: "AcceptanceProbe",
    dependencies: ["EsclopAppKit", "EsclopCore", "EsclopIPC", "EsclopMCP", "EsclopOptimisers", "EsclopPipelines"]
))
SWIFT
figures=
[ -f "$checkout/Sources/EsclopAppKit/Batch/BatchFigures.swift" ] && figures="-Xswiftc -DHAS_FIGURES"
# -enable-testing: the probe reads what the tests read. The code is optimised as in a release.
# shellcheck disable=SC2086
nice -n 10 swift build -c release --product AcceptanceProbe -Xswiftc -enable-testing $figures >&2
bin="$(swift build -c release --show-bin-path)"
ln -sfn "$bin/AcceptanceProbe" "$work/probe"
nice -n 10 swiftc -O "$here/Measure.swift" -o "$work/measure"
echo "$work/probe"
