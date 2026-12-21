# `bench/garble-10x`: First-Principles 10x Fixer Prototypes & Profiler

Benchmarks and prototypes built to measure and hill-climb order-of-magnitude (10x+) improvements in RAM, CPU, and latency for Halftype's **Fix Typos As You Type** feature without modifying `Sources/`.

Results and methodology live in `../garble/results/2026-12-21-10x.md`.

## Files
- `arch_x.swift` — **Winner**: CPU Keyboard Candidate Generator + Single-Batch Fused Tree Scorer + Speculative Clean-Stretch Batching + Incremental Prefix KV Reuse. Runs on Gemma 4 E2B (zero extra model), `SmolLM2-135M`, or `Qwen3-0.6B-Base`, with optional `verify=<gemma.gguf>` mode.
- `profile.swift` — Exact apples-to-apples profiler wrapping the shipped `Sources/HalftypeEngine/Fixer.swift` + `Sources/HalftypeCore/Fix.swift` (measuring `phys_footprint`, `MTLDevice.currentAllocatedSize`, `getrusage`, `show_ms`, and per-stage time).
- `probe_llama.swift` — Microbenchmark isolating llama.cpp Metal RAM (`n_outputs_max`, `n_ubatch`, `n_seq_max`, `n_ctx`, Q8_0 KV) and per-batch latency on Apple Silicon.
- `diagnose.swift` — Checks Gemma 4 E2B vocabulary coverage (1-token vs multi-token words) on public TSV sets.

## Build & Run

Assumes `bench/garble/run.sh` has cached `llama.xcframework` in `~/Library/Caches/halftype-garble/`.

```bash
CACHE=~/Library/Caches/halftype-garble
LLAMA="$CACHE/0af08b303908/build-apple/llama.xcframework/macos-arm64_x86_64"
GEMMA="$HOME/Library/Application Support/Halftype/gemma-4-E2B.Q4_K_M.gguf"

# Compile winner (arch_x)
swiftc -O -swift-version 5 \
  -I "$LLAMA/Headers" -F "$LLAMA" -framework llama \
  -framework Metal -framework Accelerate -framework Foundation \
  -Xlinker -rpath -Xlinker "$LLAMA" \
  Sources/HalftypeCore/Fix.swift bench/garble-10x/arch_x.swift \
  -o "$CACHE/arch_x"

# Run on public odd.tsv (always wrap GPU benchmarks with heavy)
HEAVY_NO_QOS=1 HEAVY_WAIT=7200 heavy \
  "$CACHE/arch_x" "$GEMMA" beam=6 spec=6 defer=1 speclp=-9.5 maxtt=10 \
  levels=clean,fast,sloppy bench/garble/odd.tsv

# Run on private typed sessions (local only; never commit private text)
HEAVY_NO_QOS=1 HEAVY_WAIT=7200 heavy \
  "$CACHE/arch_x" "$GEMMA" beam=6 spec=6 defer=1 speclp=-9.5 maxtt=10 \
  ~/halftype-lab-private/garble/1797653395767.jsonl \
  ~/halftype-lab-private/garble/1797698590662.strict.jsonl
```
