/// Bottom-anchored render window for very long transcripts (issues #71, #113).
///
/// Mounting a multi-thousand-item session in one lazy stack kept SwiftUI's
/// lazy layout machinery working over the whole transcript on every change
/// (the freeze in issue #71: `LazyStack.place(subviews:)` pegged at 100% of
/// the main thread). The transcript renders only its tail in an eager
/// `VStack` (issue #113: on macOS 26 a `LazyVStack` over dynamic-height rows
/// with frequent streaming updates can enter a non-converging
/// `signalPrefetch()`/layout feedback loop and accumulate gigabytes of
/// AttributeGraph cache). The hidden head stays in the model (ids stable),
/// and a "Show earlier messages" control grows the window on demand.
public enum TranscriptWindow {
    /// Items mounted in the eager `VStack` initially: several screens of
    /// history, small enough that layout of every mounted row stays cheap
    /// even without lazy mounting (issue #113).
    public static let initialSize = 80

    /// The next window size after one "Show earlier messages" click: the
    /// current size plus a fixed `initialSize` step. Additive growth keeps
    /// every click cheap (one `+80` batch of rows to lay out), instead of
    /// exponential doubling whose later steps re-lay out thousands of rows
    /// at once and feed the prefetch/layout loops behind issue #113.
    public static func grown(from size: Int) -> Int {
        max(size, 0) + initialSize
    }

    /// The visible slice of `items` for a window of `windowSize`: the last
    /// `windowSize` items, or everything when the transcript is shorter.
    /// Slicing never renumbers item ids, so growing the window prepends rows
    /// without moving anything already on screen.
    public static func windowedItems<Item>(_ items: [Item], windowSize: Int) -> ArraySlice<Item> {
        guard items.count > windowSize else { return items[...] }
        return items.suffix(windowSize)
    }

    /// How many items are hidden above a window of `windowSize`.
    public static func hiddenCount(itemCount: Int, windowSize: Int) -> Int {
        max(0, itemCount - windowSize)
    }

    /// The start index of a bottom-anchored window over `itemCount` items.
    public static func bottomAnchoredStart(itemCount: Int, windowSize: Int) -> Int {
        max(0, itemCount - windowSize)
    }
}

/// Mutable render-window state for one transcript view (issues #71, #73).
///
/// The window is bottom-anchored while the user follows the tail: it shows
/// the last `windowSize` items, and new items slide it forward. When the
/// user scrolls up to read history, the start index is pinned instead
/// (issue #73): newly committed items extend the transcript below the
/// window without sliding it, so the row being read is never unmounted.
/// "Show earlier messages" grows the window; in the pinned case it reveals
/// older items above the pinned start while keeping the window's end fixed
/// (ids are stable, so nothing on screen moves).
public struct TranscriptWindowState: Equatable, Sendable {
    /// Items mounted in the transcript stack.
    public private(set) var windowSize: Int
    /// The pinned start index while the user is not following; `nil` means
    /// bottom-anchored.
    public private(set) var pinnedStartIndex: Int?

    public init(windowSize: Int = TranscriptWindow.initialSize) {
        self.windowSize = max(1, windowSize)
        self.pinnedStartIndex = nil
    }

    /// Switching sessions starts over: a window grown in one long session
    /// must not mount every item of the next long session (issue #73).
    public mutating func reset() {
        windowSize = TranscriptWindow.initialSize
        pinnedStartIndex = nil
    }

    /// The user stopped following (scrolled away from the bottom): pin the
    /// window start where it is now, so appends below never slide it. A
    /// no-op while already pinned (later scrolling while not following must
    /// not move the pin).
    public mutating func pin(itemCount: Int) {
        guard pinnedStartIndex == nil else { return }
        pinnedStartIndex = TranscriptWindow.bottomAnchoredStart(
            itemCount: itemCount,
            windowSize: windowSize
        )
    }

    /// Following resumed (bottom reached, message sent, session switched,
    /// "New messages" clicked): re-anchor the window to the bottom.
    public mutating func unpin() {
        pinnedStartIndex = nil
    }

    /// One "Show earlier messages" click. Bottom-anchored: the window grows
    /// additively (prepending rows). Pinned: `initialSize` older items are
    /// revealed above the pinned start while the end stays fixed, so the
    /// reading position never moves and every click reveals the same cheap
    /// fixed batch (issue #113).
    public mutating func revealEarlier(itemCount: Int) {
        guard let start = pinnedStartIndex else {
            windowSize = TranscriptWindow.grown(from: windowSize)
            return
        }
        let clampedStart = min(start, max(0, itemCount))
        let step = TranscriptWindow.initialSize
        let newStart = max(0, clampedStart - step)
        let revealed = clampedStart - newStart
        // Keep the end fixed: grow by exactly what was revealed above, and
        // never beyond the transcript.
        windowSize = min(max(windowSize, itemCount - newStart), windowSize + revealed)
        pinnedStartIndex = newStart
    }

    /// The visible slice of `items` (see `TranscriptWindow.windowedItems`).
    public func windowedItems<Item>(_ items: [Item]) -> ArraySlice<Item> {
        guard let start = pinnedStartIndex else {
            return TranscriptWindow.windowedItems(items, windowSize: windowSize)
        }
        let clamped = min(max(0, start), items.count)
        return items[clamped..<min(items.count, clamped + windowSize)]
    }

    /// How many items are hidden above the window.
    public func hiddenCount(itemCount: Int) -> Int {
        guard let start = pinnedStartIndex else {
            return TranscriptWindow.hiddenCount(itemCount: itemCount, windowSize: windowSize)
        }
        return min(max(0, start), itemCount)
    }
}
