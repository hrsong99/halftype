/// Saved typing (docs/pricing.md): one visit to a field, from the first read to leaving it or its emptying, keeps what the user
/// added during it, with what came before as the training prompt. Text typed and erased within the visit is kept only in its `Edit`s, with
/// Save Typing History on.
public enum Visit {
    /// The span that changed between arrival and departure, and the field's text before it. Nil if nothing was added.
    /// shortcut: edits in two places keep the text between them too, which `keeps` drops once that's over half; diff by words if it matters.
    public static func added(from arrival: String, to departure: String) -> (before: String, text: String)? {
        edit(from: arrival, to: departure).flatMap { $0.new.isEmpty ? nil : (String(departure.prefix($0.at)), $0.new) }
    }

    /// One change to a field in a visit, `ms` into it: `new` took the place of `old` after its first `at` characters. `fix`: Vibe Typing's, as it
    /// went in; the next read's change shows it again, with whatever was typed alongside.
    public struct Edit: Codable, Equatable, Sendable {
        public var ms: Int, at: Int, old: String, new: String, fix = false
        public init(ms: Int, at: Int, old: String, new: String, fix: Bool = false) { (self.ms, self.at, self.old, self.new, self.fix) = (ms, at, old, new, fix) }
    }

    /// What changed from one text to the other, as one span. Nil if nothing did.
    public static func edit(from a: String, to b: String, ms: Int = 0) -> Edit? {
        let a = Array(a), d = Array(b)
        var start = 0
        while start < a.count, start < d.count, a[start] == d[start] { start += 1 }
        var end = 0  // Common tail, not overlapping the head.
        while end < a.count - start, end < d.count - start, a[a.count - 1 - end] == d[d.count - 1 - end] { end += 1 }
        guard start < a.count - end || start < d.count - end else { return nil }
        return Edit(ms: ms, at: start, old: String(a[start..<(a.count - end)]), new: String(d[start..<(d.count - end)]))
    }

    /// Whether a change takes out only text added since `arrival`, which the field said when the visit began and says `latest` now. A field of
    /// only blanks had none to take: T3 holds a newline when empty, and the first letter typed takes its place. Not once the span added holds some of
    /// `arrival`, typed around: there's no telling which of it goes.
    public static func within(_ edit: Edit, typedOver arrival: String, _ latest: String) -> Bool {
        if edit.old.isEmpty || arrival.allSatisfy(\.isWhitespace) { return true }
        guard let added = Visit.edit(from: arrival, to: latest), added.old.isEmpty else { return false }
        return edit.at >= added.at && edit.at + edit.old.count <= added.at + added.new.count
    }

    /// Adds a read's change to a visit's history. Keys typed on from where the last change ended join it, so a run of typing is one change.
    public static func append(_ edit: Edit, to history: inout [Edit]) {
        if let last = history.last, !last.fix, !edit.fix, edit.old.isEmpty, edit.at == last.at + last.new.count { history[history.count - 1].new += edit.new } else { history.append(edit) }
    }

    /// Kept: two words or more, which also leaves out codes and passwords typed into plain fields, and at least half of it typed
    /// key by key, Tabs' words included, which leaves out pastes. 2-set Korean takes more keys than characters, so it passes.
    public static func keeps(_ text: String, keys: Int) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace).filter { $0.contains(where: Word.isPart) }
        return words.count >= 2 && keys * 2 >= text.count
    }

    /// One read's new text came from more than the keys since the last read: a paste, or text put in by the host or another app.
    /// A few characters of slack for a host's own autocorrect and smart quotes. Any such change and the visit isn't kept.
    public static func pasted(_ inserted: String, keys: Int) -> Bool { inserted.count > keys + 3 }

    /// A Vibe Typing fix that went in: `new` replaced `old` after the field's first `at` characters. The end they share (keys typed since the
    /// read) is left out, so erasing those doesn't count as editing over the fix. A character stays on each side: an empty one would match anywhere.
    public struct Swap: Equatable, Sendable {
        public var at: Int, old: String, new: String
        public init(at: Int, old: String, new: String) {
            let shared = max(0, min(zip(old.reversed(), new.reversed()).prefix { $0 == $1 }.count, old.count - 1, new.count - 1))
            (self.at, self.old, self.new) = (at, String(old.dropLast(shared)), String(new.dropLast(shared)))
        }
    }

    /// `text` as it was typed: the swaps taken back, last first. One a read never showed, or that was undone, is skipped. Nil once one is neither
    /// there nor undone, as when the writer edited over it: a wrong pair is worse than none. The watcher asks at each read, so one edited over
    /// and typed back the same is caught when a read fell between.
    /// shortcut: a fix erased and retyped the same between two reads (held Backspace while the host is slow) pairs wrongly; count Backspaces if scores show it.
    public static func typed(_ text: String, undoing swaps: [Swap]) -> String? {
        var chars = Array(text)
        for swap in swaps.reversed() {
            func there(_ s: String) -> Bool { swap.at >= 0 && swap.at + s.count <= chars.count && chars[swap.at...].starts(with: s) }
            if there(swap.new) { chars.replaceSubrange(swap.at..<(swap.at + swap.new.count), with: swap.old) } else if !there(swap.old) { return nil }
        }
        return String(chars)
    }

    /// The prompt a record trains on, as `Prompt.make` lays it out: the screen's text, a blank line, then the field's, cut to the window.
    public static func context(screen: String, before: String) -> String {
        String((screen.isEmpty ? before : screen + "\n\n" + before).suffix(Prompt.windowChars))
    }
}
