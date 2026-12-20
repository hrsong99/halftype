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
    @Test(arguments: cases) func swapsExactlyTheOfferedText(_ id: String) async throws {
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
        try await caretToEnd(e, id, "so teh wrold is round ")

        let tap = FakeTap(), panel = QuietPanel(), watcher = Watcher(tap: tap, panel: panel), model = CountingCompleter("")
        model.reading = { $0.replacingOccurrences(of: "teh", with: "the").replacingOccurrences(of: "wrold", with: "world") }
        watcher.completer = model
        watcher.focused = e
        watcher.fixes.store(true, ordering: .relaxed)
        watcher.pause = 0.02
        let why = Mutex<[Watcher.Why]>([])
        watcher.onWhy = { now, _ in why.withLock { $0.append(now) } }
        let real = watcher.read
        // As if typed since focus: the first read finds the field without its last line.
        let first = Atomic<Bool>(true)
        watcher.read = { e in
            guard var reading = real(e) else { return nil }
            if first.exchange(false, ordering: .relaxed) { reading.field.before = String(reading.field.before.dropLast("so teh wrold is round ".count)) }
            return reading
        }
        watcher.scheduleUpdate()
        await watcher.settle()
        tap.state.withLock { $0.typed += 22; $0.generation += 1 }
        // Read again and again, as the host's own notifications have the app do: the first read can come before its caret has a place.
        let offered = await wait(2) { watcher.scheduleUpdate(); return tap.state.withLock { $0.swap != nil } }
        if !offered { let now = Reader.read(e); print("\(id): why \(why.withLock { $0 }), caret \(String(describing: now?.caret)), frame \(String(describing: now?.frame)), before \(String(reflecting: now?.field.before)), after \(String(reflecting: now?.field.after))") }
        try #require(offered, "no offer in \(id): \(model.lines.withLock { $0 })")
        #expect(tap.state.withLock { $0.swap?.old } == "eh wrold is round ")

        let began = Date()
        let took = Mutex<TimeInterval>(-1), select = tap.select
        tap.select = { swap in let ok = select(swap); took.withLock { $0 = ok ? Date().timeIntervalSince(began) : -1 }; return ok }
        #expect(tap.handle(.keyDown, CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true)!) { $0.postToPid(browser!) })
        try #require(took.withLock { $0 } >= 0, "\(id) didn't confirm the selection")
        let expected = before.replacingOccurrences(of: "so teh wrold is round ", with: "so the world is round ")
        let landed = await wait(2) { truth(id) == expected }
        print("\(id): selected in \(Int(took.withLock { $0 } * 1000)) ms, in the page by \(Int(Date().timeIntervalSince(began) * 1000)) ms")
        try #require(landed, "\(id) holds \(truth(id) ?? "nothing")")
        try #require(await wait { Reader.read(e)?.field.before.hasSuffix("so the world is round ") == true }, "the caret is after it")
        Self.failed = false
        watcher.hideNow()
    }

    /// A host that shows something else selected, or nothing, keeps its text and gets its caret back.
    @Test func textThatIsNotThereIsNeverReplaced() async throws {
        guard !Self.failed else { return }
        let e = try #require(walk(app) { AX.get($0, "AXDescription") as? String == "one" })
        try await caretToEnd(e, "one", " is round ")
        let held = try #require(Reader.read(e)?.field.before), page = truth("one")
        let began = Date()
        #expect(!AX.select(e, at: held.utf16.count - 4, "nope"))
        let took = Int(Date().timeIntervalSince(began) * 1000), range = AX.range(AX.get(e, "AXSelectedTextRange"))
        // At once, not in a while: the next key comes right behind.
        print("refused in \(took) ms, caret \(range?.location ?? -1)+\(range?.length ?? -1) of \(held.utf16.count), page: \(truth("state") ?? "-")")
        #expect(took > 150, "it never got as far as selecting")
        #expect(range?.location == held.utf16.count && range?.length == 0)
        #expect(truth("one") == page)
    }
}
