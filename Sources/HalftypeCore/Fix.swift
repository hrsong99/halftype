/// A sloppily typed line and what it was meant as: what to read, and what of the reading is worth offering. The reading is `Fixer`'s.
public struct Fix: Equatable, Sendable {
    /// The field's last characters, as they stand there, and what takes their place. Neither is empty.
    public var old: String
    public var new: String
    /// The offered words, from a few before the first one changed, and which of them changed.
    public var words: [String]
    public var changed: Set<Int>
    /// Words were left out before `words`.
    public var cut: Bool

    /// Characters read at most, dropped from the front in steps, as each new start reads the line afresh.
    static let most = 600, step = 300

    /// The part of the caret's line to read: typed since `kept`, which is the field's start that was there before, or already fixed or
    /// turned down. Keys are ASCII, so it starts after the last character that isn't. The spaces before it are part of it, as a prompt
    /// never ends in one. Nil when there's nothing to fix.
    public static func open(_ before: String, kept: String) -> (context: String, typed: String)? {
        let text = Array(before)
        var start = zip(text, kept).prefix { $0 == $1 }.count
        // Never from the middle of a word.
        if start < text.count, !text[start].isWhitespace { while start > 0, !text[start - 1].isWhitespace { start -= 1 } }
        if let last = text[start...].lastIndex(where: { key($0) == nil }) { start = last + 1 }
        if text.count - start > most {
            start += (text.count - start - most + step - 1) / step * step
            while start < text.count, text[start] != " " { start += 1 }
        }
        while start > 0, text[start - 1] == " " { start -= 1 }
        let typed = String(text[start...].map { key($0)! })
        return typed.contains(where: \.isLetter) ? (String(text[..<start]), typed) : nil
    }

    /// The key that types it: itself, or the straight quote for one the host curled. Nil for a line break and anything not on the keyboard.
    private static func key(_ c: Character) -> Character? {
        switch c {
        case "’", "‘": "'"
        case "“", "”": "\""
        default: c.asciiValue.map { (32..<127).contains($0) } == true ? c : nil
        }
    }

    /// What to offer for `typed`, the end of `before`, read as `reading`. Nil when only case or punctuation differs, which is the writer's
    /// style, or only the word at the caret, which may be half typed and is the suggestion's to finish.
    public static func make(before: String, typed: String, reading: String) -> Fix? {
        let was = words(typed), now = words(reading)
        guard !now.isEmpty, was != now else { return nil }
        if typed.last?.isLetter ?? false, now.starts(with: was.dropLast()) { return nil }
        // The spaces at either end are the writer's.
        let lead = String(typed.prefix { $0 == " " }), tail = typed.hasSuffix(" ") ? " " : ""
        let typedKeys = Array(typed), meant = Array(lead + reading.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ") + tail)
        var same = zip(typedKeys, meant).prefix { $0 == $1 }.count
        if same == meant.count || same == typedKeys.count { same = max(0, min(meant.count, typedKeys.count) - 1) }
        guard same < typedKeys.count, same < meant.count else { return nil }
        let old = String(before.suffix(typedKeys.count - same)), new = String(meant[same...])
        // For the card: the words, and those that weren't typed so.
        let all = reading.split(separator: " ").map(String.init), plain = typed.split(separator: " ").map(String.init)
        let inserted = all.map(bare).difference(from: plain.map(bare)).insertions.map { change -> Int in if case .insert(let at, _, _) = change { at } else { 0 } }
        let from = max(0, (inserted.min() ?? 0) - 3)
        return Fix(old: old, new: new, words: Array(all[from...]), changed: Set(inserted.map { $0 - from }), cut: from > 0)
    }

    private static func bare(_ word: String) -> String { word.lowercased().filter { $0.isLetter || $0.isNumber } }
    private static func words(_ text: String) -> [String] { text.split(separator: " ").map { bare(String($0)) }.filter { !$0.isEmpty } }
}
