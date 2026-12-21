# Does a fix replace exactly the right text in a web editor?

`docs/live-swap/run.sh` runs the real keys, tap, read, selection and typing (`SwapLiveTests`) against `page.html` in a browser of its own. The editors are tiptap, as T3's composer is, plus a `textarea`.

**It takes the keyboard and the front window for up to a minute and a half. Ask first, every time.** `open -g` doesn't avoid that: a new ego lite instance comes to the front by itself (20 December 2026). Nor does a tab in ego-browser's background space, whose page isn't in the app's accessibility tree.

Run it after any change to `AX.select`, `KeyTap.Swap`, the watcher's `follow` (what counts as just typed) or `onFixed`, `Fix.Line` (what goes in, and what may change again) or how the caret's index is read.

**Passed** (20 December 2026, Chromium in ego lite, commit 15ac06c, again on 6249147, which 0.1.23 is, and on 8ea1afe, with fixes shown as the word ends, 26 s): all nine editors at 60 ms a key, and three of them at 25 ms and in bursts of three with no gap, through the real key tap with a stand-in for the model. 15 runs, 75 fixes in between the keys, none refused, no letter lost or out of place; each held the keys for 4 to 25 ms. A selection the page doesn't confirm is given up after about 0.2 s with the caret back and the text untouched.

What only this check found: macOS drops key code 127 before a tap sees it, a fix could be armed twice, and a burst was taken for a paste. Native apps (Notes, Mail) aren't covered.

Traps: a new browser can be in front while its page has no keyboard, so the check raises the page's window and waits for the page itself to say it has focus. Focus given through Accessibility leaves the caret at the start, so it presses ⌘↓. `HALFTYPE_SWAP_SECONDS` caps the time it may hold the keyboard (90).
