#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Runs Scripts/test.sh's two sweeps in a sandbox. In $TMPDIR/esclop-tests a folder older than an
# hour goes; a fresh one (the current run's), esclop-tests itself and folders beside it stay. In
# ~/Library/Preferences the suites a finished test process listed go; a running one's, those
# nobody listed and the app's own settings stay.
set -eu
cd "$(dirname "$0")/.."
sweep="$(grep -E '^find .*/esclop-tests"' Scripts/test.sh)"
[ -n "$sweep" ] || { echo "test-sweep-check: no esclop-tests sweep in Scripts/test.sh" >&2; exit 1; }
sandbox="$(mktemp -d "${TMPDIR:-/tmp}/test-sweep-check.XXXXXX")"
trap 'rm -rf "$sandbox"' EXIT
mkdir -p "$sandbox/esclop-tests/old-run/inner" "$sandbox/esclop-tests/this-run" "$sandbox/neighbour"
# Old dates after the children exist, so a sweep without -mindepth 1 would take the parent.
touch -t 202001010000 "$sandbox/esclop-tests/old-run" "$sandbox/esclop-tests" "$sandbox/neighbour"
TMPDIR="$sandbox" sh -c "$sweep"
failed=0
check() { if [ "$1" "$2" ]; then :; else echo "test-sweep-check: expected $1 $2" >&2; failed=1; fi; }
[ ! -e "$sandbox/esclop-tests/old-run" ] || { echo "test-sweep-check: the old folder stayed" >&2; failed=1; }
check -d "$sandbox/esclop-tests/this-run"
check -d "$sandbox/esclop-tests"
check -d "$sandbox/neighbour"

suites="$(sed -n '/^sweep_suites() {/,/^}/p' Scripts/test.sh)"
[ -n "$suites" ] || { echo "test-sweep-check: no sweep_suites in Scripts/test.sh" >&2; exit 1; }
prefs="$sandbox/account/Library/Preferences"
lists="$sandbox/esclop-test-suites"
mkdir -p "$prefs" "$lists"
for suite in dev.esclop.tests.done dev.esclop.app-tests.done dev.esclop.support.done dev.esclop.tests.running \
    dev.esclop.support.unlisted dev.esclop.app; do : > "$prefs/$suite.plist"; done
: > "$sandbox/account/Library/outside.plist"
sh -c : & gone=$!
wait "$gone"
printf '%s\n' dev.esclop.tests.done dev.esclop.app-tests.done dev.esclop.support.done dev.esclop.app \
    dev.esclop.tests.x/../../outside > "$lists/$gone"
echo dev.esclop.tests.running > "$lists/$$"
sweep_suites() { HOME="$sandbox/account" TMPDIR="$sandbox" sh -euc "$suites
sweep_suites"; }
sweep_suites
left="$(ls "$prefs" | tr '\n' ' ')"
expected="dev.esclop.app.plist dev.esclop.support.unlisted.plist dev.esclop.tests.running.plist "
[ "$left" = "$expected" ] || { echo "test-sweep-check: left $left" >&2; failed=1; }
check -f "$sandbox/account/Library/outside.plist"
check -f "$lists/$gone" # until a sweep finds nothing: a file can come back
sweep_suites
[ ! -e "$lists/$gone" ] || { echo "test-sweep-check: the finished list stayed" >&2; failed=1; }
check -f "$lists/$$"
[ "$failed" = 0 ] && echo "test-sweep-check: passed"
exit "$failed"
