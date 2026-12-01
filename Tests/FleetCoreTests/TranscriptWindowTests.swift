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

// Issue #73: the mutable window state — reset on session switch, pinned
// start while the user reads history.

@Test func resetRestoresTheInitialBottomAnchoredWindow() {
    var window = TranscriptWindowState(windowSize: 300)
    // Grow the window in one long session, then pin it by scrolling up.
    window.revealEarlier(itemCount: 3_200)
    #expect(window.windowSize == 600)
    window.pin(itemCount: 3_200)
    #expect(window.pinnedStartIndex == 2_600)

    // Switching sessions starts over: the next long session must not mount
    // every item because the previous one grew the window.
    window.reset()
    #expect(window == TranscriptWindowState())
    #expect(window.windowSize == TranscriptWindow.initialSize)
    #expect(window.pinnedStartIndex == nil)
    let items = Array(0..<3_200)
    #expect(Array(window.windowedItems(items)) == Array(2_900..<3_200))
    #expect(window.hiddenCount(itemCount: 3_200) == 2_900)
}

@Test func pinnedStartStaysFixedWhileItemsArrive() {
    // The user scrolled away from the bottom in a 1,000-item session.
    var window = TranscriptWindowState(windowSize: 300)
    window.pin(itemCount: 1_000)
    #expect(window.pinnedStartIndex == 700)
    let before = Array(window.windowedItems(Array(0..<1_000)))
    #expect(before == Array(700..<1_000))

    // One hundred new committed items arrive. The window start stays fixed,
    // so the row being read (say item 750) stays mounted; the new items
    // extend the transcript below the window instead of sliding it forward.
    let grown = Array(0..<1_100)
    let after = Array(window.windowedItems(grown))
    #expect(after == Array(700..<1_000))
    #expect(after.contains(750))
    #expect(window.hiddenCount(itemCount: 1_100) == 700)

    // Pinning again while already pinned is a no-op (later scrolling while
    // not following must not move the pin).
    window.pin(itemCount: 1_100)
    #expect(window.pinnedStartIndex == 700)
}

@Test func pinOnShortTranscriptCoversEverything() {
    var window = TranscriptWindowState(windowSize: 300)
    window.pin(itemCount: 120)
    #expect(window.pinnedStartIndex == 0)
    let after = Array(window.windowedItems(Array(0..<420)))
    #expect(after == Array(0..<300))
    #expect(window.hiddenCount(itemCount: 420) == 0)
}

@Test func revealEarlierPrependsWhilePinnedAndKeepsTheEndFixed() {
    var window = TranscriptWindowState(windowSize: 300)
    window.pin(itemCount: 3_200)
    #expect(window.pinnedStartIndex == 2_900)

    // "Show earlier messages" reveals a window's worth of older items above
    // the pinned start; the window's end (and so the reading position) does
    // not move.
    window.revealEarlier(itemCount: 3_200)
    #expect(window.pinnedStartIndex == 2_600)
    #expect(window.windowSize == 600)
    #expect(Array(window.windowedItems(Array(0..<3_200))) == Array(2_600..<3_200))
    #expect(window.hiddenCount(itemCount: 3_200) == 2_600)

    // Repeated reveals reach the top.
    window.revealEarlier(itemCount: 3_200)
    window.revealEarlier(itemCount: 3_200)
    window.revealEarlier(itemCount: 3_200)
    window.revealEarlier(itemCount: 3_200)
    #expect(window.pinnedStartIndex == 0)
    #expect(window.hiddenCount(itemCount: 3_200) == 0)
    #expect(Array(window.windowedItems(Array(0..<3_200))).count == 3_200)
}

@Test func unpinReanchorsToTheBottom() {
    var window = TranscriptWindowState(windowSize: 300)
    window.pin(itemCount: 1_000)
    window.revealEarlier(itemCount: 1_000)
    #expect(window.pinnedStartIndex != nil)

    // Following resumes (bottom reached, message sent, "New messages"): the
    // window re-anchors to the tail. The grown size stays: the tail window
    // covers the last `windowSize` items as before.
    window.unpin()
    #expect(window.pinnedStartIndex == nil)
    #expect(window.windowSize == 600)
    #expect(Array(window.windowedItems(Array(0..<1_100))) == Array(500..<1_100))
    #expect(window.hiddenCount(itemCount: 1_100) == 500)
}

@Test func revealEarlierUnpinnedGrowsTheWindowAsBefore() {
    var window = TranscriptWindowState(windowSize: 300)
    window.revealEarlier(itemCount: 3_200)
    #expect(window.pinnedStartIndex == nil)
    #expect(window.windowSize == TranscriptWindow.grown(from: 300))
    #expect(Array(window.windowedItems(Array(0..<3_200))) == Array(2_600..<3_200))
}
