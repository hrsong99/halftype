import AppKit
import CryptoKit
import HalftypeCore
import HalftypeEngine
import class SwiftUI.NSHostingView
import class SwiftUI.ImageRenderer
import struct SwiftUI.ProposedViewSize
import Synchronization
import Testing
@testable import HalftypeApp

@Suite struct SettingsTests {
    @Test func savedValuesKeepTheirMeaningAndRemovedOnesMapToTheNearest() {
        #expect(Often.saved("less") == .normal)
        #expect(Length.saved("medium") == .long)
        #expect(Often.saved(nil) == .always)
        #expect(Length.saved(nil) == .long)
        for o in Often.allCases { #expect(Often.saved(o.rawValue) == o) }
        for l in Length.allCases { #expect(Length.saved(l.rawValue) == l) }
        #expect(Often.allCases.map(\.rawValue) == ["always", "more", "normal"])
        #expect(Length.allCases.map(\.rawValue) == ["long", "short"])
    }
}

@Suite struct SlicingTests {
    @Test func slicesBySelectionNotLength() throws {
        let t3Empty = try #require(Reader.slice("\n", CFRange(location: 0, length: 0)))
        #expect(t3Empty.before == "" && t3Empty.after == "\n")
        let trailing = try #require(Reader.slice("hello\n", CFRange(location: 5, length: 0)))
        #expect(trailing.before == "hello" && trailing.after == "\n")
    }
    @Test func utf16Offsets() throws {
        let s = try #require(Reader.slice("a😀한b", CFRange(location: 4, length: 0)))
        #expect(s.before == "a😀한" && s.after == "b")
    }
    // Chromium's contenteditable, 2026-11-12: "ok " read as o, k, U+00A0 until the next letter came.
    @Test func aNoBreakSpaceIsASpaceSoTypingThroughAGhostKeepsIt() throws {
        let s = try #require(Reader.slice("look at\u{00A0}", CFRange(location: 8, length: 0)))
        #expect(s.before == "look at ")
        #expect(Follow.check(anchor: "look at", suggestion: " this issue?", field: Field(before: s.before, after: s.after))?.remainder == "this issue?")
    }
    @Test func selectionOrBadRangeGivesNothing() {
        #expect(Reader.slice("abc", CFRange(location: 1, length: 1)) == nil)
        #expect(Reader.slice("abc", CFRange(location: 9, length: 0)) == nil)
    }
}

@Suite struct PeekTapTests {
    @Test func aTapOfCtrlOptTogglesButAShortcutOrTypingDoesnt() {
        var tap = PeekTap()
        tap.key()  // typing before the tap
        #expect(tap.flags([.control]) == nil)
        #expect(tap.flags([.control, .option]) == nil)
        #expect(tap.flags([.option]) == false)
        #expect(tap.flags([]) == nil)
        // ⌃⌥←: a shortcut, not a tap.
        _ = tap.flags([.control, .option]); tap.key()
        #expect(tap.flags([]) == nil)
        // ⇧ too asks for the whole prompt; Caps Lock changes nothing; ⌘ spoils it.
        _ = tap.flags([.control, .option, .shift, .capsLock])
        #expect(tap.flags([.option, .shift, .capsLock]) == true)
        // Decided before ⇧ is let go: an Esc KeyTap swallows then can't make a tap of it again.
        _ = tap.flags([.shift])
        #expect(tap.flags([]) == nil)
        _ = tap.flags([.control, .option, .command])
        #expect(tap.flags([]) == nil)
        _ = tap.flags([.control])
        #expect(tap.flags([]) == nil)
        // ⌃ kept down after a tap: ⌃X then ⌥ is no second tap.
        _ = tap.flags([.control, .option])
        #expect(tap.flags([.control]) == false)
        tap.key()
        _ = tap.flags([.control, .option])
        #expect(tap.flags([.control]) == nil)
        #expect(tap.flags([]) == nil)
        // ⌃ then ⌥, never together, under a held ⇧.
        for held: NSEvent.ModifierFlags in [[.shift], [.shift, .control], [.shift], [.shift, .option], [.shift]] { #expect(tap.flags(held) == nil) }
        #expect(tap.flags([]) == nil)
    }
}

@Suite struct CaretTests {
    let frame = CGRect(x: 100, y: 100, width: 500, height: 100)
    @Test func markerThenPreviousEachOnlyWithHeight() {
        let marker = CGRect(x: 120, y: 110, width: 0, height: 16)
        #expect(Reader.caretRect(marker: marker, previous: nil, frame: frame) == marker)
        // The height-0 sentinel from the spike falls through to the previous character's right edge.
        let sentinel = CGRect(x: 0, y: 1080, width: 0, height: 0)
        let previous = CGRect(x: 130, y: 110, width: 8, height: 17)
        #expect(Reader.caretRect(marker: sentinel, previous: previous, frame: frame) == CGRect(x: 138, y: 110, width: 0, height: 17))
        #expect(Reader.caretRect(marker: sentinel, previous: sentinel, frame: frame) == nil)
        #expect(Reader.caretRect(marker: nil, previous: nil, frame: frame) == nil)
    }
    @Test func lineBoxUsesItsOrigin() {
        let box = CGRect(x: 120, y: 110, width: 300, height: 23)
        #expect(Reader.caretRect(marker: box, previous: nil, frame: frame)?.minX == 120)
    }
    @Test func outsideTheFieldIsNoCaret() {
        #expect(Reader.caretRect(marker: CGRect(x: 120, y: 400, width: 0, height: 16), previous: nil, frame: frame) == nil)
    }
}

@Suite struct CoordinateTests {
    @Test func flipsAroundPrimaryOnly() {
        // Primary 1000 high. A display above it has negative AX y, one below goes past 1000, and x carries through.
        let primary = GhostLayout.appKitRect(CGRect(x: 10, y: 20, width: 30, height: 40), primaryHeight: 1000)
        #expect(primary == CGRect(x: 10, y: 940, width: 30, height: 40))
        let above = GhostLayout.appKitRect(CGRect(x: 10, y: -500, width: 30, height: 40), primaryHeight: 1000)
        #expect(above == CGRect(x: 10, y: 1460, width: 30, height: 40))
        let belowLeft = GhostLayout.appKitRect(CGRect(x: -1920, y: 1200, width: 30, height: 40), primaryHeight: 1000)
        #expect(belowLeft == CGRect(x: -1920, y: -240, width: 30, height: 40))
    }
}

@Suite struct UnnamedFontTests {
    func spec(typed: Typed?, pitch: CGFloat? = nil) -> GhostSpec {
        GhostSpec(text: " brought forth on this continent a new nation", caret: CGRect(x: 200, y: 104, width: 0, height: 24),
                  frame: CGRect(x: 100, y: 100, width: 300, height: 200), fontSize: 18, fontName: nil, color: nil, lineLeft: 110,
                  typed: typed, linePitch: pitch, previousCharacter: "s", mayWrap: true)
    }

    // Widths as Chromium reported them on a page set in an 18 px monospaced web font (2026-11-11), and as the system font sets them.
    @Test func aMonospacedLineIsToldByItsWidth() {
        #expect(GhostLayout.look(spec(typed: Typed(text: ", our fath", width: 108)))?.design == .monospaced)
        #expect(GhostLayout.look(spec(typed: Typed(text: ", our fath", width: 72)))?.design == .default)
        #expect(GhostLayout.look(spec(typed: Typed(text: "our", width: 32))) == nil, "too few letters to tell")
        #expect(GhostLayout.look(spec(typed: Typed(text: ", our fath", width: 90))) == nil, "between the two: no guess")
        var mono = spec(typed: nil)
        mono.look = Look(design: .monospaced, zoom: 1, size: 18, caret: 24)
        #expect(GhostLayout.font(mono).isFixedPitch && abs(GhostLayout.font(mono).pointSize - 18) < 0.001)
    }

    // T3 Code's composer, as Chromium gave it (2026-11-18): inline code is a run of its own size.
    @Test func onlyALineInOneFontTellsTheFont() {
        let font = NSAttributedString.Key("AXFont"), sans: [String: Any] = ["AXFontSize": 14], code: [String: Any] = ["AXFontSize": 12.88]
        let line = NSMutableAttributedString(string: "Can you check ", attributes: [font: sans])
        #expect(Reader.setInOneFont(line, sans))
        line.append(NSAttributedString(string: "Window.swift", attributes: [font: code]))
        line.append(NSAttributedString(string: " and", attributes: [font: sans]))
        #expect(!Reader.setInOneFont(line, sans))
        #expect(!Reader.setInOneFont(NSAttributedString(string: "no font at all"), sans))
    }

    @Test func aLineNeverSaysTheWrongFont() {
        let mono = NSFont.monospacedSystemFont(ofSize: 18, weight: .regular), system = NSFont.systemFont(ofSize: 18)
        for (host, wrong) in [(mono, NSFontDescriptor.SystemDesign.default), (system, .monospaced)] {
            for text in ["wwww", "wwwwi", "wwwwii", "wwwwiiii", "illi", "a mill", "a million little lines"] {
                let width = (text as NSString).size(withAttributes: [.font: host]).width.rounded()
                #expect(GhostLayout.look(spec(typed: Typed(text: text, width: width)))?.design != wrong, "\(text) in \(host.fontName)")
            }
        }
    }

    // T3 Code, SF 14 (2026-11-14): Chromium's zoom scales the line as set at 14 pt (1.210 times as wide at 121%, 1.582 at 158%), under
    // carets of 20 and 26 pt, which say 118% and 153%. Serif, which fit the caret's leftover, is never the answer.
    func zoomed(_ text: String, zoom: CGFloat, caret: CGFloat) -> GhostSpec {
        var zoomed = spec(typed: Typed(text: text, width: width(text, zoom: zoom)))
        zoomed.fontSize = 14
        zoomed.caret.size.height = caret
        zoomed.webCaret = true
        return zoomed
    }

    func width(_ text: String, zoom: CGFloat) -> CGFloat { (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 14)]).width * zoom }

    // The ghost sets any text as wide as the page would, not only the line it was told from: SF fitted to an English line by its size
    // drew Korean after it 10% too wide at 158% (Codex review).
    @Test func aZoomedSystemFontGhostIsAsWideAsThePageWouldSetIt() {
        for (zoom, caret) in [(1.0, 16.0), (1.0, 17.0), (1.095, 18.0), (1.21, 20.0), (1.582, 26.0)] as [(CGFloat, CGFloat)] {
            for text in ["Can you check", "why the build failed on the", "it looks fine here, but", "이거 왜 안 되는지 한번"] {
                var spec = zoomed(text, zoom: zoom, caret: caret)
                // A short line can't always tell (13 letters under a caret rounded down, or Hangul, the same in both designs); the field
                // then keeps its last look, here none, so the ghost is the caret's.
                spec.look = GhostLayout.look(spec)
                #expect(spec.look?.design ?? .default == .default, "\(text) at \(zoom), caret \(caret)")
                guard spec.look != nil || zoom == 1 else { continue }
                for ghost in [text, "가나다라마바사아자차", " and then we can"] {
                    let drawn = (ghost as NSString).size(withAttributes: [.font: GhostLayout.font(spec)]).width
                    #expect(abs(drawn / width(ghost, zoom: zoom) - 1) < 0.002, "\(ghost) after \(text) at \(zoom), caret \(caret)")
                }
            }
        }
    }

    @Test func aLookHoldsOnlyWhileTheSizeAndCaretDo() throws {
        #expect(GhostLayout.look(zoomed("see the file here", zoom: 2.5, caret: 17)) == nil, "a chip: wider than either design at the caret's zoom")
        var later = zoomed("see the file here", zoom: 1.21, caret: 20)
        later.look = try #require(GhostLayout.look(later))
        let caretZoom = { (spec: GhostSpec) in spec.caret.height / NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: 14)) }
        later.caret.size.height = 21  // a new line whose caret rounds the other way: the same zoom
        #expect(abs(GhostLayout.font(later).pointSize - 14 * later.look!.zoom) < 0.001)
        later.caret.size.height = 18  // zoomed out a step, 121% to 109.5%, on a line too short to tell: the caret's band, unscaled
        #expect(abs(GhostLayout.font(later).pointSize - 14) < 0.001, "\(caretZoom(later))")
        later.caret.size.height = 26  // zoomed in twice
        #expect(abs(GhostLayout.font(later).pointSize - 14 * caretZoom(later)) < 0.001)
        later.caret.size.height = 20
        later.fontSize = 20  // the page's own size changed, at the same caret: the caret's zoom for 20 pt, not the look's 121%
        #expect(abs(GhostLayout.font(later).pointSize - 20 * 20 / NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: 20))) < 0.001)
    }

    @Test func aNamedFontIsNeverSecondGuessed() {
        var named = spec(typed: nil)
        named.fontName = "Helvetica"
        named.look = Look(design: .monospaced, zoom: 1.6, size: 18, caret: 24)
        #expect(GhostLayout.font(named).fontName == "Helvetica" && GhostLayout.font(named).pointSize == 18)
    }

    // Safari, 2026-11-11: Menlo 16 with line-height 1.6 reports a 25 pt caret, which the caret's height took for 134% zoom.
    @Test func aNamedFontsSizeIsTrustedHoweverTallTheCaret() {
        var safari = spec(typed: nil)
        safari.fontName = "Menlo-Regular"; safari.fontSize = 16; safari.webCaret = true; safari.caret.size.height = 25
        #expect(GhostLayout.font(safari).pointSize == 16)
        var chromium = spec(typed: nil)
        chromium.webCaret = true; chromium.fontSize = 14; chromium.caret.size.height = 26
        #expect(GhostLayout.font(chromium).pointSize > 14, "no name: Chromium's size is before page zoom")
    }

    // Safari, 2026-11-11: Georgia 20 at line-height 1.8, a caret 36 pt tall whose text's baseline was 32 pt below its top.
    @Test func aWebCaretInANamedFontSetsTheBaselineFromItsBottom() throws {
        var safari = spec(typed: nil)
        safari.fontName = "Georgia"; safari.fontSize = 20; safari.webCaret = true; safari.caret = CGRect(x: 200, y: 455, width: 0, height: 36)
        let line = "wall where the old roses"
        safari.typed = Typed(text: line, width: (line as NSString).size(withAttributes: [.font: NSFont(name: "Georgia", size: 20)!]).width.rounded())
        let layout = try #require(GhostLayout.make(safari))
        let baseline = layout.window.minY + layout.drawOrigin.y + layout.manager.location(forGlyphAt: layout.glyphs.location).y
            + layout.manager.lineFragmentRect(forGlyphAt: layout.glyphs.location, effectiveRange: nil).minY
        #expect(abs(baseline - (455 + 32)) < 1)
        var chromium = safari
        chromium.fontName = nil; chromium.typed = nil; chromium.caret.size.height = 23  // the page font's own box
        let centred = try #require(GhostLayout.make(chromium))
        #expect(centred.window.minY < layout.window.minY, "no name: centred on the box, as before")
    }

    @Test func wrappedLinesFollowTheHostsLineSpacing() throws {
        let layout = try #require(GhostLayout.make(spec(typed: nil, pitch: 27)))
        let first = layout.manager.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
        let last = layout.manager.lineFragmentRect(forGlyphAt: NSMaxRange(layout.glyphs) - 1, effectiveRange: nil)
        #expect(last.minY > first.minY && (last.minY - first.minY).truncatingRemainder(dividingBy: 27) == 0)
        let own = try #require(GhostLayout.make(spec(typed: nil, pitch: 400)))
        #expect(own.manager.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil).height < 27, "an implausible pitch is ignored")
    }
}

@Suite struct WrapTests {
    func spec(_ text: String, caretX: CGFloat, frame: CGRect, lineLeft: CGFloat? = 110, mayWrap: Bool = true) -> GhostSpec {
        GhostSpec(text: text, caret: CGRect(x: caretX, y: frame.minY + 4, width: 0, height: 17), frame: frame, fontSize: 14, fontName: nil, color: nil,
                  lineLeft: lineLeft, previousCharacter: "a", mayWrap: mayWrap)
    }
    let single = CGRect(x: 100, y: 100, width: 300, height: 26)
    let tall = CGRect(x: 100, y: 100, width: 300, height: 200)

    @Test func fitsOnOneLine() throws {
        let l = try #require(GhostLayout.make(spec(" are we there", caretX: 150, frame: single)))
        #expect(l.visibleText == " are we there")
    }
    @Test func singleLineCutsAtAWord() throws {
        let l = try #require(GhostLayout.make(spec(" one two three four five six seven", caretX: 300, frame: single)))
        #expect(l.visibleText != " one two three four five six seven")
        #expect(l.visibleText.hasPrefix(" one"))
        #expect(!l.visibleText.trimmingCharacters(in: .whitespaces).hasSuffix("thr"))
    }
    @Test func tallFieldWraps() throws {
        let text = " one two three four five six seven"
        let l = try #require(GhostLayout.make(spec(text, caretX: 300, frame: tall)))
        #expect(l.visibleText == text)
    }
    @Test func textBelowCaretKeepsItOnOneLine() throws {
        let text = " one two three four five six seven"
        let l = try #require(GhostLayout.make(spec(text, caretX: 300, frame: tall, mayWrap: false)))
        #expect(l.visibleText != text)
    }
    @Test func midWordWithNoRoomIsNoGhost() {
        #expect(GhostLayout.make(spec("continuation", caretX: 370, frame: single)) == nil)
        #expect(GhostLayout.make(spec("continuation", caretX: 370, frame: tall)) == nil)
    }
    @Test func noLineLeftMeansNoWrap() throws {
        let text = " one two three four five six seven"
        let l = try #require(GhostLayout.make(spec(text, caretX: 300, frame: tall, lineLeft: nil)))
        #expect(l.visibleText != text)
    }
    @Test func lineLeftOutsideTheFieldIsIgnored() throws {
        // T3 can report the whole pane as the line. Without a real left edge there's no wrapping.
        let text = " one two three four five six seven"
        let l = try #require(GhostLayout.make(spec(text, caretX: 300, frame: tall, lineLeft: 12)))
        #expect(l.visibleText != text)
    }
    @Test func windowIsWholePoints() throws {
        let l = try #require(GhostLayout.make(spec(" x", caretX: 150.4, frame: single)))
        #expect(l.window.origin.x == l.window.origin.x.rounded() && l.window.origin.y == l.window.origin.y.rounded())
    }
    /// Blink reports the font size before page zoom, while the caret is on screen.
    @Test func pageZoomScalesTheFontOnlyFromAWebCaret() {
        let line = NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: 14))
        func size(caretHeight: CGFloat, web: Bool) -> CGFloat {
            var s = spec(" x", caretX: 150, frame: tall)
            s.caret.size.height = caretHeight
            s.webCaret = web
            return GhostLayout.font(s).pointSize
        }
        #expect(abs(size(caretHeight: line * 1.5, web: true) - 21) < 0.01)
        #expect(abs(size(caretHeight: line * 1.25, web: true) - 17.5) < 0.01)  // Cmd-= twice in a browser.
        #expect(size(caretHeight: line, web: true) == 14)
        #expect(size(caretHeight: line * 1.1, web: true) == 14)  // Another font's glyph box at 100%.
        #expect(size(caretHeight: line * 1.5, web: false) == 14)  // A native rect, or a line box.
        #expect(abs(size(caretHeight: line * 0.86, web: true) - 14 * 0.86) < 0.01)  // The band is 1/1.15, about 0.87, below.
        // A page font whose line is 0.9 of ours: at 125% the ratio is 1.125, inside the band, so no change. At 150% the ghost
        // follows the caret, 1.35, not the zoom. Both are the estimate's known limits, for live step 20 to judge.
        #expect(size(caretHeight: line * 0.9 * 1.25, web: true) == 14)
        #expect(abs(size(caretHeight: line * 0.9 * 1.5, web: true) - 14 * 1.35) < 0.01)
    }
    @Test func aWebCaretIsASliverMidLine() {
        #expect(Reader.isWebCaret(marker: CGRect(x: 746, y: 969, width: 0, height: 16), before: "ab"))
        #expect(!Reader.isWebCaret(marker: CGRect(x: 738, y: 966, width: 702, height: 23), before: "ab"))  // T3's line box.
        #expect(!Reader.isWebCaret(marker: CGRect(x: 738, y: 966, width: 0, height: 23), before: "ab\n"))
        #expect(!Reader.isWebCaret(marker: CGRect(x: 738, y: 966, width: 0, height: 23), before: ""))
    }
}

@Suite struct ParagraphTests {
    @Test func theCaretIsMovedPastTheNewlinesTheRangesLeaveOut() {
        #expect(Reader.valueIndex(of: "abcdef", in: "abc\ndef") == 7)
        #expect(Reader.valueIndex(of: "abc", in: "a\nb\nc") == 5)
        #expect(Reader.valueIndex(of: "😀ab", in: "😀a\nb") == 5)
        #expect(Reader.valueIndex(of: "a\nbc", in: "a\nb\nc") == 5)  // A soft break is in both; a paragraph only in the value.
        #expect(Reader.valueIndex(of: "abX", in: "abc\ndef") == nil)
        #expect(Reader.valueIndex(of: "abcdefg", in: "abc\ndef") == nil)
    }
    /// `web`: the field has text markers, as Chromium's and WebKit's do and a native view's don't.
    func read(_ value: String, caret: Int, ranged: String?, web: Bool = true) -> Reading? {
        var range = CFRange(location: caret, length: 0)
        var attributes: [String: CFTypeRef] = ["AXRole": "AXTextArea" as CFString, "AXValue": value as CFString,
                                               "AXSelectedTextRange": AXValueCreate(.cfRange, &range)!]
        if web { attributes["AXSelectedTextMarkerRange"] = "marker" as CFString }
        return Reader.read(AXUIElementCreateSystemWide(), get: { attributes[$1] }, settable: { _ in true }, upTo: { _, _ in ranged })
    }
    @Test func secondParagraphReadsToTheCaret() {
        #expect(read("abc\ndef", caret: 6, ranged: "abcdef")?.field == Field(before: "abc\ndef", after: ""))
        #expect(read("a\nb\nc", caret: 3, ranged: "abc")?.field == Field(before: "a\nb\nc", after: ""))
        #expect(read("a\nb\nc", caret: 3, ranged: "abc")?.skipped == 2)
    }
    @Test func softBreaksAreLeftAlone() {
        #expect(read("ab\ncd", caret: 5, ranged: "ab\ncd")?.field == Field(before: "ab\ncd", after: ""))
        #expect(read("ab\ncd", caret: 5, ranged: "ab\ncd")?.skipped == 0)
    }
    @Test func aWebOffsetThatCantBeCheckedIsNotRead() {
        #expect(read("a\nb\nc", caret: 3, ranged: nil) == nil)  // Failed or timed out: would continue `b` with the caret after `c`.
        #expect(read("a\nb\nc", caret: 3, ranged: "a") == nil)  // Cut short, though it starts the value.
        #expect(read("abc\ndef", caret: 6, ranged: "abcxyz") == nil)  // Doesn't line up.
    }
    @Test func aFailedMarkerQueryIsNoProofOfNativeOffsets() {
        // Range read and marker query both fail, as a timed-out web view's do: still no reading.
        #expect(read("a\nb\nc", caret: 3, ranged: nil, web: false) == nil)
        #expect(read("a\nb\nc", caret: 3, ranged: "a", web: false) == nil)
        // A native view answers the range read, with the same text.
        #expect(read("ab\ncd", caret: 2, ranged: "ab", web: false)?.field == Field(before: "ab", after: "\ncd"))
    }
    @Test func rangeReadsAfterAlignmentAreAskedInTheHostsOwnOffsets() throws {
        let reading = try #require(read("abc\ndef", caret: 6, ranged: "abcdef"))
        let previous = try #require(Reader.previousRange(reading.field.before, skipped: reading.skipped))
        #expect(previous.location == 5 && previous.length == 1)  // `f`, at 5 of the host's 6, not 6.
        #expect(Reader.lineStart(reading.field.before, skipped: reading.skipped) == 3)  // `d`.
        let emoji = try #require(Reader.previousRange("a\nb😀", skipped: 1))
        #expect(emoji.location == 2 && emoji.length == 2)
        #expect(Reader.lineStart("abc", skipped: 0) == 0)
    }
}

@Suite struct PrimingTests {
    let enhanced = Priming.enhanced, manual = Priming.manual
    let start = Date(timeIntervalSince1970: 0)
    func process(_ pid: pid_t, launched: Double = 0) -> Priming.Process { .init(pid: pid, launched: Date(timeIntervalSince1970: launched)) }
    func ours(_ priming: Priming) -> Set<pid_t> { Set(priming.ours(launched: { _ in Date(timeIntervalSince1970: 0) })) }

    @Test func electronIsSetOnceAndKeptAtQuit() {
        var priming = Priming(), kinds = 0
        #expect(priming.next(process(1), now: start, kind: { kinds += 1; return manual }, voiceOver: { true }, isOn: { false }) == manual)
        #expect(priming.next(process(1), now: start + 60, kind: { kinds += 1; return manual }, voiceOver: { false }, isOn: { false }) == nil)
        #expect(kinds == 1 && ours(priming).isEmpty)
    }
    @Test func chromiumIsSetOnlyIfOffAndClearedOnlyIfOurs() {
        var priming = Priming()
        #expect(priming.next(process(1), now: start, kind: { enhanced }, voiceOver: { false }, isOn: { true }) == nil)
        #expect(priming.next(process(2), now: start, kind: { enhanced }, voiceOver: { false }, isOn: { false }) == enhanced)
        #expect(priming.next(process(3), now: start, kind: { enhanced }, voiceOver: { false }, isOn: { nil }) == enhanced)
        #expect(ours(priming) == [2, 3])
    }
    @Test func chromiumIsSetAgainOnlyPastItsWaitAndOnlyIfItReadsOff() {
        var priming = Priming(), reads = 0
        func next(_ pid: pid_t, _ t: Double, _ on: Bool?) -> String? {
            priming.next(process(pid), now: start + t, kind: { enhanced }, voiceOver: { false }, isOn: { reads += 1; return on })
        }
        #expect(next(1, 0, false) == enhanced)
        reads = 0
        #expect(next(1, 2, false) == nil && reads == 0)  // Within the wait a set would restart it, so the flag isn't even read.
        #expect(next(1, 4, nil) == nil)  // A failed read isn't "off".
        #expect(next(1, 8, false) == enhanced)
        #expect(next(1, 12, true) == nil)
        // Someone else's flag, cleared later and set by us, is then ours to clear.
        #expect(next(2, 0, true) == nil)
        #expect(next(2, 4, false) == enhanced)
        #expect(ours(priming).contains(2))
    }
    @Test func voiceOverIsAskedAtEachSetNotRemembered() {
        var priming = Priming(), voiceOver = true, kinds = 0
        func next(_ pid: pid_t, _ t: Double) -> String? {
            priming.next(process(pid), now: start + t, kind: { kinds += 1; return enhanced }, voiceOver: { voiceOver }, isOn: { false })
        }
        #expect(next(1, 0) == nil)  // On: VoiceOver holds the flag.
        voiceOver = false
        #expect(next(1, 1) == enhanced)  // Off: never set, so no wait to restart.
        #expect(next(2, 0) == enhanced)
        voiceOver = true
        #expect(next(2, 10) == nil)  // On again: not set again.
        #expect(kinds == 2)
    }
    @Test func aReusedPidIsANewProcessAndTheOldOneIsNotRestored() {
        var priming = Priming(), kinds = 0
        #expect(priming.next(process(7, launched: 100), now: start, kind: { kinds += 1; return enhanced }, voiceOver: { false }, isOn: { false }) == enhanced)
        // The browser quit and pid 7 went to a native app.
        #expect(priming.next(process(7, launched: 200), now: start + 1, kind: { kinds += 1; return nil }, voiceOver: { false }, isOn: { false }) == nil)
        #expect(kinds == 2)
        #expect(priming.ours(launched: { _ in Date(timeIntervalSince1970: 200) }).isEmpty)
        #expect(priming.ours(launched: { _ in Date(timeIntervalSince1970: 100) }) == [7])
        #expect(priming.ours(launched: { _ in nil }).isEmpty)  // Gone.
    }
    @Test func anUnknownLaunchTimeIsNeverTheSameProcess() {
        var priming = Priming(), kinds = 0
        func next(_ p: Priming.Process, _ t: Double) -> String? {
            priming.next(p, now: start + t, kind: { kinds += 1; return enhanced }, voiceOver: { false }, isOn: { false })
        }
        let unknown = Priming.Process(pid: 7, launched: nil)
        #expect(next(unknown, 0) == enhanced)
        #expect(next(unknown, 1) == nil)  // One binding still sets it once.
        #expect(priming.ours(launched: { _ in nil }).isEmpty)  // Never restored: pid 7 may be another app's by quit.
        priming.bound(unknown)
        #expect(next(unknown, 2) == enhanced && kinds == 2)  // Bound again, it's primed again.
        let known = process(8, launched: 5)
        #expect(next(known, 0) == enhanced)
        priming.bound(known)
        #expect(next(known, 1) == nil && kinds == 3)  // A known process keeps what was learnt.
    }
    @Test func nativeAppsAreAskedOnceAndGetNothing() {
        var priming = Priming(), kinds = 0
        for t in [0.0, 5, 10] {
            #expect(priming.next(process(1), now: start + t, kind: { kinds += 1; return nil }, voiceOver: { false }, isOn: { false }) == nil)
        }
        #expect(kinds == 1 && ours(priming).isEmpty)
    }
    @Test func aBurstOfInputAgainstABlockedHostRunsOneRecoveryAndThenAgain() {
        let queue = DispatchQueue(label: "test.heal"), gate = DispatchSemaphore(value: 0), job = OneAtATime()
        let runs = Atomic<Int>(0), seenByBind = Atomic<Int>(-1)
        job.run(on: queue) { gate.wait(); runs.add(1, ordering: .relaxed) }  // A host that doesn't answer.
        for _ in 0..<100 { job.run(on: queue) { runs.add(1, ordering: .relaxed) } }
        queue.async { seenByBind.store(runs.load(ordering: .relaxed), ordering: .relaxed) }  // A bind after the burst.
        gate.signal()
        queue.sync {}
        #expect(runs.load(ordering: .relaxed) == 1 && seenByBind.load(ordering: .relaxed) == 1)
        job.run(on: queue) { runs.add(1, ordering: .relaxed) }
        queue.sync {}
        #expect(runs.load(ordering: .relaxed) == 2)
    }
    @Test func chromiumIsKnownByItsRendererHelper() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("halftype-bundles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        func make(_ path: String) throws { try FileManager.default.createDirectory(at: dir.appendingPathComponent(path), withIntermediateDirectories: true) }
        try make("Chat.app/Contents/Frameworks/Chat Helper (Renderer).app")  // Electron.
        try make("Browser.app/Contents/Frameworks/Browser Framework.framework/Versions/1.2.3/Helpers/Browser Helper (Renderer).app")
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("Browser.app/Contents/Frameworks/Browser Framework.framework/Versions/Current").path,
                                                   withDestinationPath: "1.2.3")
        try make("Notes.app/Contents/Frameworks/Sparkle.framework/Versions/B/Helpers/Updater.app")
        try make("Bare.app/Contents/MacOS")
        #expect(Priming.shipsChromium(dir.appendingPathComponent("Chat.app")))
        #expect(Priming.shipsChromium(dir.appendingPathComponent("Browser.app")))
        #expect(!Priming.shipsChromium(dir.appendingPathComponent("Notes.app")))
        #expect(!Priming.shipsChromium(dir.appendingPathComponent("Bare.app")))
        #expect(!Priming.shipsChromium(dir.appendingPathComponent("Missing.app")))
    }
}

@Suite struct KeyTests {
    func decide(_ code: Int64, _ flags: CGEventFlags = [], armed: Bool = true, type: CGEventType = .keyDown) -> KeyTap.Decision {
        KeyTap.decide(type: type, keyCode: code, flags: flags, armed: armed)
    }
    @Test func tabOnlyWhenArmed() {
        #expect(decide(48) == .accept(all: false))
        #expect(decide(48, .maskShift) == .accept(all: true))
        #expect(decide(48, armed: false) == .pass)
        #expect(decide(48, .maskCommand) == .pass)
        #expect(decide(48, [.maskShift, .maskAlternate]) == .pass)
        #expect(decide(0) == .pass)
    }
    @Test func escStopsAtAnArmedGhostAndForceQuitNeverDoes() {
        #expect(decide(53) == .dismiss(swallow: true))
        #expect(decide(53, armed: false) == .dismiss(swallow: false))
        #expect(decide(53, .maskShift) == .dismiss(swallow: true))
        #expect(decide(53, [.maskCommand, .maskAlternate]) == .dismiss(swallow: false))
    }
    func typing(_ text: String, code: CGKeyCode = 17) -> CGEvent {
        let event = key(code)
        let units = Array(text.utf16)
        event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        return event
    }
    @Test func typingTheGhostsNextLetterIsReportedForTheDrawingAndStillDisarms() {
        let through = Mutex<[String]>([])
        let tap = KeyTap()
        tap.onTypedThrough = { drawing, text, _ in through.withLock { $0.append("\(drawing):\(text)") } }
        #expect(tap.arm(.init(pid: pid, ghost: Ghost(remainder: "there friend"), typesKeys: false, committed: "hello ", before: "hello ", drawing: 3), generation: tap.generation))
        _ = press(tap, typing("o"))  // An ordinary English letter first, which `composes` counts as a letter key.
        #expect(through.withLock { $0 }.isEmpty)
        #expect(tap.arm(.init(pid: pid, ghost: Ghost(remainder: "there friend"), typesKeys: false, committed: "hello ", before: "hello ", drawing: 3), generation: tap.generation))
        #expect(!press(tap, typing("t")).swallowed, "the host types it")
        #expect(tap.state.withLock { $0.armed } == nil, "Tab waits for the host to confirm the letter: a web editor may have eaten it")
        #expect(!press(tap, key(48)).swallowed)
        #expect(through.withLock { $0 } == ["3:t"], "after another letter key, still reported")
        armed(tap, Ghost(remainder: "t"))
        _ = press(tap, typing("t"))
        armed(tap, Ghost(remainder: "there"), typesKeys: true)
        _ = press(tap, typing("t"))
        #expect(through.withLock { $0 } == ["3:t"], "not the last letter, nor 2-set, which the input method recomposes")
    }
    @Test func aTabReportsTheDrawingItWasTakenFromAndTheRestKeepsIt() {
        let drawings = Mutex<[Int]>([])
        let tap = KeyTap()
        tap.onAccept = { _, _, _, _, _, drawing in drawings.withLock { $0.append(drawing) } }
        #expect(tap.arm(.init(pid: pid, ghost: Ghost(remainder: " very very good"), typesKeys: false, committed: "hello", before: "hello", drawing: 7), generation: tap.generation))
        _ = press(tap, key(48))
        _ = press(tap, key(48))  // Before any redraw: the rest after a Tab, still on drawing 7.
        #expect(drawings.withLock { $0 } == [7, 7], "a glint is matched to the drawing its words were on, and skipped after a redraw")
    }
    @Test func anAcceptIsReportedAndNothingElseIs() {
        let accepts = Atomic<Int>(0), taken = Mutex("")
        let tap = KeyTap()
        tap.onAccept = { _, _, _, _, text, _ in accepts.add(1, ordering: .relaxed); taken.withLock { $0 = text ?? "" } }
        #expect(!press(tap, key(48)).swallowed && accepts.load(ordering: .relaxed) == 0)  // No ghost: the app's Tab.
        armed(tap, Ghost(remainder: " there"))
        _ = press(tap, key(53))
        #expect(accepts.load(ordering: .relaxed) == 0)
        armed(tap, Ghost(remainder: " there"))
        #expect(press(tap, key(48)).swallowed && accepts.load(ordering: .relaxed) == 1)
        #expect(taken.withLock { $0 } == " there", "what was typed, for the glint over it")
    }
    @Test func escHidesTheGhostOnceThenIsTheApps() {
        let dismissed = Atomic<Int>(0)
        let tap = KeyTap()
        tap.onDismiss = { dismissed.add(1, ordering: .relaxed) }
        armed(tap, Ghost(remainder: " there"))
        #expect(press(tap, key(53)).swallowed)
        #expect(tap.state.withLock { $0.armed == nil } && dismissed.load(ordering: .relaxed) == 1)
        #expect(!press(tap, key(53)).swallowed)
    }
    @Test func theLessonsHearWhichKeyTookOrHidTheGhost() {
        let heard = Mutex<[KeyTap.Taught]>([])
        let tap = KeyTap()
        tap.onTaught = { key in heard.withLock { $0.append(key) } }
        _ = press(tap, key(53))  // No ghost: the app's Esc, no lesson.
        armed(tap, Ghost(remainder: " there now"))
        _ = press(tap, key(48))
        armed(tap, Ghost(remainder: " there now"))
        _ = press(tap, key(48, flags: .maskShift))
        armed(tap, Ghost(remainder: " there now"))
        _ = press(tap, key(53))
        #expect(heard.withLock { $0 } == [.tab, .shiftTab, .esc])
    }
    @Test func aLessonsGhostAnswersOnlyItsKeyInOurWindow() {
        let heard = Mutex<[KeyTap.Taught]>([]), refused = Mutex<[KeyTap.Taught]>([])
        let tap = KeyTap()
        tap.onTaught = { key in heard.withLock { $0.append(key) } }
        tap.onRefused = { key in refused.withLock { $0.append(key) } }
        tap.state.withLock { $0.only = .shiftTab }
        let ours = getpid()
        armed(tap, Ghost(remainder: " there now"), pid: ours)
        #expect(press(tap, key(48, pid: ours)).swallowed, "Tab does nothing, not even a tab")
        #expect(press(tap, key(53, pid: ours)).swallowed)
        #expect(tap.state.withLock { $0.armed != nil }, "the ghost stays up")
        _ = press(tap, key(48, pid: ours, flags: .maskShift))
        #expect(heard.withLock { $0 } == [.shiftTab] && refused.withLock { $0 } == [.tab, .esc])
        // Another app's ghost is untouched by the lesson.
        armed(tap, Ghost(remainder: " there now"))
        _ = press(tap, key(48))
        #expect(heard.withLock { $0 } == [.shiftTab, .tab])
    }
    @Test func escAimedAtAnotherAppIsThatApps() {
        let tap = KeyTap()
        armed(tap, Ghost(remainder: " there"))
        #expect(!press(tap, key(53, pid: 99)).swallowed)
        #expect(tap.state.withLock { $0.armed == nil })
    }
    @Test func reenables() {
        #expect(decide(0, type: .tapDisabledByTimeout, ) == .reenable)
        #expect(decide(0, armed: false, type: .tapDisabledByUserInput) == .reenable)
    }
    @Test func onlyALetterOrABackspaceFromOneKeepsASyllableOpen() {
        func composes(after was: Bool = false, _ code: Int64, _ flags: CGEventFlags = [], type: CGEventType = .keyDown) -> Bool {
            KeyTap.composes(after: was, type: type, keyCode: code, flags: flags)
        }
        #expect(composes(5))
        #expect(composes(5, .maskShift))
        #expect(!composes(5, .maskCommand))
        #expect(!composes(after: true, 49))  // space
        #expect(composes(after: true, 51))  // delete, from a live syllable
        #expect(!composes(after: false, 51))
        #expect(!composes(after: true, 123))  // left arrow
        #expect(!composes(after: true, 5, type: .leftMouseDown))
    }

    // The transaction, through the callback's own code, with events no one receives.
    let pid: pid_t = 4242
    func key(_ code: CGKeyCode, pid target: pid_t = 4242, flags: CGEventFlags = []) -> CGEvent {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)!
        event.flags = flags
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(target))
        return event
    }
    func armed(_ tap: KeyTap, _ ghost: Ghost, typesKeys: Bool = false, committed: String = "hello", pid target: pid_t? = nil) {
        #expect(tap.arm(.init(pid: target ?? pid, ghost: ghost, typesKeys: typesKeys, committed: committed, before: committed), generation: tap.generation))
    }
    /// Text of Unicode events, jamo by key code.
    func press(_ tap: KeyTap, _ event: CGEvent, type: CGEventType = .keyDown) -> (swallowed: Bool, posted: [CGEvent]) {
        var posted: [CGEvent] = []
        let swallowed = tap.handle(type, event) { posted.append($0) }
        return (swallowed, posted)
    }
    func unicode(_ events: [CGEvent]) -> String {
        events.filter { Inserter.carriers.contains(CGKeyCode($0.getIntegerValueField(.keyboardEventKeycode))) && $0.type == .keyDown }  // Not 0 alone: a finger may be on A as this runs.
        .map {
            var length = 0, units = [UniChar](repeating: 0, count: 32)
            $0.keyboardGetUnicodeString(maxStringLength: 32, actualStringLength: &length, unicodeString: &units)
            return String(utf16CodeUnits: units, count: length)
        }.joined()
    }

    @Test func tabPostsAndSwallowsWithNoQueueAndDoubleTabNeedsNoRead() {
        let tap = KeyTap()
        armed(tap, Ghost(remainder: " there friend"))
        let first = press(tap, key(48))
        #expect(first.swallowed && unicode(first.posted) == " there")
        let second = press(tap, key(48))
        #expect(second.swallowed && unicode(second.posted) == " friend")
        #expect(tap.state.withLock { $0.armed == nil && $0.pending?.to == "hello there friend" && $0.pending?.from == "hello" })
        #expect(press(tap, key(48)).posted.isEmpty)  // Nothing left: held a moment for the next ghost, typing nothing.
    }
    @Test func aFastTabAfterTheLastWordIsHeldForTheNextGhost() {
        let tap = KeyTap()
        armed(tap, Ghost(remainder: " there"))
        #expect(unicode(press(tap, key(48)).posted) == " there")
        let generation = tap.generation
        let held = press(tap, key(48))  // Before the next ghost: ours, typing nothing, and no input.
        #expect(held.swallowed && held.posted.isEmpty && tap.generation == generation)
        #expect(!press(tap, key(48, pid: 99)).swallowed)  // Another app's Tab is its own.
        #expect(!press(tap, key(48, flags: .maskShift)).swallowed)  // Shift-Tab back a field is the app's, and ends the hold.
        #expect(!press(tap, key(48)).swallowed)
        armed(tap, Ghost(remainder: " there"))
        _ = press(tap, key(48))
        armed(tap, Ghost(remainder: " friend"))
        #expect(unicode(press(tap, key(48)).posted) == " friend")
        _ = press(tap, key(0))  // Any other key ends the hold.
        #expect(!press(tap, key(48)).swallowed)
    }
    @Test func theHoldEndsByItself() {
        let tap = KeyTap()
        tap.state.withLock { $0.holdFor = 0 }  // A host that refused the insert: no next ghost comes.
        armed(tap, Ghost(remainder: " there"))
        _ = press(tap, key(48))
        #expect(!press(tap, key(48)).swallowed)
    }
    @Test func tabThenReturnKeepsItsOrderAndDisarms() {
        let tap = KeyTap()
        armed(tap, Ghost(remainder: " there friend"))
        #expect(press(tap, key(48)).swallowed)
        let enter = press(tap, key(36))
        #expect(!enter.swallowed && enter.posted.isEmpty)
        #expect(!press(tap, key(48)).swallowed)
    }
    @Test func anyOtherKeyOrClickLeavesTabToTheApp() {
        for (type, event) in [(CGEventType.keyDown, key(0)), (.leftMouseDown, key(0)), (.rightMouseDown, key(0)), (.tapDisabledByTimeout, key(0))] {
            let tap = KeyTap()
            armed(tap, Ghost(remainder: " there"))
            _ = press(tap, event, type: type)
            let tab = press(tap, key(48))
            #expect(!tab.swallowed && tab.posted.isEmpty)
        }
    }
    @Test func onlyAnAcceptKeepsWhatTheLastAcceptPredicted() {
        func pending(_ tap: KeyTap) -> Bool { tap.state.withLock { $0.pending != nil } }
        for (type, event, code) in [(CGEventType.keyDown, key(51), "backspace"), (.keyDown, key(0), "letter"), (.leftMouseDown, key(0), "click"),
                                    (.keyDown, key(48, pid: 99), "another app's Tab"), (.keyDown, key(48, flags: .maskCommand), "cmd-Tab")] {
            let tap = KeyTap()
            armed(tap, Ghost(remainder: " there friend"))
            _ = press(tap, key(48))
            #expect(pending(tap), "\(code)")
            _ = press(tap, event, type: type)
            #expect(!pending(tap), "\(code)")
        }
        let tap = KeyTap()
        armed(tap, Ghost(remainder: " there friend"))
        _ = press(tap, key(48))
        _ = press(tap, key(48))  // Still the same run of inserts.
        #expect(pending(tap))
        tap.invalidate()  // Focus moved.
        #expect(!pending(tap))
    }
    @Test func optionAndControlTabPassAndDisarmShiftAloneAcceptsAll() {
        for flags in [CGEventFlags.maskAlternate, .maskControl, .maskCommand, [.maskShift, .maskAlternate], [.maskShift, .maskControl]] {
            let tap = KeyTap()
            armed(tap, Ghost(remainder: " there friend"))
            let tab = press(tap, key(48, flags: flags))
            #expect(!tab.swallowed && tab.posted.isEmpty)
            #expect(tap.state.withLock { $0.armed == nil })
        }
        let tap = KeyTap()
        armed(tap, Ghost(remainder: " there friend"))
        #expect(unicode(press(tap, key(48, flags: .maskShift)).posted) == " there friend")
    }
    @Test func shiftTabSharesTheHangulPlanAndCarriesExactlyTheFlagsOfEachKey() {
        let tap = KeyTap()
        armed(tap, Ghost(keys: "ㄴ", composing: "한", remainder: " 있어 값"), typesKeys: true, committed: "그 ")
        // Caps Lock on and Shift held, as in the event that reaches the tap: neither may reach what it posts.
        let posted = press(tap, key(48, flags: [.maskShift, .maskAlphaShift])).posted
        #expect(posted.filter { $0.type == .keyDown }.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [1, 49, 2, 37, 17, 2, 38, 49, 15, 40, 12, 17])
        #expect(tap.state.withLock { $0.pending?.to == "그 한 있어 값" })
        #expect(posted.count == 24)  // Down and up, both carrying the flags.
        for (index, event) in posted.enumerated() {
            // ㅆ is the only shifted key: strokes 5 of 12.
            #expect(event.flags == (index / 2 == 4 ? .maskShift : []), "\(index)")
            #expect(event.getIntegerValueField(.eventSourceUserData) == KeyTap.ownEvent)
        }
        let tap2 = KeyTap()
        armed(tap2, Ghost(remainder: " there"))
        #expect(press(tap2, key(48, flags: [.maskShift, .maskAlphaShift])).posted.allSatisfy { $0.flags == [] })
    }
    @Test func ourOwnEventsReplayedMoveNothing() {
        let tap = KeyTap()
        armed(tap, Ghost(keys: "ㄴ", composing: "한", remainder: " 다음 날"), typesKeys: true, committed: "그 ")
        let posted = press(tap, key(48)).posted
        let before = tap.state.withLock { ($0.generation, $0.armed?.ghost.remainder, $0.composing, $0.pending?.to) }
        for event in posted {
            let replay = press(tap, event, type: event.type)
            #expect(!replay.swallowed && replay.posted.isEmpty)
        }
        let after = tap.state.withLock { ($0.generation, $0.armed?.ghost.remainder, $0.composing, $0.pending?.to) }
        #expect(before == after)
    }
    @Test func aHideAloneLeavesASnapshotGoodAndInputDoesnt() {
        let tap = KeyTap()
        let read = tap.generation
        tap.disarm()
        #expect(tap.arm(.init(pid: pid, ghost: Ghost(remainder: "x"), typesKeys: false, committed: "", before: ""), generation: read))
        _ = press(tap, key(0))
        #expect(!tap.arm(.init(pid: pid, ghost: Ghost(remainder: "x"), typesKeys: false, committed: "", before: ""), generation: read))
    }
    @Test func anotherAppsTabPasses() {
        let tap = KeyTap()
        armed(tap, Ghost(remainder: " there"))
        let tab = press(tap, key(48, pid: 99))
        #expect(!tab.swallowed && tab.posted.isEmpty)
    }
    @Test func aStaleDrawCantArm() {
        let tap = KeyTap()
        let before = tap.generation
        tap.invalidate()
        #expect(!tap.arm(.init(pid: pid, ghost: Ghost(remainder: "x"), typesKeys: false, committed: "", before: ""), generation: before))
        let keyed = tap.generation
        _ = press(tap, key(0))
        #expect(!tap.arm(.init(pid: pid, ghost: Ghost(remainder: "x"), typesKeys: false, committed: "", before: ""), generation: keyed))
    }
    @Test func hangulIsTypedAndLeavesTheLastSyllableOpen() {
        let tap = KeyTap()
        armed(tap, Ghost(keys: "ㄴ", composing: "한", remainder: " 다음, 3"), typesKeys: true, committed: "그 ")
        let posted = press(tap, key(48)).posted.filter { $0.type == .keyDown }
        #expect(posted.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [1, 49, 14, 40, 2, 46, 0])  // ㄴ space ㄷㅏㅇㅡㅁ
        #expect(tap.state.withLock { $0.composing && $0.pending?.to == "그 한 다음" })
        _ = press(tap, key(48))  // Ends in a digit: nothing open.
        #expect(tap.state.withLock { !$0.composing })
    }
    @Test func typableStopsAtWhatTheLayoutCantType() {
        #expect(TwoSetLayout.typable("전거 file") == "전거")
        #expect(TwoSetLayout.typable(" 다음, 3시에!") == " 다음, 3시에!")
        #expect(TwoSetLayout.typable(" file") == "")
        #expect(TwoSetLayout.typable(", file") == "")
        #expect(TwoSetLayout.typable("끝 😀") == "끝")
    }
    @Test func rightToLeftOnTheCaretsLineIsNoGhost() {
        #expect(Reader.isRightToLeft("hello שלום", " x"))
        #expect(Reader.isRightToLeft("hello", " مرحبا"))
        #expect(!Reader.isRightToLeft("שלום\nhello", " 안녕"))
    }
    @Test func twoSetCoversEveryJamoTheCoreCanAskFor() throws {
        // All the keys of every syllable, by Hangul's own tables.
        for scalar in stride(from: 0xAC00, through: 0xD7A3, by: 1) {
            let keys = Hangul.keys(String(Unicode.Scalar(UInt32(scalar))!))
            #expect(TwoSetLayout.strokes(keys) != nil, "\(keys)")
        }
        #expect(TwoSetLayout.strokes("ㅃ")?.first?.shift == true && TwoSetLayout.strokes("ㅂ")?.first?.shift == false)
        #expect(TwoSetLayout.strokes("a") == nil)
        #expect(TwoSetLayout.strokes("?")?.first?.shift == true && TwoSetLayout.strokes(" ")?.first?.code == 49)
    }
    /// Text sent as a key that's down is taken for its repeat and lost, as fixes right after an A were.
    @Test func textIsNeverSentAsAKeyThatIsDown() {
        #expect(Inserter.carrier { _ in false } == 0)
        #expect(Inserter.carrier { $0 == 0 } == 1)
        #expect(Inserter.carrier { $0 < 2 } == 2)
    }

    @Test func chunksKeepCharactersWhole() {
        let family = "👨‍👩‍👧‍👦"
        let text = String(repeating: "한", count: 15) + family + "abc"
        let chunks = Inserter.chunks(text)
        #expect(chunks.allSatisfy { $0.count <= Inserter.chunkUnits || String(utf16CodeUnits: $0, count: $0.count) == family })
        #expect(chunks.map { String(utf16CodeUnits: $0, count: $0.count) }.joined() == text)
        #expect(!chunks.contains { $0.last.map(UTF16.isLeadSurrogate) ?? false })
    }
}

/// A tap with a port no event reaches, whose system can refuse it, and whose obstacle is the test's to set.
final class FakeTap: KeyTap, @unchecked Sendable {
    let refusals = Atomic<Int>(0), attempts = Atomic<Int>(0)
    let blocked = Mutex<Obstacle?>(nil)
    override var obstacle: Obstacle? { blocked.withLock { $0 } }
    override func createPort() -> CFMachPort? {
        attempts.add(1, ordering: .relaxed)
        if refusals.load(ordering: .relaxed) > 0 {
            refusals.subtract(1, ordering: .relaxed)
            return nil
        }
        return CFMachPortCreate(nil, { _, _, _, _ in }, nil, nil)
    }
}

/// The real `show`, never ordered onto the screen.
final class QuietPanel: GhostPanel {
    var stranded = false
    /// Runs inside a draw, as input arriving mid-draw does; `refuses` makes the draw find no room.
    var onShow: (() -> Void)?
    var refuses = false
    /// Draws only this many characters, as a narrow field does.
    var fits: Int?
    override var isOnActiveSpace: Bool { !stranded }
    override func show(_ spec: GhostSpec) -> String? {
        onShow?()
        guard !refuses, let drawn = super.show(spec) else { return nil }
        return fits.map { String(drawn.prefix($0)) } ?? drawn
    }
    override func orderFrontRegardless() {}
}

final class CountingCompleter: Completer, @unchecked Sendable {
    let text: String
    let asks = Atomic<Int>(0), unloads = Atomic<Int>(0)
    var onAsk: (@Sendable () -> Void)?
    var gate: Double? = 0
    /// False answers nil, the model's "nothing to suggest".
    var answers = true
    /// True answers, then stops short with nil, as a decode failure after streaming does.
    var stopsShort = false
    /// True answers word by word, as the engine streams once the first word has passed the gate.
    var streams = false
    init(_ text: String) { self.text = text }
    /// The words it puts right, as `Fixer` would: a word has settled once another has followed it. And every line asked about.
    var slips: [String: String] = [:]
    /// True is likely right about a word as soon as it ends, as `Fixer` mostly is; false waits for the next.
    var guesses = false
    /// Told of each answer, to hold it back as a model that takes its time would.
    var answering: (@Sendable (_ answer: @escaping @Sendable () -> Void) -> Void) = { $0() }
    let lines = Mutex<[[String]]>([])
    func fix(_ typed: String, after context: String, onResult: @escaping @Sendable (Fix.Answer?) -> Void) {
        lines.withLock { $0.append([context, typed]) }
        let ends = typed.indices.filter { typed[$0] == " " && $0 > typed.startIndex && typed[typed.index(before: $0)] != " " }.map { typed.distance(from: typed.startIndex, to: $0) }
        func reading(_ end: Int?) -> Fix.Reading? {
            end.map { Fix.Reading(text: typed.prefix($0).split(separator: " ", omittingEmptySubsequences: false).map { slips[String($0)] ?? String($0) }.joined(separator: " "), keys: $0) }
        }
        let answer = Fix.Answer(settled: reading(ends.dropLast().last), likely: guesses ? reading(ends.last) : nil, ending: reading(ends.last))
        answering { onResult(answer) }
    }
    func suggest(prefix: String, fragment: String, composing: String, onResult: @escaping @Sendable (Suggestion?) -> Void) {
        asks.add(1, ordering: .relaxed)
        onAsk?()
        if answers, streams {
            var so = ""
            for word in text.split(separator: " ") { so += " " + word; onResult(Suggestion(text: so, gate: gate)) }
        } else { onResult(answers ? Suggestion(text: text, gate: gate) : nil) }
        if stopsShort { onResult(nil) }
    }
    func cancel() {}
    func unload() { unloads.add(1, ordering: .relaxed) }
}

final class ClosingCompleter: Completer, @unchecked Sendable {
    let onClose: @Sendable () -> Void
    init(_ onClose: @escaping @Sendable () -> Void) { self.onClose = onClose }
    func suggest(prefix: String, fragment: String, composing: String, onResult: @escaping @Sendable (Suggestion?) -> Void) {}
    func cancel() {}
    func unload() {}
    func close() { onClose() }
}

/// Polled, as hiding and drawing go through the main queue.
@MainActor func soon(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<200 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@Suite struct TapLifetimeTests {
    func until(_ condition: () -> Bool) -> Bool {
        for _ in 0..<300 {
            if condition() { return true }
            usleep(10_000)
        }
        return condition()
    }

    @Test func downLeavesNothingToAcceptAndNoPort() throws {
        let tap = FakeTap()
        defer { tap.close() }
        #expect(tap.start())
        let port = try #require(tap.state.withLock { $0.port })
        let generation = tap.generation
        #expect(tap.arm(.init(pid: 1, ghost: Ghost(remainder: " there"), typesKeys: false, committed: "", before: ""), generation: generation))
        tap.state.withLock { $0.pending = ("a", "b") }
        tap.stop()
        #expect(tap.state.withLock { $0.armed == nil && $0.pending == nil && $0.port == nil })
        #expect(!CFMachPortIsValid(port))
        // A draw already on its way can't arm over the tap's going.
        #expect(!tap.arm(.init(pid: 1, ghost: Ghost(remainder: "x"), typesKeys: false, committed: "", before: ""), generation: generation))
        tap.stop()  // Twice is nothing.
    }
    @Test func aRefusedTapIsRetriedUntilItComesUpAndThenNothingPolls() {
        let tap = FakeTap(retryEvery: 0.01)
        defer { tap.close() }
        let ups = Mutex<[Bool]>([])
        tap.onUp = { up in ups.withLock { $0.append(up) } }
        tap.refusals.store(3, ordering: .relaxed)
        #expect(!tap.hold())
        #expect(until { ups.withLock { $0 } == [true] })
        let attempts = tap.attempts.load(ordering: .relaxed)
        #expect(attempts == 4)
        usleep(100_000)
        #expect(tap.attempts.load(ordering: .relaxed) == attempts)
    }
    @Test func aRevokeTakesItDownAndTellsAndAGrantBringsItBack() {
        let tap = FakeTap(retryEvery: 0.01)
        defer { tap.close() }
        let ups = Mutex<[Bool]>([])
        tap.onUp = { up in ups.withLock { $0.append(up) } }
        #expect(tap.hold())
        #expect(ups.withLock { $0 } == [true])
        tap.refusals.store(2, ordering: .relaxed)
        tap.keeper.sync { tap.permissionChanged() }
        #expect(tap.state.withLock { $0.port == nil })
        #expect(until { ups.withLock { $0 } == [true, false, true] })
        #expect(tap.state.withLock { $0.port != nil })
    }
    @Test func anotherAppsPermissionLeavesTrustAlone() {
        let tap = FakeTap(retryEvery: 0.01)
        defer { tap.close() }
        let ups = Mutex<[Bool]>([])
        tap.onUp = { up in ups.withLock { $0.append(up) } }
        #expect(tap.hold())
        tap.keeper.sync { tap.permissionChanged() }
        #expect(until { tap.state.withLock { $0.port != nil } })
        #expect(ups.withLock { $0 } == [true])
    }
    @Test func aLateThreadOfAStoppedTapCantTakeTheNewOnesPlace() throws {
        let tap = FakeTap()
        defer { tap.close() }
        let old = try #require(tap.createPort()), current = try #require(tap.createPort())
        let mine = CFRunLoopGetCurrent()!, stale = CFRunLoopGetMain()!
        tap.state.withLock { ($0.port, $0.loop) = (current, mine) }
        #expect(!tap.claim(old, loop: stale))
        #expect(tap.state.withLock { $0.loop === mine })
        #expect(tap.claim(current, loop: mine))
    }
    @Test func closeEndsTheThreadTheRetryAndTheNews() {
        weak var gone: FakeTap?
        // The pool: the test thread's own keeps anything a `keeper.sync` closure captured until the test ends.
        autoreleasepool {
            let tap = FakeTap(retryEvery: 0.01)
            gone = tap
            #expect(tap.hold())
            tap.keeper.sync { tap.permissionChanged() }  // A retry now pending.
            tap.close()
            let attempts = tap.attempts.load(ordering: .relaxed)
            tap.keeper.sync {}
            usleep(50_000)
            #expect(tap.attempts.load(ordering: .relaxed) == attempts && tap.state.withLock { $0.port == nil })
        }
        // The tap thread holds the tap until its run loop ends.
        #expect(until { gone == nil })
    }
    @Test func noPortIsAnObstacle() {
        #expect(KeyTap().obstacle == .tapOff && !KeyTap().canTake)
    }
}

@Suite struct ReadTests {
    /// A host, with what it's asked written down.
    final class Host {
        var attributes: [String: CFTypeRef] = ["AXRole": "AXTextArea" as CFString, "AXValue": "hello" as CFString]
        var settable = true
        var asked: [String] = []
        init() {
            var caret = CFRange(location: 5, length: 0)
            attributes["AXSelectedTextRange"] = AXValueCreate(.cfRange, &caret)!
        }
        func read() -> Reading? {
            Reader.read(AXUIElementCreateSystemWide(), get: { _, key in self.asked.append(key); return self.attributes[key] }, settable: { _ in self.settable })
        }
    }
    @Test func aFieldThatTurnsSecureInPlaceIsNeverAskedItsValue() {
        let host = Host()
        #expect(host.read()?.field.before == "hello")
        #expect(host.asked.prefix(3) == ["AXRole", "AXSubrole", "AXValue"])
        host.asked = []
        host.attributes["AXSubrole"] = "AXSecureTextField" as CFString
        #expect(host.read() == nil)
        #expect(!host.asked.contains("AXValue"))
    }
    @Test func aFieldThatGoesReadOnlyOrChangesRoleIsNeverAskedItsValue() {
        let host = Host()
        host.settable = false
        #expect(host.read() == nil && !host.asked.contains("AXValue"))
        host.settable = true
        host.asked = []
        host.attributes["AXRole"] = "AXStaticText" as CFString
        #expect(host.read() == nil && !host.asked.contains("AXValue"))
    }
}

/// `update` to the armed ghost, with a fake host, model and tap, and the real layout.
@Suite @MainActor struct GhostPathTests {
    let single = CGRect(x: 100, y: 100, width: 300, height: 26)
    let tap = FakeTap()
    let panel = QuietPanel()
    let keys = KeyTests()
    let host = FakeField()

    /// What the field holds now, and how often it was read.
    final class FakeField: @unchecked Sendable {
        let now = Mutex<(field: Field, caretX: CGFloat)>((Field(before: ""), 300))
        let reads = Atomic<Int>(0)
        let caretless = Atomic<Bool>(false)
    }

    func watcher(_ field: Field, marked: Bool = false, completer: Completer?) -> Watcher {
        let watcher = Watcher(tap: tap, panel: panel)
        let frame = single, host = host
        host.now.withLock { $0.field = field }
        watcher.focused = AXUIElementCreateSystemWide()
        watcher.completer = completer
        watcher.threshold = { Gate.threshold }
        watcher.read = { _ in
            host.reads.add(1, ordering: .relaxed)
            let (field, caretX) = host.now.withLock { $0 }
            let caret = host.caretless.load(ordering: .relaxed) ? nil : CGRect(x: caretX, y: frame.minY + 4, width: 0, height: 17)
            return Reading(field: field, caret: caret, frame: frame, marked: marked)
        }
        watcher.traits = { _, _ in FieldTraits(fontSize: 14, fontName: nil, color: nil, lineLeft: 110) }
        return watcher
    }
    func armed() -> KeyTap.Armed? { tap.state.withLock { $0.armed } }

    /// The reason the watcher settled on for one field, and how many changes it reported.
    func why(_ field: Field, completer: Completer? = CountingCompleter(" there friend"), _ setup: (Watcher) -> Void = { _ in }) async -> (Watcher.Why, Int) {
        let seen = Mutex<(Watcher.Why, Int)>((.unreadable, 0))
        let watcher = watcher(field, completer: completer)
        watcher.onWhy = { why, _ in seen.withLock { $0 = (why, $0.1 + 1) } }
        setup(watcher)
        watcher.scheduleUpdate()
        await watcher.settle()
        watcher.redraw()  // The same again, which is no change.
        await watcher.settle()
        let result = seen.withLock { $0 }
        watcher.hideNow()
        return result
    }
    @Test func eachPlaceThePathStopsSaysWhyOnce() async {
        #expect(await why(Field(before: "hello")) == (.shown, 1))
        #expect(await why(Field(before: "")) == (.idle, 1))
        #expect(await why(Field(before: "hello", after: "x")) == (.textAfter, 1))
        #expect(await why(Field(before: "hello"), completer: nil) == (.noModel, 1))
        let unsure = CountingCompleter(" there friend")
        unsure.gate = -5
        #expect(await why(Field(before: "hello"), completer: unsure) == (.unsure, 1))
        #expect(await why(Field(before: "hello"), completer: CountingCompleter("s")) == (.unsure, 1), "one key: too short to be worth it")
        #expect(await why(Field(before: "hello")) { $0.traits = { _, _ in nil } } == (.noFont, 1))
        #expect(await why(Field(before: "안녕")) { $0.koreanInput.store(true, ordering: .relaxed) } == (.notTwoSet, 1))
        host.caretless.store(true, ordering: .relaxed)
        #expect(await why(Field(before: "hello")) == (.noCaret, 1))
        host.caretless.store(false, ordering: .relaxed)
        tap.blocked.withLock { $0 = .secureInput }
        #expect(await why(Field(before: "hello")) == (.blocked, 1))
        tap.blocked.withLock { $0 = nil }
        #expect(await why(Field(before: "hello")) { $0.read = { _ in nil } }.1 == 0, "the start, unreadable, is no change")
    }
    /// A watcher that fixes, on a field focused while empty, whose host has selections and takes what's posted.
    func fixing(_ slips: [String: String], pause: TimeInterval = 10) async -> (Watcher, CountingCompleter) {
        let model = CountingCompleter(" there friend")
        model.slips = slips
        let watcher = watcher(Field(before: ""), completer: model), host = host, tap = tap
        watcher.writes = { _ in true }
        watcher.fixes.store(true, ordering: .relaxed)
        watcher.pause = pause
        tap.select = { swap in
            host.now.withLock {
                guard $0.field.before.hasSuffix(swap.old), $0.field.before.utf16.count == swap.at + swap.old.utf16.count else { return .late }
                $0.field.before.removeLast(swap.old.count)
                return .yes
            }
        }
        tap.nudge = { [self] in
            let event = CGEvent(keyboardEventSource: nil, virtualKey: KeyTap.fixKey, keyDown: true)!
            event.setIntegerValueField(.eventSourceUserData, value: KeyTap.fixEvent)
            _ = tap.handle(.keyDown, event, post: insert)
            watcher.scheduleUpdate()
        }
        watcher.scheduleUpdate()
        await watcher.settle()
        return (watcher, model)
    }
    nonisolated func insert(_ event: CGEvent) {
        var length = 0, units = [UniChar](repeating: 0, count: 32)
        event.keyboardGetUnicodeString(maxStringLength: 32, actualStringLength: &length, unicodeString: &units)
        let text = String(utf16CodeUnits: units, count: length)
        if event.type == .keyDown { host.now.withLock { $0.field.before += text } }
    }
    /// One key after another, through the tap and into the host.
    func type(_ text: String, _ watcher: Watcher) async {
        for c in text {
            let key = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!, units = Array(String(c).utf16)
            key.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            if !tap.handle(.keyDown, key, post: insert) { insert(key) }
            watcher.scheduleUpdate()
            await watcher.settle()
        }
    }
    /// The field changed by other means than keys: an undo, a paste, a message sent.
    func put(_ before: String, after: String = "", _ watcher: Watcher) async {
        host.now.withLock { $0.field = Field(before: before, after: after) }
        tap.state.withLock { $0.generation += 1; $0.swap = nil; $0.pending = nil; $0.recent = "" }
        watcher.scheduleUpdate()
        await watcher.settle()
    }
    var text: String { host.now.withLock { $0.field.before } }

    @Test func aWordIsPutRightOnceTheNextIsTyped() async {
        let (watcher, model) = await fixing(["teh": "the", "wrold": "world"])
        defer { watcher.hideNow() }
        await type("so teh ", watcher)
        #expect(text == "so teh ", "what follows may say otherwise")
        await type("wrold", watcher)
        #expect(text == "so teh wrold")
        await type(" ", watcher)
        #expect(text == "so the wrold ", "and what isn't settled stays as typed")
        await type("is round", watcher)
        #expect(text == "so the world is round")
        #expect(armed() != nil, "suggestions go on from the fixed line")
        #expect(model.lines.withLock { $0.last } == ["\nso the world", " is round"], "what has settled is context, not read again")
    }
    @Test func aSentMessageKeepsWhatItWasTypedAsBeforeVibeTypingFixedIt() async {
        let (watcher, _) = await fixing(["teh": "the", "wrold": "world"])
        defer { watcher.hideNow() }
        let saved = Mutex<[String?]>([]), history = Mutex<[Visit.Edit]>([]), ended = Mutex<String?>(nil)
        watcher.onVisit = { record, _ in saved.withLock { $0 += [record.text, record.typed] }; ended.withLock { $0 = record.ended }; history.withLock { $0 = record.history ?? [] } }
        watcher.saves.store(true, ordering: .relaxed)
        watcher.savesHistory.store(true, ordering: .relaxed)
        await put("", watcher)
        await type("so teh wrold is round", watcher)
        #expect(text == "so the world is round")
        await put("", watcher)  // sent
        #expect(saved.withLock { $0 } == ["so the world is round", "so teh wrold is round"])
        func history_() -> [String] { history.withLock { $0 }.map { "\($0.at) \($0.old)>\($0.new)" + ($0.fix ? " fix" : "") } }
        #expect(history_() == ["0 >so teh wrold ", "4 eh>he fix", "4 eh>he", "13 >is ", "8 ro>or fix", "8 ro>or", "16 >round"], "typed, fixed, and seen")
        #expect(ended.withLock { $0 }?.hasPrefix("sent, ") == true)
        await put("", after: "\n", watcher)  // T3's empty box: the first letter takes the newline's place.
        host.now.withLock { $0.field = Field(before: "") }
        await type("so teh wrold is", watcher)
        await put("", watcher)
        #expect(saved.withLock { $0 }.suffix(2) == ["so the wrold is", "so teh wrold is"] && !history_().isEmpty, "from an empty box that holds a newline")
        await type("so teh wrold is", watcher)
        await put("so ", watcher)  // erased back over the fixes
        await type("she arrived", watcher)
        await put("", watcher)
        #expect(saved.withLock { $0 }.suffix(2) == ["so she arrived", nil], "what was erased never comes back as typed")
        #expect(history_().last == "3 the wrold is>she arrived", "but the history has it, erased")
        watcher.savesHistory.store(false, ordering: .relaxed)
        await type("so teh wrold is", watcher)
        await put("", watcher)
        #expect(saved.withLock { $0 }.suffix(2) == ["so the wrold is", nil] && history_().isEmpty, "nothing more once it's off, from that moment")
    }
    @Test func aRecordSaysWhenFocusLeftAsAFixWentIn() async {
        let (watcher, _) = await fixing(["teh": "the"])
        defer { watcher.hideNow() }
        let ended = Mutex<[String?]>([]), nudge = tap.nudge
        watcher.onVisit = { record, _ in ended.withLock { $0.append(record.ended) } }
        watcher.saves.store(true, ordering: .relaxed)
        watcher.savesHistory.store(true, ordering: .relaxed)
        await put("", watcher)
        tap.nudge = { nudge(); watcher.unbind() }
        await type("so teh wrold is", watcher)
        let why = ended.withLock { $0 }
        #expect(why.count == 1 && why[0]?.hasPrefix("left, ") == true && why[0]?.hasSuffix(" ms after a fix") == true, "\(why)")
    }
    @Test func aFixReachingIntoTextFromBeforeTheVisitLeavesNoHistory() async {
        let (watcher, _) = await fixing(["pasw": "pose"])
        defer { watcher.hideNow() }
        let records = Mutex<[Typing.Record]>([])
        watcher.onVisit = { record, _ in records.withLock { $0.append(record) } }
        watcher.saves.store(true, ordering: .relaxed)
        await type("ask pa", watcher)
        watcher.savesHistory.store(true, ordering: .relaxed)
        watcher.saves.store(false, ordering: .relaxed)  // Ends the visit without a record, so the next begins mid-word.
        watcher.redraw()
        await watcher.settle()
        watcher.saves.store(true, ordering: .relaxed)
        watcher.redraw()
        await watcher.settle()
        tap.nudge = { [self] in  // The field is left before a read sees the fix.
            let event = CGEvent(keyboardEventSource: nil, virtualKey: KeyTap.fixKey, keyDown: true)!
            event.setIntegerValueField(.eventSourceUserData, value: KeyTap.fixEvent)
            _ = tap.handle(.keyDown, event, post: insert)
            watcher.unbind()
        }
        await type("sw is here now", watcher)
        let last = records.withLock { $0.last }
        #expect(last != nil && last?.typed == nil && last?.history == nil && last?.ended == nil, "\(String(describing: last))")
    }
    @Test func aLikelyFixGoesInAtTheSpaceAndMayChangeOnceMore() async {
        let (watcher, model) = await fixing(["teh": "the", "wether": "whether"])
        defer { watcher.hideNow() }
        let lessons = Mutex<[Done.Lesson]>([])
        watcher.onLessons = { new in lessons.withLock { $0 += new } }
        model.guesses = true
        await type("so teh ", watcher)
        #expect(text == "so the ", "\(text)")
        await type("wether ", watcher)
        #expect(text == "so the whether ", "\(text)")
        model.slips["wether"] = "weather"
        await type("is", watcher)
        #expect(text == "so the weather is", "read again from the keys, not from the guess: \(text)")
        await type(" nice d", watcher)
        #expect(text == "so the weather is nice d", "\(text)")
        #expect(model.lines.withLock { $0.last?.first } == "\nso the weather is", "then it's settled")
        #expect(lessons.withLock { $0.isEmpty }, "none of it was the writer going back")
    }
    /// A read asked for before a guess went in answers after it: it knows only the old line, and would pass the guess off as what was typed.
    @Test func anAnswerFromBeforeAFixIsDropped() async {
        let (watcher, model) = await fixing(["jiwon": "join"])
        defer { watcher.hideNow() }
        let lessons = Mutex<[Done.Lesson]>([]), held = Mutex<[@Sendable () -> Void]>([])
        watcher.onLessons = { new in lessons.withLock { $0 += new } }
        model.guesses = true
        await type("ask jiwon", watcher)
        model.answering = { answer in held.withLock { $0.append(answer) } }
        await type(" a", watcher)
        model.guesses = false
        while let answer = held.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { answer(); await watcher.settle() }
        model.answering = { $0() }
        #expect(text == "ask join a", "\(text)")
        watcher.redraw()
        await watcher.settle()
        for before in ["ask join ", "ask ", "ask jiwon"] { await put(before, watcher) }
        await type(" a", watcher)
        #expect(lessons.withLock { $0 } == [.init(word: "jiwon", instead: "join", restored: true)], "\(text)")
    }
    @Test func aLineBreakOrAnUndoEndsAGuess() async {
        let (watcher, model) = await fixing(["teh": "the", "jiwon": "join"])
        defer { watcher.hideNow() }
        let lessons = Mutex<[Done.Lesson]>([])
        watcher.onLessons = { new in lessons.withLock { $0 += new } }
        model.guesses = true
        await type("ask jiwon ", watcher)
        #expect(text == "ask join ", "\(text)")
        await put("ask jiwon ", watcher)
        await type("about teh ", watcher)
        #expect(text == "ask jiwon about the ", "\(text)")
        #expect(lessons.withLock { $0 } == [.init(word: "jiwon", instead: "join", restored: true)])
        await put("ask jiwon about the \n", watcher)
        await type("teh end ", watcher)
        #expect(text == "ask jiwon about the \nthe end ", "\(text)")
    }
    @Test func keysTypedWhileItReadsGoOnTheEndOfTheFix() async {
        let (watcher, model) = await fixing(["teh": "the"])
        defer { watcher.hideNow() }
        let held = Mutex<[@Sendable () -> Void]>([])
        model.answering = { answer in held.withLock { $0.append(answer) } }
        await type("so teh end is", watcher)
        #expect(held.withLock { $0.count } == 1, "one read at a time")
        model.answering = { $0() }
        held.withLock { $0.first }?()
        await watcher.settle()
        #expect(text == "so the end is", "\(text)")
    }
    /// A key past the tap and not in the host yet, while a fix is ready: it must wait, or the key lands on the selected text or before the caret.
    @Test func aKeyStillOnItsWayIsWaitedFor() async {
        let (watcher, _) = await fixing(["teh": "the"])
        defer { watcher.hideNow() }
        let swaps = Atomic<Int>(0), select = tap.select
        tap.select = { swaps.add(1, ordering: .relaxed); return select($0) }
        await type("so teh worl", watcher)
        for (c, landed) in [("d", false), (" ", true)] {
            let key = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!, units = Array(c.utf16)
            key.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            _ = tap.handle(.keyDown, key, post: insert)
            if !landed {
                watcher.redraw()  // A read that comes after the key and before its letter.
                await watcher.settle()
                #expect(text == "so teh worl" && swaps.load(ordering: .relaxed) == 0)
                host.now.withLock { $0.field.before += "d" }
            } else { insert(key) }
            watcher.scheduleUpdate()
            await watcher.settle()
        }
        #expect(text == "so the world ")
    }
    /// Text the caret only passes, by an arrow key, isn't text just typed.
    @Test func whatTheCaretMovesPastIsLeftAlone() async throws {
        let (watcher, _) = await fixing(["teh": "the"], pause: 0.01)
        defer { watcher.hideNow() }
        // A draft that opens with the caret at its start, then End.
        watcher.fixes.store(false, ordering: .relaxed)
        await put("", after: "teh cat sat ", watcher)
        watcher.fixes.store(true, ordering: .relaxed)
        watcher.redraw()
        await watcher.settle()
        await put("teh cat sat ", watcher)
        try await Task.sleep(for: .milliseconds(100))
        await watcher.settle()
        #expect(text == "teh cat sat ", "\(text)")
        // Up and Down.
        await put("", after: "teh cat sat ", watcher)
        await put("teh cat sat ", watcher)
        try await Task.sleep(for: .milliseconds(100))
        await watcher.settle()
        #expect(text == "teh cat sat ", "\(text)")
        // What's typed there is still put right.
        await type("on teh mat ", watcher)
        #expect(text == "teh cat sat on the mat ", "\(text)")
    }
    /// Both seen live: the watcher armed a fix again while it was going in, and keys let go together were counted before their letters showed.
    @Test func aFixGoesInOnceAndABurstIsNoPaste() async {
        let (watcher, _) = await fixing(["teh": "the"])
        defer { watcher.hideNow() }
        let tap = tap, select = tap.select, asked = Atomic<Int>(0)
        tap.select = { swap in
            asked.add(1, ordering: .relaxed)
            #expect(tap.arm(swap, generation: tap.generation, quiet: true))
            return select(swap)
        }
        await type("teh cat ", watcher)
        #expect(text == "the cat " && tap.state.withLock { $0.swap == nil } && asked.load(ordering: .relaxed) == 1)
        tap.select = select
        let keys = "is on teh mat ".map { c in
            let key = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!, units = Array(String(c).utf16)
            key.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            return key
        }
        for key in keys { _ = tap.handle(.keyDown, key, post: insert) }
        watcher.redraw()  // All past the tap, none in the field.
        await watcher.settle()
        for key in keys { insert(key) }
        watcher.scheduleUpdate()
        await watcher.settle()
        #expect(text == "the cat is on the mat ", "\(text)")

        // Focused with text in it, and the first word typed before the next read.
        watcher.fixes.store(false, ordering: .relaxed)
        await put("Notes so far. ", watcher)
        watcher.fixes.store(true, ordering: .relaxed)
        watcher.redraw()
        await watcher.settle()
        for key in keys.dropFirst(6).prefix(3) { _ = tap.handle(.keyDown, key, post: insert); insert(key) }
        watcher.scheduleUpdate()
        await watcher.settle()
        await type(" cat sat ", watcher)
        #expect(text == "Notes so far. the cat sat ", "\(text)")
    }
    @Test func nothingFromBeforeAPasteOrAShortcutIsTypedBack() async {
        let (watcher, _) = await fixing(["teh": "the", "wrold": "world"], pause: 0.02)
        defer { watcher.hideNow() }
        func press(_ code: CGKeyCode, _ flags: CGEventFlags) {
            let key = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)!
            key.flags = flags
            _ = tap.handle(.keyDown, key, post: insert)
        }
        watcher.pause = 10
        await type("send teh ", watcher)
        press(9, .maskCommand)
        host.now.withLock { $0.field.before += "a pasted wrold link" }
        watcher.scheduleUpdate()
        await watcher.settle()
        watcher.pause = 0.02
        await type(" and teh cat ", watcher)
        #expect(await soon { text == "send teh a pasted wrold link and the cat " }, "\(text)")

        await put("", watcher)
        watcher.pause = 10
        await type("send teh ", watcher)
        press(11, .maskCommand)  // ⌘B
        watcher.pause = 0.02
        await type("cat ", watcher)
        try? await Task.sleep(for: .milliseconds(60))
        await watcher.settle()
        #expect(text == "send teh cat ")

        await put("", watcher)
        watcher.pause = 10
        await type("teh `wrold", watcher)
        let tick = CGEvent(keyboardEventSource: nil, virtualKey: 50, keyDown: true)!
        tick.keyboardSetUnicodeString(stringLength: 1, unicodeString: Array("`".utf16))
        _ = tap.handle(.keyDown, tick, post: insert)
        host.now.withLock { $0.field.before = "teh wrold" }  // The editor made it code.
        watcher.scheduleUpdate()
        await watcher.settle()
        watcher.pause = 0.02
        await type(" is teh end ", watcher)
        #expect(await soon { text == "teh wrold is the end " }, "\(text)")
    }
    /// The page hangs with a key on its way for longer than a pause, and answers for what it held.
    @Test func aPauseDoesNotProveTheLastKeyLanded() async {
        let (watcher, _) = await fixing(["teh": "the"], pause: 0.02)
        defer { watcher.hideNow() }
        let swaps = Atomic<Int>(0), select = tap.select
        tap.select = { swaps.add(1, ordering: .relaxed); return select($0) }
        await type("so teh", watcher)
        let key = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true)!
        key.keyboardSetUnicodeString(stringLength: 1, unicodeString: Array(" ".utf16))
        _ = tap.handle(.keyDown, key, post: insert)
        watcher.redraw()
        await watcher.settle()
        try? await Task.sleep(for: .milliseconds(80))
        await watcher.settle()
        #expect(text == "so teh" && swaps.load(ordering: .relaxed) == 0)
        insert(key)
        watcher.scheduleUpdate()
        #expect(await soon { text == "so the " }, "\(text)")
    }
    @Test func returnPicksFromAMentionMenuUntouched() async {
        let (watcher, _) = await fixing(["teh": "the"])
        defer { watcher.hideNow() }
        await type("ask teh @jo", watcher)
        let key = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true)!
        #expect(!tap.handle(.keyDown, key, post: insert) && text == "ask teh @jo")
        await put("", watcher)
        watcher.englishKeys.store(false, ordering: .relaxed)
        await type("ask teh cat ", watcher)
        #expect(text == "ask teh cat ", "an input method's unfinished text may look like English")
    }
    @Test func aPauseOrReturnPutsTheLastWordsRight() async {
        let (watcher, _) = await fixing(["teh": "the", "wrold": "world"], pause: 0.02)
        defer { watcher.hideNow() }
        await type("so teh wrold ", watcher)
        #expect(await soon { text == "so the world " })

        watcher.pause = 10
        await put("", watcher)
        await type("a wrold ", watcher)
        #expect(text == "a wrold ")
        let key = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true)!
        #expect(!tap.handle(.keyDown, key, post: insert) && text == "a world ", "in before the Return, which the app still gets")
    }
    @Test func aHostThatWontSelectKeepsItsTextAndIsLeftAlone() async {
        let (watcher, model) = await fixing(["teh": "the"])
        defer { watcher.hideNow() }
        let asked = Atomic<Int>(0)
        tap.select = { _ in asked.add(1, ordering: .relaxed); return .no }
        let keys = tap.state.withLock { $0.typed }
        await type("teh cat and teh big dog ", watcher)
        #expect(text == "teh cat and teh big dog " && asked.load(ordering: .relaxed) == 2, "twice, and no more")
        #expect(tap.state.withLock { $0.pending == nil && $0.typed == keys + 24 }, "nothing typed, so a paste next isn't taken for typing")
        let reads = model.lines.withLock { $0.count }
        await type("teh cat ", watcher)
        #expect(model.lines.withLock { $0.count } == reads)
    }
    @Test func aWordPutBackIsLearntAndNeverChangedAgain() async {
        let (watcher, _) = await fixing(["jiwon": "join"])
        defer { watcher.hideNow() }
        let told = Mutex<[Done.Lesson]>([])
        watcher.onLessons = { lessons in told.withLock { $0 += lessons } }
        await type("ask jiwon now ", watcher)
        #expect(text == "ask join now ")
        await put("ask jiwon now ", watcher)  // ⌘Z
        #expect(told.withLock { $0 } == [.init(word: "jiwon", instead: "join", restored: true)])
        await type("or later ok ", watcher)
        #expect(text == "ask jiwon now or later ok ", "not changed back")
        watcher.queue.sync { (watcher.mine, watcher.kept) = (["jiwon"], ["jiwon"]) }
        await put("", watcher)
        await type("jiwon said yes ", watcher)
        #expect(text == "jiwon said yes ")
    }
    @Test func pastesSearchBoxesAndKoreanAreLeftAlone() async {
        let (watcher, model) = await fixing(["teh": "the"])
        defer { watcher.hideNow() }
        await put("a paste with teh cat in it ", watcher)
        await type("ok then ", watcher)
        #expect(text == "a paste with teh cat in it ok then ")
        await put("", watcher)
        watcher.englishKeys.store(false, ordering: .relaxed)
        await type("teh cat sat ", watcher)
        #expect(text == "teh cat sat ")
        watcher.englishKeys.store(true, ordering: .relaxed)
        watcher.fixes.store(false, ordering: .relaxed)
        await put("", watcher)
        let reads = model.lines.withLock { $0.count }
        await type("teh cat sat ", watcher)
        watcher.writes = { _ in false }
        watcher.fixes.store(true, ordering: .relaxed)
        await put("", watcher)
        await type("teh cat sat ", watcher)
        #expect(text == "teh cat sat " && model.lines.withLock { $0.count } == reads, "off, or a search box: never asked")
    }
    @Test func aWordForgottenIsNotTaughtAgainByWhatCameBefore() async {
        let (watcher, _) = await fixing(["jiwon": "join"])
        defer { watcher.hideNow() }
        let told = Mutex<[Done.Lesson]>([])
        watcher.onLessons = { lessons in told.withLock { $0 += lessons } }
        await type("ask jiwon now ", watcher)
        await put("ask jiwon", watcher)  // Back in it, not past it yet.
        watcher.dropEdit()
        await put("", watcher)
        #expect(told.withLock { $0.isEmpty })

        let app = App(tap: FakeTap()), before = Date(), word = Done.Lesson(word: "jiwon", instead: "join", restored: true)
        app.learn([word])
        #expect(app.ownWords == ["jiwon"])
        #expect(app.forgetWords())
        app.learn([word], at: before)
        #expect(app.ownWords.isEmpty, "a lesson still on its way when they were forgotten")
        app.learn([word])
        #expect(app.ownWords == ["jiwon"])
        app.learn([Done.Lesson(word: "ws", instead: "as", restored: true), Done.Lesson(word: "zorvathel", instead: "zorva", restored: true), Done.Lesson(word: "caret", instead: "cart", restored: true)])
        #expect(app.ownWords == ["jiwon", "zorvathel", "caret"], "a typo one slip from a real word isn't theirs")
        #expect(App.kept(app.ownWords) == ["jiwon", "zorvathel"], "a real word put back is only a nudge, not never changed")
        #expect(App.isTypo("you'rer") && App.isTypo("teh") && !App.isTypo("kubectl") && !App.isTypo("caret"))
    }
    @Test func learntWordsAreReadBackInOrderLessThoseTakenBack() {
        #expect(App.words(["jiwon", "kubectl", "-jiwon", "Priya", "priya"]) == ["kubectl", "priya"])
        #expect(App.writesCode("com.jetbrains.intellij") && App.writesCode("com.apple.Terminal") && !App.writesCode("com.t3tools.t3code"))
    }
    @Test func aFieldThatStopsBeingReadableSaysSo() async {
        let seen = Mutex<Watcher.Why?>(nil)
        let watcher = watcher(Field(before: "hello"), completer: CountingCompleter(" there friend"))
        watcher.onWhy = { why, _ in seen.withLock { $0 = why } }
        watcher.scheduleUpdate()
        #expect(await soon { seen.withLock { $0 } == .shown })
        await watcher.settle()  // The fake belongs to the watcher's queue.
        watcher.read = { _ in nil }
        watcher.scheduleUpdate()
        #expect(await soon { seen.withLock { $0 } == .unreadable })
    }
    @Test func aSentMessageIsSavedOnceWithWhatWasAboveIt() async {
        let saved = Mutex<[String]>([])
        let watcher = watcher(Field(before: ""), completer: nil)
        watcher.onVisit = { record, _ in saved.withLock { $0.append(record.context + "|" + record.text) } }
        watcher.saves.store(true, ordering: .relaxed)
        watcher.scheduleUpdate()
        await watcher.settle()
        host.now.withLock { $0.field = Field(before: "sounds good to me") }
        tap.state.withLock { $0.typed += 17 }
        watcher.scheduleUpdate()
        await watcher.settle()
        host.now.withLock { $0.field = Field(before: "", after: "\n") }  // sent: T3 leaves a newline
        watcher.scheduleUpdate()
        await watcher.settle()
        #expect(saved.withLock { $0 } == ["|sounds good to me"])
        host.now.withLock { $0.field = Field(before: "pasted in one go") }
        tap.state.withLock { ($0.typed, $0.generation) = ($0.typed + 1, $0.generation + 8) }  // ⌘V, then arrows: no character keys
        watcher.scheduleUpdate()
        await watcher.settle()
        host.now.withLock { $0.field = Field(before: "") }
        watcher.scheduleUpdate()
        await watcher.settle()
        #expect(saved.withLock { $0 }.count == 1, "a paste isn't kept")
        host.now.withLock { $0.field = Field(before: "please check this") }
        tap.state.withLock { $0.typed += 17 }
        watcher.scheduleUpdate()
        await watcher.settle()
        host.now.withLock { $0.field = Field(before: "private pasted message") }  // select all, ⌘V
        watcher.scheduleUpdate()
        await watcher.settle()
        host.now.withLock { $0.field = Field(before: "") }
        watcher.scheduleUpdate()
        await watcher.settle()
        #expect(saved.withLock { $0 }.count == 1, "nor typed text pasted over")
        watcher.saves.store(false, ordering: .relaxed)
        host.now.withLock { $0.field = Field(before: "typed with saving off") }
        tap.state.withLock { $0.typed += 30 }
        watcher.scheduleUpdate()
        await watcher.settle()
        host.now.withLock { $0.field = Field(before: "") }
        watcher.scheduleUpdate()
        await watcher.settle()
        #expect(saved.withLock { $0 }.count == 1, "nothing once saving is off")
    }
    final class Reasons: Sendable {
        let last = Mutex<Watcher.Why?>(nil)
        func withLock<T>(_ body: (inout Watcher.Why?) -> T) -> T { last.withLock(body) }
    }
    func reasons(_ watcher: Watcher) -> Reasons {
        let seen = Reasons()
        watcher.onWhy = { why, _ in seen.withLock { $0 = why } }
        return seen
    }
    @Test func aGhostHiddenWithTheFieldUnchangedIsNoLongerShown() async {
        let watcher = watcher(Field(before: "hello"), completer: CountingCompleter(" there friend"))
        let seen = reasons(watcher)
        watcher.scheduleUpdate()
        #expect(await soon { seen.withLock { $0 } == .shown })
        #expect(keys.press(tap, keys.key(53, pid: 0)).swallowed)  // Esc.
        #expect(await soon { seen.withLock { $0 } == .idle })
        watcher.redraw()
        #expect(await soon { seen.withLock { $0 } == .shown })
        watcher.hideNow()  // Scroll, sleep, lock.
        #expect(await soon { seen.withLock { $0 } == .idle })
    }
    @Test func nothingToSuggestReplacesAnOlderReasonAndAnUnfinishedWordIsNoAnswer() async {
        let model = CountingCompleter(" there friend")
        let watcher = watcher(Field(before: "hello"), completer: model)
        let seen = reasons(watcher)
        watcher.traits = { _, _ in nil }
        watcher.scheduleUpdate()
        #expect(await soon { seen.withLock { $0 } == .noFont })
        await watcher.settle()
        watcher.traits = { _, _ in FieldTraits(fontSize: 14, fontName: nil, color: nil, lineLeft: 110) }
        model.answers = false
        host.now.withLock { $0.field = Field(before: "hello w") }
        watcher.scheduleUpdate()
        #expect(await soon { seen.withLock { $0 } == .idle })
        // Shown, then a first word still being written: neither shown nor "not sure".
        model.answers = true
        watcher.redraw()
        #expect(await soon { seen.withLock { $0 } == .shown })
        await watcher.settle()
        model.gate = nil
        host.now.withLock { $0.field = Field(before: "hello wo") }
        watcher.scheduleUpdate()
        await watcher.settle()
        #expect(seen.withLock { $0 } == .idle)
    }
    @Test func aDrawFromBeforeARebindIsNotReportedForTheNewBinding() async {
        let watcher = watcher(Field(before: "hello"), completer: CountingCompleter(" there friend"))
        let seen = Mutex<[String]>([])
        watcher.onWhy = { why, binding in seen.withLock { $0.append("\(why) \(binding)") } }
        watcher.scheduleUpdate()
        // The main thread is held here, so the draw for binding 0 waits for it: the read, then the answer, queue it.
        watcher.queue.sync {}
        watcher.queue.sync {}
        watcher.unbind(binding: 1)
        watcher.queue.sync {}
        await watcher.settle()  // The draw runs now, after the rebind.
        #expect(seen.withLock { $0 } == ["unreadable 1"])
    }
    @Test func aDrawOvertakenByInputDoesntReportOverTheNewerReason() async {
        let watcher = watcher(Field(before: "hello"), completer: CountingCompleter(" there friend"))
        let seen = reasons(watcher)
        panel.refuses = true
        panel.onShow = { [self] in
            panel.onShow = nil
            host.now.withLock { $0.field = Field(before: "hello", after: " world") }
            _ = keys.press(tap, keys.key(0, pid: 0))
            watcher.scheduleUpdate()  // Queued before the draw's own report.
        }
        watcher.scheduleUpdate()
        await watcher.settle()
        await watcher.settle()
        #expect(seen.withLock { $0 } == .textAfter)
    }
    @Test func whatFitsMustStillBeWorthATab() async {
        let watcher = watcher(Field(before: "hello"), completer: CountingCompleter(" there friend"))
        panel.fits = 1  // " ": one key.
        watcher.scheduleUpdate()
        await watcher.settle()
        #expect(armed() == nil && !panel.isVisibleGhost)
        panel.fits = 3
        watcher.redraw()
        await watcher.settle()
        #expect(armed()?.ghost.remainder == " th")
    }
    @Test func anyKeyThatHidesTheGhostEndsShown() async {
        let watcher = watcher(Field(before: "hello"), completer: CountingCompleter(" there friend"))
        let seen = reasons(watcher)
        watcher.scheduleUpdate()
        #expect(await soon { seen.withLock { $0 } == .shown })
        #expect(!keys.press(tap, keys.key(8, pid: 0, flags: .maskCommand)).swallowed)  // Cmd-C: the field doesn't change.
        #expect(await soon { seen.withLock { $0 } == .idle && !panel.isVisibleGhost })
    }
    @Test func aDayIsMarkedPersonalOnlyOnceTheEngineMatchesToday() {
        func marked(_ hasAdapter: Bool, _ applied: Engine.Running?, _ wanted: String?) -> (with: Bool, without: Bool, adapters: [String]) {
            var tally = Tally()
            App.markPersonal(&tally, hasAdapter: hasAdapter, applied: applied, wanted: wanted)
            let day = tally.days.values.first ?? Tally.Day()
            return (day.withModel, day.withoutModel, day.adapters)
        }
        #expect(marked(false, .adapter("/a/old.gguf"), "/a/old.gguf") == (true, true, []), "no adapter: mixed, so out of the comparison")
        #expect(marked(true, .adapter("/a/old.gguf"), "/a/old.gguf") == (true, false, ["old"]))
        #expect(marked(true, .plain, nil) == (false, true, []))
        #expect(marked(true, .plain, "/a/old.gguf") == (false, false, []), "the engine hasn't caught up with today")
        #expect(marked(true, .adapter("/a/old.gguf"), "/a/new.gguf") == (false, false, []), "nor with a new version")
        #expect(marked(true, nil, "/a/old.gguf") == (false, false, []), "unloaded")
    }
    @Test func aStreamedSuggestionIsShownOnce() async {
        let model = CountingCompleter(" there my friend")
        model.streams = true
        let watcher = watcher(Field(before: "hello"), completer: model)
        host.now.withLock { $0.caretX = 130 }  // Room for all three words.
        let shown = Atomic<Int>(0)
        watcher.onShown = { shown.add(1, ordering: .relaxed) }
        watcher.scheduleUpdate()
        #expect(await soon { armed()?.ghost.remainder == " there my friend" })
        await watcher.settle()
        #expect(shown.load(ordering: .relaxed) == 1)
        watcher.hideNow()
    }
    @Test func aModelThatStopsShortTakesBackWhatItStreamed() async {
        let model = CountingCompleter(" there friend")
        model.stopsShort = true
        let watcher = watcher(Field(before: "hello"), completer: model)
        let seen = reasons(watcher)
        watcher.scheduleUpdate()
        await watcher.settle()
        #expect(await soon { seen.withLock { $0 } == .idle })
        #expect(armed() == nil && !panel.isVisibleGhost)
    }
    @Test func noTakerMeansNoReadNoModelAndNoGhost() async {
        for blocked in [KeyTap.Obstacle.secureInput, .tapOff] {
            tap.blocked.withLock { $0 = blocked }
            let model = CountingCompleter(" there friend")
            let watcher = watcher(Field(before: "hello"), completer: model)
            watcher.scheduleUpdate()
            await watcher.settle()
            #expect(host.reads.load(ordering: .relaxed) == 0 && model.asks.load(ordering: .relaxed) == 0)
            #expect(armed() == nil && !panel.isVisibleGhost)
            // The same field with a taker gets all three, or the above proves nothing.
            tap.blocked.withLock { $0 = nil }
            watcher.scheduleUpdate()
            #expect(await soon { armed() != nil })
            #expect(host.reads.load(ordering: .relaxed) > 0 && model.asks.load(ordering: .relaxed) > 0 && panel.isVisibleGhost)
            watcher.hideNow()
            host.reads.store(0, ordering: .relaxed)
        }
    }
    @Test func secureInputArrivingWithTheAnswerDrawsNothing() async {
        let model = CountingCompleter(" there friend")
        let watcher = watcher(Field(before: "hello"), completer: model)
        tap.blocked.withLock { $0 = nil }
        model.onAsk = { [tap] in tap.blocked.withLock { $0 = .secureInput } }
        watcher.scheduleUpdate()
        await watcher.settle()
        #expect(model.asks.load(ordering: .relaxed) == 1)
        #expect(armed() == nil && !panel.isVisibleGhost)
        // Secure Input ends with the field unchanged: the same field asks again and shows.
        model.onAsk = nil
        tap.blocked.withLock { $0 = nil }
        watcher.scheduleUpdate()
        await watcher.settle()
        #expect(model.asks.load(ordering: .relaxed) == 2)
        #expect(armed() != nil && panel.isVisibleGhost)
    }
    @Test func secureInputDuringTheReadMeansNoModelAndComesBack() async {
        let model = CountingCompleter(" there friend")
        let watcher = watcher(Field(before: "hello"), completer: model)
        let read = watcher.read
        watcher.read = { [tap] element in
            defer { tap.blocked.withLock { $0 = .secureInput } }
            return read(element)
        }
        watcher.scheduleUpdate()
        await watcher.settle()
        #expect(host.reads.load(ordering: .relaxed) == 1 && model.asks.load(ordering: .relaxed) == 0 && armed() == nil)
        watcher.read = read
        tap.blocked.withLock { $0 = nil }
        watcher.scheduleUpdate()  // The same field: it must still ask.
        #expect(await soon { armed() != nil })
    }
    @Test func secureInputBeforeTheDrawMeansNoGhostAndComesBack() async {
        let watcher = watcher(Field(before: "hello"), completer: CountingCompleter(" there friend"))
        let traits = watcher.traits
        watcher.traits = { [tap] element, before in
            defer { tap.blocked.withLock { $0 = .secureInput } }
            return traits(element, before)
        }
        watcher.scheduleUpdate()
        await watcher.settle()
        #expect(armed() == nil && !panel.isVisibleGhost)
        watcher.traits = traits
        tap.blocked.withLock { $0 = nil }
        watcher.scheduleUpdate()  // The same field, with the suggestion still held: it draws now.
        #expect(await soon { armed() != nil })
    }
    @Test func tabCanReachOnlyWhatADrawnClippedGhostShows() async throws {
        let text = " one two three four five six seven"
        let watcher = watcher(Field(before: "hello"), completer: CountingCompleter(text))
        watcher.scheduleUpdate()
        #expect(await soon { armed() != nil })
        let offer = try #require(armed()?.ghost.remainder)
        #expect(offer == panel.view.layout.map { String(Word.withoutTrailingSpaces($0.visibleText)) })
        #expect(offer.count < text.count && text.hasPrefix(offer))
        let all = keys.press(tap, keys.key(48, pid: 0, flags: .maskShift))
        #expect(all.swallowed && keys.unicode(all.posted) == offer)
        #expect(keys.press(tap, keys.key(48, pid: 0)).posted.isEmpty)  // The unseen tail is out of reach: Tab waits for the redraw.
    }
    @Test func nextWordTabsStopAtTheDrawnEdge() async throws {
        let text = " one two three four five six seven"
        let watcher = watcher(Field(before: "hello"), completer: CountingCompleter(text))
        watcher.scheduleUpdate()
        #expect(await soon { armed() != nil })
        let offer = try #require(armed()?.ghost.remainder)
        var taken = ""
        while true {
            let tab = keys.press(tap, keys.key(48, pid: 0))
            guard tab.swallowed, !tab.posted.isEmpty else { break }  // Held for the redraw, which this test never makes.
            taken += keys.unicode(tab.posted)
        }
        #expect(taken == offer)
    }
    @Test func aClippedKoreanGhostKeepsItsSyllableAndTypesOnlyWhatShows() async throws {
        let text = " 한 다음 날에 다시 만나서 이야기를 나누면 좋겠습니다"  // Carries its own space, as the prompt ends at 그.
        let watcher = watcher(Field(before: "그 하", mayCompose: true), marked: true, completer: CountingCompleter(text))
        watcher.twoSet.store(true, ordering: .relaxed)
        watcher.scheduleUpdate()
        #expect(await soon { armed() != nil })
        let ghost = try #require(armed()?.ghost)
        #expect(ghost.keys == "ㄴ" && ghost.composing == "한")
        let rest = String(text.dropFirst(2))
        #expect(ghost.remainder.count < rest.count && rest.hasPrefix(ghost.remainder))
        let posted = keys.press(tap, keys.key(48, pid: 0, flags: .maskShift)).posted.filter { $0.type == .keyDown }
        let expected = try #require(TwoSetLayout.strokes("ㄴ" + Hangul.keys(ghost.remainder)))
        #expect(posted.map { $0.getIntegerValueField(.keyboardEventKeycode) } == expected.map { Int64($0.code) })
        #expect(tap.state.withLock { $0.pending?.to == "그 한" + ghost.remainder })
        #expect(keys.press(tap, keys.key(48, pid: 0)).posted.isEmpty)
    }
    @Test func theSuggestionKeepsItsTailForTheNextDraw() async throws {
        let text = " one two three four five six seven", model = CountingCompleter(text)
        let watcher = watcher(Field(before: "hello"), completer: model)
        watcher.scheduleUpdate()
        #expect(await soon { armed() != nil })
        let offer = try #require(armed()?.ghost.remainder)
        _ = keys.press(tap, keys.key(48, pid: 0, flags: .maskShift))
        host.now.withLock { $0 = (Field(before: "hello" + offer), 120) }  // The insert landed, and the rest now fits.
        await watcher.settle()
        watcher.redraw()
        #expect(await soon { armed() != nil })
        #expect(armed()?.ghost.remainder == String(text.dropFirst(offer.count)))
        #expect(model.asks.load(ordering: .relaxed) == 1)
    }
    @Test func quitClosesTheModelFirstAndAHungHostCantHoldItPastOneDeadline() async {
        let watcher = Watcher(tap: tap, panel: panel)
        let events = Mutex<[String]>([])
        let model = ClosingCompleter { events.withLock { $0.append("close") } }
        let browser = Priming.Process(pid: 42, launched: Date(timeIntervalSince1970: 1))
        watcher.queue.sync {
            watcher.launchDate = { _ in browser.launched }
            _ = watcher.priming.next(browser, now: Date(), kind: { Priming.enhanced }, voiceOver: { false }, isOn: { false })
            watcher.restore = { _ in events.withLock { $0.append("restore") } }
        }
        watcher.queue.async { sleep(2) }  // A read stuck on a hung host when the quit comes.
        let start = Date()
        // Off the main actor, which the suite's other tests share and this wait would hold.
        await Task.detached { watcher.quit(closing: [model], within: 0.5) }.value
        #expect(Date().timeIntervalSince(start) < 0.9)
        #expect(events.withLock { $0 } == ["close"])  // Closed without waiting on the queue.
        await Task.detached { watcher.queue.sync {} }.value
        events.withLock { $0 = [] }
        await Task.detached { watcher.quit(closing: [model], within: 0.5) }.value  // Nothing in the way now.
        let expected = NSWorkspace.shared.isVoiceOverEnabled ? ["close"] : ["close", "restore"]
        #expect(events.withLock { $0 } == expected)
    }
    @Test func noCaretMeansNoModelCall() async {
        let model = CountingCompleter(" there friend")
        host.caretless.store(true, ordering: .relaxed)
        let watcher = watcher(Field(before: "hello"), completer: model)
        watcher.scheduleUpdate()
        await watcher.settle()
        #expect(model.asks.load(ordering: .relaxed) == 0 && armed() == nil)
        host.caretless.store(false, ordering: .relaxed)
        watcher.redraw()
        #expect(await soon { armed() != nil })
        #expect(model.asks.load(ordering: .relaxed) == 1)
    }
    @Test func aSuggestionHeldThroughACaretlessReadIsDrawnAgainWithNoModelCall() async {
        let model = CountingCompleter(" there friend")
        let watcher = watcher(Field(before: "hello"), completer: model)
        watcher.scheduleUpdate()
        #expect(await soon { armed() != nil })
        host.caretless.store(true, ordering: .relaxed)
        host.now.withLock { $0.field = Field(before: "hello t") }
        watcher.scheduleUpdate()
        #expect(await soon { armed() == nil && !panel.isVisibleGhost })
        host.caretless.store(false, ordering: .relaxed)
        host.now.withLock { $0.field = Field(before: "hello th") }
        watcher.scheduleUpdate()
        #expect(await soon { armed()?.ghost.remainder == "ere friend" })
        #expect(model.asks.load(ordering: .relaxed) == 1)
    }
    @Test func aPanelStrandedOnAnotherSpaceDrawsNothingAndArmsNothing() async {
        panel.stranded = true
        let watcher = watcher(Field(before: "hello"), completer: CountingCompleter(" there friend"))
        watcher.scheduleUpdate()
        await watcher.settle()
        #expect(armed() == nil && !panel.isVisibleGhost)
    }
    @Test func aFieldTypedIntoBeforeTheModelLoadedIsAskedOnceItDoes() async {
        let watcher = watcher(Field(before: "hello"), completer: nil)
        watcher.scheduleUpdate()
        await watcher.settle()
        let model = CountingCompleter(" there friend")
        watcher.install(model)  // No edit, so no notification: the install itself must ask.
        #expect(await soon { armed() != nil })
        #expect(model.asks.load(ordering: .relaxed) == 1)
    }
    @Test func aNewModelDoesntReuseTheOldOnesSuggestion() async {
        let old = CountingCompleter(" there friend"), new = CountingCompleter(" the end")
        let watcher = watcher(Field(before: "hello"), completer: old)
        watcher.scheduleUpdate()
        #expect(await soon { armed()?.ghost.remainder == " there friend" })
        watcher.install(new)
        await watcher.settle()
        host.now.withLock { $0.field = Field(before: "hello t") }  // Fits either; only the new one may answer.
        watcher.scheduleUpdate()
        #expect(await soon { armed()?.ghost.remainder == "he end" })
        #expect(old.asks.load(ordering: .relaxed) == 1 && new.asks.load(ordering: .relaxed) >= 1)
    }
    @Test func aRequestQueuedBeforeTheIdleDeadlineCancelsTheUnload() async {
        let model = CountingCompleter(" there friend")
        let watcher = watcher(Field(before: "hello"), completer: nil)
        watcher.idleUnload = 0.4  // The margin for settle() below, under load.
        // The install asks and starts the wait. Its deadline passes while the watcher is busy, with a request queued behind it: the
        // request comes first, and starts the wait again.
        watcher.install(model)
        watcher.queue.async { [host] in
            usleep(1_000_000)
            host.now.withLock { $0.field = Field(before: "hello w") }
        }
        watcher.scheduleUpdate()
        await watcher.settle()
        #expect(model.asks.load(ordering: .relaxed) == 2)
        #expect(model.unloads.load(ordering: .relaxed) == 0)
        #expect(await soon { model.unloads.load(ordering: .relaxed) == 1 }, "and once idle, it does unload")
    }
    @Test func sleepLockAndDisplayChangesHideAndDisarm() async {
        let watcher = watcher(Field(before: "hello"), completer: CountingCompleter(" there friend"))
        watcher.hideOnSessionChange()
        let workspace = NSWorkspace.shared.notificationCenter
        for (center, name) in [(workspace, NSWorkspace.willSleepNotification), (workspace, NSWorkspace.screensDidSleepNotification),
                               (workspace, NSWorkspace.sessionDidResignActiveNotification), (workspace, NSWorkspace.activeSpaceDidChangeNotification),
                               (NotificationCenter.default, NSApplication.didChangeScreenParametersNotification)] {
            watcher.redraw()
            #expect(await soon { armed() != nil })
            center.post(name: name, object: nil)
            #expect(await soon { armed() == nil && !panel.isVisibleGhost }, "\(name.rawValue)")
        }
    }
}

extension Watcher {
    /// Everything queued for the watcher and the main thread has run.
    @MainActor func settle() async {
        for _ in 0..<3 {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in queue.async { DispatchQueue.main.async { done.resume() } } }
        }
    }
}

extension GhostPanel {
    var isVisibleGhost: Bool { view.layout != nil }
}

/// Hugging Face, faked: answers with the status in the model's repo name, `fake/503`, and the body "abd".
final class FakeServer: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if request.url!.pathComponents[2] == "stall" {  // Part of a file that can resume, and then nothing.
            let headers = ["Content-Length": "100000", "Accept-Ranges": "bytes", "ETag": "\"e\""]
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
            return client!.urlProtocol(self, didLoad: Data(repeating: 1, count: 5000))
        }
        let status = Int(request.url!.pathComponents[2]) ?? 200
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("abd".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite @MainActor struct DownloadTests {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    func model(status: Int, size: Int64 = 3, repo: String? = nil) -> ModelStore.Model {
        ModelStore.Model(name: "Test", note: "", file: "test.gguf", sha256: abc, repo: "fake/" + (repo ?? "\(status)"), size: size)
    }
    /// What the store said, on the main thread.
    final class States: @unchecked Sendable { var all: [ModelStore.State] = [] }
    func store() -> (ModelStore, States) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeServer.self]
        let store = ModelStore(directory: directory, configuration: configuration), states = States()
        store.onChange = { state in states.all.append(state) }
        return (store, states)
    }

    @Test func offlineAtLaunchWaitsForAConnection() {
        #expect(ModelStore(directory: directory).configuration.waitsForConnectivity)
    }
    @Test func aServerErrorSaysSoNotChecksum() async {
        let (store, states) = store()
        store.fetch(model(status: 503))
        #expect(await soon { states.all.last == .failed("Hugging Face answered 503. Try again later.") })
    }
    @Test func aBadDownloadLeavesNothingToResumeFrom() async throws {
        let (store, states) = store()
        store.fetch(model(status: 200))  // "abd", not "abc".
        #expect(await soon { states.all.last == .failed("The download didn't match its checksum.") })
        store.resumeData = Data("stale".utf8)  // Damaged too, so it must start over rather than raise.
        store.fetch(model(status: 200))
        #expect(await soon { states.all.last == .failed("The download didn't match its checksum.") && states.all.count > 3 })
        #expect(store.resumeData == nil)
    }
    @Test func noRoomFailsBeforeStartingAndSaysHowMuch() throws {
        let (store, states) = store()
        store.fetch(model(status: 200, size: Int64(1) << 60))
        let failure = try #require(states.all.last)
        guard case .failed(let why) = failure else { Issue.record("\(failure)"); return }
        #expect(why.hasPrefix("It needs 1152921504.6 GB free, and this Mac has "))
        #expect(!store.isBusy)
    }
    @Test func whereItStoppedSurvivesAQuit() {
        ModelStore(directory: directory).resumeData = Data("here".utf8)
        #expect(ModelStore(directory: directory).resumeData == Data("here".utf8))
    }
    @Test func aFailedDownloadOffersRetryAndNothingElseDoes() {
        let app = App()
        app.modelChanged(.failed("Hugging Face answered 503. Try again later."))
        #expect(app.retryable && app.notice == "Model download failed: Hugging Face answered 503. Try again later.")
        app.modelChanged(.downloading(0))
        #expect(!app.retryable && app.notice == nil)
        app.modelChanged(.waiting)
        #expect(app.modelLine == "Waiting for a connection…")
        app.modelChanged(.failed("x"))
        app.notice = "Could not load a.gguf"
        #expect(!app.retryable)
    }
    @Test func onlyTheInstalledModelsFailureCountsEvenAtTheSamePath() async {
        let app = App(), path = app.store.path(ModelStore.models[0]).path  // Ours, so choosing it writes no path to the settings.
        let failures = Mutex<[@Sendable () -> Void]>([])
        app.makeEngine = { _, lost in
            failures.withLock { $0.append(lost) }
            return CountingCompleter("")
        }
        app.use(path: path)
        #expect(await soon { app.isActive(path: path) })
        app.use(path: path)  // The same file again: a second engine.
        #expect(await soon { failures.withLock { $0.count } == 2 })
        try? await Task.sleep(for: .milliseconds(100))  // Its install, on main.
        failures.withLock { $0[0] }()  // The replaced one, late.
        try? await Task.sleep(for: .milliseconds(100))
        #expect(app.isActive(path: path) && app.notice == nil)
        failures.withLock { $0[1] }()
        #expect(await soon { !app.ready })
        #expect(app.modelLine == "No model loaded" && app.notice == "Could not load " + ModelStore.models[0].file)
    }
    @Test func aLoadUnderWayAtQuitFinishesAndClosesAndOneQueuedBehindItNeverLoads() {
        let app = App(), model = CountingCompleter(""), gate = DispatchSemaphore(value: 0), started = DispatchSemaphore(value: 0)
        let builds = Atomic<Int>(0)
        app.makeEngine = { _, _ in
            builds.add(1, ordering: .relaxed)
            started.signal()
            gate.wait()
            return model
        }
        app.use(path: app.store.path(ModelStore.models[0]).path)
        app.use(path: "/nonexistent/queued.gguf")
        started.wait()  // The first load is under way; the second waits behind it.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { gate.signal(); gate.signal() }  // A second so a wrong load fails, not hangs.
        app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        #expect(model.unloads.load(ordering: .relaxed) == 1)
        #expect(builds.load(ordering: .relaxed) == 1)
    }
    @Test func aModelLoadedButNotYetInstalledAtQuitCloses() {
        let app = App(), model = CountingCompleter(""), built = DispatchSemaphore(value: 0)
        app.makeEngine = { _, _ in
            built.signal()
            return model
        }
        app.use(path: app.store.path(ModelStore.models[0]).path)
        built.wait()  // Main is held, so its install can't run before the quit.
        app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        #expect(model.unloads.load(ordering: .relaxed) == 1)
    }
    @Test func nothingToStopWhileVerifyingSoQuitIsNotHeld() async throws {
        let (store, states) = store()
        var stopped = false
        #expect(!store.stop { stopped = true })
        store.fetch(model(status: 0, repo: "stall"))
        #expect(await soon { states.all.contains { if case .downloading(let done) = $0 { done > 0 } else { false } } })
        let file = directory.appendingPathComponent("partial")
        try Data("abd".utf8).write(to: file)
        store.urlSession(URLSession.shared, downloadTask: URLSession.shared.downloadTask(with: URL(fileURLWithPath: "/")), didFinishDownloadingTo: file)
        #expect(store.isBusy && !store.stop { stopped = true })  // Verifying: a session, but no download.
        #expect(!stopped)
    }
    @Test func aStopSavesWhereItGotToBeforeItSaysDone() async {
        let (store, states) = store()
        store.fetch(model(status: 0, repo: "stall"))
        #expect(await soon { states.all.contains { if case .downloading(let done) = $0 { done > 0 } else { false } } })
        var savedFirst: Bool?
        #expect(store.stop { savedFirst = store.resumeData != nil })
        #expect(await soon { savedFirst != nil })
        #expect(savedFirst == true && !store.isBusy)
    }
    @Test func theModelLineNamesTheModelAndTheDownloadsSize() {
        let app = App()
        app.modelChanged(.downloading(0.37))
        #expect(app.modelLine == "Downloading \(ModelStore.models[0].name): 37% of \(ModelStore.models[0].sizeText)")
        app.modelChanged(.cancelled)
        app.activePath = app.store.path(ModelStore.models[0]).path
        #expect(app.modelLine == ModelStore.models[0].name)
    }
    @Test func fastFixerModeDownloadsWithoutReplacingMainModel() throws {
        #expect(ModelStore.fastFixer.sizeText == "105 MB")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("halftype-fastfix-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (mockStore, _) = store()
        let app = App(tap: FakeTap(), store: mockStore)
        let wasFixes = app.fixesTyping, wasMode = app.fixMode
        defer { app.fixesTyping = wasFixes; app.fixMode = wasMode }
        let mainPath = mockStore.path(ModelStore.models[0]).path
        app.activePath = mainPath
        var opened = false
        app.makeEngine = { _, _ in opened = true; return nil }
        app.fetchFastFixer()
        app.store.cancel()
        // Completing a fast-fixer fetch must wire the fixer without reopening/replacing the suggestion model.
        app.modelChanged(.ready)
        #expect(app.activePath == mainPath && !opened)
    }
    @Test func theLineSaysWhyAndNotSureReadsAsWorking() {
        func line(trusted: Bool = true, active: Bool = true, obstacle: KeyTap.Obstacle? = nil, ready: Bool = true, _ why: Watcher.Why) -> String? {
            App.line(trusted: trusted, active: active, obstacle: obstacle, ready: ready, why: why)
        }
        #expect(line(.unsure) == "Working. Not sure enough to suggest yet.")
        #expect(line(.shown) == "Working." && line(.idle) == "Working.")
        #expect(line(.noFont) == "This field doesn't report its font, so no suggestion here.")
        #expect(line(.textAfter) == "Text after the cursor, so no suggestion here.")
        // What comes first: the permission, then off or paused, then Tab's way to us, then the model.
        #expect(line(trusted: false, active: false, obstacle: .tapOff, .unsure) == "Halftype needs Accessibility permission.")
        #expect(line(active: false, obstacle: .secureInput, .unsure) == nil)
        #expect(line(obstacle: .secureInput, ready: false, .unsure) == KeyTap.Obstacle.secureInput.rawValue)
        #expect(line(ready: false, .shown) == "The model isn't ready yet.")
        #expect(line(.blocked) == "Working.", "an obstacle that has gone")
        let all: [Watcher.Why] = [.shown, .idle, .unsure, .unreadable, .blocked, .textAfter, .notTwoSet, .noModel, .noCaret, .noFont, .rightToLeft, .noRoom]
        #expect(all.allSatisfy { line($0)?.hasSuffix(".") == true })
    }
    @Test func aReasonFromAnEarlierBindingIsDropped() {
        let app = App()
        app.binding = 7
        app.whyChanged(.noFont, binding: 6)
        #expect(app.why == .unreadable)
        app.whyChanged(.noFont, binding: 7)
        #expect(app.why == .noFont)
    }
    @Test func underTheKeysOnlyAReasonInTheWay() {
        let app = App(tap: FakeTap())
        app.trusted = true
        app.activePath = app.store.path(ModelStore.models[0]).path
        #expect([Watcher.Why.shown, .idle, .unsure].allSatisfy { app.fieldLine($0) == nil }, "the keys alone, never \"Working.\", in our own field")
        #expect(app.fieldLine(.textAfter) == "Text after the cursor, so no suggestion here.")
        // Untrusted while switching, so the rebind binds nothing real.
        let was = app.on
        app.trusted = false
        app.on = false
        app.trusted = true
        #expect(app.fieldLine(.textAfter) == nil && app.line(for: .shown) == nil, "off: no keys and no reason")
        app.trusted = false
        app.on = was
    }
    @Test func theRunningAppsLeaveOutPausedOnesAndHalftype() {
        let all = App.runningApps(except: [])
        let some = Set(all.prefix(1))
        #expect(App.runningApps(except: some) == all.filter { !some.contains($0) })
        #expect(!all.contains(Bundle.main.bundleIdentifier ?? "-"))
    }
    @Test func theIconShowsState() {
        #expect(App.icon(active: true, problem: false, downloading: nil) == App.Icon())
        #expect(App.icon(active: false, problem: false, downloading: nil) == App.Icon(dimmed: true))
        #expect(App.icon(active: true, problem: true, downloading: nil) == App.Icon(mark: true))
        #expect(App.icon(active: true, problem: false, downloading: 0.374) == App.Icon(title: "37%"))
    }
    @Test func theMenuIsPlain() {
        let app = App()
        app.activePath = app.store.path(ModelStore.models[0]).path
        app.readPredictions = { false }
        let menu = NSMenu()
        app.menuNeedsUpdate(menu)
        var titles = menu.items.map(\.title)
        #expect(titles.contains("Suggestions") && titles.contains(ModelStore.models[0].name) && titles.contains("Halftype needs Accessibility permission."))
        #expect(!titles.contains { $0.contains(".gguf") || $0 == "Halftype" })
        #expect(!titles.contains("Turn Off macOS Predictions…"))
        app.readPredictions = { true }
        app.menuNeedsUpdate(menu)
        titles = menu.items.map(\.title)
        #expect(titles.contains("Turn Off macOS Predictions…"))
        // A downloaded update is offered at once, and its item runs Sparkle's install.
        var installed = false
        app.readyUpdate = ("0.1.8", { installed = true })
        app.menuNeedsUpdate(menu)
        let item = menu.items.first { $0.title == "Halftype 0.1.8 is ready: Restart to Update" }
        #expect(item != nil)
        if let item, let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
        #expect(installed)
        // With Update Automatically off, a found update is offered for Sparkle to show.
        app.readyUpdate = nil
        app.availableUpdate = "0.1.9"
        app.menuNeedsUpdate(menu)
        #expect(menu.items.contains { $0.title == "Halftype 0.1.9 is available: Update…" && $0.action == #selector(App.checkForUpdates) })
    }
    @Test func practiceAnswersItsSentencesAndLeavesTheRestToTheModel() async {
        final class Model: Completer, @unchecked Sendable {
            var asked = 0
            func suggest(prefix: String, fragment: String, composing: String, onResult: @escaping @Sendable (Suggestion?) -> Void) { asked += 1; onResult(Suggestion(text: " model", gate: 0)) }
            func cancel() {}
            func unload() {}
        }
        let model = Model(), practice = Practice(over: model)
        let ours = Mutex<String?>(nil), other = Mutex<String?>(nil)
        practice.suggest(prefix: "Thanks so much for the", fragment: "", composing: " ") { r in ours.withLock { $0 = r?.text } }
        practice.suggest(prefix: "Something else", fragment: "", composing: " ") { r in other.withLock { $0 = r?.text } }
        #expect(ours.withLock { $0 } == " birthday wishes, it made my day." && other.withLock { $0 } == " model" && model.asked == 1)
    }

    @Test func eachLessonStartsOnAPracticeSentence() {
        for step in Onboarding.Step.allCases {
            guard let lesson = Lesson.of(step) else { continue }
            #expect(Practice.rest(after: lesson.prefill) != nil, "\(step) would wait for the model")
        }
    }

    @Test func practiceFinishesOnlyItsOwnSentence() {
        #expect(Practice.rest(after: "Please let me know if you have any") == " questions or concerns.")
        #expect(Practice.rest(after: "Context.\nPlease let me know if you have any qu") == "estions or concerns.")
        #expect(Practice.rest(after: "Please let me know if you have any questions or concerns.") == nil, "nothing past the end")
        #expect(Practice.rest(after: "Running a little late") == nil)
        #expect(Practice.rest(after: "Please") == nil, "too little to be sure it's the practice")
        // Before a model, the prefill comes for practice, in English.
        let app = App()
        app.practicing = true
        app.fresh = true
        #expect(app.takePrefill(draft: "") == "Please let me know if you have any")
        #expect(app.takePrefill(draft: "") != nil, "again in a field opened again, as practice knows only this sentence")
        #expect(app.takePrefill(draft: "mine") == nil)
    }

    @Test func theGuideSitsBesideSettingsAndStaysOnScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900), card = CGSize(width: 200, height: 180)
        let (left, onLeft) = SettingsGuide.place(beside: CGRect(x: 600, y: 200, width: 700, height: 600), size: card, in: screen)
        #expect(onLeft && left.x == 600 - 14 - 200 && left.y == 800 - 120 - 180)
        let (right, onRight) = SettingsGuide.place(beside: CGRect(x: 50, y: 200, width: 700, height: 600), size: card, in: screen)
        #expect(!onRight && right.x == 750 + 14)
        let (inside, _) = SettingsGuide.place(beside: CGRect(x: 50, y: 0, width: 1340, height: 900), size: card, in: screen)
        #expect(inside.x == 64 && inside.y >= 0 && inside.y + card.height <= 900)
    }

    @Test func theFieldIsPrefilledOnlyOnAFreshLaunchOnceReady() {
        #expect(App.prefill(fresh: true, ready: true, draft: "", korean: false) == "Please let me know if you have any")
        #expect(App.prefill(fresh: true, ready: true, draft: "", korean: true) == "안녕하세요. 만나서 반갑")
        #expect(App.prefill(fresh: false, ready: true, draft: "", korean: false) == nil)
        #expect(App.prefill(fresh: true, ready: false, draft: "", korean: false) == nil)
        #expect(App.prefill(fresh: true, ready: true, draft: "mine", korean: false) == nil)
        let app = App()
        app.activePath = app.store.path(ModelStore.models[0]).path
        app.fresh = true
        #expect(app.takePrefill(draft: "") != nil)
        #expect(app.takePrefill(draft: "") == nil, "once")
    }
    @Test func onlyAModelNotInUseCanBeDeleted() throws {
        let app = App()
        let (kanana, qwen) = (ModelStore.models[0], ModelStore.models[1])  // Any two of ours.
        app.activePath = app.store.path(kanana).path
        #expect(!app.canDelete(kanana) && app.canDelete(qwen))
        app.downloading = qwen.id
        #expect(!app.canDelete(qwen))
        // The file op itself, on a store of its own: never the real models.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ModelStore(directory: directory)
        try Data().write(to: store.path(qwen))
        store.delete(qwen)
        #expect(!FileManager.default.fileExists(atPath: store.path(qwen).path))
    }
}

@Suite struct ModelTests {
    @Test func verifiesSizeAndHash() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("abc".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        #expect(try ModelStore.verify(file, size: 3, sha256: abc))
        #expect(try !ModelStore.verify(file, size: 4, sha256: abc))
        #expect(try !ModelStore.verify(file, size: 3, sha256: String(repeating: "0", count: 64)))
    }
    @Test func onlyUnverifiedFilesAreLeftovers() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let left = directory.appendingPathComponent("a.gguf.unverified"), model = directory.appendingPathComponent("a.gguf")
        try Data().write(to: left)
        try Data().write(to: model)
        ModelStore(directory: directory).removeLeftovers()
        #expect(!FileManager.default.fileExists(atPath: left.path))
        #expect(FileManager.default.fileExists(atPath: model.path))
    }

    @Test func aFailureKeepsWhereItStoppedAndARefusalLetsItGo() throws {
        let store = ModelStore(directory: FileManager.default.temporaryDirectory)
        let session = URLSession(configuration: .ephemeral), task = session.dataTask(with: ModelStore.models[0].url)
        store.urlSession(session, task: task, didCompleteWithError: NSError(domain: NSURLErrorDomain, code: -1, userInfo: [NSURLSessionDownloadTaskResumeData: Data("here".utf8)]))
        #expect(store.resumeData == Data("here".utf8))
        store.urlSession(session, task: task, didCompleteWithError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
        #expect(store.resumeData == Data("here".utf8), "cancel records its own, so a cancellation leaves it alone")
        store.urlSession(session, task: task, didCompleteWithError: NSError(domain: NSURLErrorDomain, code: -3003))
        #expect(store.resumeData == nil)
    }
}

/// The Settings card for real: opens System Settings at Accessibility and docks the card beside it, then a screenshot. It takes focus,
/// so ask first. Reaches the one onboarding step a Mac that already has the grant can't: `HALFTYPE_GUIDE=<png> swift test --filter GuideLive`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["HALFTYPE_GUIDE"] != nil)) @MainActor struct GuideLive {
    @Test func theCardDocksBesideSettings() throws {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        let guide = SettingsGuide()
        guide.show()
        RunLoop.main.run(until: Date().addingTimeInterval(4))
        let settings = try #require(SettingsGuide.settingsFrame(), "System Settings has no window")
        let card = try #require(guide.panel, "no card")
        #expect(card.isVisible && (abs(card.frame.maxX + 14 - settings.minX) < 1 || abs(card.frame.minX - 14 - settings.maxX) < 1 || settings.contains(card.frame.origin)))
        let shot = Process()
        shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        shot.arguments = ["-x", ProcessInfo.processInfo.environment["HALFTYPE_GUIDE"]!]
        try shot.run()
        shot.waitUntilExit()
        guide.close()
        #expect(guide.panel == nil)
    }
}

/// The window's states as PNGs, drawn off screen, so nothing takes focus. `HALFTYPE_SHOTS=<dir> swift test --filter WindowShots`. cacheDisplay leaves out SwiftUI's Canvas, so the ribbon shows only in 15.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["HALFTYPE_SHOTS"] != nil)) @MainActor struct WindowShots {
    let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HALFTYPE_SHOTS"] ?? "")

    func app(_ set: (App) -> Void) -> App {
        let app = App(tap: FakeTap())
        app.readPredictions = { false }
        set(app)
        return app
    }
    func textView(in view: NSView) -> NSTextView? { (view as? NSTextView) ?? view.subviews.lazy.compactMap(textView).first }

    @discardableResult func shoot(_ name: String, _ app: App, page: Root.Page = .field) -> NSView {
        let host = NSHostingView(rootView: Root(app: app, page: page))
        host.frame = CGRect(x: 0, y: 0, width: 860, height: 600)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: rep)
        try! rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent("\(name).png"))
        return host
    }

    /// A window ordered in at the back, never key, captured by its ID: the only picture with both the ribbon and a ScrollView.
    func onScreen(_ name: String, _ root: Root, _ size: CGSize, wait: TimeInterval = 1.2) throws {
        // The app's own window style (`showWindow`), so the title bar sets the safe area as it does there.
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentView = NSHostingView(rootView: root)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(wait))
        let file = dir.appendingPathComponent("\(name).png"), shot = Process()
        try? FileManager.default.removeItem(at: file)  // An old PNG must not pass for this run's.
        shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        shot.arguments = ["-x", "-o", "-l\(window.windowNumber)", file.path]
        try shot.run()
        shot.waitUntilExit()
        #expect(shot.terminationStatus == 0, "screencapture needs Screen Recording for the terminal running the tests")
        #expect(NSImage(contentsOf: file) != nil, "no picture of \(name)")
    }

    @Test func fixTypos() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, model, on, mode, words) in [
            ("off", 0, false, App.FixMode.accurate, []),
            ("on", 0, true, App.FixMode.accurate, ["kubectl", "Siobhan", "jiwon"]),
            ("fast", 0, true, App.FixMode.fast, ["kubectl", "Siobhan", "jiwon"]),
            ("qwen", 1, false, App.FixMode.accurate, []),
        ] as [(String, Int, Bool, App.FixMode, [String])] {
            let app = app { $0.trusted = true; $0.activePath = $0.store.path(ModelStore.models[model]).path; $0.learn(words.map { .init(word: $0, instead: "x", restored: true) }) }
            let wasOn = app.fixesTyping, wasMode = app.fixMode
            app.fixesTyping = on
            app.fixMode = mode
            defer { app.fixesTyping = wasOn; app.fixMode = wasMode }
            try onScreen("18-fix-typos-\(name)", Root(app: app, page: .vibeTyping), CGSize(width: 860, height: 600))
        }
    }

    @Test func states() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ready: (App) -> Void = { $0.trusted = true; $0.activePath = $0.store.path(ModelStore.models[0]).path }
        shoot("1-allow-downloading", app { $0.modelChanged(.downloading(0.37)) })
        shoot("2-field-downloading", app { $0.trusted = true; $0.modelChanged(.downloading(0.37)) })
        // The welcome at its offer (glass), then played out; the others as they open.
        for (step, wait, name) in [(Onboarding.Step.welcome, 2.3, "0-welcome-offer"), (.welcome, 4.5, "0-welcome"), (.allow, 1.2, "1-allow"), (.tab, 1.2, "2-tab"), (.shiftTab, 1.2, "3-shift-tab"), (.esc, 1.2, "4-esc"), (.done, 1.2, "5-done")] {
            try onScreen("17-onboarding-\(name)", Root(app: app { $0.onboarding = true; $0.trusted = step.rawValue > 1; $0.practicing = true; $0.fresh = true
                $0.modelChanged(.downloading(0.41)) }, onboardingStep: step), CGSize(width: 720, height: 500), wait: wait)
        }
        let host = shoot("3-prefilled-teach", app { ready($0); $0.fresh = true; $0.why = .shown })
        let field = try #require(textView(in: host))
        #expect(field.string == "Please let me know if you have any")
        #expect(field.selectedRange() == NSRange(location: field.string.utf16.count, length: 0), "the caret at the end, where a ghost goes")
        shoot("4-teach", app { ready($0); $0.why = .shown })
        shoot("5-unsure", app { ready($0); $0.why = .unsure })
        shoot("6-text-after", app { ready($0); $0.why = .textAfter })
        shoot("7-predictions", app { ready($0); $0.why = .unsure; $0.readPredictions = { true } })
        shoot("8-no-font", app { ready($0); $0.why = .noFont })
        shoot("9-failed-download", app { $0.trusted = true; $0.modelChanged(.failed("Hugging Face answered 503. Try again later.")) })
        shoot("10-models-delete", app { $0.trusted = true; $0.activePath = $0.store.directory.appendingPathComponent(ModelStore.models[0].file).path }, page: .models)
        // The whole window with its ribbon, at the smallest size, the usual one and a large one, on every page.
        // ImageRenderer draws no ScrollView, so these are a real window, shown behind everything without taking focus.
        for (width, height) in [(720.0, 480.0), (860.0, 600.0), (1100.0, 820.0)] {
            for page in Root.Page.allCases {
                try onScreen("15-window-\(Int(width))x\(Int(height))-\(page.rawValue.lowercased().replacingOccurrences(of: " ", with: "-"))",
                             Root(app: app { ready($0); $0.why = .idle }, page: page), CGSize(width: width, height: height))
            }
        }
        shoot("11-accepted-predictions", app { ready($0); $0.why = .idle; $0.readPredictions = { true } })
    }

    /// The ⌃⌥ card on an invented suggestion, light and dark, in a real window behind everything: its material needs one.
    @Test func peek() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let context = "Mina: did you get the tickets for saturday?\nMe: yes, two for the evening show\nMina: great, I'll book a table nearby\n"
            + "Mina: are we still on for tomorrow?\nMina: I can meet at the station at 6"
        let prompt = Prompt.make(context: context, before: "Perfect, thanks for sorting it all out.\n\nSounds good, see you tomo")
        let tokens = [Token(bytes: Array(" tomorrow".utf8), logprob: -0.12), Token(bytes: Array(" at".utf8), logprob: -0.41),
                      Token(bytes: Array(" the".utf8), logprob: -0.22), Token(bytes: Array(" station".utf8), logprob: -0.3)]
        var peek = try #require(Peek.make(tokens, prompt: prompt, context: context.count, shown: "rrow at the", tuning: Tuning()))
        peek.taken = 4  // "tomorrow" typed through
        for (name, look, whole) in [("light", NSAppearance.Name.aqua, false), ("dark", .darkAqua, false), ("whole-dark", .darkAqua, true)] {
            let host = NSHostingView(rootView: PeekCard(peek: peek, whole: whole))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: look)
            window.isOpaque = false
            window.backgroundColor = look == .aqua ? .white : .black
            window.contentView = host
            window.orderBack(nil)
            defer { window.orderOut(nil) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.8))
            let file = dir.appendingPathComponent("19-peek-\(name).png"), shot = Process()
            try? FileManager.default.removeItem(at: file)
            shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            shot.arguments = ["-x", "-o", "-l\(window.windowNumber)", file.path]
            try shot.run()
            shot.waitUntilExit()
            #expect(NSImage(contentsOf: file) != nil, "no picture of the card")
        }
    }

    /// The Stats page on Week, Month and All with docs/design/stats/sample-tally-2.json (made-up weeks ending 2026-11-09), in a real window behind everything.
    /// Run it on 2026-11-09 or soon after: the page reads today from the clock.
    @Test func stats() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../docs/design/stats/sample-tally-2.json")
        let tally = try JSONDecoder().decode(Tally.self, from: Data(contentsOf: file))
        defer { StatsPage.opening = .week }
        for span in StatsPage.Span.allCases {
            StatsPage.opening = span
            try onScreen("16-stats-\(span.rawValue.lowercased())", Root(app: app { $0.tally = tally; $0.trusted = true }, page: .stats), CGSize(width: 720, height: 500))
        }
    }

    @Test func icons() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")
        let glyph = try #require(NSImage(contentsOf: resources.appendingPathComponent("MenuBarTemplate@2x.png")))
        glyph.size = CGSize(width: 18, height: 18)
        let marked = App.marked(glyph)
        for dark in [false, true] {
            let image = NSImage(size: CGSize(width: 240, height: 24), flipped: false) { rect in
                (dark ? NSColor(white: 0.15, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
                rect.fill()
                let ink = dark ? NSColor.white : NSColor.black
                func draw(_ image: NSImage, x: CGFloat, alpha: CGFloat, title: String = "") {
                    let tinted = NSImage(size: image.size, flipped: false) { r in
                        image.draw(in: r)
                        ink.setFill()
                        r.fill(using: .sourceAtop)
                        return true
                    }
                    tinted.draw(in: CGRect(x: x, y: 3, width: 18, height: 18), from: .zero, operation: .sourceOver, fraction: alpha)
                    (title as NSString).draw(at: CGPoint(x: x + 21, y: 4), withAttributes: [.font: NSFont.menuBarFont(ofSize: 0), .foregroundColor: ink.withAlphaComponent(alpha)])
                }
                draw(glyph, x: 8, alpha: 1)
                draw(glyph, x: 48, alpha: 0.4)
                // Drawn as the menu bar would: it isn't a template, and takes its colours from the appearance it's drawn in.
                NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance { marked.draw(in: CGRect(x: 88, y: 3, width: 18, height: 18)) }
                draw(glyph, x: 128, alpha: 1, title: "37%")
                return true
            }
            let rep = NSBitmapImageRep(data: image.tiffRepresentation(using: .none, factor: 2)!)!  // Two pixels a point, as on a Retina bar.
            try rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent(dark ? "12-icons-dark.png" : "12-icons.png"))
        }
    }
}

@Suite struct GlintTests {
    @MainActor @Test(.enabled(if: !NSScreen.screens.isEmpty)) func typingThroughTrimsTheGhostInPlace() throws {
        let panel = GhostPanel()
        defer { panel.hideGhost() }
        let spec = GhostSpec(text: " notes", caret: CGRect(x: 200, y: 200, width: 0, height: 18), frame: CGRect(x: 100, y: 190, width: 400, height: 40),
                             fontSize: 15, fontName: nil, color: nil, lineLeft: nil, previousCharacter: "e", mayWrap: false)
        try #require(panel.show(spec) != nil)
        let drawn = try #require(panel.view.layout), frame = panel.frame
        let second = drawn.manager.location(forGlyphAt: 2)
        panel.trim(" ", drawing: panel.drawing)
        panel.trim("n", drawing: panel.drawing)
        let trimmed = try #require(panel.view.layout)
        #expect(trimmed.glyphs.location == 2 && NSMaxRange(trimmed.glyphs) == NSMaxRange(drawn.glyphs))
        #expect(trimmed.manager.location(forGlyphAt: 2) == second && panel.frame == frame, "the rest stays exactly where it was")
        panel.trim("x", drawing: panel.drawing)
        panel.trim("o", drawing: panel.drawing - 1)
        #expect(panel.view.layout?.glyphs == trimmed.glyphs, "a letter not next, or for another drawing, changes nothing")
        panel.took("otes", drawing: panel.drawing)
        #expect(panel.view.layout?.glyphs.length == 0, "a Tab's words are trimmed too, in any app, so the ghost never sits on the real text")
    }

    // A display link fires only for a view on a display, so a headless run skips this.
    @MainActor @Test(.enabled(if: !NSScreen.screens.isEmpty)) func aGlintPlaysThroughAndGoes() throws {
        let spec = GhostSpec(text: " notes", caret: CGRect(x: 200, y: 200, width: 0, height: 18), frame: CGRect(x: 100, y: 190, width: 400, height: 40),
                             fontSize: 15, fontName: nil, color: nil, lineLeft: nil, previousCharacter: "e", mayWrap: false, glass: true)
        let layout = try #require(GhostLayout.make(spec))
        let panel = GlintPanel()
        panel.play(layout, taken: NSRange(location: 0, length: 6), frame: CGRect(x: 100, y: 100, width: 300, height: 30))
        #expect(panel.isVisible)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        #expect(!panel.isVisible, "the display link ran it to the end and took it down")
    }

    @MainActor @Test(.enabled(if: !NSScreen.screens.isEmpty && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
    func inAnotherAppTheMotionWaitsForTheAcceptToLand() throws {
        let caret = CGRect(x: 200, y: 200, width: 0, height: 18), there = caret.offsetBy(dx: 40, dy: 0)
        let spec = GhostSpec(text: " notes", caret: caret, frame: CGRect(x: 100, y: 190, width: 400, height: 40),
                             fontSize: 15, fontName: nil, color: nil, lineLeft: nil, previousCharacter: "e", mayWrap: false)
        let panel = GhostPanel()
        defer { panel.hideGhost() }
        try #require(panel.show(spec) != nil)
        panel.landed(at: there)
        #expect(!panel.caretMotion.isVisible, "no Tab, no motion")
        panel.took(" notes", drawing: panel.drawing - 1)
        panel.landed(at: there)
        #expect(!panel.caretMotion.isVisible, "a Tab armed on an earlier drawing")
        panel.took(" notes", drawing: panel.drawing)
        panel.landed(at: caret)
        #expect(!panel.caretMotion.isVisible, "the caret hasn't moved")
        panel.took(" notes", drawing: panel.drawing)
        panel.landed(at: there)
        #expect(panel.caretMotion.isVisible)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        #expect(!panel.caretMotion.isVisible, "played through and gone")
        try #require(panel.show(spec) != nil)
        panel.took(nil, drawing: panel.drawing)
        panel.landed(at: there)
        #expect(panel.caretMotion.isVisible, "a 2-set Tab, which types keys and so has no text to trim, plays it too")
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        panel.motion = .off
        try #require(panel.show(spec) != nil)
        panel.took(" notes", drawing: panel.drawing)
        panel.landed(at: there)
        #expect(!panel.caretMotion.isVisible)
    }

    /// The trail runs along the line's foot between the two carets; when the words wrapped there is no line to run along, so it flashes.
    @Test func aTrailOnOneLineAndAFlashAcrossLines() throws {
        func paint(_ motion: AcceptMotion, to: CGRect) throws -> (foot: UInt8, caret: UInt8) {
            let ctx = try #require(CGContext(data: nil, width: 200, height: 60, bitsPerComponent: 8, bytesPerRow: 800, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.translateBy(x: 0, y: 60); ctx.scaleBy(x: 1, y: -1)  // y down, as the view is
            // No NSGraphicsContext.current, as in the Settings preview's Canvas: the motion must draw into the context it is given.
            AcceptMotion.draw(motion, from: CGRect(x: 20, y: 10, width: 0, height: 16), to: to, progress: 0.1, in: ctx)
            let px = ctx.data!.assumingMemoryBound(to: UInt8.self)
            func alpha(_ x: Int, _ y: Int) -> UInt8 { px[y * 800 + x * 4 + 3] }
            return (alpha(100, 27), alpha(Int(to.midX), Int(to.midY)))
        }
        let sameLine = CGRect(x: 120, y: 10, width: 0, height: 16), nextLine = CGRect(x: 60, y: 30, width: 0, height: 16)
        #expect(try paint(.trail, to: sameLine).foot > 0)
        #expect(try paint(.flash, to: sameLine).foot == 0)
        #expect(try paint(.flash, to: sameLine).caret > 0)
        #expect(try paint(.trail, to: nextLine).caret > 0, "wrapped: the trail's flash")
        #expect(try paint(.off, to: sameLine) == (0, 0))
    }

    @Test func quickTabsLightTheNextWordsNotTheFirstAgain() {
        #expect(GhostPanel.next(" very", in: " very very good", after: 0) == NSRange(location: 0, length: 5))
        #expect(GhostPanel.next(" very", in: " very very good", after: 5) == NSRange(location: 5, length: 5))
        #expect(GhostPanel.next(" good", in: " very very good", after: 10) == NSRange(location: 10, length: 5))
        #expect(GhostPanel.next(" good", in: " very very good", after: 0) == nil, "not what comes next: no glint, rather than the wrong place")
        #expect(GhostPanel.next(" good!", in: " very very good", after: 10) == nil)
        #expect(GhostPanel.next("", in: " very", after: 0) == nil)
    }
}

@Suite struct RenameTests {
    @Test func itdasFolderAndSettingsMoveOnceWithTheirPaths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("halftype-move-\(UUID().uuidString)")
        let old = root.appendingPathComponent("Itda"), new = root.appendingPathComponent("Halftype")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)  // made first, as a launch would
        try Data("m".utf8).write(to: old.appendingPathComponent("m.gguf"))
        for folder in [old, new] { try FileManager.default.createDirectory(at: folder.appendingPathComponent("adapters/k"), withIntermediateDirectories: true) }
        try Data("a".utf8).write(to: old.appendingPathComponent("adapters/k/a.gguf"))
        let name = "halftype-test-\(UUID().uuidString)", oldName = name + ".old"
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.setPersistentDomain(["modelPath": old.path + "/m.gguf", "on": false, "pausedApps": ["a"], "ownModels": [old.path + "/gone.gguf"]], forName: oldName)
        defer { defaults.removePersistentDomain(forName: name); defaults.removePersistentDomain(forName: oldName); try? FileManager.default.removeItem(at: root) }
        moveFromItda(defaults, oldDomain: oldName, support: new)
        #expect(FileManager.default.fileExists(atPath: new.appendingPathComponent("m.gguf").path))
        #expect(FileManager.default.fileExists(atPath: new.appendingPathComponent("adapters/k/a.gguf").path))
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(defaults.string(forKey: "modelPath") == new.path + "/m.gguf")
        #expect(defaults.stringArray(forKey: "ownModels") == [old.path + "/gone.gguf"])  // nothing arrived, so untouched
        #expect(defaults.object(forKey: "on") as? Bool == false && defaults.stringArray(forKey: "pausedApps") == ["a"])
        defaults.set(true, forKey: "on")
        moveFromItda(defaults, oldDomain: oldName, support: new)
        #expect(defaults.bool(forKey: "on"))
        // A file that failed to move the first time moves on a later launch, and its path follows.
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data("l".utf8).write(to: old.appendingPathComponent("late.gguf"))
        defaults.set(old.path + "/late.gguf", forKey: "modelPath")
        moveFromItda(defaults, oldDomain: oldName, support: new)
        #expect(defaults.string(forKey: "modelPath") == new.path + "/late.gguf")
    }
}

@Suite struct TypingTests {
    private func store(_ key: SymmetricKey?, file: URL? = nil, deleted: @escaping () -> Bool = { true }) -> Typing {
        Typing(file: file ?? FileManager.default.temporaryDirectory.appendingPathComponent("typing-\(UUID().uuidString).sealed"),
               key: { _ in key }, deleteKey: deleted)
    }

    @Test func recordsComeBackSealedAndInOrder() throws {
        let typing = store(SymmetricKey(size: .bits256))
        defer { try? FileManager.default.removeItem(at: typing.file) }
        let a = Typing.Record(date: Date(timeIntervalSince1970: 1), context: "Sam: lunch?\n\n", text: "sure, noon works")
        let b = Typing.Record(date: Date(timeIntervalSince1970: 2), context: "", text: "see you there")
        typing.append(a, began: Date()); typing.append(b, began: Date()); typing.append(b, began: Date())  // the same text twice running is kept once
        #expect(typing.all() == [a, b])
        let raw = try String(contentsOf: typing.file, encoding: .utf8)
        #expect(!raw.contains("noon") && !raw.contains("lunch"))
        let attributes = try FileManager.default.attributesOfItem(atPath: typing.file.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
        #expect(try typing.file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test func anotherKeyOrATamperedLineReadsNothing() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("typing-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: file) }
        let typing = store(SymmetricKey(size: .bits256), file: file)
        typing.append(.init(date: Date(), context: "", text: "first message here"), began: Date())
        _ = typing.all()
        #expect(store(SymmetricKey(size: .bits256), file: file).all().isEmpty)
        #expect(store(nil, file: file).all().isEmpty)
        var data = try Data(contentsOf: file)
        data[10] ^= 1
        try data.write(to: file)
        #expect(typing.all().isEmpty)
    }

    @Test func pruneDropsTheOldAndDeleteAllTakesTheKeyToo() throws {
        var keyGone = false
        let typing = store(SymmetricKey(size: .bits256), deleted: { keyGone = true; return true })
        defer { try? FileManager.default.removeItem(at: typing.file) }
        typing.append(.init(date: Date(timeIntervalSince1970: 1), context: "", text: "an old message"), began: Date())
        typing.append(.init(date: Date(), context: "", text: "a new message"), began: Date())
        typing.prune(before: Date(timeIntervalSince1970: 100))
        #expect(typing.all().map(\.text) == ["a new message"])
        let began = Date()
        #expect(typing.deleteAll())
        #expect(!FileManager.default.fileExists(atPath: typing.file.path) && keyGone)
        typing.append(.init(date: Date(), context: "", text: "typed before the delete"), began: began.addingTimeInterval(-1))
        #expect(!typing.exists, "a visit from before Delete All doesn't bring its text back")
    }

    @Test func oneDamagedLineCostsOnlyThatLine() throws {
        let typing = store(SymmetricKey(size: .bits256))
        defer { try? FileManager.default.removeItem(at: typing.file) }
        typing.append(.init(date: Date(), context: "", text: "first message here"), began: Date())
        typing.append(.init(date: Date(), context: "", text: "second message here"), began: Date())
        _ = typing.all()  // waits for the appends
        var data = try Data(contentsOf: typing.file)
        data[20] = data[20] == UInt8(ascii: "A") ? UInt8(ascii: "B") : UInt8(ascii: "A")
        try data.write(to: typing.file)
        typing.append(.init(date: Date(), context: "", text: "third message here"), began: Date())
        #expect(typing.all().map(\.text) == ["second message here", "third message here"])
    }
}
