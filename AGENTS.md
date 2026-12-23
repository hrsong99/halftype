# Halftype (formerly Itda): what a future agent must know

A menu-bar Mac app: inline Korean and English suggestions from a local model. Read `docs/how-it-works.md` first.

## Must not break
- **No private text, ever.** Nothing from anyone's messages goes in this repo: not tests, docs, commit messages or screenshots. Test strings are invented, and benchmark results are aggregates only. Replay traces hold typed text and stay out.
- **Privacy claims in the README (its Privacy section) are promises.** A change that touches one changes the README in the same commit:
  - No network except `ModelStore`'s model URLs, Sparkle's update feed, the early-bird email on Notify Me (`App.notifyMe`) and, once it ships, Personal Model's opt-in training upload.
  - No typed text in logs, no Screen Recording, secure fields skipped. Typed text on disk only as saved typing (`Typing`, `Visit`; on by default, explained under General only, John 2026-11-11), and only as `docs/pricing.md` "Saved typing" lists (Fix Typos' learnt words too).
- **Licences.** AGPL, GPL and unlicensed projects in `CREDITS.md` gave ideas only. No code from them. A new borrowed idea gets a row there, with its licence checked.
- **https://halftype.app serves `docs/site/a2`** (publish with `docs/site/deploy.sh`) **and repeats the README's claims and numbers.** Change them together, and redeploy.
- **Every number carries how it was measured**, here or in `docs/measuring.md`. Remeasure rather than edit one by hand.
- **Product priority (John, 2026-11-09): more right suggestions beat fewer wrong ones.** He ignores a bad ghost and takes a good one fast, so tune for keys saved and right ghosts per key; report wrong ones, don't optimise for them.
  This outranks the precision-first gate in `docs/how-it-works.md` #2.

## Commands
- Tests: `swift test --disable-keychain -j 2`. Add `HALFTYPE_MODEL=<gguf>` for the model tests, which otherwise skip. Always pass `--disable-keychain`: without it the first SwiftPM download of llama.cpp can hang on keychain credentials.
- Two timing tests in `GhostPathTests` (`quitClosesTheModelFirst…`, `aRequestQueuedBeforeTheIdleDeadline…`) fail in some full-suite runs and pass alone (seen 2026-11-11 with changes that touch neither): rerun them alone before blaming a change.
- `anAdapterThatWontLoadIsLeftOut` (a model test) failed once on 2026-12-20, cause unknown, then passed 13 times, alone and in the full set.
- App: `scripts/build-app.sh`, output `build/Halftype.app`. It copies `Halftype_HalftypeApp.bundle` (the model logos) into Contents/Resources; without it `Bundle.module` stops the app at launch.
- Private-window checks: `scripts/e2e.sh`, plus `--onboarding` (first lesson after the grant), `--races` (30 s, for one failing check), `--measure <gguf>`, `--flicker`, `--engine <gguf>`. `--ime` switches the system's input source and needs the user idle.
- **`scripts/e2e.sh` takes the user's keyboard and cursor focus while it runs. Ask them first, every time.** A 60 s pause in typing doesn't mean they have stopped using the Mac. Unit tests and reviews don't take focus; nothing else you run should.
- **`bench/compare/run.sh` (the typing comparison with other apps) takes the keyboard, pointer, front window and input source for ~40 minutes and launches rival apps. Ask first, every time;** `--check` is safe.
- **`docs/live-swap/run.sh` (the typing fix's swap, in real web editors) takes the keyboard and front window for up to a minute and a half. Ask first, every time.** A new ego lite instance comes to the front even with `open -g`.
- Window PNGs with no focus taken: `HALFTYPE_SHOTS=<dir> swift test --disable-keychain --filter WindowShots`. What they can't show, and the shots that can: `docs/ui.md`.
- How a ghost sits in a web page, with no focus taken: `docs/live-fonts/README.md`, last section.
- Release: write `docs/releases/<v>.md`, then `scripts/release.sh <v>` (refuses a dirty tree). From a worktree, signing, John's own copy: `~/Synced/tooling-notes/halftype-release.md`.
- How Vibe Typing does in John's own typing ("check my recent writing"): `swift bench/garble/saved.swift` (the Keychain asks him), then judge each fix in the `.history.jsonl`. Delete both plain copies after.
- Usage: `scripts/usage.sh` (GitHub download counts; the app sends nothing). Pricing and the early-bird list: `docs/pricing.md`.
- Icon options and rebuilding `Resources/`: `docs/icon/README.md`.
- Several sessions work in this checkout at once. Commit only your own files (`git commit -- <paths>`, never `-a`); if another session has uncommitted changes in a file you need, work in a separate worktree of `main` and leave theirs alone.

## Where things are
- `HalftypeCore`: pure logic, with no model or GUI. Test it here first.
- `HalftypeEngine`: llama.cpp, pinned by URL and checksum in `Package.swift`.
- `HalftypeApp`: Accessibility, key tap, panel, and the window (`Window.swift`). Swift 5 language mode, as state is confined by hand to one queue.
- Renamed from Itda on 2026-11-08 (`itda*` paths are symlinks). The two repos, checkouts, old names and the tags `bench-1` and `bench-2` (don't move them): `docs/repos.md`.
- **Two repos.** `hrsong99/halftype` is the public app; `hrsong99/halftype-train` (private, branch `train` in `../halftype-train`) adds `lab/`. Only public `main` flows in, never back.
- `lab/` in your checkout means you're in the private one: read its `lab/PLAYBOOK.md`. Merge public `main` in before a run whose result describes the shipped app (`docs/repos.md`).
- **Before changing the window, onboarding, the ghost or Peek panels, or any motion: read `docs/ui.md`** (no system blue, no motion on Tab, animations that run at rest, what window shots miss).
- Personal model (adapter files, versions, what Stats records each day): `docs/personal-model.md`.

## Traps
- Accessibility grants are pinned to the signing certificate: a Developer ID build can't use a grant made for an Apple Development build, and a relaunch silently loses it. Re-signing and checking one: `halftype-release.md`.
- Activity Monitor's per-app Memory hides what Metal wires, about the model's file size. Read `docs/measuring.md` before claiming a memory number.
- `Gate.threshold` is fitted for English, and no Korean threshold exists. Don't tune it on Korean.
- A delayed cleanup belongs to the input revision that scheduled it. A successful field read is not a successful display.
- AX on our own window (Try It) is answered in-process on the asking thread, and SwiftUI crashes off main: read through `AX.get` (`docs/ui.md`, Traps).
- The 0.3 s Tab hold (`KeyTap.State.held`) is for Tabs that outrun a streaming or clipped suggestion, not for our panel's AX moves (that is `GhostPanel.accessibilityID`). facc6e6 removed it with the other fix, and rapid Tabs in Try It typed a tab again.
- ggml asserts if a model is still loaded at exit: the app must unload on quit.
- `llama_context_params` with `n_outputs_max = 0` allocates a full `n_batch × vocab × 4 B` logits buffer (~512 MB on Gemma's 262k vocab; +1.29 GB Metal on multi-seq contexts): cap `n_outputs_max` and `n_ubatch`, and use Q8_0 KV + Flash Attention.
- Automatic tests don't reach Chromium's composition or real Tab. After any change to accepting or reading, run `docs/live-test.md`.
- An agent can run most of `docs/live-test.md` itself, but only once John says he's away, and never typing into an app he works in: how, in its last section.
