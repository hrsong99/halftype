# How Halftype works

Every key becomes one question: does the current suggestion still fit? If not, ask the model and show the answer only if it's sure. Everything else is there to keep that fast and to make it work under a Korean input method.

```
Accessibility notification from the focused field
  |
  +-- Tab couldn't reach us: Secure Input, or the tap is off -----------> no read, no model, no suggestion
  |
  v
Eligible, asked on every read: text role, not secure, value settable -- no -> no suggestion
  |
  v
Read once: { text before, marked text, text after, caret rect, font }      no polling
  |
  +-- text after the caret ---------------------------------------------> no suggestion
  |
  +-- the suggestion still fits what's typed --------------------------> show the rest, no model call
  |
  +-- no caret rect, so nowhere to draw --------------------------------> no model call
  |
  v
Prompt: frozen context + window up to the last whole word
        held out: the half-typed word, and a composing syllable
  |
  v
llama.cpp, in process: greedy; output must fit what was held out, by bytes or 2-set keys
        stop at newline, punctuation, 8 tokens, or the word that takes it below e^-1; the latest request wins
  |
  v
Gate: P(first word | it fits what was typed) >= the Suggestions setting's threshold -- no -> no suggestion   (default Always: no gate)
  |
  v
Grey text at the caret, in a panel that takes no focus; Tab can take only what was drawn
  |
  +-- Tab: next word       2-set: real key presses, so the input method finishes the syllable
  +-- Shift-Tab: all       otherwise: inserted as text, in short chunks, with no clipboard
  +-- Esc: hides it and goes no further; with no ghost it's the app's
  +-- any other input: passes through to the app
```

Each place this path stops records why, with no text in it: no field, text after the caret, not sure, no caret, no font, and so on. Each report carries the binding it came from, counted at every bind and unbind, and one from an earlier binding is dropped; a draw reports only if no input came since its read. Every hide of the ghost goes through one place, which ends "shown", and a model that stops short after streaming takes its ghost back. The menu and the window show it as one line, the window only once it has held for 0.4 s, so typing doesn't flicker it. The same record tells the menu-bar icon that Secure Input came or went, which nothing else announces.

**The tap.** It sits in line with every key and click on the Mac, so it holds to the permission. Any permission change takes it down at once (`com.apple.tcc.access.changed`, undocumented), and one loop in `KeyTap` then retries each second until `tapCreate` works, and stops. Each try asks `AXIsProcessTrusted` first, so the loop doesn't raise the system's dialog before the user has asked for it: a no there skips `tapCreate`, so a stale no would keep the tap away until relaunch (not seen). A yes is only let through, as it can stay true after a revoke, and `tapCreate` then refuses. A tap the system disabled is re-enabled on activation and on wake, with no timer.

**Chromium and Electron** build their accessibility tree only when a client asks. Halftype asks once per process, when it first watches the app. An app that answers Electron's documented `AXManualAccessibility` as settable gets that. An app whose bundle has Chromium's renderer helper, `<Name> Helper (Renderer).app`, gets `AXEnhancedUserInterface`, unless the flag is already on or VoiceOver is on, asked at each set as VoiceOver comes and goes. Native apps get nothing, as the flag slows window managers. Chromium waits 2 s after the flag and starts over on every set, so it is set again only if it reads off 3 s or more after the last look. A fresh Chromium may say nothing once its tree is ready, so while no field can be read, a key looks again, on the watcher queue, with at most one look queued or running. A process is known by its pid and launch time, so a reused pid is a new process; one with no launch time is primed again at each bind and never restored, as its pid may be another app's by then. On quit, a download under way stops and saves where it got to, as best it can in a second. A model still loading then finishes, as a load can't be stopped, and none starts after; every model opened closes, installed or not, without waiting on the watcher, and no request can load one again. Then `AXEnhancedUserInterface` goes back off where Halftype turned it on and that process still runs, as best it can in 0.5 s (two AX timeouts) including the wait for the watcher; Electron's switch stays, as reading it back can't tell it was ours.

**Web editors.** Between paragraphs, Chromium's `AXValue` has a newline that its selection leaves out, so the caret's index runs one short per paragraph. When the value has a newline, `AXStringForRange` up to the caret is read: if it isn't the value's start, the index is walked through the value, and later range reads are asked in the host's own offsets. A field whose text doesn't line up, or whose range read fails or comes back short, isn't read, in any host: a failed read proves nothing about which offsets the host uses. Native views answer the range read with the same text. A caret at a paragraph's start counts as the end of the one above. A space typed at a line's end is U+00A0 in Chromium's contenteditable (T3's composer) until the next letter, so the field is read with no-break spaces as spaces: before that, typing through a ghost's space dropped the ghost and asked the model after a no-break space, which once suggested `https:` (2026-11-12). **Page zoom and the page's font** aren't in what Chromium reports: no font name, and the size before zoom, while the caret and line boxes are on screen. So the ghost's look is told from the caret's line as typed so far (`GhostLayout.look`). For each of the system font's sans and monospaced designs, the line's on-screen width over that design's width at the reported size is the zoom it implies; Chromium's zoom scales the line as set at the reported size, so for a page in the system font this is exact (T3 Code, SF 14: 1.210 at 121%, 1.582 at 158%, 2026-11-14). The caret's height over the font's line is a rough zoom of its own, to the page font's difference from ours (about a tenth, from common fonts' published metrics) and to whole-point rounding (16 or 17 pt at 100% in T3): the design whose zoom the caret's agrees with, within 1.15 and by 6% better than the other's, is the page's (in a page set in 18 px Roboto Mono, `, our fath` was 108 pt wide: SF 72, SF Mono 111). The ghost is then drawn in the font at the reported size, scaled by that zoom, as Chromium scales the line: SF set at the zoomed size instead tracks tighter (SF 22 sets `it looks fine here, but` 8% narrower than SF 14 scaled to 22), and a size fitted to the typed line drew Korean after it 10% too wide. So a taken suggestion's letters land where the ghost's were. For a page in another font, the width is matched and the letters' height can be a few percent off. No serif: it sets a few percent wider than sans, within what the caret's zoom misses by, so a zoomed sans page read as serif (T3 at 121%). A line of fewer than 8 characters, one both designs fit (a short Korean one, as Hangul falls back to the same font in both) one neither fits, or one set in more than one font (T3's inline code, mono at 0.92 em, which made a sans line read as monospaced, 2026-11-18; Chromium gives each run its own `AXFontSize`) keeps the field's last look, so the ghost doesn't change as letters come. An inline chip never reaches it: Chromium's line starts after the chip. A look holds while the field's reported size and caret height do: one zoom step is 9.5% in Electron, within what the caret's zoom can miss by, but moves SF 14's caret 1.6 pt or more, while whole-point rounding moves it 1, so a caret over a point taller or shorter makes it stale (a step under about 125% that rounds to a point keeps the old zoom until a line long enough to tell). Without one the size follows the caret's height once that is over 1.15 times the font's line, or under 1/1.15. Live-test step 20 is the check. On a wrapped line of one paragraph, the distance from the line above is the ghost's line spacing, as CSS often sets 1.5 lines. **Safari** names its fonts, but its caret and character boxes run from the line's top to the text's bottom, so the caret's height is the line's, not the text's. Its sizes already include page zoom (Menlo 16 reads 20 at 125%), so a host that names its font gets no zoom estimate, and the baseline is the box's bottom less the font's descent. Chromium's box is the page font's own (ascent plus descent, whatever the line spacing), so it stays centred: with the font unnamed that is within 0.5 pt for most fonts and 1.8 pt for Courier New or Palatino, measured over 15 fonts on 2026-11-11, and Chromium's boxes are rounded to whole points, so its ghosts can sit up to about 1 pt off. Not done, on purpose (John, 2026-11-12): a companion browser extension could read a page's exact font, zoom and baseline and pass them to the app over native messaging, with no network. It would reach Chrome-family browsers but not Electron apps (T3, Slack, VS Code), and it needs access to every site, so it waits until someone complains about how ghosts look in a browser, or until an extension is wanted for more than looks (a page's context, Google Docs).

The pure logic is in `Sources/HalftypeCore` and has no model or GUI, so `swift test` can check it. `HalftypeEngine` holds llama.cpp, and `HalftypeApp` holds Accessibility, the key tap and the panel.

## Decisions, by effect

Every number is from a replay of real typing, scored by exact match, on an M5. How to read them: [measuring.md](measuring.md).

| # | Decision | Evidence | Rejected |
|---|---|---|---|
| 1 | Hold out the half-typed word and force it back | Useful mid-word in English 7.7% to 50.8% (paired, n=130, Gemma; 95% CI of the gain +34 to +52 points). Requiring at least two characters saved: 7.7% to 37.7% | Trimming the output afterwards; matching strings token by token |
| 2 | Gate on the first word's probability among tokens that fit, one threshold per Suggestions setting (When Sure -0.7, When Likely -1.2); the default, since 2026-11-10, is Always, no gate (John's call: more right suggestions beat fewer wrong ones; +10 points of keys saved, English and Korean, measuring.md) | At When Sure (once Normal), -0.7: English 82-85% right at 45-49% coverage on three models. A plain first-token gate at the same precision covers only 11-13%. No gate: 50-53% right | Mean or minimum logprob, length rules, a cumulative floor |
| 3 | Withhold a composing syllable, force the output to fit its 2-set keys | Keys saved per request mid-syllable, public Korean: 0 sending it, 0.34 withholding, 0.69 forced (n=1,099). More wrong ghosts: 18.2% against 8.4% | Sending it, which can never match; going silent under an input method |
| 4 | Tab takes one word | Characters saved per request: 0.92 next word, 1.69 Tab repeated, 0.26 accepting everything at once | Tab accepts all |
| 5 | A frozen head and a window start that moves in steps | 8.4 prompt tokens per key across all requests, English. The next key after a 226-token prompt: 1 token, 13 ms, against 450 ms from nothing | `--cache-reuse`, a window that slides per key |
| 6 | Reuse the suggestion while it fits | No model call on 30% of English keys and 13% of Korean, timed (48% and 27% before ghosts were cut short) | Speculative prefetch: more moving parts, unmeasured |
| 7 | The prompt never ends in a space | English word starts, useful 0-5% to 13-18% (paired, n=39, an earlier bench) | |
| 2b | Stop before the first unsure word (Length; default Long since 2026-11-10), and don't show a ghost of under two keystrokes (three until 2026-11-10: two saved 2.2-2.5 more points), judged on what fits on screen | English test threads, Kanana: grey characters that were right went from 19% to 75%, and ghosts on 45% of requests to 18%, for 18% less saved per request. See measuring.md | Filling all 8 tokens: only 23% of ghosts were right to the end |
| 8 | llama.cpp in process, reading the logits | The gate needs true probability over every allowed token, which `n_probs` can't give. Cancelling during prefill takes 24 ms (p50), which a server disconnect doesn't offer | `llama-server` |
| 9 | One raw path, no chat template or fill-in-the-middle | Fill-in-the-middle lost and document framing added nothing. All three models tested run on one path with no per-model code | Per-model tables |
| 10 | Default model Gemma 4 E2B, 3.4 GB, Apache-2.0, since 2026-11-09 (John's call: the best English of the models that don't show more wrong suggestions, 82.3% right when shown and 23.2% saved on whole messages). English comes first; Korean has to work, not lead. Qwen 3.5 0.8B, the default before, is one click away | Nine small models replayed on English, November 2026. Keys saved by Tab per request, English test set, against Qwen 3.5 2B: -0.09 to +0.01 (paired, by thread), at 41% of its size, first word 53 ms against 74. Whole messages 21.6% against 23.1%. Newer models (LFM3 1.7B, Kanana 2 3B, Ternary Bonsai 2, a 2-bit Gemma) lost; Granite 4.2 3B and Gemma 4 E2B only tie Qwen 2B at its precision. See measuring.md. Gemma's file is 6.5 times Qwen 3.5 0.8B's, and it wires 1.5 GB while typing against 0.56 GB, and its Korean is a little weaker (0.54 against 0.60 keys per request) | Qwen 3.5 0.8B, the default from 0.1.0 to 2026-11-09, for its size. Kanana 1.5, the default until 0.1.0: Korean clearly better (own messages 1.03 against 0.60 keys per request), English a little behind. Stays in the window with Qwen 3.5 2B and Gemma |
| 11 | Accessibility only | OCR-like context wasn't significantly better than Accessibility's, and it needs Screen Recording | OCR, clipboard, history, personal n-grams |
| 12 | Wired memory held for 15 s, not 3 minutes | ggml's default keeps 1.5 GB pinned for 3 minutes after the last request. 15 s leaves requests while typing unchanged within noise. Turning residency off adds 25-45 ms per request | Residency off |
| 13 | A key's hide waits one frame | Hiding at once blanked the ghost on 46 of 48 keys, about 4 flashes a second at 60 Hz. One frame later: none, in a native host | Hiding at once |

## Things that didn't earn their place

- **Warm-up at load:** no benefit, 42 ms with and 30 ms without (first short request, five runs each).
- **Prefill batches of 128:** cancel went to 227 ms. 8 and 16 were noisy and no better than 32.
- **Keeping 1400 tokens of context:** 900 saves about 50 MB, and the longest prompt seen was 614.

**Not built, and not compared:** beam search and reranking. Greedy with the gate was the simplest thing that met the bar, and no test here says a beam wouldn't beat it. The beam that fixes sloppy typing is the next section.

## Vibe Typing (formerly Fix Typos As You Type, beta, off by default)

Types over your slips as you go, most of them as the word ends. How well it reads and what it costs: [bench/garble](../bench/garble/README.md).

- **Reading along.** After each read of the field `Fixer` is asked what the line typed so far was meant as, one read at a time. It works a step (about one batch) at a time on the engine's queue, so a suggestion waits for one step at most, and goes on from where it was as keys are added or a few taken back.
- **As soon as it's likely right** (`Fixer.likely`): at a word's space, if the readings still in the running agree on it with 80% of the probability. That's a guess, as the next words often tell, so `Done` keeps how that stretch was typed (`Start.Loose`), and it's read again from those keys, never from the guess, with whatever comes. A better reading replaces it, or puts back what was typed. Less certainty alone doesn't. After a full stop or a hyphen it waits, as that may be an address half typed.
- **When a word has settled** (`Fixer.settled`): one whole word has followed it, and the readings still in the running agree on it with 90% of the probability. Six words on, it's settled whatever they say. After that it never changes again. What has settled becomes context, and the search carries on after it with what it already knows.
- **At a pause (0.5 s) or a Return** the last words are taken as best read, since nothing more is coming; a half-typed last word isn't. The Return goes to the app after the fix, so a message is sent as fixed.
- **The swap** (`KeyTap.swapIn`) runs inside the key tap's callback, set off by a key event of our own (`nudge`) that takes its turn among the user's. What's posted there goes ahead of every key waiting behind it, so typing on can't land in the middle. It waits for the caret to be where the text ends, selects from the first wrong letter to the caret through Accessibility, waits until the host shows exactly that text selected, and types over it, with the keys since put back as they were. Not confirmed: the caret goes back and nothing is typed. Two such refusals and that field is left alone.
- **No key is lost to it.** A read can come before the last key has landed, and a swap made without that key would swallow or misplace it. So one is armed only when the field ends in the last characters the tap saw typed (`Fix.shows`); after a pause with no input the last three are enough.
- **What it leaves alone:** what was in the field at focus; whatever came before a paste, a click, a shortcut or a mark like a backtick (`State.strayed`), as a fix goes back as plain text and that may be formatted; what the caret only moved past; mentions, addresses, paths, markup and code (`Fix.isCode`), and what's before them, as a menu may be open that Return is meant for; numbers; case and punctuation; any input source but an English keyboard layout; the code editors and terminals it knows (`App.codeApps`, by hand: a code editor in a web page looks like any other text); and any field but a text area (a search box or an address bar holds names, not sentences).
- **Going back is how it learns** (`Done`). Undo a fix or retype a word that was read, and what you put there is yours: never touched again in that field. If the fix had taken away just that word, or the Mac's dictionary hasn't got it, it's kept in Your Words and named to the model at the start of its context, which also helps it read the word when garbled. One the dictionary hasn't got (a name, jargon) is never changed again anywhere; a real word is only that nudge, as `me` put back once may still be meant as `my` (`Watcher.kept`). One a single slip from a real word is a typo and isn't kept (`Fix.oneSlip`). Replacing a word by one unlike it is a change of mind and teaches nothing.
- **Modes:** Accurate shares Gemma 4 E2B or Kanana 1.5 (0 MB extra download; not Qwen 3.5, whose recurrent state doesn't batch over readings). Fast runs on a dedicated 105 MB SmolLM2 135M model and works alongside Qwen 3.5 too.

## How to get these numbers yourself

[measuring.md](measuring.md) has the commands. The memory and frame numbers come from `scripts/e2e.sh`, on your Mac, with no private data. The prediction numbers come from `itda-replay` at the tag `bench-1`, on text you supply: bring your own, or use the public Korean dataset named in [CREDITS.md](../CREDITS.md).

## Not verified

- **Korean in Chromium-based apps:** the plan rests on the same input method, but it has only run in a native field. [live-test.md](live-test.md) is the check.
- **The Tab user in replay** walks a recorded trace, so later requests don't react to what an accept changed.
- **Power** isn't measured, because `powermetrics` needs sudo. True cold start wasn't forced either: the slowest first load seen was 5.8 s, after other models had evicted its pages.
