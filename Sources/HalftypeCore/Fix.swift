import Foundation

/// A sloppily typed stretch and what it was meant as, to swap in as you type. The reading is `Fixer`'s.
public struct Fix: Equatable, Sendable {
    /// How a start of the typed text reads, and how many of its characters that is.
    public struct Reading: Equatable, Sendable {
        public var text: String, keys: Int
        public init(text: String, keys: Int) { (self.text, self.keys) = (text, keys) }
    }
    /// What `Fixer` makes of a line so far: the start that has settled, and all of it but a half-typed last word, for when you stop.
    public struct Answer: Equatable, Sendable {
        public var settled: Reading?, ending: Reading?
        public init(settled: Reading?, ending: Reading?) { (self.settled, self.ending) = (settled, ending) }
    }
    /// Words next to each other that changed together, as typed and as put right.
    public struct Change: Equatable, Sendable {
        public var typed: String, fixed: String
        public init(typed: String, fixed: String) { (self.typed, self.fixed) = (typed, fixed) }
    }
    /// The field's last characters, as they stand there, and what takes their place. Neither is empty.
    public var old: String
    public var new: String
    public var changes: [Change]
    /// How much of the end of `new` wasn't read yet, and stays as typed.
    public var rest: Int

    /// Characters read at most, dropped from the front in steps, as each new start reads the line afresh.
    static let most = 600, step = 300

    /// The part of the caret's line to read: typed since `kept`, the field's start that is done with (`Done`). Keys are ASCII, so it starts after the last character that isn't, and after the last `isCode`. The spaces before it are part of it, as a prompt
    /// never ends in one. Nil when there's nothing to fix.
    public static func open(_ before: String, kept: String) -> (context: String, typed: String)? {
        let text = Array(before)
        var start = zip(text, kept).prefix { $0 == $1 }.count
        // Never from the middle of a word.
        if start < text.count, !text[start].isWhitespace { while start > 0, !text[start - 1].isWhitespace { start -= 1 } }
        if let last = text[start...].lastIndex(where: { key($0) == nil }) { start = last + 1 }
        if let code = text[start...].split(whereSeparator: \.isWhitespace).last(where: { isCode(String($0)) }) { start = code.endIndex }
        if text.count - start > most {
            start += (text.count - start - most + step - 1) / step * step
            while start < text.count, text[start] != " " { start += 1 }
        }
        while start > 0, text[start - 1] == " " { start -= 1 }
        let typed = String(text[start...].map { key($0)! })
        return typed.contains(where: \.isLetter) ? (String(text[..<start]), typed) : nil
    }

    /// A mention, an address, a path, markup or code: never read or retyped, as it may be a link by now, or have a menu open that a Return is
    /// meant for. Nobody's sloppy typing had one by accident (585 words, bench/garble).
    public static func isCode(_ word: String) -> Bool { core(word).contains { "@#/\\`*_<>{}[]|~:".contains($0) } }
    /// A number, an amount, a code or a site: a slip in one can't be told from how it should be.
    private static func isExact(_ word: String) -> Bool { core(word).contains { $0.isNumber || $0 == "." } }
    /// Typed, it may turn what's around it into formatting.
    public static func marksUp(_ typed: String) -> Bool { typed.contains { "`*_~[]".contains($0) } }
    private static func core(_ word: String) -> Substring {
        var word = word[...]
        while let last = word.last, ".,:;!?)\"'’”".contains(last) { word.removeLast() }
        return word.drop { "(\"'‘“.".contains($0) }
    }

    /// The key that types it: itself, or the straight quote for one the host curled. Nil for a line break and anything not on the keyboard.
    private static func key(_ c: Character) -> Character? {
        switch c {
        case "’", "‘": "'"
        case "“", "”": "\""
        default: c.asciiValue.map { (32..<127).contains($0) } == true ? c : nil
        }
    }

    /// The swap that makes the start of `typed`, the end of `before`, say what it was read as. Nil when only case or punctuation differs, which is
    /// the writer's style. Words that don't change keep their spelling, and so do `mine`, the words they've put back before, and any with a number in it.
    public static func make(before: String, typed: String, reading: Reading, mine: Set<String> = []) -> Fix? {
        let part = typed.prefix(reading.keys), rest = typed.count - part.count
        let runs = align(part.split(separator: " ").map(String.init), reading.text.split(separator: " ").map(String.init)).map { run in
            run.changed && run.was.contains { mine.contains(bare($0)) || isExact($0) } ? (was: run.was, now: run.was, changed: false) : run
        }
        let changes = runs.filter(\.changed).map { Change(typed: $0.was.joined(separator: " "), fixed: $0.now.joined(separator: " ")) }
        guard !changes.isEmpty, reading.text.contains(where: \.isLetter) else { return nil }
        // The spaces at either end are the writer's.
        let lead = String(part.prefix { $0 == " " }), tail = part.hasSuffix(" ") ? " " : ""
        let typedKeys = Array(part), meant = Array(lead + runs.flatMap { $0.changed ? $0.now : $0.was }.joined(separator: " ") + tail)
        var same = zip(typedKeys, meant).prefix { $0 == $1 }.count
        if same == meant.count || same == typedKeys.count { same = max(0, min(meant.count, typedKeys.count) - 1) }
        guard same < typedKeys.count, same < meant.count else { return nil }
        return Fix(old: String(before.suffix(typedKeys.count - same + rest)), new: String(meant[same...]) + before.suffix(rest), changes: changes, rest: rest)
    }

    /// Whether a field that reads `before` shows all that was typed. A key can be past us and not yet in the field, and a fix made without it would
    /// lose it or put it in the wrong place. `typed`: the last characters typed with nothing else done since. False when it can't be told: too few
    /// of them, the host changed them, or they repeat, so that one missing wouldn't show. After a pause (`quiet`) the last few are enough, but not fewer: a
    /// page can hang for longer than that and still answer for what it held.
    public static func shows(_ before: String, typed: String, quiet: Bool = false) -> Bool {
        func plain(_ text: some StringProtocol) -> [Character] { text.lowercased().map { $0 == "\u{00A0}" ? " " : key($0) ?? $0 } }
        let typed = plain(typed), end = typed.suffix(8), few = typed.suffix(3)
        if quiet { return plain(before.suffix(few.count)) == Array(few) }
        guard end.count >= 3, plain(before.suffix(8)).suffix(end.count) == end else { return false }
        return !(1...8).contains { missing in
            let known = min(end.count, typed.count - missing)
            return known > 0 && typed.dropLast(missing).suffix(known) == end.suffix(known)
        }
    }
    /// How many of the last characters typed `shows` can use.
    public static let recent = 16

    /// The last `most` characters of `text` or fewer, cut in steps, so the start holds as the text grows and what was read of it can be used again.
    public static func tail(_ text: String, most: Int = 800, step: Int = 400) -> String {
        text.count <= most ? text : String(text.dropFirst((text.count - most + step - 1) / step * step))
    }

    /// Two versions of a text word by word, as runs that are the same or not. Case and punctuation don't count.
    static func align(_ was: [String], _ now: [String]) -> [(was: [String], now: [String], changed: Bool)] {
        let diff = now.map(bare).difference(from: was.map(bare))
        let gone = Set(diff.removals.map(\.at)), come = Set(diff.insertions.map(\.at))
        var out: [(was: [String], now: [String], changed: Bool)] = [], i = 0, j = 0
        func add(_ a: [String], _ b: [String], _ changed: Bool) {
            if out.last?.changed == changed { out[out.count - 1].was += a; out[out.count - 1].now += b } else { out.append((a, b, changed)) }
        }
        while i < was.count || j < now.count {
            if gone.contains(i) { add([was[i]], [], true); i += 1 } else if come.contains(j) { add([], [now[j]], true); j += 1 } else { add([was[i]], [now[j]], false); i += 1; j += 1 }
        }
        return out
    }

    /// A word without its case and punctuation.
    public static func bare(_ word: String) -> String { word.lowercased().filter { $0.isLetter || $0.isNumber } }
}

private extension CollectionDifference.Change {
    var at: Int { switch self { case .insert(let at, _, _), .remove(let at, _, _): at } }
}

/// The start of a field that fixing is done with: what was there before, what has settled, and what the writer went back to, which is theirs.
/// Going back into it also says which words came out wrong: that's how their own words are learnt.
public struct Done: Equatable, Sendable {
    /// A word the writer put in by hand where another stood. `restored`: it's what they had typed, before a fix changed it.
    public struct Lesson: Equatable, Sendable {
        public var word: String, instead: String, restored: Bool
        public init(word: String, instead: String, restored: Bool) { (self.word, self.instead, self.restored) = (word, instead, restored) }
    }
    public private(set) var text: String
    /// What `text` was when the writer went back into it, until they are past it again. Nothing is fixed meanwhile.
    private var was: String?
    private var latest: String
    private var changes: [Fix.Change] = []
    public var isOpen: Bool { was != nil }

    public init(_ text: String) { (self.text, latest) = (text, text) }

    public mutating func settle(_ text: String, _ changes: [Fix.Change] = []) {
        guard was == nil else { return }
        self.text = text
        self.changes += changes
    }

    /// Each read of the field.
    public mutating func follow(before: String, after: String, pasted: Bool = false) -> [Lesson] {
        latest = before + after
        if pasted {
            (was, text) = (nil, before)
            return []
        }
        guard was != nil || !before.hasPrefix(text) else { return [] }
        let old = was ?? text
        was = old
        if before.hasPrefix(old) { was = nil; return [] }  // Only looked, or undone and redone.
        // Past it again once the line's end has a whole word that wasn't there.
        guard after.allSatisfy(\.isWhitespace), let last = before.last, !last.isLetter, !last.isNumber, last != "'", last != "’" else { return [] }
        let (a, b) = (Self.words(old), Self.words(before))
        guard b.count > zip(a, b).prefix(while: { Fix.bare($0) == Fix.bare($1) }).count else { return [] }
        let lessons = learn(old, before)
        (was, text, changes) = (nil, before, [])
        return lessons
    }

    /// The field was left, or emptied as when a message is sent.
    public mutating func leave() -> [Lesson] {
        defer { self = Done("") }
        return was.map { learn($0, latest) } ?? []
    }

    private static func words(_ text: String) -> [String] { text.split(whereSeparator: \.isWhitespace).map(String.init).filter { !Fix.bare($0).isEmpty } }

    /// Only a word put in place of one it resembles, or of what was typed there: anything else is the writer changing their mind.
    private func learn(_ old: String, _ new: String) -> [Lesson] {
        Fix.align(Self.words(old), Self.words(new)).filter { $0.changed && !$0.was.isEmpty }.flatMap { run in
            run.now.enumerated().compactMap { i, now -> Lesson? in
                let word = now.trimmingCharacters(in: .punctuationCharacters), bare = Fix.bare(word), stood = Fix.bare(run.was[min(i, run.was.count - 1)])
                guard bare.count > 1, word.contains(where: \.isLetter), word.allSatisfy(\.isASCII) else { return nil }
                let typed = changes.filter { Self.words($0.fixed).contains { Fix.bare($0) == stood } }.flatMap { Self.words($0.typed).map(Fix.bare) }
                let restored = typed.contains(bare)
                return restored || ([stood] + typed).contains { Self.near($0, bare) } ? Lesson(word: word, instead: stood, restored: restored) : nil
            }
        }
    }

    /// A third of the letters apart at most, or one.
    private static func near(_ a: String, _ b: String) -> Bool {
        let a = Array(a), b = Array(b)
        var row = Array(0...b.count)
        for i in 0..<a.count {
            var diagonal = row[0]
            row[0] = i + 1
            for j in 0..<b.count {
                let up = row[j + 1]
                row[j + 1] = min(up + 1, row[j] + 1, diagonal + (a[i] == b[j] ? 0 : 1))
                diagonal = up
            }
        }
        return row[b.count] <= max(1, min(a.count, b.count) / 3)
    }
}
