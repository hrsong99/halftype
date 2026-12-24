#!/bin/bash
# Builds main.swift and the app's Fixer.swift against the llama.cpp Package.swift pins, fetches the public sentences, and runs each model in turn.
#   bench/garble/run.sh dev|test|<typed.jsonl> [model.gguf ...] [-- key=value ...]     RUN_PREFIX: a one-model-at-a-time lock wrapper
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; repo="$(git -C "$here" rev-parse --show-toplevel)"
work="${GARBLE_WORK:-$HOME/Library/Caches/halftype-garble}"; mkdir -p "$work"
url="$(grep -o 'https://[^"]*xcframework.zip' "$repo/Package.swift")"; sum="$(grep -A1 "$url" "$repo/Package.swift" | grep -o 'checksum: "[^"]*' | cut -d'"' -f2)"
fw="$work/${sum:0:12}/build-apple/llama.xcframework/macos-arm64_x86_64"
if [ ! -d "$fw" ]; then
    curl -fsSL -o "$work/llama.zip" "$url"; echo "$sum  $work/llama.zip" | shasum -a 256 -c -
    unzip -q "$work/llama.zip" -d "$work/${sum:0:12}"; rm "$work/llama.zip"
fi
if [ ! -f "$work/test.tsv" ]; then
    curl -fsSL -o "$work/tm1.json" "$(grep -o 'https://[^"]*self-dialogs.json' "$repo/bench/compare/text.py")"
    python3 -I "$here/text.py" "$work/tm1.json" "$work"
fi
swiftc -O -swift-version 5 -F "$fw" -framework llama -Xlinker -rpath -Xlinker "$fw" "$repo/Sources/HalftypeEngine/Fixer.swift" "$repo/Sources/HalftypeCore/Fix.swift" "$here/main.swift" -o "$work/garble"
[ -n "${BUILD_ONLY:-}" ] && exit 0
case "$1" in *.jsonl) set="$1";; *) set="$work/$1.tsv";; esac; shift; models=()
while [ $# -gt 0 ] && [ "$1" != -- ]; do models+=("$1"); shift; done; [ $# -gt 0 ] && shift
app="$HOME/Library/Application Support/Halftype"
[ ${#models[@]} -gt 0 ] || models=("$app/SmolLM2-135M.Q4_K_M.gguf" "$app/kanana-1.5-2.1b-base.Q4_K_M.gguf" "$app/gemma-4-E2B.Q4_K_M.gguf")
for m in "${models[@]}"; do ${RUN_PREFIX:-} "$work/garble" "$m" "$set" "$@"; done
