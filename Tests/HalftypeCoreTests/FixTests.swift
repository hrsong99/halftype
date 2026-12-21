import Testing
@testable import HalftypeCore

@Test func readsWhatWasTypedSinceTheKeptPart() throws {
    func open(_ before: String, _ kept: String = "") -> [String]? { Fix.open(before, kept: kept).map { [$0.context, $0.typed] } }
    #expect(open("helo wrold") == ["", "helo wrold"])
    #expect(open("A draft. helo", "A draft.") == ["A draft.", " helo"])
    #expect(open("A draft.", "A draft.") == nil, "nothing new")
    #expect(open("first line\nhelo") == ["first line\n", "helo"], "the caret's line only")
    #expect(open("좋아요 helo") == ["좋아요", " helo"], "after the last character that isn't a key")
    #expect(open("it’s teh") == ["", "it's teh"], "a curled quote is the key that typed it")
    #expect(open("a drift here", "a draft") == ["a", " drift here"], "taken back into the kept part: from that word's start")
    #expect(open("  12 ") == nil, "no letters")
    let long = try #require(Fix.open(String(repeating: "word ", count: 200), kept: ""))
    #expect(long.typed.count <= Fix.most && long.typed.hasPrefix(" word") && long.context.hasSuffix("word"))
    #expect(Fix.open(String(repeating: "word ", count: 201), kept: "")?.context == long.context, "the start holds as keys come")
}

/// A field that held nothing, then `before`, whose line reads as `reading`, all of it or its first `keys`.
private func make(_ before: String, _ reading: String, keys: Int? = nil, settled: Fix.Reading? = nil, mine: Set<String> = []) -> Fix? {
    Done("").line(before)?.ready(.init(settled: settled, likely: .init(text: reading, keys: keys ?? before.count), ending: nil), mine: mine)
}

@Test func swapsOnlyWordsThatChange() throws {
    #expect(make("see you there ", "See you there.") == nil, "case and punctuation are the writer's")
    #expect(make("hello", "") == nil)

    let fix = try #require(make("i shuold go home now ", "I should go home now"))
    #expect(fix.old == "uold go home now " && fix.new == "ould go home now ", "from the first letter that differs, the last space and the small i kept")

    let going = try #require(make("so teh wrold is ro", "so the world", keys: 12))
    #expect(going.old == "eh wrold is ro" && going.new == "he world is ro" && going.settles.text == "so the world", "what isn't read yet goes back as it was typed")
    #expect(make("theweather is ", "the weather is")?.new == " weather is ")

    #expect(make("ask jiwon abuot it ", "ask join about it", mine: ["jiwon"])?.settles.text == "ask jiwon about it", "a word they've put back is never changed again")
    #expect(make("ask jiwon ", "ask join", mine: ["jiwon"]) == nil)

    let curled = try #require(make("it’s teh end ", "it's the end"))
    #expect(curled.old == "eh end " && curled.new == "he end " && curled.settles.text == "it’s the end")
    #expect(make("it’s the end ", "it's the end") == nil)
    // An empty side would leave a selection with nothing typed over it.
    let shorter = try #require(make("go home now qq ", "go home now"))
    #expect(!shorter.old.isEmpty && !shorter.new.isEmpty && "go home now qq ".dropLast(shorter.old.count) + shorter.new == "go home now ")
}

/// A guess goes in at once, and the keys it was made from are read again with what follows.
@Suite struct LooseTests {
    /// Types on from `field`, has it read as these, and puts in what's ready.
    func go(_ field: inout String, _ done: inout Done, typing more: String, settled: Fix.Reading? = nil, likely: Fix.Reading?, ending: Fix.Reading? = nil) throws {
        field += more
        #expect(done.follow(before: field, after: "").isEmpty && !done.isOpen)
        let line = try #require(done.line(field))
        guard let fix = line.ready(.init(settled: settled, likely: likely, ending: ending)) else { return }
        field = field.dropLast(fix.old.count) + fix.new
        done.settle(fix.settles)
    }

    @Test func aGuessChangesAgainUntilItSettles() throws {
        var field = "", done = Done("")
        try go(&field, &done, typing: "it’s teh wether ", likely: .init(text: "it's the wether", keys: 16))
        #expect(field == "it’s the wether " && done.line(field)?.typed == "it's teh wether ", "read as it was typed")
        try go(&field, &done, typing: "is ni", likely: .init(text: "it's the weather is", keys: 18))
        #expect(field == "it’s the weather is ni")
        // Less sure than before: what stands there stays.
        try go(&field, &done, typing: "c", likely: .init(text: "it's the", keys: 8))
        #expect(field == "it’s the weather is nic")
        // The start settles as it stands, and nothing is typed. The rest can still change, and go back to as typed.
        try go(&field, &done, typing: "e", settled: .init(text: "it's the", keys: 8), likely: .init(text: "it's the weather is", keys: 18))
        #expect(field == "it’s the weather is nice")
        let line = try #require(done.line(field))
        #expect(line.context == "it’s the" && line.typed == " wether is nice")
        try go(&field, &done, typing: " ", likely: .init(text: " wether is nice", keys: 16))
        #expect(field == "it’s the wether is nice ")
    }

    @Test func onlyWhatIsLikelyGoesInAfterAGuess() throws {
        var field = "", done = Done("")
        try go(&field, &done, typing: "teh ", likely: .init(text: "the", keys: 4))
        try go(&field, &done, typing: "jiwon ", settled: .init(text: "the", keys: 3), likely: .init(text: "the", keys: 3), ending: .init(text: "the join", keys: 10))
        #expect(field == "the jiwon ")
        #expect(done.line(field)?.context == "the")
        // A comma in place of the space isn't going back.
        #expect(done.follow(before: "the jiwon", after: "").isEmpty && !done.isOpen)
    }

    @Test func aNumberAfterAFixLeavesItIn() throws {
        for (typed, read) in [("2pn ", "and 2pm"), ("2pn ", "and 2 pm")] {
            var field = "", done = Done("")
            try go(&field, &done, typing: "adn ", likely: .init(text: "and", keys: 4))
            try go(&field, &done, typing: typed, settled: .init(text: "and", keys: 3), likely: .init(text: read, keys: 8))
            #expect(field == "and 2pn " && done.line(field)?.context == "and")
        }
    }

    @Test func aFixReadBeforeItIsToldOfIsNotGoingBack() throws {
        var field = "", done = Done("")
        try go(&field, &done, typing: "so wether", likely: nil)
        try go(&field, &done, typing: " ", likely: .init(text: "so whether", keys: 10))
        let fix = try #require(done.line(field)?.ready(.init(settled: nil, likely: .init(text: "so weather", keys: 10), ending: nil)))
        _ = done.follow(before: "so weather", after: "")
        done.settle(fix.settles)
        #expect(!done.isOpen && done.line("so weather is")?.typed == "so wether is")
    }

    @Test func whatALineBreakOrAMentionEndsStaysAsItStands() throws {
        for more in ["\nand teh rest", " @jo teh rest"] {
            var field = "", done = Done("")
            try go(&field, &done, typing: "so teh wrold ", likely: .init(text: "so the world", keys: 13))
            field += more
            let line = try #require(done.line(field))
            #expect(line.context.hasPrefix("so the world ") && line.typed.hasSuffix("teh rest") && !line.typed.contains("so"))
        }
    }

    @Test func goingBackIntoAGuessTeachesAndEndsIt() throws {
        var field = "", done = Done("")
        try go(&field, &done, typing: "ask jiwon abuot ", likely: .init(text: "ask join about", keys: 16))
        #expect(field == "ask join about ")
        #expect(done.follow(before: "ask jiwon about ", after: "") == [.init(word: "jiwon", instead: "join", restored: true)])
        #expect(done.line("ask jiwon about it ")?.context == "ask jiwon about", "theirs now, and not read again")
    }
}

@Test func numbersAddressesAndMentionsAreLeftAlone() throws {
    func make(_ typed: String, _ reading: String) -> String? { HalftypeCoreTests.make(typed, reading).map { typed.dropLast($0.old.count) + $0.new } }
    #expect(make("it costs 4500 now ", "it costs 450 now") == nil)
    #expect(make("see example.con today ", "see example.com today") == nil)
    #expect(make("teh room is 4500 now ", "the room is 450 now") == "the room is 4500 now ", "and the slips around them are still fixed")
    #expect(make("adn 2pn ", "and 2pm") == "and 2pn ")
    for (typed, read) in [("meet at 5p mtoday ", "meet at 5pm today"), ("at5 pm ", "at 5pm"), ("the2 nd ", "the 2nd")] { #expect(make(typed, read) == nil, "no letter goes missing or comes twice") }
    #expect(Fix.open("hi @jo", kept: "") == nil && Fix.open("teh a/b cat", kept: "")?.typed == " cat" && Fix.open("note: teh cat", kept: "")?.typed == "note: teh cat")
    for code in ["@jo", "/head", ":smi", "#tag", "https://x.com/a", "**bold**", "a_b", "`ls`", "12:30"] { #expect(Fix.isCode(code), "\(code)") }
    for word in ["note:", "it's", "(so", "end.", "\"yes,\"", "well-read", ":)"] { #expect(!Fix.isCode(word), "\(word)") }
}

@Test func aKeyNotInTheFieldYetShows() {
    #expect(Fix.shows("so teh world", typed: "so teh world"))
    #expect(Fix.shows("a field with more. so teh world", typed: "eh world"))
    #expect(!Fix.shows("so teh worl", typed: "so teh world"), "the d is on its way")
    #expect(!Fix.shows("so teh wor", typed: "so teh world"))
    #expect(Fix.shows("it\u{2019}s\u{00A0}teh World", typed: "it's teh world"), "curled, capitalised or with a hard space by the host")
    #expect(!Fix.shows("hahahahahahahaha", typed: "hahahahahahahaha"), "two more could be missing, and it would look the same")
    #expect(!Fix.shows("the", typed: "e") && !Fix.shows("the", typed: ""), "after a click or a Backspace, too few to tell")
    #expect(!Fix.shows("so teh worl", typed: "so teh world", quiet: true) && !Fix.shows("so wil", typed: "so will", quiet: true), "a page that hangs, after a pause")
    #expect(Fix.shows("hahahahahahahaha", typed: "hahahahahahahaha", quiet: true) && Fix.shows("the", typed: "", quiet: true))
}

@Test func theContextIsCutInSteps() {
    let text = String(repeating: "abcd ", count: 300)
    #expect(Fix.tail("short") == "short")
    #expect(Fix.tail(text).count <= 800 && text.hasSuffix(Fix.tail(text)))
    #expect(Fix.tail(text + "more") == Fix.tail(text) + "more", "its start holds as text is added")
}

@Suite struct DoneTests {
    typealias Lesson = Done.Lesson
    /// "ask jiwon about it" with `jiwon` fixed into `join`, and more typed after.
    func fixed() -> Done {
        var done = Done("")
        #expect(done.follow(before: "ask jiwon about", after: "").isEmpty)
        done.settle(.init(text: "ask join about", changes: [.init(typed: "jiwon", fixed: "join")]))
        #expect(done.follow(before: "ask join about it", after: "").isEmpty)
        return done
    }

    @Test func puttingAWordBackTeachesIt() {
        var undone = fixed()
        #expect(undone.follow(before: "ask jiwon about it", after: "").isEmpty && undone.isOpen, "the last word may be half typed")
        #expect(undone.follow(before: "ask jiwon about it ", after: "") == [Lesson(word: "jiwon", instead: "join", restored: true)])
        #expect(!undone.isOpen && undone.text == "ask jiwon about it ", "and what they went back to is theirs")

        var retyped = fixed()
        for before in ["ask join ab", "ask join", "ask jo", "ask ", "ask J", "ask Jiwon"] { #expect(retyped.follow(before: before, after: "").isEmpty) }
        #expect(retyped.follow(before: "ask Jiwon ", after: "") == [Lesson(word: "Jiwon", instead: "join", restored: true)], "as they spell it")
    }

    @Test func aWordPutRightByHandIsToldWhenTheCaretIsBackOrTheMessageSent() {
        var back = fixed()
        #expect(back.follow(before: "ask jiw", after: " about it").isEmpty)
        #expect(back.follow(before: "ask jiwon about it.", after: "") == [Lesson(word: "jiwon", instead: "join", restored: true)])

        var sent = fixed()
        #expect(sent.follow(before: "ask jiwan", after: " about it").isEmpty)
        #expect(sent.leave() == [Lesson(word: "jiwan", instead: "join", restored: false)] && sent == Done(""))
        #expect(sent.leave().isEmpty)
    }

    @Test func anotherWordIsAChangeOfMind() {
        var done = fixed()
        #expect(done.follow(before: "ask ", after: "").isEmpty)
        #expect(done.follow(before: "ask everyone ", after: "").isEmpty && !done.isOpen)
    }

    @Test func lookingBackOrPastingTeachesNothing() {
        var looked = fixed()
        #expect(looked.follow(before: "ask", after: " join about it").isEmpty && looked.isOpen)
        #expect(looked.follow(before: "ask join about it", after: "").isEmpty && !looked.isOpen && looked.text == "ask join about")
        var pasted = fixed()
        #expect(pasted.follow(before: "something else entirely ", after: "", pasted: true).isEmpty && pasted.text == "something else entirely ")
    }
}

@Test func oneSlipIsAKeyWrongMissingExtraOrSwapped() {
    #expect(Fix.oneSlip("ws", "was") && Fix.oneSlip("you'rer", "you're") && Fix.oneSlip("teh", "the") && Fix.oneSlip("wprld", "World"))
    #expect(!Fix.oneSlip("priya", "pray") && !Fix.oneSlip("jiwon", "gown") && !Fix.oneSlip("same", "same") && !Fix.oneSlip("ab", "ba c"))
    #expect(Fix.oneSlip("", "a") && !Fix.oneSlip("abcd", "badc"))
}
