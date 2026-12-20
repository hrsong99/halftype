import AppKit
import HalftypeCore

/// Attribute reads. Every call may stall on a hung app for up to the messaging timeout, so all of this runs off the main thread.
enum AX {
    /// Short: the default of 6 s would hold the suggestion queue on a hung app. A failed read just means no ghost.
    static let timeout: Float = 0.25

    static func get(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
        own(e) {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, key as CFString, &v) == .success ? v : nil
        }
    }
    static func get(_ e: AXUIElement, _ key: String, _ arg: CFTypeRef) -> CFTypeRef? {
        own(e) {
            var v: CFTypeRef?
            return AXUIElementCopyParameterizedAttributeValue(e, key as CFString, arg, &v) == .success ? v : nil
        }
    }
    /// Every AX call on an element goes through here. Our own window (Try It) answers in-process, on the asking thread, and SwiftUI must be read on the main thread: Tab there crashed
    /// twice in its accessibility frame (2026-11-08). Main only ever waits on the watcher with a deadline (`unprime`), so this can't deadlock.
    static func own<T>(_ e: AXUIElement, _ read: () -> T) -> T {
        var pid: pid_t = 0
        guard !Thread.isMainThread, AXUIElementGetPid(e, &pid) == .success, pid == getpid() else { return read() }
        return DispatchQueue.main.sync(execute: read)
    }
    static func element(_ v: CFTypeRef?) -> AXUIElement? {
        guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    static func rect(_ v: CFTypeRef?) -> CGRect? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CGRect.zero
        return AXValueGetValue(v as! AXValue, .cgRect, &r) ? r : nil
    }
    static func range(_ v: CFTypeRef?) -> CFRange? {
        guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CFRange()
        return AXValueGetValue(v as! AXValue, .cfRange, &r) ? r : nil
    }
    static func valueIsSettable(_ e: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        return own(e) { AXUIElementIsAttributeSettable(e, "AXValue" as CFString, &settable) == .success } && settable.boolValue
    }
    static func startMarker(_ range: CFTypeRef?) -> AXTextMarker? {
        guard let range, CFGetTypeID(range) == AXTextMarkerRangeGetTypeID() else { return nil }
        return AXTextMarkerRangeCopyStartMarker((range as! AXTextMarkerRange))
    }
    static func string(_ e: AXUIElement, length: Int) -> String? {
        var r = CFRange(location: 0, length: length)
        return get(e, "AXStringForRange", AXValueCreate(.cfRange, &r)!) as? String
    }
    /// What came of selecting what a fix replaces. `late`: the caret isn't where the text ends, so nothing was asked of the host.
    enum Selected { case yes, no, late }
    /// Selects `text`, which ends at the caret and starts at `at` in the host's own offsets, and waits until the host shows exactly that
    /// selected: Chromium says yes to the request before its page has acted on it. First it waits for the caret to be where the text ends, as the
    /// last key may still be landing; that also means a host too busy to answer is never sent a selection. If it isn't confirmed, the caret goes
    /// back, even after a request that timed out: the host may still act on it, and the next key would replace the line. A host that hangs holds
    /// the tap for under a second; the system turns one off that takes too long.
    static func select(_ e: AXUIElement, at: Int, _ text: String) -> Selected {
        let end = at + text.utf16.count
        func selection() -> CFRange? { range(get(e, "AXSelectedTextRange")) }
        func set(_ location: Int, _ length: Int) -> Bool {
            var r = CFRange(location: location, length: length)
            return own(e) { AXUIElementSetAttributeValue(e, "AXSelectedTextRange" as CFString, AXValueCreate(.cfRange, &r)!) == .success }
        }
        func wait(_ seconds: TimeInterval, _ ready: () -> Bool) -> Bool {
            let until = Date() + seconds
            while !ready() { if Date() >= until { return false }; usleep(4000) }
            return true
        }
        guard wait(0.05, { selection().map { $0.location == end && $0.length == 0 } ?? false }) else { return .late }
        if set(at, end - at), wait(0.2, { (get(e, "AXSelectedText") as? String)?.replacingOccurrences(of: "\u{00A0}", with: " ") == text }) { return .yes }
        // Queued all the same, and a host that doesn't answer can't confirm it.
        if set(end, 0) { _ = wait(0.2) { selection()?.length == 0 } }
        return .no
    }
    static func bounds(_ e: AXUIElement, location: Int, length: Int) -> CGRect? {
        var r = CFRange(location: location, length: length)
        return rect(get(e, "AXBoundsForRange", AXValueCreate(.cfRange, &r)!))
    }
}

/// The text's look at the caret, read with it, as zoom or a resize can change it at any time.
struct FieldTraits {
    var fontSize: CGFloat
    var fontName: String?
    var color: CGColor?
    var lineLeft: CGFloat?
    /// The caret's line up to the caret and its width on screen (markers: web views).
    var typed: Typed? = nil
    /// From the line above to the caret's, only on a wrapped line of one paragraph. Nil: the font's own line height.
    var linePitch: CGFloat? = nil
}

struct Typed: Equatable {
    var text: String
    var width: CGFloat
}

/// One read of the focused field: the text around the caret and where the caret is on screen, in AX coordinates.
struct Reading: Equatable {
    var field: Field
    var caret: CGRect?
    var frame: CGRect
    /// The host reports a non-empty marked range. Absence says nothing: Chromium reports no range, and Apple's 2-set can leave an empty one over a live syllable.
    var marked: Bool
    var webCaret = false
    /// Newlines before the caret that the host's own ranges leave out, so a range read here is asked this much lower.
    var skipped = 0
    var previousCharacter: String { field.before.last.map(String.init) ?? "" }
}

enum Reader {
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox"]

    /// Secure fields and anything that isn't text entry are never read further. A settable value tells a composer from
    /// a terminal or a read-only text area, both of which also report `AXTextArea`.
    static func isEditableText(_ e: AXUIElement, get: AttributeGet = AX.get, settable: (AXUIElement) -> Bool = AX.valueIsSettable) -> Bool {
        guard let role = get(e, "AXRole") as? String, textRoles.contains(role), get(e, "AXSubrole") as? String != "AXSecureTextField" else { return false }
        return settable(e)
    }

    typealias AttributeGet = (AXUIElement, String) -> CFTypeRef?

    /// Nil when there is no text to continue from here: not eligible, no value, or a non-empty selection. Eligibility is asked on
    /// every read, before the value, as a field can turn secure in place and keep its identity; that's three small AX calls per read.
    /// shortcut: reads the whole value on each change (1-3 ms in the fields tested); use AXStringForRange if huge documents lag.
    static func read(_ e: AXUIElement, get: AttributeGet = AX.get, settable: (AXUIElement) -> Bool = AX.valueIsSettable,
                     upTo: (AXUIElement, Int) -> String? = { AX.string($0, length: $1) }) -> Reading? {
        guard isEditableText(e, get: get, settable: settable), let value = get(e, "AXValue") as? String,
              var selection = AX.range(get(e, "AXSelectedTextRange")) else { return nil }
        let at = selection.location  // In the host's own ranges.
        // One more read, only where paragraphs can be: a web view's ranges may leave out the newlines between them. Unchecked, the
        // offset could be a paragraph off, so a range read that fails, times out or comes back short means no reading, in any host.
        if value.utf16.contains(10), selection.length == 0, at > 0 {
            guard let ranged = upTo(e, at), ranged.utf16.count == at else { return nil }
            if !value.utf16.starts(with: ranged.utf16) {
                guard let index = valueIndex(of: ranged, in: value) else { return nil }
                selection.location = index
            }
        }
        guard let (before, after) = slice(value, selection) else { return nil }
        let skipped = selection.location - at
        let frame = AX.rect(get(e, "AXFrame")) ?? .zero
        let caret = caret(e, before: before, skipped: skipped, frame: frame)
        return Reading(field: Field(before: before, after: after), caret: caret?.rect, frame: frame,
                       marked: (AX.range(get(e, "AXTextInputMarkedRange"))?.length ?? 0) > 0, webCaret: caret?.web ?? false, skipped: skipped)
    }

    /// Chromium's contenteditable has a newline between paragraphs in `AXValue` that its ranges and selection leave out, so the caret's
    /// index runs one short per paragraph above. This walks the text up to the caret through the value, skipping only such newlines: the
    /// caret's index in the value, or nil if they don't line up. At a paragraph's start it lands before the break, as both are one offset.
    static func valueIndex(of ranged: String, in value: String) -> Int? {
        let r = Array(ranged.utf16), v = Array(value.utf16)
        var i = 0
        for unit in r {
            while i < v.count, v[i] != unit, v[i] == 10 { i += 1 }
            guard i < v.count, v[i] == unit else { return nil }
            i += 1
        }
        return i
    }

    /// By the selection, never the value's length: T3 reports a trailing newline, and length 1 when empty.
    /// A no-break space is a space: Chromium's contenteditable (T3's composer) holds a space typed at a line's end as U+00A0 until
    /// the next letter, so typing through a ghost's space dropped it, and the model was asked after a character it rarely sees.
    /// One UTF-16 unit for another, so the host's offsets still hold.
    static func slice(_ value: String, _ selection: CFRange) -> (before: String, after: String)? {
        let ns = value.replacingOccurrences(of: "\u{00A0}", with: " ") as NSString
        guard selection.length == 0, selection.location >= 0, selection.location <= ns.length else { return nil }
        return (ns.substring(to: selection.location), ns.substring(from: selection.location))
    }

    /// The marker's rect, else the previous character's right edge, each only if height > 0: failure is a height-0
    /// sentinel with a success code. Nil means no ghost, and a line box on an empty line counts through its origin.
    static func caretRect(marker: CGRect?, previous: CGRect?, frame: CGRect) -> CGRect? {
        var rect: CGRect?
        if let marker, marker.height > 0 {
            rect = CGRect(x: marker.minX, y: marker.minY, width: 0, height: marker.height)
        } else if let previous, previous.height > 0 {
            rect = CGRect(x: previous.maxX, y: previous.minY, width: 0, height: previous.height)
        }
        // A caret outside its own field is scrolled out of sight, or a stale answer.
        guard let rect, frame.insetBy(dx: -1, dy: -1).contains(CGPoint(x: rect.minX, y: rect.midY)) else { return nil }
        return rect
    }

    /// A web view's caret sliver, mid-line: drawn at page zoom while the font size it reports isn't. Not a line box, which is wide.
    static func isWebCaret(marker: CGRect, before: String) -> Bool {
        marker.width < marker.height && !(before.last?.isNewline ?? true)
    }

    private static func caret(_ e: AXUIElement, before: String, skipped: Int, frame: CGRect) -> (rect: CGRect, web: Bool)? {
        let marker = AX.get(e, "AXSelectedTextMarkerRange").flatMap { AX.rect(AX.get(e, "AXBoundsForTextMarkerRange", $0)) }
        if let marker, marker.height > 0 {
            return caretRect(marker: marker, previous: nil, frame: frame).map { ($0, isWebCaret(marker: marker, before: before)) }
        }
        // The previous character is one composed sequence, and a newline has no useful right edge.
        guard before.last.map({ !$0.isNewline }) ?? false, let r = previousRange(before, skipped: skipped) else { return nil }
        return caretRect(marker: nil, previous: AX.bounds(e, location: r.location, length: r.length), frame: frame).map { ($0, false) }
    }

    /// The character before the caret, in the host's own ranges.
    static func previousRange(_ before: String, skipped: Int) -> CFRange? {
        guard let last = before.last else { return nil }
        return CFRange(location: before.utf16.count - skipped - last.utf16.count, length: last.utf16.count)
    }

    /// The caret's line start, in the host's own ranges: every newline they leave out comes before it.
    static func lineStart(_ before: String, skipped: Int) -> Int {
        (before as NSString).range(of: "\n", options: .backwards).upperBound - skipped
    }

    /// The ghost is laid out rightward from the caret, and on a right-to-left line neither that nor the caret's edge holds, so no ghost.
    static func isRightToLeft(_ before: String, _ ghost: String) -> Bool {
        let line = before[(before.lastIndex(where: \.isNewline).map(before.index(after:)) ?? before.startIndex)...]
        return (line + ghost).unicodeScalars.contains { scalar in
            [0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF].contains { $0.contains(scalar.value) }
        }
    }

    /// Font, colour and left text edge, from the character before the caret.
    static func traits(_ e: AXUIElement, before: String, skipped: Int) -> FieldTraits? {
        guard let attributes = previousCharacterAttributes(e, before: before, skipped: skipped),
              let font = attributes[NSAttributedString.Key("AXFont")] as? [String: Any],
              let size = font["AXFontSize"] as? CGFloat, size > 0 else { return nil }
        let color = attributes[NSAttributedString.Key("AXForegroundColor")].flatMap { value -> CGColor? in
            CFGetTypeID(value as CFTypeRef) == CGColor.typeID ? (value as! CGColor) : nil
        }
        let name = font["AXFontName"] as? String
        var traits = FieldTraits(fontSize: size, fontName: name, color: color, lineLeft: nil)
        if let line = markerLine(e) {
            traits.lineLeft = line.rect.minX
            let text = (AX.get(e, "AXStringForTextMarkerRange", line.range) as? String ?? "").replacingOccurrences(of: "\u{00A0}", with: " ")
            let attributed = AX.get(e, "AXAttributedStringForTextMarkerRange", line.range) as? NSAttributedString
            if line.rect.width > 0, attributed.map({ setInOneFont($0, font) }) ?? true { traits.typed = Typed(text: text, width: line.rect.width) }
            // A wrap only when this line is the end of the text before the caret and its paragraph began on a line above, so that
            // line is the same paragraph's, with no margin between. At a paragraph's start Chromium's text still ends in the one above.
            let paragraph = before.utf16.count - ((before as NSString).range(of: "\n", options: .backwards).upperBound)
            if !text.isEmpty, text.utf16.count < paragraph, before.hasSuffix(text), let above = lastCharacterAbove(e, line.range), above.height > 0 {
                traits.linePitch = line.rect.minY - above.minY
            }
        } else {
            traits.lineLeft = rangeLineLeft(e, before: before, skipped: skipped)
        }
        return traits
    }

    /// Whether the whole line is in the caret's font, so its width tells that font: inline code in T3's composer (mono, 0.92 em) widened
    /// a sans line until it read as monospaced, and the ghost after it came out in SF Mono, smaller (2026-11-18).
    static func setInOneFont(_ line: NSAttributedString, _ font: [String: Any]) -> Bool {
        var one = true
        line.enumerateAttribute(NSAttributedString.Key("AXFont"), in: NSRange(location: 0, length: line.length)) { value, _, stop in
            if !((value as? NSDictionary)?.isEqual(to: font) ?? false) { one = false; stop.pointee = true }
        }
        return one
    }

    private static func previousCharacterAttributes(_ e: AXUIElement, before: String, skipped: Int) -> [NSAttributedString.Key: Any]? {
        var text: NSAttributedString?
        if let start = AX.startMarker(AX.get(e, "AXSelectedTextMarkerRange")),
           let previous = AX.get(e, "AXPreviousTextMarkerForTextMarker", start),
           let pair = AX.get(e, "AXTextMarkerRangeForUnorderedTextMarkers", [previous, start] as CFArray) {
            text = AX.get(e, "AXAttributedStringForTextMarkerRange", pair) as? NSAttributedString
        }
        if text == nil, var r = previousRange(before, skipped: skipped) {
            text = AX.get(e, "AXAttributedStringForRange", AXValueCreate(.cfRange, &r)!) as? NSAttributedString
        }
        guard let text, text.length > 0 else { return nil }
        return text.attributes(at: 0, effectiveRange: nil)
    }

    /// The caret's line up to the caret (markers: Chromium, WebKit).
    private static func markerLine(_ e: AXUIElement) -> (range: CFTypeRef, rect: CGRect)? {
        guard let start = AX.startMarker(AX.get(e, "AXSelectedTextMarkerRange")),
              let line = AX.get(e, "AXLeftLineTextMarkerRangeForTextMarker", start), let r = AX.rect(AX.get(e, "AXBoundsForTextMarkerRange", line)), r.height > 0
        else { return nil }
        return (line, r)
    }

    private static func lastCharacterAbove(_ e: AXUIElement, _ line: CFTypeRef) -> CGRect? {
        guard let lineStart = AX.startMarker(line), let end = AX.get(e, "AXPreviousTextMarkerForTextMarker", lineStart),
              let from = AX.get(e, "AXPreviousTextMarkerForTextMarker", end),
              let pair = AX.get(e, "AXTextMarkerRangeForUnorderedTextMarkers", [from, end] as CFArray) else { return nil }
        return AX.rect(AX.get(e, "AXBoundsForTextMarkerRange", pair))
    }

    /// The field's text edge from its paragraph's first character (ranges). Nil: not wrapping.
    private static func rangeLineLeft(_ e: AXUIElement, before: String, skipped: Int) -> CGFloat? {
        let start = lineStart(before, skipped: skipped)
        guard start < before.utf16.count - skipped, let r = AX.bounds(e, location: start, length: 1), r.height > 0 else { return nil }
        return r.minX
    }

    /// The text before the field in reading order, its tail up to the prompt's budget. This never includes the field's own
    /// text, and in a chat what comes right before the composer is the conversation, so no ancestor has to be chosen.
    static func context(of e: AXUIElement) -> String {
        // U+FFFC stands in for images and buttons, and is noise to a model; a web page's no-break spaces are spaces, as in the field.
        String((markerContext(e) ?? walkContext(e)).replacingOccurrences(of: "\u{FFFC}", with: "").replacingOccurrences(of: "\u{00A0}", with: " ")
            .suffix(Prompt.windowChars))
    }

    /// Chromium and WebKit: 1 ms for 10k characters in T3.
    private static func markerContext(_ e: AXUIElement) -> String? {
        guard let start = AX.get(e, "AXStartTextMarker"),
              let fieldStart = AX.startMarker(AX.get(e, "AXTextMarkerRangeForUIElement", e)),
              let range = AX.get(e, "AXTextMarkerRangeForUnorderedTextMarkers", [start, fieldStart] as CFArray) else { return nil }
        return AX.get(e, "AXStringForTextMarkerRange", range) as? String
    }

    /// Native apps: the same text from the window's tree. 1000 nodes reached all 11k characters in T3's tree.
    private static func walkContext(_ field: AXUIElement) -> String {
        guard let window = AX.element(AX.get(field, "AXWindow")) else { return "" }
        var out: [String] = [], budget = 1000
        let deadline = Date().addingTimeInterval(0.15)
        // True once the field is reached or the budget is gone, which ends the walk: only what comes before the field counts.
        func walk(_ e: AXUIElement) -> Bool {
            if CFEqual(e, field) { return true }
            budget -= 1
            if budget <= 0 || Date() > deadline { return true }
            guard let role = AX.get(e, "AXRole") as? String else { return false }
            if role == "AXStaticText" || role == "AXTextArea", AX.get(e, "AXSubrole") as? String != "AXSecureTextField",
               let text = AX.get(e, "AXValue") as? String, !text.isEmpty {
                out.append(text)
            }
            for child in AX.get(e, "AXChildren") as? [AXUIElement] ?? [] where walk(child) { return true }
            return false
        }
        _ = walk(window)
        return out.joined(separator: "\n")
    }
}

extension NSRange {
    fileprivate var upperBound: Int { location == NSNotFound ? 0 : location + length }
}
