import AppKit
import FleetCore
@testable import PrimeFleet
import Testing

private func fixture(model: String?, level: ThinkingLevel?) -> SubagentNode {
    SubagentNode(
        id: "fake-row", name: "fake-long-worker-name-for-narrow-rows", depth: 2,
        outcome: .done, workerLoaded: false, modelName: model, thinkingLevel: level,
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        lastActivityAt: Date(timeIntervalSince1970: 1_700_086_399)
    )
}

@Test func narrowTreeRowShowsOnlyChipsThatFitAndAnnouncesEachLevelOnce() {
    let model = "demo-long-model-name"
    let both = QuietTreeNodeRowLayout(node: fixture(model: model, level: .high), depth: 0, panelWidth: 200)
    #expect(both.visibleChips.map(\.accessibilityLabel) == ["Model demo-long-model-name"])
    #expect(both.nameAccessibilityLabel == "fake-long-worker-name-for-narrow-rows, Thinking level high")
    #expect(both.nameHelp.contains("Thinking level: high"))
    #expect(!both.nameHelp.contains(model))

    let modelOnly = QuietTreeNodeRowLayout(node: fixture(model: model, level: nil), depth: 0, panelWidth: 200)
    #expect(modelOnly.visibleChips.map(\.value) == [model])
    #expect(modelOnly.nameAccessibilityLabel == "fake-long-worker-name-for-narrow-rows")

    let levelOnly = QuietTreeNodeRowLayout(node: fixture(model: nil, level: .high), depth: 0, panelWidth: 200)
    #expect(levelOnly.visibleChips.map(\.accessibilityLabel) == ["Thinking level high"])
    #expect(levelOnly.visibleChips.map(\.help) == ["Thinking level: high"])
    #expect(levelOnly.nameAccessibilityLabel == "fake-long-worker-name-for-narrow-rows")
    #expect(!levelOnly.nameHelp.contains("Thinking level"))

    let neither = QuietTreeNodeRowLayout(node: fixture(model: nil, level: nil), depth: 0, panelWidth: 200)
    #expect(neither.visibleChips.isEmpty)
    #expect(neither.nameAccessibilityLabel == "fake-long-worker-name-for-narrow-rows")
}

@Test func deepestNarrowTreeRowReservesNameAndUnbrokenDuration() throws {
    let node = fixture(model: "demo-long-model-name", level: .high)
    let layout = QuietTreeNodeRowLayout(node: node, depth: 4, panelWidth: 200)
    #expect(layout.visibleChips.isEmpty)
    #expect(layout.nameAccessibilityLabel == "fake-long-worker-name-for-narrow-rows, Model demo-long-model-name, Thinking level high")

    let font = NSFont.monospacedDigitSystemFont(ofSize: QuietTreeNodeRowLayout.durationFontSize, weight: .regular)
    let text = try #require(node.durationDisplay(at: .distantFuture)?.text)
    let durationWidth = (text as NSString).size(withAttributes: [.font: font]).width
    let rowChrome = 2 * (QuietTreeNodeRowLayout.scrollInset + QuietTreeNodeRowLayout.rowInset)
        + layout.indentWidth + QuietTreeNodeRowLayout.statusWidth
        + 3 * QuietTreeNodeRowLayout.spacing + QuietTreeNodeRowLayout.spacerMinimum
    #expect(text == "23h 59m 59s")
    #expect(durationWidth <= QuietTreeNodeRowLayout.durationReserve)
    #expect(200 - rowChrome - durationWidth >= QuietTreeNodeRowLayout.nameReserve)
}

@Test func wideTreeRowShowsModelThenThinkingWithoutRepeatingEitherInName() {
    let layout = QuietTreeNodeRowLayout(
        node: fixture(model: "demo-long-model-name", level: .off), depth: 4, panelWidth: 300
    )
    #expect(layout.visibleChips.map(\.accessibilityLabel) == ["Model demo-long-model-name", "Thinking level off"])
    #expect(layout.nameAccessibilityLabel == "fake-long-worker-name-for-narrow-rows")
}
