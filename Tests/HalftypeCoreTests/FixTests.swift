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

@Test func swapsOnlyWordsThatChange() throws {
    func make(_ typed: String, _ reading: String, keys: Int? = nil, before: String? = nil, mine: Set<String> = []) -> Fix? {
        Fix.make(before: before ?? typed, typed: typed, reading: .init(text: reading, keys: keys ?? typed.count), mine: mine)
    }
    #expect(make("see you there ", "See you there.") == nil, "case and punctuation are the writer's")
    #expect(make("hello", "") == nil)

    let fix = try #require(make("i shuold go home now ", "I should go home now"))
    #expect(fix.old == "uold go home now " && fix.new == "ould go home now " && fix.rest == 0, "from the first letter that differs, the last space and the small i kept")
    #expect(fix.changes == [.init(typed: "shuold", fixed: "should")])

    let going = try #require(make("so teh wrold is ro", "so the world", keys: 12))
    #expect(going.old == "eh wrold is ro" && going.new == "he world is ro" && going.rest == 6, "what isn't read yet goes back as it was typed")
    #expect(make("theweather is ", "the weather is")?.new == " weather is ")

    #expect(make("ask jiwon abuot it ", "ask join about it", mine: ["jiwon"]) == nil, "a word they've put back is never changed again")
    #expect(make("ask jiwon abuot it ", "ask jiwon about it", mine: ["jiwon"]) != nil)

    let curled = try #require(make("it's teh end ", "it's the end", before: "it’s teh end "))
    #expect(curled.old == "eh end " && curled.new == "he end ")
    // An empty side would leave a selection with nothing typed over it.
    let shorter = try #require(make("go home now qq ", "go home now"))
    #expect(!shorter.old.isEmpty && !shorter.new.isEmpty && "go home now qq ".dropLast(shorter.old.count) + shorter.new == "go home now ")
}

@Test func numbersAddressesAndMentionsAreLeftAlone() throws {
    func make(_ typed: String, _ reading: String) -> String? { Fix.make(before: typed, typed: typed, reading: .init(text: reading, keys: typed.count)).map { typed.dropLast($0.old.count) + $0.new } }
    #expect(make("it costs 4500 now ", "it costs 450 now") == nil)
    #expect(make("see example.con today ", "see example.com today") == nil)
    #expect(make("teh room is 4500 now ", "the room is 450 now") == "the room is 4500 now ", "and the slips around them are still fixed")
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
        done.settle("ask join about", [.init(typed: "jiwon", fixed: "join")])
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
