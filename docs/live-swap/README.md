# Does a fix replace exactly the right text in a web editor?

`docs/live-swap/run.sh` runs the real read, offer, selection and typing (`SwapLiveTests`) against `page.html` in a browser of its own. The editors are tiptap, as T3's composer is, plus a `textarea`.

**It takes the keyboard and the front window for up to a minute. Ask first, every time.** `open -g` doesn't avoid that: a new ego lite instance comes to the front by itself (20 December 2026). Nor does a tab in ego-browser's background space, whose page isn't in the app's accessibility tree.

Run it after any change to `AX.select`, `KeyTap.Swap` or how the caret's index is read.

**Not yet passed** (20 December 2026): in its one run the check never saw the caret at the line's end, so no swap was tried. Until all nine cases pass, don't set `fixIn` on anyone's Mac.

`fix-card-light.png` and `fix-card-dark.png`: the card that offers a fix, invented text, drawn off screen by `FixCardShots` (no focus taken).
