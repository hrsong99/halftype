# Can Halftype's models undo very sloppy typing?

Yes, in simulation. Gemma 4 E2B, on sentences it wasn't tuned on: typing with 62% of words wrong comes back with 2.5% wrong, a fraction of a second behind the keys. Not built into the app, and **not tried on real typing yet**. All numbers: [results/2026-12-19.md](results/2026-12-19.md); the tables there but the last are from before the typed reading was kept.

## How it works

The app already forces a suggestion to fit the half-typed word (`Constraint`). This makes that rule soft. It looks for the text with the best

    log P(text | what came before) - the price of explaining the keys

- **P(text)** is the Halftype model's own, token by token. No word list.
- **The price** is per letter, in nats: the right key 0, a neighbour's 4, one two keys away 7, a missing or extra key 5, a key out of order 0.7 plus 1 per 40 ms it is late. The space is a key like any other, so `th ecat` needs no special case, and neither do chords. Set by hand, checked on `dev.tsv`, one set for every level.
- **The search** keeps the 8 best texts for each number of keys explained, so scores compare like with like. A token that jumps further at a better score rules out the half-words it passes. Each text is one llama.cpp sequence, and all of them go through the model in one batch. When keys come faster than it reads, the next read takes all that came.

The idea is Naimer Keyboard's (CREDITS.md). Its licence is noncommercial, so this was written from its docs: no code and no tables from it.

The keys exactly as typed always stay among those texts. Without that a rare name, which looks bad halfway through, was dropped before its end and came back as another ("priya" became "Riya").

## The typing test

    BUILD_ONLY=1 bench/garble/run.sh && bench/garble/type.py     # then open http://127.0.0.1:8473

Thirty invented lines to copy in three rounds (normal, fast, let go), with the reading live underneath. The keys and their times are saved to `~/halftype-lab-private/garble/`, never here: how someone types is private. Score a saved session, or try another price or model on the same typing, with `run.sh <that file>.jsonl [model] [-- price=...]`. Don't paste what `show=` prints from it into `results/`.

## Running it

    bench/garble/run.sh test                          # the three models; about 5 minutes a level with all 150 sentences
    bench/garble/run.sh dev <model.gguf> -- n=10 levels=fast,sloppy show=5

`RUN_PREFIX` takes the one-model-at-a-time lock. Options: `n`, `levels`, `show` (lines it got wrong), `ask=yes` (also ask the model outright, with five examples), `context=no`, `times=no`, and any price. Text is Taskmaster-1 (fetched, never committed) and `odd.tsv` (invented: names, slang, jargon).

| Level | Between letters | Each press strays by (SD) | Slips per letter |
|---|---|---|---|
| clean | 100 ms | 0 | 0 |
| fast | 100 ms, 120 wpm | 35 ms | 3% |
| sloppy | 80 ms, 150 wpm | 40 ms | 6% |
| wild | 60 ms, 200 wpm | 45 ms | 10% |
| chord+slips | a word's letters within 40 ms, in no order | | 3% |

## What it says

- **The search is needed.** Asking the same model to fix the line gets 15.8% wrong at sloppy, against 2.5%.
- **Wait before changing text.** At sloppy 5.6% of words are wrong at their space and 2.5% by the line's end: later words settle earlier ones.
- **Names and slang are the weak spot:** 6.1% wrong at fast on `odd.tsv`, 9.9% before the typed reading was kept. Clean typing is changed in 0.6% of words, mostly the writer's own typos, and in none on `odd.tsv`.
- **What came before helps:** at wild, 12.5% wrong with the two lines before, 18.9% without.
- **Key times aren't needed for accuracy, only for speed:** at wild 10.0% without them, 12.5% with, but reads took twice as long. Chords do need them (19.8% against 5.0%).
- **Gemma and Kanana are close. Qwen 3.5 0.8B is less accurate and slower:** its recurrent state doesn't batch in llama.cpp (p95 lag 1 s at fast).

## Ideas weighed (19 December 2026, two advisors asked cold: GPT-6.3 Astra and Claude Fable 5.2)

Neither had a better engine. Still open, for after real typing: count the prices from it instead of setting them by hand, and drop what it doesn't need (two-away keys, chords, the apostrophe's own price).

- **Change a word only when the model gains by a margin: tested, dropped.** On `dev.tsv` and `odd.tsv` a margin high enough to spare the wrong changes undid more right ones (at 12 nats, 22 words lost for 6 spared). Keeping the typed reading does the useful part.
- **Fine-tune a model to rewrite the line:** one adapter per model, free to reword, loses key times, and learns from guessed slips. Not tested.
- **A word list and edit distance, then rerank:** fails on names and on spaces in the wrong place. Not tested.
- **How a fix reaches the screen, undecided:** at a pause, shown under the caret, Tab takes it (Astra); or by itself one word behind, Backspace undoes it (Fable). Either needs a safe way to replace text in other apps, not yet tried.

## Trust

- The garbling and the prices are the same kind of model, written by the same hand, so real typing will come out worse. Every level is a guess at how people slip.
- 481 words: 2.5% is 12 words, so differences of a point or two mean nothing. One run each.
- Scoring ignores case and punctuation. Taskmaster is public, so the models may have seen it.
- Which keys share a read depends on the machine's speed, so accuracy does too, slightly.
- Not measured: power, memory, or sharing the GPU with suggestions.

## Korean 2-set

Same search, with the tree over 2-set keystrokes instead of letters (the app has them: `Hangul.keys`, `Vocab.indexKeys`). Two extra problems: tokens that end inside a syllable, and the input method, which has already turned the wrong keys into wrong syllables on screen. Not tried.
