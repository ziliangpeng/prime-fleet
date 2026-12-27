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


extension TranscriptWindow {
    /// How a new projected item list relates to the one it replaces
    /// (issue #331).
    public enum ReplacementClass: Equatable, Sendable {
        /// The item arrays are equal: the new model state installs and the
        /// published revision stays.
        case identical
        /// The old items are an exact prefix of the new ones.
        case append
        /// Anything else: rows moved, changed or vanished.
        case diverged
    }

    /// One replacement decision (issue #331): the class, whether every item
    /// id shared by both lists provably names the same row, and the pinned
    /// start after the replacement (`nil` unpins).
    public struct ReplacementPlan: Equatable, Sendable {
        public let replacementClass: ReplacementClass
        /// Every shared id names a row of the same kind with matching
        /// evidence (tool call ids, the child id, or timestamp + text) that
        /// occurs exactly once in both lists. `.identical` and `.append`
        /// never move rows, so they report `true`.
        public let sharedRowsProvable: Bool
        public let pinnedStartIndex: Int?
    }

    /// Pure replacement planner (issue #331): the class and provable-row
    /// verdict drive `ConversationModel.replace`; the pinned-start
    /// adjustment drives the transcript view while the user reads history.
    /// `pinnedStartIndex` is the window's pinned start; `nil` passes through
    /// (nothing pinned, nothing to adjust). A start at or beyond the new
    /// item count unpins.
    public static func replacementPlan(
        oldItems: [ConversationItem],
        newItems: [ConversationItem],
        pinnedStartIndex: Int?
    ) -> ReplacementPlan {
        func bounded(_ start: Int?) -> Int? {
            guard let start, start < newItems.count else { return nil }
            return max(0, start)
        }
        if oldItems == newItems {
            return ReplacementPlan(
                replacementClass: .identical, sharedRowsProvable: true,
                pinnedStartIndex: bounded(pinnedStartIndex)
            )
        }
        if newItems.count >= oldItems.count,
            Array(newItems.prefix(oldItems.count)) == oldItems
        {
            return ReplacementPlan(
                replacementClass: .append, sharedRowsProvable: true,
                pinnedStartIndex: bounded(pinnedStartIndex)
            )
        }
        return ReplacementPlan(
            replacementClass: .diverged,
            sharedRowsProvable: sharedRowsAreProvable(oldItems: oldItems, newItems: newItems),
            pinnedStartIndex: bounded(pinnedStartIndex.flatMap {
                replacementPinnedStart(oldItems: oldItems, newItems: newItems, oldStart: $0)
            })
        )
    }

    /// One decision for a transcript replacement (issue #331): the new
    /// pinned start from the replacement plan, and whether the tail the user
    /// last saw changed — both computed from the SAME pre-replacement old
    /// items and tail baseline, so a replacement that appends rows keeps the
    /// pin and still reports the tail change that offers "New messages".
    public struct TranscriptReplacementOutcome: Equatable, Sendable {
        public let pinnedStartIndex: Int?
        public let tailChanged: Bool
    }

    public static func replacementOutcome(
        oldItems: [ConversationItem],
        newItems: [ConversationItem],
        previousTailItem: ConversationItem?,
        previousItemCount: Int,
        pinnedStartIndex: Int?
    ) -> TranscriptReplacementOutcome {
        TranscriptReplacementOutcome(
            pinnedStartIndex: replacementPlan(
                oldItems: oldItems, newItems: newItems, pinnedStartIndex: pinnedStartIndex
            ).pinnedStartIndex,
            tailChanged: newItems.count != previousItemCount || newItems.last != previousTailItem
        )
    }

    /// Decision 10's row check: every item id present in both lists must
    /// name provably the same row, or the rows cannot keep their identity.
    private static func sharedRowsAreProvable(oldItems: [ConversationItem], newItems: [ConversationItem]) -> Bool {
        var oldByID: [String: [ConversationItem]] = [:]
        for item in oldItems {
            oldByID[item.id, default: []].append(item)
        }
        var newByID: [String: [ConversationItem]] = [:]
        for item in newItems {
            newByID[item.id, default: []].append(item)
        }
        let evidence = RowEvidence(oldItems: oldItems, newItems: newItems)
        for (id, oldMatches) in oldByID where newByID[id] != nil {
            guard oldMatches.count == 1, newByID[id]?.count == 1,
                let old = oldMatches.first, let new = newByID[id]?.first,
                evidence.matches(old, new)
            else { return false }
        }
        return true
    }

    /// Decision 11: a provably-same start row keeps its new index; an
    /// unprovable or vanished start keeps its distance from the end.
    private static func replacementPinnedStart(
        oldItems: [ConversationItem],
        newItems: [ConversationItem],
        oldStart: Int
    ) -> Int? {
        guard oldItems.indices.contains(oldStart) else { return nil }
        let oldRow = oldItems[oldStart]
        let matches = newItems.filter { $0.id == oldRow.id }
        let evidence = RowEvidence(oldItems: oldItems, newItems: newItems)
        if matches.count == 1, evidence.matches(oldRow, matches[0]) {
            return newItems.firstIndex { $0.id == oldRow.id }
        }
        // Not provable: keep the same distance from the end.
        let distanceFromEnd = oldItems.count - oldStart
        return max(0, newItems.count - distanceFromEnd)
    }

    /// Evidence that two rows of the same kind are the same row (issue #331,
    /// decision 10): the tool call ids of an activity group, the child id of
    /// a spawn line, or timestamp + text of a message. A row without
    /// evidence (missing timestamp, no tool call ids) proves nothing.
    private static func evidenceTokens(of item: ConversationItem) -> Set<String>? {
        switch item {
        case let .startPrompt(message):
            guard let timestamp = message.timestamp else { return nil }
            return ["startPrompt|\(timestamp.timeIntervalSinceReferenceDate)|\(message.text)"]
        case let .user(message):
            guard let timestamp = message.timestamp else { return nil }
            return ["user|\(timestamp.timeIntervalSinceReferenceDate)|\(message.text)"]
        case let .assistant(message):
            guard let timestamp = message.timestamp else { return nil }
            return ["assistant|\(timestamp.timeIntervalSinceReferenceDate)|\(message.text)"]
        case let .error(item):
            guard let timestamp = item.timestamp else { return nil }
            return ["error|\(timestamp.timeIntervalSinceReferenceDate)|\(item.message)"]
        case let .compaction(item):
            guard let timestamp = item.timestamp else { return nil }
            return ["compaction|\(timestamp.timeIntervalSinceReferenceDate)|\(item.summary ?? "")"]
        case let .spawnLine(spawn):
            guard !spawn.rlmChildId.isEmpty else { return nil }
            return ["spawn|child:\(spawn.rlmChildId)"]
        case let .voiceClip(clip):
            return ["voiceClip|\(clip.timestamp.timeIntervalSinceReferenceDate)|\(clip.transcript ?? "")"]
        case let .activityGroup(group):
            let tokens = group.entries.compactMap { entry -> String? in
                guard let callID = entry.toolCallId, !callID.isEmpty else { return nil }
                return "activity|tool:\(callID)"
            }
            return tokens.isEmpty ? nil : Set(tokens)
        }
    }

    /// Matches one old row against one new row with the same id, counting
    /// evidence occurrences across both lists: the evidence must be unique
    /// in each list, or the match is ambiguous.
    private struct RowEvidence {
        private let oldCounts: [String: Int]
        private let newCounts: [String: Int]

        init(oldItems: [ConversationItem], newItems: [ConversationItem]) {
            oldCounts = Self.counts(oldItems)
            newCounts = Self.counts(newItems)
        }

        private static func counts(_ items: [ConversationItem]) -> [String: Int] {
            var counts: [String: Int] = [:]
            for item in items {
                guard let tokens = TranscriptWindow.evidenceTokens(of: item) else { continue }
                for token in tokens {
                    counts[token, default: 0] += 1
                }
            }
            return counts
        }

        func matches(_ old: ConversationItem, _ new: ConversationItem) -> Bool {
            guard let tokens = TranscriptWindow.evidenceTokens(of: old),
                tokens == TranscriptWindow.evidenceTokens(of: new),
                tokens.allSatisfy({ oldCounts[$0] == 1 && newCounts[$0] == 1 })
            else { return false }
            return true
        }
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

    /// A transcript replacement re-anchors the pinned start (issue #331):
    /// `start` is the planner's new start index; `nil` releases the pin so
    /// the view falls back to the latest messages.
    public mutating func reanchorPinnedStart(_ start: Int?) {
        guard let start else {
            pinnedStartIndex = nil
            return
        }
        pinnedStartIndex = max(0, start)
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
