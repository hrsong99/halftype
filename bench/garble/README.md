# Can Halftype's models undo very sloppy typing?

Mostly. One person typing their own words as loosely as they liked: 44% of words wrong comes back 2.4% wrong (Mac autocorrect: 26%). In simulation 62% comes back 1.7%. Gemma 4 E2B, a fraction of a second behind the keys. Put right as you type, as the app does it, 5% of real typing is left wrong, and a typical fix shows about 0.2 s after the word. In the app as a beta, off by default (docs/how-it-works.md). All numbers: [results/2026-12-19.md](results/2026-12-19.md); its last four sections have the prices and search used now, and the figures under "What it says" are from before them unless it says so.

## How it works

The app already forces a suggestion to fit the half-typed word (`Constraint`). This makes that rule soft. The decoder is the app's own file, `Sources/HalftypeEngine/Fixer.swift`, compiled in. It looks for the text with the best

    log P(text | what came before) - the price of explaining the keys

- **P(text)** is the Halftype model's own, token by token. No word list.
- **The price** is per letter, in nats: the right key 0, a neighbour's 4, one two keys away 7, a missing key 5, an extra key 4 (never a symbol typed with Shift, so `q&a` stays), a key out of order 0.7 plus 1.5 for each place it is late. The space is a key like any other, so `th ecat` needs no special case. Set by hand, checked on `dev.tsv`, one set for every level.
- **The search** keeps the 8 best texts for each number of keys explained, so scores compare like with like. A token that jumps further at a better score rules out the half-words it passes, never the other way round: half-words used to rule out the whole word ("i fdinally" never got to try "finally"). Each text is one llama.cpp sequence, and all of them go through the model in one batch. When keys come faster than it reads, the next read takes all that came.

The idea is Naimer Keyboard's (CREDITS.md). Its licence is noncommercial, so this was written from its docs: no code and no tables from it.

The keys exactly as typed always stay among those texts. Without that a rare name, which looks bad halfway through, was dropped before its end and came back as another ("priya" became "Riya").

## The typing test

    BUILD_ONLY=1 bench/garble/run.sh && bench/garble/type.py     # then open http://127.0.0.1:8473

Type your own words with the reading live underneath, then correct what it got wrong; Esc throws a line away unsaved. `/#copy` is thirty invented lines to copy in three rounds (normal, fast, let go), where misreading the line counts against the fixer. The keys, their times and the corrected text are saved to `~/halftype-lab-private/garble/`, never here: what someone types is private. Your typing in the app with Vibe Typing on is saved too (README, Privacy): `swift bench/garble/saved.swift` writes it there as a session, each line as typed and as sent, and beside it each message with every change to it (typed, fixed, erased), with Save Typing History on; delete it once scored, as Delete All in the app does not reach it. Score a saved session, or try another price or model on the same typing, with `run.sh <that file>.jsonl [model] [-- price=...]`. Don't paste what `show=` prints from it into `results/`.

## Running it

    bench/garble/run.sh test                          # every model the app fixes with: SmolLM2 (Fast), Kanana and Gemma (Accurate)
    bench/garble/run.sh dev <model.gguf> -- n=10 levels=fast,sloppy show=5

**For any timing, run it as `HEAVY_NO_QOS=1 HEAVY_WAIT=7200 heavy bench/garble/run.sh ...`, plugged in.** `heavy` alone runs it at low priority, so other work slows it, and after 15 minutes of waiting starts it beside the other job anyway.

Before judging a change by someone's typing, see which mode they use (`defaults read app.halftype.Halftype fixMode`) and test that model: Fast guesses wrong more.

To see if a line reads the same every time, repeat a `.jsonl` of that line alone: seconds a run, not a minute. `RUN_PREFIX` takes the one-model-at-a-time lock. Options: `n`, `levels`, `show` (lines it got wrong), `ask=yes` (also ask the model outright, with five examples), `context=no`, `sure=0.9` (fix as you type, through the app's own `Done` and `Fix.Line`, pauses included; `likely=2` turns early guesses off), `words=a,b` (the writer's own words), and any price. Text is Taskmaster-1 (fetched, never committed) and `odd.tsv` (invented: names, slang, jargon).

| Level | Between letters | Each press strays by (SD) | Slips per letter |
|---|---|---|---|
| clean | 100 ms | 0 | 0 |
| fast | 100 ms, 120 wpm | 35 ms | 3% |
| sloppy | 80 ms, 150 wpm | 40 ms | 6% |
| wild | 60 ms, 200 wpm | 45 ms | 10% |

## What it says

- **The search is needed.** Asking the same model to fix the line gets 15.8% wrong at sloppy, against 2.5%.
- **Wait before changing text.** At sloppy 5.6% of words are wrong at their space and 2.5% by the line's end: later words settle earlier ones.
- **Names and slang are the weak spot:** 6.1% wrong at fast on `odd.tsv`, 9.9% before the typed reading was kept. Clean typing is changed in 0.6% of words, mostly the writer's own typos, and in none on `odd.tsv`.
- **What came before helps:** at wild, 12.5% wrong with the two lines before, 18.9% without.
- **Key times aren't needed:** the order of the keys does as well on real typing (18 words wrong of 577, 19 with the real times), so the app reads the field's text and logs no keys. Times were taken out of the decoder on 20 December, with the same readings; a word's letters pressed all at once (the chord rows in `results/`) did need them, and nobody types so.
- **Gemma and Kanana are close. Qwen 3.5 0.8B is less accurate and slower:** its recurrent state doesn't batch in llama.cpp (p95 lag 1 s at fast).

## Ideas tested

### 19 December 2026: two advisors asked cold (GPT-6.3 Astra and Claude Fable 5.2)

Neither had a better engine. Their shared advice, to set the prices from real typing, held: see below.

- **Change a word only when the model gains by a margin: tested, dropped.** On `dev.tsv` and `odd.tsv` a margin high enough to spare the wrong changes undid more right ones (at 12 nats, 22 words lost for 6 spared). Keeping the typed reading does the useful part.
- **Extra keys cost less (5 to 4, brushed 3.5 to 3): kept.** About two thirds of one person's real slips were extra keys and 3% a neighbour's key instead of the right one, the reverse of what the garbling assumes. Cheaper still was worse. The two-away price stays: without it the loosest round got no better.
- **A second look, with the typed line in the prompt: tested, dropped.** The model copies the garble (32% wrong in the loosest round, against 10%).
- **Fine-tune a model to rewrite the line:** one adapter per model, free to reword, loses key times, and learns from guessed slips. Not tested.
- **A word list and edit distance, then rerank:** fails on names and on spaces in the wrong place. Not tested.
- **How a fix reaches the screen:** at a pause, shown under the caret, Tab takes it (Astra), tried first; or by itself one word behind (Fable), as a Tab after every pause was in the way. That took 1 to 2 s to show, so now it goes in as the word ends and may change once more.

### 22 December 2026: overeager fixes (`q and a` lost its `q`, `q&a` became `Q`)

Measured with Gemma 4 E2B on one person's real typing (577 words), `dev.tsv` at sloppy, and 90 invented lines with `q`, `q&a`, `qna` and lone letters. Only the first idea held:
- **A symbol typed with Shift is never a stray key: kept.** `q&a` was read as `q` plus two stray keys. Invented lines typed cleanly: 84 of 90 right, now 90. Real typing and `dev.tsv`: unchanged.
- **An extra key costs more unless it's beside a key typed next to it: tested, dropped.** Real typing went from 8.9% to 12.6% wrong, `dev.tsv` from 12.3% to 15.1%: real stray keys are often nowhere near.
- **Never drop a one- or two-letter word: tested, dropped.** Real typing went from 8.9% to 10.2% wrong, and the lost `q`s weren't saved: two extra keys at the start of a word drop it as well.
- **The model can rate a word left as typed no lower than an unknown word (10 to 16 nats): tested, dropped.** SmolLM2 on real typing went from 10.2% to 11.4–17.1% wrong. A fixed floor can't tell a meant `qna` from a garbled word, so it keeps both.
- **Read a word beside `(` or `"` like any other, the mark a word of its own: tested 23 December, dropped.** `(teh` stays as typed; before 22 December it was fixed but lost its `(`. All but one of the invented typos came right in 14 lines of code. But in 360 pieces of one person's sent messages, each with a word opened by a mark (a few repeat), it changed 15, all for the worse: brackets and quotes mostly hold names, terms and scraps. Closing marks alone: 5 of 240, all worse. Sent text hides slips the writer put right, though the same pieces had others that were fixed.

### 24 December 2026: words with an apostrophe left out (`im` became `I` or `in`)

The list of words to try dropped doubles by their letters alone, so `im` and `I'm` were one word and only the first was scored. Without `I'm`, `I` could win. Now both are, and a one-token word no longer wins early while a longer reading (`that's`) could still beat it.
- 324 invented lines (`im`, `dont`, `john's` and the like, typed cleanly), as the app fixes them. Left wrong or changed and put back: Gemma 4 E2B 17, now 9; SmolLM2 30, now 20.
- 184 pieces of one person's sent messages with such words: Gemma keeps 6 more right, SmolLM2 3; none got worse. Real typing: the same words wrong, both models. `dev.tsv` at sloppy, 60 lines: one word worse of 536 with SmolLM2, the same with Gemma.
- **A missing apostrophe costs less (1.5 to 0.5): not kept.** Fewer passing changes on SmolLM2, no more lines right in the end. At 0 `I'm` is lost, as a free reading counts as the typed word itself.
- Still open, mostly SmolLM2: a name's `s` with no apostrophe (`johns car` became `John car`), names it doesn't know (`mina's` became `main's`), and `im the one` starting a line.

## Trust

- The garbling is a guess at how people slip, and a wrong one: real slips are mostly extra keys. Trust real typing over it.
- Real typing is one person, two sessions, 332 words copied and 245 of their own. The extra-key price was picked on the first and held on the second.
- People miss errors when they correct a line: in the second session they left 5 of 6. Read the corrections again before trusting a score from them.
- Without Shift in the test it can shout ("I FINALLY WENT"). Scoring ignores case, so the figures don't show it.
- 481 words: 2.5% is 12 words, so differences of a point or two mean nothing. One run each.
- Scoring ignores case and punctuation. Taskmaster is public, so the models may have seen it.
- Which keys share a read depends on the machine's speed, so accuracy does too, slightly.
- Not measured: power.

## Korean 2-set

Same search, with the tree over 2-set keystrokes instead of letters (the app has them: `Hangul.keys`, `Vocab.indexKeys`). Two extra problems: tokens that end inside a syllable, and the input method, which has already turned the wrong keys into wrong syllables on screen. Not tried.
