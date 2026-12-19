import AppKit
import HalftypeCore
import SwiftUI
import Testing
@testable import HalftypeApp

/// Apart from WindowShots, as SwiftUI's `App` hides ours.
@Suite @MainActor struct FixCardShots {
    private let fixes = [
        ("so teh wrold is round ", "so the world is round"),
        ("we shuold proably leave erly tomorow becuase the trafic is goign to be awful and i dont want to miss teh start ",
         "we should probably leave early tomorrow because the traffic is going to be awful and I don't want to miss the start"),
    ].compactMap { Fix.make(before: $0, typed: $0, reading: $1) }

    /// The panel's own way of measuring: a bare hosting view gave two lines the height of one.
    @Test func aLongLineGetsATallerCardNoWiderThanTheField() throws {
        try #require(fixes.count == 2)
        let sizes = fixes.map { NSHostingController(rootView: FixCard(fix: $0)).sizeThatFits(in: CGSize(width: 560, height: CGFloat.infinity)) }
        #expect(sizes[0].width < 300 && sizes[1].width <= 560)
        #expect(sizes[1].height > sizes[0].height + 10)
    }

    /// Over plain grounds, as ImageRenderer draws no material. Drawn off screen: `HALFTYPE_SHOTS=<dir> swift test --filter fixCard`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["HALFTYPE_SHOTS"] != nil)) func fixCard() throws {
        let dir = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["HALFTYPE_SHOTS"]))
        for (name, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            let view = VStack(alignment: .leading, spacing: 24) { ForEach(0..<fixes.count, id: \.self) { FixCard(fix: fixes[$0]) } }
                .padding(32).background(scheme == .dark ? Color(white: 0.12) : Color(white: 0.97)).environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            renderer.proposedSize = ProposedViewSize(width: 560 + 64, height: nil)
            let image = try #require(renderer.cgImage)
            try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])).write(to: dir.appendingPathComponent("fix-card-\(name).png"))
        }
    }
}
