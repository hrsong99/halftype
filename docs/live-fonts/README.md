# Ghost fonts in web fields

`page.html`: five fields with different fonts, line spacing and page zoom, all with invented text. Open it with `file://` in ego lite (Chromium) and Safari (WebKit). Click at the end of a field's text, type a word, and screenshot the ghost (`scripts/live-keys.swift`, then `screencapture -R`).

2026-11-11, the build with the unnamed-font check (3da0629), next to 0.1.15:
- `old-A`/`new-A` (Menlo) and `old-D`/`new-D` (Courier New): Chromium names no font, so the ghost went from the system font to SF Mono.
- `old-B`/`new-B2` (Georgia): unchanged. Georgia is about as wide as the system font, so the width can't tell it's a serif.
- `old-E`/`new-E2` (zoom 125%): unchanged and too small. The zoom estimate in `GhostLayout.zoomed` misses it.
- `sf2-B`, `sfold-A` (Safari, both versions): Safari names the font but reports a caret as tall as the line, so with loose line spacing the zoom estimate draws the ghost too big and too high.

Later the same day, with a named font's size trusted (Safari's sizes include page zoom) and its baseline set from the box's bottom: Safari's ghosts are the text's size and within 0.5-1 pt of its baseline in all five fields, also at 125% page zoom (`safari-B-fixed`; `safari-B-sized-only` is the size fix alone, 7 pt high). Field E in Safari, 1.25 times too big in 0.1.15, is right too. Chromium's ghosts sit 1-2.5 pt low (`old-A`): about 1 pt from Chromium rounding its boxes to whole points, the rest from the page's font being unnamed.

Field F (system font 14 px, contenteditable) is T3's composer. `2026-11-12-nbsp-before` and `-after` are frame strips of typing ` this` through a ` this issue?` ghost there: before, the typed space read as U+00A0, the ghost dropped and `https:` was suggested; after, the ghost holds to the last letter.

2026-11-15, the width-told zoom (8f286ff), in a T3-like field (system font 14 px, contenteditable) in a separate ego lite instance (`--user-data-dir` in a temp folder, `--app=file://…`, so no keys reach John's windows): `zoom<100|125|150>-ghost` is "Please let me know if you ha" with its ghost, `-taken` the same after Tab. At each zoom the ghost is sans, the text's size, and the taken "ve" lands on the ghost's letters: "any" ends at the same pixel before and after.

2026-11-18, field H (T3's inline code: `ui-monospace` at .92em, padded; T3's composer is ProseMirror, see its `.composer-tiptap :not(pre)>code` rule): a line with code read as monospaced, so the ghost after plain text came out in SF Mono, about 0.85 times the size (`code-before`, 0.1.20), and the guess stuck for the field. Chromium gives the code its own `AXFontSize` (12.88), so the font is now learned only from a line set in one font (`Reader.setInOneFont`): `code-after`. Field G (a chip, as T3 draws a file mention) never reached the guess: Chromium's line starts after the chip.

## How a ghost sits in a web page, with no focus taken
Open the page in an ego-browser task space and read the field's AX values with a small script: walk the window for the `AXTextArea`, and get the caret's line and the line above through text markers.
Then draw `GhostLayout.make` for that spec over the page's screenshot in a throwaway test. Chromium's AX y is the page's client y plus a fixed offset. Range bounds (`AXBoundsForRange`) came back empty there; markers worked.
