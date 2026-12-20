import AppKit
import llama

// Can Halftype's models undo very sloppy typing? Garbles public sentences, decodes them key by key, reports words wrong and ms per key.
//   garble <model.gguf> <sentences.tsv> [key=value ...]        see README.md; run.sh builds and runs it
//   garble <model.gguf> <typed.jsonl> [key=value ...]          real typing saved by type.py, with no garbling added
//   garble <model.gguf> serve                                  for type.py: a line's keys in, its reading out, as JSON lines
// The decoder is the app's own, Sources/HalftypeEngine/Fixer.swift, compiled in.

// MARK: Settings

var opt: [String: String] = [:]
for a in CommandLine.arguments.dropFirst(3) { let p = a.split(separator: "=", maxSplits: 1); opt[String(p[0])] = String(p[1]) }
func number(_ k: String, _ d: Float) -> Float { opt[k].map { Float($0)! } ?? d }
/// A key as pressed. The reader gets only the letters, as the app does; the times are for how far behind it runs.
struct Key { var char: UInt8, ms: Float }
func lower(_ c: UInt8) -> UInt8 { Fixer.lower(c) }

// MARK: Garbling

struct Random { var s: UInt64
    mutating func next() -> UInt64 { s &+= 0x9E3779B97F4A7C15; var z = s; z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB; return z ^ (z >> 31) }
    mutating func unit() -> Float { Float(next() >> 40) / Float(1 << 24) }
    mutating func gauss() -> Float { sqrt(-2 * log(max(unit(), 1e-9))) * cos(2 * .pi * unit()) }
}
/// `gap`: ms between letters. `jitter`: how far, in ms, each press strays from its time, which is what swaps letters.
/// `slip`: chance per letter of a neighbour's key (about 1 in 9 of them two keys away), a missed key or a brushed extra one.
struct Level { var name: String, gap: Float, jitter: Float, slip: Float }
let levels = [Level(name: "clean", gap: 100, jitter: 0, slip: 0),
              Level(name: "fast", gap: 100, jitter: 35, slip: 0.03),
              Level(name: "sloppy", gap: 80, jitter: 40, slip: 0.06),
              Level(name: "wild", gap: 60, jitter: 45, slip: 0.10)]

/// The keys, and for each word how many keys had been pressed once it and its space were.
func garble(_ text: String, _ level: Level, _ r: inout Random) -> (keys: [Key], ends: [Int]) {
    var keys: [(Key, word: Int)] = [], t: Float = 0, word = 0
    for c in text.utf8.map(lower) {
        let at = t + level.jitter * r.gauss()
        t += level.gap
        defer { if c == 32 { word += 1 } }
        let dice = r.unit()
        if dice < level.slip * 0.3 { continue }
        let hit = r.unit() < 0.2 ? Fixer.far : Fixer.near, beside = (0..<128).map(UInt8.init).filter { hit[Int(c)][Int($0)] }
        if dice < level.slip * 0.75, !beside.isEmpty { keys.append((Key(char: beside[Int(r.next() % UInt64(beside.count))], ms: at), word)); continue }
        keys.append((Key(char: c, ms: at), word))
        if dice > 1 - level.slip * 0.25 { keys.append((Key(char: beside.isEmpty ? c : beside[Int(r.next() % UInt64(beside.count))], ms: at + 40 * r.gauss()), word)) }
    }
    keys.sort { $0.0.ms < $1.0.ms }
    return (keys.map(\.0), (0...word).map { w in (keys.lastIndex { $0.word <= w } ?? -1) + 1 })
}

// MARK: The model

let fileArg = CommandLine.arguments[1]
llama_log_set({ _, _, _ in }, nil)
llama_backend_init()
var modelParams = llama_model_default_params()
modelParams.n_gpu_layers = -1
let model = llama_model_load_from_file(fileArg, modelParams)!
var fixer: Fixer! = Fixer(model: model, sequences: Int32(number("seqs", 128)), batch: UInt32(number("ubatch", 512)))
guard fixer != nil else { fatalError("this model can't: its state doesn't batch") }
for (name, at) in [("near", \Fixer.Price.near), ("far", \.far), ("miss", \.miss), ("repeated", \.repeated), ("apostrophe", \.apostrophe), ("extra", \.extra),
                   ("late", \.late), ("place", \.place), ("shift", \.shift), ("budget", \.perToken)] as [(String, WritableKeyPath<Fixer.Price, Float>)] { fixer.price[keyPath: at] = number(name, fixer.price[keyPath: at]) }
fixer.beam = Int(number("beam", Float(fixer.beam)))
fixer.margin = number("margin", fixer.margin)
fixer.window = Int(number("window", Float(fixer.window)))
fixer.share = number("sure", fixer.share)
fixer.enough = number("likely", fixer.enough)
fixer.least = Int(number("least", Float(fixer.least)))
fixer.most = Int(number("most", Float(fixer.most)))
fixer.slack = Int(number("slack", Float(fixer.slack)))

// MARK: The simpler way

/// What the Mac already does: its own autocorrect, word by word.
func macAutocorrect(_ typed: String) -> String {
    let checker = NSSpellChecker.shared
    return typed.split(separator: " ").map { w in
        let core = w.trimmingCharacters(in: .punctuationCharacters)
        guard !core.isEmpty, let fixed = checker.correction(forWordRange: NSRange(location: 0, length: core.utf16.count), in: core, language: "en", inSpellDocumentWithTag: 0) else { return String(w) }
        return w.replacingOccurrences(of: core, with: fixed)
    }.joined(separator: " ")
}

// MARK: Scoring

func string(_ keys: [Key]) -> String { String(decoding: keys.map(\.char), as: UTF8.self) }
func words(_ s: String) -> [String] { s.lowercased().split(separator: " ").map { $0.filter { $0.isLetter || $0.isNumber } }.filter { !$0.isEmpty } }
func wrong(_ got: String, _ want: String) -> Int {
    let a = words(got), b = words(want)
    var row = Array(0...b.count)
    for i in 0..<a.count {
        var diagonal = row[0]; row[0] = i + 1
        for k in 0..<b.count { let up = row[k + 1]; row[k + 1] = min(up + 1, row[k] + 1, diagonal + (a[i] == b[k] ? 0 : 1)); diagonal = up }
    }
    return row[b.count]
}
precondition(wrong("the weather", "The weather.") == 0 && wrong("theweather", "the weather") == 2)
precondition(Fixer.Used().using(2).using(0) == Fixer.Used(j: 1, mask: 1) && Fixer.Used(j: 1, mask: 1).using(1) == Fixer.Used(j: 3) && Fixer.Used().using(2).top == 2)

/// What the writer sees as a line is typed: which of its typed words stand changed, and when each changed.
struct Screen {
    private var now: [Int: String] = [:], history: [Int: [(ms: Float, state: String)]] = [:]
    private(set) var swaps = 0, revised = 0
    private var stood: [(word: String, fixed: Bool)] = []
    /// `typed` is all the keys so far and `shown` what stands in the field. A changed run counts at its first word.
    mutating func show(_ shown: String, over typed: String, at ms: Float) {
        var next: [Int: String] = [:], word = 0, stands: [(word: String, fixed: Bool)] = []
        for run in Fix.align(typed.split(separator: " ").map(String.init), shown.split(separator: " ").map(String.init)) {
            if run.changed { next[run.was.isEmpty ? max(0, word - 1) : word] = "\(run.was.count) " + run.now.map(Fix.bare).joined(separator: " ") }
            word += run.was.count
            stands += run.now.map { ($0, run.changed) }
        }
        defer { stood = stands }
        guard next != now else { return }
        swaps += 1
        // Words put in that change again.
        var i = 0
        for run in Fix.align(stood.map(\.word), stands.map(\.word)) {
            if run.changed { revised += stood[i..<(i + run.was.count)].count { $0.fixed } }
            i += run.was.count
        }
        for w in Set(next.keys).union(now.keys) where next[w] != now[w] { history[w, default: []].append((ms, next[w] ?? "")) }
        now = next
    }
    /// For each change still there at the line's end, ms from its last letter to when it first showed and to when it last did, and how many were
    /// changed for a while but ended as typed.
    func tally(_ keys: [Key]) -> (first: [Float], last: [Float], flashes: Int) {
        var ends: [Float] = []
        for (i, k) in keys.enumerated() where k.char != 32 && (i + 1 == keys.count || keys[i + 1].char == 32) { ends.append(k.ms) }
        var out: (first: [Float], last: [Float], flashes: Int) = ([], [], 0)
        for (w, seen) in history {
            guard let state = now[w] else { out.flashes += 1; continue }
            let end = ends[min(ends.count - 1, w + max(1, Int(state.split(separator: " ")[0])!) - 1)]
            out.first.append(seen.first { $0.state == state }!.ms - end); out.last.append(seen.last!.ms - end)
        }
        return out
    }
}

// MARK: Run

/// One line as type.py's page sends and saves it: each key with its ms, what was said before, and, once saved, what was meant.
struct Typed: Codable {
    var round: String?
    var meant: String?
    var context: String
    var keys: [[Float]]
    var pressed: [Key] { keys.map { Key(char: UInt8($0[0]), ms: $0[1]) } }
}
if CommandLine.arguments[2] == "serve" {
    while let line = readLine() {
        let typed = try JSONDecoder().decode(Typed.self, from: Data(line.utf8))
        print(String(decoding: try JSONEncoder().encode(["text": fixer.read(typed.pressed.map(\.char), after: typed.context + "\n")!]), as: UTF8.self))
        fflush(stdout)
    }
    fixer = nil
    llama_model_free(model)
    exit(0)
}

let file = try String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8).split(separator: "\n").map(String.init)
let real = CommandLine.arguments[2].hasSuffix(".jsonl") ? try file.map { try JSONDecoder().decode(Typed.self, from: Data($0.utf8)) } : []
let rows = real.isEmpty ? file.map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) } : []
let wanted = opt["levels"]?.split(separator: ",").map(String.init), limit = Int(number("n", 1e6)), show = Int(number("show", 0)), context = opt["context"] != "no"
func percent(_ a: Int, _ b: Int) -> String { String(format: "%5.1f", 100 * Double(a) / Double(max(b, 1))) }
print("# \(URL(fileURLWithPath: fileArg).lastPathComponent) beam \(fixer.beam) \(CommandLine.arguments.dropFirst(3).joined(separator: " "))")
print("level        as typed | Mac autocorrect | decoder at the space | decoder at the end | ms per read p50 p95 max | ms behind at a word's end p50 p95 | per read: tokens, batches")
// Real typing: each round is a level.
let rounds = real.reduce(into: [String]()) { if !$0.contains($1.round!) { $0.append($1.round!) } }.map { Level(name: $0, gap: 80, jitter: 40, slip: 0.06) }
for level in real.isEmpty ? levels : rounds where wanted?.contains(level.name) ?? true {
    let lines = real.isEmpty ? rows.prefix(limit).map { Typed(round: nil, meant: $0[2], context: $0[1].replacingOccurrences(of: "\\n", with: "\n"), keys: []) } : real.filter { $0.round == level.name }
    var total = 0, raw = 0, mac = 0, atSpace = 0, atEnd = 0, perfect = 0, ms: [Double] = [], behind: [Float] = [], shown = 0
    var decodes = 0, decoded = 0, swaps = 0, first: [Float] = [], last: [Float] = [], revised = 0, flashes = 0, afresh = 0
    for (i, line) in lines.enumerated() {
        var r = Random(s: UInt64(i) &* 1_000_003 &+ 17)
        let truth = line.meant!, (keys, ends) = real.isEmpty ? garble(truth, level, &r) : (line.pressed, []), typed = string(keys), want = words(truth)
        total += want.count; raw += wrong(typed, truth); mac += wrong(macAutocorrect(typed), truth)
        // words=Priya,kubectl: the writer's own words, as the app has them once they've put one back.
        let before = (opt["words"].map { $0.replacingOccurrences(of: ",", with: ", ") + "\n\n" } ?? "") + (context ? line.context + "\n" : "\n")
        let starts = fixer.starts
        _ = fixer.read([], after: before)  // The line before is read before the first key.
        var now: [Int: String] = [:], fixed = "", free = keys.first?.ms ?? 0, lag: [Float] = [], done = Done(""), screen = Screen()
        // Against the keys' own clock: while one read runs more keys come, and the next read takes them all.
        var k = 0
        while k < keys.count {
            free = max(free, keys[k].ms)
            var to = k + 1
            while to < keys.count, keys[to].ms <= free { to += 1 }
            if opt["cold"] == "yes" { to = keys.count }
            func timed(_ typed: String, after: String) -> String {
                let t = DispatchTime.now().uptimeNanoseconds, text = fixer.read(Array(typed.utf8), after: before + after)!
                decodes += fixer.decodes; decoded += fixer.decoded
                ms.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
                free += Float(ms.last!)
                return text
            }
            let all = string(Array(keys[..<to]))
            if opt["sure"] == nil { fixed = timed(all, after: "") } else {
                // As the app does it: what's likely right goes in at once, and may change again until it has settled; at a pause, all of it.
                fixed += all.dropFirst(k)
                func put(_ fix: Fix?, at: Float) {
                    guard let fix else { return }
                    fixed = fixed.dropLast(fix.old.count) + fix.new
                    done.settle(fix.settles)
                    screen.show(fixed, over: all, at: at)
                }
                func read() -> (Fix.Line, Fix.Answer)? {
                    guard let line = done.line(fixed) else { return nil }
                    _ = timed(line.typed, after: line.context)
                    let whole = to == keys.count || !Fixer.isLetter(lower(keys[to - 1].char)) && keys[to - 1].char != 39
                    func reading(_ end: (text: String, keys: Int)?) -> Fix.Reading? { end.map { .init(text: $0.text, keys: $0.keys) } }
                    return (line, .init(settled: reading(fixer.settled(whole: whole)), likely: reading(fixer.likely()), ending: reading(fixer.ending(whole: whole))))
                }
                screen.show(fixed, over: all, at: free)
                if let (line, answer) = read() { put(line.ready(answer), at: free) }
                let pause = keys[to - 1].ms + 500  // Watcher.pause
                if to == keys.count || keys[to].ms > max(free, pause), let (line, answer) = read() { put(line.ending(answer), at: to == keys.count ? free : max(free, pause)) }
            }
            for i in k..<to { now[i + 1] = fixed; lag.append(free - keys[i].ms) }
            k = to
        }
        afresh += fixer.starts - starts - 1
        let seen = screen.tally(keys)
        first += seen.first; last += seen.last; revised += screen.revised; flashes += seen.flashes; swaps += screen.swaps
        // Which key ends a word isn't known for real typing: each space stands for one, and "at the space" isn't scored.
        for e in real.isEmpty ? Set(ends) : Set(keys.indices.filter { keys[$0].char == 32 }.map { $0 + 1 }) where e > 0 { behind.append(lag[e - 1]) }
        let end = wrong(fixed, truth)
        atEnd += end; perfect += end == 0 ? 1 : 0
        // Each word as it stood once its space was typed: what a fix shown at once, and never changed, would leave.
        let spoken = truth.split(separator: " ")
        for (w, e) in ends.enumerated() where w < spoken.count {
            let line = words(now[e] ?? ""), upTo = words(spoken[...w].joined(separator: " "))
            if !words(String(spoken[w])).isEmpty, !line.dropFirst(max(0, upTo.count - 2)).prefix(3).contains(upTo.last!) { atSpace += 1 }
        }
        if show < 0 || (end > 0 && shown < show) { shown += 1; print("  typed: \(typed)\n  fixed: \(fixed)\n  meant: \(truth)") }
    }
    ms.sort(); behind.sort()
    print(level.name.padding(toLength: 12, withPad: " ", startingAt: 0), percent(raw, total), "|", percent(mac, total), "|", real.isEmpty ? percent(atSpace, total) : "    -", "|", percent(atEnd, total),
          String(format: "(%d of %d lines perfect) | %.0f %.0f %.0f | %.0f %.0f | %.1f %.1f", perfect, lines.count, ms[ms.count / 2], ms[ms.count * 95 / 100], ms.last!, behind[behind.count / 2], behind[behind.count * 95 / 100], Double(decoded) / Double(ms.count), Double(decodes) / Double(ms.count)))
    if opt["sure"] != nil {
        first.sort(); last.sort()
        func at(_ a: [Float], _ p: Int) -> Float { a.isEmpty ? 0 : a[min(a.count - 1, a.count * p / 100)] }
        print(String(format: "             %d of %d words wrong; %d changes in %d swaps; ms from a change's last letter to first shown, p50 p95 max: %.0f %.0f %.0f, to staying: %.0f %.0f %.0f; fixed words changed again %d, changed and put back %d; lines read afresh %d",
                     atEnd, total, first.count, swaps, at(first, 50), at(first, 95), at(first, 100), at(last, 50), at(last, 95), at(last, 100), revised, flashes, afresh))
    }
    fflush(stdout)
}
fixer = nil
llama_model_free(model)
