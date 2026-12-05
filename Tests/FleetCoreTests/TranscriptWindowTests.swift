import Foundation
import Testing
@testable import FleetCore

// Issues #71/#113: the bottom-anchored render window for very long
// transcripts. Issue #113 tightened the window to 80 items and made growth
// additive (+80 per click) because the transcript stack is now an eager
// `VStack`.

@Test func windowShowsWholeTranscriptWhenItFits() {
    let items = Array(0..<60)
    let windowed = TranscriptWindow.windowedItems(items, windowSize: TranscriptWindow.initialSize)
    #expect(Array(windowed) == items)
    #expect(TranscriptWindow.hiddenCount(itemCount: 60, windowSize: TranscriptWindow.initialSize) == 0)
}

@Test func windowKeepsTheTailAndStableIds() {
    let items = Array(0..<3_200)
    let windowed = TranscriptWindow.windowedItems(items, windowSize: TranscriptWindow.initialSize)
    #expect(windowed.count == TranscriptWindow.initialSize)
    #expect(Array(windowed) == Array(3_120..<3_200))
    #expect(TranscriptWindow.hiddenCount(itemCount: 3_200, windowSize: TranscriptWindow.initialSize) == 3_120)

    // Growing the window prepends rows: the tail slice is unchanged, so ids
    // already on screen never move.
    let grown = TranscriptWindow.windowedItems(items, windowSize: TranscriptWindow.grown(from: TranscriptWindow.initialSize))
    #expect(grown.count == 2 * TranscriptWindow.initialSize)
    #expect(Array(grown.suffix(TranscriptWindow.initialSize)) == Array(windowed))
    #expect(TranscriptWindow.hiddenCount(itemCount: 3_200, windowSize: 160) == 3_040)
}

@Test func growthIsAdditivePerClick() {
    // Issue #113: every "Show earlier messages" click adds one fixed batch
    // of `initialSize` items, so each step lays out the same cheap number of
    // new rows (no exponential doubling).
    #expect(TranscriptWindow.initialSize == 80)
    #expect(TranscriptWindow.grown(from: TranscriptWindow.initialSize) == 160)
    #expect(TranscriptWindow.grown(from: 160) == 240)
    #expect(TranscriptWindow.grown(from: 0) == TranscriptWindow.initialSize)
}

@Test func repeatedGrowthReachesTheTop() {
    var size = TranscriptWindow.initialSize
    var steps = 0
    while TranscriptWindow.hiddenCount(itemCount: 3_200, windowSize: size) > 0 {
        size = TranscriptWindow.grown(from: size)
        steps += 1
        #expect(steps < 100)
    }
    #expect(size >= 3_200)
    // Additive growth (issue #113): the 3,200-item transcript is reached in
    // (3_200 - 80) / 80 = 39 fixed cheap steps.
    #expect(steps == 39)
}

// Issue #73: the mutable window state — reset on session switch, pinned
// start while the user reads history.

@Test func resetRestoresTheInitialBottomAnchoredWindow() {
    var window = TranscriptWindowState(windowSize: TranscriptWindow.initialSize)
    // Grow the window in one long session, then pin it by scrolling up.
    window.revealEarlier(itemCount: 3_200)
    #expect(window.windowSize == 160)
    window.pin(itemCount: 3_200)
    #expect(window.pinnedStartIndex == 3_040)

    // Switching sessions starts over: the next long session must not mount
    // every item because the previous one grew the window.
    window.reset()
    #expect(window == TranscriptWindowState())
    #expect(window.windowSize == TranscriptWindow.initialSize)
    #expect(window.pinnedStartIndex == nil)
    let items = Array(0..<3_200)
    #expect(Array(window.windowedItems(items)) == Array(3_120..<3_200))
    #expect(window.hiddenCount(itemCount: 3_200) == 3_120)
}

@Test func pinnedStartStaysFixedWhileItemsArrive() {
    // The user scrolled away from the bottom in a 1,000-item session.
    var window = TranscriptWindowState(windowSize: TranscriptWindow.initialSize)
    window.pin(itemCount: 1_000)
    #expect(window.pinnedStartIndex == 920)
    let before = Array(window.windowedItems(Array(0..<1_000)))
    #expect(before == Array(920..<1_000))

    // One hundred new committed items arrive. The window start stays fixed,
    // so the row being read (say item 950) stays mounted; the new items
    // extend the transcript below the window instead of sliding it forward.
    let grown = Array(0..<1_100)
    let after = Array(window.windowedItems(grown))
    #expect(after == Array(920..<1_000))
    #expect(after.contains(950))
    #expect(window.hiddenCount(itemCount: 1_100) == 920)

    // Pinning again while already pinned is a no-op (later scrolling while
    // not following must not move the pin).
    window.pin(itemCount: 1_100)
    #expect(window.pinnedStartIndex == 920)
}

@Test func pinOnShortTranscriptCoversEverything() {
    var window = TranscriptWindowState(windowSize: TranscriptWindow.initialSize)
    window.pin(itemCount: 60)
    #expect(window.pinnedStartIndex == 0)
    // The pin clamped to 0; the window still shows its fixed 80 items.
    let after = Array(window.windowedItems(Array(0..<420)))
    #expect(after == Array(0..<80))
    #expect(window.hiddenCount(itemCount: 420) == 0)
}

@Test func revealEarlierPrependsWhilePinnedAndKeepsTheEndFixed() {
    var window = TranscriptWindowState(windowSize: TranscriptWindow.initialSize)
    window.pin(itemCount: 3_200)
    #expect(window.pinnedStartIndex == 3_120)

    // "Show earlier messages" reveals one fixed batch (`initialSize`) of
    // older items above the pinned start (issue #113: same additive step as
    // the unpinned case); the window's end — and so the reading position —
    // does not move.
    window.revealEarlier(itemCount: 3_200)
    #expect(window.pinnedStartIndex == 3_040)
    #expect(window.windowSize == 160)
    #expect(Array(window.windowedItems(Array(0..<3_200))) == Array(3_040..<3_200))
    #expect(window.hiddenCount(itemCount: 3_200) == 3_040)

    // Repeated reveals reach the top one batch at a time.
    while window.pinnedStartIndex ?? 0 > 0 {
        window.revealEarlier(itemCount: 3_200)
    }
    #expect(window.pinnedStartIndex == 0)
    #expect(window.hiddenCount(itemCount: 3_200) == 0)
    #expect(Array(window.windowedItems(Array(0..<3_200))).count == 3_200)
}

@Test func unpinReanchorsToTheBottom() {
    var window = TranscriptWindowState(windowSize: TranscriptWindow.initialSize)
    window.pin(itemCount: 1_000)
    window.revealEarlier(itemCount: 1_000)
    #expect(window.pinnedStartIndex != nil)

    // Following resumes (bottom reached, message sent, "New messages"): the
    // window re-anchors to the tail. The grown size stays: the tail window
    // covers the last `windowSize` items as before.
    window.unpin()
    #expect(window.pinnedStartIndex == nil)
    #expect(window.windowSize == 160)
    #expect(Array(window.windowedItems(Array(0..<1_100))) == Array(940..<1_100))
    #expect(window.hiddenCount(itemCount: 1_100) == 940)
}

@Test func revealEarlierUnpinnedGrowsTheWindowAsBefore() {
    var window = TranscriptWindowState(windowSize: TranscriptWindow.initialSize)
    window.revealEarlier(itemCount: 3_200)
    #expect(window.pinnedStartIndex == nil)
    #expect(window.windowSize == TranscriptWindow.grown(from: TranscriptWindow.initialSize))
    #expect(Array(window.windowedItems(Array(0..<3_200))) == Array(3_040..<3_200))
}
