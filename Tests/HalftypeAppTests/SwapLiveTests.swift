import AppKit
import HalftypeCore
import Synchronization
import Testing
@testable import HalftypeApp

private let browser = ProcessInfo.processInfo.environment["HALFTYPE_SWAP_PID"].flatMap { pid_t($0) }

/// The swap in Chromium's editors, for real: docs/live-swap/README.md.
@Suite(.enabled(if: browser != nil), .serialized) @MainActor struct SwapLiveTests {
    static let cases = ["one", "paragraphs", "blank", "code", "broken", "wrapped", "chip", "emoji", "area"]
    let app = AXUIElementCreateApplication(browser ?? 0)

    nonisolated func walk(_ e: AXUIElement, _ depth: Int = 0, _ found: (AXUIElement) -> Bool) -> AXUIElement? {
        if found(e) { return e }
        guard depth < 40 else { return nil }
        for child in AX.get(e, "AXChildren") as? [AXUIElement] ?? [] { if let hit = walk(child, depth + 1, found) { return hit } }
        return nil
    }
    func wait(_ seconds: Double = 5, _ ready: () -> Bool) async -> Bool {
        let end = Date() + seconds
        while Date() < end { if ready() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return ready()
    }
    /// What each editor itself holds, from the page's title.
    func truth(_ id: String) -> String? {
        for window in AX.get(app, "AXWindows") as? [AXUIElement] ?? [] {
            guard let title = AX.get(window, "AXTitle") as? String, let from = title.range(of: "swap {"), let to = title.lastIndex(of: "}"),
                  let all = try? JSONDecoder().decode([String: String].self, from: Data(title[title.index(before: from.upperBound)...to].utf8)) else { continue }
            return all[id]?.replacingOccurrences(of: "\u{00A0}", with: " ")
        }
        return nil
    }

    /// The keyboard in `e`, with the caret at the end of `line`, its last.
    func caretToEnd(_ e: AXUIElement, _ id: String, _ line: String) async throws {
        // In front isn't enough: Chromium takes no key until the page's own window has the keyboard, and it alone knows.
        let window = AX.get(e, "AXWindow").map { $0 as! AXUIElement }
        let focused = await wait(3) {
            if truth("state")?.hasPrefix("focus true") == true { return true }
            _ = AXUIElementSetAttributeValue(app, "AXFrontmost" as CFString, kCFBooleanTrue)
            if let window {
                AXUIElementPerformAction(window, "AXRaise" as CFString)
                _ = AXUIElementSetAttributeValue(window, "AXMain" as CFString, kCFBooleanTrue)
            }
            usleep(100_000)
            return false
        }
        if !focused {
            for w in AX.get(app, "AXWindows") as? [AXUIElement] ?? [] { print("window \((AX.get(w, "AXTitle") as? String ?? "-").prefix(40)), \(AX.get(w, "AXSubrole") as? String ?? "-"), main \(AX.get(w, "AXMain") as? Bool ?? false), focused \(AX.get(w, "AXFocused") as? Bool ?? false)") }
            print("front: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "-"), page: \(truth("state") ?? "-")")
        }
        try #require(focused, "the page never got the keyboard")
        _ = AXUIElementSetAttributeValue(e, "AXFocused" as CFString, kCFBooleanTrue)
        let ready = await wait(2) {
            if Reader.read(e)?.field.before.hasSuffix(line) == true { return true }
            for down in [true, false] {  // ⌘↓, as a person would: focus through Accessibility leaves the caret at the start.
                let key = CGEvent(keyboardEventSource: nil, virtualKey: 125, keyDown: down)!
                key.flags = .maskCommand
                key.postToPid(browser!)
            }
            usleep(40000)
            return false
        }
        let range = AX.range(AX.get(e, "AXSelectedTextRange"))
        if !ready { print("\(id): page \(truth("state") ?? "-"), role \(AX.get(e, "AXRole") as? String ?? "-"), settable \(AX.valueIsSettable(e)), focused \(AX.get(e, "AXFocused") as? Bool ?? false), range \(range?.location ?? -1)+\(range?.length ?? -1), value \(String(reflecting: AX.get(e, "AXValue") as? String)), up to the caret \(String(reflecting: AX.string(e, length: range?.location ?? 0))), read \(String(describing: Reader.read(e)))") }
        try #require(ready, "the caret isn't at the end of \(id)")
    }

    /// Once one case fails the rest are skipped: this holds the user's keyboard.
    static var failed = false
    /// Typed at `gap` ms a key, or at 0 in bursts of three with nothing between, so that some are still on their way in when a fix is ready, through the whole path: real key events, the real tap, reads of the real field. Only the model is a fake, which takes
    /// 40 ms as the real one does. What was in the field before stays as it is, slips and all.
    @Test(arguments: cases.map { ($0, 60) } + [("one", 25), ("wrapped", 25), ("area", 25), ("one", 0), ("wrapped", 0), ("area", 0)]) func fixesWhatIsTyped(_ id: String, _ gap: Int) async throws {
        guard !Self.failed else { return }
        Self.failed = true
        try #require(AXIsProcessTrusted())
        _ = AXUIElementSetAttributeValue(app, Priming.enhanced as CFString, kCFBooleanTrue)
        var field: AXUIElement?
        #expect(await wait(15) {
            field = walk(app) { Reader.textRoles.contains(AX.get($0, "AXRole") as? String ?? "") && AX.get($0, "AXDescription") as? String == id }
            return field != nil
        }, "no field \(id)")
        #expect(await wait { truth(id) != nil }, "the page's title never came")
        let e = try #require(field), before = try #require(truth(id))
        try await caretToEnd(e, id, " ")

        let tap = KeyTap(), panel = QuietPanel(), watcher = Watcher(tap: tap, panel: panel), model = CountingCompleter("")
        model.slips = ["teh": "the", "wrold": "world", "fo": "of"]
        model.guesses = true
        model.answering = { answer in DispatchQueue.global().asyncAfter(deadline: .now() + 0.04, execute: answer) }
        watcher.completer = model
        watcher.fixes.store(true, ordering: .relaxed)
        let went = Mutex<(in: Int, refused: Int, ms: [Int])>((0, 0, [])), select = tap.select, fixed = tap.onFixed
        tap.select = { swap in
            let began = Date(), out = select(swap)
            went.withLock { $0.ms.append(Int(Date().timeIntervalSince(began) * 1000)) }
            return out
        }
        tap.onFixed = { swap, done in
            went.withLock { if done { $0.in += 1 } else { $0.refused += 1 } }
            fixed?(swap, done)
        }
        try #require(tap.start(), "no tap")
        defer { tap.stop(); watcher.unbind() }
        watcher.bind(pid: browser!)
        try #require(await wait(2) { watcher.queue.sync { watcher.focused.map { CFEqual($0, e) } ?? false } }, "not the focused field")
        await watcher.settle()

        for (n, c) in "teh end fo teh wrold is teh end ".enumerated() {
            // Never into the user's own app.
            try #require(NSWorkspace.shared.frontmostApplication?.processIdentifier == browser, "the browser isn't in front")
            let units = Array(String(c).utf16)
            for down in [true, false] {
                let key = CGEvent(keyboardEventSource: nil, virtualKey: c == " " ? 49 : 0, keyDown: down)!
                key.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                key.post(tap: .cghidEventTap)
            }
            if gap > 0 || n % 3 == 2 { try await Task.sleep(for: .milliseconds(gap > 0 ? gap : 90)) }
            watcher.scheduleUpdate()
        }
        let expected = before + "the end of the world is the end "
        let landed = await wait(3) { watcher.scheduleUpdate(); return truth(id) == expected }
        print("\(id), \(gap) ms a key: \(went.withLock { "\($0.in) swaps, \($0.refused) refused, held the keys for \($0.ms) ms" })")
        if !landed {  // Where the path stopped: invented text, so it can be printed.
            let s = tap.state.withLock { "generation \($0.generation), keys typed \($0.typed), last typed \(String(reflecting: $0.recent)), a fix armed \($0.swap != nil), pending \($0.pending != nil)" }
            print("\(id): \(s), can take \(tap.canTake), lines read \(model.lines.withLock { $0.suffix(3) }), field \(String(reflecting: Reader.read(e)?.field.before.suffix(60)))")
        }
        try #require(landed, "\(id) holds \(truth(id) ?? "nothing")")
        Self.failed = false
        watcher.hideNow()
    }

    /// A host that shows something else selected, or nothing, keeps its text and gets its caret back.
    @Test func textThatIsNotThereIsNeverReplaced() async throws {
        guard !Self.failed else { return }
        let e = try #require(walk(app) { AX.get($0, "AXDescription") as? String == "one" })
        try await caretToEnd(e, "one", " ")
        let held = try #require(Reader.read(e)?.field.before), page = truth("one")
        let began = Date()
        #expect(AX.select(e, at: held.utf16.count - 4, "nope") == .no)
        let took = Int(Date().timeIntervalSince(began) * 1000), range = AX.range(AX.get(e, "AXSelectedTextRange"))
        // At once, not in a while: the next key comes right behind.
        print("refused in \(took) ms, caret \(range?.location ?? -1)+\(range?.length ?? -1) of \(held.utf16.count), page: \(truth("state") ?? "-")")
        #expect(took > 150, "it never got as far as selecting")
        #expect(range?.location == held.utf16.count && range?.length == 0)
        #expect(truth("one") == page)
    }
}
