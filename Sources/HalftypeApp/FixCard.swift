import AppKit
import HalftypeCore
import SwiftUI

/// The fixed line, offered under the caret's line while Tab would swap it in: what was typed stays until then. A ghost panel too, so Try It's
/// observer knows its moves aren't the field's. Main thread.
final class FixPanel: GhostPanel {
    private let host = NSHostingView(rootView: FixCard(fix: nil, width: 0))

    override init() {
        super.init()
        hasShadow = true
        contentView = host
    }

    /// Under the caret's line and no wider than the field, or above when there's no room. False if the user can't see it. AX coordinates.
    func place(_ fix: Fix, caret: CGRect, field: CGRect) -> Bool {
        guard let primary = NSScreen.screens.first?.frame.height else { return false }
        let line = GhostLayout.appKitRect(caret, primaryHeight: primary)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(line.origin) })?.visibleFrame else { clear(); return false }
        host.rootView = FixCard(fix: fix, width: min(max(field.width, 240), 560))
        let size = host.fittingSize
        var origin = CGPoint(x: field.minX, y: line.minY - 8 - size.height)
        if origin.y < screen.minY { origin.y = line.maxY + 8 }
        origin.x = min(max(origin.x, screen.minX + 8), screen.maxX - size.width - 8)
        setFrame(CGRect(origin: origin, size: size), display: true, animate: false)
        if !isVisible { orderFrontRegardless() }
        guard isOnActiveSpace else { clear(); return false }
        return true
    }

    /// Hidden, and the typed text it showed let go.
    func clear() {
        orderOut(nil)
        host.rootView = FixCard(fix: nil, width: 0)
    }
}

struct FixCard: View {
    let fix: Fix?
    let width: CGFloat

    var body: some View {
        if let fix {
            HStack(alignment: .lastTextBaseline, spacing: 10) {
                Text(Self.line(fix)).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                Text("Tab").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary).padding(.horizontal, 5).padding(.vertical, 1)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(.tertiary)).fixedSize()
            }
            .padding(.horizontal, 11).padding(.vertical, 8)
            .frame(maxWidth: width, alignment: .leading).fixedSize(horizontal: true, vertical: true)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
        }
    }

    /// Grey, with the words that change standing out, so a wrong one is seen before Tab.
    static func line(_ fix: Fix) -> AttributedString {
        var out = AttributedString(fix.cut ? "… " : "")
        out.foregroundColor = .secondary
        for (i, word) in fix.words.enumerated() {
            var part = AttributedString((i == 0 ? "" : " ") + word)
            part.foregroundColor = fix.changed.contains(i) ? .primary : .secondary
            if fix.changed.contains(i) { part.font = .system(size: 13, weight: .medium) }
            out += part
        }
        return out
    }
}
