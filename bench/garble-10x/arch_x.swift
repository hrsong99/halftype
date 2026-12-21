import Accelerate
import AppKit
import Foundation
import Metal
import llama

// Architecture X: Clean-Slate CPU Keyboard Candidate Generator + Single-Batch Gemma Tree Scorer
//   Zero extra models, zero external dictionaries, zero 297k-node trie, zero 262k bucket scans.
//   1. Startup: extracts Gemma's own ~65k space-prefixed words + ~60 contractions + 1-shot Gemma unigram prior (~30 ms).
//   2. Candidate generation (CPU, ~0.2 ms/word):
//        - Exact-typed (always included, cost 0 -> protects all OOVs/names/jargon)
//        - Context words (from conversation above -> catches brand/name typos)
//        - Top keyboard-aligned single words (exact Halftype Price DP, unigram-sorted length buckets w/ early exit)
//        - Embedded punctuation handling ("wondref.lu" -> "wonderful.", "doee.p" -> "does. p")
//        - 2-word splits ("yssni" -> "yes i", "ceramon" -> "cream on", "forme" -> "for me")
//        - Cross-space 2-word merges & shifted spaces ("th ecat" -> "the cat", "tjanky oo" -> "thank you", "likew hjpped" -> "like whipped")
//   3. Contextual scoring (Gemma 4 E2B, compact q8KV ctx: +45 MB Metal, 28x less RAM):
//        - 1-token candidates: scored in 0.001 ms on CPU from cached Float16 logits (zero GPU!)
//        - Multi-token & cross-space candidates: ALL scored in ONE single llama_decode tree batch!
//        - Speculative clean-stretch batching (spec=6) + deferred 98%-sure winner pipelining (defer=1)!
//        - Per-word marginal settling (perword=1) so one uncertain word never blocks later fixes!

private let metalDevice = MTLCreateSystemDefaultDevice()

struct MemSnap {
    var footprintMB: Double, peakFootprintMB: Double, metalMB: Double, rssMB: Double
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
    return MemSnap(footprintMB: Double(info.phys_footprint) * mb,
                   peakFootprintMB: Double(info.ledger_phys_footprint_peak) * mb,
                   metalMB: Double(metalDevice?.currentAllocatedSize ?? 0) * mb,
                   rssMB: Double(info.resident_size) * mb)
}
func cpuSeconds() -> Double {
    var u = rusage(); getrusage(RUSAGE_SELF, &u)
    return Double(u.ru_utime.tv_sec) + Double(u.ru_utime.tv_usec) / 1e6
         + Double(u.ru_stime.tv_sec) + Double(u.ru_stime.tv_usec) / 1e6
}
@inline(__always) func nowNs() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

// MARK: Keyboard & Exact Halftype Edit Model

struct KeyboardPrice {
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

enum KB {
    static let place: [UInt8: (x: Float, y: Float)] = {
        var out: [UInt8: (x: Float, y: Float)] = [:]
        for (y, (row, shift)) in [("qwertyuiop", Float(0)), ("asdfghjkl;'", 0.25), ("zxcvbnm,./", 0.75)].enumerated() {
            for (x, c) in row.utf8.enumerated() { out[c] = (Float(x) + shift, Float(y)) }
        }
        return out
    }()
    static func reach(_ far: Float) -> [UInt8] {
        var flat = [UInt8](repeating: 0, count: 128 * 128)
        for a in 0..<128 {
            for b in 0..<128 {
                let ok: Bool
                if a == 32 || b == 32 { ok = "cvbnm".utf8.contains(UInt8(max(a, b))) && min(a, b) == 32 }
                else if a != b, let p = place[UInt8(a)], let q = place[UInt8(b)] { ok = hypot(p.x - q.x, p.y - q.y) < far }
                else { ok = false }
                flat[a * 128 + b] = ok ? 1 : 0
            }
        }
        return flat
    }
    static let nearFlat = reach(1.3)
    static let farFlat = reach(2.3)
    static let charNearAlphaMask: [UInt32] = {
        var out = [UInt32](repeating: 0, count: 128)
        for c in 0..<128 {
            let lc = Int(lower(UInt8(c)))
            var m: UInt32 = 0
            if lc >= 97 && lc <= 122 { m |= (1 << UInt32(lc - 97)) }
            for target in 97...122 { if nearFlat[lc * 128 + target] != 0 { m |= (1 << UInt32(target - 97)) } }
            out[c] = m
        }
        return out
    }()
    @inline(__always) static func isLetter(_ c: UInt8) -> Bool { c >= 97 && c <= 122 }
    @inline(__always) static func isAlpha(_ c: UInt8) -> Bool { (c >= 97 && c <= 122) || (c >= 65 && c <= 90) }
    @inline(__always) static func isDigit(_ c: UInt8) -> Bool { c >= 48 && c <= 57 }
    @inline(__always) static func lower(_ c: UInt8) -> UInt8 { (c >= 65 && c <= 90) ? c + 32 : c }
    @inline(__always) static func isTrailPunct(_ c: UInt8) -> Bool {
        c == 46 || c == 44 || c == 33 || c == 63 || c == 59 || c == 58 // . , ! ? ; :
    }
    static func plain(_ text: some Sequence<UInt8>) -> [UInt8] {
        text.map(lower).filter { $0 == 32 || isLetter($0) || isDigit($0) }
    }
}

struct Used: Hashable {
    var j = 0, mask: UInt32 = 0
    @inline(__always) var top: Int { mask == 0 ? j - 1 : j + 32 - mask.leadingZeroBitCount }
    @inline(__always) var count: Int { j + mask.nonzeroBitCount }
    @inline(__always) func has(_ k: Int) -> Bool { k < j || (k > j && (mask >> UInt32(k - j - 1)) & 1 == 1) }
    @inline(__always) func using(_ k: Int) -> Used {
        if k > j { return Used(j: j, mask: mask | (1 << UInt32(k - j - 1))) }
        let run = (~mask).trailingZeroBitCount
        return Used(j: j + 1 + run, mask: run >= 31 ? 0 : mask >> UInt32(run + 1))
    }
}
struct Way { var used: Used; var cost: Float }

/// Reusable zero-alloc exact Halftype keyboard aligner for aligning a candidate word `cand` to typed `slice`.
final class WordAligner {
    let price: KeyboardPrice
    private var curWays = [Way](repeating: Way(used: Used(), cost: 0), count: 16)
    private var nxtWays = [Way](repeating: Way(used: Used(), cost: 0), count: 16)

    init(_ price: KeyboardPrice) { self.price = price }

    @inline(__always) private func lateness(_ k: Int, by top: Int) -> Float {
        k > top ? 0 : min(price.late + Float(top - k) * price.place, price.extra)
    }
    @inline(__always) private func jump(_ u: Used, to k: Int, maxCost: Float) -> Float {
        let top = u.top
        if k <= top { return 0 }
        var sum: Float = 0
        for p in u.j..<k where !u.has(p) {
            sum += lateness(p, by: k) - lateness(p, by: top)
            if sum > maxCost { return sum }
        }
        return sum
    }
    @inline(__always) private func drop(_ u: Used) -> Float { max(0, price.extra - lateness(u.j, by: u.top)) }
    @inline(__always) private func missing(_ c: UInt8, _ u: Used, _ slice: [UInt8]) -> Float {
        if c == 39 { return price.apostrophe }
        return u.top >= 0 && KB.isLetter(c) && KB.lower(slice[u.top]) == c ? price.repeated : price.miss
    }

    /// Exact Halftype edit cost to align `candBytes[ps..<pe]` to ALL of `slice[0..<limit]`.
    /// Returns `Float.infinity` if cost exceeds `budget`.
    @inline(__always)
    func cost(candBytes: UnsafeBufferPointer<UInt8>, ps: Int, pe: Int, slice: [UInt8], budget: Float) -> Float {
        let limit = slice.count
        // Seed leading extra-key drops (0, 1, or 2 dropped keys at the start of slice: e.g. "tealtogether" -> "altogether")
        var curCount = 1
        curWays[0] = Way(used: Used(), cost: 0)
        if limit >= 2 && price.extra <= budget {
            curWays[curCount] = Way(used: Used().using(0), cost: price.extra); curCount += 1
        }
        if limit >= 3 && 2 * price.extra <= budget {
            curWays[curCount] = Way(used: Used().using(0).using(1), cost: 2 * price.extra); curCount += 1
        }
        let nearFlat = KB.nearFlat, farFlat = KB.farFlat

        for idx in ps..<pe {
            let char = candBytes[idx]
            let c = KB.lower(char), cInt = Int(c)
            var nxtCount = 0

            func addWay(_ u: Used, _ cost: Float) {
                if cost > budget { return }
                for i in 0..<nxtCount {
                    if nxtWays[i].used == u {
                        if nxtWays[i].cost > cost { nxtWays[i].cost = cost } else { return }
                        if u.j < limit { addWay(u.using(u.j), cost + drop(u)) }
                        return
                    }
                }
                if nxtCount < 16 {
                    nxtWays[nxtCount] = Way(used: u, cost: cost); nxtCount += 1
                } else {
                    var worstI = 0, worstC = nxtWays[0].cost
                    for i in 1..<16 { if nxtWays[i].cost > worstC { worstC = nxtWays[i].cost; worstI = i } }
                    if cost < worstC { nxtWays[worstI] = Way(used: u, cost: cost) } else { return }
                }
                if u.j < limit { addWay(u.using(u.j), cost + drop(u)) }
            }

            for wi in 0..<curCount {
                let w = curWays[wi]
                addWay(w.used, w.cost + missing(c, w.used, slice))
                let kEnd = min(limit, w.used.j + 8)
                var k = w.used.j
                while k < kEnd {
                    let pressed = slice[k], typed = KB.lower(pressed), tInt = Int(typed)
                    if (typed == c || farFlat[tInt * 128 + cInt] != 0) && !w.used.has(k) {
                        let slip: Float = typed == c ? 0 : (nearFlat[tInt * 128 + cInt] != 0 ? price.near : price.far)
                        let base = w.cost + slip
                        if base <= budget {
                            let total = base + jump(w.used, to: k, maxCost: budget - base)
                            if total <= budget { addWay(w.used.using(k), total) }
                        }
                    }
                    k += 1
                }
            }
            if nxtCount == 0 { return .infinity }
            if nxtCount > 8 {
                for i in 0..<8 {
                    var bestJ = i
                    for j in (i + 1)..<nxtCount { if nxtWays[j].cost < nxtWays[bestJ].cost { bestJ = j } }
                    if bestJ != i { nxtWays.swapAt(i, bestJ) }
                }
                nxtCount = 8
            }
            for i in 0..<nxtCount { curWays[i] = nxtWays[i] }
            curCount = nxtCount
        }
        // Account for any trailing unused keys in `slice` as extra keys!
        var best: Float = .infinity
        for wi in 0..<curCount {
            var u = curWays[wi].used
            var cost = curWays[wi].cost
            while u.j < limit && cost <= budget {
                cost += drop(u)
                u = u.using(u.j)
            }
            if u.count == limit && cost < best { best = cost }
        }
        return best <= budget ? best : .infinity
    }
}

// MARK: Optional Single-Batch Gemma Verifier (for Hybrid 135M Draft + Gemma Verify)

final class GemmaVerifier {
    let ctx: OpaquePointer
    let mem: OpaquePointer
    let vocab: OpaquePointer
    let vocabCount: Int
    var batch: llama_batch
    let maxBatch: Int
    let maxSeqs: Int32
    let maxOutputs: Int
    let nCtxCap: Int

    var zDiff: [Float]
    var zExp: [Float]
    var prefixContext: String = ""
    var prefixTokens: [Int32] = []
    var prefixF16: [UInt16] = []
    var prefixLogZ: Float = 0

    // Stats
    var nsDecode: UInt64 = 0, nsPrefill: UInt64 = 0, nsLogits: UInt64 = 0
    var verifyCalls = 0, skipCleanCalls = 0, decodes = 0, prefills = 0
    var decodedTokens = 0, prefillTokens = 0, prefixExtends = 0, vetoes = 0, reranks = 0
    var zeroExtraBatchHits = 0, decodeErr = 0

    init?(model: OpaquePointer, nCtx: UInt32 = 640, nBatch: UInt32 = 384, nUbatch: UInt32 = 32,
          sequences: Int32 = 8, nOutputsMax: UInt32 = 24, q8KV: Bool = true) {
        var params = llama_context_default_params()
        params.n_ctx = nCtx
        params.n_batch = nBatch
        params.n_ubatch = nUbatch
        params.n_seq_max = UInt32(sequences)
        params.n_outputs_max = max(nOutputsMax, UInt32(sequences))
        params.kv_unified = true
        params.swa_full = true
        params.no_perf = true
        if q8KV {
            params.type_k = GGML_TYPE_Q8_0
            params.type_v = GGML_TYPE_Q8_0
            params.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
        }
        guard let ctx = llama_init_from_model(model, params) else { return nil }
        self.ctx = ctx
        self.mem = llama_get_memory(ctx)
        self.vocab = llama_model_get_vocab(model)!
        self.vocabCount = Int(llama_vocab_n_tokens(vocab))
        self.maxSeqs = sequences
        self.maxOutputs = Int(params.n_outputs_max)
        self.maxBatch = Int(nBatch)
        self.nCtxCap = Int(nCtx) - 24
        self.batch = llama_batch_init(Int32(nBatch), 0, 1)
        self.zDiff = [Float](repeating: 0, count: vocabCount)
        self.zExp = [Float](repeating: 0, count: vocabCount)
        self.prefixF16 = [UInt16](unsafeUninitializedCapacity: vocabCount) { _, c in c = self.vocabCount }
    }

    deinit {
        llama_batch_free(batch)
        llama_free(ctx)
    }

    @inline(__always)
    func computeLogZ(_ row: UnsafePointer<Float>) -> Float {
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

    func tokenize(_ s: String, addBos: Bool) -> [Int32] {
        var tbuf = [llama_token](repeating: 0, count: s.utf8.count + 8)
        let n = Int(llama_tokenize(vocab, s, Int32(s.utf8.count), &tbuf, Int32(tbuf.count), addBos, false))
        return n > 0 ? Array(tbuf.prefix(n)) : []
    }

    func tokenizeBytes(_ bytes: [UInt8]) -> [Int32] {
        var tbuf = [llama_token](repeating: 0, count: bytes.count + 8)
        let n = bytes.withUnsafeBytes { raw -> Int in
            Int(llama_tokenize(vocab, raw.bindMemory(to: CChar.self).baseAddress!, Int32(bytes.count), &tbuf, Int32(tbuf.count), false, false))
        }
        return n > 0 ? Array(tbuf.prefix(n)) : []
    }

    func syncPrefix(_ context: String) -> Bool {
        if context == prefixContext && !prefixTokens.isEmpty { return true }
        var toks = tokenize(context, addBos: true)
        guard !toks.isEmpty else { return false }
        let cap = min(maxBatch, nCtxCap - 64)
        if toks.count > cap { toks.removeSubrange(1...(toks.count - cap)) }

        var common = zip(prefixTokens, toks).prefix { $0 == $1 }.count
        if common == toks.count && common == prefixTokens.count { prefixContext = context; return true }
        if common == toks.count { common = max(0, toks.count - 1) }

        if common == 0 {
            llama_memory_seq_rm(mem, 0, -1, -1)
        } else {
            llama_memory_seq_rm(mem, 0, Int32(common), -1)
            prefixExtends += 1
        }

        let toRun = toks.count - common
        var pos = common, remaining = toRun
        while remaining > 0 {
            let chunk = min(remaining, maxBatch)
            let isFinal = (remaining == chunk)
            for i in 0..<chunk {
                batch.token[i] = toks[pos + i]
                batch.pos[i] = Int32(pos + i)
                batch.n_seq_id[i] = 1
                batch.seq_id[i]![0] = 0
                batch.logits[i] = (isFinal && i == chunk - 1) ? 1 : 0
            }
            batch.n_tokens = Int32(chunk)
            let t0 = nowNs()
            guard llama_decode(ctx, batch) == 0 else {
                decodeErr += 1; prefixContext = ""; prefixTokens = []; return false
            }
            if isFinal {
                guard let row = llama_get_logits_ith(ctx, Int32(chunk - 1)) else { return false }
                let t1 = nowNs()
                if common == 0 { nsPrefill += t1 - t0; prefills += 1; prefillTokens += toRun }
                else { nsDecode += t1 - t0; decodes += 1; decodedTokens += toRun }
                let tl0 = nowNs()
                prefixLogZ = computeLogZ(row)
                prefixF16.withUnsafeMutableBufferPointer { dst in
                    var srcImg = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: row), height: 1, width: vImagePixelCount(vocabCount), rowBytes: vocabCount * 4)
                    var dstImg = vImage_Buffer(data: dst.baseAddress!, height: 1, width: vImagePixelCount(vocabCount), rowBytes: vocabCount * 2)
                    vImageConvert_PlanarFtoPlanar16F(&srcImg, &dstImg, 0)
                }
                nsLogits += nowNs() - tl0
            }
            pos += chunk; remaining -= chunk
        }
        prefixContext = context
        prefixTokens = toks
        return true
    }

    @inline(__always) func prefixLogP(_ tok: Int32) -> Float {
        Float(Float16(bitPattern: prefixF16[Int(tok)])) - prefixLogZ
    }

    func scoreCandidates(_ cands: [[UInt8]], after context: String) -> [Float]? {
        guard syncPrefix(context) else { return nil }
        verifyCalls += 1
        let tokLists = cands.map { tokenizeBytes($0) }
        var results = [Float](repeating: -.infinity, count: cands.count)
        var multiIdxs: [Int] = []
        for (i, toks) in tokLists.enumerated() {
            if toks.isEmpty { results[i] = -30.0 }
            else if toks.count == 1 { results[i] = prefixLogP(toks[0]) }
            else { multiIdxs.append(i) }
        }
        if multiIdxs.isEmpty { zeroExtraBatchHits += 1; return results }

        let baseLen = Int32(prefixTokens.count)
        var pos = 0
        while pos < multiIdxs.count {
            var chunk: [(cIdx: Int, seqId: Int32, batchOff: Int, lenD: Int)] = []
            var totalToks = 0
            var nextSeq: Int32 = 1
            while pos < multiIdxs.count && nextSeq < maxSeqs {
                let ci = multiIdxs[pos]
                let lenD = tokLists[ci].count - 1
                if totalToks > 0 && totalToks + lenD > min(maxOutputs, maxBatch) { break }
                if Int(baseLen) + lenD >= nCtxCap { pos += 1; continue }
                let sid = nextSeq; nextSeq += 1
                llama_memory_seq_cp(mem, 0, sid, -1, -1)
                chunk.append((ci, sid, totalToks, lenD))
                for k in 0..<lenD {
                    let bi = totalToks + k
                    batch.token[bi] = tokLists[ci][k]
                    batch.pos[bi] = baseLen + Int32(k)
                    batch.n_seq_id[bi] = 1
                    batch.seq_id[bi]![0] = sid
                    batch.logits[bi] = 1
                }
                totalToks += lenD
                pos += 1
            }
            guard totalToks > 0 else { break }
            batch.n_tokens = Int32(totalToks)
            let t0 = nowNs()
            let rc = llama_decode(ctx, batch)
            let okPtr = rc == 0 ? llama_get_logits_ith(ctx, 0) : nil
            let t1 = nowNs()
            nsDecode += t1 - t0; decodes += 1; decodedTokens += totalToks
            if rc == 0 && okPtr != nil {
                let tl0 = nowNs()
                for item in chunk {
                    let toks = tokLists[item.cIdx]
                    var lp = prefixLogP(toks[0])
                    for k in 0..<item.lenD {
                        let row = llama_get_logits_ith(ctx, Int32(item.batchOff + k))!
                        let lz = computeLogZ(row)
                        lp += row[Int(toks[k + 1])] - lz
                    }
                    results[item.cIdx] = lp
                }
                nsLogits += nowNs() - tl0
            } else {
                decodeErr += 1
            }
            for item in chunk { llama_memory_seq_rm(mem, item.seqId, -1, -1) }
        }
        return results
    }
}

// MARK: ArchXFixer

final class ArchXFixer {
    var price = KeyboardPrice()
    var beam = 4
    var margin: Float = 6.0
    var share: Float = 0.9
    var least = 1
    var most = 6
    var enough: Float = 0.8
    var specMax: Int = 6
    var specMinLP: Float = -11.5
    var deferWinner: Bool = true
    var perWordLikely: Bool = false
    var typoTypedMassCap: Float = 0.0
    var minTypoLikelyShare: Float = 0.55
    var maxSingleCands: Int = 24
    var maxTreeCands: Int = 8
    var maxTreeToks: Int = 12
    var useSysDict: Bool = false
    var verifyShare: Float = 0.90
    var verifier: GemmaVerifier?

    // Stats
    var nsDecodeSync: UInt64 = 0
    var nsPrefill: UInt64 = 0
    var nsLogits: UInt64 = 0
    var nsCandGen: UInt64 = 0
    var totalDecodes = 0, totalPrefills = 0
    var totalDecodedTokens = 0, totalPrefillTokens = 0
    var prefixReuseHits = 0, prefixReuseToks = 0
    var count1TokOnly = 0, countTreeBatch = 0, countCrossSpace = 0
    var countSpecBatches = 0, countSpecWords = 0, countSpecRollbacks = 0
    var rb0LP = 0, rb0Neigh = 0, rbKLP = 0, rbKNeigh = 0
    var totalDecodeErr = 0, starts = 0, maxLiveLines = 0
    var batchHist: [Int: Int] = [:]

    let ctx: OpaquePointer
    let store: Store
    let vocab: OpaquePointer
    let vocabCount: Int
    var batch: llama_batch
    let maxBatch: Int
    let maxSeqs: Int32
    let maxOutputs: Int

    // Zero-alloc scratch for logZ (vDSP + vvexpf) and Float16 buffer pool!
    var zDiff: [Float]
    var zExp: [Float]
    final class F16Pool {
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
    let f16Pool: F16Pool

    // Lexicon (derived directly from Gemma's own vocab + contractions + unigram prior!)
    struct LexEntry {
        var bytesStart: Int32
        var bytesLen: UInt8
        var c0: UInt8
        var c1: UInt8
        var alphaMask: UInt32
        var unigramLP: Float
        var spaceTok: Int32      // single token for " " + w, or -1
        var spaceCapTok: Int32   // single token for " " + Cap(w), or -1
        var bareTok: Int32       // single token for w, or -1
        var bareCapTok: Int32    // single token for Cap(w), or -1
        var multiSpaceToks: [Int32] // non-empty only if spaceTok < 0 (e.g. contractions)
        var multiBareToks: [Int32]
    }
    var lexBytes: [UInt8] = []
    var lexEntries: [LexEntry] = []
    var lexByLen: [[Int32]] = Array(repeating: [], count: 28) // sorted by descending unigramLP!
    var lexByWord: [[UInt8]: Int32] = [:]
    var vocabToLex: [Int32] = [] // vocabId -> lexIdx (-1 if not single-token lexicon word)
    var vocabHasSpace: [Bool] = [] // true if vocabId starts with leading space
    var cleanWordVocab: [[UInt8]: Int32] = [:] // " " + lowercase word -> spaceTok (for specQueue!)
    let aligner: WordAligner

    // Dynamic per-line session words extracted from `context`
    struct ExtraWord {
        var bytes: [UInt8]
        var lowerBytes: [UInt8]
        var alphaMask: UInt32
        var spaceToks: [Int32]
        var bareToks: [Int32]
    }
    var contextWords: [ExtraWord] = []

    struct Failed: Error {}
    final class Store {
        let memory: OpaquePointer
        var free: [Int32]
        var live = 0, maxLive = 0
        init(_ memory: OpaquePointer, _ count: Int32) { (self.memory, free) = (memory, Array((0..<count).reversed())) }
    }

    final class Line {
        let pool: F16Pool
        let store: Store, id: Int32, length: Int32
        var logits16: [UInt16] = []
        var hotToks: [(tok: Int32, lexIdx: Int32, lp: Float)] = []
        var logZ: Float = 0

        init(_ owner: ArchXFixer, after parent: Line?, length: Int32) throws {
            guard let id = owner.store.free.popLast() else { throw Failed() }
            (self.pool, self.store, self.id, self.length) = (owner.f16Pool, owner.store, id, length)
            store.live += 1; if store.live > store.maxLive { store.maxLive = store.live }
            if let parent { llama_memory_seq_cp(store.memory, parent.id, id, -1, -1) }
        }
        init(_ owner: ArchXFixer, after parent: Line, prefixLen: Int32, newLength: Int32) throws {
            guard let id = owner.store.free.popLast() else { throw Failed() }
            (self.pool, self.store, self.id, self.length) = (owner.f16Pool, owner.store, id, newLength)
            store.live += 1; if store.live > store.maxLive { store.maxLive = store.live }
            llama_memory_seq_cp(store.memory, parent.id, id, 0, prefixLen)
        }
        deinit {
            if !logits16.isEmpty { pool.giveBack(&logits16) }
            llama_memory_seq_rm(store.memory, id, -1, -1)
            store.free.append(id)
            store.live -= 1
        }
        @inline(__always) func exactLogP(_ vocabId: Int32) -> Float {
            Float(Float16(bitPattern: logits16[Int(vocabId)])) - logZ
        }
    }

    /// Ultra-fast exact logZ using Accelerate vDSP + vvexpf (~0.15 ms for 262k floats, zero allocations!).
    @inline(__always)
    func computeLogZ(_ row: UnsafePointer<Float>) -> Float {
        let n = vocabCount
        var top: Float = 0
        vDSP_maxv(row, 1, &top, vDSP_Length(n))
        var negTop = -top
        var n32 = Int32(n)
        var sumExp: Float = 0
        zDiff.withUnsafeMutableBufferPointer { dBuf in
            zExp.withUnsafeMutableBufferPointer { eBuf in
                vDSP_vsadd(row, 1, &negTop, dBuf.baseAddress!, 1, vDSP_Length(n))
                vvexpf(eBuf.baseAddress!, dBuf.baseAddress!, &n32)
                vDSP_sve(eBuf.baseAddress!, 1, &sumExp, vDSP_Length(n))
            }
        }
        return top + logf(max(sumExp, 1e-30))
    }

    /// Capture Float16 logits + exact logZ + context-hot top lexicon tokens (row[t] >= logZ - 8.5) into `line`!
    func captureLogits(_ row: UnsafePointer<Float>, into line: Line) {
        let t0 = nowNs()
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
        // Grab context-hot lexicon tokens (logP >= -8.5 -> ~100-200 tokens) so rare-in-unigram but hot-in-context words are NEVER missed!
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
        nsLogits += nowNs() - t0
    }

    func tokenize(_ bytes: [UInt8]) -> [Int32] {
        var tbuf = [llama_token](repeating: 0, count: bytes.count + 8)
        let n = bytes.withUnsafeBytes { raw -> Int in
            Int(llama_tokenize(vocab, raw.bindMemory(to: CChar.self).baseAddress!, Int32(bytes.count), &tbuf, Int32(tbuf.count), false, false))
        }
        return n > 0 ? Array(tbuf.prefix(n)) : []
    }

    init?(model: OpaquePointer, nCtx: UInt32 = 768, nBatch: UInt32 = 384, nUbatch: UInt32 = 32,
          sequences: Int32 = 16, nOutputsMax: UInt32 = 32, q8KV: Bool = true, useSysDict: Bool = false,
          verifier: GemmaVerifier? = nil) {
        var params = llama_context_default_params()
        params.n_ctx = nCtx
        params.n_batch = nBatch
        params.n_ubatch = nUbatch
        params.n_seq_max = UInt32(sequences)
        params.n_outputs_max = max(nOutputsMax, UInt32(sequences))
        params.kv_unified = true
        params.swa_full = true
        params.no_perf = true
        if q8KV {
            params.type_k = GGML_TYPE_Q8_0
            params.type_v = GGML_TYPE_Q8_0
            params.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
        }
        guard !llama_model_is_recurrent(model), !llama_model_is_hybrid(model),
              let ctx = llama_init_from_model(model, params) else { return nil }
        let vocab = llama_model_get_vocab(model)!
        let vCount = Int(llama_vocab_n_tokens(vocab))
        self.ctx = ctx
        self.store = Store(llama_get_memory(ctx), sequences)
        self.vocab = vocab
        self.vocabCount = vCount
        self.maxBatch = Int(nBatch)
        self.maxSeqs = sequences
        self.maxOutputs = Int(params.n_outputs_max)
        self.batch = llama_batch_init(Int32(nBatch), 0, 1)
        self.zDiff = [Float](repeating: 0, count: vCount)
        self.zExp = [Float](repeating: 0, count: vCount)
        self.f16Pool = F16Pool(vCount)
        self.aligner = WordAligner(KeyboardPrice())
        self.useSysDict = useSysDict
        self.verifier = verifier

        buildLexicon(useSysDict: useSysDict)
    }

    deinit {
        (session, root, lastPrefix) = (nil, nil, nil)
        llama_batch_free(batch)
        llama_free(ctx)
    }

    /// Build the compact ~65k English lexicon directly from the loaded model's own vocabulary + unbiased multi-context unigram prior!
    private func buildLexicon(useSysDict: Bool) {
        // 1. Run 6 diverse syntactic micro-prompts in ONE single batch (~25 ms once at startup!)
        //    taking the MAX logP across contexts so articles, prepositions, pronouns, verbs, adjectives & nouns ALL get fair priors!
        var unigram = [Float](repeating: -18.0, count: vocabCount)
        do {
            let prompts = ["\n", "Okay,", "Yes and", "It is", "want to", "So I", "for the", "thank"]
            var lines: [Line] = []
            var outIdxs: [Int] = []
            var bi = 0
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
        // Combine with smooth BPE merge-order floor so frequent common words (low token IDs) are NEVER pruned!
        for t in 0..<vocabCount {
            let rankFloor: Float = -3.5 - 0.85 * logf(Float(t + 1))
            if rankFloor > unigram[t] { unigram[t] = rankFloor }
        }

        // 2. Scan Gemma's vocab for all single-token English words (space-prefixed and bare, lowercase and capitalized!)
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
            lexEntries.append(LexEntry(
                bytesStart: start, bytesLen: UInt8(min(255, lowerWord.count)),
                c0: lowerWord[0], c1: lowerWord.count > 1 ? lowerWord[1] : 0,
                alphaMask: mask, unigramLP: -18.0,
                spaceTok: -1, spaceCapTok: -1, bareTok: -1, bareCapTok: -1,
                multiSpaceToks: [], multiBareToks: []
            ))
            mapIdx[lowerWord] = idx
            return idx
        }

        var buf = [CChar](repeating: 0, count: 256)
        for t in 0..<vocabCount {
            let tok = llama_token(t)
            if llama_vocab_is_control(vocab, tok) { continue }
            let n = Int(llama_token_to_piece(vocab, tok, &buf, 256, 0, false))
            if n <= 0 || n > 26 { continue }
            let hasSpace = (UInt8(bitPattern: buf[0]) == 32)
            let startI = hasSpace ? 1 : 0
            let wLen = n - startI
            if wLen <= 0 || wLen > 24 { continue }
            var allLower = true, isCap = false, valid = true
            var lowerW = [UInt8]()
            lowerW.reserveCapacity(wLen)
            for i in startI..<n {
                let b = UInt8(bitPattern: buf[i])
                if b >= 97 && b <= 122 {
                    lowerW.append(b)
                } else if b >= 65 && b <= 90 {
                    if i == startI { isCap = true; allLower = false; lowerW.append(b + 32) }
                    else { valid = false; break }
                } else if b == 39 && i > startI && i < n - 1 {
                    lowerW.append(b)
                } else {
                    valid = false; break
                }
            }
            if !valid { continue }
            // Only create entries for space-prefixed words (or attach bare tokens to existing space-prefixed words later!)
            if hasSpace {
                let idx = getOrCreate(lowerW)
                if allLower {
                    lexEntries[idx].spaceTok = Int32(t)
                    if unigram[t] > lexEntries[idx].unigramLP { lexEntries[idx].unigramLP = unigram[t] }
                    if wLen >= 3 && !lowerW.contains(39) {
                        cleanWordVocab[[32] + lowerW] = Int32(t)
                    }
                } else if isCap {
                    lexEntries[idx].spaceCapTok = Int32(t)
                    if unigram[t] - 1.5 > lexEntries[idx].unigramLP { lexEntries[idx].unigramLP = unigram[t] - 1.5 }
                }
            }
        }
        // Attach bare tokens (for word 0 at line start)
        for t in 0..<vocabCount {
            let tok = llama_token(t)
            if llama_vocab_is_control(vocab, tok) { continue }
            let n = Int(llama_token_to_piece(vocab, tok, &buf, 256, 0, false))
            if n <= 0 || n > 24 { continue }
            if UInt8(bitPattern: buf[0]) == 32 { continue }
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

        // Common 1-2 letter English words allowed in cleanWordVocab
        for common in ["i","a","to","in","of","is","it","on","we","be","at","he","my","me","so","no","do","up","or","if","as","by","an","us"] {
            let lw = Array(common.utf8)
            if let idx = mapIdx[lw], lexEntries[idx].spaceTok >= 0 {
                cleanWordVocab[[32] + lw] = lexEntries[idx].spaceTok
            }
        }

        // 3. Add standard English contractions (all multi-token in Gemma, high frequency!)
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
                // Capitalize "I'm", "I've", "I'll", "I'd" so Gemma scores them with true high probability!
                var disp = lw
                if disp.count >= 2 && disp[0] == 105 && disp[1] == 39 { disp[0] = 73 }
                lexEntries[idx].multiSpaceToks = tokenize([32] + disp)
                lexEntries[idx].multiBareToks = tokenize(disp)
                lexEntries[idx].unigramLP = max(lexEntries[idx].unigramLP, -6.5)
            }
        }

        // If a GemmaVerifier is attached (hybrid 135M+Gemma), harvest Gemma's own single-token English words
        // so the tiny drafter has 100% of Gemma's ~63k vocabulary coverage with zero external dictionary files!
        if let v = verifier {
            let vVocab = v.vocab
            let vN = v.vocabCount
            var vBuf = [CChar](repeating: 0, count: 256)
            for t in 0..<vN {
                let tok = llama_token(t)
                if llama_vocab_is_control(vVocab, tok) { continue }
                let n = Int(llama_token_to_piece(vVocab, tok, &vBuf, 256, 0, false))
                if n <= 2 || n > 21 { continue }
                if UInt8(bitPattern: vBuf[0]) != 32 { continue }
                var valid = true
                var lowerW = [UInt8]()
                lowerW.reserveCapacity(n - 1)
                for i in 1..<n {
                    let b = UInt8(bitPattern: vBuf[i])
                    if b >= 97 && b <= 122 { lowerW.append(b) }
                    else { valid = false; break }
                }
                if !valid { continue }
                if mapIdx[lowerW] == nil {
                    let idx = getOrCreate(lowerW)
                    lexEntries[idx].unigramLP = max(-14.5, -3.5 - 0.85 * logf(Float(t + 1)))
                }
            }
        }

        // Optional: include /usr/share/dict/words (disabled by default; Gemma's own 65k vocab already covers 99.65%!)
        if useSysDict, let raw = try? String(contentsOfFile: "/usr/share/dict/words", encoding: .utf8) {
            for line in raw.split(separator: "\n") {
                let s = line.lowercased()
                if s.count >= 3 && s.count <= 20 && s.utf8.allSatisfy({ $0 >= 97 && $0 <= 122 }) {
                    let lw = Array(s.utf8)
                    if mapIdx[lw] == nil {
                        let idx = getOrCreate(lw)
                        lexEntries[idx].unigramLP = -14.5
                    }
                }
            }
        }

        // 4. Index by length, sorted descending by unigramLP, and build vocabToLex lookup!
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

    func extractContextWords(_ context: String) {
        contextWords.removeAll(keepingCapacity: true)
        var seen = Set<[UInt8]>()
        for raw in context.split(whereSeparator: \.isWhitespace) {
            let trimmed = raw.trimmingCharacters(in: CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "'")))
            let bytes = Array(trimmed.utf8)
            guard bytes.count >= 2 && bytes.count <= 24 && bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) else { continue }
            guard bytes.contains(where: KB.isAlpha) else { continue }
            let low = bytes.map(KB.lower)
            if lexByWord[low] != nil { continue } // already in main lexicon
            if !seen.insert(low).inserted { continue }
            var mask: UInt32 = 0
            for b in low where b >= 97 && b <= 122 { mask |= (1 << UInt32(b - 97)) }
            contextWords.append(ExtraWord(
                bytes: bytes, lowerBytes: low, alphaMask: mask,
                spaceToks: tokenize([32] + bytes), bareToks: tokenize(bytes)
            ))
        }
    }

    // MARK: GPU Batch Helpers

    func decodeSingleBatch(_ items: [(token: llama_token, line: Line)], lastOnly: Bool = false) throws {
        guard items.count <= maxBatch else { throw Failed() }
        for (i, item) in items.enumerated() {
            batch.token[i] = item.token
            batch.pos[i] = lastOnly ? Int32(i) : item.line.length - 1
            batch.n_seq_id[i] = 1
            batch.seq_id[i]![0] = item.line.id
            batch.logits[i] = (!lastOnly || i == items.count - 1) ? 1 : 0
        }
        batch.n_tokens = Int32(items.count)
        let t0 = nowNs()
        guard llama_decode(ctx, batch) == 0 else { totalDecodeErr += 1; throw Failed() }
        let firstPtr = llama_get_logits_ith(ctx, lastOnly ? Int32(items.count - 1) : 0)
        let t1 = nowNs()
        if lastOnly { nsPrefill += t1 - t0; totalPrefills += 1; totalPrefillTokens += items.count }
        else { nsDecodeSync += t1 - t0; totalDecodes += 1; totalDecodedTokens += items.count; batchHist[items.count, default: 0] += 1 }
        guard firstPtr != nil else { throw Failed() }
        for (i, item) in items.enumerated() where batch.logits[i] == 1 {
            captureLogits(llama_get_logits_ith(ctx, Int32(i))!, into: item.line)
        }
        if store.maxLive > maxLiveLines { maxLiveLines = store.maxLive }
    }

    /// Fused Score-and-Warm: score multi-token candidates AND simultaneously warm the top 1-token candidates
    /// in ONE single `llama_decode` GPU weight-read pass! Keeps warmed `Line`s ONLY for survivors (`score >= best - 4.5`),
    /// eliminating the second `warmLatest` GPU decode after 100% of `treeBatch` words!
    func scoreAndWarmTreeBatch(
        multiReqs: [(parent: Line, tokens: [Int32], baseScore: Float, keepExact: Bool)],
        warm1Reqs: [(parent: Line, token: Int32, hypScore: Float, keepExact: Bool)],
        initialBest: Float
    ) throws -> (multiLPs: [Float], multiLines: [Line?], warm1Lines: [Line?]) {
        var multiLPs = [Float](repeating: -.infinity, count: multiReqs.count)
        var multiLines = [Line?](repeating: nil, count: multiReqs.count)
        var warm1Lines = [Line?](repeating: nil, count: warm1Reqs.count)
        var bestScore = initialBest

        // Build unified list of GPU items: all multi-token requests (with count >= 2) + warm1 requests!
        struct Item {
            var isMulti: Bool
            var idx: Int
            var parent: Line
            var tokens: [Int32]
            var decodeLen: Int  // tokens.count to score+warm, or tokens.count-1 to score only!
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
                // Only warm the top-2 multi-token candidates in the fused batch; score the rest with len-1 to save 262k LM-head FLOPs!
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
            let t0 = nowNs()
            let rc = llama_decode(ctx, batch)
            let firstPtr = rc == 0 ? llama_get_logits_ith(ctx, 0) : nil
            let t1 = nowNs()
            nsDecodeSync += t1 - t0; totalDecodes += 1; totalDecodedTokens += totalToks
            batchHist[totalToks, default: 0] += 1

            if rc == 0 && firstPtr != nil {
                // Pass 1: compute exact sum(logP) for all multi-token items so we know TRUE bestScore!
                let tl0 = nowNs()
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
                nsLogits += nowNs() - tl0

                // Pass 2: capture final-token logits ONLY for fully-decoded surviving lines (at most 4), drop all others immediately!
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
            } else {
                totalDecodeErr += 1
            }
        }
        return (multiLPs, multiLines, warm1Lines)
    }

    /// Decode a linear chain of tokens on ONE sequence (used for speculative clean batches & multi-token beam warming!),
    /// returning `finalLine` plus (optionally) `stepRows` check via callback BEFORE `llama_decode` buffer is overwritten!
    func decodeChainWithVerify(
        after parent: Line, tokens: [llama_token],
        verifyStep: (_ stepIdx: Int, _ row: UnsafePointer<Float>, _ logZ: Float) -> Bool
    ) throws -> (finalLine: Line, failedAt: Int) {
        let k = tokens.count
        let line = try Line(self, after: parent, length: parent.length + Int32(k))
        for i in 0..<k {
            batch.token[i] = tokens[i]
            batch.pos[i] = parent.length + Int32(i)
            batch.n_seq_id[i] = 1
            batch.seq_id[i]![0] = line.id
            batch.logits[i] = 1
        }
        batch.n_tokens = Int32(k)
        let t0 = nowNs()
        guard llama_decode(ctx, batch) == 0 else { totalDecodeErr += 1; throw Failed() }
        guard llama_get_logits_ith(ctx, 0) != nil else { throw Failed() }
        let t1 = nowNs()
        nsDecodeSync += t1 - t0; totalDecodes += 1; totalDecodedTokens += k
        batchHist[k, default: 0] += 1

        var failedAt = -1
        for i in 0..<(k - 1) {
            let row = llama_get_logits_ith(ctx, Int32(i))!
            let tl = nowNs()
            let lz = computeLogZ(row)
            nsLogits += nowNs() - tl
            if !verifyStep(i + 1, row, lz) {
                failedAt = i + 1
                break
            }
        }
        if failedAt < 0 {
            captureLogits(llama_get_logits_ith(ctx, Int32(k - 1))!, into: line)
        }
        if store.maxLive > maxLiveLines { maxLiveLines = store.maxLive }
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

        // Incremental prefix KV cache reuse across lines (e.g., chat sessions where context grows incrementally)!
        if let prev = lastPrefix {
            var common = zip(prev.tokens, tokens).prefix { $0 == $1 }.count
            if common == tokens.count && common == prev.tokens.count {
                prefixReuseHits += 1; prefixReuseToks += common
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
                prefixReuseHits += 1; prefixReuseToks += common
                let line = try Line(self, after: prev.line, prefixLen: Int32(common), newLength: Int32(tokens.count))
                lastPrefix = nil // free old cached prefix seq right after copying its shared KV cells
                let toRun = tokens.count - common
                for i in 0..<toRun {
                    batch.token[i] = tokens[common + i]
                    batch.pos[i] = Int32(common + i)
                    batch.n_seq_id[i] = 1
                    batch.seq_id[i]![0] = line.id
                    batch.logits[i] = (i == toRun - 1) ? 1 : 0
                }
                batch.n_tokens = Int32(toRun)
                let t0 = nowNs()
                guard llama_decode(ctx, batch) == 0 else { totalDecodeErr += 1; throw Failed() }
                guard let row = llama_get_logits_ith(ctx, Int32(toRun - 1)) else { throw Failed() }
                let t1 = nowNs()
                nsPrefill += t1 - t0; totalPrefills += 1; totalPrefillTokens += toRun
                captureLogits(row, into: line)
                if store.maxLive > maxLiveLines { maxLiveLines = store.maxLive }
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

    struct SingleCand {
        var lexIdx: Int32        // >= 0 for lexEntries, -1 for exact/extra
        var textBytes: [UInt8]   // word WITHOUT leading space (e.g. "tomorrow", "don't", "kimbap")
        var cost: Float
        var unigramLP: Float
        var spaceTok: Int32      // single vocabId if 1-token with space, else -1
        var spaceCapTok: Int32
        var bareTok: Int32
        var bareCapTok: Int32
        var multiSpaceToks: [Int32]
        var multiBareToks: [Int32]
    }

    /// Ultra-fast exact Halftype keyboard candidate generator for a single word `raw` (~0.15 ms CPU!).
    func generateSingleWord(_ raw: [UInt8], maxOut: Int = 24, maxCostCap: Float = 9.5, includeExact: Bool = true) -> [SingleCand] {
        let t0 = nowNs()
        let L = raw.count
        guard L > 0 else { return [] }
        let lowRaw = raw.map(KB.lower)

        // Precompute admissible 1st-char / 2nd-char lower bounds & alpha masks!
        var c0Min = [Float](repeating: price.miss, count: 128)
        var c1Min = [Float](repeating: price.miss, count: 128)
        c0Min[39] = price.apostrophe; c1Min[39] = price.apostrophe
        // Exact admissible lower bounds: jump(to: 1) = late (0.7), jump(to: 2) = 2*late + place (2.9)!
        let jumpLB: [Float] = [0, price.late, 2 * price.late + price.place, 99]
        let nearFlat = KB.nearFlat
        for uIdx in 0..<min(L, 4) {
            let lc = Int(lowRaw[uIdx])
            if uIdx < 3 {
                let jc = jumpLB[uIdx]
                if jc < c0Min[lc] { c0Min[lc] = jc }
                if KB.isLetter(UInt8(lc)) { c1Min[lc] = min(c1Min[lc], price.repeated) }
                let nc = jc + price.near
                if nc < price.miss {
                    let base = lc * 128
                    for ch in 97...122 { if nearFlat[base + ch] != 0 && nc < c0Min[ch] { c0Min[ch] = nc } }
                }
            }
            let jc1 = uIdx == 0 ? 0 : jumpLB[min(3, uIdx - 1)]
            if jc1 < c1Min[lc] { c1Min[lc] = jc1 }
            let nc1 = jc1 + price.near
            if nc1 < price.miss {
                let base = lc * 128
                for ch in 97...122 { if nearFlat[base + ch] != 0 && nc1 < c1Min[ch] { c1Min[ch] = nc1 } }
            }
        }
        var exactMask: UInt32 = 0, nearMask: UInt32 = 0
        for b in lowRaw {
            if b >= 97 && b <= 122 { exactMask |= (1 << UInt32(b - 97)) }
            nearMask |= KB.charNearAlphaMask[Int(b)]
        }

        var out: [SingleCand] = []
        out.reserveCapacity(maxOut + 8)
        var exactInLex = false
        var bestPriorScore: Float = -.infinity

        // 1. Check exact match in lexicon first (O(1)!)
        if let eIdx = lexByWord[lowRaw] {
            exactInLex = true
            let e = lexEntries[Int(eIdx)]
            let s = Int(e.bytesStart), end = s + Int(e.bytesLen)
            let sc = e.unigramLP
            bestPriorScore = sc
            out.append(SingleCand(
                lexIdx: eIdx, textBytes: Array(lexBytes[s..<end]), cost: 0, unigramLP: e.unigramLP,
                spaceTok: e.spaceTok, spaceCapTok: e.spaceCapTok, bareTok: e.bareTok, bareCapTok: e.bareCapTok,
                multiSpaceToks: e.multiSpaceToks, multiBareToks: e.multiBareToks
            ))
        }

        // 2. Scan length buckets `max(1, L-2) ... min(25, L+3)` in descending unigramLP order with early break!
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
                            // Early break: list is sorted descending by unigramLP!
                            if e.unigramLP < floorPrior { break }
                            let maxBudget = min(maxCostCap, e.unigramLP - floorPrior)
                            if maxBudget < lenDiffCost { continue }

                            let c0 = Int(e.c0)
                            let lb0 = c0P[c0]
                            if lb0 > maxBudget { continue }
                            let c1 = Int(e.c1)
                            if c1 != 0 {
                                let lb1 = (c1 == c0 && KB.isLetter(UInt8(c1))) ? min(c1P[c1], price.repeated) : c1P[c1]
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
                                    lexIdx: idx32, textBytes: Array(lexBytes[ps..<pe]), cost: cost, unigramLP: e.unigramLP,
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

        // 3. Also check dynamic context words (proper names / jargon / brands mentioned in conversation above!)
        for cw in contextWords {
            let len = cw.lowerBytes.count
            if abs(len - L) > 3 { continue }
            let cost = cw.lowerBytes.withUnsafeBufferPointer { buf in
                aligner.cost(candBytes: buf, ps: 0, pe: len, slice: lowRaw, budget: maxCostCap)
            }
            if cost <= maxCostCap {
                out.append(SingleCand(
                    lexIdx: -1, textBytes: cw.bytes, cost: cost, unigramLP: -5.0, // boosted prior because in context!
                    spaceTok: cw.spaceToks.count == 1 ? cw.spaceToks[0] : -1, spaceCapTok: -1,
                    bareTok: cw.bareToks.count == 1 ? cw.bareToks[0] : -1, bareCapTok: -1,
                    multiSpaceToks: cw.spaceToks, multiBareToks: cw.bareToks
                ))
            }
        }

        // 4. Handle possessive "'s" (e.g. "hn's" -> "john's") if raw ends in "'s"
        if L >= 3 && lowRaw[L - 2] == 39 && lowRaw[L - 1] == 115 {
            let stemCands = generateSingleWord(Array(raw[..<(L - 2)]), maxOut: 6, maxCostCap: maxCostCap, includeExact: false)
            for sc in stemCands where sc.textBytes.count >= 2 && !sc.textBytes.contains(39) {
                let full = sc.textBytes + [39, 115]
                let st = tokenize([32] + full), bt = tokenize(full)
                out.append(SingleCand(
                    lexIdx: -1, textBytes: full, cost: sc.cost, unigramLP: sc.unigramLP - 2.0,
                    spaceTok: st.count == 1 ? st[0] : -1, spaceCapTok: -1,
                    bareTok: bt.count == 1 ? bt[0] : -1, bareCapTok: -1,
                    multiSpaceToks: st, multiBareToks: bt
                ))
            }
        }

        // 5. Sort by prior score and keep top `maxOut`, ALWAYS preserving exact-typed!
        out.sort { ($0.unigramLP - $0.cost) > ($1.unigramLP - $1.cost) }
        var seen = Set<[UInt8]>()
        var kept: [SingleCand] = []
        kept.reserveCapacity(maxOut + 1)
        for c in out {
            let k = c.textBytes.map(KB.lower)
            if seen.insert(k).inserted {
                kept.append(c)
                if kept.count >= maxOut { break }
            }
        }
        if includeExact && !seen.contains(lowRaw) {
            let st = tokenize([32] + raw), bt = tokenize(raw)
            kept.append(SingleCand(
                lexIdx: -1, textBytes: raw, cost: 0, unigramLP: -15.0,
                spaceTok: st.count == 1 ? st[0] : -1, spaceCapTok: -1,
                bareTok: bt.count == 1 ? bt[0] : -1, bareCapTok: -1,
                multiSpaceToks: st, multiBareToks: bt
            ))
        }
        nsCandGen += nowNs() - t0
        return kept
    }

    /// Candidate phrase for scoring on Gemma (1 word, 2-word split, or cross-space 2-word re-split!).
    struct PhraseCand {
        var words: [[UInt8]]      // sequence of words (each WITHOUT leading space, e.g. ["cream", "on"] or ["tomorrow"])
        var trailPunct: [UInt8]   // trailing punctuation attached to last word (e.g. ["."])
        var cost: Float
        var priorScore: Float
        var tailPrior: Float      // rough unigram prior of words[1...] (for realistic tree-batch screening!)
        var isExact: Bool
        var tokens: [Int32]       // Gemma tokens (including leading space if `needLeadSpace`!)
        var displayBytes: [UInt8] // full bytes including leading space (if `needLeadSpace`) and trailPunct
        /// Optional single-token fast path (when tokens.count == 1)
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

        // Fast 1-token path if single word with no trailing punctuation!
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
            if !multi.isEmpty {
                return PhraseCand(words: words, trailPunct: [], cost: cost, priorScore: prior, tailPrior: 0, isExact: isExact,
                                  tokens: multi, displayBytes: display)
            }
        }
        let toks = tokenize(display)
        return PhraseCand(words: words, trailPunct: trailPunct, cost: cost, priorScore: prior, tailPrior: tailPrior, isExact: isExact,
                          tokens: toks, displayBytes: display)
    }

    /// Generate ALL candidates for one typed word slice (single-word + embedded punct + 2-word split + exact)!
    func candidatesForWord(_ rawSlice: [UInt8], needLeadSpace: Bool) -> [PhraseCand] {
        // Strip leading spaces & trailing sentence punctuation
        var i = 0
        while i < rawSlice.count && rawSlice[i] == 32 { i += 1 }
        var j = rawSlice.count
        while j > i && KB.isTrailPunct(rawSlice[j - 1]) { j -= 1 }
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
            let key = KB.plain(c.displayBytes) + c.trailPunct
            if seen.insert(key).inserted { out.append(c) }
        }

        // 1. Single-word candidates (generous 11.0 budget to catch double-typo + transposition words)
        let singles = generateSingleWord(core, maxOut: maxSingleCands, maxCostCap: 11.0, includeExact: true)
        for sc in singles {
            let isEx = (sc.cost == 0 && sc.textBytes.map(KB.lower) == core.map(KB.lower))
            add(buildPhraseCand(words: [sc.textBytes], trailPunct: punct, cost: sc.cost,
                                prior: sc.unigramLP - sc.cost, isExact: isEx,
                                needLeadSpace: needLeadSpace, firstCapHint: firstCap, singleLex: sc))
            // At line start (word 0) with trailing punct or multi-token word, also add capitalized version ("Actually,")
            if !needLeadSpace && !firstCap && (!punct.isEmpty || sc.bareTok < 0), let firstB = sc.textBytes.first, firstB >= 97 && firstB <= 122 {
                var capW = sc.textBytes; capW[0] -= 32
                add(buildPhraseCand(words: [capW], trailPunct: punct, cost: sc.cost + price.shift,
                                    prior: sc.unigramLP - sc.cost - price.shift, isExact: false,
                                    needLeadSpace: false, firstCapHint: true))
            }
        }

        // 2. Interior punctuation ("wondref.lu" -> "wonderful.", "yes,t" -> "yes, t", "actuall,y" -> "actually,", "doee.p" -> "does. p")
        if let pIdx = core.indices.first(where: { $0 > 0 && $0 < core.count - 1 && KB.isTrailPunct(core[$0]) }) {
            let pChar = core[pIdx]
            // 2a. Transposed trailing punctuation (e.g. "actuall,y" -> "actually,")
            var withoutP = core
            withoutP.remove(at: pIdx)
            let transpCost = min(price.late + Float(core.count - 1 - pIdx) * price.place, price.extra)
            let transSingles = generateSingleWord(withoutP, maxOut: 6, maxCostCap: max(4.0, 11.0 - transpCost), includeExact: false)
            for sc in transSingles {
                add(buildPhraseCand(words: [sc.textBytes], trailPunct: [pChar] + punct, cost: sc.cost + transpCost,
                                    prior: sc.unigramLP - sc.cost - transpCost, isExact: false,
                                    needLeadSpace: needLeadSpace, firstCapHint: firstCap))
                if !needLeadSpace && !firstCap, let firstB = sc.textBytes.first, firstB >= 97 && firstB <= 122 {
                    var capW = sc.textBytes; capW[0] -= 32
                    add(buildPhraseCand(words: [capW], trailPunct: [pChar] + punct, cost: sc.cost + transpCost + price.shift,
                                        prior: sc.unigramLP - sc.cost - transpCost - price.shift, isExact: false,
                                        needLeadSpace: false, firstCapHint: true))
                }
            }
            // 2b. Missing space after punctuation (e.g. "yes,t" -> "yes, t", "doee.p" -> "does. p")
            let leftCore = Array(core[..<pIdx])
            let rightCore = Array(core[(pIdx + 1)...])
            let leftC = generateSingleWord(leftCore, maxOut: 4, maxCostCap: 7.0, includeExact: true)
            let rightC = generateSingleWord(rightCore, maxOut: 4, maxCostCap: 6.0, includeExact: true)
            for lc in leftC.prefix(3) {
                for rc in rightC.prefix(3) {
                    let totC = lc.cost + rc.cost + price.miss * 0.6
                    if totC <= price.perToken + 3.0 {
                        add(buildPhraseCand(words: [lc.textBytes + [pChar], rc.textBytes], trailPunct: punct,
                                            cost: totC, prior: lc.unigramLP + rc.unigramLP - totC,
                                            tailPrior: max(rc.unigramLP, -8.0) * 0.5, isExact: false,
                                            needLeadSpace: needLeadSpace, firstCapHint: firstCap))
                    }
                }
            }
        }

        // 3. 2-word missing-space splits ("yssni" -> "yes i", "ceramon" -> "cream on", "forme" -> "for me", "willmtalk" -> "will talk")
        let cleanHigh = singles.first.map { $0.cost == 0 && $0.unigramLP >= -9.5 && core.count < 8 } ?? false
        if !cleanHigh && core.count >= 3 && core.count <= 20 {
            var splits: [PhraseCand] = []
            var subCache: [[UInt8]: [SingleCand]] = [:]
            func cachedSub(_ s: [UInt8], cap: Float) -> [SingleCand] {
                if let hit = subCache[s] { return hit }
                let res = generateSingleWord(s, maxOut: 4, maxCostCap: cap, includeExact: false)
                subCache[s] = res
                return res
            }
            for s in 1..<core.count {
                // 3a. Pure missing space between core[..<s] and core[s...]
                let lSlice = Array(core[..<s]), rSlice = Array(core[s...])
                let lc = cachedSub(lSlice, cap: 7.5)
                if !lc.isEmpty {
                    let rc = cachedSub(rSlice, cap: 7.5)
                    for a in lc.prefix(3) {
                        for b in rc.prefix(3) {
                            let totC = a.cost + b.cost + price.miss
                            if totC <= 15.0 {
                                splits.append(buildPhraseCand(words: [a.textBytes, b.textBytes], trailPunct: punct,
                                                              cost: totC, prior: a.unigramLP + b.unigramLP - totC,
                                                              tailPrior: max(b.unigramLP, -8.0) * 0.5, isExact: false,
                                                              needLeadSpace: needLeadSpace, firstCapHint: firstCap))
                            }
                        }
                    }
                }
                // 3b. Thumb hit c/v/b/n/m instead of SPACE! ("yssni" -> "yes i", "willmtalk" -> "will talk", "breadbdo" -> "bread do")
                if s < core.count - 1 && KB.nearFlat[32 * 128 + Int(KB.lower(core[s]))] != 0 {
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

            // 3c. 3-word run-on ("ithniki" -> "i think i", "abootreservtaion" -> "a booth reservation")
            let bestCostSoFar = out.filter { !$0.isExact }.map(\.cost).min() ?? 99
            if core.count >= 6 && bestCostSoFar >= 7.5 {
                let shortPrefix: [[UInt8]] = ["i","a","to","in","of","is","it","we","so","my","on","do","the","and","you","for"].map { Array($0.utf8) }
                var triSplits: [PhraseCand] = []
                for pw in shortPrefix {
                    let plen = pw.count
                    guard plen + 3 <= core.count else { continue }
                    let pCost = pw.withUnsafeBufferPointer { buf in
                        aligner.cost(candBytes: buf, ps: 0, pe: plen, slice: Array(core[..<plen]).map(KB.lower), budget: 4.5)
                    }
                    guard pCost <= 4.5 else { continue }
                    let remStart = (plen < core.count - 2 && KB.nearFlat[32 * 128 + Int(KB.lower(core[plen]))] != 0) ? plen + 1 : plen
                    let spCost: Float = (remStart > plen) ? price.near : price.miss
                    let rem = Array(core[remStart...])
                    for s2 in 1..<rem.count {
                        let l2 = Array(rem[..<s2]), r2 = Array(rem[s2...])
                        let c2 = cachedSub(l2, cap: 6.5)
                        if c2.isEmpty { continue }
                        let c3 = cachedSub(r2, cap: 6.5)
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

    /// Generate cross-space 2-word candidates over `(prevRaw, currRaw)` ("th ecat" -> "the cat", "to morrow" -> "tomorrow", "tjanky oo" -> "thank you")!
    func candidatesForCrossSpace(prevRaw: [UInt8], currRaw: [UInt8], needLeadSpace: Bool) -> [PhraseCand] {
        // Strip leading spaces from prevRaw, trailing punct from currRaw
        var pi = 0; while pi < prevRaw.count && prevRaw[pi] == 32 { pi += 1 }
        var ci = 0; while ci < currRaw.count && currRaw[ci] == 32 { ci += 1 }
        var cj = currRaw.count; while cj > ci && KB.isTrailPunct(currRaw[cj - 1]) { cj -= 1 }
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
            let key = KB.plain(c.displayBytes) + c.trailPunct
            if seen.insert(key).inserted { out.append(c) }
        }

        // A. Accidental space inside 1 word ("to morrow" -> "tomorrow", "be ause" -> "because", "a out" -> "about", "s the" -> "the")
        //    Pass w1 + [32] + w2 directly so KB.nearFlat matches space <-> c/v/b/n/m at cost 4.0 (instead of extra+miss = 9.0)!
        let withSpace = w1 + [32] + w2
        let merged = generateSingleWord(withSpace, maxOut: 6, maxCostCap: 10.5, includeExact: false)
        for m in merged {
            add(buildPhraseCand(words: [m.textBytes], trailPunct: punct, cost: m.cost,
                                prior: m.unigramLP - m.cost, isExact: false,
                                needLeadSpace: needLeadSpace, firstCapHint: firstCap, singleLex: m))
        }
        // Also check dropping a short 1-2 letter stray word ("b the" -> "the", "the s" -> "the")!
        if w1.count <= 2 && w2.count >= 2 {
            let dropC = Float(w1.count + 1) * price.extra
            if dropC <= 12.0 {
                for m in generateSingleWord(w2, maxOut: 3, maxCostCap: max(0.5, 12.0 - dropC), includeExact: true) {
                    add(buildPhraseCand(words: [m.textBytes], trailPunct: punct, cost: m.cost + dropC,
                                        prior: m.unigramLP - m.cost - dropC, isExact: false,
                                        needLeadSpace: needLeadSpace, firstCapHint: firstCap, singleLex: m))
                }
            }
        }
        if w2.count <= 2 && w1.count >= 2 {
            let dropC = Float(w2.count + 1) * price.extra
            if dropC <= 12.0 {
                for m in generateSingleWord(w1, maxOut: 3, maxCostCap: max(0.5, 12.0 - dropC), includeExact: true) {
                    add(buildPhraseCand(words: [m.textBytes], trailPunct: punct, cost: m.cost + dropC,
                                        prior: m.unigramLP - m.cost - dropC, isExact: false,
                                        needLeadSpace: needLeadSpace, firstCapHint: firstCap, singleLex: m))
                }
            }
        }

        // B. Shifted space by delta in {-3, -2, -1, +1, +2, +3} ("th ecat", "fo rme", "likew hjpped", "tjanky oo", "papaj hn's", "s oi", "li ethat")
        var shifted: [PhraseCand] = []
        for delta in [-2, -1, 1, 2, -3, 3] {
            let s = origSplit + delta
            guard s >= 1 && s < combined.count else { continue }
            let d = abs(delta)
            let spaceCost = min(price.late + Float(d - 1) * price.place, price.extra)
            let lSlice = Array(combined[..<s]), rSlice = Array(combined[s...])
            let lc = generateSingleWord(lSlice, maxOut: 4, maxCostCap: 7.5, includeExact: false)
            if lc.isEmpty { continue }
            let rc = generateSingleWord(rSlice, maxOut: 4, maxCostCap: 7.5, includeExact: false)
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

    // MARK: Session State & Word-Level Beam

    final class Hyp {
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

    private var root: (context: String, line: Line?)?
    private var session: Session?

    func step(_ keys: [UInt8], after context: String, flushSpec: Bool, leaveTrailingSpace: Bool) -> (target: Int, deferred: Bool, ok: Bool) {
        do {
            if let was = root, was.context != context, session?.advanceSettled(old: was.context, new: context) == true {
                root = (context, nil)
            }
            if root?.context != context {
                (session, root) = (nil, nil)
                root = (context, try start(context))
            }
            if session == nil {
                guard let line = root?.line else {
                    root = (context, try start(context))
                    session = Session(self, root!.line!)
                    return try runSession(keys, flushSpec: flushSpec, leaveTrailingSpace: leaveTrailingSpace)
                }
                session = Session(self, line)
            }
            return try runSession(keys, flushSpec: flushSpec, leaveTrailingSpace: leaveTrailingSpace)
        } catch {
            (session, root) = (nil, nil)
            return (0, false, false)
        }
    }

    private func runSession(_ keys: [UInt8], flushSpec: Bool, leaveTrailingSpace: Bool) throws -> (target: Int, deferred: Bool, ok: Bool) {
        var tgt = keys.count
        if leaveTrailingSpace {
            while tgt > 0 && keys[tgt - 1] == 32 { tgt -= 1 }
        }
        guard let st = session else { return (tgt, false, false) }
        if !st.syncKeys(keys) {
            guard let line = root?.line else {
                let ctxStr = root!.context
                session = nil
                root = (ctxStr, try start(ctxStr))
                session = Session(self, root!.line!)
                _ = session!.syncKeys(keys)
                let def = try session!.processUpTo(tgt, flushSpec: flushSpec)
                return (tgt, def, true)
            }
            session = Session(self, line)
            _ = session!.syncKeys(keys)
        }
        let def = try session!.processUpTo(tgt, flushSpec: flushSpec)
        return (tgt, def, true)
    }

    func warm() {
        do { try session?.warmLatest(allowDefer: true) } catch { (session, root) = (nil, nil) }
    }
    func settled(at target: Int, whole: Bool) -> (text: String, keys: Int)? { session?.settled(at: target, whole: whole) }
    func likely(at target: Int) -> (text: String, keys: Int)? { session?.likely(at: target) }
    func ending(at target: Int, whole: Bool) -> (text: String, keys: Int)? { session?.ending(at: target, whole: whole) }

    // MARK: Session

    final class Session {
        unowned let fixer: ArchXFixer
        var keys: [UInt8] = []
        var boundaries: [Int] = [0]
        var beams: [Int: [Hyp]] = [:]
        var latestTarget: Int = 0
        var latestHyps: [Hyp] = []

        struct SpecItem {
            var start: Int; var end: Int; var vocabId: Int32; var extraTokens: [Int32] = []; var bytes: [UInt8]
            var preVerified: Bool = false; var textBytes: [UInt8] = []; var wordCost: Float = 0; var wordLP: Float = 0
            var extraEnds: [(textLen: Int, keyEnd: Int, price: Float)] = []
            var allTokens: [Int32] { extraTokens.isEmpty ? [vocabId] : ([vocabId] + extraTokens) }
        }
        var specBase: Int = -1
        var specQueue: [SpecItem] = []

        init(_ fixer: ArchXFixer, _ root: Line) {
            self.fixer = fixer
            let h0 = Hyp(text: [], score: 0, price: 0, wordCost: 0, wordLP: 0, keyEnd: 0, ends: [], line: root)
            boundaries = [0]; beams = [0: [h0]]; latestTarget = 0; latestHyps = [h0]
        }

        func syncKeys(_ new: [UInt8]) -> Bool {
            let same = zip(keys, new).prefix { $0 == $1 }.count
            if same < keys.count {
                specQueue.removeAll(); specBase = -1
                keys.removeLast(keys.count - same)
                boundaries.removeAll { $0 > same }
                for k in Array(beams.keys) where k > same { beams.removeValue(forKey: k) }
                if boundaries.isEmpty { return false }
                latestTarget = boundaries.last!
                latestHyps = beams[latestTarget] ?? []
            }
            if same < new.count { keys += new[same...] }
            return true
        }

        func advanceSettled(old: String, new: String) -> Bool {
            let oldBytes = Array(old.utf8), newPlain = KB.plain(new.utf8)
            var allHyps: [Hyp] = latestHyps
            for b in boundaries.reversed() { allHyps += beams[b] ?? [] }
            var found: (start: [UInt8], n: Int)? = nil
            for h in allHyps {
                if !h.text.isEmpty && KB.plain(oldBytes + h.text) == newPlain { found = (h.text, h.keyEnd); break }
                if let e = h.ends.last(where: { KB.plain(oldBytes + h.text[..<$0.textLen]) == newPlain }) {
                    found = (Array(h.text[..<e.textLen]), e.keyEnd); break
                }
            }
            guard let (startText, n) = found, n <= keys.count else { return false }
            if !specQueue.isEmpty && n > specBase {
                // Flush deferred preVerified / clean words first so beams[n] exists and we avoid nuking the KV cache!
                do { try flushSpeculative(warmLast: true) } catch { return false }
            }
            if !specQueue.isEmpty && n > specBase { return false }
            let startPlain = KB.plain(startText)

            func shiftHyp(_ h: Hyp) -> Hyp? {
                guard h.keyEnd >= n else { return nil }
                let cutLen: Int, cutPrice: Float
                if h.keyEnd == n && KB.plain(h.text) == startPlain { cutLen = h.text.count; cutPrice = h.price }
                else if let e = h.ends.first(where: { $0.keyEnd == n && KB.plain(h.text[..<$0.textLen]) == startPlain }) {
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
            if !specQueue.isEmpty {
                specBase -= n
                specQueue = specQueue.map {
                    SpecItem(start: $0.start - n, end: $0.end - n, vocabId: $0.vocabId, extraTokens: $0.extraTokens, bytes: $0.bytes,
                             preVerified: $0.preVerified, textBytes: $0.textBytes, wordCost: $0.wordCost, wordLP: $0.wordLP,
                             extraEnds: $0.extraEnds.map { ($0.textLen, $0.keyEnd - n, $0.price) })
                }
            }
            return true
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

        func processUpTo(_ target: Int, flushSpec: Bool) throws -> Bool {
            // If a mid-word pause left a boundary inside a word and more letters of that same word just arrived
            // (i.e. keys[lastB] != 32), roll back that incomplete boundary so the full word is decoded intact!
            while let lastB = boundaries.last, lastB > 0, lastB < target, keys[lastB] != 32 {
                if !specQueue.isEmpty && specQueue.last!.end >= lastB {
                    specQueue.removeAll(); specBase = -1
                }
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
                if flushSpec && !specQueue.isEmpty { try flushSpeculative(warmLast: false); return false }
                return !specQueue.isEmpty
            }

            let newWords = splitWords(from: processedEnd, to: target)
            if newWords.isEmpty {
                if flushSpec && !specQueue.isEmpty { try flushSpeculative(warmLast: false); return false }
                return !specQueue.isEmpty
            }

            for (idx, w) in newWords.enumerated() {
                let isLast = (idx == newWords.count - 1)
                let slice = Array(keys[w.start..<w.end])
                let curPos = boundaries.last ?? 0

                // Speculative clean-word batching!
                let canSpec = fixer.specMax > 0 && !(flushSpec && isLast) &&
                    (!specQueue.isEmpty || (beams[curPos] != nil && topShareAt(curPos) >= 0.96))
                if canSpec, let vocabId = fixer.cleanWordVocab[slice] {
                    if specQueue.isEmpty { specBase = curPos }
                    specQueue.append(SpecItem(start: w.start, end: w.end, vocabId: vocabId, bytes: slice))
                    if specQueue.count >= fixer.specMax {
                        try flushSpeculative(warmLast: !isLast)
                    } else if isLast {
                        return true // Deferred! 0 GPU!
                    }
                    continue
                }

                // Non-clean / typo / ambiguous -> flush buffered clean words FIRST (ALWAYS warmLast=true since w follows!)
                if !specQueue.isEmpty { try flushSpeculative(warmLast: true) }
                if beams[latestTarget] == nil {
                    try warmLatest(allowDefer: false)
                }
                try decodeOneWord(start: w.start, end: w.end, warmAfter: !isLast)
            }
            if flushSpec && !specQueue.isEmpty { try flushSpeculative(warmLast: false) }
            return false
        }

        private func flushSpeculative(warmLast: Bool) throws {
            guard !specQueue.isEmpty else { return }
            let queued = specQueue
            let basePos = specBase
            specQueue.removeAll(); specBase = -1

            if beams[basePos] == nil { try warmLatest(allowDefer: false) }
            guard let baseHyp = beams[basePos]?.first, let baseLine = baseHyp.line else {
                for (j, w) in queued.enumerated() { try decodeOneWord(start: w.start, end: w.end, warmAfter: warmLast || j < queued.count - 1) }
                return
            }

            // Ensure free sequence for chain
            pruneOldBoundaries(keep: 2)
            var flatTokens: [Int32] = []
            var itemStartTok: [Int] = []
            var itemEndTok: [Int] = []
            for sw in queued {
                itemStartTok.append(flatTokens.count)
                flatTokens += sw.allTokens
                itemEndTok.append(flatTokens.count)
            }
            var tokToItem = [Int](repeating: -1, count: flatTokens.count)
            for j in 1..<queued.count { tokToItem[itemStartTok[j]] = j }

            // Check word 0 FIRST on baseLine's already-cached logits!
            var rollbackIdx = -1
            if !queued[0].preVerified {
                let lp0 = baseLine.exactLogP(queued[0].vocabId)
                if lp0 < fixer.specMinLP {
                    rollbackIdx = 0; fixer.rb0LP += 1
                } else if cleanNeighborsCompete(wordSlice: queued[0].bytes, exactVocabId: queued[0].vocabId, exactLP: lp0,
                                                lookup: { baseLine.exactLogP($0) }) {
                    rollbackIdx = 0; fixer.rb0Neigh += 1
                }
            }
            if rollbackIdx == 0 {
                fixer.countSpecRollbacks += 1
                for (j, w) in queued.enumerated() {
                    try decodeOneWord(start: w.start, end: w.end, warmAfter: warmLast || j < queued.count - 1)
                }
                return
            }

            // Decode ALL tokens in ONE single GPU batch and verify non-preVerified words 1..<k directly from raw logits!
            var stepLPs = [Float](repeating: 0, count: queued.count)
            stepLPs[0] = queued[0].preVerified ? queued[0].wordLP : baseLine.exactLogP(queued[0].vocabId)
            for j in 1..<queued.count where queued[j].preVerified { stepLPs[j] = queued[j].wordLP }
            var failedItem = -1
            let (finalLine, _) = try fixer.decodeChainWithVerify(after: baseLine, tokens: flatTokens) { tokIdx, row, logZ in
                let j = tokToItem[tokIdx]
                if j < 0 { return true }
                let sw = queued[j]
                if sw.preVerified { return true }
                let lp = row[Int(sw.vocabId)] - logZ
                stepLPs[j] = lp
                if lp < fixer.specMinLP { fixer.rbKLP += 1; failedItem = j; return false }
                if cleanNeighborsCompete(wordSlice: sw.bytes, exactVocabId: sw.vocabId, exactLP: lp,
                                         lookup: { row[Int($0)] - logZ }) {
                    fixer.rbKNeigh += 1; failedItem = j; return false
                }
                return true
            }
            fixer.countSpecBatches += 1
            fixer.countSpecWords += queued.count

            var finalLineHold: Line? = finalLine
            let okCount = failedItem < 0 ? queued.count : failedItem

            var curText = baseHyp.text
            var curScore = baseHyp.score
            var curPrice = baseHyp.price
            var curEnds = baseHyp.ends
            var lastWordLP: Float = 0, lastWordCost: Float = 0

            for i in 0..<okCount {
                let sw = queued[i]
                let tBytes = (sw.preVerified && !sw.textBytes.isEmpty) ? sw.textBytes : sw.bytes
                let baseTextLen = curText.count
                if !curText.isEmpty && tBytes.first == 32 {
                    curEnds.append((baseTextLen, sw.start, curPrice))
                }
                for ee in sw.extraEnds {
                    curEnds.append((baseTextLen + ee.textLen, ee.keyEnd, curPrice + ee.price))
                }
                curText += tBytes
                curScore += stepLPs[i] - sw.wordCost
                curPrice += sw.wordCost
                lastWordLP = stepLPs[i]; lastWordCost = sw.wordCost
            }

            if failedItem < 0 {
                let endPos = queued.last!.end
                if queued.count >= 2 && fixer.store.free.count >= 3 {
                    let prevEnd = queued[queued.count - 2].end
                    let lastW = queued.last!
                    let lastBytes = (lastW.preVerified && !lastW.textBytes.isEmpty) ? lastW.textBytes : lastW.bytes
                    let prevTokEnd = itemEndTok[queued.count - 2]
                    let prevLine = try Line(fixer, after: finalLine, prefixLen: baseLine.length + Int32(prevTokEnd), newLength: baseLine.length + Int32(prevTokEnd))
                    fixer.captureLogits(llama_get_logits_ith(fixer.ctx, Int32(prevTokEnd - 1))!, into: prevLine)
                    let prevTLen = max(0, curText.count - lastBytes.count)
                    let prevWord = queued[queued.count - 2]
                    let prevHyp = Hyp(
                        text: Array(curText[..<prevTLen]), score: curScore - lastWordLP + lastWordCost, price: curPrice - lastWordCost,
                        wordCost: prevWord.wordCost, wordLP: stepLPs[queued.count - 2], keyEnd: prevEnd,
                        ends: curEnds.filter { $0.textLen < prevTLen }, line: prevLine
                    )
                    if !boundaries.contains(prevEnd) { boundaries.append(prevEnd); boundaries.sort() }
                    beams[prevEnd] = [prevHyp]
                }
                let finalHyp = Hyp(
                    text: curText, score: curScore, price: curPrice,
                    wordCost: lastWordCost, wordLP: lastWordLP, keyEnd: endPos,
                    ends: curEnds, line: finalLineHold
                )
                if !boundaries.contains(endPos) { boundaries.append(endPos); boundaries.sort() }
                beams[endPos] = [finalHyp]
                pruneOldBoundaries(keep: 2)
                latestTarget = endPos
                latestHyps = [finalHyp]
            } else {
                fixer.countSpecRollbacks += 1
                let okEnd = queued[okCount - 1].end
                let okTokEnd = itemEndTok[okCount - 1]
                let prefixLine = try Line(fixer, after: finalLine, prefixLen: baseLine.length + Int32(okTokEnd), newLength: baseLine.length + Int32(okTokEnd))
                fixer.captureLogits(llama_get_logits_ith(fixer.ctx, Int32(okTokEnd - 1))!, into: prefixLine)
                finalLineHold = nil
                let okHyp = Hyp(text: curText, score: curScore, price: curPrice, wordCost: lastWordCost, wordLP: lastWordLP,
                                keyEnd: okEnd, ends: curEnds, line: prefixLine)
                if !boundaries.contains(okEnd) { boundaries.append(okEnd); boundaries.sort() }
                beams[okEnd] = [okHyp]
                pruneOldBoundaries(keep: 2)
                latestTarget = okEnd
                latestHyps = [okHyp]
                for j in failedItem..<queued.count {
                    let w = queued[j]
                    try decodeOneWord(start: w.start, end: w.end, warmAfter: warmLast || j < queued.count - 1)
                }
            }
        }

        /// Check if any 1-edit single-token keyboard neighbor of clean word `wordSlice` competes!
        /// Mathematically impossible for a near=4.0 edit to beat exactLP >= -3.5!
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

        private func decodeOneWord(start: Int, end: Int, warmAfter: Bool) throws {
            let slice = Array(keys[start..<end])
            let prevBeam = beams[start] ?? latestHyps
            guard !prevBeam.isEmpty else { return }
            let needSpace = slice.first == 32

            let wordCands = fixer.candidatesForWord(slice, needLeadSpace: needSpace)

            // 1. Score ALL 1-token candidates across ALL parent hyps in 0.005 ms on CPU (ZERO GPU!)
            var scored: [Hyp] = []
            var multiReqs: [(parent: Hyp, pLine: Line, cand: PhraseCand, isCross: Bool, keyStart: Int)] = []
            var bestScore: Float = -.infinity

            // Strip core/punct once for Context-Hot Top-K Gemma recall!
            var ciHot = 0; while ciHot < slice.count && slice[ciHot] == 32 { ciHot += 1 }
            var cjHot = slice.count; while cjHot > ciHot && KB.isTrailPunct(slice[cjHot - 1]) { cjHot -= 1 }
            let hotCore = Array(slice[ciHot..<cjHot]).map(KB.lower)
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
                // Context-Hot Top-K Gemma Recall: check ~100 hot contextual tokens missed by unigram pruning! (0.02 ms CPU, 0 GPU!)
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

            // 2. Check if we need Cross-Space 2-word candidates (ONLY if prev or curr is suspicious!)
            //    Common 1-2 letter English words in cleanWordVocab ("to", "in", "of", "it", "is", "on", "we", "me", "i", "a"...) count as clean when wordLP >= -6.5!
            let best1 = scored.max { $0.score < $1.score }
            let currCoreLen = slice.count - (needSpace ? 1 : 0)
            let currIsCommon = currCoreLen >= 3 || fixer.cleanWordVocab[needSpace ? slice : ([32] + slice)] != nil
            let currClean = best1 != nil && best1!.wordCost == 0 && currIsCommon && best1!.wordLP >= (currCoreLen >= 3 ? -9.5 : -6.5)
            // Slam-dunk 1-token typo (e.g. "teh" -> " the"): wordLP - wordCost >= -6.5 and leads #2 by >= 2.5 nats!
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

            // Always check O(1) exact 1-word merge across prev+curr ("to day" -> "today", "some thing" -> "something", "with out" -> "without", "in to" -> "into") — 0 GPU!
            if boundaries.count >= 2 {
                let prev2Start = boundaries[boundaries.count - 2]
                if prev2Start < start, let prev2Beam = beams[prev2Start], !prev2Beam.isEmpty {
                    let prevRaw = Array(keys[prev2Start..<start])
                    var pi = 0; while pi < prevRaw.count && prevRaw[pi] == 32 { pi += 1 }
                    var ci = 0; while ci < slice.count && slice[ci] == 32 { ci += 1 }
                    var cj = slice.count; while cj > ci && KB.isTrailPunct(slice[cj - 1]) { cj -= 1 }
                    let w1 = Array(prevRaw[pi...]).map(KB.lower)
                    let w2 = Array(slice[ci..<cj]).map(KB.lower)
                    let punct = Array(slice[cj...])
                    if !w1.isEmpty && !w2.isEmpty && punct.isEmpty, let eIdx = fixer.lexByWord[w1 + w2] {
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
                    let crossNeedSpace = prevRaw.first == 32
                    let crossCands = fixer.candidatesForCrossSpace(prevRaw: prevRaw, currRaw: slice, needLeadSpace: crossNeedSpace)
                    if !crossCands.isEmpty {
                        fixer.countCrossSpace += 1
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

            // 3. Filter & score multi-token word candidates AND cross-space candidates separately (so cross-space NEVER starves contractions/OOVs!)
            //    in ONE FUSED SCORE-AND-WARM TREE BATCH (also warming the top 3 1-token candidates in the SAME GPU pass)!
            if !multiReqs.isEmpty && !((currClean && (best1?.wordLP ?? -99) >= -7.0 || currSlamDunk) && prevClean) {
                var keptWord: [(parent: Hyp, pLine: Line, cand: PhraseCand, isCross: Bool, keyStart: Int, ub: Float)] = []
                var keptCross: [(parent: Hyp, pLine: Line, cand: PhraseCand, isCross: Bool, keyStart: Int, ub: Float)] = []
                for req in multiReqs {
                    let lp0 = req.pLine.exactLogP(req.cand.tokens[0])
                    let ub = req.parent.score + lp0 + req.cand.tailPrior - req.cand.cost
                    let keepExact = req.cand.isExact && (req.parent.price == 0 || (fixer.verifier != nil && req.parent === prevBeam.first))
                    if keepExact || ub > bestScore - fixer.margin {
                        if req.isCross { keptCross.append((req.parent, req.pLine, req.cand, true, req.keyStart, ub)) }
                        else { keptWord.append((req.parent, req.pLine, req.cand, false, req.keyStart, ub)) }
                    }
                }
                keptWord.sort {
                    let ea = ($0.cand.isExact && ($0.parent.price == 0 || (fixer.verifier != nil && $0.parent === prevBeam.first)))
                    let eb = ($1.cand.isExact && ($1.parent.price == 0 || (fixer.verifier != nil && $1.parent === prevBeam.first)))
                    if ea != eb { return ea }
                    return $0.ub > $1.ub
                }
                keptCross.sort { $0.ub > $1.ub }
                var toEval: [(parent: Hyp, pLine: Line, cand: PhraseCand, isCross: Bool, keyStart: Int, ub: Float)] = []
                var tokBudget = fixer.maxTreeToks
                var wi = 0, ci = 0
                let wLim = min(keptWord.count, fixer.maxTreeCands), cLim = min(keptCross.count, min(6, fixer.maxTreeCands))
                while wi < wLim || ci < cLim {
                    if wi < wLim {
                        let item = keptWord[wi]; wi += 1
                        let nt = max(1, item.cand.tokens.count - 1)
                        let isEx = item.cand.isExact && item.parent.price == 0
                        if isEx || toEval.isEmpty || nt <= tokBudget {
                            toEval.append(item); tokBudget -= nt
                        }
                    }
                    if ci < cLim && tokBudget > 0 {
                        let item = keptCross[ci]; ci += 1
                        let nt = max(1, item.cand.tokens.count - 1)
                        if toEval.isEmpty || nt <= tokBudget {
                            toEval.append(item); tokBudget -= nt
                        }
                    }
                    if tokBudget <= 0 && !toEval.isEmpty { break }
                }
                if !toEval.isEmpty {
                    fixer.countTreeBatch += 1
                    // Also pick top 2 unique-text 1-token candidates to warm in the EXACT SAME GPU pass!
                    var warm1Hyps: [Hyp] = []
                    var seenW1 = Set<[UInt8]>()
                    for h in scored.sorted(by: { $0.score > $1.score }) {
                        if h.line == nil, h.parent != nil, h.pendingToks.count == 1,
                           (h.score >= bestScore - fixer.margin || h.price == 0),
                           seenW1.insert(h.text).inserted {
                            warm1Hyps.append(h)
                            if warm1Hyps.count >= 2 { break }
                        }
                    }
                    let mReqs = toEval.map { ($0.pLine, $0.cand.tokens, $0.parent.score - $0.cand.cost, $0.cand.isExact && $0.parent.price == 0) }
                    let w1Reqs = warm1Hyps.map { ($0.parent!, $0.pendingToks[0], $0.score, $0.price == 0) }
                    let (lps, mLines, w1Lines) = try fixer.scoreAndWarmTreeBatch(multiReqs: mReqs, warm1Reqs: w1Reqs, initialBest: bestScore)
                    for (i, h) in warm1Hyps.enumerated() {
                        if let l = w1Lines[i] {
                            h.line = l; h.parent = nil; h.pendingToks = []
                        }
                    }
                    for (i, item) in toEval.enumerated() {
                        let lp = lps[i]
                        let sc = item.parent.score + lp - item.cand.cost
                        if sc > bestScore { bestScore = sc }
                        let disp = item.cand.displayBytes
                        let ended = disp.first == 32 && !item.parent.text.isEmpty
                        var newEnds = ended ? item.parent.ends + [(item.parent.text.count, item.keyStart, item.parent.price)] : item.parent.ends
                        // For cross-space 2-word phrases, also record the boundary after word 0 so advanceSettled never fails!
                        if item.isCross && item.cand.words.count == 2 {
                            let lead = disp.first == 32 ? 1 : 0
                            let midTextLen = item.parent.text.count + lead + item.cand.words[0].count
                            newEnds.append((midTextLen, start, item.parent.price + item.cand.cost * 0.5))
                        }
                        let warmedLine = mLines[i]
                        scored.append(Hyp(
                            text: item.parent.text + disp, score: sc, price: item.parent.price + item.cand.cost,
                            wordCost: item.cand.cost, wordLP: lp, keyEnd: end,
                            ends: newEnds,
                            pendingToks: warmedLine == nil ? item.cand.tokens : [],
                            parent: warmedLine == nil ? item.pLine : nil,
                            line: warmedLine
                        ))
                    }
                } else {
                    fixer.count1TokOnly += 1
                }
            } else {
                fixer.count1TokOnly += 1
            }

            // Prune to top `beam` within `margin` (always keeping exact price == 0, and current-word exact if GemmaVerifier attached!)
            let topScore = scored.map(\.score).max() ?? -.infinity
            var texts = Set<[UInt8]>(), pruned: [Hyp] = []
            for h in scored.sorted(by: { $0.score > $1.score }) {
                let keepLineExact = h.price == 0 && !pruned.contains(where: { $0.price == 0 })
                let keepWordExact = fixer.verifier != nil && h.wordCost == 0 && !pruned.contains(where: { $0.wordCost == 0 })
                let keep = (h.score > topScore - fixer.margin && pruned.count < fixer.beam) || keepLineExact || keepWordExact
                guard keep else { continue }
                if texts.insert(h.text).inserted { pruned.append(h) }
            }

            // Optional Single-Batch Gemma Verification (Hybrid 135M Draft + Gemma Verify)!
            // Factors out the longest common word-boundary prefix so Gemma reuses KV incrementally
            // and scores ONLY the differing suffix (usually 1 single token = 0 extra GPU calls!).
            if let verifier = fixer.verifier, pruned.count >= 2, let top = pruned.first {
                let topShare = 1.0 / pruned.reduce(Float(0)) { $0 + exp($1.score - top.score) }
                let sliceLow = slice.map(KB.lower)
                let isCleanVocab = fixer.cleanWordVocab[sliceLow] != nil || fixer.cleanWordVocab[[32] + sliceLow] != nil
                let shouldVerify = (top.wordCost > 0) || (topShare < fixer.verifyShare) ||
                    (top.wordCost == 0 && top.wordLP < -9.0) || !isCleanVocab
                if !shouldVerify {
                    verifier.skipCleanCalls += 1
                } else {
                    var toCheck = Array(pruned.prefix(5))
                    if !toCheck.contains(where: { $0.wordCost == 0 }), let ex = pruned.first(where: { $0.wordCost == 0 }) {
                        toCheck.append(ex)
                    }
                    // Longest common byte prefix across `toCheck`, backed up to a clean word boundary (before ' ' or 0)!
                    var cpLen = toCheck[0].text.count
                    for h in toCheck.dropFirst() {
                        let m = min(cpLen, h.text.count)
                        var k = 0
                        while k < m && toCheck[0].text[k] == h.text[k] { k += 1 }
                        cpLen = k
                    }
                    if cpLen > 0 {
                        let allAtBoundary = toCheck.allSatisfy { cpLen == $0.text.count || $0.text[cpLen] == 32 }
                        if !allAtBoundary {
                            cpLen -= 1
                            while cpLen > 0 && toCheck[0].text[cpLen] != 32 { cpLen -= 1 }
                        }
                    }
                    let baseCtx = fixer.root?.context ?? ""
                    let prefixStr = cpLen > 0 ? String(decoding: toCheck[0].text[..<cpLen], as: UTF8.self) : ""
                    let suffixes = toCheck.map { Array($0.text[cpLen...]) }
                    if let gLPs = verifier.scoreCandidates(suffixes, after: baseCtx + prefixStr) {
                        let gTotals = zip(gLPs, toCheck).map { $0 - $1.price }
                        if let gBest = gTotals.max(), gBest.isFinite {
                            let oldBest = toCheck.map(\.score).max() ?? 0
                            let gWorst = gTotals.min() ?? gBest
                            let oldWinnerText = pruned[0].text
                            let oldWinnerCost = pruned[0].wordCost
                            let checkedSet = Set(toCheck.map { ObjectIdentifier($0) })
                            for (i, h) in toCheck.enumerated() {
                                h.score = oldBest + (gTotals[i] - gBest)
                            }
                            for h in pruned where !checkedSet.contains(ObjectIdentifier(h)) {
                                h.score = min(h.score, oldBest + (gWorst - gBest) - 1.0)
                            }
                            pruned.sort { $0.score > $1.score }
                            if pruned[0].text != oldWinnerText {
                                verifier.reranks += 1
                                if pruned[0].wordCost == 0 && oldWinnerCost > 0 { verifier.vetoes += 1 }
                            }
                        }
                    }
                }
            }

            latestTarget = end
            latestHyps = pruned
            if warmAfter { try warmLatest(allowDefer: false) }
        }

        /// Phase 2 (after emitting fix!): warm surviving beam hypotheses in ONE batch — OR defer if confident winner!
        func warmLatest(allowDefer: Bool) throws {
            let end = latestTarget
            guard !latestHyps.isEmpty, beams[end] == nil else { return }

            // Deferred Winner Pipelining (1-token AND multi-token winners!): fuse warming into the NEXT word's batch!
            if allowDefer && fixer.deferWinner && fixer.specMax > 0 && specQueue.isEmpty,
               let top = latestHyps.first, top.line == nil,
               top.pendingToks.count >= 1 && top.pendingToks.count <= 4,
               let basePos = boundaries.last, let baseHyp = beams[basePos]?.first, let baseLine = baseHyp.line,
               top.parent === baseLine, top.keyEnd == end, end > basePos, end <= keys.count {
                let sumW = latestHyps.reduce(Float(0)) { $0 + exp($1.score - top.score) }
                if (1.0 / sumW) >= 0.92 && top.text.count >= baseHyp.text.count {
                    let baseTLen = baseHyp.text.count
                    let basePrice = baseHyp.price
                    let extraEnds = top.ends.filter { $0.textLen > baseTLen }.map { ($0.textLen - baseTLen, $0.keyEnd, $0.price - basePrice) }
                    specBase = basePos
                    specQueue.append(SpecItem(
                        start: basePos, end: end, vocabId: top.pendingToks[0],
                        extraTokens: Array(top.pendingToks.dropFirst()),
                        bytes: Array(keys[basePos..<end]),
                        preVerified: true, textBytes: Array(top.text[baseTLen...]),
                        wordCost: top.wordCost, wordLP: top.wordLP, extraEnds: extraEnds
                    ))
                    return
                }
            }

            // Keep ONLY last 1 boundary (so prev2 is retained for cross-space, using <= 2 seqs)
            pruneOldBoundaries(keep: 1)
            let topSc = latestHyps.first?.score ?? -.infinity
            let topAlreadyWarmed = latestHyps.first?.line != nil
            // If Fused Score-and-Warm already warmed the top winner, ONLY run a warm GPU decode if a strong runner-up (>= 3%) was missed!
            let warmBar: Float = topAlreadyWarmed ? (topSc - 3.5) : (topSc - 4.5)
            let fresh = latestHyps.filter {
                $0.line == nil && !$0.pendingToks.isEmpty &&
                ($0.score >= warmBar || (!topAlreadyWarmed && $0.price == 0 && $0.score >= topSc - fixer.margin))
            }
            if !fresh.isEmpty {
                // Warm at most 4 surviving beam hypotheses in ONE batch!
                let cap = min(fresh.count, min(4, max(1, fixer.store.free.count)))
                let slice = Array(fresh.prefix(cap))
                var totalToks = 0
                var assigned: [(hyp: Hyp, line: Line, lastBatchIdx: Int)] = []
                for h in slice {
                    guard let pLine = h.parent else { continue }
                    let nT = h.pendingToks.count
                    if totalToks + nT > fixer.maxBatch { break }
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
                    let t0 = nowNs()
                    guard llama_decode(fixer.ctx, fixer.batch) == 0 else { fixer.totalDecodeErr += 1; throw Failed() }
                    guard llama_get_logits_ith(fixer.ctx, Int32(assigned[0].lastBatchIdx)) != nil else { throw Failed() }
                    let t1 = nowNs()
                    fixer.nsDecodeSync += t1 - t0; fixer.totalDecodes += 1; fixer.totalDecodedTokens += totalToks
                    fixer.batchHist[totalToks, default: 0] += 1
                    for a in assigned {
                        fixer.captureLogits(llama_get_logits_ith(fixer.ctx, Int32(a.lastBatchIdx))!, into: a.line)
                        a.hyp.pendingToks = []
                    }
                }
            }
            let warmed = latestHyps.filter { $0.line != nil }
            if !warmed.isEmpty {
                beams[end] = warmed
                if !boundaries.contains(end) { boundaries.append(end); boundaries.sort() }
                latestHyps = warmed
                // Trim older boundary to top-2 hyps to save KV seqs!
                if boundaries.count >= 2 {
                    let prevB = boundaries[boundaries.count - 2]
                    if let arr = beams[prevB], arr.count > 2 { beams[prevB] = Array(arr.prefix(2)) }
                }
            }
        }

        private func pruneOldBoundaries(keep: Int) {
            while boundaries.count > keep {
                let drop = boundaries.removeFirst()
                beams.removeValue(forKey: drop)
            }
        }

        // MARK: Decision Queries

        func ends(at target: Int, whole: Bool) -> [(text: String, keys: Int, share: Float, typedMass: Float)] {
            let all = (target == latestTarget) ? latestHyps : (beams[target] ?? [])
            guard let top = all.first else { return [] }
            let weights = all.map { exp($0.score - top.score) }
            let sum = weights.reduce(0, +)
            let texts = all.map { KB.plain($0.text) }
            return ((whole ? [(textLen: top.text.count, keyEnd: target, price: top.price)] : []) + top.ends.reversed()).map { end in
                let start = KB.plain(top.text[..<end.textLen])
                let agree = zip(texts, weights).filter { $0.0.starts(with: start) && ($0.0.count == start.count || $0.0[start.count] == 32) }.map(\.1).reduce(0, +)
                let typedPrefix = KB.plain(keys[..<min(keys.count, end.keyEnd)])
                let typedAgree = zip(texts, weights).filter { $0.0.starts(with: typedPrefix) && ($0.0.count == typedPrefix.count || $0.0[typedPrefix.count] == 32) }.map(\.1).reduce(0, +)
                return (String(decoding: top.text[..<end.textLen], as: UTF8.self), end.keyEnd, agree / sum, typedAgree / sum)
            }
        }

        func settled(at target: Int, whole: Bool) -> (text: String, keys: Int)? {
            ends(at: target, whole: whole).enumerated().first { $0 >= fixer.least && $1.share >= fixer.share || $0 == fixer.most }.map { ($1.text, $1.keys) }
        }

        func likely(at target: Int) -> (text: String, keys: Int)? {
            let atSpace = target < keys.count && keys[target] == 32
            let whole = atSpace || (target == keys.count && keys.last == 32)
            let list = ends(at: target, whole: whole)
            let prefixPick = list.first { item in
                let boundaryOK = (item.keys == keys.count) || (item.keys < keys.count && keys[item.keys] == 32)
                guard boundaryOK else { return false }
                if item.share >= fixer.enough { return true }
                if fixer.typoTypedMassCap > 0 && item.typedMass <= fixer.typoTypedMassCap && item.share >= fixer.minTypoLikelyShare { return true }
                return false
            }.map { ($0.text, $0.keys) }

            if !fixer.perWordLikely || (prefixPick != nil && prefixPick!.1 == target) { return prefixPick }
            let all = (target == latestTarget) ? latestHyps : (beams[target] ?? [])
            guard whole, let top = all.first, all.count > 1,
                  (target == keys.count || (target < keys.count && keys[target] == 32)) else { return prefixPick }
            let weights = all.map { exp($0.score - top.score) }
            let sum = weights.reduce(0, +)
            let topBounds = top.ends.map { ($0.textLen, $0.keyEnd) } + [(top.text.count, target)]
            let allWords = all.map { String(decoding: $0.text, as: UTF8.self).split(separator: " ").map { Fix.bare(String($0)) } }
            let topWords = allWords[0]
            guard topBounds.count == topWords.count, !topWords.isEmpty else { return prefixPick }

            var out: [UInt8] = [], prevT = 0, prevK = 0, anyReplaced = false
            for (wi, (tEnd, kEnd)) in topBounds.enumerated() {
                guard kEnd >= prevK && kEnd <= keys.count && tEnd >= prevT && tEnd <= top.text.count else { return prefixPick }
                let wantBare = topWords[wi]
                var agree: Float = 0, typedAgree: Float = 0
                let typedSlice = Array(keys[prevK..<kEnd])
                let typedBare = Fix.bare(String(decoding: typedSlice, as: UTF8.self))
                for (hi, hWords) in allWords.enumerated() {
                    let hw: String? = (hWords.count == topWords.count) ? hWords[wi] :
                        (hWords.count > topWords.count - 1 - wi ? hWords[hWords.count - (topWords.count - wi)] : nil)
                    if hw == wantBare { agree += weights[hi] }
                    if hw == typedBare { typedAgree += weights[hi] }
                }
                let wShare = agree / sum, wTyped = typedAgree / sum
                let okWord = (wShare >= fixer.enough) ||
                             (fixer.typoTypedMassCap > 0 && wTyped <= fixer.typoTypedMassCap && wShare >= fixer.minTypoLikelyShare)
                if okWord {
                    out += top.text[prevT..<tEnd]
                    if wantBare != typedBare { anyReplaced = true }
                } else {
                    out += typedSlice
                }
                prevT = tEnd; prevK = kEnd
            }
            return anyReplaced ? (String(decoding: out, as: UTF8.self), target) : prefixPick
        }

        func ending(at target: Int, whole: Bool) -> (text: String, keys: Int)? {
            ends(at: target, whole: whole).first.map { ($0.text, $0.keys) }
        }
    }
}

// MARK: Benchmark Harness

struct Key { var char: UInt8, ms: Float }
func string(_ keys: [Key]) -> String { String(decoding: keys.map(\.char), as: UTF8.self) }
func words(_ s: String) -> [String] { s.lowercased().split(separator: " ").map { $0.filter { $0.isLetter || $0.isNumber } }.filter { !$0.isEmpty } }
func wrong(_ got: String, _ want: String) -> Int {
    let a = words(got), b = words(want); var row = Array(0...b.count)
    for i in 0..<a.count { var d = row[0]; row[0] = i + 1; for k in 0..<b.count { let u = row[k + 1]; row[k + 1] = min(u + 1, row[k] + 1, d + (a[i] == b[k] ? 0 : 1)); d = u } }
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
            word += run.was.count; stands += run.now.map { ($0, run.changed) }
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
    var round: String?; var meant: String?; var context: String; var keys: [[Float]]
    var pressed: [Key] { keys.map { Key(char: UInt8($0[0]), ms: $0[1]) } }
}
struct Random { var s: UInt64
    mutating func next() -> UInt64 { s &+= 0x9E3779B97F4A7C15; var z = s; z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB; return z ^ (z >> 31) }
    mutating func unit() -> Float { Float(next() >> 40) / Float(1 << 24) }
    mutating func gauss() -> Float { sqrt(-2 * log(max(unit(), 1e-9))) * cos(2 * .pi * unit()) }
}
struct Level { var name: String, gap: Float, jitter: Float, slip: Float }
let simLevels = [Level(name: "clean", gap: 100, jitter: 0, slip: 0),
                 Level(name: "fast", gap: 100, jitter: 35, slip: 0.03),
                 Level(name: "sloppy", gap: 80, jitter: 40, slip: 0.06),
                 Level(name: "wild", gap: 60, jitter: 45, slip: 0.10)]
func garble(_ text: String, _ level: Level, _ r: inout Random) -> [Key] {
    var keys: [Key] = [], t: Float = 0
    for c in text.utf8.map(KB.lower) {
        let at = t + level.jitter * r.gauss(); t += level.gap
        let dice = r.unit()
        if dice < level.slip * 0.3 { continue }
        let hit = r.unit() < 0.2 ? KB.farFlat : KB.nearFlat
        let beside = (0..<128).map(UInt8.init).filter { hit[Int(c) * 128 + Int($0)] != 0 }
        if dice < level.slip * 0.75, !beside.isEmpty { keys.append(Key(char: beside[Int(r.next() % UInt64(beside.count))], ms: at)); continue }
        keys.append(Key(char: c, ms: at))
        if dice > 1 - level.slip * 0.25 { keys.append(Key(char: beside.isEmpty ? c : beside[Int(r.next() % UInt64(beside.count))], ms: at + 40 * r.gauss())) }
    }
    keys.sort { $0.ms < $1.ms }
    return keys
}

@main
struct ArchXMain {
    static func main() throws {
        var args = Array(CommandLine.arguments.dropFirst())
        let modelPath = args.removeFirst()
        var opt: [String: String] = [:], files: [String] = []
        for a in args {
            if a.contains("=") { let p = a.split(separator: "=", maxSplits: 1); opt[String(p[0])] = String(p[1]) }
            else { files.append(a) }
        }
        func optInt(_ k: String, _ d: Int) -> Int { opt[k].flatMap(Int.init) ?? d }
        func optFloat(_ k: String, _ d: Float) -> Float { opt[k].flatMap(Float.init) ?? d }
        func optBool(_ k: String, _ d: Bool) -> Bool { opt[k].map { $0 == "1" || $0 == "yes" || $0 == "true" } ?? d }

        llama_log_set({ _, _, _ in }, nil)
        llama_backend_init()
        var mp = llama_model_default_params(); mp.n_gpu_layers = -1
        let model = llama_model_load_from_file(modelPath, mp)!
        let m1 = memSnap()

        let verifyPath = opt["verify"]
        var verifyModel: OpaquePointer? = nil
        var verifier: GemmaVerifier? = nil
        var mVerify = m1
        if let vp = verifyPath {
            verifyModel = llama_model_load_from_file(vp, mp)!
            mVerify = memSnap()
            verifier = GemmaVerifier(model: verifyModel!, nCtx: UInt32(optInt("vnctx", 640)), nBatch: 384,
                                     nUbatch: 32, sequences: Int32(optInt("vseqs", 8)), nOutputsMax: 24, q8KV: optBool("q8kv", true))!
        }

        let seqs = Int32(optInt("seqs", 16))
        let nCtx = UInt32(optInt("nctx", 640))
        let nUbatch = UInt32(optInt("ubatch", 32))
        let nOut = UInt32(optInt("nout", 24))
        let q8KV = optBool("q8kv", true)
        let useSysDict = optBool("sysdict", false)
        let simLimit = optInt("n", 50)
        let wantedLevels = opt["levels"]?.split(separator: ",").map(String.init)
        let showErrs = optInt("show", 0)
        let diagMode = optBool("diag", false)

        let tInit0 = nowNs()
        var fixer: ArchXFixer! = ArchXFixer(model: model, nCtx: nCtx, nBatch: 384, nUbatch: nUbatch, sequences: seqs,
                                            nOutputsMax: nOut, q8KV: q8KV, useSysDict: useSysDict, verifier: verifier)!
        let initMs = Double(nowNs() - tInit0) / 1e6
        fixer.beam = optInt("beam", 4)
        fixer.margin = optFloat("margin", 6)
        fixer.share = optFloat("sure", 0.9)
        fixer.enough = optFloat("likely", 0.8)
        fixer.specMax = optInt("spec", 6)
        fixer.specMinLP = optFloat("speclp", -11.5)
        fixer.deferWinner = optBool("defer", true)
        fixer.perWordLikely = optBool("perword", false)
        fixer.typoTypedMassCap = optFloat("typocap", 0.0)
        fixer.minTypoLikelyShare = optFloat("typoshare", 0.55)
        fixer.maxSingleCands = optInt("maxc", 32)
        fixer.maxTreeCands = optInt("maxt", 8)
        fixer.maxTreeToks = optInt("maxtt", 12)
        fixer.verifyShare = optFloat("vshare", 0.90)
        let m2 = memSnap()

        let baseMem = verifyModel != nil ? mVerify : m1
        print(String(format: "MEM after_model: fp=%.1f metal=%.1f MB | after_fixer: fp=%.1f metal=%.1f MB (delta_fp=+%.1f delta_metal=+%.1f) | init=%.0f ms",
                     baseMem.footprintMB, baseMem.metalMB, m2.footprintMB, m2.metalMB,
                     m2.footprintMB - baseMem.footprintMB, m2.metalMB - baseMem.metalMB, initMs))
        if verifyModel != nil {
            print(String(format: "MEM_HYBRID draft_model: fp=%.1f metal=%.1f MB | +verify_model: fp=%.1f metal=%.1f MB | total_over_gemma: fp=+%.1f metal=+%.1f MB",
                         m1.footprintMB, m1.metalMB, mVerify.footprintMB, mVerify.metalMB,
                         m2.footprintMB - (mVerify.footprintMB - m1.footprintMB), m2.metalMB - (mVerify.metalMB - m1.metalMB)))
        }
        print("CFG seqs=\(seqs) nctx=\(nCtx) nout=\(nOut) q8kv=\(q8KV) beam=\(fixer.beam) spec=\(fixer.specMax) defer=\(fixer.deferWinner) perword=\(fixer.perWordLikely) typocap=\(fixer.typoTypedMassCap) lex=\(fixer.lexEntries.count) clean=\(fixer.cleanWordVocab.count)")

        let cpu0 = cpuSeconds(), wall0 = nowNs()
        var grandWrong = 0, grandWords = 0, grandReads = 0, grandSwaps = 0, grandRevised = 0, grandFlashes = 0, grandAfresh = 0
        var grandFirst: [Float] = [], grandLast: [Float] = [], grandEmitMs: [Double] = [], grandTotalMs: [Double] = []
        var totalKeys = 0

        for path in files {
            let isJsonl = path.hasSuffix(".jsonl")
            let rawLines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map(String.init)
            var groups: [(name: String, lines: [(meant: String, context: String, keys: [Key])])] = []
            if isJsonl {
                let real = try rawLines.map { try JSONDecoder().decode(Typed.self, from: Data($0.utf8)) }
                let rounds = real.reduce(into: [String]()) { if !$0.contains($1.round!) { $0.append($1.round!) } }
                for round in rounds where wantedLevels?.contains(round) ?? true {
                    groups.append((round, real.filter { $0.round == round }.map { ($0.meant!, $0.context, $0.pressed) }))
                }
            } else {
                let rows = rawLines.prefix(simLimit).map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
                for lvl in simLevels where wantedLevels?.contains(lvl.name) ?? true {
                    var items: [(String, String, [Key])] = []
                    for (i, row) in rows.enumerated() {
                        var r = Random(s: UInt64(i) &* 1_000_003 &+ 17)
                        let ctx = row[1].replacingOccurrences(of: "\\n", with: "\n")
                        items.append((row[2], ctx, garble(row[2], lvl, &r)))
                    }
                    groups.append((lvl.name, items))
                }
            }

            for (round, lines) in groups {
                var total = 0, atEnd = 0, perfect = 0
                var emitMs: [Double] = [], totalReadMs: [Double] = []
                var swaps = 0, first: [Float] = [], last: [Float] = [], revised = 0, flashes = 0, afresh = 0
                let d0 = fixer.totalDecodes, tok0 = fixer.totalDecodedTokens

                for (lineIdx, line) in lines.enumerated() {
                    let truth = line.meant, keys = line.keys, want = words(truth)
                    total += want.count; totalKeys += keys.count
                    let before = line.context + "\n"
                    let starts0 = fixer.starts
                    _ = fixer.step([], after: before, flushSpec: true, leaveTrailingSpace: false)
                    var fixed = "", free = keys.first?.ms ?? 0, done = Done(""), screen = Screen()
                    var k = 0

                    while k < keys.count {
                        free = max(free, keys[k].ms)
                        var to = k + 1
                        while to < keys.count, keys[to].ms <= free { to += 1 }
                        let all = string(Array(keys[..<to]))
                        fixed += all.dropFirst(k)
                        screen.show(fixed, over: all, at: free)

                        let pause = keys[to - 1].ms + 500
                        let isPause = to == keys.count || keys[to].ms > max(free, pause)
                        let hasSpace = keys[k..<to].contains { $0.char == 32 }

                        func put(_ fix: Fix?, at: Float) {
                            guard let fix else { return }
                            fixed = fixed.dropLast(fix.old.count) + fix.new
                            done.settle(fix.settles)
                            screen.show(fixed, over: all, at: at)
                        }

                        func runRead(isEnding: Bool, emitAt: Float?) {
                            guard let fline = done.line(fixed) else { return }
                            var typedBytes = Array(fline.typed.utf8)
                            let lastByte = typedBytes.last ?? 32
                            let endedOnDelim = !KB.isLetter(KB.lower(lastByte)) && !KB.isDigit(lastByte) && lastByte != 39
                            // On a mid-line 500 ms pause inside a half-typed word, trim to the last completed word so we never chop a word in half!
                            if isEnding && to < keys.count && !endedOnDelim {
                                if let lastSp = typedBytes.lastIndex(of: 32) {
                                    typedBytes = Array(typedBytes[...lastSp])
                                } else {
                                    return
                                }
                            }
                            let t0 = nowNs()
                            let (tgt, deferred, ok) = fixer.step(typedBytes, after: before + fline.context,
                                                                 flushSpec: isEnding, leaveTrailingSpace: !isEnding || (to < keys.count && !endedOnDelim))
                            let tEmit = nowNs()
                            guard ok else { return }
                            if deferred {
                                let dt = Double(tEmit - t0) / 1e6
                                emitMs.append(dt); totalReadMs.append(dt); free += Float(dt)
                                return
                            }
                            let whole = (to == keys.count) || (tgt < typedBytes.count && typedBytes[tgt] == 32) || endedOnDelim
                            func reading(_ end: (text: String, keys: Int)?) -> Fix.Reading? { end.map { .init(text: $0.text, keys: $0.keys) } }
                            let ans = Fix.Answer(
                                settled: reading(fixer.settled(at: tgt, whole: whole)),
                                likely: reading(fixer.likely(at: tgt)),
                                ending: reading(fixer.ending(at: tgt, whole: whole))
                            )
                            let dtEmit = Double(tEmit - t0) / 1e6
                            emitMs.append(dtEmit)
                            let swapTime = emitAt ?? (free + Float(dtEmit))
                            if isEnding { put(fline.ending(ans), at: swapTime) } else { put(fline.ready(ans), at: swapTime) }
                            if !isEnding || to < keys.count { fixer.warm() }
                            let tDone = nowNs()
                            let dtTotal = Double(tDone - t0) / 1e6
                            totalReadMs.append(dtTotal)
                            free += Float(dtTotal)
                        }

                        if hasSpace || isPause {
                            if !isPause {
                                runRead(isEnding: false, emitAt: nil)
                            } else {
                                if hasSpace { runRead(isEnding: false, emitAt: nil) }
                                let endAt = to == keys.count ? free : max(free, pause)
                                runRead(isEnding: true, emitAt: endAt)
                            }
                        }
                        k = to
                    }

                    afresh += max(0, fixer.starts - starts0 - 1)
                    let seen = screen.tally(keys)
                    first += seen.first; last += seen.last; revised += screen.revised; flashes += seen.flashes; swaps += screen.swaps
                    let end = wrong(fixed, truth)
                    atEnd += end; perfect += end == 0 ? 1 : 0
                    if diagMode {
                        // ZERO-PRIVACY aggregate breakdown per line!
                        let tw = words(string(keys)), fw = words(fixed), mw = words(truth)
                        let af = max(0, fixer.starts - starts0 - 1)
                        var shapes: [String] = []
                        var inLexMiss = 0, notInLexMiss = 0, inCandsMiss = 0, notInCandsMiss = 0
                        for run in Fix.align(fw, mw) where run.changed {
                            shapes.append("\(run.was.count)->\(run.now.count)")
                            if run.was.count == 1 && run.now.count == 1 {
                                let mb = Array(run.now[0].utf8)
                                if fixer.lexByWord[mb] != nil { inLexMiss += 1 } else { notInLexMiss += 1 }
                                let cands = fixer.generateSingleWord(Array(run.was[0].utf8), maxOut: 32, maxCostCap: 11.0, includeExact: true)
                                if cands.contains(where: { $0.textBytes == mb }) { inCandsMiss += 1 } else { notInCandsMiss += 1 }
                            }
                        }
                        print(String(format: "  DIAG %s[%d]: wrong=%2d/%2d (fw=%d mw=%d tw=%d) afresh=%d | 1to1(inLex=%d noLex=%d inC=%d noC=%d) | shapes=%@",
                                     (round as NSString).utf8String!, lineIdx, end, want.count, fw.count, mw.count, tw.count, af,
                                     inLexMiss, notInLexMiss, inCandsMiss, notInCandsMiss, shapes.joined(separator: ",")))
                    }
                    if !isJsonl && end > 0 && showErrs > 0 {
                        print("  TYPED: \(string(keys))\n  FIXED: \(fixed)\n  MEANT: \(truth)")
                    }
                }
                emitMs.sort(); totalReadMs.sort(); first.sort(); last.sort()
                func at(_ a: [Float], _ p: Int) -> Float { a.isEmpty ? 0 : a[min(a.count - 1, a.count * p / 100)] }
                func atd(_ a: [Double], _ p: Int) -> Double { a.isEmpty ? 0 : a[min(a.count - 1, a.count * p / 100)] }
                let decs = fixer.totalDecodes - d0, toks = fixer.totalDecodedTokens - tok0
                print(String(format: "ROUND %-8s wrong=%2d/%3d (%.1f%%) perf=%2d/%2d | emit_ms p50=%4.1f p95=%4.1f | tot_ms p50=%4.1f p95=%4.1f (n=%d) | show_ms p50=%4.0f p95=%4.0f max=%4.0f | rev=%d flash=%d afresh=%d | dec=%d tok=%d",
                             (round as NSString).utf8String!, atEnd, total, 100.0 * Double(atEnd) / Double(total), perfect, lines.count,
                             atd(emitMs, 50), atd(emitMs, 95), atd(totalReadMs, 50), atd(totalReadMs, 95), totalReadMs.count,
                             at(first, 50), at(first, 95), at(first, 100),
                             revised, flashes, afresh, decs, toks))
                grandWrong += atEnd; grandWords += total; grandReads += totalReadMs.count
                grandSwaps += swaps; grandRevised += revised; grandFlashes += flashes; grandAfresh += afresh
                grandFirst += first; grandLast += last; grandEmitMs += emitMs; grandTotalMs += totalReadMs
            }
        }

        let wallS = Double(nowNs() - wall0) / 1e9, cpuS = cpuSeconds() - cpu0, m3 = memSnap()
        grandFirst.sort(); grandLast.sort(); grandEmitMs.sort(); grandTotalMs.sort()
        func at(_ a: [Float], _ p: Int) -> Float { a.isEmpty ? 0 : a[min(a.count - 1, a.count * p / 100)] }
        func atd(_ a: [Double], _ p: Int) -> Double { a.isEmpty ? 0 : a[min(a.count - 1, a.count * p / 100)] }

        print(String(format: "\nTOTAL wrong=%d/%d (%.2f%%) keys=%d reads=%d decodes=%d (+%d prefill) tokens=%d (+%d prefill) afresh=%d",
                     grandWrong, grandWords, 100.0 * Double(grandWrong) / Double(grandWords), totalKeys, grandReads,
                     fixer.totalDecodes, fixer.totalPrefills, fixer.totalDecodedTokens, fixer.totalPrefillTokens, grandAfresh))
        print(String(format: "STAGES 1tokOnly=%d treeBatch=%d crossSpace=%d | specB=%d specW=%d specRB=%d (rb0LP=%d rb0N=%d rbKLP=%d rbKN=%d)",
                     fixer.count1TokOnly, fixer.countTreeBatch, fixer.countCrossSpace,
                     fixer.countSpecBatches, fixer.countSpecWords, fixer.countSpecRollbacks,
                     fixer.rb0LP, fixer.rb0Neigh, fixer.rbKLP, fixer.rbKNeigh))
        print(String(format: "LATENCY emit_ms p50=%.1f p95=%.1f max=%.1f | tot_ms p50=%.1f p95=%.1f | show_ms p50=%.0f p95=%.0f max=%.0f | stay_ms p50=%.0f p95=%.0f max=%.0f | swaps=%d rev=%d flash=%d",
                     atd(grandEmitMs, 50), atd(grandEmitMs, 95), atd(grandEmitMs, 100),
                     atd(grandTotalMs, 50), atd(grandTotalMs, 95),
                     at(grandFirst, 50), at(grandFirst, 95), at(grandFirst, 100),
                     at(grandLast, 50), at(grandLast, 95), at(grandLast, 100),
                     grandSwaps, grandRevised, grandFlashes))
        print(String(format: "TIME wall=%.3fs cpu=%.3fs (%.2f ms/key, %.1f ms/word)", wallS, cpuS, wallS * 1000 / Double(totalKeys), wallS * 1000 / Double(grandWords)))
        let toMs = { (ns: UInt64) in Double(ns) / 1e6 }
        print(String(format: "BREAKDOWN (ms): decodeSync=%.0f prefill=%.0f logits=%.0f candGen=%.0f | pfxReuse=%d (%d tok)",
                     toMs(fixer.nsDecodeSync), toMs(fixer.nsPrefill), toMs(fixer.nsLogits), toMs(fixer.nsCandGen),
                     fixer.prefixReuseHits, fixer.prefixReuseToks))
        if let v = verifier {
            print(String(format: "VERIFIER calls=%d skipClean=%d 0extra=%d | dec=%d (%d tok, %.0f ms) prefill=%d (%d tok, %.0f ms) pfxExt=%d logits=%.0f ms | reranks=%d vetoes=%d err=%d",
                         v.verifyCalls, v.skipCleanCalls, v.zeroExtraBatchHits,
                         v.decodes, v.decodedTokens, toMs(v.nsDecode),
                         v.prefills, v.prefillTokens, toMs(v.nsPrefill),
                         v.prefixExtends, toMs(v.nsLogits), v.reranks, v.vetoes, v.decodeErr))
        }
        print("STATS maxLiveLines=\(fixer.maxLiveLines) decodeErr=\(fixer.totalDecodeErr)")
        let histStr = fixer.batchHist.sorted(by: { $0.key < $1.key }).map { "\($0.key):\($0.value)" }.joined(separator: " ")
        print("BATCH_HIST: \(histStr)")
        if verifyModel != nil {
            let gemmaOnlyFP = mVerify.footprintMB - m1.footprintMB
            let gemmaOnlyMetal = mVerify.metalMB - m1.metalMB
            print(String(format: "MEM after_run: fp=%.1f peak=%.1f metal=%.1f rss=%.1f MB (peak_over_gemma=+%.1f MB, metal_over_gemma=+%.1f MB)",
                         m3.footprintMB, m3.peakFootprintMB, m3.metalMB, m3.rssMB,
                         m3.peakFootprintMB - gemmaOnlyFP, m3.metalMB - gemmaOnlyMetal))
        } else {
            print(String(format: "MEM after_run: fp=%.1f peak=%.1f metal=%.1f rss=%.1f MB (peak_over_model=+%.1f MB, metal_over_model=+%.1f MB)",
                         m3.footprintMB, m3.peakFootprintMB, m3.metalMB, m3.rssMB, m3.peakFootprintMB - m1.footprintMB, m3.metalMB - m1.metalMB))
        }

        fixer = nil
        verifier = nil
        if let vm = verifyModel { llama_model_free(vm) }
        llama_model_free(model)
    }
}
