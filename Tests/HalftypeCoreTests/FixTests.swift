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

@Test func offersOnlyWhatIsWorthATab() throws {
    func make(_ typed: String, _ reading: String, before: String? = nil) -> Fix? { Fix.make(before: before ?? typed, typed: typed, reading: reading) }
    #expect(make("see you there ", "See you there.") == nil, "case and punctuation are the writer's")
    #expect(make("i want to go to the sto", "I want to go to the so") == nil, "the word at the caret may be half typed")
    #expect(make("i wnat to go to the sto", "I want to go to the store") != nil)
    #expect(make("see yuo.", "See you.") != nil, "a finished last word counts")
    #expect(make("hello", "") == nil)

    let fix = try #require(make("we shuold go home now ", "we should go home now"))
    #expect(fix.old == "uold go home now " && fix.new == "ould go home now ", "from the first character that differs, the last space kept")
    #expect(fix.words == ["we", "should", "go", "home", "now"] && fix.changed == [1] && !fix.cut)

    let late = try #require(make(" one two three four fvie. ", "one two three four five."))
    #expect(late.old == "vie. " && late.new == "ive. " && late.words == ["two", "three", "four", "five."] && late.changed == [3] && late.cut)

    let curled = try #require(make("it's teh end ", "it's the end", before: "it’s teh end "))
    #expect(curled.old == "eh end " && curled.new == "he end ")
    let early = try #require(make("its' teh ", "it's the", before: "its’ teh "))
    #expect(early.old == "s’ teh ", "what is replaced is the field's own text, curled quote and all")
    // An empty side would leave a selection with nothing typed over it.
    let shorter = try #require(make("go home now qq ", "go home now"))
    #expect(!shorter.old.isEmpty && !shorter.new.isEmpty && "go home now qq ".dropLast(shorter.old.count) + shorter.new == "go home now ")
}
