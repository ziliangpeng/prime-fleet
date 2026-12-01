import Foundation
import Testing
@testable import FleetCore

// Issue #71: the bottom-anchored render window for very long transcripts.

@Test func windowShowsWholeTranscriptWhenItFits() {
    let items = Array(0..<100)
    let windowed = TranscriptWindow.windowedItems(items, windowSize: 300)
    #expect(Array(windowed) == items)
    #expect(TranscriptWindow.hiddenCount(itemCount: 100, windowSize: 300) == 0)
}

@Test func windowKeepsTheTailAndStableIds() {
    let items = Array(0..<3_200)
    let windowed = TranscriptWindow.windowedItems(items, windowSize: 300)
    #expect(windowed.count == 300)
    #expect(Array(windowed) == Array(2_900..<3_200))
    #expect(TranscriptWindow.hiddenCount(itemCount: 3_200, windowSize: 300) == 2_900)

    // Growing the window prepends rows: the tail slice is unchanged, so ids
    // already on screen never move.
    let grown = TranscriptWindow.windowedItems(items, windowSize: TranscriptWindow.grown(from: 300))
    #expect(grown.count == 600)
    #expect(Array(grown.suffix(300)) == Array(windowed))
    #expect(TranscriptWindow.hiddenCount(itemCount: 3_200, windowSize: 600) == 2_600)
}

@Test func repeatedGrowthReachesTheTop() {
    var size = TranscriptWindow.initialSize
    var steps = 0
    while TranscriptWindow.hiddenCount(itemCount: 3_200, windowSize: size) > 0 {
        size = TranscriptWindow.grown(from: size)
        steps += 1
        #expect(steps < 20)
    }
    #expect(size >= 3_200)
    // The growth doubles, so the whole 3,200-item transcript is reached in a
    // handful of clicks, not 3,200/300.
    #expect(steps <= 5)
}
