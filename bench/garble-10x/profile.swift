import Accelerate
import AppKit
import Foundation
import Metal
import llama

// Baseline + fine-grained profiler of the current Fixer.swift architecture.
// Measures wall time, CPU time, GPU llama_decode time, Line.read (softmax) time,
// trie/arcs CPU time, peak phys_footprint, Metal allocated bytes, decodes/tokens,
// accuracy, and user-perceived fix latency.

private let metalDevice = MTLCreateSystemDefaultDevice()

struct MemSnap {
    var footprintMB: Double
    var peakFootprintMB: Double
    var metalMB: Double
    var rssMB: Double
}

func memSnap() -> MemSnap {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    let mb = 1.0 / 1_048_576.0
    return MemSnap(
        footprintMB: Double(info.phys_footprint) * mb,
        peakFootprintMB: Double(info.ledger_phys_footprint_peak) * mb,
        metalMB: Double(metalDevice?.currentAllocatedSize ?? 0) * mb,
        rssMB: Double(info.resident_size) * mb
    )
}

func cpuSeconds() -> Double {
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    return Double(u.ru_utime.tv_sec) + Double(u.ru_utime.tv_usec) / 1e6
         + Double(u.ru_stime.tv_sec) + Double(u.ru_stime.tv_usec) / 1e6
}

func nowNs() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

// Profiled copy of current Fixer.swift (exact same algorithm, with nanosecond timers)
final class ProfiledFixer {
    struct Price {
        var near: Float = 4
        var far: Float = 7
        var miss: Float = 5
        var repeated: Float = 0.7
        var apostrophe: Float = 1.5
        var extra: Float = 4
        var late: Float = 0.7
        var place: Float = 1.5
        var shift: Float = 1
        var perToken: Float = 9.5
    }
    var price = Price(), beam = 8, margin: Float = 6
    var window = 12, slack = 8
    var share: Float = 0.9, least = 1, most = 6
    var enough: Float = 0.8

    // Profiling accumulators (ns)
    var nsDecode: UInt64 = 0
    var nsDecodePrefill: UInt64 = 0
    var nsLogitsRead: UInt64 = 0
    var nsArcs: UInt64 = 0
    var nsExpand: UInt64 = 0
    var nsOtherStep: UInt64 = 0
    var nsTakeStart: UInt64 = 0
    var nsEnds: UInt64 = 0
    var countArcsCalls = 0
    var countTrieVisits = 0
    var countArcsReturned = 0
    var countArcsAppended = 0
    var countDecodePrefill = 0
    var countPrefillTokens = 0
    var countPrice0OnlyBatches = 0
    var countSingleTokenBatches = 0
    var batchSizeHist: [Int: Int] = [:]
    var maxLiveLines = 0
    var liveLines = 0

    let ctx: OpaquePointer, store: Store, vocab: OpaquePointer, count: Int
    let pieces: [[UInt8]], tree: [Node]
    var batch: llama_batch
    static let room = 512, sequences: Int32 = 128
    private(set) var decodes = 0, decoded = 0, starts = 0
    let asciiTokenCount: Int

    init?(model: OpaquePointer, sequences: Int32 = ProfiledFixer.sequences, batch ubatch: UInt32 = 512,
          nCtx: UInt32 = 2048, nOutputsMax: UInt32 = 0) {
        var params = llama_context_default_params()
        params.n_ctx = nCtx
        params.n_batch = UInt32(Self.room)
        params.n_ubatch = ubatch
        params.n_seq_max = UInt32(sequences)
        params.n_outputs_max = nOutputsMax
        (params.kv_unified, params.swa_full, params.no_perf) = (true, true, true)
        guard !llama_model_is_recurrent(model), !llama_model_is_hybrid(model), let ctx = llama_init_from_model(model, params) else { return nil }
        let vocab = llama_model_get_vocab(model)!, count = Int(llama_vocab_n_tokens(vocab))
        (self.ctx, store, self.vocab, self.count) = (ctx, Store(llama_get_memory(ctx), sequences), vocab, count)
        var buffer = [CChar](repeating: 0, count: 256)
        let pieces = (0..<count).map { t -> [UInt8] in
            let n = llama_token_to_piece(vocab, llama_token(t), &buffer, 256, 0, false)
            return n > 0 ? buffer[..<Int(n)].map { UInt8(bitPattern: $0) } : []
        }
        self.pieces = pieces
        var ascii = 0
        for (t, piece) in pieces.enumerated() where !piece.isEmpty && piece.allSatisfy({ (32..<127).contains($0) }) && !llama_vocab_is_control(vocab, llama_token(t)) {
            ascii += 1
        }
        self.asciiTokenCount = ascii
        tree = Self.tree(pieces) { llama_vocab_is_control(vocab, $0) }
        batch = llama_batch_init(Int32(Self.room), 0, 1)
    }

    deinit {
        (last, root) = (nil, nil)
        llama_batch_free(batch)
        llama_free(ctx)
    }

    private static let place: [UInt8: (x: Float, y: Float)] = {
        var out: [UInt8: (x: Float, y: Float)] = [:]
        for (y, (row, shift)) in [("qwertyuiop", Float(0)), ("asdfghjkl;'", 0.25), ("zxcvbnm,./", 0.75)].enumerated() {
            for (x, c) in row.utf8.enumerated() { out[c] = (Float(x) + shift, Float(y)) }
        }
        return out
    }()
    private static func reach(_ far: Float) -> [[Bool]] { (0..<128).map { a in (0..<128).map { b in
        if a == 32 || b == 32 { return "cvbnm".utf8.contains(UInt8(max(a, b))) && min(a, b) == 32 }
        guard a != b, let p = place[UInt8(a)], let q = place[UInt8(b)] else { return false }
        return hypot(p.x - q.x, p.y - q.y) < far
    } } }
    static let near = reach(1.3), far = reach(2.3)
    static func isLetter(_ c: UInt8) -> Bool { (97...122).contains(c) }
    static func lower(_ c: UInt8) -> UInt8 { (65...90).contains(c) ? c + 32 : c }

    private struct Failed: Error {}
    final class Store {
        let memory: OpaquePointer
        var free: [Int32]
        init(_ memory: OpaquePointer, _ count: Int32) { (self.memory, free) = (memory, Array(0..<count)) }
    }
    final class Line {
        let store: Store, id: Int32, length: Int32
        unowned let owner: ProfiledFixer
        var logits: [Float] = [], logZ: Float = 0
        init(_ store: Store, _ owner: ProfiledFixer, after parent: Line?, length: Int32) throws {
            guard let id = store.free.popLast() else { throw Failed() }
            (self.store, self.owner, self.id, self.length) = (store, owner, id, length)
            owner.liveLines += 1
            if owner.liveLines > owner.maxLiveLines { owner.maxLiveLines = owner.liveLines }
            if let parent { llama_memory_seq_cp(store.memory, parent.id, id, -1, -1) }
        }
        deinit {
            llama_memory_seq_rm(store.memory, id, -1, -1)
            store.free.append(id)
            owner.liveLines -= 1
        }
        func read(_ row: UnsafeMutablePointer<Float>?, count size: Int) {
            let t0 = nowNs()
            let n = vDSP_Length(size)
            logits = Array(UnsafeBufferPointer(start: row, count: size))
            var top: Float = 0, sum: Float = 0, count = Int32(size)
            vDSP_maxv(logits, 1, &top, n)
            var minus = -top, e = [Float](repeating: 0, count: size)
            vDSP_vsadd(logits, 1, &minus, &e, 1, n)
            vvexpf(&e, e, &count)
            vDSP_sve(e, 1, &sum, n)
            logZ = top + log(sum)
            owner.nsLogitsRead += nowNs() - t0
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
        let t0 = nowNs()
        guard llama_decode(ctx, batch) == 0 else { throw Failed() }
        let dt = nowNs() - t0
        if lastOnly {
            nsDecodePrefill += dt
            countDecodePrefill += 1
            countPrefillTokens += items.count
        } else {
            nsDecode += dt
            decodes += 1
            decoded += items.count
            batchSizeHist[items.count, default: 0] += 1
            if items.count == 1 { countSingleTokenBatches += 1 }
        }
        for (i, item) in items.enumerated() where batch.logits[i] == 1 { item.line.read(llama_get_logits_ith(ctx, Int32(i)), count: count) }
    }

    private func start(_ context: String) throws -> Line {
        var tokens = [llama_token](repeating: 0, count: context.utf8.count + 8)
        let n = llama_tokenize(vocab, context, Int32(context.utf8.count), &tokens, Int32(tokens.count), true, false)
        tokens = Array(tokens.prefix(Int(max(n, 0))))
        guard !tokens.isEmpty else { throw Failed() }
        if tokens.count > Self.room { tokens.removeSubrange(1...(tokens.count - Self.room)) }
        let line = try Line(store, self, after: nil, length: Int32(tokens.count))
        starts += 1
        try decode(tokens.map { ($0, line) }, lastOnly: true)
        return line
    }

    struct Node { var char: UInt8, token: Int32 = -1, child: Int32 = -1, next: Int32 = -1 }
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

    private var root: (context: String, line: Line?)?
    private var last: Search?

    func advance(_ keys: [UInt8], after context: String) throws -> String? {
        do {
            let t0 = nowNs()
            if let was = root, was.context != context, last?.start(after: was.context, as: context) == true { root = (context, nil) }
            guard let root, root.context == context else {
                (last, root) = (nil, nil)
                nsTakeStart += nowNs() - t0
                root = (context, try start(context))
                return nil
            }
            if last?.take(keys) != true {
                guard let line = root.line else {
                    last = nil
                    nsTakeStart += nowNs() - t0
                    self.root = (context, try start(context))
                    return nil
                }
                last = Search(self, line)
                _ = last!.take(keys)
            }
            nsTakeStart += nowNs() - t0
            return try last!.step() ? last!.text : nil
        } catch {
            (last, root) = (nil, nil)
            throw error
        }
    }

    func read(_ keys: [UInt8], after context: String) -> String? {
        (decodes, decoded) = (0, 0)
        while true {
            do { if let text = try advance(keys, after: context) { return text } } catch { return nil }
        }
    }

    func settled(whole: Bool = false) -> (text: String, keys: Int)? {
        let t0 = nowNs(); defer { nsEnds += nowNs() - t0 }
        return last?.settled(whole: whole)
    }
    func likely() -> (text: String, keys: Int)? {
        let t0 = nowNs(); defer { nsEnds += nowNs() - t0 }
        guard let last else { return nil }
        return last.ends(whole: last.keys.last == 32).first { $0.share >= enough && ($0.keys == last.keys.count || last.keys[$0.keys] == 32) }.map { ($0.text, $0.keys) }
    }
    func ending(whole: Bool) -> (text: String, keys: Int)? {
        let t0 = nowNs(); defer { nsEnds += nowNs() - t0 }
        return last?.ends(whole: whole).first.map { ($0.text, $0.keys) }
    }
    private static func plain(_ text: some Sequence<UInt8>) -> [UInt8] { text.map(lower).filter { $0 == 32 || isLetter($0) || (48...57).contains($0) } }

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
        let ends: [(text: Int, keys: Int, price: Float)]
        var parent: Line?, line: Line?, seen = 0
        init(text: [UInt8], score: Float, price: Float, used: Used, token: Int32, ends: [(text: Int, keys: Int, price: Float)] = [], parent: Line?, line: Line? = nil) {
            (self.text, self.score, self.price, self.used, self.token, self.ends, self.parent, self.line) = (text, score, price, used, token, ends, parent, line)
        }
    }

    private final class Search {
        unowned let fixer: ProfiledFixer
        let price: Price, window: Int, slack: Int
        var keys: [UInt8] = []
        var buckets: [[Reading]]
        init(_ fixer: ProfiledFixer, _ root: Line) {
            (self.fixer, price, window, slack) = (fixer, fixer.price, fixer.window, fixer.slack)
            buckets = [[Reading(text: [], score: 0, price: 0, used: Used(), token: -1, parent: nil, line: root)]]
        }

        func lateness(_ k: Int, by top: Int) -> Float { k > top ? 0 : min(price.late + Float(top - k) * price.place, price.extra) }
        func jump(_ u: Used, to k: Int) -> Float {
            let top = u.top
            guard k > top else { return 0 }
            var sum: Float = 0
            for p in u.j..<k where !u.has(p) { sum += lateness(p, by: k) - lateness(p, by: top); if sum > price.perToken { break } }
            return sum
        }
        func drop(_ u: Used) -> Float { max(0, price.extra - lateness(u.j, by: u.top)) }
        func missing(_ c: UInt8, _ u: Used) -> Float {
            if c == 39 { return price.apostrophe }
            return u.top >= 0 && ProfiledFixer.isLetter(c) && ProfiledFixer.lower(keys[u.top]) == c ? price.repeated : price.miss
        }
        func step(_ ways: [Way], _ char: UInt8) -> [Way] {
            let c = ProfiledFixer.lower(char)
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
                    let pressed = keys[k], typed = ProfiledFixer.lower(pressed)
                    guard typed == c || ProfiledFixer.far[Int(typed)][Int(c)], !w.used.has(k) else { continue }
                    let slip = typed == c ? (pressed == char ? 0 : price.shift) : ProfiledFixer.near[Int(typed)][Int(c)] ? price.near : price.far
                    add(w.used.using(k), w.cost + slip + jump(w.used, to: k))
                }
            }
            if out.count > 8 { out.sort { $0.cost < $1.cost }; out.removeLast(out.count - 8) }
            return out
        }
        func arcs(_ from: Used) -> [Arc] {
            let t0 = nowNs()
            fixer.countArcsCalls += 1
            var out: [Arc] = []
            var visits = 0
            func visit(_ n: Int32, _ ways: [Way]) {
                var child = fixer.tree[Int(n)].child
                while child >= 0 {
                    visits += 1
                    let node = fixer.tree[Int(child)], next = step(ways, node.char)
                    if !next.isEmpty {
                        if node.token >= 0 { for w in next where w.used.count > from.count { out.append(Arc(token: node.token, used: w.used, cost: w.cost)) } }
                        visit(child, next)
                    }
                    child = node.next
                }
            }
            visit(0, [Way(used: from, cost: 0)])
            fixer.countTrieVisits += visits
            fixer.countArcsReturned += out.count
            fixer.nsArcs += nowNs() - t0
            return out
        }

        private var at = 0, held = 0

        func take(_ new: [UInt8]) -> Bool {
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

        func start(after old: String, as new: String) -> Bool {
            let old = Array(old.utf8), new = ProfiledFixer.plain(new.utf8)
            guard let (start, n) = buckets.reversed().lazy.joined().compactMap({ r in
                r.ends.last { ProfiledFixer.plain(old + r.text[..<$0.text]) == new }.map { (Array(r.text[..<$0.text]), $0.keys) }
            }).first else { return false }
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
            guard left.dropFirst(max(0, at - n)).contains(where: { !$0.isEmpty }) else { return false }
            (keys, buckets, at, held) = (Array(keys[n...]), left, max(0, at - n), max(0, held - n))
            return true
        }

        func step() throws -> Bool {
            let tStart = nowNs()
            let n = keys.count, margin = fixer.margin
            while at < n, buckets[at].isEmpty { at += 1 }
            guard at < n else {
                buckets[n] = best(buckets[n], above: -.infinity)
                release(before: n - window - slack)
                fixer.nsOtherStep += nowNs() - tStart
                return true
            }
            let c = at
            var floor = [Float](repeating: -.infinity, count: n + 2)
            for i in stride(from: n, to: c, by: -1) { floor[i] = max(floor[i + 1], (buckets[i].map(\.score).max() ?? -.infinity) - margin) }
            buckets[c] = best(buckets[c], above: floor[c + 1])
            let fresh = buckets[c].filter { $0.line == nil }
            fixer.nsOtherStep += nowNs() - tStart
            if !fresh.isEmpty {
                if fresh.allSatisfy({ $0.price == 0 && $0.score <= floor[c + 1] }) { fixer.countPrice0OnlyBatches += 1 }
                while fixer.store.free.count < fresh.count, held < c { release(before: held + 1) }
                for r in fresh { r.line = try Line(fixer.store, fixer, after: r.parent, length: r.parent!.length + 1); r.parent = nil }
                try fixer.decode(fresh.map { ($0.token, $0.line!) })
            }
            var known: [Used: [Arc]] = [:]
            for r in buckets[c] {
                let line = r.line!, arcs = known[r.used] ?? self.arcs(r.used)
                known[r.used] = arcs
                let tExp = nowNs()
                for a in arcs where r.seen == 0 || a.used.top >= r.seen {
                    let score = r.score + (line.logits[Int(a.token)] - line.logZ) - a.cost, to = a.used.count
                    guard score > floor[to] || r.price + a.cost == 0 else { continue }
                    floor[to] = max(floor[to], score - margin)
                    let piece = fixer.pieces[Int(a.token)], ended = piece.first == 32 && r.used.mask == 0 && !r.text.isEmpty
                    buckets[to].append(Reading(text: r.text + piece, score: score, price: r.price + a.cost, used: a.used, token: a.token,
                                               ends: ended ? r.ends + [(r.text.count, r.used.j, r.price)] : r.ends, parent: line))
                    fixer.countArcsAppended += 1
                }
                r.seen = n
                fixer.nsExpand += nowNs() - tExp
            }
            let tRel = nowNs()
            release(before: min(c + 1, n - window - slack))
            at = c + 1
            fixer.nsOtherStep += nowNs() - tRel
            return false
        }
        private func release(before end: Int) {
            while held < end { buckets[held] = []; held += 1 }
        }
        func best(_ all: [Reading], above bar: Float) -> [Reading] {
            var texts = Set<[UInt8]>(), out: [Reading] = []
            for r in all.sorted(by: { $0.score > $1.score }) {
                guard r.score > bar && out.count < fixer.beam || r.price == 0 && !out.contains(where: { $0.price == 0 }) else { continue }
                if texts.insert(r.text).inserted { out.append(r) }
            }
            return out
        }
        func ends(whole: Bool) -> [(text: String, keys: Int, share: Float)] {
            guard let all = buckets.last, let top = all.first else { return [] }
            let weights = all.map { exp($0.score - top.score) }, sum = weights.reduce(0, +), texts = all.map { ProfiledFixer.plain($0.text) }
            return ((whole ? [(text: top.text.count, keys: keys.count, price: top.price)] : []) + top.ends.reversed()).map { end in
                let start = ProfiledFixer.plain(top.text[..<end.text])
                let agree = zip(texts, weights).filter { $0.0.starts(with: start) && ($0.0.count == start.count || $0.0[start.count] == 32) }.map(\.1).reduce(0, +)
                return (String(decoding: top.text[..<end.text], as: UTF8.self), end.keys, agree / sum)
            }
        }
        func settled(whole: Bool) -> (text: String, keys: Int)? {
            ends(whole: whole).enumerated().first { $0 >= fixer.least && $1.share >= fixer.share || $0 == fixer.most }.map { ($1.text, $1.keys) }
        }
        var text: String { String(decoding: buckets.last?.first?.text ?? [], as: UTF8.self) }
    }
}

// MARK: Shared harness helpers (matching bench/garble/main.swift)

struct Key { var char: UInt8, ms: Float }
func lower(_ c: UInt8) -> UInt8 { ProfiledFixer.lower(c) }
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

struct Screen {
    private var now: [Int: String] = [:], history: [Int: [(ms: Float, state: String)]] = [:]
    private(set) var swaps = 0, revised = 0
    private var stood: [(word: String, fixed: Bool)] = []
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
        var i = 0
        for run in Fix.align(stood.map(\.word), stands.map(\.word)) {
            if run.changed { revised += stood[i..<(i + run.was.count)].count { $0.fixed } }
            i += run.was.count
        }
        for w in Set(next.keys).union(now.keys) where next[w] != now[w] { history[w, default: []].append((ms, next[w] ?? "")) }
        now = next
    }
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

struct Typed: Codable {
    var round: String?
    var meant: String?
    var context: String
    var keys: [[Float]]
    var pressed: [Key] { keys.map { Key(char: UInt8($0[0]), ms: $0[1]) } }
}

@main
struct ProfileMain {
    static func main() throws {
        // Usage: profile <model.gguf> <file1.jsonl> [file2.jsonl ...] [-- key=value ...]
        var args = Array(CommandLine.arguments.dropFirst())
        let modelPath = args.removeFirst()
        var opt: [String: String] = [:]
        var files: [String] = []
        for a in args {
            if a.contains("=") {
                let p = a.split(separator: "=", maxSplits: 1)
                opt[String(p[0])] = String(p[1])
            } else {
                files.append(a)
            }
        }
        func optInt(_ k: String, _ d: Int) -> Int { opt[k].flatMap(Int.init) ?? d }
        func optFloat(_ k: String, _ d: Float) -> Float { opt[k].flatMap(Float.init) ?? d }

        llama_log_set({ _, _, _ in }, nil)
        llama_backend_init()
        let m0 = memSnap()
        var modelParams = llama_model_default_params()
        modelParams.n_gpu_layers = -1
        let model = llama_model_load_from_file(modelPath, modelParams)!
        let m1 = memSnap()

        let seqs = Int32(optInt("seqs", 128))
        let ubatch = UInt32(optInt("ubatch", 512))
        let nCtx = UInt32(optInt("nctx", 2048))
        let nOut = UInt32(optInt("nout", 0))
        var fixer: ProfiledFixer! = ProfiledFixer(model: model, sequences: seqs, batch: ubatch, nCtx: nCtx, nOutputsMax: nOut)!
        fixer.beam = optInt("beam", 8)
        fixer.share = optFloat("sure", 0.9)
        fixer.enough = optFloat("likely", 0.8)
        fixer.window = optInt("window", 12)
        fixer.slack = optInt("slack", 8)
        let m2 = memSnap()

        print(String(format: "MEM before_load: fp=%.1f peak=%.1f metal=%.1f rss=%.1f MB", m0.footprintMB, m0.peakFootprintMB, m0.metalMB, m0.rssMB))
        print(String(format: "MEM after_model: fp=%.1f peak=%.1f metal=%.1f rss=%.1f MB", m1.footprintMB, m1.peakFootprintMB, m1.metalMB, m1.rssMB))
        print(String(format: "MEM after_fixer: fp=%.1f peak=%.1f metal=%.1f rss=%.1f MB  (delta_fp=+%.1f MB, delta_metal=+%.1f MB)",
                     m2.footprintMB, m2.peakFootprintMB, m2.metalMB, m2.rssMB, m2.footprintMB - m1.footprintMB, m2.metalMB - m1.metalMB))
        print("VOCAB total=\(fixer.count) ascii_tokens=\(fixer.asciiTokenCount) trie_nodes=\(fixer.tree.count)")

        let cpu0 = cpuSeconds()
        let wall0 = nowNs()

        var grandWrong = 0, grandWords = 0, grandReads = 0, grandDecodes = 0, grandDecoded = 0, grandSwaps = 0, grandRevised = 0, grandFlashes = 0, grandAfresh = 0
        var grandFirst: [Float] = [], grandLast: [Float] = [], grandReadMs: [Double] = []
        var totalKeys = 0

        for path in files {
            let rawLines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map(String.init)
            let real = try rawLines.map { try JSONDecoder().decode(Typed.self, from: Data($0.utf8)) }
            let rounds = real.reduce(into: [String]()) { if !$0.contains($1.round!) { $0.append($1.round!) } }
            for round in rounds {
                let lines = real.filter { $0.round == round }
                var total = 0, atEnd = 0, perfect = 0, ms: [Double] = []
                var decodes = 0, decoded = 0, swaps = 0, first: [Float] = [], last: [Float] = [], revised = 0, flashes = 0, afresh = 0
                for line in lines {
                    let truth = line.meant!, keys = line.pressed, want = words(truth)
                    total += want.count
                    totalKeys += keys.count
                    let before = line.context + "\n"
                    let starts0 = fixer.starts
                    _ = fixer.read([], after: before)
                    var fixed = "", free = keys.first?.ms ?? 0, done = Done(""), screen = Screen()
                    var k = 0
                    while k < keys.count {
                        free = max(free, keys[k].ms)
                        var to = k + 1
                        while to < keys.count, keys[to].ms <= free { to += 1 }
                        func timed(_ typed: String, after: String) -> String {
                            let t = nowNs(), text = fixer.read(Array(typed.utf8), after: before + after)!
                            decodes += fixer.decodes; decoded += fixer.decoded
                            let dt = Double(nowNs() - t) / 1e6
                            ms.append(dt)
                            free += Float(dt)
                            return text
                        }
                        let all = string(Array(keys[..<to]))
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
                            let whole = to == keys.count || !ProfiledFixer.isLetter(lower(keys[to - 1].char)) && keys[to - 1].char != 39
                            func reading(_ end: (text: String, keys: Int)?) -> Fix.Reading? { end.map { .init(text: $0.text, keys: $0.keys) } }
                            return (line, .init(settled: reading(fixer.settled(whole: whole)), likely: reading(fixer.likely()), ending: reading(fixer.ending(whole: whole))))
                        }
                        screen.show(fixed, over: all, at: free)
                        if let (line, answer) = read() { put(line.ready(answer), at: free) }
                        let pause = keys[to - 1].ms + 500
                        if to == keys.count || keys[to].ms > max(free, pause), let (line, answer) = read() { put(line.ending(answer), at: to == keys.count ? free : max(free, pause)) }
                        k = to
                    }
                    afresh += fixer.starts - starts0 - 1
                    let seen = screen.tally(keys)
                    first += seen.first; last += seen.last; revised += screen.revised; flashes += seen.flashes; swaps += screen.swaps
                    let end = wrong(fixed, truth)
                    atEnd += end; perfect += end == 0 ? 1 : 0
                }
                ms.sort(); first.sort(); last.sort()
                func at(_ a: [Float], _ p: Int) -> Float { a.isEmpty ? 0 : a[min(a.count - 1, a.count * p / 100)] }
                func atd(_ a: [Double], _ p: Int) -> Double { a.isEmpty ? 0 : a[min(a.count - 1, a.count * p / 100)] }
                print(String(format: "ROUND %-8s wrong=%2d/%3d (%.1f%%) perfect=%2d/%2d | read_ms p50=%3.0f p95=%3.0f max=%4.0f (n=%d) | show_ms p50=%4.0f p95=%4.0f max=%4.0f | stay_ms p50=%4.0f p95=%4.0f | rev=%d flash=%d afresh=%d | decodes=%d tokens=%d",
                             (round as NSString).utf8String!, atEnd, total, 100.0 * Double(atEnd) / Double(total), perfect, lines.count,
                             atd(ms, 50), atd(ms, 95), atd(ms, 100), ms.count,
                             at(first, 50), at(first, 95), at(first, 100),
                             at(last, 50), at(last, 95),
                             revised, flashes, afresh, decodes, decoded))
                grandWrong += atEnd; grandWords += total; grandReads += ms.count; grandDecodes += decodes; grandDecoded += decoded
                grandSwaps += swaps; grandRevised += revised; grandFlashes += flashes; grandAfresh += afresh
                grandFirst += first; grandLast += last; grandReadMs += ms
            }
        }

        let wallS = Double(nowNs() - wall0) / 1e9
        let cpuS = cpuSeconds() - cpu0
        let m3 = memSnap()
        grandFirst.sort(); grandLast.sort(); grandReadMs.sort()
        func at(_ a: [Float], _ p: Int) -> Float { a.isEmpty ? 0 : a[min(a.count - 1, a.count * p / 100)] }
        func atd(_ a: [Double], _ p: Int) -> Double { a.isEmpty ? 0 : a[min(a.count - 1, a.count * p / 100)] }

        print(String(format: "\nTOTAL wrong=%d/%d (%.2f%%) keys=%d reads=%d decodes=%d (+%d prefill) tokens=%d (+%d prefill) afresh=%d",
                     grandWrong, grandWords, 100.0 * Double(grandWrong) / Double(grandWords), totalKeys, grandReads, grandDecodes, fixer.countDecodePrefill, grandDecoded, fixer.countPrefillTokens, grandAfresh))
        print(String(format: "LATENCY read_ms p50=%.0f p95=%.0f max=%.0f | show_ms p50=%.0f p95=%.0f max=%.0f | stay_ms p50=%.0f p95=%.0f max=%.0f | swaps=%d rev=%d flash=%d",
                     atd(grandReadMs, 50), atd(grandReadMs, 95), atd(grandReadMs, 100),
                     at(grandFirst, 50), at(grandFirst, 95), at(grandFirst, 100),
                     at(grandLast, 50), at(grandLast, 95), at(grandLast, 100),
                     grandSwaps, grandRevised, grandFlashes))
        print(String(format: "TIME wall=%.3fs cpu=%.3fs (%.1f ms/key, %.1f ms/word)", wallS, cpuS, wallS * 1000 / Double(totalKeys), wallS * 1000 / Double(grandWords)))
        let toMs = { (ns: UInt64) in Double(ns) / 1e6 }
        let sumProfiled = toMs(fixer.nsDecode + fixer.nsDecodePrefill + fixer.nsLogitsRead + fixer.nsArcs + fixer.nsExpand + fixer.nsOtherStep + fixer.nsTakeStart + fixer.nsEnds)
        print(String(format: "BREAKDOWN (ms): decode=%.0f prefill=%.0f logitsRead=%.0f arcs=%.0f expand=%.0f otherStep=%.0f takeStart=%.0f ends=%.0f (sum=%.0f)",
                     toMs(fixer.nsDecode), toMs(fixer.nsDecodePrefill), toMs(fixer.nsLogitsRead), toMs(fixer.nsArcs),
                     toMs(fixer.nsExpand), toMs(fixer.nsOtherStep), toMs(fixer.nsTakeStart), toMs(fixer.nsEnds), sumProfiled))
        print(String(format: "STATS maxLiveLines=%d arcsCalls=%d trieVisits=%d arcsReturned=%d arcsAppended=%d price0OnlyBatches=%d singleTokenBatches=%d",
                     fixer.maxLiveLines, fixer.countArcsCalls, fixer.countTrieVisits, fixer.countArcsReturned, fixer.countArcsAppended,
                     fixer.countPrice0OnlyBatches, fixer.countSingleTokenBatches))
        let histStr = fixer.batchSizeHist.sorted(by: { $0.key < $1.key }).map { "\($0.key):\($0.value)" }.joined(separator: " ")
        print("BATCH_HIST: \(histStr)")
        print(String(format: "MEM after_run: fp=%.1f peak=%.1f metal=%.1f rss=%.1f MB (peak_over_model=+%.1f MB)",
                     m3.footprintMB, m3.peakFootprintMB, m3.metalMB, m3.rssMB, m3.peakFootprintMB - m1.footprintMB))

        fixer = nil
        llama_model_free(model)
    }
}
