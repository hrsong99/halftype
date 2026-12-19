import Accelerate
import AppKit
import llama

// Can Halftype's models undo very sloppy typing? Garbles public sentences, decodes them key by key, reports words wrong and ms per key.
//   garble <model.gguf> <sentences.tsv> [key=value ...]        see README.md; run.sh builds and runs it
//   garble <model.gguf> <typed.jsonl> [key=value ...]          real typing saved by type.py, with no garbling added
//   garble <model.gguf> serve                                  for type.py: a line's keys in, its reading out, as JSON lines
// The decoder is Halftype's `Constraint` made soft: the model proposes tokens, and each letter of one must be explained by a key,
// at a price for a neighbour's key, a late key, a missing key or an extra one. Nothing here is from Naimer's code or tables.

// MARK: Settings

var opt: [String: String] = [:]
for a in CommandLine.arguments.dropFirst(3) { let p = a.split(separator: "=", maxSplits: 1); opt[String(p[0])] = String(p[1]) }
func number(_ k: String, _ d: Float) -> Float { opt[k].map { Float($0)! } ?? d }

/// Prices in nats, set by hand and checked on dev.tsv. One set for every level of garbling.
enum Price {
    static let lm = number("lm", 1)             // weight of the model's log-probability
    static let near = number("near", 4)          // the key beside the right one
    static let far = number("far", 7)            // a key two away from it
    static let miss = number("miss", 5)          // no key for a letter
    static let repeated = number("repeated", 0.7)  // no second press of a letter already in this burst
    static let apostrophe = number("apostrophe", 1.5)
    static let extra = number("extra", 4)        // a key that stands for nothing
    static let brushed = number("brushed", 3)  // the same, beside or equal to a key pressed at almost the same time
    static let late = number("late", 0.7)        // a key out of order, plus a nat per `tau` ms it is late by
    static let tau = number("tau", 40)
    static let perToken = number("budget", 9.5)  // the most one token may pay
}
let beam = Int(number("beam", 8)), margin = number("margin", 6)
let window = 16, burst: Float = 60

// MARK: The keyboard

struct Key { var char: UInt8, ms: Float }
let place: [UInt8: (x: Float, y: Float)] = {
    var out: [UInt8: (x: Float, y: Float)] = [:]
    for (y, (row, shift)) in [("qwertyuiop", Float(0)), ("asdfghjkl;'", 0.25), ("zxcvbnm,./", 0.75)].enumerated() {
        for (x, c) in row.utf8.enumerated() { out[c] = (Float(x) + shift, Float(y)) }
    }
    return out
}()
/// Which keys a finger aiming for one may hit: those beside it, or up to two away. The space bar is beside c v b n m.
func reach(_ far: Float) -> [[Bool]] { (0..<128).map { a in (0..<128).map { b in
    if a == 32 || b == 32 { return "cvbnm".utf8.contains(UInt8(max(a, b))) && min(a, b) == 32 }
    guard a != b, let p = place[UInt8(a)], let q = place[UInt8(b)] else { return false }
    return hypot(p.x - q.x, p.y - q.y) < far
} } }
let near = reach(1.3), far = reach(2.3)
func isLetter(_ c: UInt8) -> Bool { (97...122).contains(c) }
func lower(_ c: UInt8) -> UInt8 { (65...90).contains(c) ? c + 32 : c }

// MARK: Garbling

struct Random { var s: UInt64
    mutating func next() -> UInt64 { s &+= 0x9E3779B97F4A7C15; var z = s; z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB; return z ^ (z >> 31) }
    mutating func unit() -> Float { Float(next() >> 40) / Float(1 << 24) }
    mutating func gauss() -> Float { sqrt(-2 * log(max(unit(), 1e-9))) * cos(2 * .pi * unit()) }
}
/// `gap`: ms between letters. `jitter`: how far, in ms, each press strays from its time, which is what swaps letters.
/// `slip`: chance per letter of a neighbour's key (about 1 in 9 of them two keys away), a missed key or a brushed extra one. `chord`: a word's letters at once, in no order.
struct Level { var name: String, gap: Float, jitter: Float, slip: Float, chord = false }
let levels = [Level(name: "clean", gap: 100, jitter: 0, slip: 0),
              Level(name: "fast", gap: 100, jitter: 35, slip: 0.03),
              Level(name: "sloppy", gap: 80, jitter: 40, slip: 0.06),
              Level(name: "wild", gap: 60, jitter: 45, slip: 0.10),
              Level(name: "chord", gap: 0, jitter: 0, slip: 0, chord: true),
              Level(name: "chord+slips", gap: 0, jitter: 0, slip: 0.03, chord: true)]

/// The keys, and for each word how many keys had been pressed once it and its space were.
func garble(_ text: String, _ level: Level, _ r: inout Random) -> (keys: [Key], ends: [Int]) {
    var keys: [(Key, word: Int)] = [], t: Float = 0, word = 0, inChord = Set<UInt8>()
    for c in text.utf8.map(lower) {
        var at = t + level.jitter * r.gauss()
        if level.chord {
            if c == 32 { t += 150; at = t; t += 100; inChord = [] } else {
                at = t + 40 * r.unit()
                if !inChord.insert(c).inserted { continue }  // a key can't go down twice at once
            }
        } else { t += level.gap }
        defer { if c == 32 { word += 1 } }
        let dice = r.unit()
        if dice < level.slip * 0.3 { continue }
        let hit = r.unit() < 0.2 ? far : near, beside = (0..<128).map(UInt8.init).filter { hit[Int(c)][Int($0)] }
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
let maxSeqs = 256
var params = llama_context_default_params()
params.n_ctx = 2048; params.n_batch = 512; params.n_ubatch = 512; params.n_seq_max = UInt32(maxSeqs)
params.kv_unified = true; params.swa_full = true; params.no_perf = true
let ctx = llama_init_from_model(model, params)!, vocab = llama_model_get_vocab(model)!
let memory = llama_get_memory(ctx), vocabCount = Int(llama_vocab_n_tokens(vocab))

func tokenize(_ text: String) -> [llama_token] {
    var out = [llama_token](repeating: 0, count: text.utf8.count + 8)
    let n = llama_tokenize(vocab, text, Int32(text.utf8.count), &out, Int32(out.count), true, false)
    return Array(out.prefix(Int(n)))
}
let pieces: [[UInt8]] = (0..<vocabCount).map { t in
    var b = [CChar](repeating: 0, count: 256)
    let n = llama_token_to_piece(vocab, llama_token(t), &b, 256, 0, false)
    return n > 0 ? b[..<Int(n)].map { UInt8(bitPattern: $0) } : []
}

/// One line of text in the model's memory, with the logits after it. Children copy it, which shares its cells; freed with its last reader.
final class Line {
    nonisolated(unsafe) static var free = Array(0..<Int32(maxSeqs))
    let id: Int32, length: Int32
    var logits: [Float] = [], logZ: Float = 0
    init(after parent: Line?, length: Int32) {
        guard let id = Line.free.popLast() else { fatalError("out of sequences") }
        (self.id, self.length) = (id, length)
        if let parent { llama_memory_seq_cp(memory, parent.id, id, -1, -1) }
    }
    deinit { llama_memory_seq_rm(memory, id, -1, -1); Line.free.append(id) }
    func read(_ row: Int32) {
        logits = Array(UnsafeBufferPointer(start: llama_get_logits_ith(ctx, row), count: vocabCount))
        var top: Float = 0, sum: Float = 0, n = Int32(vocabCount), minus: Float = 0
        vDSP_maxv(logits, 1, &top, vDSP_Length(vocabCount))
        minus = -top
        var e = [Float](repeating: 0, count: vocabCount)
        vDSP_vsadd(logits, 1, &minus, &e, 1, vDSP_Length(vocabCount))
        vvexpf(&e, e, &n)
        vDSP_sve(e, 1, &sum, vDSP_Length(vocabCount))
        logZ = top + log(sum)
    }
}
var batch = llama_batch_init(512, 0, 1), decodes = 0, decoded = 0, modelMs = 0.0
func decode(_ items: [(token: llama_token, line: Line)], lastOnly: Bool = false) {
    for (i, item) in items.enumerated() {
        batch.token[i] = item.token; batch.pos[i] = lastOnly ? Int32(i) : item.line.length - 1
        batch.n_seq_id[i] = 1; batch.seq_id[i]![0] = item.line.id
        batch.logits[i] = !lastOnly || i == items.count - 1 ? 1 : 0
    }
    batch.n_tokens = Int32(items.count)
    let began = DispatchTime.now().uptimeNanoseconds
    guard llama_decode(ctx, batch) == 0 else { fatalError("decode") }
    for (i, item) in items.enumerated() where batch.logits[i] == 1 { item.line.read(Int32(i)) }
    if !lastOnly { modelMs += Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6; decodes += 1; decoded += items.count }
}
func start(_ context: String) -> Line {
    let tokens = tokenize(context), line = Line(after: nil, length: Int32(tokens.count))
    decode(tokens.map { ($0, line) }, lastOnly: true)
    return line
}

// MARK: The vocabulary as a tree of characters

struct Node { var char: UInt8, token: Int32 = -1, child: Int32 = -1, next: Int32 = -1 }
let tree: [Node] = {
    var nodes = [Node(char: 0)]
    for (t, piece) in pieces.enumerated() where !piece.isEmpty && piece.allSatisfy({ (32..<127).contains($0) }) && !llama_vocab_is_control(vocab, llama_token(t)) {
        var at = 0
        for c in piece {
            var n = nodes[at].child
            while n >= 0, nodes[Int(n)].char != c { n = nodes[Int(n)].next }
            if n < 0 { n = Int32(nodes.count); nodes.append(Node(char: c, next: nodes[at].child)); nodes[at].child = n }
            at = Int(n)
        }
        nodes[at].token = Int32(t)
    }
    return nodes
}()

// MARK: The decoder

/// Which keys the text so far has used: all before `j`, and j+1+b for each bit b of `mask`.
struct Used: Hashable {
    var j = 0, mask: UInt32 = 0
    var top: Int { mask == 0 ? j - 1 : j + 32 - mask.leadingZeroBitCount }
    var count: Int { j + mask.nonzeroBitCount }
    func has(_ k: Int) -> Bool { k < j || (k > j && mask >> UInt32(k - j - 1) & 1 == 1) }
    func using(_ k: Int) -> Used {
        if k > j { return Used(j: j, mask: mask | 1 << UInt32(k - j - 1)) }
        let run = (~mask).trailingZeroBitCount
        return Used(j: j + 1 + run, mask: run >= 31 ? 0 : mask >> UInt32(run + 1))
    }
}
struct Way { var used: Used, cost: Float }
struct Arc { var token: Int32, used: Used, cost: Float }
final class Reading {
    let text: [UInt8], score: Float, price: Float, used: Used, token: Int32
    var parent: Line?, line: Line?, seen = 0
    init(text: [UInt8], score: Float, price: Float, used: Used, token: Int32, parent: Line?, line: Line? = nil) {
        (self.text, self.score, self.price, self.used, self.token, self.parent, self.line) = (text, score, price, used, token, parent, line)
    }
}

final class Decoder {
    var keys: [Key] = []
    /// Readings by how many keys they explain, so each bucket's scores compare like with like.
    var buckets: [[Reading]]
    init(_ root: Line) { buckets = [[Reading(text: [], score: 0, price: 0, used: Used(), token: -1, parent: nil, line: root)]] }

    func lateness(_ k: Int, by top: Int) -> Float { k > top ? 0 : min(Price.late + (keys[top].ms - keys[k].ms) / Price.tau, Price.extra) }
    /// Passing over keys costs what their lateness will, at once, so no reading looks cheap by putting keys off.
    func jump(_ u: Used, to k: Int) -> Float {
        let top = u.top
        guard k > top else { return 0 }
        var sum: Float = 0
        for p in u.j..<k where !u.has(p) { sum += lateness(p, by: k) - lateness(p, by: top); if sum > Price.perToken { break } }
        return sum
    }
    func drop(_ u: Used) -> Float {
        let k = u.j, c = Int(keys[k].char)
        var brushed = false
        for o in [k - 1, k + 1] where o >= 0 && o < keys.count && abs(keys[o].ms - keys[k].ms) < 50 {
            let other = Int(keys[o].char)
            if near[c][other] || other == c { brushed = true }
        }
        return max(0, (brushed ? Price.brushed : Price.extra) - lateness(k, by: u.top))
    }
    func missing(_ c: UInt8, _ u: Used) -> Float {
        if c == 39 { return Price.apostrophe }
        let top = u.top
        if top >= 0, isLetter(c) {
            for k in stride(from: top, through: max(0, top - 10), by: -1) where keys[k].char == c && u.has(k) && keys[top].ms - keys[k].ms < burst { return Price.repeated }
        }
        return Price.miss
    }
    func step(_ ways: [Way], _ char: UInt8) -> [Way] {
        let c = lower(char)
        var out: [Way] = []
        func add(_ u: Used, _ cost: Float) {
            guard cost <= Price.perToken else { return }
            if let i = out.firstIndex(where: { $0.used == u }) { if out[i].cost > cost { out[i].cost = cost } else { return } } else { out.append(Way(used: u, cost: cost)) }
            if u.j < keys.count { add(u.using(u.j), cost + drop(u)) }
        }
        for w in ways {
            add(w.used, w.cost + missing(c, w.used))
            var k = w.used.j
            while k < min(keys.count, w.used.j + window) {
                defer { k += 1 }
                let typed = keys[k].char
                guard typed == c || far[Int(typed)][Int(c)], !w.used.has(k) else { continue }
                add(w.used.using(k), w.cost + (typed == c ? 0 : near[Int(typed)][Int(c)] ? Price.near : Price.far) + jump(w.used, to: k))
            }
        }
        if out.count > 8 { out.sort { $0.cost < $1.cost }; out.removeLast(out.count - 8) }
        return out
    }
    /// Every token that could come next after `from`, with the keys it uses and its price. The model isn't asked, so readings share it.
    func arcs(_ from: Used) -> [Arc] {
        var out: [Arc] = []
        func visit(_ n: Int32, _ ways: [Way]) {
            var child = tree[Int(n)].child
            while child >= 0 {
                let node = tree[Int(child)], next = step(ways, node.char)
                if !next.isEmpty {
                    if node.token >= 0 { for w in next where w.used.count > from.count { out.append(Arc(token: node.token, used: w.used, cost: w.cost)) } }
                    visit(child, next)
                }
                child = node.next
            }
        }
        visit(0, [Way(used: from, cost: 0)])
        return out
    }

    /// Reads every key that came since the last read in one go: the words they complete spare most of the steps between.
    func press(_ new: ArraySlice<Key>) {
        let old = keys.count
        keys += new
        let n = keys.count
        buckets += new.map { _ in [] }
        for c in max(0, old - window)..<n where !buckets[c].isEmpty {
            // The least a reading may score in each bucket: the best one there or further on, less the margin.
            var floor = [Float](repeating: -.infinity, count: n + 2)
            for i in stride(from: n, to: c, by: -1) { floor[i] = max(floor[i + 1], (buckets[i].map(\.score).max() ?? -.infinity) - margin) }
            buckets[c] = best(buckets[c], above: floor[c + 1])
            let fresh = buckets[c].filter { $0.line == nil }
            if !fresh.isEmpty {
                // llama.cpp holds 256 sequences at most: the oldest readings, already extended, make way.
                while Line.free.count < fresh.count, let old = buckets[..<c].firstIndex(where: { !$0.isEmpty }) { buckets[old] = [] }
                for r in fresh { r.line = Line(after: r.parent, length: r.parent!.length + 1); r.parent = nil }
                decode(fresh.map { ($0.token, $0.line!) })
            }
            for (used, group) in Dictionary(grouping: buckets[c], by: \.used) {
                let arcs = self.arcs(used)
                for r in group {
                    let line = r.line!
                    for a in arcs where r.seen == 0 || a.used.top >= r.seen {
                        let score = r.score + Price.lm * (line.logits[Int(a.token)] - line.logZ) - a.cost, to = a.used.count
                        guard score > floor[to] || r.price + a.cost == 0 else { continue }
                        floor[to] = max(floor[to], score - margin)
                        buckets[to].append(Reading(text: r.text + pieces[Int(a.token)], score: score, price: r.price + a.cost, used: a.used, token: a.token, parent: line))
                    }
                    r.seen = n
                }
            }
        }
        buckets[n] = best(buckets[n], above: -.infinity)
        for c in 0..<max(0, n - window) { buckets[c] = [] }
    }
    /// The best few, and always the keys exactly as typed: a rare name looks bad halfway, and must still be there at its end.
    func best(_ all: [Reading], above bar: Float) -> [Reading] {
        var texts = Set<[UInt8]>(), out: [Reading] = []
        for r in all.sorted(by: { $0.score > $1.score }) {
            guard r.score > bar && out.count < beam || r.price == 0 && !out.contains(where: { $0.price == 0 }) else { continue }
            if texts.insert(r.text).inserted { out.append(r) }
        }
        return out
    }
    var text: String { String(decoding: buckets.last?.first?.text ?? [], as: UTF8.self) }
}

// MARK: The two simpler ways to do it

/// What the Mac already does: its own autocorrect, word by word.
func macAutocorrect(_ typed: String) -> String {
    let checker = NSSpellChecker.shared
    return typed.split(separator: " ").map { w in
        let core = w.trimmingCharacters(in: .punctuationCharacters)
        guard !core.isEmpty, let fixed = checker.correction(forWordRange: NSRange(location: 0, length: core.utf16.count), in: core, language: "en", inSpellDocumentWithTag: 0) else { return String(w) }
        return w.replacingOccurrences(of: core, with: fixed)
    }.joined(separator: " ")
}
/// Ask the model outright, with invented examples garbled the same way.
let examples = ["can you send me the notes from yesterday", "i think we should leave around seven", "that sounds great, see you at the station", "do you know if the shop is still open?", "sorry i missed your call, i was driving"]
func ask(_ typed: String, _ level: Level, after context: String) -> String {
    var r = Random(s: 7)
    let shots = examples.map { "Typed: \(string(garble($0, level, &r).keys))\nMeant: \($0)\n\n" }.joined()
    var line = start("Very sloppy typing, and what was meant.\n\n\(shots)\(context)Typed: \(typed)\nMeant:"), out: [UInt8] = []
    for _ in 0..<40 {
        let t = line.logits.indices.max { line.logits[$0] < line.logits[$1] }!
        if llama_vocab_is_eog(vocab, llama_token(t)) || pieces[t].contains(10) { break }
        out += pieces[t]
        let next = Line(after: line, length: line.length + 1)
        decode([(llama_token(t), next)])
        line = next
    }
    return String(decoding: out, as: UTF8.self)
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
precondition(Used().using(2).using(0) == Used(j: 1, mask: 1) && Used(j: 1, mask: 1).using(1) == Used(j: 3) && Used().using(2).top == 2)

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
    var decoder: Decoder?, context = ""
    while let line = readLine() {
        let typed = try JSONDecoder().decode(Typed.self, from: Data(line.utf8)), keys = typed.pressed
        let grew = decoder.map { context == typed.context && $0.keys.count <= keys.count && zip($0.keys, keys).allSatisfy { $0.char == $1.char && $0.ms == $1.ms } } ?? false
        if !grew { decoder = nil; context = typed.context; decoder = Decoder(start(context + "\n")) }
        if keys.count > decoder!.keys.count { decoder!.press(keys[decoder!.keys.count...]) }
        print(String(decoding: try JSONEncoder().encode(["text": decoder!.text]), as: UTF8.self))
        fflush(stdout)
    }
    decoder = nil
    llama_free(ctx); llama_model_free(model)
    exit(0)
}

let file = try String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8).split(separator: "\n").map(String.init)
let real = CommandLine.arguments[2].hasSuffix(".jsonl") ? try file.map { try JSONDecoder().decode(Typed.self, from: Data($0.utf8)) } : []
let rows = real.isEmpty ? file.map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) } : []
let wanted = opt["levels"]?.split(separator: ",").map(String.init), limit = Int(number("n", 1e6)), show = Int(number("show", 0)), context = opt["context"] != "no"
func percent(_ a: Int, _ b: Int) -> String { String(format: "%5.1f", 100 * Double(a) / Double(max(b, 1))) }
print("# \(URL(fileURLWithPath: fileArg).lastPathComponent) beam \(beam) \(CommandLine.arguments.dropFirst(3).joined(separator: " "))")
print("level        as typed | Mac autocorrect | asked outright | decoder at the space | decoder at the end | ms per read p50 p95 max | ms behind at a word's end p50 p95 | per read: tokens, batches, ms in the model")
// Real typing: each round is a level, with the simulated sloppy one's examples for `ask`.
let rounds = real.reduce(into: [String]()) { if !$0.contains($1.round!) { $0.append($1.round!) } }.map { Level(name: $0, gap: 80, jitter: 40, slip: 0.06) }
for level in real.isEmpty ? levels : rounds where wanted?.contains(level.name) ?? true {
    let lines = real.isEmpty ? rows.prefix(limit).map { Typed(round: nil, meant: $0[2], context: $0[1].replacingOccurrences(of: "\\n", with: "\n"), keys: []) } : real.filter { $0.round == level.name }
    var total = 0, raw = 0, mac = 0, asked = 0, atSpace = 0, atEnd = 0, perfect = 0, ms: [Double] = [], behind: [Float] = [], shown = 0
    (decodes, decoded, modelMs) = (0, 0, 0)
    for (i, line) in lines.enumerated() {
        var r = Random(s: UInt64(i) &* 1_000_003 &+ 17)
        let truth = line.meant!, (keys, ends) = real.isEmpty ? garble(truth, level, &r) : (line.pressed, []), typed = string(keys), want = words(truth)
        total += want.count; raw += wrong(typed, truth); mac += wrong(macAutocorrect(typed), truth)
        let before = context ? line.context + "\n" : "\n"
        if opt["ask"] == "yes" { let count = (decodes, decoded, modelMs); asked += wrong(ask(typed, level, after: before), truth); (decodes, decoded, modelMs) = count }
        let decoder = Decoder(start(before))
        var now: [Int: String] = [:], free = keys.first?.ms ?? 0, lag: [Float] = []
        // Against the keys' own clock: while one read runs more keys come, and the next read takes them all.
        // times=no: as if only the typed text were known, so every place out of order costs the same and any repeat may be a burst's.
        let read = opt["times"] == "no" ? keys.indices.map { Key(char: keys[$0].char, ms: Float($0) * 20) } : keys
        var k = 0
        while k < keys.count {
            free = max(free, keys[k].ms)
            var to = k + 1
            while to < keys.count, keys[to].ms <= free { to += 1 }
            let t = DispatchTime.now().uptimeNanoseconds
            decoder.press(read[k..<to])
            ms.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
            free += Float(ms.last!)
            for i in k..<to { now[i + 1] = decoder.text; lag.append(free - keys[i].ms) }
            k = to
        }
        // Which key ends a word isn't known for real typing: each space stands for one, and "at the space" isn't scored.
        for e in real.isEmpty ? Set(ends) : Set(keys.indices.filter { keys[$0].char == 32 }.map { $0 + 1 }) where e > 0 { behind.append(lag[e - 1]) }
        let end = wrong(decoder.text, truth)
        atEnd += end; perfect += end == 0 ? 1 : 0
        // Each word as it stood once its space was typed: what a fix shown at once, and never changed, would leave.
        let spoken = truth.split(separator: " ")
        for (w, e) in ends.enumerated() where w < spoken.count {
            let line = words(now[e] ?? ""), upTo = words(spoken[...w].joined(separator: " "))
            if !words(String(spoken[w])).isEmpty, !line.dropFirst(max(0, upTo.count - 2)).prefix(3).contains(upTo.last!) { atSpace += 1 }
        }
        if show < 0 || (end > 0 && shown < show) { shown += 1; print("  typed: \(typed)\n  fixed: \(decoder.text)\n  meant: \(truth)") }
    }
    ms.sort(); behind.sort()
    print(level.name.padding(toLength: 12, withPad: " ", startingAt: 0), percent(raw, total), "|", percent(mac, total), "|", opt["ask"] == "yes" ? percent(asked, total) : "    -", "|", real.isEmpty ? percent(atSpace, total) : "    -", "|", percent(atEnd, total),
          String(format: "(%d of %d lines perfect) | %.0f %.0f %.0f | %.0f %.0f | %.1f %.1f %.0f", perfect, lines.count, ms[ms.count / 2], ms[ms.count * 95 / 100], ms.last!, behind[behind.count / 2], behind[behind.count * 95 / 100], Double(decoded) / Double(ms.count), Double(decodes) / Double(ms.count), modelMs / Double(ms.count)))
    fflush(stdout)
}
llama_free(ctx)
llama_model_free(model)
