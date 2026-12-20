import Accelerate
import Foundation
import llama

/// Undoes very sloppy typing: Halftype's `Constraint` made soft. The model proposes tokens, and each letter of one must be explained by a
/// key, at a price for a neighbour's key, a late key, a missing key or an extra one. How well it does: bench/garble, which runs this file.
/// Not thread safe. Nothing here is from Naimer Keyboard's code or tables (CREDITS.md).
final class Fixer {
    struct Key: Equatable { var char: UInt8, ms: Float }

    /// In nats, set by hand and checked in bench/garble. One set for every level of garbling.
    struct Price {
        var near: Float = 4          // the key beside the right one
        var far: Float = 7           // a key two away from it
        var miss: Float = 5          // no key for a letter
        var repeated: Float = 0.7    // no second press of a letter already in this burst
        var apostrophe: Float = 1.5
        var extra: Float = 4         // a key that stands for nothing
        var brushed: Float = 3       // the same, beside or equal to a key pressed at almost the same time
        var late: Float = 0.7        // a key out of order, plus a nat per `tau` ms it is late by
        var tau: Float = 40
        var shift: Float = 1         // the right letter in the other case
        var perToken: Float = 9.5    // the most one token may pay
    }
    var price = Price(), beam = 8, margin: Float = 6
    /// How many keys early a letter's key may have come, and how many more can be taken back without starting afresh. Both hold readings in memory.
    var window = 12, slack = 8
    /// A word is settled once `least` whole words have followed it and readings with `share` of the probability agree on it, or once `most` have.
    var share: Float = 0.9, least = 1, most = 6
    private static let burst: Float = 60

    private let ctx: OpaquePointer, store: Store, vocab: OpaquePointer, count: Int
    private let pieces: [[UInt8]], tree: [Node]
    private var batch: llama_batch
    private static let room = 512, sequences: Int32 = 128
    /// What the last read decoded, for the bench.
    private(set) var decodes = 0, decoded = 0

    init?(model: OpaquePointer, sequences: Int32 = Fixer.sequences, batch ubatch: UInt32 = 512) {
        var params = llama_context_default_params()
        params.n_ctx = 2048
        params.n_batch = UInt32(Self.room)
        params.n_ubatch = ubatch
        params.n_seq_max = UInt32(sequences)
        (params.kv_unified, params.swa_full, params.no_perf) = (true, true, true)
        // Recurrent state (Qwen 3.5) doesn't batch over readings: less accurate and several times slower.
        guard !llama_model_is_recurrent(model), !llama_model_is_hybrid(model), let ctx = llama_init_from_model(model, params) else { return nil }
        let vocab = llama_model_get_vocab(model)!, count = Int(llama_vocab_n_tokens(vocab))
        (self.ctx, store, self.vocab, self.count) = (ctx, Store(llama_get_memory(ctx), sequences), vocab, count)
        var buffer = [CChar](repeating: 0, count: 256)
        let pieces = (0..<count).map { t -> [UInt8] in
            let n = llama_token_to_piece(vocab, llama_token(t), &buffer, 256, 0, false)
            return n > 0 ? buffer[..<Int(n)].map { UInt8(bitPattern: $0) } : []
        }
        self.pieces = pieces
        tree = Self.tree(pieces) { llama_vocab_is_control(vocab, $0) }
        batch = llama_batch_init(Int32(Self.room), 0, 1)
    }

    deinit {
        (last, root) = (nil, nil)
        llama_batch_free(batch)
        llama_free(ctx)
    }

    // MARK: The keyboard

    private static let place: [UInt8: (x: Float, y: Float)] = {
        var out: [UInt8: (x: Float, y: Float)] = [:]
        for (y, (row, shift)) in [("qwertyuiop", Float(0)), ("asdfghjkl;'", 0.25), ("zxcvbnm,./", 0.75)].enumerated() {
            for (x, c) in row.utf8.enumerated() { out[c] = (Float(x) + shift, Float(y)) }
        }
        return out
    }()
    /// Which keys a finger aiming for one may hit: those beside it, or up to two away. The space bar is beside c v b n m.
    private static func reach(_ far: Float) -> [[Bool]] { (0..<128).map { a in (0..<128).map { b in
        if a == 32 || b == 32 { return "cvbnm".utf8.contains(UInt8(max(a, b))) && min(a, b) == 32 }
        guard a != b, let p = place[UInt8(a)], let q = place[UInt8(b)] else { return false }
        return hypot(p.x - q.x, p.y - q.y) < far
    } } }
    static let near = reach(1.3), far = reach(2.3)
    static func isLetter(_ c: UInt8) -> Bool { (97...122).contains(c) }
    static func lower(_ c: UInt8) -> UInt8 { (65...90).contains(c) ? c + 32 : c }

    // MARK: The model

    private struct Failed: Error {}
    /// The sequences not in use. Apart from `Fixer`, as lines give theirs back while it goes.
    private final class Store {
        let memory: OpaquePointer
        var free: [Int32]
        init(_ memory: OpaquePointer, _ count: Int32) { (self.memory, free) = (memory, Array(0..<count)) }
    }
    /// One line of text in the model's memory, with the logits after it. Children copy it, which shares its cells; freed with its last reader.
    private final class Line {
        let store: Store, id: Int32, length: Int32
        var logits: [Float] = [], logZ: Float = 0
        init(_ store: Store, after parent: Line?, length: Int32) throws {
            guard let id = store.free.popLast() else { throw Failed() }
            (self.store, self.id, self.length) = (store, id, length)
            if let parent { llama_memory_seq_cp(store.memory, parent.id, id, -1, -1) }
        }
        deinit {
            llama_memory_seq_rm(store.memory, id, -1, -1)
            store.free.append(id)
        }
        func read(_ row: UnsafeMutablePointer<Float>?, count size: Int) {
            let n = vDSP_Length(size)
            logits = Array(UnsafeBufferPointer(start: row, count: size))
            var top: Float = 0, sum: Float = 0, count = Int32(size)
            vDSP_maxv(logits, 1, &top, n)
            var minus = -top, e = [Float](repeating: 0, count: size)
            vDSP_vsadd(logits, 1, &minus, &e, 1, n)
            vvexpf(&e, e, &count)
            vDSP_sve(e, 1, &sum, n)
            logZ = top + log(sum)
        }
    }

    private func decode(_ items: [(token: llama_token, line: Line)], lastOnly: Bool = false) throws {
        guard items.count <= Self.room else { throw Failed() }
        for (i, item) in items.enumerated() {
            batch.token[i] = item.token
            batch.pos[i] = lastOnly ? Int32(i) : item.line.length - 1
            batch.n_seq_id[i] = 1
            batch.seq_id[i]![0] = item.line.id
            batch.logits[i] = !lastOnly || i == items.count - 1 ? 1 : 0
        }
        batch.n_tokens = Int32(items.count)
        guard llama_decode(ctx, batch) == 0 else { throw Failed() }
        for (i, item) in items.enumerated() where batch.logits[i] == 1 { item.line.read(llama_get_logits_ith(ctx, Int32(i)), count: count) }
        if !lastOnly { decodes += 1; decoded += items.count }
    }

    private func start(_ context: String) throws -> Line {
        var tokens = [llama_token](repeating: 0, count: context.utf8.count + 8)
        let n = llama_tokenize(vocab, context, Int32(context.utf8.count), &tokens, Int32(tokens.count), true, false)
        tokens = Array(tokens.prefix(Int(max(n, 0))))
        guard !tokens.isEmpty else { throw Failed() }
        // The first is the model's start mark. The window's characters fit many times over in any language but the odd one out.
        if tokens.count > Self.room { tokens.removeSubrange(1...(tokens.count - Self.room)) }
        let line = try Line(store, after: nil, length: Int32(tokens.count))
        try decode(tokens.map { ($0, line) }, lastOnly: true)
        return line
    }

    // MARK: The vocabulary as a tree of characters

    private struct Node { var char: UInt8, token: Int32 = -1, child: Int32 = -1, next: Int32 = -1 }
    private static func tree(_ pieces: [[UInt8]], isControl: (llama_token) -> Bool) -> [Node] {
        var nodes = [Node(char: 0)]
        for (t, piece) in pieces.enumerated() where !piece.isEmpty && piece.allSatisfy({ (32..<127).contains($0) }) && !isControl(llama_token(t)) {
            var at = 0
            for c in piece {
                var n = nodes[at].child
                while n >= 0, nodes[Int(n)].char != c { n = nodes[Int(n)].next }
                if n < 0 {
                    n = Int32(nodes.count)
                    nodes.append(Node(char: c, next: nodes[at].child))
                    nodes[at].child = n
                }
                at = Int(n)
            }
            nodes[at].token = Int32(t)
        }
        return nodes
    }

    // MARK: Reading

    /// The context read, which is also what a line started afresh follows: nil once the context has grown past it.
    private var root: (context: String, line: Line?)?
    private var last: Search?
    /// What `settled` and `ending` last said: the next line may start after either.
    private var taken: [(text: String, keys: Int)] = []

    /// One step, about one batch through the model, towards the line these keys were meant as: that line once it's read, or nil with more to
    /// do. Keys added since the last call, or a few taken back, go on from where it got to, and so does the rest of the line once what was
    /// settled has become the end of the context. After any other context it starts afresh.
    func advance(_ keys: [Key], after context: String) throws -> String? {
        do {
            // Times count from the line's first key, so they hold when the line starts later.
            let keys = keys.map { Key(char: $0.char, ms: $0.ms - keys[0].ms) }
            if let was = root, was.context != context, let end = taken.first(where: { Self.plain((was.context + $0.text).utf8) == Self.plain(context.utf8) }), last?.start(after: end) == true {
                root = (context, nil)
            }
            taken = []
            guard let root, root.context == context else {
                (last, root) = (nil, nil)
                root = (context, try start(context))
                return nil
            }
            if last?.take(keys) != true {
                guard let line = root.line else {
                    last = nil
                    self.root = (context, try start(context))
                    return nil
                }
                last = Search(self, line)
                _ = last!.take(keys)
            }
            return try last!.step() ? last!.text : nil
        } catch {
            (last, root) = (nil, nil)
            throw error
        }
    }

    /// Every step at once, for the bench and tests.
    func read(_ keys: [Key], after context: String) -> String? {
        (decodes, decoded) = (0, 0)
        while true {
            do { if let text = try advance(keys, after: context) { return text } } catch { return nil }
        }
    }

    /// How much of the line last read is settled: the longest start, ending at a word's end, that readings holding `share` of the probability
    /// agree on, and the keys it took. `whole`: the line's own end counts as one. A word with `most` after it is settled whatever they say, or one
    /// in doubt would hold up all that follow.
    func settled(whole: Bool = false) -> (text: String, keys: Int)? {
        let end = last?.settled(whole: whole)
        if let end { taken.append(end) }
        return end
    }
    /// All of the line as it's best read now, for when nothing more comes. Not `whole`: but for its last word, which may be half typed.
    func ending(whole: Bool) -> (text: String, keys: Int)? {
        let end = last?.ending(whole: whole)
        if let end { taken.append(end) }
        return end
    }
    /// By their words alone: a comma or a capital in doubt would hold up every word after it.
    private static func plain(_ text: some Sequence<UInt8>) -> [UInt8] { text.map(lower).filter { $0 == 32 || isLetter($0) || (48...57).contains($0) } }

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
    private struct Way { var used: Used, cost: Float }
    private struct Arc { var token: Int32, used: Used, cost: Float }
    private final class Reading {
        let text: [UInt8], score: Float, price: Float, used: Used, token: Int32
        /// Where its words end, where no key was still to come: lengths of `text` and of the keys, and the price so far.
        let ends: [(text: Int, keys: Int, price: Float)]
        var parent: Line?, line: Line?, seen = 0
        init(text: [UInt8], score: Float, price: Float, used: Used, token: Int32, ends: [(text: Int, keys: Int, price: Float)] = [], parent: Line?, line: Line? = nil) {
            (self.text, self.score, self.price, self.used, self.token, self.ends, self.parent, self.line) = (text, score, price, used, token, ends, parent, line)
        }
    }

    private final class Search {
        unowned let fixer: Fixer
        let price: Price, window: Int, slack: Int
        var keys: [Key] = []
        /// Readings by how many keys they explain, so each bucket's scores compare like with like.
        var buckets: [[Reading]]
        init(_ fixer: Fixer, _ root: Line) {
            (self.fixer, price, window, slack) = (fixer, fixer.price, fixer.window, fixer.slack)
            buckets = [[Reading(text: [], score: 0, price: 0, used: Used(), token: -1, parent: nil, line: root)]]
        }

        func lateness(_ k: Int, by top: Int) -> Float { k > top ? 0 : min(price.late + (keys[top].ms - keys[k].ms) / price.tau, price.extra) }
        /// Passing over keys costs what their lateness will, at once, so no reading looks cheap by putting keys off.
        func jump(_ u: Used, to k: Int) -> Float {
            let top = u.top
            guard k > top else { return 0 }
            var sum: Float = 0
            for p in u.j..<k where !u.has(p) { sum += lateness(p, by: k) - lateness(p, by: top); if sum > price.perToken { break } }
            return sum
        }
        func drop(_ u: Used) -> Float {
            let k = u.j, c = Int(Fixer.lower(keys[k].char))
            var brushed = false
            for o in [k - 1, k + 1] where o >= 0 && o < keys.count && abs(keys[o].ms - keys[k].ms) < 50 {
                let other = Int(Fixer.lower(keys[o].char))
                if Fixer.near[c][other] || other == c { brushed = true }
            }
            return max(0, (brushed ? price.brushed : price.extra) - lateness(k, by: u.top))
        }
        func missing(_ c: UInt8, _ u: Used) -> Float {
            if c == 39 { return price.apostrophe }
            let top = u.top
            if top >= 0, Fixer.isLetter(c) {
                for k in stride(from: top, through: max(0, top - 10), by: -1) where Fixer.lower(keys[k].char) == c && u.has(k) && keys[top].ms - keys[k].ms < Fixer.burst { return price.repeated }
            }
            return price.miss
        }
        func step(_ ways: [Way], _ char: UInt8) -> [Way] {
            let c = Fixer.lower(char)
            var out: [Way] = []
            func add(_ u: Used, _ cost: Float) {
                guard cost <= price.perToken else { return }
                if let i = out.firstIndex(where: { $0.used == u }) { if out[i].cost > cost { out[i].cost = cost } else { return } } else { out.append(Way(used: u, cost: cost)) }
                if u.j < keys.count { add(u.using(u.j), cost + drop(u)) }
            }
            for w in ways {
                add(w.used, w.cost + missing(c, w.used))
                var k = w.used.j
                while k < min(keys.count, w.used.j + window) {
                    defer { k += 1 }
                    let pressed = keys[k].char, typed = Fixer.lower(pressed)
                    guard typed == c || Fixer.far[Int(typed)][Int(c)], !w.used.has(k) else { continue }
                    let slip = typed == c ? (pressed == char ? 0 : price.shift) : Fixer.near[Int(typed)][Int(c)] ? price.near : price.far
                    add(w.used.using(k), w.cost + slip + jump(w.used, to: k))
                }
            }
            if out.count > 8 { out.sort { $0.cost < $1.cost }; out.removeLast(out.count - 8) }
            return out
        }
        /// Every token that could come next after `from`, with the keys it uses and its price. The model isn't asked, so readings share it.
        func arcs(_ from: Used) -> [Arc] {
            var out: [Arc] = []
            func visit(_ n: Int32, _ ways: [Way]) {
                var child = fixer.tree[Int(n)].child
                while child >= 0 {
                    let node = fixer.tree[Int(child)], next = step(ways, node.char)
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

        /// The next bucket to read on from, and the first whose readings are still held.
        private var at = 0, held = 0

        /// Takes the line as it now stands. False if more was taken back than is still held.
        func take(_ new: [Key]) -> Bool {
            let same = zip(keys, new).prefix { $0 == $1 }.count
            guard same < keys.count || same < new.count else { return true }
            let from = max(0, same - window)
            guard from >= held else { return false }
            if same < keys.count {
                keys.removeLast(keys.count - same)
                buckets.removeLast(buckets.count - same - 1)
                for c in buckets.indices {
                    buckets[c].removeAll { $0.used.top >= same }
                    for reading in buckets[c] { reading.seen = min(reading.seen, same) }
                }
            }
            at = min(at, from)
            keys += new[same...]
            buckets += new[same...].map { _ in [] }
            return true
        }

        /// The line now starts after `end`, its settled start, which is as good as context. Only readings that say just that go on. False if none do.
        func start(after end: (text: String, keys: Int)) -> Bool {
            let start = Array(end.text.utf8), n = end.keys
            func rest(_ r: Reading) -> Reading? {
                guard r.text.starts(with: start), r.used.j >= n else { return nil }
                let whole = r.text.count == start.count && r.used == Used(j: n)
                guard let cut = whole ? (start.count, n, r.price) : r.ends.first(where: { $0.text == start.count && $0.keys == n }) else { return nil }
                let out = Reading(text: Array(r.text[start.count...]), score: r.score, price: r.price - cut.2, used: Used(j: r.used.j - n, mask: r.used.mask), token: r.token,
                                  ends: r.ends.filter { $0.text > start.count }.map { ($0.text - start.count, $0.keys - n, $0.price - cut.2) }, parent: r.parent, line: r.line)
                out.seen = max(0, r.seen - n)
                return out
            }
            let left = buckets[n...].map { $0.compactMap(rest) }
            guard left.last?.isEmpty == false else { return false }
            let first = keys.count > n ? keys[n].ms : 0
            keys = keys[n...].map { Key(char: $0.char, ms: $0.ms - first) }
            (buckets, at, held) = (left, max(0, at - n), max(0, held - n))
            return true
        }

        /// Reads on from one bucket: every key that has come counts at once, as the words they complete spare most of the steps between.
        /// True once the whole line is read.
        func step() throws -> Bool {
            let n = keys.count, margin = fixer.margin
            while at < n, buckets[at].isEmpty { at += 1 }
            guard at < n else {
                buckets[n] = best(buckets[n], above: -.infinity)
                release(before: n - window - slack)
                return true
            }
            let c = at
            // The least a reading may score in each bucket: the best one there or further on, less the margin.
            var floor = [Float](repeating: -.infinity, count: n + 2)
            for i in stride(from: n, to: c, by: -1) { floor[i] = max(floor[i + 1], (buckets[i].map(\.score).max() ?? -.infinity) - margin) }
            buckets[c] = best(buckets[c], above: floor[c + 1])
            let fresh = buckets[c].filter { $0.line == nil }
            if !fresh.isEmpty {
                // llama.cpp holds only so many sequences: the oldest readings, already extended, make way.
                while fixer.store.free.count < fresh.count, held < c { release(before: held + 1) }
                for r in fresh { r.line = try Line(fixer.store, after: r.parent, length: r.parent!.length + 1); r.parent = nil }
                try fixer.decode(fresh.map { ($0.token, $0.line!) })
            }
            for (used, group) in Dictionary(grouping: buckets[c], by: \.used) {
                let arcs = self.arcs(used)
                for r in group {
                    let line = r.line!
                    for a in arcs where r.seen == 0 || a.used.top >= r.seen {
                        let score = r.score + (line.logits[Int(a.token)] - line.logZ) - a.cost, to = a.used.count
                        guard score > floor[to] || r.price + a.cost == 0 else { continue }
                        floor[to] = max(floor[to], score - margin)
                        let piece = fixer.pieces[Int(a.token)], ended = piece.first == 32 && r.used.mask == 0 && !r.text.isEmpty
                        buckets[to].append(Reading(text: r.text + piece, score: score, price: r.price + a.cost, used: a.used, token: a.token,
                                                   ends: ended ? r.ends + [(r.text.count, r.used.j, r.price)] : r.ends, parent: line))
                    }
                    r.seen = n
                }
            }
            release(before: min(c + 1, n - window - slack))  // Out of any later key's reach.
            at = c + 1
            return false
        }
        private func release(before end: Int) {
            while held < end { buckets[held] = []; held += 1 }
        }
        /// The best few, and always the keys exactly as typed: a rare name looks bad halfway, and must still be there at its end.
        func best(_ all: [Reading], above bar: Float) -> [Reading] {
            var texts = Set<[UInt8]>(), out: [Reading] = []
            for r in all.sorted(by: { $0.score > $1.score }) {
                guard r.score > bar && out.count < fixer.beam || r.price == 0 && !out.contains(where: { $0.price == 0 }) else { continue }
                if texts.insert(r.text).inserted { out.append(r) }
            }
            return out
        }
        func settled(whole: Bool) -> (text: String, keys: Int)? {
            guard let all = buckets.last, let top = all.first else { return nil }
            let weights = all.map { exp($0.score - top.score) }, sum = weights.reduce(0, +), texts = all.map { Fixer.plain($0.text) }
            for (after, end) in ((whole ? [(text: top.text.count, keys: keys.count, price: top.price)] : []) + top.ends.reversed()).enumerated() {
                let start = Fixer.plain(top.text[..<end.text])
                let agree = zip(texts, weights).filter { $0.0.starts(with: start) && ($0.0.count == start.count || $0.0[start.count] == 32) }.map(\.1).reduce(0, +)
                if after >= fixer.least && agree >= fixer.share * sum || after == fixer.most { return (String(decoding: top.text[..<end.text], as: UTF8.self), end.keys) }
            }
            return nil
        }
        func ending(whole: Bool) -> (text: String, keys: Int)? {
            guard let top = buckets.last?.first else { return nil }
            return whole ? (text, keys.count) : top.ends.last.map { (String(decoding: top.text[..<$0.text], as: UTF8.self), $0.keys) }
        }
        var text: String { String(decoding: buckets.last?.first?.text ?? [], as: UTF8.self) }
    }
}
