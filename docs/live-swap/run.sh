#!/bin/bash
# The swap against real Chromium editors (README.md). TAKES THE KEYBOARD AND THE FRONT WINDOW for up to a minute and a half: ask the user first, every time.
# Builds before it opens anything, stops at the first case that fails, and always quits its browser and brings back the app that was in front.
set -euo pipefail
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
swift build --build-tests --disable-keychain
was="$(lsappinfo info -only bundlepath "$(lsappinfo front)" | sed -n 's/.*="\(.*\)"/\1/p')"
dir="$(mktemp -d)"; pid=""
finish() { [ -z "$pid" ] || kill "$pid" 2>/dev/null || true; [ -z "$was" ] || open "$was"; sleep 1; rm -rf "$dir"; }
trap finish EXIT INT TERM
open -n -a "ego lite" --args --user-data-dir="$dir" --no-first-run --app="file://$PWD/docs/live-swap/page.html"
for _ in $(seq 50); do
    pid="$(ps -axo pid=,command= | awk -v d="$dir" 'index($0, "MacOS/ego lite") && index($0, d) && !/Helper/ && !/awk/ && !n++ {print $1}')"
    [ -n "$pid" ] && break; sleep 0.1
done
[ -n "$pid" ] || { echo "the browser didn't start"; exit 1; }
HALFTYPE_SWAP_PID="$pid" perl -e 'alarm($ENV{HALFTYPE_SWAP_SECONDS} || 90); exec @ARGV' swift test --skip-build --disable-keychain --filter SwapLive
