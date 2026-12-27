import AppKit
import FleetCore
import SwiftUI
import Testing
@testable import PrimeFleet

@Suite(.serialized) @MainActor struct BotLinkRevealViewTests {
    private let roster = BotLinkRoster(names: ["bot-alpha", "bot-beta"])
    private let filler = String(repeating: "filler words here ", count: 600)
    private let paras = String(repeating: "Filler paragraph.\n\n", count: 60)
    private let size = CGSize(width: 700, height: 400)

    @Test func oversizedParagraph() async throws {
        let slot = "@bot-alpha " + filler + "@bot-beta"
        try await reveal(slot, slots: [slot, slot])
    }

    @Test func oversizedListItem() async throws {
        let slot = "@bot-alpha " + filler + "@bot-beta"
        try await reveal("- " + slot, slots: [slot, slot])
    }

    @Test func oversizedTableCell() async throws {
        let slot = "@bot-alpha " + filler + "@bot-beta"
        let table = "| Link cell | Notes |\n| ---: | --- |\n| \(slot) | Second column |"
        try await reveal(table, slots: [slot, slot])
    }

    @Test func repeatedLinkInOversizedQuote() async throws {
        let slot = "@bot-alpha " + filler + "@bot-alpha"
        try await reveal("> " + slot, slots: [slot, slot], names: ["bot-alpha", "bot-alpha"])
    }

    @Test func wideCellInHorizontallyScrollingTable() async throws {
        let slot = "@bot-alpha " + filler + "@bot-beta"
        let columns = Array(repeating: "Other column", count: 12)
        let header = (columns + ["Link cell"]).joined(separator: " | ")
        let alignment = (columns.map { _ in "---" } + ["---:"]).joined(separator: " | ")
        let row = (columns + [slot]).joined(separator: " | ")
        try await reveal("| \(header) |\n| \(alignment) |\n| \(row) |", slots: [slot, slot], horizontalTable: true)
    }

    @Test func manyShortParagraphs() async throws {
        let first = "@bot-alpha start."
        let last = "End of transcript: @bot-beta"
        try await reveal(first + "\n\n" + paras + last, slots: [first, last])
    }

    @MainActor private final class Measurement {
        var rects: [CGRect] = []
    }

    private func reveal(
        _ text: String, slots: [String], names: [String] = ["bot-alpha", "bot-beta"], horizontalTable: Bool = false
    ) async throws {
        _ = NSApplication.shared
        let items: [ConversationItem] = [.assistant(AssistantMessageItem(id: "m1", text: text, isFinal: true))]
        let focus = WindowFocusState()
        let measurement = Measurement()
        let root = QuietInstrumentTranscriptView(entryName: "fake", sessionId: "s", items: items,
            pendingMessages: [], isWorking: false, isWaking: false,
            voiceClipPlayer: VoiceClipPlayer(), focusState: focus)
            .environment(\.botLinkRoster, roster)
            .frame(width: size.width, height: size.height)
            .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                GeometryReader { proxy in
                    let rects = self.linkRects(in: layouts, proxy: proxy, slots: slots, names: names)
                    Color.clear.onChange(of: rects, initial: true) { _, rects in measurement.rects = rects }
                }
                .allowsHitTesting(false)
            }
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        try await waitUntil {
            guard let scroll = self.scrollView(in: host) else { return false }
            return focus.botLinks.count == 2 && measurement.rects.count == 2 &&
                scroll.documentVisibleRect.maxY >= (scroll.documentView?.bounds.maxY ?? .infinity) - 10
        }
        let scroll = try #require(scrollView(in: host))
        let links = focus.botLinks
        try #require(links.map(\.name) == names)
        try #require(measurement.rects.count == 2)
        let tableScroll = horizontalTable ? scrollView(in: try #require(scroll.documentView)) : nil
        if horizontalTable { try #require(tableScroll != nil) }
        func clipRect(_ scroll: NSScrollView) -> CGRect {
            let clip = scroll.contentView
            let rect = clip.convert(clip.bounds, to: host)
            return host.isFlipped ? rect : CGRect(x: rect.minX, y: host.bounds.height - rect.maxY,
                                                   width: rect.width, height: rect.height)
        }
        func viewport() -> CGRect {
            let rect = clipRect(scroll)
            return tableScroll.map { rect.intersection(clipRect($0)) } ?? rect
        }
        for (i, link) in links.enumerated() {
            try #require(measurement.rects.indices.contains(i))
            #expect(!viewport().intersects(measurement.rects[i]), "Fixture must start with @\(link.name) off screen")
            focus.focusBotLink(link)
            try await waitUntil {
                measurement.rects.indices.contains(i) && viewport().intersects(measurement.rects[i])
            }
            let rect = try #require(measurement.rects.indices.contains(i) ? measurement.rects[i] : nil)
            #expect(viewport().intersects(rect),
                    "@\(link.name) rect \(rect) not visible at offset \(scroll.documentVisibleRect.minY), viewport \(viewport())")
        }
    }

    /// Read the rendered link independently of the production scroll anchor. These
    /// ASCII fixtures have a unique Text length for each link-containing slot;
    /// the layout's character indices locate the glyphs within that Text.
    private func linkRects(in layouts: [Text.LayoutKey.AnchoredLayout], proxy: GeometryProxy,
                           slots: [String], names: [String]) -> [CGRect] {
        zip(slots, names).enumerated().compactMap { i, pair in
            let (slot, name) = pair
            let target = "@\(name)"
            let options: String.CompareOptions = i == 0 ? [] : .backwards
            guard let range = slot.range(of: target, options: options) else { return nil }
            let start = slot.distance(from: slot.startIndex, to: range.lowerBound)
            let end = start + target.count
            for entry in layouts {
                let runs = entry.layout.flatMap { Array($0) }
                let indices = runs.flatMap(\.characterIndices)
                guard let first = indices.min(), let last = indices.max(),
                      first.distance(to: last) + 1 == slot.count else { continue }
                let rect = runs.reduce(CGRect.null) { rect, run in
                    run.indices.reduce(rect) { rect, index in
                        let slice = run[index]
                        return slice.characterIndices.contains {
                            (start..<end).contains(first.distance(to: $0))
                        } ? rect.union(slice.typographicBounds.rect) : rect
                    }
                }
                guard !rect.isEmpty else { continue }
                let origin = proxy[entry.origin]
                return rect.offsetBy(dx: origin.x, dy: origin.y)
            }
            return nil
        }
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
