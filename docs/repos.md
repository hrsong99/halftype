# Repos, checkouts, old names and tags

## Two repos
- `hrsong99/halftype` (public, MIT; checkout `halftype`) is the app.
- `hrsong99/halftype-train` (private; checkout `../halftype-train`, a worktree of the same `.git` on branch `train`) is the app plus `lab/`, `halftype-replay` and Personal Model training (`lab/cloud/`). `lab/` in your checkout means you're in the private one: read its `lab/PLAYBOOK.md`.
- Only public `main` flows in: in `../halftype-train`, `git fetch origin && git merge origin/main` (never a rebase), then `git push train train:main`.
- Merge it always before a run whose result describes the shipped app (a reported walk, or an adapter for the app), so the replay's policy and the llama.cpp pin match what ships.
- Nothing flows back: a pre-push hook in `.git/hooks` refuses lab code bound for the public repo.

## Renamed from Itda on 2026-11-08, everywhere
- Bundle ID `app.halftype.Halftype`, modules, repo `hrsong99/halftype`, cask `halftype`. `moveFromItda` carries the old folder and settings over once.
- Checkouts are `halftype` and `halftype-train`, the lab `~/halftype-lab-private`, signing `~/.config/halftype-signing` and the `halftype-signing` keychain. `itda*` symlinks to them stay for old T3 history.
- `halftype-learn` points at `halftype-train` (it was the lab's checkout until 2026-11-10; `local-autocomplete`'s bench2 scripts call its `lab/run-model.sh`).
- Only the tag `bench-1`'s `itda-replay` keeps the old name.

## Tags: don't move them
- `bench-1` keeps the replay harness (`itda-replay`), removed from main.
- `bench-2` (local, backed up to the `train` remote; was a branch until 2026-11-15) replays the policy shipped 2026-11-08. The 2026-11 numbers in `measuring.md` that name it come from it.
- They were run by `../local-autocomplete/experiments/bench2/run.sh` (scored by `report.py` there) from the worktree `git worktree add ../local-autocomplete/bench2-worktree bench-2`.
- `bench-2` is superseded by `halftype-replay` in halftype-train.
