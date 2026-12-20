# Does a fix replace exactly the right text in a web editor?

`docs/live-swap/run.sh` runs the real read, offer, selection and typing (`SwapLiveTests`) against `page.html` in a browser of its own. The editors are tiptap, as T3's composer is, plus a `textarea`.

**It takes the keyboard and the front window for up to a minute. Ask first, every time.** `open -g` doesn't avoid that: a new ego lite instance comes to the front by itself (20 December 2026). Nor does a tab in ego-browser's background space, whose page isn't in the app's accessibility tree.

Run it after any change to `AX.select`, `KeyTap.Swap` or how the caret's index is read.

**Passed, 20 December 2026** (ego lite, debug build), two full runs of the nine cases: the text was selected in 5 to 20 ms and the fix was in the page within 34 to 59 ms. A selection the page doesn't confirm is given up after 206 ms, with the caret back and the text as it was.

Traps: a new browser can be in front while its page has no keyboard, so the check raises the page's window and waits for the page itself to say it has focus. Focus given through Accessibility leaves the caret at the start, so it presses ⌘↓. `HALFTYPE_SWAP_SECONDS` caps the time it may hold the keyboard (60).

`fix-card-light.png` and `fix-card-dark.png`: the card that offers a fix, invented text, drawn off screen by `FixCardShots` (no focus taken).
