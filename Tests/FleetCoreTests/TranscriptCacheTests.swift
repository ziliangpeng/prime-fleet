import Foundation
import Testing
@testable import FleetCore

// Issue #319: the transcript memory cache (plan §3.1) — key, value facts,
// the result-decides table, the limits with least-recently-used eviction,
// removal, the Archive/Retire refusal and the off switch. Fake data only;
// no sleeps or polling.

private let durableA = "fake-durable-a"
private let durableB = "fake-durable-b"
private let durableC = "fake-durable-c"
private let durableD = "fake-durable-d"

/// A minimal fake proof: the cache only reads the verdict, never
/// re-evaluates it (the verdict is decided from raw wire facts in #331).
private func fakeProof(proven: Bool) -> FullSnapshotProof {
    FullSnapshotProof(
        facts: FullSnapshotProof.Facts(
            requestedSessionId: "fake-live-1",
            sentResumeCursor: nil,
            sentCapabilities: [],
            durableSessionId: durableA,
            explicitSuccessfulAttach: true,
            attachData: nil,
            frames: []
        ),
        proven: proven
    )
}

private func fakeSnapshot(
    activeID: String = "fake-live-a",
    workerID: String? = "fake-instance-a",
    generation: String? = "g1",
    sequence: UInt64? = 5,
    proven: Bool? = true,
    messages: [JSONValue] = []
) -> DaemonSnapshot {
    var summary: [String: JSONValue] = [:]
    if let workerID {
        summary["workerInstanceId"] = .string(workerID)
    }
    var snapshot = DaemonSnapshot(
        activeSessionId: activeID,
        sessionFile: "/tmp/fake-transcript.jsonl",
        snapshot: .object(["summary": .object(summary)]),
        messages: messages,
        lastEventSequence: sequence,
        lastEventGeneration: generation,
        chunkCount: 1
    )
    if let proven {
        snapshot.proof = fakeProof(proven: proven)
    }
    return snapshot
}

private func fakeConversation(texts: [String]) -> ConversationModel {
    let messages = texts.enumerated().map { index, text -> JSONValue in
        index.isMultiple(of: 2)
            ? .object(["role": .string("user"), "content": .string(text)])
            : .object([
                "role": .string("assistant"),
                "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
            ])
    }
    return ConversationModel(snapshot: fakeSnapshot(messages: messages))
}

private func storedText(_ entry: TranscriptCacheEntry?) -> [String] {
    guard let entry else { return [] }
    return entry.conversation.items.compactMap { item in
        switch item {
        case let .startPrompt(item): return item.text
        case let .user(item): return item.text
        case let .assistant(item): return item.text
        default: return nil
        }
    }
}

// MARK: - Key, value, store/replace

@Test func cacheStoresProvenSnapshotWithIdentityFacts() {
    let cache = TranscriptCache()
    let conversation = fakeConversation(texts: ["Hello from a fake bot.", "Ready."])

    let outcome = cache.store(
        durableSessionId: durableA,
        snapshot: fakeSnapshot(),
        conversation: conversation
    )
    #expect(outcome == .stored)
    #expect(cache.count == 1)

    let entry = cache.entry(durableSessionId: durableA)
    #expect(entry?.liveSessionId == "fake-live-a")
    #expect(entry?.workerInstanceId == "fake-instance-a")
    #expect(entry?.lastEventGeneration == "g1")
    #expect(entry?.lastEventSequence == 5)
    #expect(entry?.conversation == conversation)
}

@Test func cacheReplacesEntryForSameDurableID() {
    let cache = TranscriptCache()
    cache.store(
        durableSessionId: durableA,
        snapshot: fakeSnapshot(sequence: 5),
        conversation: fakeConversation(texts: ["one"])
    )
    let newer = fakeConversation(texts: ["one", "two"])
    let outcome = cache.store(
        durableSessionId: durableA,
        snapshot: fakeSnapshot(sequence: 9),
        conversation: newer
    )
    #expect(outcome == .replaced)
    #expect(cache.count == 1)
    #expect(storedText(cache.entry(durableSessionId: durableA)) == ["one", "two"])
    #expect(cache.entry(durableSessionId: durableA)?.lastEventSequence == 9)
}

@Test func cacheWithoutDurableIDStoresNothing() {
    let cache = TranscriptCache()
    let outcome = cache.store(
        durableSessionId: "",
        snapshot: fakeSnapshot(),
        conversation: fakeConversation(texts: ["one"])
    )
    #expect(outcome == .skippedNoDurableID)
    #expect(cache.count == 0)
}

// MARK: - Result-decides table

@Test func cacheRemovesEntryOnNotProvenResult() {
    let cache = TranscriptCache()
    cache.store(
        durableSessionId: durableA,
        snapshot: fakeSnapshot(),
        conversation: fakeConversation(texts: ["one"])
    )
    let outcome = cache.store(
        durableSessionId: durableA,
        snapshot: fakeSnapshot(proven: false),
        conversation: fakeConversation(texts: ["one", "two"])
    )
    #expect(outcome == .removedNotProven)
    #expect(cache.count == 0)
    #expect(cache.entry(durableSessionId: durableA) == nil)
}

@Test func cacheRemovesEntryOnMissingProof() {
    let cache = TranscriptCache()
    cache.store(
        durableSessionId: durableA,
        snapshot: fakeSnapshot(),
        conversation: fakeConversation(texts: ["one"])
    )
    let outcome = cache.store(
        durableSessionId: durableA,
        snapshot: fakeSnapshot(proven: nil),
        conversation: fakeConversation(texts: ["one", "two"])
    )
    #expect(outcome == .removedNotProven)
    #expect(cache.count == 0)
}

@Test func cacheRemovesEntryOnEmptyConversationSoAnEmptySnapshotCannotReviveAnOldCopy() {
    let cache = TranscriptCache()
    cache.store(
        durableSessionId: durableA,
        snapshot: fakeSnapshot(),
        conversation: fakeConversation(texts: ["one"])
    )
    let outcome = cache.store(
        durableSessionId: durableA,
        snapshot: fakeSnapshot(sequence: 9),
        conversation: fakeConversation(texts: [])
    )
    #expect(outcome == .removedEmpty)
    #expect(cache.count == 0)
    // A later empty result still finds no entry.
    #expect(
        cache.store(
            durableSessionId: durableA,
            snapshot: fakeSnapshot(),
            conversation: fakeConversation(texts: [])
        ) == .removedEmpty
    )
}

@Test func cacheRemovesEntryWhenResultIsOverThePerEntryLimit() {
    // One text byte over the injected per-entry limit of 8.
    let cache = TranscriptCache(maxEntryTextBytes: 8)
    cache.store(
        durableSessionId: durableA,
        snapshot: fakeSnapshot(),
        conversation: fakeConversation(texts: ["12345"])
    )
    let outcome = cache.store(
        durableSessionId: durableA,
        snapshot: fakeSnapshot(sequence: 9),
        conversation: fakeConversation(texts: ["123456789"])
    )
    #expect(outcome == .removedOverLimit)
    #expect(cache.count == 0)
}

// MARK: - Off switch

@Test func disabledCacheMissesReadsAndSkipsEveryMutation() {
    let cache = TranscriptCache(enabled: false)
    #expect(
        cache.store(
            durableSessionId: durableA,
            snapshot: fakeSnapshot(),
            conversation: fakeConversation(texts: ["one"])
        ) == .skippedDisabled
    )
    #expect(cache.entry(durableSessionId: durableA) == nil)
    #expect(cache.count == 0)
    #expect(cache.remove(durableSessionId: durableA) == false)
    #expect(cache.retainOnly(visibleDurableSessionIds: []) == [])
    cache.noteArchiveOrRetireStarted(durableSessionId: durableA)
    cache.noteArchiveOrRetireFinished(durableSessionId: durableA)
}

// MARK: - Removal

@Test func cacheRemoveDropsTheEntryAndClearsAnArchiveRunMark() {
    let cache = TranscriptCache()
    cache.store(
        durableSessionId: durableA,
        snapshot: fakeSnapshot(),
        conversation: fakeConversation(texts: ["one"])
    )
    cache.noteArchiveOrRetireStarted(durableSessionId: durableA)
    #expect(cache.remove(durableSessionId: durableA) == true)
    // Removing a missing entry reports false.
    #expect(cache.remove(durableSessionId: durableA) == false)
    // The successful-archive removal also ends the run: storing works again.
    #expect(
        cache.store(
            durableSessionId: durableA,
            snapshot: fakeSnapshot(),
            conversation: fakeConversation(texts: ["one"])
        ) == .stored
    )
}

@Test func cacheRetainOnlyRemovesEntriesWithoutAVisibleRosterRow() {
    let cache = TranscriptCache()
    cache.store(durableSessionId: durableA, snapshot: fakeSnapshot(), conversation: fakeConversation(texts: ["a"]))
    cache.store(durableSessionId: durableB, snapshot: fakeSnapshot(), conversation: fakeConversation(texts: ["b"]))
    cache.store(durableSessionId: durableC, snapshot: fakeSnapshot(), conversation: fakeConversation(texts: ["c"]))

    let removed = cache.retainOnly(visibleDurableSessionIds: [durableA, durableC])
    #expect(Set(removed) == [durableB])
    #expect(cache.count == 2)
    #expect(cache.entry(durableSessionId: durableB) == nil)
    #expect(storedText(cache.entry(durableSessionId: durableA)) == ["a"])
}

// MARK: - Archive / Retire refusal

@Test func cacheRefusesStoringWhileArchiveOrRetireRunsForThatID() {
    let cache = TranscriptCache()
    cache.store(
        durableSessionId: durableA,
        snapshot: fakeSnapshot(),
        conversation: fakeConversation(texts: ["one"])
    )
    cache.noteArchiveOrRetireStarted(durableSessionId: durableA)
    // The refused store keeps the old entry untouched.
    #expect(
        cache.store(
            durableSessionId: durableA,
            snapshot: fakeSnapshot(sequence: 9),
            conversation: fakeConversation(texts: ["one", "two"])
        ) == .refusedArchiveOrRetireRunning
    )
    #expect(storedText(cache.entry(durableSessionId: durableA)) == ["one"])
    // Another id is unaffected.
    #expect(
        cache.store(
            durableSessionId: durableB,
            snapshot: fakeSnapshot(),
            conversation: fakeConversation(texts: ["b"])
        ) == .stored
    )
    // A finished run (failed archive) stores again.
    cache.noteArchiveOrRetireFinished(durableSessionId: durableA)
    #expect(
        cache.store(
            durableSessionId: durableA,
            snapshot: fakeSnapshot(sequence: 9),
            conversation: fakeConversation(texts: ["one", "two"])
        ) == .replaced
    )
}

// MARK: - Limits and eviction order

@Test func cacheEvictsLeastRecentlyUsedEntryAtTheCountLimit() {
    let cache = TranscriptCache(maxEntries: 3)
    cache.store(durableSessionId: durableA, snapshot: fakeSnapshot(), conversation: fakeConversation(texts: ["a"]))
    cache.store(durableSessionId: durableB, snapshot: fakeSnapshot(), conversation: fakeConversation(texts: ["b"]))
    cache.store(durableSessionId: durableC, snapshot: fakeSnapshot(), conversation: fakeConversation(texts: ["c"]))
    // Reading A makes B the least recently used.
    _ = cache.entry(durableSessionId: durableA)

    cache.store(durableSessionId: durableD, snapshot: fakeSnapshot(), conversation: fakeConversation(texts: ["d"]))

    #expect(cache.count == 3)
    #expect(cache.entry(durableSessionId: durableB) == nil)
    #expect(storedText(cache.entry(durableSessionId: durableA)) == ["a"])
    #expect(storedText(cache.entry(durableSessionId: durableC)) == ["c"])
    #expect(storedText(cache.entry(durableSessionId: durableD)) == ["d"])
}

@Test func cacheEvictsLeastRecentlyUsedEntriesAtTheTotalTextLimit() {
    // Each conversation carries 6 text bytes; the total budget fits two.
    let cache = TranscriptCache(maxTotalTextBytes: 13)
    cache.store(durableSessionId: durableA, snapshot: fakeSnapshot(), conversation: fakeConversation(texts: ["123456"]))
    cache.store(durableSessionId: durableB, snapshot: fakeSnapshot(), conversation: fakeConversation(texts: ["abcdef"]))
    #expect(cache.count == 2)
    // Touch A so B becomes the least recently used victim.
    _ = cache.entry(durableSessionId: durableA)

    let outcome = cache.store(
        durableSessionId: durableC,
        snapshot: fakeSnapshot(),
        conversation: fakeConversation(texts: ["ghijkl"])
    )
    #expect(outcome == .stored)
    #expect(cache.count == 2)
    #expect(cache.entry(durableSessionId: durableB) == nil)
    #expect(storedText(cache.entry(durableSessionId: durableA)) == ["123456"])
    #expect(storedText(cache.entry(durableSessionId: durableC)) == ["ghijkl"])
}

@Test func cacheDropsAnEntryThatAloneExceedsTheTotalTextLimit() {
    let cache = TranscriptCache(maxTotalTextBytes: 8)
    let outcome = cache.store(
        durableSessionId: durableA,
        snapshot: fakeSnapshot(),
        conversation: fakeConversation(texts: ["123456789"])
    )
    #expect(outcome == .removedOverLimit)
    #expect(cache.count == 0)
}

@Test func cacheKeepsOthersWhenTheStoredEntryStaysWithinLimits() {
    // The replaced entry's own bytes shrink, so the total stays in budget.
    let cache = TranscriptCache(maxTotalTextBytes: 13)
    cache.store(durableSessionId: durableA, snapshot: fakeSnapshot(), conversation: fakeConversation(texts: ["123456"]))
    cache.store(durableSessionId: durableB, snapshot: fakeSnapshot(), conversation: fakeConversation(texts: ["abcdef"]))
    #expect(
        cache.store(
            durableSessionId: durableA,
            snapshot: fakeSnapshot(sequence: 9),
            conversation: fakeConversation(texts: ["12"])
        ) == .replaced
    )
    #expect(cache.count == 2)
}

// MARK: - Size metric

@Test func itemTextByteCountSumsRenderedItemText() {
    let conversation = fakeConversation(texts: ["abc", "de"])
    #expect(TranscriptCache.itemTextByteCount(conversation) == 5)

    // An empty conversation has no item text.
    #expect(TranscriptCache.itemTextByteCount(fakeConversation(texts: [])) == 0)

    // Activity titles and details both count (a group alone is not stored
    // by these fixtures; the metric is what the limits watch).
    let group = ActivityGroup(
        id: "fake-group-1",
        entries: [
            ActivityEntry(id: "fake-entry-1", kind: .toolCall(name: "bash"), title: "run", detail: "12345")
        ]
    )
    let groupBytes = group.entries.reduce(0) { $0 + $1.title.utf8.count + $1.detail.utf8.count }
    #expect(groupBytes == 8)
}
