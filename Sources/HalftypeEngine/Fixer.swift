import Accelerate
import Foundation
import llama

/// Undoes very sloppy typing: Halftype's `Constraint` made soft.
///
/// Architecture (`arch_x`, measured in `bench/garble/results/2026-12-21-10x.md`):
/// 1. Extracts an ~63k lowercase English lexicon directly from the loaded model's own vocabulary (+ standard contractions and
///    dynamic words from `context`), with an 8-prompt unbiased unigram prior — no external dictionary or tables.
/// 2. Generates plausible word fixes on CPU (~0.2 ms) using exact Halftype keyboard edit costs (adjacent/far keys, misses,
///    extras, transpositions, 2/3-word run-ons, interior punctuation, and cross-space merges/re-splits) plus Context-Hot
///    top-K recall from cached logits.
/// 3. Scores every 1-token candidate in 0 GPU calls via O(1) lookup in pooled Float16 logits, batches multi-token candidates
///    into one selective Fused Score-and-Warm tree batch, speculatively batches clean stretches, and reuses context prefix KV.
///
/// Not thread safe; confined to `Engine`'s serial queue. Nothing here is from Naimer Keyboard's code or tables (CREDITS.md).
final class Fixer {
    /// In nats, set by hand and checked in `bench/garble`. One set for every level of garbling.
    struct Price {
        var near: Float = 4          // the key beside the right one
        var far: Float = 7           // a key two away from it
        var miss: Float = 5          // no key for a letter
        var repeated: Float = 0.7    // no second press of a double letter
        var apostrophe: Float = 1.5
        var extra: Float = 4         // a key that stands for nothing
        var late: Float = 0.7        // a key out of order
        var place: Float = 1.5       // for each place it is late by
        var shift: Float = 1         // the right letter in the other case
        var perToken: Float = 9.5    // the most one token may pay
    }
    var price = Price() { didSet { aligner = WordAligner(price) } }
    var beam = 6, margin: Float = 6
    /// Kept for `bench/garble` compatibility.
    var window = 12, slack = 8
    /// A word is settled once `least` whole words have followed it and readings with `share` of the probability agree on it, or once `most` have.
    var share: Float = 0.9, least = 1, most = 6
    /// What readings with this share of the probability agree on is likely right: shown, and still open to change until it's settled.
    var enough: Float = 0.8

    private static let specMax = 6
    private static let specMinLP: Float = -9.5
    private static let maxSingleCands = 32
    private static let maxTreeCands = 8
    private static let maxTreeToks = 10

    /// What the last read decoded, for the bench.
    private(set) var decodes = 0, decoded = 0
    /// How many times a line was started afresh, for the bench and tests.
    private(set) var starts = 0

    private static let defaultContext: UInt32 = 640
    private static let defaultBatch: UInt32 = 384
    private static let defaultUbatch: UInt32 = 32
    private static let defaultSequences: Int32 = 16
    private static let defaultOutputs: UInt32 = 24

    private let ctx: OpaquePointer
    private let store: Store
    private let vocab: OpaquePointer
    private let vocabCount: Int
    private var batch: llama_batch
    private let maxBatch: Int
    private let maxOutputs: Int
    private var zDiff: [Float]
    private var zExp: [Float]
    private let f16Pool: F16Pool
    private var aligner: WordAligner

    // Lexicon derived directly from the loaded model's own vocabulary.
    private struct LexEntry {
        var bytesStart: Int32
        var bytesLen: UInt8
        var c0: UInt8
        var c1: UInt8
        var alphaMask: UInt32
        var unigramLP: Float
        var spaceTok: Int32
        var spaceCapTok: Int32
        var bareTok: Int32
        var bareCapTok: Int32
        var multiSpaceToks: [Int32]
        var multiBareToks: [Int32]
    }
    private var lexBytes: [UInt8] = []
    private var lexEntries: [LexEntry] = []
    private var lexByLen: [[Int32]] = Array(repeating: [], count: 28)
    private var lexByWord: [[UInt8]: Int32] = [:]
    private var vocabToLex: [Int32] = []
    private var vocabHasSpace: [Bool] = []
    private var cleanWordVocab: [[UInt8]: Int32] = [:]

    private struct ExtraWord {
        var bytes: [UInt8]
        var lowerBytes: [UInt8]
        var spaceToks: [Int32]
        var bareToks: [Int32]
    }
    private var contextWords: [ExtraWord] = []

    init?(model: OpaquePointer, sequences: Int32 = Fixer.defaultSequences, batch ubatch: UInt32 = Fixer.defaultUbatch) {
        let clampedSeqs = max(Int32(8), min(sequences, 24))
        let clampedUbatch = max(UInt32(16), min(ubatch, 64))
        var params = llama_context_default_params()
        params.n_ctx = Self.defaultContext
        params.n_batch = Self.defaultBatch
        params.n_ubatch = clampedUbatch
        params.n_seq_max = UInt32(clampedSeqs)
        params.n_outputs_max = max(Self.defaultOutputs, UInt32(clampedSeqs))
        params.kv_unified = true
        params.swa_full = true
        params.no_perf = true
        params.type_k = GGML_TYPE_Q8_0
        params.type_v = GGML_TYPE_Q8_0
        params.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
        // Recurrent / hybrid state (Qwen 3.5) doesn't batch cleanly across sequences.
        guard !llama_model_is_recurrent(model), !llama_model_is_hybrid(model),
              let ctx = llama_init_from_model(model, params) else { return nil }
        let vocab = llama_model_get_vocab(model)!
        let vCount = Int(llama_vocab_n_tokens(vocab))
        self.ctx = ctx
        self.store = Store(llama_get_memory(ctx), clampedSeqs)
        self.vocab = vocab
        self.vocabCount = vCount
        self.maxBatch = Int(Self.defaultBatch)
        self.maxOutputs = Int(params.n_outputs_max)
        self.batch = llama_batch_init(Int32(Self.defaultBatch), 0, 1)
        self.zDiff = [Float](repeating: 0, count: vCount)
        self.zExp = [Float](repeating: 0, count: vCount)
        self.f16Pool = F16Pool(vCount)
        self.aligner = WordAligner(Price())

        buildLexicon()
    }

    deinit {
        (session, root, lastPrefix) = (nil, nil, nil)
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
    private static func reach(_ far: Float) -> [[Bool]] {
        (0..<128).map { a in
            (0..<128).map { b in
                if a == 32 || b == 32 { return "cvbnm".utf8.contains(UInt8(max(a, b))) && min(a, b) == 32 }
                guard a != b, let p = place[UInt8(a)], let q = place[UInt8(b)] else { return false }
                return hypot(p.x - q.x, p.y - q.y) < far
            }
        }
    }

    static let near = reach(1.3), far = reach(2.3)

    private static let nearFlat: [UInt8] = {
        var t = [UInt8](repeating: 0, count: 128 * 128)
        for a in 0..<128 { for b in 0..<128 where near[a][b] { t[a * 128 + b] = 1 } }
        return t
    }()
    private static let farFlat: [UInt8] = {
        var t = [UInt8](repeating: 0, count: 128 * 128)
        for a in 0..<128 { for b in 0..<128 where far[a][b] { t[a * 128 + b] = 1 } }
        return t
    }()
    private static let charNearAlphaMask: [UInt32] = {
        var m = [UInt32](repeating: 0, count: 128)
        for c in 0..<128 {
            var bits: UInt32 = 0
            for a in 97...122 {
                if a == c || near[c][a] { bits |= (1 << UInt32(a - 97)) }
            }
            m[c] = bits
        }
        return m
    }()

    static func isLetter(_ c: UInt8) -> Bool { (97...122).contains(c) }
    static func lower(_ c: UInt8) -> UInt8 { (65...90).contains(c) ? c + 32 : c }
    private static func isAlpha(_ c: UInt8) -> Bool { (65...90).contains(c) || (97...122).contains(c) }
    private static func isDigit(_ c: UInt8) -> Bool { (48...57).contains(c) }
    /// " # $ % & ( ) * + < > @ ^ _ { | } ~
    static func isShiftedSymbol(_ c: UInt8) -> Bool {
        switch c { case 34, 35, 36, 37, 38, 40, 41, 42, 43, 60, 62, 64, 94, 95, 123, 124, 125, 126: return true; default: return false }
    }
    private static func isTrailPunct(_ c: UInt8) -> Bool { c == 46 || c == 44 || c == 33 || c == 63 || c == 59 || c == 58 }
    private static func plain(_ text: some Sequence<UInt8>) -> [UInt8] {
        text.map(lower).filter { $0 == 32 || isLetter($0) || isDigit($0) }
    }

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

    /// Exact Halftype keyboard aligner over a single candidate word vs a typed slice (including transpositions & dropped leading extras).
    private struct WordAligner {
        let price: Price
        init(_ price: Price) { self.price = price }

        func cost(candBytes: UnsafeBufferPointer<UInt8>, ps: Int, pe: Int, slice: [UInt8], budget: Float) -> Float {
            let n = slice.count
            let m = pe - ps
            guard n > 0 && m > 0 else { return .infinity }
            // A symbol typed with Shift (q&a, @dana) is never a slip: no reading may drop it.
            let held = slice.firstIndex(where: Fixer.isShiftedSymbol) ?? n, symbol = held < n
            var curWays: [(used: Used, cost: Float)] = [(Used(), 0)]
            if n >= 2 && held > 0 && price.extra <= budget { curWays.append((Used(j: 1, mask: 0), price.extra)) }
            if n >= 3 && held > 1 && 2 * price.extra <= budget { curWays.append((Used(j: 2, mask: 0), 2 * price.extra)) }
            var nextWays: [(used: Used, cost: Float)] = []
            nextWays.reserveCapacity(16)
            let nearF = Fixer.nearFlat, farF = Fixer.farFlat
            let nearP = price.near, farP = price.far, missP = price.miss, repP = price.repeated
            let apoP = price.apostrophe, extraP = price.extra, lateP = price.late, placeP = price.place

            for ci in ps..<pe {
                let c = candBytes[ci]
                nextWays.removeAll(keepingCapacity: true)
                for w in curWays {
                    let u = w.used
                    // 1. Missing key (or repeated letter / apostrophe)
                    let mCost: Float
                    if c == 39 { mCost = apoP }
                    else if u.top >= 0 && Fixer.isLetter(c) && slice[u.top] == c { mCost = repP }
                    else { mCost = missP }
                    if w.cost + mCost <= budget {
                        nextWays.append((u, w.cost + mCost))
                    }
                    // 2. Consume a key in [u.j ..< min(n, u.j + 4)]
                    let kEnd = min(n, u.j + 4)
                    if u.j < kEnd {
                        for k in u.j..<kEnd {
                            if u.has(k) { continue }
                            let typed = slice[k]
                            let slip: Float
                            if typed == c { slip = 0 }
                            else if nearF[Int(typed) * 128 + Int(c)] != 0 { slip = nearP }
                            else if farF[Int(typed) * 128 + Int(c)] != 0 { slip = farP }
                            else { continue }
                            let dist = k - u.j
                            var jCost: Float = 0
                            if dist > 0 {
                                if symbol && (u.j..<k).contains(where: { !u.has($0) && Fixer.isShiftedSymbol(slice[$0]) }) { continue }
                                let skipped = dist - (u.mask & ((1 << UInt32(dist)) - 1)).nonzeroBitCount
                                let jumpCost = lateP + Float(max(0, skipped - 1)) * placeP
                                jCost = min(jumpCost, Float(skipped) * extraP)
                            }
                            let nc = w.cost + slip + jCost
                            if nc <= budget {
                                nextWays.append((u.using(k), nc))
                            }
                        }
                    }
                }
                if nextWays.isEmpty { return .infinity }
                curWays.removeAll(keepingCapacity: true)
                for item in nextWays {
                    if let idx = curWays.firstIndex(where: { $0.used == item.used }) {
                        if item.cost < curWays[idx].cost { curWays[idx].cost = item.cost }
                    } else {
                        curWays.append(item)
                    }
                }
                if curWays.count > 10 {
                    curWays.sort { $0.cost < $1.cost }
                    curWays.removeSubrange(10...)
                }
            }
            var best: Float = .infinity
            for w in curWays where !symbol || !(w.used.j..<n).contains(where: { !w.used.has($0) && Fixer.isShiftedSymbol(slice[$0]) }) {
                let left = n - w.used.count
                let total = w.cost + Float(left) * extraP
                if total < best { best = total }
            }
            return best <= budget ? best : .infinity
        }
    }

    // MARK: Model state & pooled Float16 logits

    private struct Failed: Error {}

    private final class F16Pool {
        let vocabCount: Int
        var free: [[UInt16]] = []
        init(_ vocabCount: Int) { self.vocabCount = vocabCount }
        func borrow() -> [UInt16] {
            if let buf = free.popLast() { return buf }
            return [UInt16](unsafeUninitializedCapacity: vocabCount) { _, c in c = self.vocabCount }
        }
        func giveBack(_ buf: inout [UInt16]) {
            if free.count < 24 { var tmp: [UInt16] = []; swap(&tmp, &buf); free.append(tmp) }
        }
    }

    private final class Store {
        let memory: OpaquePointer
        var free: [Int32]
        init(_ memory: OpaquePointer, _ count: Int32) { (self.memory, free) = (memory, Array((0..<count).reversed())) }
    }

    private final class Line {
        let pool: F16Pool
        let store: Store, id: Int32, length: Int32
        var logits16: [UInt16] = []
        var hotToks: [(tok: Int32, lexIdx: Int32, lp: Float)] = []
        var logZ: Float = 0

        init(_ owner: Fixer, after parent: Line?, length: Int32) throws {
            guard let id = owner.store.free.popLast() else { throw Failed() }
            (self.pool, self.store, self.id, self.length) = (owner.f16Pool, owner.store, id, length)
            if let parent { llama_memory_seq_cp(store.memory, parent.id, id, -1, -1) }
        }
        init(_ owner: Fixer, after parent: Line, prefixLen: Int32, newLength: Int32) throws {
            guard let id = owner.store.free.popLast() else { throw Failed() }
            (self.pool, self.store, self.id, self.length) = (owner.f16Pool, owner.store, id, newLength)
            llama_memory_seq_cp(store.memory, parent.id, id, 0, prefixLen)
        }
        deinit {
            if !logits16.isEmpty { pool.giveBack(&logits16) }
            llama_memory_seq_rm(store.memory, id, -1, -1)
            store.free.append(id)
        }
        @inline(__always) func exactLogP(_ vocabId: Int32) -> Float {
            Float(Float16(bitPattern: logits16[Int(vocabId)])) - logZ
        }
    }

    @inline(__always)
    private func computeLogZ(_ row: UnsafePointer<Float>) -> Float {
        let n = vocabCount
        var top: Float = 0
        vDSP_maxv(row, 1, &top, vDSP_Length(n))
        var negTop = -top, n32 = Int32(n), sumExp: Float = 0
        zDiff.withUnsafeMutableBufferPointer { dBuf in
            zExp.withUnsafeMutableBufferPointer { eBuf in
                vDSP_vsadd(row, 1, &negTop, dBuf.baseAddress!, 1, vDSP_Length(n))
                vvexpf(eBuf.baseAddress!, dBuf.baseAddress!, &n32)
                vDSP_sve(eBuf.baseAddress!, 1, &sumExp, vDSP_Length(n))
            }
        }
        return top + logf(max(sumExp, 1e-30))
    }

    private func captureLogits(_ row: UnsafePointer<Float>, into line: Line) {
        let lz = computeLogZ(row)
        line.logZ = lz
        var f16 = line.logits16.isEmpty ? f16Pool.borrow() : line.logits16
        line.logits16 = []
        f16.withUnsafeMutableBufferPointer { dst in
            var srcImg = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: row), height: 1, width: vImagePixelCount(vocabCount), rowBytes: vocabCount * 4)
            var dstImg = vImage_Buffer(data: dst.baseAddress!, height: 1, width: vImagePixelCount(vocabCount), rowBytes: vocabCount * 2)
            vImageConvert_PlanarFtoPlanar16F(&srcImg, &dstImg, 0)
        }
        line.logits16 = f16
        let cut = lz - 8.5
        var hot: [(Int32, Int32, Float)] = []
        hot.reserveCapacity(256)
        vocabToLex.withUnsafeBufferPointer { v2l in
            let vBase = v2l.baseAddress!
            for t in 0..<vocabCount {
                let v = row[t]
                if v >= cut {
                    let li = vBase[t]
                    if li >= 0 { hot.append((Int32(t), li, v - lz)) }
                }
            }
        }
        line.hotToks = hot
    }

    private func tokenize(_ bytes: [UInt8]) -> [Int32] {
        var tbuf = [llama_token](repeating: 0, count: bytes.count + 8)
        let n = bytes.withUnsafeBytes { raw -> Int in
            Int(llama_tokenize(vocab, raw.bindMemory(to: CChar.self).baseAddress!, Int32(bytes.count), &tbuf, Int32(tbuf.count), false, false))
        }
        return n > 0 ? Array(tbuf.prefix(n)) : []
    }

    /// Build the English lexicon directly from the loaded model's own vocabulary + 8-prompt unbiased unigram prior.
    private func buildLexicon() {
        var unigram = [Float](repeating: -18.0, count: vocabCount)
        do {
            let prompts = ["\n", "Okay,", "Yes and", "It is", "want to", "So I", "for the", "thank"]
            var lines: [Line] = [], outIdxs: [Int] = [], bi = 0
            for p in prompts {
                var toks = [llama_token](repeating: 0, count: 16)
                let nt = Int(llama_tokenize(vocab, p, Int32(p.utf8.count), &toks, 16, true, false))
                if nt <= 0 || bi + nt > maxBatch || store.free.isEmpty { continue }
                let l = try Line(self, after: nil, length: Int32(nt))
                lines.append(l)
                for i in 0..<nt {
                    batch.token[bi] = toks[i]; batch.pos[bi] = Int32(i)
                    batch.n_seq_id[bi] = 1; batch.seq_id[bi]![0] = l.id
                    batch.logits[bi] = (i == nt - 1) ? 1 : 0
                    if i == nt - 1 { outIdxs.append(bi) }
                    bi += 1
                }
            }
            if bi > 0 {
                batch.n_tokens = Int32(bi)
                if llama_decode(ctx, batch) == 0 {
                    for idx in outIdxs {
                        if let row = llama_get_logits_ith(ctx, Int32(idx)) {
                            let lz = computeLogZ(row)
                            for t in 0..<vocabCount {
                                let lp = row[t] - lz
                                if lp > unigram[t] { unigram[t] = lp }
                            }
                        }
                    }
                }
            }
            lines.removeAll()
        } catch {}
        for t in 0..<vocabCount {
            let rankFloor: Float = -3.5 - 0.85 * logf(Float(t + 1))
            if rankFloor > unigram[t] { unigram[t] = rankFloor }
        }

        var mapIdx: [[UInt8]: Int] = [:]
        mapIdx.reserveCapacity(70_000)
        lexBytes.reserveCapacity(600_000)
        lexEntries.reserveCapacity(70_000)

        func getOrCreate(_ lowerWord: [UInt8]) -> Int {
            if let idx = mapIdx[lowerWord] { return idx }
            let idx = lexEntries.count
            let start = Int32(lexBytes.count)
            lexBytes += lowerWord
            var mask: UInt32 = 0
            for b in lowerWord where b >= 97 && b <= 122 { mask |= (1 << UInt32(b - 97)) }
            let e = LexEntry(
                bytesStart: start, bytesLen: UInt8(lowerWord.count),
                c0: lowerWord[0], c1: lowerWord.count > 1 ? lowerWord[1] : 0,
                alphaMask: mask, unigramLP: -18.0,
                spaceTok: -1, spaceCapTok: -1, bareTok: -1, bareCapTok: -1,
                multiSpaceToks: [], multiBareToks: []
            )
            lexEntries.append(e)
            mapIdx[lowerWord] = idx
            return idx
        }

        var buf = [CChar](repeating: 0, count: 256)
        for t in 0..<vocabCount {
            let tok = llama_token(t)
            if llama_vocab_is_control(vocab, tok) { continue }
            let n = Int(llama_token_to_piece(vocab, tok, &buf, 256, 0, false))
            if n <= 1 || n > 24 { continue }
            if UInt8(bitPattern: buf[0]) == 32 {
                let wLen = n - 1
                var allLower = true, isCap = false, valid = true
                var lowerW = [UInt8]()
                lowerW.reserveCapacity(wLen)
                for i in 1..<n {
                    let b = UInt8(bitPattern: buf[i])
                    if b >= 97 && b <= 122 { lowerW.append(b) }
                    else if b >= 65 && b <= 90 { if i == 1 { isCap = true; allLower = false; lowerW.append(b + 32) } else { valid = false; break } }
                    else if b == 39 && i > 1 && i < n - 1 { lowerW.append(b) }
                    else { valid = false; break }
                }
                if !valid || lowerW.isEmpty { continue }
                let idx = getOrCreate(lowerW)
                if allLower {
                    lexEntries[idx].spaceTok = Int32(t)
                    if unigram[t] > lexEntries[idx].unigramLP { lexEntries[idx].unigramLP = unigram[t] }
                    if wLen >= 3 && !lowerW.contains(39) { cleanWordVocab[[32] + lowerW] = Int32(t) }
                } else if isCap {
                    lexEntries[idx].spaceCapTok = Int32(t)
                    if unigram[t] - 1.5 > lexEntries[idx].unigramLP { lexEntries[idx].unigramLP = unigram[t] - 1.5 }
                }
            }
        }
        for t in 0..<vocabCount {
            let tok = llama_token(t)
            if llama_vocab_is_control(vocab, tok) { continue }
            let n = Int(llama_token_to_piece(vocab, tok, &buf, 256, 0, false))
            if n <= 0 || n > 24 || UInt8(bitPattern: buf[0]) == 32 { continue }
            var allLower = true, isCap = false, valid = true
            var lowerW = [UInt8]()
            lowerW.reserveCapacity(n)
            for i in 0..<n {
                let b = UInt8(bitPattern: buf[i])
                if b >= 97 && b <= 122 { lowerW.append(b) }
                else if b >= 65 && b <= 90 { if i == 0 { isCap = true; allLower = false; lowerW.append(b + 32) } else { valid = false; break } }
                else if b == 39 && i > 0 && i < n - 1 { lowerW.append(b) }
                else { valid = false; break }
            }
            if !valid { continue }
            if let idx = mapIdx[lowerW] {
                if allLower { lexEntries[idx].bareTok = Int32(t) }
                else if isCap { lexEntries[idx].bareCapTok = Int32(t) }
            }
        }
        for common in ["i","a","to","in","of","is","it","on","we","be","at","he","my","me","so","no","do","up","or","if","as","by","an","us"] {
            let lw = Array(common.utf8)
            if let idx = mapIdx[lw], lexEntries[idx].spaceTok >= 0 {
                cleanWordVocab[[32] + lw] = lexEntries[idx].spaceTok
            }
        }
        let contractions = [
            "i'm","i've","i'll","i'd","you're","you've","you'll","you'd","he's","he'll","he'd",
            "she's","she'll","she'd","it's","it'll","we're","we've","we'll","we'd","they're","they've","they'll","they'd",
            "that's","there's","here's","what's","who's","where's","when's","why's","how's","let's",
            "don't","doesn't","didn't","can't","couldn't","won't","wouldn't","shouldn't","isn't","aren't",
            "wasn't","weren't","haven't","hasn't","hadn't","ain't","mustn't","mightn't","y'all"
        ]
        for c in contractions {
            let lw = Array(c.utf8)
            let idx = getOrCreate(lw)
            if lexEntries[idx].spaceTok < 0 {
                var disp = lw
                if disp.count >= 2 && disp[0] == 105 && disp[1] == 39 { disp[0] = 73 }
                lexEntries[idx].multiSpaceToks = tokenize([32] + disp)
                lexEntries[idx].multiBareToks = tokenize(disp)
                lexEntries[idx].unigramLP = max(lexEntries[idx].unigramLP, -6.5)
            }
        }

        vocabToLex = [Int32](repeating: -1, count: vocabCount)
        vocabHasSpace = [Bool](repeating: false, count: vocabCount)
        for (i, e) in lexEntries.enumerated() {
            let l = Int(e.bytesLen)
            if l > 0 && l < lexByLen.count { lexByLen[l].append(Int32(i)) }
            let i32 = Int32(i)
            if e.spaceTok >= 0 { vocabToLex[Int(e.spaceTok)] = i32; vocabHasSpace[Int(e.spaceTok)] = true }
            if e.spaceCapTok >= 0 { vocabToLex[Int(e.spaceCapTok)] = i32; vocabHasSpace[Int(e.spaceCapTok)] = true }
            if e.bareTok >= 0 { vocabToLex[Int(e.bareTok)] = i32 }
            if e.bareCapTok >= 0 { vocabToLex[Int(e.bareCapTok)] = i32 }
        }
        for l in lexByLen.indices {
            lexByLen[l].sort { lexEntries[Int($0)].unigramLP > lexEntries[Int($1)].unigramLP }
        }
        for (k, v) in mapIdx { lexByWord[k] = Int32(v) }
    }

    private func extractContextWords(_ context: String) {
        contextWords.removeAll(keepingCapacity: true)
        var seen = Set<[UInt8]>()
        for raw in context.split(whereSeparator: \.isWhitespace) {
            let trimmed = raw.trimmingCharacters(in: CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "'")))
            let bytes = Array(trimmed.utf8)
            guard bytes.count >= 2 && bytes.count <= 24 && bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) else { continue }
            guard bytes.contains(where: Fixer.isAlpha) else { continue }
            let low = bytes.map(Fixer.lower)
            if lexByWord[low] != nil { continue }
            if !seen.insert(low).inserted { continue }
            contextWords.append(ExtraWord(
                bytes: bytes, lowerBytes: low,
                spaceToks: tokenize([32] + bytes), bareToks: tokenize(bytes)
            ))
        }
    }

    // MARK: GPU batch helpers

    private func decodeSingleBatch(_ items: [(token: llama_token, line: Line)], lastOnly: Bool = false) throws {
        guard items.count <= maxBatch else { throw Failed() }
        for (i, item) in items.enumerated() {
            batch.token[i] = item.token
            batch.pos[i] = lastOnly ? Int32(i) : item.line.length - 1
            batch.n_seq_id[i] = 1
            batch.seq_id[i]![0] = item.line.id
            batch.logits[i] = (!lastOnly || i == items.count - 1) ? 1 : 0
        }
        batch.n_tokens = Int32(items.count)
        guard llama_decode(ctx, batch) == 0 else { throw Failed() }
        let firstPtr = llama_get_logits_ith(ctx, lastOnly ? Int32(items.count - 1) : 0)
        decodes += 1; decoded += items.count
        guard firstPtr != nil else { throw Failed() }
        for (i, item) in items.enumerated() where batch.logits[i] == 1 {
            captureLogits(llama_get_logits_ith(ctx, Int32(i))!, into: item.line)
        }
    }

    /// Selective Fused Score-and-Warm: scores multi-token candidates AND warms top-2 multi + top-2 1-token candidates
    /// in ONE single GPU pass, avoiding extra LM-head FLOPs on dead candidates.
    private func scoreAndWarmTreeBatch(
        multiReqs: [(parent: Line, tokens: [Int32], baseScore: Float, keepExact: Bool)],
        warm1Reqs: [(parent: Line, token: Int32, hypScore: Float, keepExact: Bool)],
        initialBest: Float
    ) throws -> (multiLPs: [Float], multiLines: [Line?], warm1Lines: [Line?]) {
        var multiLPs = [Float](repeating: -.infinity, count: multiReqs.count)
        var multiLines = [Line?](repeating: nil, count: multiReqs.count)
        var warm1Lines = [Line?](repeating: nil, count: warm1Reqs.count)
        var bestScore = initialBest

        struct Item {
            var isMulti: Bool
            var idx: Int
            var parent: Line
            var tokens: [Int32]
            var decodeLen: Int
            var baseScore: Float
            var keepExact: Bool
        }
        var items: [Item] = []
        items.reserveCapacity(multiReqs.count + warm1Reqs.count)
        var multiAdded = 0
        for (i, req) in multiReqs.enumerated() {
            if req.tokens.isEmpty { multiLPs[i] = -30.0 }
            else if req.tokens.count == 1 { multiLPs[i] = req.parent.exactLogP(req.tokens[0]) }
            else {
                let dLen = (multiAdded < 2) ? req.tokens.count : (req.tokens.count - 1)
                items.append(Item(isMulti: true, idx: i, parent: req.parent, tokens: req.tokens, decodeLen: dLen, baseScore: req.baseScore, keepExact: req.keepExact))
                multiAdded += 1
            }
        }
        for (i, w) in warm1Reqs.enumerated() {
            items.append(Item(isMulti: false, idx: i, parent: w.parent, tokens: [w.token], decodeLen: 1, baseScore: w.hypScore, keepExact: w.keepExact))
        }
        if items.isEmpty { return (multiLPs, multiLines, warm1Lines) }

        var pos = 0
        while pos < items.count {
            let maxSeqAvail = max(1, store.free.count)
            var chunk: [(item: Item, line: Line, batchOffset: Int, len: Int)] = []
            var totalToks = 0
            while pos < items.count && chunk.count < maxSeqAvail {
                let it = items[pos]
                let len = it.decodeLen
                if totalToks > 0 && totalToks + len > min(maxOutputs, maxBatch) { break }
                if Int(it.parent.length) + len >= Int(Self.defaultContext) - 4 { pos += 1; continue }
                guard let line = try? Line(self, after: it.parent, length: it.parent.length + Int32(len)) else { break }
                chunk.append((it, line, totalToks, len))
                for k in 0..<len {
                    let bi = totalToks + k
                    batch.token[bi] = it.tokens[k]
                    batch.pos[bi] = it.parent.length + Int32(k)
                    batch.n_seq_id[bi] = 1
                    batch.seq_id[bi]![0] = line.id
                    batch.logits[bi] = 1
                }
                totalToks += len
                pos += 1
            }
            guard totalToks > 0 else { break }
            batch.n_tokens = Int32(totalToks)
            guard llama_decode(ctx, batch) == 0, llama_get_logits_ith(ctx, 0) != nil else { throw Failed() }
            decodes += 1; decoded += totalToks

            var chunkScores = [Float](repeating: -.infinity, count: chunk.count)
            for (ci, c) in chunk.enumerated() {
                if c.item.isMulti {
                    var lp = c.item.parent.exactLogP(c.item.tokens[0])
                    let scoreSteps = c.item.tokens.count - 1
                    for k in 0..<scoreSteps {
                        let row = llama_get_logits_ith(ctx, Int32(c.batchOffset + k))!
                        let lz = computeLogZ(row)
                        lp += row[Int(c.item.tokens[k + 1])] - lz
                    }
                    multiLPs[c.item.idx] = lp
                    let sc = c.item.baseScore + lp
                    chunkScores[ci] = sc
                    if sc > bestScore { bestScore = sc }
                } else {
                    chunkScores[ci] = c.item.baseScore
                    if c.item.baseScore > bestScore { bestScore = c.item.baseScore }
                }
            }

            var keepIdxs = chunk.indices.filter { ci in
                let c = chunk[ci]
                let fullDecoded = !c.item.isMulti || c.len == c.item.tokens.count
                return fullDecoded && (chunkScores[ci] >= bestScore - 4.5 || c.item.keepExact)
            }
            keepIdxs.sort { chunkScores[$0] > chunkScores[$1] }
            for ci in keepIdxs.prefix(4) {
                let c = chunk[ci]
                captureLogits(llama_get_logits_ith(ctx, Int32(c.batchOffset + c.len - 1))!, into: c.line)
                if c.item.isMulti { multiLines[c.item.idx] = c.line }
                else { warm1Lines[c.item.idx] = c.line }
            }
        }
        return (multiLPs, multiLines, warm1Lines)
    }

    private func decodeChainWithVerify(
        after parent: Line, tokens: [llama_token],
        verifyStep: (_ stepIdx: Int, _ row: UnsafePointer<Float>, _ logZ: Float) -> Bool
    ) throws -> (finalLine: Line, failedAt: Int) {
        let k = tokens.count
        guard Int(parent.length) + k < Int(Self.defaultContext) - 4 else { throw Failed() }
        let line = try Line(self, after: parent, length: parent.length + Int32(k))
        for i in 0..<k {
            batch.token[i] = tokens[i]
            batch.pos[i] = parent.length + Int32(i)
            batch.n_seq_id[i] = 1
            batch.seq_id[i]![0] = line.id
            batch.logits[i] = 1
        }
        batch.n_tokens = Int32(k)
        guard llama_decode(ctx, batch) == 0, llama_get_logits_ith(ctx, 0) != nil else { throw Failed() }
        decodes += 1; decoded += k

        var failedAt = -1
        for i in 0..<(k - 1) {
            let row = llama_get_logits_ith(ctx, Int32(i))!
            let lz = computeLogZ(row)
            if !verifyStep(i + 1, row, lz) {
                failedAt = i + 1
                break
            }
        }
        if failedAt < 0 {
            captureLogits(llama_get_logits_ith(ctx, Int32(k - 1))!, into: line)
        }
        return (line, failedAt)
    }

    private var lastPrefix: (tokens: [Int32], line: Line)?

    private func start(_ context: String) throws -> Line {
        extractContextWords(context)
        var tokens = [llama_token](repeating: 0, count: context.utf8.count + 8)
        let n = llama_tokenize(vocab, context, Int32(context.utf8.count), &tokens, Int32(tokens.count), true, false)
        tokens = Array(tokens.prefix(Int(max(n, 0))))
        guard !tokens.isEmpty else { throw Failed() }
        let cap = min(maxBatch, 384)
        if tokens.count > cap { tokens.removeSubrange(1...(tokens.count - cap)) }
        starts += 1

        if let prev = lastPrefix {
            var common = zip(prev.tokens, tokens).prefix { $0 == $1 }.count
            if common == tokens.count && common == prev.tokens.count {
                let line = try Line(self, after: prev.line, length: prev.line.length)
                line.logZ = prev.line.logZ
                line.hotToks = prev.line.hotToks
                var f16 = f16Pool.borrow()
                f16.withUnsafeMutableBufferPointer { dst in
                    prev.line.logits16.withUnsafeBufferPointer { src in
                        dst.baseAddress!.update(from: src.baseAddress!, count: vocabCount)
                    }
                }
                line.logits16 = f16
                return line
            }
            if common >= 4 {
                if common == tokens.count { common = max(0, tokens.count - 1) }
                let line = try Line(self, after: prev.line, prefixLen: Int32(common), newLength: Int32(tokens.count))
                lastPrefix = nil
                let toRun = tokens.count - common
                for i in 0..<toRun {
                    batch.token[i] = tokens[common + i]
                    batch.pos[i] = Int32(common + i)
                    batch.n_seq_id[i] = 1
                    batch.seq_id[i]![0] = line.id
                    batch.logits[i] = (i == toRun - 1) ? 1 : 0
                }
                batch.n_tokens = Int32(toRun)
                guard llama_decode(ctx, batch) == 0, let row = llama_get_logits_ith(ctx, Int32(toRun - 1)) else { throw Failed() }
                decodes += 1; decoded += toRun
                captureLogits(row, into: line)
                lastPrefix = (tokens, line)
                return line
            }
            lastPrefix = nil
        }

        let line = try Line(self, after: nil, length: Int32(tokens.count))
        try decodeSingleBatch(tokens.map { ($0, line) }, lastOnly: true)
        lastPrefix = (tokens, line)
        return line
    }

    // MARK: CPU Candidate Generator

    private struct SingleCand {
        var textBytes: [UInt8]
        var cost: Float
        var unigramLP: Float
        var spaceTok: Int32
        var spaceCapTok: Int32
        var bareTok: Int32
        var bareCapTok: Int32
        var multiSpaceToks: [Int32]
        var multiBareToks: [Int32]
    }

    private func generateSingleWord(_ raw: [UInt8], maxOut: Int = 24, maxCostCap: Float = 9.5, includeExact: Bool = true) -> [SingleCand] {
        let L = raw.count
        guard L > 0 else { return [] }
        let lowRaw = raw.map(Fixer.lower)

        var c0Min = [Float](repeating: price.miss, count: 128)
        var c1Min = [Float](repeating: price.miss, count: 128)
        c0Min[39] = price.apostrophe; c1Min[39] = price.apostrophe
        let jumpLB: [Float] = [0, price.late, 2 * price.late + price.place, 99]
        let nearF = Fixer.nearFlat
        for uIdx in 0..<min(L, 4) {
            let lc = Int(lowRaw[uIdx])
            if uIdx < 3 {
                let jc = jumpLB[uIdx]
                if jc < c0Min[lc] { c0Min[lc] = jc }
                if Fixer.isLetter(UInt8(lc)) { c1Min[lc] = min(c1Min[lc], price.repeated) }
                let nc = jc + price.near
                if nc < price.miss {
                    let base = lc * 128
                    for ch in 97...122 { if nearF[base + ch] != 0 && nc < c0Min[ch] { c0Min[ch] = nc } }
                }
            }
            let jc1 = uIdx == 0 ? 0 : jumpLB[min(3, uIdx - 1)]
            if jc1 < c1Min[lc] { c1Min[lc] = jc1 }
            let nc1 = jc1 + price.near
            if nc1 < price.miss {
                let base = lc * 128
                for ch in 97...122 { if nearF[base + ch] != 0 && nc1 < c1Min[ch] { c1Min[ch] = nc1 } }
            }
        }
        var exactMask: UInt32 = 0, nearMask: UInt32 = 0
        for b in lowRaw {
            if b >= 97 && b <= 122 { exactMask |= (1 << UInt32(b - 97)) }
            nearMask |= Fixer.charNearAlphaMask[Int(b)]
        }

        var out: [SingleCand] = []
        out.reserveCapacity(maxOut + 8)
        var exactInLex = false
        var bestPriorScore: Float = -.infinity

        if let eIdx = lexByWord[lowRaw] {
            exactInLex = true
            let e = lexEntries[Int(eIdx)]
            let s = Int(e.bytesStart), end = s + Int(e.bytesLen)
            bestPriorScore = e.unigramLP
            out.append(SingleCand(
                textBytes: Array(lexBytes[s..<end]), cost: 0, unigramLP: e.unigramLP,
                spaceTok: e.spaceTok, spaceCapTok: e.spaceCapTok, bareTok: e.bareTok, bareCapTok: e.bareCapTok,
                multiSpaceToks: e.multiSpaceToks, multiBareToks: e.multiBareToks
            ))
        }

        let minL = max(1, L - 2), maxL = min(lexByLen.count - 1, L + 3)
        let priorMargin: Float = maxOut <= 6 ? 10.5 : 14.0
        let missP = price.miss, nearP = price.near, extraP = price.extra

        if minL <= maxL {
            lexBytes.withUnsafeBufferPointer { lbBuf in
                c0Min.withUnsafeBufferPointer { c0P in
                    c1Min.withUnsafeBufferPointer { c1P in
                        for len in minL...maxL {
                            let list = lexByLen[len]
                            let lenDiffCost: Float = len < L ? Float(L - len) * extraP : (len > L ? Float(len - L) * price.repeated : 0)
                            if lenDiffCost > maxCostCap { continue }
                            let floorPrior = bestPriorScore - priorMargin

                            for idx32 in list {
                                let e = lexEntries[Int(idx32)]
                                if e.unigramLP < floorPrior { break }
                                let maxBudget = min(maxCostCap, e.unigramLP - floorPrior)
                                if maxBudget < lenDiffCost { continue }

                                let c0 = Int(e.c0)
                                let lb0 = c0P[c0]
                                if lb0 > maxBudget { continue }
                                let c1 = Int(e.c1)
                                if c1 != 0 {
                                    let lb1 = (c1 == c0 && Fixer.isLetter(UInt8(c1))) ? min(c1P[c1], price.repeated) : c1P[c1]
                                    if lb0 + lb1 > maxBudget { continue }
                                }
                                if len >= 4 {
                                    let missC = (e.alphaMask & ~nearMask).nonzeroBitCount
                                    let nearC = ((e.alphaMask & nearMask) & ~exactMask).nonzeroBitCount
                                    if Float(missC) * missP + Float(nearC) * nearP > maxBudget { continue }
                                }
                                let ps = Int(e.bytesStart), pe = ps + len
                                let cost = aligner.cost(candBytes: lbBuf, ps: ps, pe: pe, slice: lowRaw, budget: maxBudget)
                                if cost <= maxBudget {
                                    if cost == 0 && exactInLex { continue }
                                    let pScore = e.unigramLP - cost
                                    if pScore > bestPriorScore { bestPriorScore = pScore }
                                    out.append(SingleCand(
                                        textBytes: Array(lexBytes[ps..<pe]), cost: cost, unigramLP: e.unigramLP,
                                        spaceTok: e.spaceTok, spaceCapTok: e.spaceCapTok, bareTok: e.bareTok, bareCapTok: e.bareCapTok,
                                        multiSpaceToks: e.multiSpaceToks, multiBareToks: e.multiBareToks
                                    ))
                                }
                            }
                        }
                    }
                }
            }
        }

        for cw in contextWords {
            let len = cw.lowerBytes.count
            if abs(len - L) > 3 { continue }
            let cost = cw.lowerBytes.withUnsafeBufferPointer { buf in
                aligner.cost(candBytes: buf, ps: 0, pe: len, slice: lowRaw, budget: maxCostCap)
            }
            if cost <= maxCostCap {
                out.append(SingleCand(
                    textBytes: cw.bytes, cost: cost, unigramLP: -5.0,
                    spaceTok: cw.spaceToks.count == 1 ? cw.spaceToks[0] : -1, spaceCapTok: -1,
                    bareTok: cw.bareToks.count == 1 ? cw.bareToks[0] : -1, bareCapTok: -1,
                    multiSpaceToks: cw.spaceToks, multiBareToks: cw.bareToks
                ))
            }
        }

        if L >= 3 && lowRaw[L - 2] == 39 && lowRaw[L - 1] == 115 {
            let stemCands = generateSingleWord(Array(raw[..<(L - 2)]), maxOut: 6, maxCostCap: maxCostCap, includeExact: false)
            for sc in stemCands where sc.textBytes.count >= 2 && !sc.textBytes.contains(39) {
                let full = sc.textBytes + [39, 115]
                let st = tokenize([32] + full), bt = tokenize(full)
                out.append(SingleCand(
                    textBytes: full, cost: sc.cost, unigramLP: sc.unigramLP - 2.0,
                    spaceTok: st.count == 1 ? st[0] : -1, spaceCapTok: -1,
                    bareTok: bt.count == 1 ? bt[0] : -1, bareCapTok: -1,
                    multiSpaceToks: st, multiBareToks: bt
                ))
            }
        }

        out.sort { ($0.unigramLP - $0.cost) > ($1.unigramLP - $1.cost) }
        var seen = Set<[UInt8]>()
        var kept: [SingleCand] = []
        kept.reserveCapacity(maxOut + 1)
        for c in out {
            let k = c.textBytes.map(Fixer.lower)
            if seen.insert(k).inserted {
                kept.append(c)
                if kept.count >= maxOut { break }
            }
        }
        if includeExact && !seen.contains(lowRaw) {
            let st = tokenize([32] + raw), bt = tokenize(raw)
            kept.append(SingleCand(
                textBytes: raw, cost: 0, unigramLP: -15.0,
                spaceTok: st.count == 1 ? st[0] : -1, spaceCapTok: -1,
                bareTok: bt.count == 1 ? bt[0] : -1, bareCapTok: -1,
                multiSpaceToks: st, multiBareToks: bt
            ))
        }
        return kept
    }

    private struct PhraseCand {
        var words: [[UInt8]]
        var trailPunct: [UInt8]
        var cost: Float
        var priorScore: Float
        var tailPrior: Float
        var isExact: Bool
        var tokens: [Int32]
        var displayBytes: [UInt8]
        var altCapTok: Int32 = -1
    }

    private func buildPhraseCand(words: [[UInt8]], trailPunct: [UInt8], cost: Float, prior: Float, tailPrior: Float = 0, isExact: Bool,
                                 needLeadSpace: Bool, firstCapHint: Bool, singleLex: SingleCand? = nil) -> PhraseCand {
        var display: [UInt8] = []
        for (i, w) in words.enumerated() {
            if i > 0 || needLeadSpace { display.append(32) }
            display += w
        }
        display += trailPunct

        if words.count == 1 && trailPunct.isEmpty, let sc = singleLex {
            let primary: Int32 = needLeadSpace ? sc.spaceTok : sc.bareTok
            let cap: Int32 = needLeadSpace ? sc.spaceCapTok : sc.bareCapTok
            if primary >= 0 {
                if firstCapHint && cap >= 0 {
                    var capDisp = display
                    let ci = needLeadSpace ? 1 : 0
                    if ci < capDisp.count && capDisp[ci] >= 97 && capDisp[ci] <= 122 { capDisp[ci] -= 32 }
                    return PhraseCand(words: words, trailPunct: [], cost: cost, priorScore: prior, tailPrior: 0, isExact: isExact,
                                      tokens: [cap], displayBytes: capDisp, altCapTok: primary)
                }
                return PhraseCand(words: words, trailPunct: [], cost: cost, priorScore: prior, tailPrior: 0, isExact: isExact,
                                  tokens: [primary], displayBytes: display, altCapTok: cap)
            }
            let multi = needLeadSpace ? sc.multiSpaceToks : sc.multiBareToks
            if !multi.isEmpty && !firstCapHint {
                return PhraseCand(words: words, trailPunct: [], cost: cost, priorScore: prior, tailPrior: 0, isExact: isExact,
                                  tokens: multi, displayBytes: display)
            }
        }
        if firstCapHint {
            let ci = needLeadSpace ? 1 : 0
            if ci < display.count && display[ci] >= 97 && display[ci] <= 122 { display[ci] -= 32 }
        }
        let toks = tokenize(display)
        return PhraseCand(words: words, trailPunct: trailPunct, cost: cost, priorScore: prior, tailPrior: tailPrior, isExact: isExact,
                          tokens: toks, displayBytes: display)
    }

    private func candidatesForWord(_ rawSlice: [UInt8], needLeadSpace: Bool) -> [PhraseCand] {
        var i = 0
        while i < rawSlice.count && rawSlice[i] == 32 { i += 1 }
        var j = rawSlice.count
        while j > i && Fixer.isTrailPunct(rawSlice[j - 1]) { j -= 1 }
        let core = Array(rawSlice[i..<j])
        let punct = Array(rawSlice[j..<rawSlice.count])
        guard !core.isEmpty else {
            let toks = tokenize(rawSlice)
            return [PhraseCand(words: [], trailPunct: rawSlice, cost: 0, priorScore: 0, tailPrior: 0, isExact: true, tokens: toks, displayBytes: rawSlice)]
        }

        let firstCap = core[0] >= 65 && core[0] <= 90
        var out: [PhraseCand] = []
        var seen = Set<[UInt8]>()

        func add(_ c: PhraseCand) {
            let key = c.displayBytes.map(Fixer.lower) + c.trailPunct  // "im" and "I'm" are two readings, each scored.
            if seen.insert(key).inserted { out.append(c) }
        }

        let singles = generateSingleWord(core, maxOut: Fixer.maxSingleCands, maxCostCap: 11.0, includeExact: true)
        for sc in singles {
            let isEx = (sc.cost == 0 && sc.textBytes.map(Fixer.lower) == core.map(Fixer.lower))
            add(buildPhraseCand(words: [sc.textBytes], trailPunct: punct, cost: sc.cost,
                                prior: sc.unigramLP - sc.cost, isExact: isEx,
                                needLeadSpace: needLeadSpace, firstCapHint: firstCap, singleLex: sc))
            if !needLeadSpace && !firstCap && (!punct.isEmpty || sc.bareTok < 0), let firstB = sc.textBytes.first, firstB >= 97 && firstB <= 122 {
                var capW = sc.textBytes; capW[0] -= 32
                add(buildPhraseCand(words: [capW], trailPunct: punct, cost: sc.cost + price.shift,
                                    prior: sc.unigramLP - sc.cost - price.shift, isExact: false,
                                    needLeadSpace: false, firstCapHint: true))
            }
        }

        // Interior punctuation (transposed trailing punct or missing space after punct)
        if let pIdx = core.indices.first(where: { $0 > 0 && $0 < core.count - 1 && Fixer.isTrailPunct(core[$0]) }) {
            let pChar = core[pIdx]
            var withoutP = core
            withoutP.remove(at: pIdx)
            let transpCost = min(price.late + Float(core.count - 1 - pIdx) * price.place, price.extra)
            for sc in generateSingleWord(withoutP, maxOut: 6, maxCostCap: max(4.0, 11.0 - transpCost), includeExact: false) {
                add(buildPhraseCand(words: [sc.textBytes], trailPunct: [pChar] + punct, cost: sc.cost + transpCost,
                                    prior: sc.unigramLP - sc.cost - transpCost, isExact: false,
                                    needLeadSpace: needLeadSpace, firstCapHint: firstCap))
            }
            let leftPart = Array(core[..<pIdx]), rightPart = Array(core[(pIdx + 1)...])
            let lCands = generateSingleWord(leftPart, maxOut: 4, maxCostCap: 7.5, includeExact: true)
            let rCands = generateSingleWord(rightPart, maxOut: 4, maxCostCap: 7.5, includeExact: true)
            var pSplits: [PhraseCand] = []
            for a in lCands.prefix(3) {
                for b in rCands.prefix(3) {
                    let totC = a.cost + b.cost + price.miss
                    if totC <= 13.5 {
                        var aw = a.textBytes; aw.append(pChar)
                        pSplits.append(buildPhraseCand(words: [aw, b.textBytes], trailPunct: punct,
                                                       cost: totC, prior: a.unigramLP + b.unigramLP - totC,
                                                       tailPrior: max(b.unigramLP, -8.0) * 0.5, isExact: false,
                                                       needLeadSpace: needLeadSpace, firstCapHint: firstCap))
                    }
                }
            }
            pSplits.sort { $0.priorScore > $1.priorScore }
            for sp in pSplits.prefix(5) { add(sp) }
        }

        // 2-word and 3-word missing-space splits (including thumb-space c/v/b/n/m)
        if core.count >= 4 && core.count <= 20 {
            var subCache: [[UInt8]: [SingleCand]] = [:]
            func cachedSub(_ s: [UInt8], cap: Float) -> [SingleCand] {
                if let hit = subCache[s] { return hit }
                let r = generateSingleWord(s, maxOut: 4, maxCostCap: cap, includeExact: false)
                subCache[s] = r
                return r
            }
            var splits: [PhraseCand] = []
            for s in 1..<core.count {
                let lSlice = Array(core[..<s]), rSlice = Array(core[s...])
                let lc = cachedSub(lSlice, cap: 7.5)
                if !lc.isEmpty {
                    let rc = cachedSub(rSlice, cap: 7.5)
                    for a in lc.prefix(3) {
                        for b in rc.prefix(3) {
                            let totC = a.cost + b.cost + price.miss
                            if totC <= 14.0 {
                                splits.append(buildPhraseCand(words: [a.textBytes, b.textBytes], trailPunct: punct,
                                                              cost: totC, prior: a.unigramLP + b.unigramLP - totC,
                                                              tailPrior: max(b.unigramLP, -8.0) * 0.5, isExact: false,
                                                              needLeadSpace: needLeadSpace, firstCapHint: firstCap))
                            }
                        }
                    }
                }
                if s + 1 < core.count && Fixer.nearFlat[32 * 128 + Int(Fixer.lower(core[s]))] != 0 {
                    let rSkip = Array(core[(s + 1)...])
                    if !lc.isEmpty {
                        let rc2 = cachedSub(rSkip, cap: 7.5)
                        for a in lc.prefix(3) {
                            for b in rc2.prefix(3) {
                                let totC = a.cost + b.cost + price.near
                                if totC <= 14.0 {
                                    splits.append(buildPhraseCand(words: [a.textBytes, b.textBytes], trailPunct: punct,
                                                                  cost: totC, prior: a.unigramLP + b.unigramLP - totC,
                                                                  tailPrior: max(b.unigramLP, -8.0) * 0.5, isExact: false,
                                                                  needLeadSpace: needLeadSpace, firstCapHint: firstCap))
                                }
                            }
                        }
                    }
                }
            }
            splits.sort { $0.priorScore > $1.priorScore }
            for sp in splits.prefix(8) { add(sp) }

            let bestCostSoFar = out.filter { !$0.isExact }.map(\.cost).min() ?? 99
            if core.count >= 6 && bestCostSoFar >= 7.5 {
                let shortPrefix: [[UInt8]] = ["i","a","to","in","of","is","it","we","so","my","on","do","the","and","you","for"].map { Array($0.utf8) }
                var triSplits: [PhraseCand] = []
                for pw in shortPrefix {
                    let plen = pw.count
                    guard plen + 3 <= core.count else { continue }
                    let pCost = pw.withUnsafeBufferPointer { buf in
                        aligner.cost(candBytes: buf, ps: 0, pe: plen, slice: Array(core[..<plen]).map(Fixer.lower), budget: 4.5)
                    }
                    guard pCost <= 4.5 else { continue }
                    let remStart = (plen < core.count - 2 && Fixer.nearFlat[32 * 128 + Int(Fixer.lower(core[plen]))] != 0) ? plen + 1 : plen
                    let spCost: Float = (remStart > plen) ? price.near : price.miss
                    let rem = Array(core[remStart...])
                    for s2 in 1..<rem.count {
                        let c2 = cachedSub(Array(rem[..<s2]), cap: 6.5)
                        if c2.isEmpty { continue }
                        let c3 = cachedSub(Array(rem[s2...]), cap: 6.5)
                        if c3.isEmpty { continue }
                        for a in c2.prefix(2) {
                            for b in c3.prefix(2) {
                                let totC = pCost + spCost + a.cost + b.cost + price.miss
                                if totC <= 18.0 {
                                    triSplits.append(buildPhraseCand(words: [pw, a.textBytes, b.textBytes], trailPunct: punct,
                                                                     cost: totC, prior: -4.0 + a.unigramLP + b.unigramLP - totC,
                                                                     tailPrior: max(a.unigramLP + b.unigramLP, -12.0) * 0.4, isExact: false,
                                                                     needLeadSpace: needLeadSpace, firstCapHint: firstCap))
                                }
                            }
                        }
                    }
                }
                triSplits.sort { $0.priorScore > $1.priorScore }
                for ts in triSplits.prefix(4) { add(ts) }
            }
        }
        return out
    }

    private func candidatesForCrossSpace(prevRaw: [UInt8], currRaw: [UInt8], needLeadSpace: Bool) -> [PhraseCand] {
        var pi = 0; while pi < prevRaw.count && prevRaw[pi] == 32 { pi += 1 }
        var ci = 0; while ci < currRaw.count && currRaw[ci] == 32 { ci += 1 }
        var cj = currRaw.count; while cj > ci && Fixer.isTrailPunct(currRaw[cj - 1]) { cj -= 1 }
        let w1 = Array(prevRaw[pi..<prevRaw.count])
        let w2 = Array(currRaw[ci..<cj])
        let punct = Array(currRaw[cj..<currRaw.count])
        guard !w1.isEmpty && !w2.isEmpty && (w1.count + w2.count) <= 20 else { return [] }

        let firstCap = w1[0] >= 65 && w1[0] <= 90
        let combined = w1 + w2
        let origSplit = w1.count
        var out: [PhraseCand] = []
        var seen = Set<[UInt8]>()

        func add(_ c: PhraseCand) {
            let key = c.displayBytes.map(Fixer.lower) + c.trailPunct
            if seen.insert(key).inserted { out.append(c) }
        }

        let withSpace = w1 + [32] + w2
        for m in generateSingleWord(withSpace, maxOut: 6, maxCostCap: 10.5, includeExact: false) {
            add(buildPhraseCand(words: [m.textBytes], trailPunct: punct, cost: m.cost,
                                prior: m.unigramLP - m.cost, isExact: false,
                                needLeadSpace: needLeadSpace, firstCapHint: firstCap, singleLex: m))
        }
        if w1.count <= 2 && w2.count >= 2 && !w1.contains(where: Fixer.isShiftedSymbol) {
            let dropC = Float(w1.count + 1) * price.extra
            if dropC <= 12.0 {
                for m in generateSingleWord(w2, maxOut: 3, maxCostCap: max(0.5, 12.0 - dropC), includeExact: true) {
                    add(buildPhraseCand(words: [m.textBytes], trailPunct: punct, cost: m.cost + dropC,
                                        prior: m.unigramLP - m.cost - dropC, isExact: false,
                                        needLeadSpace: needLeadSpace, firstCapHint: firstCap, singleLex: m))
                }
            }
        }
        if w2.count <= 2 && w1.count >= 2 && !w2.contains(where: Fixer.isShiftedSymbol) {
            let dropC = Float(w2.count + 1) * price.extra
            if dropC <= 12.0 {
                for m in generateSingleWord(w1, maxOut: 3, maxCostCap: max(0.5, 12.0 - dropC), includeExact: true) {
                    add(buildPhraseCand(words: [m.textBytes], trailPunct: punct, cost: m.cost + dropC,
                                        prior: m.unigramLP - m.cost - dropC, isExact: false,
                                        needLeadSpace: needLeadSpace, firstCapHint: firstCap, singleLex: m))
                }
            }
        }

        var shifted: [PhraseCand] = []
        for delta in [-2, -1, 1, 2, -3, 3] {
            let s = origSplit + delta
            guard s >= 1 && s < combined.count else { continue }
            let d = abs(delta)
            let spaceCost = min(price.late + Float(d - 1) * price.place, price.extra)
            let lc = generateSingleWord(Array(combined[..<s]), maxOut: 4, maxCostCap: 7.5, includeExact: false)
            if lc.isEmpty { continue }
            let rc = generateSingleWord(Array(combined[s...]), maxOut: 4, maxCostCap: 7.5, includeExact: false)
            if rc.isEmpty { continue }
            for a in lc.prefix(3) {
                for b in rc.prefix(3) {
                    let totC = a.cost + b.cost + spaceCost
                    if totC <= 14.5 {
                        shifted.append(buildPhraseCand(words: [a.textBytes, b.textBytes], trailPunct: punct,
                                                       cost: totC, prior: a.unigramLP + b.unigramLP - totC,
                                                       tailPrior: max(b.unigramLP, -8.0) * 0.5, isExact: false,
                                                       needLeadSpace: needLeadSpace, firstCapHint: firstCap))
                    }
                }
            }
        }
        shifted.sort { $0.priorScore > $1.priorScore }
        for sh in shifted.prefix(8) { add(sh) }
        return out
    }

    // MARK: Reading API (matches Engine.swift, EngineTests, bench/garble)

    private var root: (context: String, line: Line?)?
    private var session: Session?

    /// Cooperative step: advances at most one batch/word toward `keys` after `context`, returning the current top reading once
    /// caught up or `nil` while more work remains (so `Engine` can yield to next-word suggestions between steps).
    func advance(_ keys: [UInt8], after context: String) throws -> String? {
        do {
            if let was = root, was.context != context, session?.advanceSettled(old: was.context, new: context) == true {
                root = (context, nil)
            }
            guard let root, root.context == context else {
                (session, root) = (nil, nil)
                root = (context, try start(context))
                return nil
            }
            if session?.syncKeys(keys) != true {
                guard let line = root.line else {
                    session = nil
                    self.root = (context, try start(context))
                    return nil
                }
                session = Session(self, line)
                _ = session!.syncKeys(keys)
            }
            guard let st = session else { return nil }
            let done = try st.stepOnce()
            return done ? st.text : nil
        } catch {
            (session, root) = (nil, nil)
            throw error
        }
    }

    /// Every step at once, for the bench and tests.
    func read(_ keys: [UInt8], after context: String) -> String? {
        (decodes, decoded) = (0, 0)
        while true {
            do { if let text = try advance(keys, after: context) { return text } } catch { return nil }
        }
    }

    func settled(whole: Bool = false) -> (text: String, keys: Int)? { session?.settled(whole: whole) }
    func likely() -> (text: String, keys: Int)? { session?.likely() }
    func ending(whole: Bool) -> (text: String, keys: Int)? { session?.ending(whole: whole) }

    // MARK: Session (Word-Level Beam + Speculative Clean Queue)

    private final class Hyp {
        let text: [UInt8]
        var score: Float
        let price: Float
        let wordCost: Float
        let wordLP: Float
        let keyEnd: Int
        let ends: [(textLen: Int, keyEnd: Int, price: Float)]
        var pendingToks: [Int32]
        var parent: Line?
        var line: Line?
        init(text: [UInt8], score: Float, price: Float, wordCost: Float, wordLP: Float, keyEnd: Int,
             ends: [(textLen: Int, keyEnd: Int, price: Float)], pendingToks: [Int32] = [], parent: Line? = nil, line: Line? = nil) {
            (self.text, self.score, self.price, self.wordCost, self.wordLP, self.keyEnd, self.ends, self.pendingToks, self.parent, self.line) =
                (text, score, price, wordCost, wordLP, keyEnd, ends, pendingToks, parent, line)
        }
    }

    private final class Session {
        unowned let fixer: Fixer
        var keys: [UInt8] = []
        var boundaries: [Int] = [0]
        var beams: [Int: [Hyp]] = [:]
        var latestTarget: Int = 0
        var latestHyps: [Hyp] = []

        // Cached evaluation of an unfinished trailing word (used only if caller asks `whole: true` mid-word).
        var tailKeys: [UInt8] = []
        var tailHyps: [Hyp] = []

        struct SpecItem { var start: Int, end: Int, vocabId: Int32, bytes: [UInt8] }
        var specBase: Int = -1
        var specQueue: [SpecItem] = []

        init(_ fixer: Fixer, _ root: Line) {
            self.fixer = fixer
            let h0 = Hyp(text: [], score: 0, price: 0, wordCost: 0, wordLP: 0, keyEnd: 0, ends: [], line: root)
            boundaries = [0]; beams = [0: [h0]]; latestTarget = 0; latestHyps = [h0]
        }

        func syncKeys(_ new: [UInt8]) -> Bool {
            let same = zip(keys, new).prefix { $0 == $1 }.count
            if same < keys.count {
                specQueue.removeAll(); specBase = -1
                tailKeys.removeAll(); tailHyps.removeAll()
                keys.removeLast(keys.count - same)
                boundaries.removeAll { $0 > same }
                for k in Array(beams.keys) where k > same { beams.removeValue(forKey: k) }
                if boundaries.isEmpty { return false }
                latestTarget = boundaries.last!
                latestHyps = beams[latestTarget] ?? []
            }
            if same < new.count {
                tailKeys.removeAll(); tailHyps.removeAll()
                keys += new[same...]
            }
            return true
        }

        func advanceSettled(old: String, new: String) -> Bool {
            let oldBytes = Array(old.utf8), newPlain = Fixer.plain(new.utf8)
            var allHyps: [Hyp] = latestHyps
            for b in boundaries.reversed() { allHyps += beams[b] ?? [] }
            var found: (start: [UInt8], n: Int)? = nil
            for h in allHyps {
                if !h.text.isEmpty && Fixer.plain(oldBytes + h.text) == newPlain { found = (h.text, h.keyEnd); break }
                if let e = h.ends.last(where: { Fixer.plain(oldBytes + h.text[..<$0.textLen]) == newPlain }) {
                    found = (Array(h.text[..<e.textLen]), e.keyEnd); break
                }
            }
            guard let (startText, n) = found, n <= keys.count else { return false }
            if !specQueue.isEmpty && n > specBase {
                do { try flushSpeculative() } catch { return false }
            }
            if !specQueue.isEmpty && n > specBase { return false }
            let startPlain = Fixer.plain(startText)

            func shiftHyp(_ h: Hyp) -> Hyp? {
                guard h.keyEnd >= n else { return nil }
                let cutLen: Int, cutPrice: Float
                if h.keyEnd == n && Fixer.plain(h.text) == startPlain { cutLen = h.text.count; cutPrice = h.price }
                else if let e = h.ends.first(where: { $0.keyEnd == n && Fixer.plain(h.text[..<$0.textLen]) == startPlain }) {
                    cutLen = e.textLen; cutPrice = e.price
                } else { return nil }
                return Hyp(
                    text: Array(h.text[cutLen...]), score: h.score, price: h.price - cutPrice,
                    wordCost: h.wordCost, wordLP: h.wordLP, keyEnd: h.keyEnd - n,
                    ends: h.ends.filter { $0.textLen > cutLen }.map { ($0.textLen - cutLen, $0.keyEnd - n, $0.price - cutPrice) },
                    pendingToks: h.pendingToks, parent: h.parent, line: h.line
                )
            }

            var newBeams: [Int: [Hyp]] = [:], newBounds: [Int] = []
            for b in boundaries where b >= n {
                let kept = (beams[b] ?? []).compactMap(shiftHyp)
                if !kept.isEmpty { newBeams[b - n] = kept; newBounds.append(b - n) }
            }
            if latestTarget >= n && newBeams[latestTarget - n] == nil {
                let kept = latestHyps.compactMap(shiftHyp).filter { $0.line != nil }
                if !kept.isEmpty { newBeams[latestTarget - n] = kept; newBounds.append(latestTarget - n); newBounds.sort() }
            }
            guard !newBounds.isEmpty else { return false }
            keys = Array(keys[n...])
            boundaries = newBounds; beams = newBeams
            latestTarget = max(0, latestTarget - n)
            latestHyps = latestHyps.compactMap(shiftHyp)
            tailKeys.removeAll(); tailHyps.removeAll()
            if !specQueue.isEmpty {
                specBase -= n
                specQueue = specQueue.map { SpecItem(start: $0.start - n, end: $0.end - n, vocabId: $0.vocabId, bytes: $0.bytes) }
            }
            return true
        }

        /// End index of the last completed word in `keys`:
        /// - If `keys` ends in space or trailing punctuation, all words (before trailing spaces) are complete.
        /// - If `keys` ends mid-word (letter/digit/apostrophe), stops at the last space so mid-word typing costs 0 GPU!
        private var completedEnd: Int {
            guard let last = keys.last else { return 0 }
            let endedOnDelim = !Fixer.isLetter(Fixer.lower(last)) && !Fixer.isDigit(last) && last != 39
            if endedOnDelim {
                var end = keys.count
                while end > 0 && keys[end - 1] == 32 { end -= 1 }
                return end
            }
            if let lastSp = keys.lastIndex(of: 32) {
                var end = lastSp
                while end > 0 && keys[end - 1] == 32 { end -= 1 }
                return end
            }
            return 0
        }

        private func splitWords(from start: Int, to target: Int) -> [(start: Int, end: Int)] {
            var out: [(Int, Int)] = []
            var i = start
            while i < target {
                let s = i
                while i < target && keys[i] == 32 { i += 1 }
                let wordStart = i
                while i < target && keys[i] != 32 { i += 1 }
                if i > wordStart { out.append((s, i)) }
            }
            return out
        }

        private func topShareAt(_ pos: Int) -> Float {
            guard let b = beams[pos], let top = b.first else { return 0 }
            if b.count == 1 { return 1.0 }
            return 1.0 / b.reduce(Float(0)) { $0 + exp($1.score - top.score) }
        }

        /// Advances at most ONE completed word / GPU batch and returns `true` when caught up to `completedEnd`.
        func stepOnce() throws -> Bool {
            let target = completedEnd

            // Roll back any boundary that sits inside a word that has since grown.
            while let lastB = boundaries.last, lastB > 0, lastB < target, keys[lastB] != 32 {
                if !specQueue.isEmpty && specQueue.last!.end >= lastB { specQueue.removeAll(); specBase = -1 }
                boundaries.removeLast()
                beams.removeValue(forKey: lastB)
                latestTarget = boundaries.last ?? 0
                latestHyps = beams[latestTarget] ?? []
            }
            if !specQueue.isEmpty, let lastSpec = specQueue.last, lastSpec.end < target, keys[lastSpec.end] != 32 {
                specQueue.removeLast()
                if specQueue.isEmpty { specBase = -1 }
            }

            let processedEnd = specQueue.last?.end ?? (boundaries.last ?? 0)
            if target <= processedEnd {
                if !specQueue.isEmpty {
                    // Flush clean batch once we reach the end of the completed words so `ending` and `likely` are always exact.
                    try flushSpeculative()
                    return true
                }
                if beams[latestTarget] == nil && latestTarget > 0 { try warmLatest() }
                return true
            }

            let newWords = splitWords(from: processedEnd, to: target)
            guard !newWords.isEmpty else {
                if !specQueue.isEmpty { try flushSpeculative() }
                return true
            }

            for (idx, w) in newWords.enumerated() {
                let isLast = (idx == newWords.count - 1)
                let slice = Array(keys[w.start..<w.end])
                let curPos = boundaries.last ?? 0

                let canSpec = !specQueue.isEmpty || (beams[curPos] != nil && topShareAt(curPos) >= 0.96)
                if canSpec, let vocabId = fixer.cleanWordVocab[slice] {
                    if specQueue.isEmpty { specBase = curPos }
                    specQueue.append(SpecItem(start: w.start, end: w.end, vocabId: vocabId, bytes: slice))
                    if specQueue.count >= Fixer.specMax || isLast {
                        try flushSpeculative()
                        guard (specQueue.last?.end ?? (boundaries.last ?? 0)) > processedEnd else { throw Failed() }
                        return false
                    }
                    continue
                }

                // Non-clean / typo / ambiguous word: flush buffered clean words first, then decode THIS word and yield!
                if !specQueue.isEmpty {
                    try flushSpeculative()
                    guard (specQueue.last?.end ?? (boundaries.last ?? 0)) > processedEnd else { throw Failed() }
                    return false
                }
                if beams[latestTarget] == nil { try warmLatest() }
                try decodeOneWord(start: w.start, end: w.end, warmAfter: true)
                guard (boundaries.last ?? 0) > processedEnd else { throw Failed() }
                return false
            }
            return true
        }

        private func flushSpeculative() throws {
            guard !specQueue.isEmpty else { return }
            let queued = specQueue
            let basePos = specBase
            specQueue.removeAll(); specBase = -1

            if beams[basePos] == nil { try warmLatest() }
            guard let baseHyp = beams[basePos]?.first, let baseLine = baseHyp.line else {
                for w in queued {
                    try decodeOneWord(start: w.start, end: w.end, warmAfter: true)
                }
                return
            }

            pruneOldBoundaries(keep: 2)
            let tokens = queued.map(\.vocabId)
            let lp0 = baseLine.exactLogP(tokens[0])
            if lp0 < Fixer.specMinLP || cleanNeighborsCompete(wordSlice: queued[0].bytes, exactVocabId: tokens[0], exactLP: lp0, lookup: { baseLine.exactLogP($0) }) {
                for w in queued {
                    try decodeOneWord(start: w.start, end: w.end, warmAfter: true)
                }
                return
            }

            var stepLPs = [Float](repeating: 0, count: queued.count)
            stepLPs[0] = lp0
            let (finalLine, failedAt) = try fixer.decodeChainWithVerify(after: baseLine, tokens: tokens) { stepIdx, row, logZ in
                let sw = queued[stepIdx]
                let lp = row[Int(sw.vocabId)] - logZ
                stepLPs[stepIdx] = lp
                return lp >= Fixer.specMinLP && !cleanNeighborsCompete(wordSlice: sw.bytes, exactVocabId: sw.vocabId, exactLP: lp, lookup: { row[Int($0)] - logZ })
            }

            var finalLineHold: Line? = finalLine
            let okCount = failedAt < 0 ? queued.count : failedAt
            var curText = baseHyp.text, curScore = baseHyp.score, curEnds = baseHyp.ends
            let curPrice = baseHyp.price
            var lastWordLP: Float = 0

            for i in 0..<okCount {
                let sw = queued[i]
                if !curText.isEmpty && sw.bytes.first == 32 { curEnds.append((curText.count, sw.start, curPrice)) }
                curText += sw.bytes
                curScore += stepLPs[i]
                lastWordLP = stepLPs[i]
            }

            if failedAt < 0 {
                let endPos = queued.last!.end
                if queued.count >= 2 && fixer.store.free.count >= 3 {
                    let prevEnd = queued[queued.count - 2].end
                    let prevLine = try Line(fixer, after: finalLine, prefixLen: baseLine.length + Int32(queued.count - 1), newLength: baseLine.length + Int32(queued.count - 1))
                    fixer.captureLogits(llama_get_logits_ith(fixer.ctx, Int32(queued.count - 2))!, into: prevLine)
                    let prevTLen = max(0, curText.count - queued.last!.bytes.count)
                    let prevHyp = Hyp(
                        text: Array(curText[..<prevTLen]), score: curScore - lastWordLP, price: curPrice,
                        wordCost: 0, wordLP: stepLPs[queued.count - 2], keyEnd: prevEnd,
                        ends: curEnds.filter { $0.textLen < prevTLen }, line: prevLine
                    )
                    if !boundaries.contains(prevEnd) { boundaries.append(prevEnd); boundaries.sort() }
                    beams[prevEnd] = [prevHyp]
                }
                let finalHyp = Hyp(text: curText, score: curScore, price: curPrice, wordCost: 0, wordLP: lastWordLP, keyEnd: endPos, ends: curEnds, line: finalLineHold)
                if !boundaries.contains(endPos) { boundaries.append(endPos); boundaries.sort() }
                beams[endPos] = [finalHyp]
                pruneOldBoundaries(keep: 2)
                latestTarget = endPos
                latestHyps = [finalHyp]
            } else {
                let okEnd = queued[okCount - 1].end
                let prefixLine = try Line(fixer, after: finalLine, prefixLen: baseLine.length + Int32(okCount), newLength: baseLine.length + Int32(okCount))
                fixer.captureLogits(llama_get_logits_ith(fixer.ctx, Int32(okCount - 1))!, into: prefixLine)
                finalLineHold = nil
                let okHyp = Hyp(text: curText, score: curScore, price: curPrice, wordCost: 0, wordLP: lastWordLP, keyEnd: okEnd, ends: curEnds, line: prefixLine)
                if !boundaries.contains(okEnd) { boundaries.append(okEnd); boundaries.sort() }
                beams[okEnd] = [okHyp]
                pruneOldBoundaries(keep: 2)
                latestTarget = okEnd
                latestHyps = [okHyp]
                for j in failedAt..<queued.count {
                    let w = queued[j]
                    try decodeOneWord(start: w.start, end: w.end, warmAfter: true)
                }
            }
        }

        private func cleanNeighborsCompete(wordSlice: [UInt8], exactVocabId: Int32, exactLP: Float, lookup: (Int32) -> Float) -> Bool {
            if exactLP >= -3.5 { return false }
            let core = wordSlice.first == 32 ? Array(wordSlice.dropFirst()) : wordSlice
            let cands = fixer.generateSingleWord(core, maxOut: 10, maxCostCap: 6.5, includeExact: false)
            let bar = exactLP - 0.8
            for c in cands where c.spaceTok >= 0 && c.spaceTok != exactVocabId && c.cost > 0 {
                if lookup(c.spaceTok) - c.cost > bar { return true }
            }
            return false
        }

        private func decodeOneWord(start: Int, end: Int, warmAfter: Bool, commitToBeam: Bool = true) throws {
            let slice = Array(keys[start..<end])
            let prevBeam = beams[start] ?? latestHyps
            guard !prevBeam.isEmpty else { return }
            let needSpace = slice.first == 32

            let wordCands = fixer.candidatesForWord(slice, needLeadSpace: needSpace)
            var scored: [Hyp] = []
            var multiReqs: [(parent: Hyp, pLine: Line, cand: PhraseCand, isCross: Bool, keyStart: Int)] = []
            var bestScore: Float = -.infinity

            var ciHot = 0; while ciHot < slice.count && slice[ciHot] == 32 { ciHot += 1 }
            var cjHot = slice.count; while cjHot > ciHot && Fixer.isTrailPunct(slice[cjHot - 1]) { cjHot -= 1 }
            let hotCore = Array(slice[ciHot..<cjHot]).map(Fixer.lower)
            let hotHasPunct = cjHot < slice.count
            var scoredSingleLex = Set<Int32>()
            for c in wordCands where c.words.count == 1 && c.trailPunct.isEmpty && c.tokens.count == 1 {
                scoredSingleLex.insert(c.tokens[0])
                if c.altCapTok >= 0 { scoredSingleLex.insert(c.altCapTok) }
            }

            for (hIdx, h) in prevBeam.enumerated() {
                guard let line = h.line else { continue }
                for c in wordCands {
                    if c.tokens.count == 1 {
                        var lp = line.exactLogP(c.tokens[0])
                        var tok = c.tokens[0]
                        var disp = c.displayBytes
                        if c.altCapTok >= 0 {
                            let altLP = line.exactLogP(c.altCapTok) - fixer.price.shift
                            if altLP > lp {
                                lp = altLP; tok = c.altCapTok
                                let ci = needSpace ? 1 : 0
                                if ci < disp.count {
                                    if disp[ci] >= 97 && disp[ci] <= 122 { disp[ci] -= 32 }
                                    else if disp[ci] >= 65 && disp[ci] <= 90 { disp[ci] += 32 }
                                }
                            }
                        }
                        let sc = h.score + lp - c.cost
                        if sc > bestScore { bestScore = sc }
                        let ended = disp.first == 32 && !h.text.isEmpty
                        scored.append(Hyp(
                            text: h.text + disp, score: sc, price: h.price + c.cost,
                            wordCost: c.cost, wordLP: lp, keyEnd: end,
                            ends: ended ? h.ends + [(h.text.count, start, h.price)] : h.ends,
                            pendingToks: [tok], parent: line
                        ))
                    } else if !c.tokens.isEmpty {
                        multiReqs.append((h, line, c, false, start))
                    }
                }
                if hIdx < 2 && !hotHasPunct && !hotCore.isEmpty && !line.hotToks.isEmpty {
                    let L = hotCore.count
                    fixer.lexBytes.withUnsafeBufferPointer { lbBuf in
                        for ht in line.hotToks {
                            if fixer.vocabHasSpace[Int(ht.tok)] != needSpace { continue }
                            if scoredSingleLex.contains(ht.tok) { continue }
                            let e = fixer.lexEntries[Int(ht.lexIdx)]
                            let len = Int(e.bytesLen)
                            if len < L - 3 || len > L + 3 { continue }
                            let budget = min(Float(11.5), h.score + ht.lp - (bestScore - fixer.margin))
                            if budget < 0 { continue }
                            let ps = Int(e.bytesStart), pe = ps + len
                            let cost = fixer.aligner.cost(candBytes: lbBuf, ps: ps, pe: pe, slice: hotCore, budget: budget)
                            if cost <= budget {
                                let sc = h.score + ht.lp - cost
                                if sc > bestScore { bestScore = sc }
                                let disp: [UInt8] = (needSpace ? [32] : []) + Array(fixer.lexBytes[ps..<pe])
                                let ended = needSpace && !h.text.isEmpty
                                scored.append(Hyp(
                                    text: h.text + disp, score: sc, price: h.price + cost,
                                    wordCost: cost, wordLP: ht.lp, keyEnd: end,
                                    ends: ended ? h.ends + [(h.text.count, start, h.price)] : h.ends,
                                    pendingToks: [ht.tok], parent: line
                                ))
                            }
                        }
                    }
                }
            }

            let best1 = scored.max { $0.score < $1.score }
            let currCoreLen = slice.count - (needSpace ? 1 : 0)
            let currIsCommon = currCoreLen >= 3 || fixer.cleanWordVocab[needSpace ? slice : ([32] + slice)] != nil
            let currClean = best1 != nil && best1!.wordCost == 0 && currIsCommon && best1!.wordLP >= (currCoreLen >= 3 ? -9.5 : -6.5)
            let second1Score: Float = scored.reduce(-.infinity) { acc, h in (h !== best1 && h.score > acc) ? h.score : acc }
            let currSlamDunk = best1 != nil && best1!.wordCost > 0 && (best1!.wordLP - best1!.wordCost) >= -6.5 && (best1!.score - second1Score) >= 2.5
            let prevTop = prevBeam.first
            let prevClean: Bool
            if boundaries.count >= 2, let pt = prevTop {
                let prevRaw = Array(keys[boundaries[boundaries.count - 2]..<start])
                let pNeedSp = prevRaw.first == 32
                let pLen = prevRaw.count - (pNeedSp ? 1 : 0)
                let pCommon = pLen >= 3 || fixer.cleanWordVocab[pNeedSp ? prevRaw : ([32] + prevRaw)] != nil
                prevClean = pt.wordCost == 0 && pCommon && pt.wordLP >= (pLen >= 3 ? -9.5 : -6.5)
            } else {
                prevClean = true
            }

            // O(1) exact 1-word merge across prev+curr (0 GPU)
            if boundaries.count >= 2 {
                let prev2Start = boundaries[boundaries.count - 2]
                if prev2Start < start, let prev2Beam = beams[prev2Start], !prev2Beam.isEmpty {
                    let prevRaw = Array(keys[prev2Start..<start])
                    var pi = 0; while pi < prevRaw.count && prevRaw[pi] == 32 { pi += 1 }
                    var ci = 0; while ci < slice.count && slice[ci] == 32 { ci += 1 }
                    var cj = slice.count; while cj > ci && Fixer.isTrailPunct(slice[cj - 1]) { cj -= 1 }
                    let w1 = Array(prevRaw[pi...]).map(Fixer.lower)
                    let w2 = Array(slice[ci..<cj]).map(Fixer.lower)
                    if !w1.isEmpty && !w2.isEmpty && cj == slice.count, let eIdx = fixer.lexByWord[w1 + w2] {
                        let e = fixer.lexEntries[Int(eIdx)]
                        let crossNeedSp = prevRaw.first == 32
                        let tok = crossNeedSp ? e.spaceTok : e.bareTok
                        if tok >= 0 {
                            let disp: [UInt8] = (crossNeedSp ? [32] : []) + w1 + w2
                            let mergeCost = fixer.price.extra
                            for h in prev2Beam.prefix(2) {
                                guard let line = h.line else { continue }
                                let lp = line.exactLogP(tok)
                                let sc = h.score + lp - mergeCost
                                if sc > bestScore { bestScore = sc }
                                let ended = disp.first == 32 && !h.text.isEmpty
                                scored.append(Hyp(
                                    text: h.text + disp, score: sc, price: h.price + mergeCost,
                                    wordCost: mergeCost, wordLP: lp, keyEnd: end,
                                    ends: ended ? h.ends + [(h.text.count, prev2Start, h.price)] : h.ends,
                                    pendingToks: [tok], parent: line
                                ))
                            }
                        }
                    }
                }
            }

            if !((currClean || currSlamDunk) && prevClean) && boundaries.count >= 2 {
                let prev2Start = boundaries[boundaries.count - 2]
                if prev2Start < start, let prev2Beam = beams[prev2Start], !prev2Beam.isEmpty {
                    let prevRaw = Array(keys[prev2Start..<start])
                    let crossCands = fixer.candidatesForCrossSpace(prevRaw: prevRaw, currRaw: slice, needLeadSpace: prevRaw.first == 32)
                    if !crossCands.isEmpty {
                        for h in prev2Beam.prefix(2) {
                            guard let line = h.line else { continue }
                            for c in crossCands {
                                if c.tokens.count == 1 {
                                    let lp = line.exactLogP(c.tokens[0])
                                    let sc = h.score + lp - c.cost
                                    if sc > bestScore { bestScore = sc }
                                    let ended = c.displayBytes.first == 32 && !h.text.isEmpty
                                    scored.append(Hyp(
                                        text: h.text + c.displayBytes, score: sc, price: h.price + c.cost,
                                        wordCost: c.cost, wordLP: lp, keyEnd: end,
                                        ends: ended ? h.ends + [(h.text.count, prev2Start, h.price)] : h.ends,
                                        pendingToks: c.tokens, parent: line
                                    ))
                                } else if !c.tokens.isEmpty {
                                    multiReqs.append((h, line, c, true, prev2Start))
                                }
                            }
                        }
                    }
                }
            }

            // "that" is no slam dunk for "thats" while "that's", more than one token, could still beat it.
            func couldWin(_ r: (parent: Hyp, pLine: Line, cand: PhraseCand, isCross: Bool, keyStart: Int)) -> Bool {
                r.parent.score + r.pLine.exactLogP(r.cand.tokens[0]) + r.cand.tailPrior - r.cand.cost > bestScore
            }
            if !multiReqs.isEmpty && !((currClean && (best1?.wordLP ?? -99) >= -7.0 || currSlamDunk && !multiReqs.contains(where: couldWin)) && prevClean) {
                var keptWord: [(parent: Hyp, pLine: Line, cand: PhraseCand, isCross: Bool, keyStart: Int, ub: Float)] = []
                var keptCross: [(parent: Hyp, pLine: Line, cand: PhraseCand, isCross: Bool, keyStart: Int, ub: Float)] = []
                for req in multiReqs {
                    let lp0 = req.pLine.exactLogP(req.cand.tokens[0])
                    let ub = req.parent.score + lp0 + req.cand.tailPrior - req.cand.cost
                    let keepExact = req.cand.isExact && req.parent.price == 0
                    if keepExact || ub > bestScore - fixer.margin {
                        if req.isCross { keptCross.append((req.parent, req.pLine, req.cand, true, req.keyStart, ub)) }
                        else { keptWord.append((req.parent, req.pLine, req.cand, false, req.keyStart, ub)) }
                    }
                }
                keptWord.sort {
                    let ea = ($0.cand.isExact && $0.parent.price == 0), eb = ($1.cand.isExact && $1.parent.price == 0)
                    if ea != eb { return ea }
                    return $0.ub > $1.ub
                }
                keptCross.sort { $0.ub > $1.ub }
                var toEval: [(parent: Hyp, pLine: Line, cand: PhraseCand, isCross: Bool, keyStart: Int, ub: Float)] = []
                var tokBudget = Fixer.maxTreeToks
                var wi = 0, ci = 0
                let wLim = min(keptWord.count, Fixer.maxTreeCands), cLim = min(keptCross.count, min(6, Fixer.maxTreeCands))
                while wi < wLim || ci < cLim {
                    if wi < wLim {
                        let item = keptWord[wi]; wi += 1
                        let nt = max(1, item.cand.tokens.count - 1)
                        let isEx = item.cand.isExact && item.parent.price == 0
                        if isEx || toEval.isEmpty || nt <= tokBudget { toEval.append(item); tokBudget -= nt }
                    }
                    if ci < cLim && tokBudget > 0 {
                        let item = keptCross[ci]; ci += 1
                        let nt = max(1, item.cand.tokens.count - 1)
                        if toEval.isEmpty || nt <= tokBudget { toEval.append(item); tokBudget -= nt }
                    }
                    if tokBudget <= 0 && !toEval.isEmpty { break }
                }
                if !toEval.isEmpty {
                    var warm1Hyps: [Hyp] = []
                    if commitToBeam {
                        var seenW1 = Set<[UInt8]>()
                        for h in scored.sorted(by: { $0.score > $1.score }) {
                            if h.line == nil, h.parent != nil, h.pendingToks.count == 1,
                               (h.score >= bestScore - fixer.margin || h.price == 0),
                               seenW1.insert(h.text).inserted {
                                warm1Hyps.append(h)
                                if warm1Hyps.count >= 2 { break }
                            }
                        }
                    }
                    let mReqs = toEval.map { ($0.pLine, $0.cand.tokens, $0.parent.score - $0.cand.cost, $0.cand.isExact && $0.parent.price == 0) }
                    let w1Reqs = warm1Hyps.map { ($0.parent!, $0.pendingToks[0], $0.score, $0.price == 0) }
                    let (lps, mLines, w1Lines) = try fixer.scoreAndWarmTreeBatch(multiReqs: mReqs, warm1Reqs: w1Reqs, initialBest: bestScore)
                    for (i, h) in warm1Hyps.enumerated() {
                        if let l = w1Lines[i] { h.line = l; h.parent = nil; h.pendingToks = [] }
                    }
                    for (i, item) in toEval.enumerated() {
                        let lp = lps[i]
                        let sc = item.parent.score + lp - item.cand.cost
                        if sc > bestScore { bestScore = sc }
                        let disp = item.cand.displayBytes
                        let ended = disp.first == 32 && !item.parent.text.isEmpty
                        var newEnds = ended ? item.parent.ends + [(item.parent.text.count, item.keyStart, item.parent.price)] : item.parent.ends
                        if item.isCross && item.cand.words.count == 2 {
                            let lead = disp.first == 32 ? 1 : 0
                            let midTextLen = item.parent.text.count + lead + item.cand.words[0].count
                            newEnds.append((midTextLen, start, item.parent.price + item.cand.cost * 0.5))
                        }
                        let warmedLine = commitToBeam ? mLines[i] : nil
                        scored.append(Hyp(
                            text: item.parent.text + disp, score: sc, price: item.parent.price + item.cand.cost,
                            wordCost: item.cand.cost, wordLP: lp, keyEnd: end,
                            ends: newEnds,
                            pendingToks: warmedLine == nil ? item.cand.tokens : [],
                            parent: warmedLine == nil ? item.pLine : nil,
                            line: warmedLine
                        ))
                    }
                }
            }

            let topScore = scored.map(\.score).max() ?? -.infinity
            var texts = Set<[UInt8]>(), pruned: [Hyp] = []
            for h in scored.sorted(by: { $0.score > $1.score }) {
                let keep = (h.score > topScore - fixer.margin && pruned.count < fixer.beam) ||
                           (h.price == 0 && !pruned.contains(where: { $0.price == 0 }))
                guard keep else { continue }
                if texts.insert(h.text).inserted { pruned.append(h) }
            }

            if commitToBeam {
                latestTarget = end
                latestHyps = pruned
                if warmAfter { try warmLatest() }
            } else {
                tailKeys = keys
                tailHyps = pruned
            }
        }

        private func warmLatest() throws {
            let end = latestTarget
            guard !latestHyps.isEmpty, beams[end] == nil else { return }

            pruneOldBoundaries(keep: 1)
            let topSc = latestHyps.first?.score ?? -.infinity
            let topAlreadyWarmed = latestHyps.first?.line != nil
            let warmBar: Float = topAlreadyWarmed ? (topSc - 3.5) : (topSc - 4.5)
            let fresh = latestHyps.filter {
                $0.line == nil && !$0.pendingToks.isEmpty &&
                ($0.score >= warmBar || (!topAlreadyWarmed && $0.price == 0 && $0.score >= topSc - fixer.margin))
            }
            if !fresh.isEmpty {
                let cap = min(fresh.count, min(4, max(1, fixer.store.free.count)))
                let slice = Array(fresh.prefix(cap))
                var totalToks = 0
                var assigned: [(hyp: Hyp, line: Line, lastBatchIdx: Int)] = []
                for h in slice {
                    guard let pLine = h.parent else { continue }
                    let nT = h.pendingToks.count
                    if totalToks + nT > fixer.maxBatch { break }
                    if Int(pLine.length) + nT >= Int(Fixer.defaultContext) - 4 { continue }
                    let l = try Line(fixer, after: pLine, length: pLine.length + Int32(nT))
                    h.line = l; h.parent = nil
                    for k in 0..<nT {
                        let bi = totalToks + k
                        fixer.batch.token[bi] = h.pendingToks[k]
                        fixer.batch.pos[bi] = pLine.length + Int32(k)
                        fixer.batch.n_seq_id[bi] = 1
                        fixer.batch.seq_id[bi]![0] = l.id
                        fixer.batch.logits[bi] = (k == nT - 1) ? 1 : 0
                    }
                    totalToks += nT
                    assigned.append((h, l, totalToks - 1))
                }
                if totalToks > 0 {
                    fixer.batch.n_tokens = Int32(totalToks)
                    guard llama_decode(fixer.ctx, fixer.batch) == 0,
                          llama_get_logits_ith(fixer.ctx, Int32(assigned[0].lastBatchIdx)) != nil else { throw Failed() }
                    fixer.decodes += 1; fixer.decoded += totalToks
                    for a in assigned {
                        fixer.captureLogits(llama_get_logits_ith(fixer.ctx, Int32(a.lastBatchIdx))!, into: a.line)
                        a.hyp.pendingToks = []
                    }
                }
            }
            let warmed = latestHyps.filter { $0.line != nil }
            guard !warmed.isEmpty else { throw Failed() }
            beams[end] = warmed
            if !boundaries.contains(end) { boundaries.append(end); boundaries.sort() }
            latestHyps = warmed
            if boundaries.count >= 2 {
                let prevB = boundaries[boundaries.count - 2]
                if let arr = beams[prevB], arr.count > 2 { beams[prevB] = Array(arr.prefix(2)) }
            }
        }

        private func pruneOldBoundaries(keep: Int) {
            while boundaries.count > keep {
                let drop = boundaries.removeFirst()
                beams.removeValue(forKey: drop)
            }
        }

        // MARK: Decision Queries

        private var hasTailWord: Bool {
            let end = completedEnd
            return end < keys.count && keys[end...].contains(where: { $0 != 32 })
        }

        /// Evaluate the unfinished tail word on demand only when caller asks `whole: true` on a mid-word line (e.g. bench/tests).
        private func ensureTailIfNeeded() -> [Hyp] {
            guard hasTailWord else { return latestHyps }
            let target = completedEnd
            if tailKeys == keys && !tailHyps.isEmpty { return tailHyps }
            if beams[target] == nil { try? warmLatest() }
            try? decodeOneWord(start: target, end: keys.count, warmAfter: false, commitToBeam: false)
            return tailHyps.isEmpty ? latestHyps : tailHyps
        }

        private func ends(for all: [Hyp], target: Int, whole: Bool) -> [(text: String, keys: Int, share: Float)] {
            guard let top = all.first else { return [] }
            let weights = all.map { exp($0.score - top.score) }, sum = weights.reduce(0, +), texts = all.map { Fixer.plain($0.text) }
            return ((whole ? [(textLen: top.text.count, keyEnd: target, price: top.price)] : []) + top.ends.reversed()).map { end in
                let start = Fixer.plain(top.text[..<end.textLen])
                let agree = zip(texts, weights).filter { $0.0.starts(with: start) && ($0.0.count == start.count || $0.0[start.count] == 32) }.map(\.1).reduce(0, +)
                return (String(decoding: top.text[..<end.textLen], as: UTF8.self), end.keyEnd, agree / sum)
            }
        }

        func settled(whole: Bool) -> (text: String, keys: Int)? {
            let target = completedEnd
            let all: [Hyp], useTarget: Int, includeWhole: Bool
            if whole && hasTailWord {
                all = ensureTailIfNeeded(); useTarget = keys.count; includeWhole = true
            } else {
                all = (target == latestTarget) ? latestHyps : (beams[target] ?? latestHyps)
                useTarget = target
                includeWhole = whole || (target < keys.count && keys[target] == 32)
            }
            return ends(for: all, target: useTarget, whole: includeWhole).enumerated()
                .first { $0 >= fixer.least && $1.share >= fixer.share || $0 == fixer.most }
                .map { ($1.text, $1.keys) }
        }

        func likely() -> (text: String, keys: Int)? {
            let target = completedEnd
            guard target > 0 else { return nil }
            let all = (target == latestTarget) ? latestHyps : (beams[target] ?? latestHyps)
            // Exact contract from original Fixer: only ends where a space was typed (not after a full stop, which may be an address).
            let atSpace = (target < keys.count && keys[target] == 32)
            return ends(for: all, target: target, whole: atSpace).first { item in
                item.share >= fixer.enough && (item.keys == keys.count || (item.keys < keys.count && keys[item.keys] == 32))
            }.map { ($0.text, $0.keys) }
        }

        func ending(whole: Bool) -> (text: String, keys: Int)? {
            let target = completedEnd
            if whole && hasTailWord {
                let all = ensureTailIfNeeded()
                return ends(for: all, target: keys.count, whole: true).first.map { ($0.text, $0.keys) }
            }
            let all = (target == latestTarget) ? latestHyps : (beams[target] ?? latestHyps)
            let includeWhole = whole || (target < keys.count && keys[target] == 32)
            return ends(for: all, target: target, whole: includeWhole).first.map { ($0.text, $0.keys) }
        }

        var text: String {
            let target = completedEnd
            let all = (target == latestTarget) ? latestHyps : (beams[target] ?? latestHyps)
            return String(decoding: all.first?.text ?? [], as: UTF8.self)
        }
    }
}
