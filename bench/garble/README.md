# Can Halftype's models undo very sloppy typing?

Yes, in simulation. Gemma 4 E2B, on sentences it wasn't tuned on: typing with 62% of words wrong comes back with 2.5% wrong, a fraction of a second behind the keys. Not built into the app, and **not tried on real typing yet**. All numbers: [results/2026-12-19.md](results/2026-12-19.md).

## How it works

The app already forces a suggestion to fit the half-typed word (`Constraint`). This makes that rule soft. It looks for the text with the best

    log P(text | what came before) - the price of explaining the keys

- **P(text)** is the Halftype model's own, token by token. No word list.
- **The price** is per letter, in nats: the right key 0, a neighbour's 4, one two keys away 7, a missing or extra key 5, a key out of order 0.7 plus 1 per 40 ms it is late. The space is a key like any other, so `th ecat` needs no special case, and neither do chords. Set by hand, checked on `dev.tsv`, one set for every level.
- **The search** keeps the 8 best texts for each number of keys explained, so scores compare like with like. A token that jumps further at a better score rules out the half-words it passes. Each text is one llama.cpp sequence, and all of them go through the model in one batch. When keys come faster than it reads, the next read takes all that came.

The idea is Naimer Keyboard's (CREDITS.md). Its licence is noncommercial, so this was written from its docs: no code and no tables from it.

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
- **Names and slang are the weak spot:** 9.9% wrong at fast on `odd.tsv`. Clean typing is changed in 0.6% of words, mostly the writer's own typos, but 1.5% on `odd.tsv` ("priya" became "Riya").
- **What came before helps:** at wild, 12.5% wrong with the two lines before, 18.9% without.
- **Key times aren't needed for accuracy, only for speed:** at wild 10.0% without them, 12.5% with, but reads took twice as long. Chords do need them (19.8% against 5.0%).
- **Gemma and Kanana are close. Qwen 3.5 0.8B is less accurate and slower:** its recurrent state doesn't batch in llama.cpp (p95 lag 1 s at fast).

## Trust

- The garbling and the prices are the same kind of model, written by the same hand, so real typing will come out worse. Every level is a guess at how people slip.
- 481 words: 2.5% is 12 words, so differences of a point or two mean nothing. One run each.
- Scoring ignores case and punctuation. Taskmaster is public, so the models may have seen it.
- Which keys share a read depends on the machine's speed, so accuracy does too, slightly.
- Not measured: power, memory, or sharing the GPU with suggestions.

## Korean 2-set

Same search, with the tree over 2-set keystrokes instead of letters (the app has them: `Hangul.keys`, `Vocab.indexKeys`). Two extra problems: tokens that end inside a syllable, and the input method, which has already turned the wrong keys into wrong syllables on screen. Not tried.
