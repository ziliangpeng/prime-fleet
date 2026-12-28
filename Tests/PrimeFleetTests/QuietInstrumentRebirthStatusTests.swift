import AppKit
import FleetCore
@testable import PrimeFleet
import SwiftUI
import Testing

@MainActor
@Suite struct QuietInstrumentRebirthStatusTests {
    @Test func rebirthLayoutAndWarningFollowContext() {
        #expect(QuietContextStatusReadout.tint(nil) == QuietInstrumentPalette.ink3)
        for (tokens, warning) in [(79_000, false), (79_500, true), (80_000, true), (90_000, true), (73_000, false)] {
            let stats = ContextStats(contextTokens: tokens, contextWindow: 100_000)
            let expected = warning ? QuietInstrumentPalette.amber : QuietInstrumentPalette.ink3
            #expect(QuietContextStatusReadout.tint(stats) == expected)
        }
    }

    @Test func actualComposerWidthMovesTheIntactGroupBelowLongMetadata() throws {
        // This deliberately long fixture has a ~1,430 pt natural width in the
        // system font. Use a comfortably wider proposal to exercise the first row.
        let wideWidth: CGFloat = 1_800
        let wide = try measureStatus(at: wideWidth, item: .available(name: "bot-alpha"))
        let narrow = try measureStatus(at: 300, item: .available(name: "bot-alpha"))
        #expect(abs(wide.metadata.midY - wide.group.midY) < 1)
        #expect(wide.group.minX >= wide.metadata.maxX)
        #expect(wide.group.maxX <= wideWidth)
        #expect(wide.metadata.width > 300)
        #expect(narrow.group.minY >= narrow.metadata.maxY)
        #expect(abs(wide.group.width - narrow.group.width) < 1)
        #expect(abs(wide.group.height - narrow.group.height) < 1)
        #expect(narrow.group.minX >= 0 && narrow.group.maxX <= 300)
    }

    @Test func missingStatsAndUnknownDeliveryFitBelowLongMetadata() throws {
        let missing = try measureStatus(at: 300, item: .available(name: "bot-alpha"), includeStats: false)
        let unknown = try measureStatus(at: 300, item: .deliveryUnknown(dismissal: nil))
        for layout in [missing, unknown] {
            #expect(layout.group.minY >= layout.metadata.maxY)
            #expect(layout.group.minX >= 0 && layout.group.maxX <= 300)
        }
        let withStats = try measureStatus(at: 300, item: .available(name: "bot-alpha"))
        #expect(missing.group.width < withStats.group.width)
    }

    private struct StatusFrames {
        let metadata: CGRect
        let group: CGRect
    }

    private func measureStatus(at width: CGFloat, item: RebirthStatusItem, includeStats: Bool = true) throws -> StatusFrames {
        let stats = includeStats ? ContextStats(contextTokens: 987_000, contextWindow: 1_000_000) : nil
        let view = NSHostingView(rootView: QuietRebirthStatusLayout {
            HStack(spacing: 4) {
                Button("/btw") {}
                Menu("demo-very-long-model-name-with-reasoning") { Button("demo-model") {} }
                Menu("thinking very high") { Button("high") {} }
                Menu("Balanced") { Button("Interactive") {} }
                Text("running tools")
                Button("⑂ 123 idle") {}
                Button("⏱ demo-long-heartbeat (*/5 * * * *)") {}
                Text("2 queued")
                Text("3 steering")
                Text("1 follow-up")
            }
            .lineLimit(1)
            .background { MeasureStatusFrame(id: "metadata") }
            QuietRebirthStatusGroup(item: item, stats: stats, usageTip: "Session total: 55k in", onRebirth: {}, onDismiss: { _ in })
                .background { MeasureStatusFrame(id: "group") }
        }
        .font(.system(size: 11.5))
        .frame(width: width, height: 150))
        view.frame.size = CGSize(width: width, height: 150)
        view.layoutSubtreeIfNeeded()
        let metadata = try #require(findStatusFrame("metadata", in: view))
        let group = try #require(findStatusFrame("group", in: view))
        func frameFromTop(_ child: NSView) -> CGRect {
            var frame = view.convert(child.bounds, from: child)
            if !view.isFlipped { frame.origin.y = view.bounds.height - frame.maxY }
            return frame
        }
        return StatusFrames(metadata: frameFromTop(metadata), group: frameFromTop(group))
    }

    private func findStatusFrame(_ id: String, in view: NSView) -> NSView? {
        if view.identifier?.rawValue == id { return view }
        for child in view.subviews {
            if let match = findStatusFrame(id, in: child) { return match }
        }
        return nil
    }
}

private struct MeasureStatusFrame: NSViewRepresentable {
    let id: String

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.identifier = NSUserInterfaceItemIdentifier(id)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
