#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Runs `swift test`. With only the Command Line Tools installed, the Swift Testing macro plugin
# is not found by default, so it is loaded explicitly. With Xcode selected, plain `swift test` works.
#
# ESCLOP_TEST_TIMEOUT=<seconds> adds a watchdog. When the tests outlive it, the script samples
# the stacks of the test process and kills it (only it: `swift test` then prints the output it
# was still holding and writes Swift Testing's event stream), names the tests that started and
# never finished, and exits 124. CI sets it so a hang fails in minutes, with names and stacks.
#
# --skip-build (swift test's own flag) runs what `swift build --build-tests` already built, instead
# of planning the build again. CI passes it after its build step.
set -eu
cd "$(dirname "$0")/.."
# Engine tests run whatever Binaries/esclop-engine holds: refuse one older than its sources.
# CI unpacks an engine built for these exact sources (cached by their hash), with older dates.
# ESCLOP_ALLOW_STALE_ENGINE=1 runs anyway.
if [ -f Binaries/esclop-engine ] && [ -z "${CI:-}" ] && [ "${ESCLOP_ALLOW_STALE_ENGINE:-}" != 1 ]; then
    # The sources CI's engine cache key hashes (.github/workflows/binaries.yml).
    newer="$(find engine/crates engine/Cargo.toml engine/Cargo.lock Scripts/build-engine.sh Scripts/build-libaom.sh \
        -type f -newer Binaries/esclop-engine | head -1)"
    if [ -n "$newer" ]; then
        echo "Binaries/esclop-engine is older than $newer. Run Scripts/build-engine.sh, or set ESCLOP_ALLOW_STALE_ENGINE=1." >&2
        exit 1
    fi
fi
# PNG folders that render tests of earlier runs left in the temporary folder; they write none
# now unless ESCLOP_RENDER_DIR names one. Remove this line once 0.2 has shipped.
find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'esclop-renders-*' -mmin +60 -exec rm -rf {} + 2>/dev/null || true
# Every test world leaves a folder in esclop-tests. This run has made none yet, so one an hour
# old is from an earlier run. Scripts/test-sweep-check.sh runs this line in a sandbox.
# ponytail: a test folder's date moves while its test writes, but fake-engine-* is written once
# per run: a run in another checkout still going after an hour loses its fake engine.
find "${TMPDIR:-/tmp}/esclop-tests" -mindepth 1 -maxdepth 1 -mmin +60 -exec rm -rf {} + 2>/dev/null || true
# Settings suites of test runs, in ~/Library/Preferences. Each test process lists those it makes
# (Tests/EsclopTestSupport); once it is gone, its files go. cfprefsd can write a removed file
# back for about ten seconds, so a list stays until a sweep finds none of its files.
# Only names a test makes are taken: dev.esclop.app is the real app's.
sweep_suites() {
    for list in "${TMPDIR:-/tmp}"/esclop-test-suites/*; do
        [ -f "$list" ] && ! kill -0 "$(basename "$list")" 2>/dev/null || continue
        found=
        while read -r suite; do
            case "$suite" in
                */*) continue ;;
                dev.esclop.tests.?*|dev.esclop.app-tests.?*|dev.esclop.support.?*) ;;
                *) continue ;;
            esac
            [ -f "$HOME/Library/Preferences/$suite.plist" ] || continue
            found=1
            rm -f "$HOME/Library/Preferences/$suite.plist"
        done < "$list"
        [ -n "$found" ] || rm -f "$list"
    done
}
sweep_suites
# After this run too, once cfprefsd has finished; in the background, so nobody waits for it.
if [ -z "${CI:-}" ]; then
    trap '(trap "" HUP; sleep 15; sweep_suites; sleep 15; sweep_suites) > /dev/null 2>&1 &' EXIT
fi
# The MCP conformance test drives the real `esclop mcp serve` binary over stdio.
case " $* " in
    *" --skip-build "*) ;;
    *) swift build --product esclop >&2 ;;
esac
ESCLOP_TEST_BINARY="$(swift build --show-bin-path)/esclop"
[ -x "$ESCLOP_TEST_BINARY" ] || { echo "test.sh: no $ESCLOP_TEST_BINARY; run \`swift build --build-tests\` before --skip-build" >&2; exit 1; }
export ESCLOP_TEST_BINARY
# The app's copy follows the system language; tests check the English base unless asked.
ESCLOP_LANGUAGE="${ESCLOP_LANGUAGE:-en}"
export ESCLOP_LANGUAGE
DEV_DIR="$(xcode-select -p)"
PLUGIN="$DEV_DIR/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
if [ -f "$PLUGIN" ] && ! [ -d "$DEV_DIR/../Applications" ]; then
    set -- -Xswiftc -load-plugin-library -Xswiftc "$PLUGIN" "$@"
fi
if [ -z "${ESCLOP_TEST_TIMEOUT:-}" ]; then
    swift test "$@"
    exit
fi

limit=$ESCLOP_TEST_TIMEOUT
work="$(mktemp -d)"
events="$work/events.jsonl"
# The process that runs the tests, under `swift test` (Swift Testing's helper or xctest).
runner='swiftpm-testing-helper|[.]xctest/'
swift test "$@" --event-stream-output-path "$events" --event-stream-version 0 &
pid=$!
start=
while kill -0 "$pid" 2>/dev/null; do
    # The clock starts once a test process is up, so the build inside `swift test` is not counted.
    if [ -z "$start" ] && pgrep -f "$runner" > /dev/null; then start=$(date +%s); fi
    if [ -n "$start" ] && [ $(( $(date +%s) - start )) -ge "$limit" ]; then
        for p in $(pgrep -f "$runner" || true); do
            echo "--- stacks of the test process $p, frames from this package and what they wait for:" >&2
            sample "$p" 2 -mayDie 2>/dev/null | sed -n '/^Call graph:/,/^Total number in stack/p' \
                | grep -E 'Thread_|[Ee]sclop|Tests[.]swift|Harness|Fakes|Support|[Pp]asteboard|xpc_|mach_msg|_wait' | cut -c1-220 | head -300 >&2 || true
        done
        pkill -9 -f "$runner" || true
        # `swift test` reports the crash, flushes the output and writes the event stream.
        waited=0
        while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt 30 ]; do sleep 1; waited=$((waited + 1)); done
        kill -9 "$pid" 2>/dev/null || true
        ids() { grep "\"kind\":\"$1\"" "$events" 2>/dev/null | sed -n 's/.*"testID":"\([^"]*\)".*/\1/p' | sed 's#\\/#/#g' | sort; }
        ids testStarted > "$work/started"
        ids testEnded > "$work/ended"
        echo "::error::tests still running after ${limit} s. Started and never finished:" >&2
        comm -23 "$work/started" "$work/ended" | sed 's/^/  /' >&2
        exit 124
    fi
    sleep 1
done
wait "$pid"
