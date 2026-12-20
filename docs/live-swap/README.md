# Does a fix replace exactly the right text in a web editor?

`docs/live-swap/run.sh` runs the real keys, tap, read, selection and typing (`SwapLiveTests`) against `page.html` in a browser of its own. The editors are tiptap, as T3's composer is, plus a `textarea`.

**It takes the keyboard and the front window for up to a minute and a half. Ask first, every time.** `open -g` doesn't avoid that: a new ego lite instance comes to the front by itself (20 December 2026). Nor does a tab in ego-browser's background space, whose page isn't in the app's accessibility tree.

Run it after any change to `AX.select`, `KeyTap.Swap` or how the caret's index is read.

**Not yet run as it is now** (20 December 2026, evening): it types at 60 and 25 ms a key, and in bursts of three with no gap, through the real key tap, with fixes landing between the keys. An earlier version, one swap at a Tab with nobody typing, passed all nine editors twice: the text selected in 5 to 20 ms, the fix in the page within 34 to 59 ms, and a selection the page didn't confirm given up after 206 ms with the caret back and the text as it was.

Traps: a new browser can be in front while its page has no keyboard, so the check raises the page's window and waits for the page itself to say it has focus. Focus given through Accessibility leaves the caret at the start, so it presses ⌘↓. `HALFTYPE_SWAP_SECONDS` caps the time it may hold the keyboard (90).
