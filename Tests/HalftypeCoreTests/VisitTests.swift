import Testing
@testable import HalftypeCore

@Suite struct VisitTests {
    @Test func keepsWhatTheVisitAddedWithTheTextBeforeIt() throws {
        let reply = try #require(Visit.added(from: "> are we still on?", to: "> are we still on?\nyes, see you at noon"))
        #expect(reply.before == "> are we still on?" && reply.text == "\nyes, see you at noon")
        let middle = try #require(Visit.added(from: "Hi Sam,\n\nThanks", to: "Hi Sam,\n\nsorry for the wait. Thanks"))
        #expect(middle.before == "Hi Sam,\n\n" && middle.text == "sorry for the wait. ")
        #expect(Visit.added(from: "same text", to: "same text") == nil)
        #expect(Visit.added(from: "typed then erased", to: "typed") == nil)
        #expect(Visit.added(from: "aaa", to: "aaaa")?.text == "a")  // head and tail don't overlap
    }

    @Test func keepsTwoWordsTypedByHandNotPastesOrCodes() {
        #expect(Visit.keeps("sounds good to me", keys: 17))
        #expect(Visit.keeps("sounds good to me", keys: 9))       // Tabs' words count as keys too
        #expect(!Visit.keeps("sounds good to me", keys: 1))      // one ⌘V
        #expect(!Visit.keeps("hunter2", keys: 7))                // one word
        #expect(!Visit.keeps("482913", keys: 6))                 // a code
    }

    @Test func aReadThatAddsMoreThanItsKeysIsAPaste() {
        #expect(!Visit.pasted("o", keys: 1))
        #expect(!Visit.pasted("there", keys: 2))          // a host's autocorrect, or reads a few keys apart
        #expect(Visit.pasted("private pasted message", keys: 0))  // ⌘V over a selection
    }

    @Test func koreanTypedOnTwoSetPasses() {
        // 2-set: 안녕하세요 반가워요 is 22 keys for 10 syllables and a space.
        let text = "안녕하세요 반가워요"
        #expect(Visit.added(from: "", to: text)?.text == text)
        #expect(Visit.keeps(text, keys: 22))
    }

    @Test func theContextIsLaidOutAsThePromptIs() {
        #expect(Visit.context(screen: "", before: "Hi") == "Hi")
        #expect(Visit.context(screen: "Mina: lunch?", before: "") == "Mina: lunch?\n\n")
        #expect(Visit.context(screen: String(repeating: "x", count: 2000), before: "ok").count == Prompt.windowChars)
    }
}

@Test func whatAVisitWasTypedAsTakesVibeTypingsFixesBack() {
    let swaps = [Visit.Swap(at: 3, old: "teh wrold ", new: "the world "), Visit.Swap(at: 13, old: "q and a", new: "and a")]
    #expect(Visit.typed("so the world and a lot", undoing: swaps) == "so teh wrold q and a lot")
    #expect(Visit.typed("so the world q and a lot", undoing: swaps) == "so teh wrold q and a lot", "one undone, or never read, is as typed already")
    #expect(Visit.typed("so the earth and a lot", undoing: swaps) == nil, "edited over: no pair rather than a wrong one")
    #expect(Visit.typed("so", undoing: swaps) == nil)
    #expect(Visit.typed("same", undoing: []) == "same")
    #expect(Visit.Swap(at: 3, old: "teh wr", new: "the wr") == Visit.Swap(at: 3, old: "teh", new: "the"), "keys typed since the read aren't part of the fix")
    #expect(Visit.typed("so", undoing: [Visit.Swap(at: -1, old: "a", new: "b")]) == nil)
}

@Test func aVisitsHistoryKeepsEveryChangeWithRunsOfTypingAsOne() {
    #expect(Visit.edit(from: "so teh", to: "so the", ms: 5) == Visit.Edit(ms: 5, at: 4, old: "eh", new: "he"))
    #expect(Visit.edit(from: "same", to: "same") == nil)
    var history: [Visit.Edit] = []
    for (before, after) in [("", "s"), ("s", "so"), ("so", "so q"), ("so q", "so ")] { Visit.append(Visit.edit(from: before, to: after)!, to: &history) }
    #expect(history == [Visit.Edit(ms: 0, at: 0, old: "", new: "so q"), Visit.Edit(ms: 0, at: 3, old: "q", new: "")], "typed as one run, then erased")
    Visit.append(Visit.Edit(ms: 9, at: 3, old: "teh", new: "the", fix: true), to: &history)
    Visit.append(Visit.edit(from: "so the", to: "so the end")!, to: &history)
    #expect(history.count == 4, "a fix, and typing after it, are each their own")
    let erase = Visit.Edit(ms: 0, at: 8, old: "teh", new: "")
    #expect(Visit.within(erase, typedOver: "Notes:\n", "Notes:\nso teh") && Visit.within(Visit.Edit(ms: 0, at: 0, old: "", new: "x"), typedOver: "a", "a"))
    #expect(!Visit.within(Visit.Edit(ms: 0, at: 0, old: "Notes:\nso", new: "ok"), typedOver: "Notes:\n", "Notes:\nso teh"), "text from before the visit")
    #expect(Visit.within(Visit.edit(from: "\n", to: "s")!, typedOver: "\n", "\n"), "the newline an empty box holds isn't text")
    #expect(!Visit.within(Visit.edit(from: " old", to: "old")!, typedOver: " old", " old"), "a blank beside text from before is part of it")
    #expect(!Visit.within(Visit.edit(from: "so old now", to: "so now")!, typedOver: "old", "so old now"), "text from before, typed around, then taken out")
}
