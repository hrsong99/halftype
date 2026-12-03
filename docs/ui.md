# The window and its panels: rules and traps

Read before changing the window (`Window.swift`), onboarding, the ghost panel, Peek or any motion. Window shots are never key and never run tasks, so most of these came from John or a live bug, not from a shot.

## Rules
- **Motion.** Suggestions appear at once and never animate (they change on every key), and nothing resizes or moves on a Tab; the one motion is a quick glint over the words just taken (`GlintView`).
- John found a whole-field glint and a 0.6% breathe both bad.
- In other apps the host's text rarely sits exactly where the ghost was, so a Tab's motion (`AcceptMotion`, Trail or Flash in General) is drawn from the caret rects the host reports, never over letters.
- Steps in the window fade, never slide: a ghost is placed when its field is read, and a moving field sends no AX move.
- **No system blue in the window.** A selected `.segmented` Picker and `Color.accentColor` turn blue when the window is key, and window shots are never key, so they never show it (John, 2026-11-13). Use `Choice` (Window.swift) and `.primary`.
- A main button is `.buttonStyle(Ink())` (Onboarding.swift), never `.borderedProminent` with `.tint(.primary)` (black on black when key) or `.tint(.secondary)` (SwiftUI crashed). Window shots don't show the first.
- The window's `Mark` (Window.swift) draws `docs/icon/menubar.svg`'s paths by hand: change the logo, change it too (`docs/icon/README.md`).

## Show What the Model Sees (Peek)
- General > Show What the Model Sees (off by default): a tap of ⌃⌥ (`PeekTap`) toggles `PeekPanel` (`Peek.swift`) over every ghost, ⌃⌥⇧ the whole prompt.
- Its numbers come from `Peek.make` (Generation.swift), which must follow `Stop.cut`'s rules.
- Modifiers are watched by NSEvent monitors, never taken by `KeyTap`; the card drops its text when it hides.

## Window shots
- Window PNGs with no focus taken: `HALFTYPE_SHOTS=<dir> swift test --disable-keychain --filter WindowShots`.
- Off-screen shots leave out the window's blurred ribbon (a SwiftUI Canvas); judge it from `15` (the whole window at three sizes, at the field and scrolled to the settings).
- ImageRenderer draws no ScrollView, so the `15` shots are a real window ordered in behind everything, never key, and `screencapture -l`.
- Glass suggestions, as drawn over our own field: `halftype-e2e --shots <dir>` (`glass`, `glass-wrap`), and the Tab glint over taken words (`glint-30`, `glint-60`).
- The shots never run a view's `.task` or main-actor `Task` (the test holds the main actor). Draw motion as a function of elapsed time in a `TimelineView`, as `Welcome` does, and any moment can be shot.

## Traps
- **An animation in the window runs whenever the window exists, hidden or behind others:** a `TimelineView(.animation)` with no `paused: !appearsActive` cost a fifth of a core at rest (Tab Motion preview, fixed 7a64185).
- Check a new animation with `ps -o cputime` over 30 s after `open -g -j`.
- Drawing shared by an NSView and a SwiftUI Canvas (`AcceptMotion.draw`) goes into the `CGContext` it's given: `NSGradient` and `NSBezierPath` draw into AppKit's current context, which `withCGContext` doesn't set, so the Canvas shows nothing.
- A test that sets `NSGraphicsContext.current` hides that.
- AX on our own window (Try It) is answered in-process on the asking thread, and SwiftUI crashes off main. Read through `AX.get`, which hops to main for our pid (`AX.own`); a test that blocks main must not wait on the watcher.
- There our ghost panel is a window of the watched app too: its AX notifications reach our observer, so filter them by `GhostPanel.accessibilityID`.
- Since macOS 14 `NSApp.activate()` can't take the front from the active app: after the grant, Halftype came up inactive behind System Settings. `App.tapChanged` uses the deprecated `activate(ignoringOtherApps:)`, which still works; keep it.
- AX also answers `apiDisabled` for a moment after the grant, so `Watcher.attach` retries; check a grant end to end with `tccutil reset Accessibility app.halftype.Halftype` and a real Touch ID.
- Live checks of our own window: launch with `open -a build/Halftype.app --args …`. A binary started from the shell never becomes the front app, so the watcher binds to whatever was in front.
