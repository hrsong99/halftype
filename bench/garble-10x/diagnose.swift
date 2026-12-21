import Accelerate
import Foundation
import llama

// Aggregate-only diagnostic on Fixer: measures token-count per word, logP distribution
// of winning tokens, online-vs-offline error gap, and causes of >500ms latency tail.
// NEVER prints any typed/meant text (privacy rule).

func lower(_ c: UInt8) -> UInt8 { Fixer.lower(c) }
func words(_ s: String) -> [String] { s.lowercased().split(separator: " ").map { $0.filter { $0.isLetter || $0.isNumber } }.filter { !$0.isEmpty } }
func wrong(_ got: String, _ want: String) -> Int {
    let a = words(got), b = words(want)
    var row = Array(0...b.count)
    for i in 0..<a.count {
        var d = row[0]; row[0] = i + 1
        for k in 0..<b.count { let u = row[k + 1]; row[k + 1] = min(u + 1, row[k] + 1, d + (a[i] == b[k] ? 0 : 1)); d = u }
    }
    return row[b.count]
}

struct Key { var char: UInt8, ms: Float }
struct Typed: Codable {
    var round: String?
    var meant: String?
    var context: String
    var keys: [[Float]]
    var pressed: [Key] { keys.map { Key(char: UInt8($0[0]), ms: $0[1]) } }
}

@main
struct Diagnose {
    static func main() throws {
        let modelPath = CommandLine.arguments[1]
        let files = Array(CommandLine.arguments.dropFirst(2))
        llama_log_set({ _, _, _ in }, nil)
        llama_backend_init()
        var mp = llama_model_default_params()
        mp.n_gpu_layers = -1
        let model = llama_model_load_from_file(modelPath, mp)!
        let vocab = llama_model_get_vocab(model)!
        let nVocab = Int(llama_vocab_n_tokens(vocab))

        // 1. Vocabulary & tokenization statistics on real typing (aggregate only)
        var tokPerWord: [Int: Int] = [:]
        var cleanWords = 0, totalWords = 0, typoWords = 0
        var spaceGapsMs: [Float] = []
        var interKeyGapsMs: [Float] = []
        var pauseCount = 0
        var buf = [llama_token](repeating: 0, count: 32)

        for path in files {
            let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map(String.init)
            for raw in lines {
                let t = try JSONDecoder().decode(Typed.self, from: Data(raw.utf8))
                let keys = t.pressed
                for i in 1..<keys.count {
                    let g = keys[i].ms - keys[i - 1].ms
                    interKeyGapsMs.append(g)
                    if keys[i].char == 32 && keys[i - 1].char != 32 { spaceGapsMs.append(g) }
                    if g > 500 { pauseCount += 1 }
                }
                let truthWords = t.meant!.split(separator: " ").map(String.init)
                let typedStr = String(decoding: keys.map(\.char), as: UTF8.self)
                let typedWords = typedStr.split(separator: " ").map(String.init)
                let aligned = Fix.align(typedWords, truthWords)
                for run in aligned {
                    if run.changed { typoWords += run.now.count } else { cleanWords += run.now.count }
                }
                for w in truthWords {
                    totalWords += 1
                    let s = " " + w
                    let n = Int(llama_tokenize(vocab, s, Int32(s.utf8.count), &buf, 32, false, false))
                    tokPerWord[max(n, 0), default: 0] += 1
                }
            }
        }
        spaceGapsMs.sort(); interKeyGapsMs.sort()
        func pct(_ a: [Float], _ p: Int) -> Float { a.isEmpty ? 0 : a[min(a.count - 1, a.count * p / 100)] }
        print("TOKENIZATION of meant words (total=\(totalWords), clean=\(cleanWords), changed=\(typoWords)):")
        for (k, v) in tokPerWord.sorted(by: { $0.key < $1.key }) {
            print(String(format: "  %d tokens: %d (%.1f%%)", k, v, 100.0 * Double(v) / Double(totalWords)))
        }
        print(String(format: "KEY_GAPS inter-key p50=%.0f p90=%.0f | last-letter-to-space p25=%.0f p50=%.0f p75=%.0f p95=%.0f | pauses(>500ms)=%d",
                     pct(interKeyGapsMs, 50), pct(interKeyGapsMs, 90),
                     pct(spaceGapsMs, 25), pct(spaceGapsMs, 50), pct(spaceGapsMs, 75), pct(spaceGapsMs, 95), pauseCount))

        // 2. Measure logit sparsity (how many ASCII tokens have logP > threshold) on 10 sample positions
        var cp = llama_context_default_params()
        cp.n_ctx = 512; cp.n_batch = 64; cp.n_ubatch = 32; cp.n_seq_max = 1; cp.n_outputs_max = 32; cp.no_perf = true
        let ctx = llama_init_from_model(model, cp)!
        var isAscii = [Bool](repeating: false, count: nVocab)
        var pbuf = [CChar](repeating: 0, count: 256)
        for t in 0..<nVocab {
            let n = llama_token_to_piece(vocab, llama_token(t), &pbuf, 256, 0, false)
            if n > 0 && !llama_vocab_is_control(vocab, llama_token(t)) {
                var ok = true
                for i in 0..<Int(n) { let b = UInt8(bitPattern: pbuf[i]); if b < 32 || b >= 127 { ok = false; break } }
                isAscii[t] = ok
            }
        }
        let sample = "We should probably meet tomorrow afternoon near the coffee shop by the station because I have a quick meeting first."
        var toks = [llama_token](repeating: 0, count: 128)
        let nt = Int(llama_tokenize(vocab, sample, Int32(sample.utf8.count), &toks, 128, true, false))
        var batch = llama_batch_init(64, 0, 1)
        for i in 0..<nt {
            batch.token[i] = toks[i]; batch.pos[i] = Int32(i); batch.n_seq_id[i] = 1; batch.seq_id[i]![0] = 0; batch.logits[i] = 1
        }
        batch.n_tokens = Int32(nt)
        _ = llama_decode(ctx, batch)
        let thresholds: [Float] = [-8, -10, -12, -14, -16, -18, -20, -24]
        var counts = [Int](repeating: 0, count: thresholds.count)
        var trueLogPs: [Float] = []
        var massErr16: Double = 0
        for i in 0..<(nt - 1) {
            let row = UnsafeBufferPointer(start: llama_get_logits_ith(ctx, Int32(i))!, count: nVocab)
            var top: Float = -.infinity
            for t in 0..<nVocab { if row[t] > top { top = row[t] } }
            var sumAll: Double = 0, sumCut16: Double = 0
            for t in 0..<nVocab {
                let d = row[t] - top
                let e = exp(Double(d))
                sumAll += e
                if d >= -16 { sumCut16 += e }
            }
            let logZ = top + Float(log(sumAll))
            let logZ16 = top + Float(log(sumCut16))
            massErr16 = max(massErr16, abs(Double(logZ - logZ16)))
            trueLogPs.append(row[Int(toks[i + 1])] - logZ)
            for t in 0..<nVocab where isAscii[t] {
                let lp = row[t] - logZ
                for (ti, th) in thresholds.enumerated() where lp >= th { counts[ti] += 1 }
            }
        }
        print("\nLOGIT SPARSITY (avg ASCII tokens per position over \(nt - 1) positions; max |logZ - logZ_cut16| = \(String(format: "%.2e", massErr16))):")
        for (ti, th) in thresholds.enumerated() {
            print(String(format: "  logP >= %5.1f: avg %7.1f tokens (%.2f%% of 262k)", th, Double(counts[ti]) / Double(nt - 1), 100.0 * Double(counts[ti]) / Double((nt - 1) * nVocab)))
        }
        trueLogPs.sort()
        print(String(format: "  True next-token logP on sample: min=%.2f p10=%.2f p50=%.2f p90=%.2f", trueLogPs.first!, trueLogPs[trueLogPs.count / 10], trueLogPs[trueLogPs.count / 2], trueLogPs[trueLogPs.count * 9 / 10]))

        llama_batch_free(batch)
        llama_free(ctx)
        llama_model_free(model)
    }
}
