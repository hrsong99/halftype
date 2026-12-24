import Foundation
import HalftypeCore
import llama
import Synchronization
import Testing
@testable import HalftypeEngine

// Set HALFTYPE_MODEL to a GGUF path to run the tests marked `needsModel`.
private let modelPath = ProcessInfo.processInfo.environment["HALFTYPE_MODEL"]
private let needsModel = Testing.ConditionTrait.enabled(if: modelPath != nil, "needs HALFTYPE_MODEL")

@Test func bytesAgreeAcrossASplitHangulCharacter() {
    let need = Array("한".utf8)[...]  // ED 95 9C
    #expect(Vocab.agrees([0xED], need))
    #expect(Vocab.agrees([0xED, 0x95, 0x9C, 0xEA], need))
    #expect(!Vocab.agrees([0xED, 0x96], need))
    #expect(!Vocab.agrees([0xEA], need))
}

@Test func renormalisesExactlyOverTheAllowedTokens() throws {
    let logits: [Float] = [log(0.5), log(0.3), log(0.2)]
    let pick = try #require(logits.withUnsafeBufferPointer { Pick.best($0, allowed: { $0 != 0 }, isEnd: { _ in false }) })
    #expect(pick.token == 1)
    #expect(abs(pick.logprob - log(0.3 / 0.5)) < 1e-6)
}

@Test func nothingAllowedIsNoPick() {
    let logits: [Float] = [0, 0]
    #expect(logits.withUnsafeBufferPointer { Pick.best($0, allowed: { _ in false }, isEnd: { _ in false }) } == nil)
}

private final class Box: @unchecked Sendable { var last: Suggestion? }

private func run(_ engine: Engine, _ prefix: String, _ fragment: String, composing: String = "") -> Suggestion? {
    let box = Box()
    engine.suggest(prefix: prefix, fragment: fragment, composing: composing, onResult: { box.last = $0 ?? box.last })
    engine.finish()
    return box.last
}

private let long = String(repeating: "The river runs past the old mill and on toward the sea. ", count: 8) + "We"

@Test(needsModel) func forcesTheFragmentAndNeverLetsAControlTokenThrough() throws {
    let engine = try Engine(modelPath: modelPath!)
    defer { engine.unload() }
    for (prefix, fragment) in [(long, " sho"), ("오늘 날씨가", " 정"), ("Hello my", " fr")] {
        let tokens = try #require(run(engine, prefix, fragment)).tokens
        let bytes = tokens.flatMap(\.bytes)
        #expect(bytes.starts(with: Array(fragment.utf8)))
        #expect(tokens.allSatisfy { $0.special || !$0.bytes.isEmpty })
    }
}

@Test(needsModel) func decodesOnlyTheDifference() throws {
    let engine = try Engine(modelPath: modelPath!)
    defer { engine.unload() }
    _ = run(engine, long, " sho")
    #expect(engine.prefilled > 50)
    _ = run(engine, long, " shou")
    #expect(engine.prefilled <= Engine.checkpointTail + 1)
    _ = run(engine, long + " should", " g")
    #expect(engine.prefilled <= Engine.checkpointTail + 3)
}

/// The reused memory, whether trimmed or restored from a checkpoint, must give what a fresh decode gives.
@Test(needsModel) func reuseMatchesAFreshDecode() throws {
    let engine = try Engine(modelPath: modelPath!)
    _ = run(engine, long, " sho")
    let reused = try #require(run(engine, long, " shou"))
    engine.unload()
    let fresh = try #require(run(engine, long, " shou"))
    engine.unload()
    #expect(reused.text == fresh.text)
    #expect(reused.tokens.count == fresh.tokens.count)
    #expect(zip(reused.tokens, fresh.tokens).allSatisfy { abs($0.logprob - $1.logprob) < 0.05 })
}

@Test(needsModel) func cancelInterruptsPrefillAndTheNextRequestStillWorks() throws {
    let engine = try Engine(modelPath: modelPath!)
    defer { engine.unload() }
    let cancelled = Box()
    engine.suggest(prefix: long + long + long, fragment: "", composing: "", onResult: { cancelled.last = $0 })
    Thread.sleep(forTimeInterval: 0.02)
    engine.cancel()
    engine.finish()
    #expect(cancelled.last == nil)
    #expect(run(engine, long, " sho") != nil)
}

@Test(needsModel) func latestRequestWins() throws {
    let engine = try Engine(modelPath: modelPath!)
    defer { engine.unload() }
    let stale = Box()
    engine.suggest(prefix: long, fragment: "", composing: "", onResult: { stale.last = $0 })
    #expect(run(engine, "Hello my", " fr") != nil)
    #expect(stale.last == nil)
}

@Test func constraintFollowsKeystrokesAcrossASplitCharacter() {
    var need = Constraint(fragment: " 안", composing: "달")
    #expect(need.agrees(tail: Array("다".utf8)))
    #expect(need.agrees(tail: Array("달".utf8)))
    #expect(need.agrees(tail: Array("다라".utf8)))
    #expect(!need.agrees(tail: Array("나".utf8)))
    need.consume(Array(" 안".utf8)[...])
    #expect(need.bytes.isEmpty)
    let da = Array("다".utf8)
    need.consume(da[..<2])  // the token stops inside 다
    #expect(!need.isDone)
    #expect(need.agrees(tail: [da[2]]))
    need.consume(da[2...])
    #expect(need.agrees(tail: Array("라".utf8)))
    #expect(!need.agrees(tail: Array("가".utf8)))
    need.consume(Array("라".utf8)[...])
    #expect(need.isDone)
}

@Test func aSpaceBeforeTheComposingSyllableIsPartOfWhatMustFit() {
    let need = Constraint(fragment: "", composing: " 날")
    #expect(need.agrees(tail: Array(" 날씨".utf8)))
    #expect(!need.agrees(tail: Array("날씨".utf8)))
}

@Test(needsModel) func composingForcesKeystrokesNotBytes() throws {
    let engine = try Engine(modelPath: modelPath!)
    defer { engine.unload() }
    let text = try #require(run(engine, "오늘 날씨가 정말 좋아서 공원에", " 산책", composing: "하")).text
    #expect(Hangul.fits(composing: "하", suggestion: text))
}

@Test func anImpossibleStartOfACharacterIsRejected() throws {
    let han = Array("한".utf8)  // ED 95 9C
    let need = Constraint(fragment: "", composing: "하")
    #expect(!need.agrees(tail: [0xEA]))  // Starts no syllable with ㅎ.
    #expect(need.agrees(tail: [0xED]))
    #expect(need.agrees(tail: han[..<2]))
    #expect(!need.agrees(tail: [0xED, 0x80]))  // 퀀's neighbourhood, ㅋ.
    #expect(need.agrees(tail: han))
    #expect(need.agrees(tail: [0xE3, 0x85]))  // The lone jamo ㅎ is E3 85 8E.
    var held = need
    held.consume([0xED])
    #expect(held.agrees(tail: [0x95]))
    #expect(!held.agrees(tail: [0x80]))
    // Three tokens: the mask, and so the probability, leaves out the impossible one.
    let tokens: [[UInt8]] = [[0xEA], [0xED, 0x95], han]
    let logits: [Float] = [log(0.5), log(0.3), log(0.2)]
    let pick = try #require(logits.withUnsafeBufferPointer { Pick.best($0, allowed: { need.agrees(tail: tokens[$0]) }, isEnd: { _ in false }) })
    #expect(pick.token == 1)
    #expect(abs(pick.logprob - log(0.3 / 0.5)) < 1e-6)
}

@Test func aFragmentTooLongForTheContextIsNoRequest() {
    #expect(Engine.promptRoom(fragment: String(repeating: "a", count: 1000), composing: "") == nil)
    #expect(Engine.promptRoom(fragment: String(repeating: "한", count: 300), composing: "") == nil)
    #expect(Engine.promptRoom(fragment: " sho", composing: "하") == 900 - 4 - 3 - Stop.maxTokens - 2)
}

@Test func droppingTheLastOwnerDuringARequestEndsCleanly() {
    weak var weakEngine: Engine?
    let done = DispatchSemaphore(value: 0)
    do {
        // No model at this path, so the request ends in nil on the engine's queue, holding the last reference.
        let engine = Engine(unloaded: "/nonexistent.gguf")
        weakEngine = engine
        engine.suggest(prefix: "x", fragment: "", composing: "") { _ in usleep(50_000); done.signal() }
    }
    done.wait()
    for _ in 0..<100 where weakEngine != nil { usleep(10_000) }
    #expect(weakEngine == nil)
}

@Test(needsModel) func anAdapterThatWontLoadIsLeftOut() throws {
    let plain = try Engine(modelPath: modelPath!)
    let text = run(plain, "Hello my", " fr")?.text
    plain.unload()
    let engine = try Engine(modelPath: modelPath!, adapter: { _ in "/nonexistent.gguf" })
    defer { engine.unload() }
    #expect(run(engine, "Hello my", " fr")?.text == text)
}

@Test func aClosedEngineNeverLoadsAgain() {
    let loads = Atomic<Int>(0)
    // No model at this path, so each load that is tried fails and says so.
    let engine = Engine(unloaded: "/nonexistent.gguf") { loads.add(1, ordering: .relaxed) }
    engine.suggest(prefix: "x", fragment: "", composing: "") { _ in }
    engine.finish()
    #expect(loads.load(ordering: .relaxed) == 1)  // A request does try, or the rest proves nothing.
    engine.close()
    engine.suggest(prefix: "x", fragment: "", composing: "") { _ in }
    engine.finish()
    #expect(loads.load(ordering: .relaxed) == 1)
}

@Test func aPieceTooBigForTheBufferIsWrittenInFull() {
    let long = [CChar](repeating: 0x61, count: 600)
    var buffer = [CChar](repeating: 0, count: 512)
    // As llama.cpp does: the negative of the size it needs, if the buffer is short.
    let n = Vocab.piece(into: &buffer) { out, size in
        guard size >= 600 else { return -600 }
        for i in 0..<600 { out[i] = long[i] }
        return 600
    }
    #expect(n == 600 && Array(buffer[..<n]) == long)
}

private final class Flag: @unchecked Sendable { var set = false }

@Test func aModelThatCantLoadAgainSaysSoApartFromNoSuggestion() {
    let failed = Flag(), box = Box()
    let engine = Engine(unloaded: "/nowhere/gone.gguf") { failed.set = true }  // As after an idle unload, with the file since moved.
    engine.suggest(prefix: "Hello", fragment: "", composing: "", onResult: { box.last = $0 })
    engine.finish()
    #expect(failed.set && box.last == nil)
}

/// The index of each token's unfinished bytes, and `canBegin` remembered per step, must let through exactly what decoding every
/// piece again did, for every token, mid-syllable and not. Also prints how long a step takes each way.
@Test(needsModel) func theIndexedCheckLetsThroughWhatDecodingDid() throws {
    llama_backend_init()
    var params = llama_model_default_params()
    params.vocab_only = true
    let model = try #require(llama_model_load_from_file(modelPath!, params))
    defer { llama_model_free(model) }
    let vocab = Vocab(llama_model_get_vocab(model))
    var needs = ["ㅎ", "하", "한", "가", "값", "ㄱ", "안", "녕"].map { Constraint(fragment: "", composing: $0) }
    needs.append(Constraint(fragment: " h", composing: ""))
    var held = Constraint(fragment: "", composing: "한")
    held.consume([0xED][...])  // A token that ended inside 한's first byte.
    needs.append(held)
    for need in needs {
        var begins: [Int: Bool] = [:], wrong = 0
        let t0 = Date()
        let fast = (0..<vocab.count).map { vocab.allows($0, need, &begins) }
        let t1 = Date()
        let slow = (0..<vocab.count).map { vocab.allowsByDecoding($0, need) }
        let t2 = Date()
        for t in 0..<vocab.count where fast[t] != slow[t] { wrong += 1 }
        #expect(wrong == 0, "\(wrong) tokens differ for keys \(Array(need.keys)), held \(need.held)")
        print(String(format: "keys %@: %.1f ms indexed, %.1f ms decoding, %d allowed", "\(Array(need.keys))", t1.timeIntervalSince(t0) * 1000, t2.timeIntervalSince(t1) * 1000, fast.filter { $0 }.count))
    }
}

extension Vocab {
    /// The check as it was before the index of rests: decoding each piece again.
    func allowsByDecoding(_ t: Int, _ need: Constraint) -> Bool {
        guard allowed[t] else { return false }
        if need.isDone { return true }
        let s = Int(starts[t]), e = Int(starts[t + 1])
        guard s < e else { return false }
        if let wanted = need.bytes.first {
            guard bytes[s] == wanted, Vocab.agrees(bytes[s..<e], need.bytes) else { return false }
            return e - s <= need.bytes.count || need.agrees(tail: bytes[(s + need.bytes.count)..<e])
        }
        if !need.held.isEmpty { return need.agrees(tail: bytes[s..<e]) }
        let codes = Constraint.keyCodes(bytes[s..<e]).codes
        guard codes.prefix(need.keys.count).elementsEqual(need.keys.prefix(codes.count)) else { return false }
        return bytes[e - 1] < 0x80 || need.agrees(tail: bytes[s..<e])
    }
}

@Test func aKeyTakenOutOfOrderFillsTheRun() {
    #expect(Fixer.Used().using(2).using(0) == Fixer.Used(j: 1, mask: 1))
    #expect(Fixer.Used(j: 1, mask: 1).using(1) == Fixer.Used(j: 3))
    #expect(Fixer.Used().using(2).top == 2)
}

/// Starting a line afresh takes seconds on a long one. A fix going in cancels the read that was under way, which must not cost that.
@Test(needsModel) func aFixGoingInMidReadDoesNotStartTheLineAfresh() throws {
    llama_backend_init()
    let model = try #require(llama_model_load_from_file(modelPath!, llama_model_default_params()))
    defer { llama_model_free(model) }
    var fixer: Fixer! = try #require(Fixer(model: model))
    defer { fixer = nil }
    let line = "teh meetign is at noon tomorow "
    _ = fixer.read(Array(line.utf8), after: "\n")
    let settled = try #require(fixer.settled(whole: true)), rest = String(line.dropFirst(settled.keys)) + "at teh office "
    #expect(try fixer.advance(Array((line + "at t").utf8), after: "\n") == nil, "a step into the next read")
    #expect(fixer.read(Array(rest.utf8), after: "\n" + settled.text).map { (settled.text + $0).lowercased() }?.hasPrefix("the meeting is at noon tomorrow at the office") == true)
    #expect(fixer.starts == 1)
}

private final class Read: @unchecked Sendable { var last: Fix.Answer?, count = 0 }

@Test(needsModel) func fixesALineAsItGrowsAndShrinks() throws {
    let engine = try Engine(modelPath: modelPath!)
    defer { engine.unload() }
    func fix(_ typed: String, after context: String = "\n") -> String? {
        let read = Read(), done = DispatchSemaphore(value: 0)
        engine.fix(typed, after: context) { read.last = $0; done.signal() }
        done.wait()
        return read.last?.ending?.text
    }
    let line = "teh meetign is at noon tomorow "
    #expect(fix(line)?.lowercased().hasPrefix("the meeting is at noon tomorrow") == true)
    #expect(fix(line + "so dont be laet ")?.lowercased().contains("so don't be late") == true || fix(line + "so dont be laet ")?.lowercased().contains("so dont be late") == true)
    // Keys taken back, within what is held and beyond it, and typed again.
    for back in [6, 25] { #expect(fix(String(line.dropLast(back)) + line.suffix(back))?.lowercased().hasPrefix("the meeting is at noon tomorrow") == true); _ = fix(String(line.dropLast(back))) }
    #expect(fix(line)?.lowercased().hasPrefix("the meeting is at noon tomorrow") == true)
    // What has settled becomes context, and the rest reads on as if it always had been.
    let all = Read(), settled = DispatchSemaphore(value: 0)
    engine.fix(line, after: "\n") { all.last = $0; settled.signal() }
    settled.wait()
    let start = try #require(all.last?.settled), rest = String(line.dropFirst(start.keys))
    #expect(start.keys < line.count - 8 && "the meeting is at noon".hasPrefix(start.text.lowercased()), "\(start)")
    #expect(fix(rest + "at teh office ", after: "\n" + start.text).map { (start.text + $0).lowercased() }?.hasPrefix("the meeting is at noon tomorrow at the office") == true)
    #expect(fix("Priya ships it ")?.hasPrefix("Priya ships it") == true, "what's right stays, capitals too")
    #expect(fix("the q&a starts at noon ")?.lowercased().hasPrefix("the q&a starts at noon") == true, "a symbol typed with Shift is never dropped")
    for line in ["but im the one who broke it ", "hes the guy who told us "] { #expect(fix(line).map(Fix.bare) == Fix.bare(line), "a word without its apostrophe is read with it too") }
    #expect(fix("hahahahahahahahahahahahahahahahahaha ")?.lowercased().hasPrefix("hahahahahahahahahahahahahahahahahaha") == true, "30+ letter run never crashes")
    // Key-by-key rollback on an unlikely clean word ("as") must advance instead of looping, and still fix later typos.
    var field = ""
    for ch in "so you're as sure it qwill work and thi sis fast " {
        field.append(ch)
        _ = fix(field)
    }
    let keyByKey = fix(field)?.lowercased() ?? ""
    #expect(keyByKey.contains("will work") && keyByKey.contains("this is fast"), "key-by-key rollback and later fixes: \(keyByKey)")
    #expect(fix("한글") == nil, "not keys")
    // Likely right as soon as its space is typed, but not at a full stop, which may be inside an address.
    func likely(_ typed: String) -> Fix.Reading? {
        let read = Read(), done = DispatchSemaphore(value: 0)
        engine.fix(typed, after: "\n") { read.last = $0; done.signal() }
        done.wait()
        return read.last?.likely
    }
    #expect(likely("see you tomorow ")?.text.lowercased().hasPrefix("see you tomorrow") == true)
    #expect(likely("see you tomorow.").map { $0.keys <= 7 } ?? true)

    // Asked again with every key, only the last is answered, and a suggestion gets through in between.
    let read = Read(), done = DispatchSemaphore(value: 0)
    for n in 1...line.count { engine.fix(String(line.prefix(n)), after: "\n") { read.last = $0; read.count += 1; if n == line.count { done.signal() } } }
    #expect(run(engine, "Hello my", " fr") != nil)
    done.wait()
    #expect(read.count <= 2 && read.last?.ending?.text.lowercased().hasPrefix("the meeting") == true)
    engine.unload()
    #expect(fix(line) == nil, "unloaded: a fix never loads the model by itself")
    #expect(run(engine, "Hello my", " fr") != nil)
    #expect(fix(line) != nil)
}

@Test(needsModel) func switchesBetweenAccurateAndFastFixerModels() throws {
    let fastPath = ProcessInfo.processInfo.environment["HALFTYPE_FAST_FIX_MODEL"] ?? modelPath!
    let engine = try Engine(modelPath: modelPath!)
    defer { engine.unload() }
    func fix(_ typed: String) -> String? {
        let read = Read(), done = DispatchSemaphore(value: 0)
        engine.fix(typed, after: "\n") { read.last = $0; done.signal() }
        done.wait()
        return read.last?.ending?.text
    }
    // Accurate (same model)
    #expect(fix("teh meetign is at noon tomorow ")?.lowercased().hasPrefix("the meeting is at noon tomorrow") == true)
    // Switch to Fast dedicated model without unloading suggestions
    engine.setFixModel(fastPath)
    #expect(run(engine, "Hello my", " fr") != nil)
    #expect(fix("see you tomorow ")?.lowercased().hasPrefix("see you tomorrow") == true)
    // Switch back to Accurate (nil)
    engine.setFixModel(nil)
    #expect(fix("see you tomorow ")?.lowercased().hasPrefix("see you tomorrow") == true)
}

/// What fixing costs suggestions: invented lines typed at 110 ms a key, each key asking as `Watcher` does, with and without a fix read along.
/// Needs an optimised build and nothing else running: `HALFTYPE_TIMING=1 HALFTYPE_MODEL=<gguf> swift test -c release -Xswiftc -enable-testing`.
@Test(needsModel, .enabled(if: ProcessInfo.processInfo.environment["HALFTYPE_TIMING"] != nil)) func timesSuggestionsBesideAFix() throws {
    let engine = try Engine(modelPath: modelPath!)
    defer { engine.unload() }
    let lines = ["can you tkae a look at the new settigns page befroe we ship it tomorow", "i think teh search is still too slwo when the list gets realy long",
                 "lets move the meetign to thrusday so everyoen has time to read it", "it wokrs now but teh first load takse a few seconds on my old latpop"]
    final class Times: @unchecked Sendable { let held = Mutex<(suggestions: [Double], fixes: [Double])>(([], [])) }
    @Sendable func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
    func type(_ line: String, fixing: Bool, _ times: Times) {
        let began = now()
        for n in 3...line.count {
            while now() < began + Double(n) * 110 { usleep(500) }
            let before = String(line.prefix(n)), prompt = Prompt.make(context: "Notes from the team.", field: Field(before: before)), asked = now()
            if fixing { engine.fix(before, after: "Notes from the team.\n") { _ in if n == line.count { times.held.withLock { $0.fixes.append(now() - asked) } } } }
            let box = First()
            if !prompt.prefix.isEmpty {
                engine.suggest(prefix: prompt.prefix, fragment: prompt.fragment, composing: "") { result in
                    if result == nil || result?.gate != nil, box.take() { times.held.withLock { $0.suggestions.append(now() - asked) } }
                }
            }
        }
        let done = now()
        while now() < done + 3000 { usleep(5000) }
    }
    let warm = Times(), alone = Times(), beside = Times()
    type(lines[0], fixing: true, warm)
    for line in lines { type(line, fixing: false, alone); type(line, fixing: true, beside) }
    func say(_ name: String, _ all: [Double]) {
        let s = all.sorted()
        if !s.isEmpty { print("TIMING \(name): n=\(s.count) p50 \(Int(s[s.count / 2])) p95 \(Int(s[s.count * 95 / 100])) max \(Int(s.last!)) ms") }
    }
    say("suggestion alone", alone.held.withLock { $0.suggestions })
    say("suggestion beside a fix", beside.held.withLock { $0.suggestions })
    say("fixed line after the last key", beside.held.withLock { $0.fixes })
}
private final class First: @unchecked Sendable {
    private let used = Atomic<Bool>(false)
    func take() -> Bool { !used.exchange(true, ordering: .relaxed) }
}
