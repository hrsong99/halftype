import Foundation

/// A sloppily typed stretch and what it was meant as, to swap in as you type. The reading is `Fixer`'s.
public struct Fix: Equatable, Sendable {
    /// How a start of the typed text reads, and how many of its characters that is.
    public struct Reading: Equatable, Sendable {
        public var text: String, keys: Int
        public init(text: String, keys: Int) { (self.text, self.keys) = (text, keys) }
    }
    /// What `Fixer` makes of a line so far: the start that has settled, the longest that is likely right, and all of it but a half-typed last
    /// word, for when you stop.
    public struct Answer: Equatable, Sendable {
        public var settled: Reading?, likely: Reading?, ending: Reading?
        public init(settled: Reading?, likely: Reading?, ending: Reading?) { (self.settled, self.likely, self.ending) = (settled, likely, ending) }
    }
    /// Words next to each other that changed together, as typed and as put right.
    public struct Change: Equatable, Sendable {
        public var typed: String, fixed: String
        public init(typed: String, fixed: String) { (self.typed, self.fixed) = (typed, fixed) }
    }
    /// The field's last characters, as they stand there, and what takes their place. Both are empty when the field says it already.
    public var old: String
    public var new: String
    /// What `Done` is told once it's in.
    public var settles: Done.Start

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

    /// The caret's line as it was typed, whatever has been put right in it since: what `Fixer` reads, and how its answer goes into the field.
    public struct Line: Equatable, Sendable {
        /// The field when this was asked, what comes before the part to read, and that part as typed.
        public var field: String, context: String, typed: String
        /// The field's start that has been read before, how many of `typed` it took, and what was changed in those. `changes`: in what's before them.
        fileprivate var text: String, covered: Int, loose: [Change], changes: [Change]

        /// What's ready to go in, if anything: what is likely right. Not if that's less than is in already, which would go back to as typed; then
        /// what has settled only stops changing.
        public func ready(_ answer: Answer, mine: Set<String> = []) -> Fix? {
            let sure = [answer.settled, answer.likely].compactMap { $0 }.max { $0.keys < $1.keys }
            return sure.flatMap { fix($0, settled: answer.settled, mine: mine) } ?? answer.settled.flatMap { settled in
                fix(settled, settled: settled, mine: mine) ?? start(settled, mine).map { Fix(old: "", new: "", settles: $0) }
            }
        }
        /// All of it as best read, for a pause or a Return.
        public func ending(_ answer: Answer, mine: Set<String> = []) -> Fix? { answer.ending.flatMap { fix($0, settled: answer.settled, mine: mine) } }

        /// Makes the field say what its line was read as, with the keys after the reading as typed. Nil when it does already.
        private func fix(_ reading: Reading, settled: Reading?, mine: Set<String>) -> Fix? {
            // A space after the last word is still to be read: a comma may take its place.
            let keys = reading.keys - typed.prefix(reading.keys).reversed().prefix { $0 == " " }.count
            guard keys >= covered else { return nil }
            let all = Fix.right(typed, Reading(text: reading.text, keys: keys), mine: mine)
            // Compared as keys, as the host may have curled a quote, which stays as it is.
            let was = Fix.keys(field), now = Fix.keys(context) + all.text + typed.dropFirst(keys)
            var same = zip(was, now).prefix { $0 == $1 }.count
            if same == was.count, same == now.count { return nil }
            if same == was.count || same == now.count { same = max(0, min(was.count, now.count) - 1) }
            guard same < was.count, same < now.count else { return nil }
            let new = String(now[same...]), after = field.prefix(same) + new, text = String(after.prefix(context.count + all.text.count))
            let line = Line(field: String(after), context: context, typed: typed, text: text, covered: keys, loose: all.changes, changes: changes)
            // A number beside a slip can keep both as typed, after the slip alone was put right.
            guard let start = settled == nil ? line.start : line.start(settled!, mine) else { return nil }
            return Fix(old: String(field.dropFirst(same)), new: new, settles: start)
        }

        /// The field as it stands, all that was read of it still open to change.
        private var start: Done.Start {
            Done.Start(text: text, changes: changes, loose: .init(shown: text.count - context.count, typed: String(typed.prefix(covered)), changes: loose))
        }
        /// The same, but done with what has settled. Nil if the field doesn't say that.
        private func start(_ settled: Reading, _ mine: Set<String>) -> Done.Start? {
            let part = Fix.right(typed, settled, mine: mine), shown = Fix.keys(field).dropFirst(context.count), kept = context.count + part.text.count
            guard shown.starts(with: part.text), shown.dropFirst(part.text.count).first.map({ $0 == " " }) ?? true else { return nil }
            guard text.count > kept, covered > settled.keys else { return Done.Start(text: String(field.prefix(kept)), changes: changes + part.changes) }
            return Done.Start(text: text, changes: changes + part.changes, loose: .init(shown: text.count - kept, typed: String(typed.prefix(covered).dropFirst(settled.keys)), changes: Array(loose.dropFirst(part.changes.count))))
        }
    }

    /// The start of `typed` that was read, put right. Only case or punctuation differing is the writer's style. Words that don't change keep their
    /// spelling, and so do `mine`, the words they've put back before, and any with a number in it: alone if it's clear which word each became.
    static func right(_ typed: String, _ reading: Reading, mine: Set<String> = []) -> (text: String, changes: [Change]) {
        let part = String(typed.prefix(reading.keys))
        func stays(_ word: String) -> Bool { mine.contains(bare(word)) || isExact(word) }
        let runs = align(part.split(separator: " ").map(String.init), reading.text.split(separator: " ").map(String.init)).flatMap { run in
            guard run.changed, run.was.contains(where: stays) else { return [run] }
            // Word for word only if no letter may have crossed a space put in the wrong place ("5p mtoday"), or it would be lost or come twice.
            let clear = run.was.count == run.now.count && zip(run.was, run.now).allSatisfy { mine.contains(bare($0)) || !isExact($0) || bare($0).count == bare($1).count }
            guard clear else { return [(was: run.was, now: run.was, changed: false)] }
            return zip(run.was, run.now).map { stays($0) ? ([$0], [$0], false) : ([$0], [$1], true) }
        }
        let changes = runs.filter(\.changed).map { Change(typed: $0.was.joined(separator: " "), fixed: $0.now.joined(separator: " ")) }
        guard !changes.isEmpty, reading.text.contains(where: \.isLetter) else { return (part, []) }
        // The spaces at either end are the writer's.
        let lead = String(part.prefix { $0 == " " }), tail = part.hasSuffix(" ") ? " " : ""
        return (lead + runs.flatMap { $0.changed ? $0.now : $0.was }.joined(separator: " ") + tail, changes)
    }

    private static func keys(_ text: String) -> [Character] { text.map { key($0) ?? $0 } }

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

    /// One slip apart, case aside: a key wrong, missing or extra, or two keys swapped. A word one slip from a real one is a typo of it.
    public static func oneSlip(_ a: String, _ b: String) -> Bool {
        let a = Array(a.lowercased()), b = Array(b.lowercased())
        guard a != b, abs(a.count - b.count) <= 1 else { return false }
        let start = zip(a, b).prefix { $0 == $1 }.count
        if a.count != b.count { return (a.count > b.count ? a : b).enumerated().filter { $0.offset != start }.map(\.element) == (a.count > b.count ? b : a) }
        if a[(start + 1)...] == b[(start + 1)...] { return true }
        return start + 1 < a.count && a[start] == b[start + 1] && a[start + 1] == b[start] && a[(start + 2)...] == b[(start + 2)...]
    }
}

private extension CollectionDifference.Change {
    var at: Int { switch self { case .insert(let at, _, _), .remove(let at, _, _): at } }
}

/// The start of a field that has been read: what was there before, what has settled, what is put right but may change again as more is typed, and
/// what the writer went back to, which is theirs. Going back into it also says which words came out wrong: that's how their own words are learnt.
public struct Done: Equatable, Sendable {
    public struct Start: Equatable, Sendable {
        /// The last `shown` characters of `text`, how they were typed, and what was changed in them: to be read again with what follows.
        struct Loose: Equatable, Sendable { var shown: Int, typed: String, changes: [Fix.Change] }
        public var text: String
        var changes: [Fix.Change] = [], loose: Loose?
    }
    /// A word the writer put in by hand where another stood. `restored`: it's what they had typed, before a fix changed it.
    public struct Lesson: Equatable, Sendable {
        public var word: String, instead: String, restored: Bool
        public init(word: String, instead: String, restored: Bool) { (self.word, self.instead, self.restored) = (word, instead, restored) }
    }
    public private(set) var text: String
    private var loose: Start.Loose?
    /// What `text` was when the writer went back into it, until they are past it again. Nothing is fixed meanwhile.
    private var was: String?
    private var latest: String
    private var changes: [Fix.Change] = []
    public var isOpen: Bool { was != nil }

    public init(_ text: String) { (self.text, latest) = (text, text) }

    /// A fix is in. The field may have been read with it before this was told, which isn't the writer going back.
    public mutating func settle(_ start: Start) {
        guard was == nil || latest.hasPrefix(start.text) else { return }
        (text, loose, was) = (start.text, start.loose, nil)
        changes += start.changes
    }
    /// All of `text` is left as it stands.
    public mutating func settle(_ text: String) { if was == nil { settle(Start(text: text, changes: loose?.changes ?? [])) } }

    /// The line to read in a field that reads `before`, as typed. Nil when there's nothing to fix.
    public func line(_ before: String) -> Fix.Line? {
        guard was == nil, before.hasPrefix(text) else { return nil }
        if let loose {
            let kept = String(text.dropLast(loose.shown))
            // Once a line break, a mention or the like has followed, what's before it is left as it stands.
            if let (context, typed) = Fix.open(kept + loose.typed + before.dropFirst(text.count), kept: kept), context.count <= kept.count {
                return Fix.Line(field: before, context: context, typed: typed, text: text, covered: kept.count + loose.typed.count - context.count, loose: loose.changes, changes: [])
            }
        }
        return Fix.open(before, kept: text).map { Fix.Line(field: before, context: $0, typed: $1, text: text, covered: max(0, text.count - $0.count), loose: [], changes: loose?.changes ?? []) }
    }

    /// Each read of the field.
    public mutating func follow(before: String, after: String, pasted: Bool = false) -> [Lesson] {
        latest = before + after
        if pasted {
            (was, text, loose) = (nil, before, nil)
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
        (was, text, loose, changes) = (nil, before, nil, [])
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
                let typed = (changes + (loose?.changes ?? [])).filter { Self.words($0.fixed).contains { Fix.bare($0) == stood } }.flatMap { Self.words($0.typed).map(Fix.bare) }
                let restored = typed.contains(bare)
                return restored || ([stood] + typed).contains { Self.near($0, bare) } ? Lesson(word: word, instead: stood, restored: restored) : nil
            }
        }
    }

    /// A third of the letters apart at most, or one. Two swapped are one.
    private static func near(_ a: String, _ b: String) -> Bool {
        let diff = b.difference(from: a)
        return max(diff.insertions.count, diff.removals.count) <= max(1, min(a.count, b.count) / 3)
    }
}
