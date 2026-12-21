import Foundation
import HalftypeCore
import Synchronization
import llama

public struct Suggestion: Sendable {
    /// `Stop.cut`'s text so far, after the fragment.
    public var text: String
    /// Log P(first word | fits the fragment). Nil until the first word is finished, as it can only fall until then.
    public var gate: Double?
    public internal(set) var tokens: [Token] = []

    public init(text: String, gate: Double?) {
        self.text = text
        self.gate = gate
    }
}

public enum EngineError: Error { case load(String) }

/// llama.cpp in-process: greedy, fragment forced at the logits, latest request wins, one serial queue.
public final class Engine: @unchecked Sendable {
    /// 1200 characters of `Prompt.windowChars` came to at most 768 tokens on three models, with Hangul the worst; the rest is
    /// room for the output.
    static let contextTokens: UInt32 = 900
    /// Prefill decodes in batches this small, as a decode can't be interrupted on Metal.
    static let prefillBatch: Int32 = 32
    static let checkpointTail = 4

    private let path: String
    /// Given the model's path, a LoRA adapter to apply, or nil. Read at each request: a change reloads the model. One that
    /// doesn't fit the model is left out, not an error.
    private let adapter: @Sendable (String) -> String?
    private var loadedAdapter: String?
    /// What the loaded model runs: the adapter in use, not only asked for, or nil while no model is loaded. For the Stats page, which reads it from the main thread.
    public let applied = Mutex<Running?>(nil)
    public enum Running: Equatable, Sendable { case plain, adapter(String) }
    /// Runs on the engine's queue when the model, once unloaded, can't be loaded again. Each request then says nil, as with nothing to suggest.
    private let onLoadFailure: @Sendable () -> Void
    private let queue = DispatchQueue(label: "halftype.engine", qos: .userInteractive)
    private let latest = Atomic<Int>(0), latestFix = Atomic<Int>(0)
    private let closed = Atomic<Bool>(false)
    private var model: OpaquePointer?
    private var ctx: OpaquePointer?
    private var vocab: Vocab?
    /// Made at the first fix, over the same weights (Accurate) or an optional tiny model (Fast). Nil too for a model that can't, which `fixes` remembers.
    private var fixer: Fixer?, fixes = true
    private var fixModelPath: String?
    private var fixModel: OpaquePointer?
    /// The tokens in the model's memory right now.
    private var cached: [llama_token] = []
    /// False when the memory can't drop a suffix (recurrent state, as in Qwen 3.5). `checkpoint` then stands in for it.
    private var canTrim = true
    /// Tokens decoded before the first generated one, in the last request.
    private(set) var prefilled = 0
    /// The recurrent state a few tokens before the last prompt's end, and how many tokens that is.
    private var checkpoint: (count: Int, state: [UInt8])?

    public convenience init(modelPath: String, onLoadFailure: @escaping @Sendable () -> Void = {}, adapter: @escaping @Sendable (String) -> String? = { _ in nil }) throws {
        self.init(unloaded: modelPath, onLoadFailure: onLoadFailure, adapter: adapter)
        try queue.sync { try load() }
    }

    init(unloaded modelPath: String, onLoadFailure: @escaping @Sendable () -> Void = {}, adapter: @escaping @Sendable (String) -> String? = { _ in nil }) {
        path = modelPath
        self.adapter = adapter
        self.onLoadFailure = onLoadFailure
        // Metal wires the whole model (1.5 GB here) for as long as this lasts, 3 minutes by default, which no one sees in Activity Monitor.
        // 15 s covers typing at full speed; after that the weights are ordinary evictable pages, at about 30 ms on the next request.
        setenv("GGML_METAL_RESIDENCY_KEEP_ALIVE_S", "15", 0)
        llama_log_set({ _, _, _ in }, nil)
        llama_backend_init()
    }

    // May run on `queue`, when a request's closure held the last reference. With none left, nothing else can be using these.
    deinit { release() }

    /// `onResult` runs on the engine's queue after each token, and with nil if there is nothing to suggest. A cancelled
    /// request says nothing more, and one whose first word falls below the gate ends there.
    public func suggest(prefix: String, fragment: String, composing: String, onResult: @escaping @Sendable (Suggestion?) -> Void) {
        let id = latest.add(1, ordering: .sequentiallyConsistent).newValue
        queue.async { [self] in run(id, prefix, fragment, composing, onResult) }
    }

    /// Returns when the requests so far have ended.
    func finish() { queue.sync {} }

    public func cancel() { latest.add(1, ordering: .sequentiallyConsistent) }

    /// What `typed`, the end of a line after `context`, was meant as, or nil if it can't be read. A step at a time on the engine's queue, so a
    /// suggestion asked for meanwhile waits for one step at most. Ask again once it has answered, with the keys that came since: it goes on from
    /// where it got to, and so it does once a settled start has become the end of `context`. A newer call ends this one and says nothing for it.
    public func fix(_ typed: String, after context: String, onResult: @escaping @Sendable (Fix.Answer?) -> Void) {
        let id = latestFix.add(1, ordering: .sequentiallyConsistent).newValue
        let keys = Array(typed.utf8)
        guard keys.allSatisfy({ (32..<127).contains($0) }) else { return onResult(nil) }
        queue.async { [self] in stepFix(id, keys, context, onResult) }
    }

    public func cancelFix() { latestFix.add(1, ordering: .sequentiallyConsistent) }

    /// Switches the typo fixer between the loaded suggestion model (`nil`, Accurate) and a dedicated tiny GGUF (`path`, Fast)
    /// without reloading the main model.
    public func setFixModel(_ path: String?) {
        latestFix.add(1, ordering: .sequentiallyConsistent)
        queue.async { [self] in
            guard path != fixModelPath else { return }
            fixModelPath = path
            releaseFixer()
            fixes = true
        }
    }

    private func stepFix(_ id: Int, _ keys: [UInt8], _ context: String, _ onResult: @escaping @Sendable (Fix.Answer?) -> Void) {
        guard latestFix.load(ordering: .sequentiallyConsistent) == id, !closed.load(ordering: .sequentiallyConsistent) else { return }
        // A suggestion loads the model, and reports if it can't.
        guard fixes, let model else { return onResult(nil) }
        if fixer == nil {
            if let fPath = fixModelPath {
                var mp = llama_model_default_params()
                mp.n_gpu_layers = -1
                if let fm = llama_model_load_from_file(fPath, mp) {
                    fixModel = fm
                    fixer = Fixer(model: fm)
                }
                if fixer == nil { releaseFixer() }
            } else {
                fixer = Fixer(model: model)
            }
            fixes = fixer != nil
        }
        guard let fixer else { return onResult(nil) }
        do {
            guard try fixer.advance(keys, after: context) != nil else { return queue.async { [self] in stepFix(id, keys, context, onResult) } }
            // A space or a full stop ends the last word; after anything else there may be more of it.
            let whole = keys.last.map { !Fixer.isLetter(Fixer.lower($0)) && !(48...57).contains($0) && $0 != 39 } ?? false
            func reading(_ end: (text: String, keys: Int)?) -> Fix.Reading? { end.map { Fix.Reading(text: $0.text, keys: $0.keys) } }
            onResult(Fix.Answer(settled: reading(fixer.settled(whole: whole)), likely: reading(fixer.likely()), ending: reading(fixer.ending(whole: whole))))
        } catch { onResult(nil) }
    }

    /// Frees the model; the next `suggest` loads it again. Call it before the process exits: ggml's Metal device asserts
    /// at exit if a model is still loaded.
    public func unload() {
        cancel()
        cancelFix()
        queue.sync { release() }
    }

    /// Unloads for good, at quit: a request already queued, or made later, never loads it again.
    public func close() {
        closed.store(true, ordering: .sequentiallyConsistent)
        unload()
    }

    private func releaseFixer() {
        fixer = nil  // Before the model it reads with.
        if let fixModel { llama_model_free(fixModel); self.fixModel = nil }
    }

    private func release() {
        releaseFixer()
        if let ctx { llama_free(ctx) }
        if let model { llama_model_free(model) }
        (ctx, model, vocab, cached, checkpoint) = (nil, nil, nil, [], nil)
        fixes = true
        applied.withLock { $0 = nil }
    }

    /// Tokens the prompt may take, as each byte the output must match can cost one. Nil if none are left.
    static func promptRoom(fragment: String, composing: String) -> Int? {
        let room = Int(contextTokens) - fragment.utf8.count - composing.utf8.count - Stop.maxTokens - 2
        return room > 0 ? room : nil
    }

    private func isStale(_ id: Int) -> Bool { latest.load(ordering: .sequentiallyConsistent) != id }

    private func load() throws {
        var modelParams = llama_model_default_params()
        modelParams.n_gpu_layers = -1
        guard let model = llama_model_load_from_file(path, modelParams) else { throw EngineError.load(path) }
        var params = llama_context_default_params()
        params.n_ctx = Self.contextTokens
        params.n_batch = UInt32(Self.prefillBatch)
        params.n_ubatch = UInt32(Self.prefillBatch)
        params.swa_full = true
        params.no_perf = true
        guard let ctx = llama_init_from_model(model, params) else {
            llama_model_free(model)
            throw EngineError.load(path)
        }
        // Freed with the model.
        applied.withLock { $0 = .plain }
        loadedAdapter = adapter(path)
        if let file = loadedAdapter, let lora = llama_adapter_lora_init(model, file) {
            var adapters: [OpaquePointer?] = [lora], scales: [Float] = [1]
            let ok = llama_set_adapters_lora(ctx, &adapters, 1, &scales) == 0
            if ok { applied.withLock { $0 = .adapter(file) } }
        }
        (self.model, self.ctx) = (model, ctx)
        vocab = Vocab(llama_model_get_vocab(model))
        canTrim = !llama_model_is_recurrent(model) && !llama_model_is_hybrid(model)
    }

    private func run(_ id: Int, _ prefix: String, _ fragment: String, _ composing: String, _ onResult: (Suggestion?) -> Void) {
        guard !isStale(id), !closed.load(ordering: .sequentiallyConsistent) else { return }
        if ctx != nil, adapter(path) != loadedAdapter { release() }
        if ctx == nil, (try? load()) == nil { onLoadFailure() }
        guard let ctx, let vocab, !prefix.isEmpty else { return onResult(nil) }

        // A fragment too long to force back in the context: nothing to suggest.
        guard let room = Self.promptRoom(fragment: fragment, composing: composing) else { return onResult(nil) }
        var prompt = vocab.tokenize(prefix)
        // shortcut: past the context we keep the tail, losing the cached head; `contextTokens` is sized so this is rare.
        if prompt.count > room { prompt.removeFirst(prompt.count - room) }
        guard !prompt.isEmpty, prefill(prompt, ctx, id) else { return isStale(id) ? () : onResult(nil) }

        let tuning = Tuning.current.withLock { $0 }
        var need = Constraint(fragment: fragment, composing: composing)
        var suggestion = Suggestion(text: "", gate: nil)
        var shown = ""
        while true {
            let logits = UnsafeBufferPointer(start: llama_get_logits_ith(ctx, -1), count: vocab.count)
            guard let pick = vocab.pick(logits, need: need) else { return onResult(nil) }
            let piece = vocab.piece(pick.token)
            need.consume(piece)
            suggestion.tokens.append(Token(bytes: Array(piece), logprob: pick.logprob, special: pick.isEnd))

            let cut = Stop.cut(suggestion.tokens, fragment: fragment, floor: tuning.floor)
            let finished = cut.done || (!cut.text.isEmpty && Word.firstEnd(cut.text) != cut.text.endIndex)
            suggestion.text = cut.text
            suggestion.gate = finished ? Gate.firstWord(suggestion.tokens, fragment: fragment) : nil
            guard !isStale(id) else { return }
            if cut.done || suggestion.gate.map({ $0 < tuning.threshold }) == true { return onResult(cut.text.isEmpty ? nil : suggestion) }
            if cut.text != shown { onResult(suggestion); shown = cut.text }

            var next = pick.token
            guard llama_decode(ctx, llama_batch_get_one(&next, 1)) == 0 else {
                forget(ctx)
                return onResult(nil)
            }
            cached.append(next)
            guard !isStale(id) else { return }
        }
    }

    /// Brings the memory to `prompt` by decoding only what differs. False if cancelled or failed; what was decoded stays
    /// usable by the next request. The last token is always decoded, for its logits.
    private func prefill(_ prompt: [llama_token], _ ctx: OpaquePointer, _ id: Int) -> Bool {
        prefilled = 0
        var keep = min(zip(cached, prompt).prefix { $0 == $1 }.count, prompt.count - 1)
        if keep < cached.count {
            keep = trim(to: keep, ctx)
            cached.removeLast(cached.count - keep)  // after a full clear `cached` is already empty and keep is 0
        }
        // Re-tokenising can change a prompt's last tokens as a word grows, so the checkpoint sits this far back.
        let saveAt = canTrim ? -1 : prompt.count - Self.checkpointTail
        while keep < prompt.count {
            guard !isStale(id) else { return false }
            let end = min(keep + Int(Self.prefillBatch), keep < saveAt ? saveAt : prompt.count)
            var batch = Array(prompt[keep..<end])
            let count = Int32(batch.count)
            guard llama_decode(ctx, llama_batch_get_one(&batch, count)) == 0 else {
                forget(ctx)
                return false
            }
            cached += batch
            prefilled += batch.count
            keep = end
            if keep == saveAt { save(ctx, count: keep) }
        }
        return true
    }

    /// Drops the memory past `count` tokens and returns how many are left, which is fewer if the model can't do just that.
    private func trim(to count: Int, _ ctx: OpaquePointer) -> Int {
        let memory = llama_get_memory(ctx)
        if canTrim {
            if llama_memory_seq_rm(memory, 0, llama_pos(count), -1) { return count }
            canTrim = false
        }
        if let checkpoint, checkpoint.count <= count, checkpoint.count > 0,
           llama_state_seq_set_data_ext(ctx, checkpoint.state, checkpoint.state.count, 0, flags) > 0,
           llama_memory_seq_rm(memory, 0, llama_pos(checkpoint.count), -1) {
            return checkpoint.count
        }
        forget(ctx)
        return 0
    }

    private let flags = llama_state_seq_flags(LLAMA_STATE_SEQ_FLAGS_PARTIAL_ONLY)

    private func save(_ ctx: OpaquePointer, count: Int) {
        var state = [UInt8](repeating: 0, count: llama_state_seq_get_size_ext(ctx, 0, flags))
        let written = llama_state_seq_get_data_ext(ctx, &state, state.count, 0, flags)
        checkpoint = written > 0 ? (count, state) : nil
    }

    private func forget(_ ctx: OpaquePointer) {
        llama_memory_clear(llama_get_memory(ctx), true)
        (cached, checkpoint) = ([], nil)
    }
}

/// Every token's bytes, looked up once, so the fragment can be enforced in bytes on the logits.
final class Vocab {
    let raw: OpaquePointer
    let count: Int
    // Read by tests too (EngineTests: the check by decoding, to compare `allows` with).
    let bytes: [UInt8]
    let starts: [Int32]
    let allowed: [Bool]
    private let ends: [Bool]
    private var keyStarts: [Int32] = [], keyCodes: [UInt16] = []
    /// Each token's bytes at its end that don't decode yet, from the same pass as its keystrokes.
    private var keyRests: [UInt8] = []

    init(_ vocab: OpaquePointer?) {
        raw = vocab!
        count = Int(llama_vocab_n_tokens(raw))
        var bytes: [UInt8] = [], starts: [Int32] = [0], allowed = [Bool](repeating: false, count: count), ends = allowed
        var buffer = [CChar](repeating: 0, count: 512)
        let hidden = LLAMA_TOKEN_ATTR_CONTROL.rawValue | LLAMA_TOKEN_ATTR_UNKNOWN.rawValue | LLAMA_TOKEN_ATTR_UNUSED.rawValue
        for t in 0..<count {
            let token = llama_token(t)
            let n = Vocab.piece(into: &buffer) { llama_token_to_piece(vocab, token, $0, $1, 0, false) }
            if n > 0 { buffer[..<n].withUnsafeBytes { bytes.append(contentsOf: $0) } }
            starts.append(Int32(bytes.count))
            ends[t] = llama_vocab_is_eog(raw, token)
            let attr = llama_vocab_get_attr(raw, token).rawValue
            allowed[t] = ends[t] || (n > 0 && attr != LLAMA_TOKEN_ATTR_UNDEFINED.rawValue && attr & hidden == 0)
        }
        (self.bytes, self.starts, self.allowed, self.ends) = (bytes, starts, allowed, ends)
    }

    /// Writes a piece with `convert`, which reports a buffer too small as the negative of the size it needs: then once more, in that size.
    static func piece(into buffer: inout [CChar], _ convert: (UnsafeMutablePointer<CChar>, Int32) -> Int32) -> Int {
        var n = Int(convert(&buffer, Int32(buffer.count)))
        if n < 0 {
            buffer = [CChar](repeating: 0, count: -n)
            n = Int(convert(&buffer, Int32(buffer.count)))
        }
        return n
    }

    func tokenize(_ text: String) -> [llama_token] {
        let utf8 = Int32(text.utf8.count)
        var tokens = [llama_token](repeating: 0, count: Int(utf8) + 8)
        let n = llama_tokenize(raw, text, utf8, &tokens, Int32(tokens.count), true, false)
        return Array(tokens.prefix(Int(max(n, 0))))
    }

    func piece(_ token: llama_token) -> ArraySlice<UInt8> { bytes[Int(starts[Int(token)])..<Int(starts[Int(token) + 1])] }

    /// Greedy over the allowed tokens, those that `need` lets through.
    func pick(_ logits: UnsafeBufferPointer<Float>, need: Constraint) -> Pick? {
        var begins: [Int: Bool] = [:]
        return Pick.best(logits, allowed: { [self] t in allows(t, need, &begins) }, isEnd: { [self] in ends[$0] })
    }

    /// Whether `need` lets token `t` through. `begins` holds `canBegin` by a token's unfinished bytes and how many keys it used, for
    /// one step: a few hundred kinds, each a scan of ~640 jamo and syllables, where Gemma has 262k tokens. With it and the cached rest,
    /// no token is decoded again while Korean composes. Indexes keys first if `need` has any.
    func allows(_ t: Int, _ need: Constraint, _ begins: inout [Int: Bool]) -> Bool {
        guard allowed[t] else { return false }
        if need.isDone { return true }
        let s = Int(starts[t]), e = Int(starts[t + 1])
        guard s < e else { return false }
        if let wanted = need.bytes.first {
            guard bytes[s] == wanted, Vocab.agrees(bytes[s..<e], need.bytes) else { return false }
            return e - s <= need.bytes.count || need.agrees(tail: bytes[(s + need.bytes.count)..<e])
        }
        if !need.held.isEmpty { return need.agrees(tail: bytes[s..<e]) }
        if keyStarts.isEmpty { indexKeys() }
        let codes = keyCodes[Int(keyStarts[t])..<Int(keyStarts[t + 1])]
        guard codes.prefix(need.keys.count).elementsEqual(need.keys.prefix(codes.count)) else { return false }
        if bytes[e - 1] < 0x80 { return true }  // As before: a piece ending in ASCII passes, even one with invalid bytes before.
        // As `need.agrees(tail:)`, from the index.
        let rest = Int(keyRests[t])
        guard rest > 0, codes.count < need.keys.count else { return true }
        var key = codes.count << 2 | rest
        for b in bytes[(e - rest)..<e] { key = key << 8 | Int(b) }
        if let known = begins[key] { return known }
        let ok = Constraint.canBegin(bytes[(e - rest)..<e], keys: need.keys.dropFirst(codes.count))
        begins[key] = ok
        return ok
    }

    /// In bytes, as a token can end inside a Hangul character.
    static func agrees(_ piece: ArraySlice<UInt8>, _ need: ArraySlice<UInt8>) -> Bool {
        piece.prefix(need.count).elementsEqual(need.prefix(piece.count))
    }

    /// Each token's 2-set keystrokes, up to its first incomplete character. Only Korean typing needs them, so built on first use.
    private func indexKeys() {
        keyStarts = [0]
        for t in 0..<count {
            let piece = bytes[Int(starts[t])..<Int(starts[t + 1])]
            let (codes, rest) = Constraint.keyCodes(piece)
            keyCodes += codes
            keyStarts.append(Int32(keyCodes.count))
            keyRests.append(UInt8(min(rest, 4)))  // A piece that never decodes reports its length; past 2 bytes canBegin says no anyway.
        }
    }
}

/// What the output must still match: the fragment's bytes exactly, then the keystrokes of what may be composing.
/// 하 lets through 하, 한 or 함 alike, so the model still chooses, and the gate is conditional on the keys typed.
struct Constraint {
    var bytes: ArraySlice<UInt8>
    var keys: ArraySlice<UInt16>
    /// The start of a character that a token left unfinished.
    var held: [UInt8] = []

    init(fragment: String, composing: String) {
        bytes = [UInt8](fragment.utf8)[...]
        keys = Array(Hangul.keys(composing).utf16)[...]
    }

    var isDone: Bool { bytes.isEmpty && keys.isEmpty }

    /// Keystrokes of the whole characters in `piece`, and how many bytes at its end don't decode yet.
    static func keyCodes(_ piece: some Collection<UInt8>) -> (codes: [UInt16], rest: Int) {
        let raw = Array(piece)
        for rest in 0...min(3, raw.count) {
            if let text = String(validating: raw.dropLast(rest), as: UTF8.self) { return (Array(Hangul.keys(text).utf16), rest) }
        }
        return ([], raw.count)
    }

    func agrees(tail: some Collection<UInt8>) -> Bool {
        if keys.isEmpty { return true }
        let joined = held + tail
        let (codes, rest) = Self.keyCodes(joined)
        guard codes.prefix(keys.count).elementsEqual(keys.prefix(codes.count)) else { return false }
        return rest == 0 || codes.count >= keys.count || Self.canBegin(joined.suffix(rest), keys: keys.dropFirst(codes.count))
    }

    /// Could these bytes, the start of one character, finish as a syllable or jamo that agrees with `keys`? Only those that could count.
    static func canBegin(_ partial: some Collection<UInt8>, keys: ArraySlice<UInt16>) -> Bool {
        let start = Array(partial)
        guard (1...2).contains(start.count), (0xE0...0xEF).contains(start[0]), let first = keys.first, let key = Unicode.Scalar(first) else { return false }
        // Every Hangul character is three bytes, so a start pins a range of scalars.
        let low = (UInt32(start[0] & 0x0F) << 12) | (start.count > 1 ? UInt32(start[1] & 0x3F) << 6 : 0)
        let range = low...(low | (start.count > 1 ? 0x3F : 0xFFF))
        let onset = Hangul.onsets.firstIndex(of: Character(key)).map { UInt32(0xAC00 + $0 * 588)..<UInt32(0xAC00 + ($0 + 1) * 588) } ?? 0..<0
        return (Array(onset) + Array(UInt32(0x3131)...UInt32(0x3163))).contains { value in
            guard range.contains(value), let scalar = Unicode.Scalar(value) else { return false }
            let codes = Hangul.keys(String(scalar)).utf16
            return codes.prefix(keys.count).elementsEqual(keys.prefix(codes.count))
        }
    }

    mutating func consume(_ piece: ArraySlice<UInt8>) {
        let forced = min(bytes.count, piece.count)
        bytes = bytes.dropFirst(forced)
        guard bytes.isEmpty, !keys.isEmpty else { return }
        let joined = held + piece.dropFirst(forced)
        let (codes, rest) = Self.keyCodes(joined)
        keys = keys.dropFirst(codes.count)
        held = keys.isEmpty ? [] : Array(joined.suffix(rest))
    }
}

struct Pick: Equatable {
    var token: llama_token
    /// Log probability over the allowed tokens.
    var logprob: Double
    var isEnd: Bool

    static func best(_ logits: UnsafeBufferPointer<Float>, allowed: (Int) -> Bool, isEnd: (Int) -> Bool) -> Pick? {
        var best = -1, top = -Float.infinity
        var mask = [Bool](repeating: false, count: logits.count)
        for t in 0..<logits.count where allowed(t) {
            mask[t] = true
            if logits[t] > top { (best, top) = (t, logits[t]) }
        }
        guard best >= 0 else { return nil }
        // log-sum-exp, relative to the top, so nothing over- or underflows.
        var mass = 0.0
        for t in 0..<logits.count where mask[t] { mass += exp(Double(logits[t] - top)) }
        return Pick(token: llama_token(best), logprob: -log(mass), isEnd: isEnd(best))
    }
}
