import Foundation
import Testing
@testable import FleetCore

// Issue #331 WP6: transcript replacement — the pure planner (class, provable
// rows, pinned start) and ConversationModel.replace (revision preservation,
// epoch bumps). All fixtures are fake data with distinct evidence.

private let ts1 = Date(timeIntervalSinceReferenceDate: 1_000)
private let ts2 = Date(timeIntervalSinceReferenceDate: 2_000)
private let ts3 = Date(timeIntervalSinceReferenceDate: 3_000)

private func userItem(id: String, text: String, timestamp: Date? = ts1) -> ConversationItem {
    .user(UserMessageItem(id: id, text: text, timestamp: timestamp))
}

private func assistantItem(id: String, text: String, timestamp: Date? = ts2) -> ConversationItem {
    .assistant(AssistantMessageItem(id: id, text: text, timestamp: timestamp))
}

private func groupItem(id: String, toolCallIds: [String]) -> ConversationItem {
    .activityGroup(ActivityGroup(
        id: id,
        entries: toolCallIds.map {
            ActivityEntry(id: "\($0)-entry", toolCallId: $0, kind: .toolCall(name: "bash"), title: "run", detail: "")
        }
    ))
}

private func spawnItem(id: String, childId: String) -> ConversationItem {
    .spawnLine(SpawnLineItem(id: id, rlmChildId: childId, name: "bot-alpha"))
}

// MARK: - Planner classes

@Test func plannerClassesIdenticalAppendAndDiverged() {
    let old = [userItem(id: "u1", text: "one"), userItem(id: "u2", text: "two", timestamp: ts2)]

    let identical = TranscriptWindow.replacementPlan(oldItems: old, newItems: old, pinnedStartIndex: 1)
    #expect(identical.replacementClass == .identical)
    #expect(identical.sharedRowsProvable)
    #expect(identical.pinnedStartIndex == 1)

    let appended = TranscriptWindow.replacementPlan(
        oldItems: old,
        newItems: old + [assistantItem(id: "a1", text: "done")],
        pinnedStartIndex: 1
    )
    #expect(appended.replacementClass == .append)
    #expect(appended.sharedRowsProvable)
    #expect(appended.pinnedStartIndex == 1)

    let diverged = TranscriptWindow.replacementPlan(
        oldItems: old,
        newItems: [userItem(id: "u0", text: "zero", timestamp: ts3)] + old,
        pinnedStartIndex: 1
    )
    #expect(diverged.replacementClass == .diverged)
}

// MARK: - Provable rows

@Test func plannerProvesMovedRowsByEvidence() {
    // A spawn line that moved: same child id, unique in both lists.
    let old = [
        userItem(id: "u1", text: "one"),
        spawnItem(id: "s1", childId: "sub-1"),
        userItem(id: "u2", text: "two", timestamp: ts2),
    ]
    let new = [
        userItem(id: "u1", text: "one"),
        userItem(id: "u2", text: "two", timestamp: ts2),
        spawnItem(id: "s1", childId: "sub-1"),
    ]
    let plan = TranscriptWindow.replacementPlan(oldItems: old, newItems: new, pinnedStartIndex: 1)
    #expect(plan.replacementClass == .diverged)
    #expect(plan.sharedRowsProvable)
    // The provable start row (the spawn line) keeps its new index.
    #expect(plan.pinnedStartIndex == 2)
}

@Test func plannerFailsUnprovableSharedRows() {
    // Same id, different text: the id alone proves nothing.
    let changedText = TranscriptWindow.replacementPlan(
        oldItems: [userItem(id: "u1", text: "one")],
        newItems: [userItem(id: "u1", text: "one edited")],
        pinnedStartIndex: nil
    )
    #expect(changedText.replacementClass == .diverged)
    #expect(!changedText.sharedRowsProvable)

    // Duplicate evidence: two rows share timestamp + text, so a match is
    // ambiguous even though the ids differ.
    let duplicateEvidence = TranscriptWindow.replacementPlan(
        oldItems: [userItem(id: "u1", text: "hi"), userItem(id: "u2", text: "hi")],
        newItems: [userItem(id: "u2", text: "hi"), userItem(id: "u1", text: "hi")],
        pinnedStartIndex: nil
    )
    #expect(!duplicateEvidence.sharedRowsProvable)

    // No timestamps: timestamp + text evidence needs the timestamp.
    let noTimestamps = TranscriptWindow.replacementPlan(
        oldItems: [userItem(id: "u1", text: "hi", timestamp: nil)],
        newItems: [userItem(id: "u2", text: "hi", timestamp: nil), userItem(id: "u1", text: "hi", timestamp: nil)],
        pinnedStartIndex: nil
    )
    #expect(!noTimestamps.sharedRowsProvable)

    // The last group grows: its tool call ids no longer match.
    let grownGroup = TranscriptWindow.replacementPlan(
        oldItems: [groupItem(id: "g1", toolCallIds: ["t1"])],
        newItems: [groupItem(id: "g1", toolCallIds: ["t1", "t2"])],
        pinnedStartIndex: nil
    )
    #expect(grownGroup.replacementClass == .diverged)
    #expect(!grownGroup.sharedRowsProvable)

    // A group without tool call ids has no evidence at all.
    let evidencelessGroup = TranscriptWindow.replacementPlan(
        oldItems: [groupItem(id: "g1", toolCallIds: [])],
        newItems: [assistantItem(id: "a1", text: "hi"), groupItem(id: "g1", toolCallIds: [])],
        pinnedStartIndex: nil
    )
    #expect(!evidencelessGroup.sharedRowsProvable)

    // An id occurring twice in the new list cannot pick its row.
    let duplicateId = TranscriptWindow.replacementPlan(
        oldItems: [userItem(id: "u1", text: "one")],
        newItems: [userItem(id: "u1", text: "one edited"), userItem(id: "u1", text: "one")],
        pinnedStartIndex: nil
    )
    #expect(duplicateId.replacementClass == .diverged)
    #expect(!duplicateId.sharedRowsProvable)
}

// MARK: - Pinned start table

@Test func replacementOutcomeKeepsThePinAndReportsTheTailChangeOnAppend() {
    // #331 review: a replacement that appends rows while the user reads
    // history keeps the pinned start AND reports the tail change — both from
    // the same pre-replacement old/baseline pair — so the view offers
    // "New messages" instead of silently comparing the new items with
    // themselves.
    let old = (0..<5).map { userItem(id: "u\($0)", text: "m\($0)", timestamp: ts1 + TimeInterval($0)) }
    let appended = old + [assistantItem(id: "a1", text: "done")]
    let outcome = TranscriptWindow.replacementOutcome(
        oldItems: old,
        newItems: appended,
        previousTailItem: old.last,
        pinnedStartIndex: 1
    )
    #expect(outcome.pinnedStartIndex == 1)
    #expect(outcome.tailChanged)

    // An identical replacement changes nothing: the pin passes through and
    // the tail comparison is false.
    let identical = TranscriptWindow.replacementOutcome(
        oldItems: old,
        newItems: old,
        previousTailItem: old.last,
        pinnedStartIndex: 1
    )
    #expect(identical.pinnedStartIndex == 1)
    #expect(!identical.tailChanged)

    // An empty replacement clears the transcript and unpins (the tail
    // changed with it).
    let emptied = TranscriptWindow.replacementOutcome(
        oldItems: old,
        newItems: [],
        previousTailItem: old.last,
        pinnedStartIndex: 1
    )
    #expect(emptied.pinnedStartIndex == nil)
    #expect(emptied.tailChanged)
}

@Test func headGrowingReplacementDoesNotReportTailChange() {
    let old = (0..<5).map { userItem(id: "u\($0)", text: "m\($0)", timestamp: ts1 + TimeInterval($0)) }
    let outcome = TranscriptWindow.replacementOutcome(
        oldItems: old,
        newItems: [userItem(id: "u-head", text: "earlier", timestamp: ts1 - 1)] + old,
        previousTailItem: old.last,
        pinnedStartIndex: 1
    )
    #expect(!outcome.tailChanged)
}

@Test func plannerKeepsPinnedStartOnAppend() {
    let old = (0..<5).map { userItem(id: "u\($0)", text: "m\($0)", timestamp: ts1 + TimeInterval($0)) }
    let plan = TranscriptWindow.replacementPlan(
        oldItems: old,
        newItems: old + [assistantItem(id: "a1", text: "done")],
        pinnedStartIndex: 1
    )
    #expect(plan.replacementClass == .append)
    #expect(plan.pinnedStartIndex == 1)
}

@Test func plannerMovesPinnedStartToProvableRowIndex() {
    let old = [
        userItem(id: "u1", text: "one"),
        userItem(id: "u2", text: "two", timestamp: ts2),
        userItem(id: "u3", text: "three", timestamp: ts3),
    ]
    // A row with a new id is inserted above; the pinned row u2 is provable
    // and lands at index 2.
    let new = [userItem(id: "u0", text: "zero", timestamp: ts1)] + old
    let plan = TranscriptWindow.replacementPlan(oldItems: old, newItems: new, pinnedStartIndex: 1)
    #expect(plan.replacementClass == .diverged)
    #expect(plan.pinnedStartIndex == 2)
}

@Test func plannerKeepsDistanceFromEndWhenStartRowNotProvable() {
    let old = (0..<5).map { userItem(id: "u\($0)", text: "m\($0)", timestamp: ts1 + TimeInterval($0)) }
    // The pinned row's id vanished: keep the same distance from the end
    // (4), landing at 7 - 4 = 3 of the longer list.
    let longer = (0..<7).map { userItem(id: "v\($0)", text: "n\($0)", timestamp: ts1 + TimeInterval($0)) }
    let plan = TranscriptWindow.replacementPlan(oldItems: old, newItems: longer, pinnedStartIndex: 1)
    #expect(plan.replacementClass == .diverged)
    #expect(plan.pinnedStartIndex == 3)

    // Shorter list: the distance clamps at the top instead of going negative.
    let shorter = (0..<2).map { userItem(id: "w\($0)", text: "k\($0)", timestamp: ts1 + TimeInterval($0)) }
    let clamped = TranscriptWindow.replacementPlan(oldItems: old, newItems: shorter, pinnedStartIndex: 1)
    #expect(clamped.pinnedStartIndex == 0)
}

@Test func plannerUnpinsWhenStartFallsOffTheList() {
    let old = (0..<3).map { userItem(id: "u\($0)", text: "m\($0)", timestamp: ts1 + TimeInterval($0)) }
    // start == count: nothing to pin onto.
    let atCount = TranscriptWindow.replacementPlan(oldItems: old, newItems: old, pinnedStartIndex: 3)
    #expect(atCount.pinnedStartIndex == nil)

    // An empty replacement clears the transcript and unpins.
    let emptied = TranscriptWindow.replacementPlan(oldItems: old, newItems: [], pinnedStartIndex: 1)
    #expect(emptied.replacementClass == .diverged)
    #expect(emptied.pinnedStartIndex == nil)

    // Not pinned: nothing to adjust.
    let unpinned = TranscriptWindow.replacementPlan(oldItems: old, newItems: old, pinnedStartIndex: nil)
    #expect(unpinned.pinnedStartIndex == nil)
}

@Test func windowStateReanchorsPinnedStart() {
    var window = TranscriptWindowState()
    window.pin(itemCount: 100)
    #expect(window.pinnedStartIndex == 100 - TranscriptWindow.initialSize)
    window.reanchorPinnedStart(7)
    #expect(window.pinnedStartIndex == 7)
    window.reanchorPinnedStart(nil)
    #expect(window.pinnedStartIndex == nil)
    window.reanchorPinnedStart(-3)
    #expect(window.pinnedStartIndex == 0)
}

// MARK: - ConversationModel.replace

private func userMessage(_ text: String, timestamp: String) -> JSONValue {
    .object(["role": .string("user"), "content": .string(text), "timestamp": .string(timestamp)])
}

private func assistantMessage(_ text: String, timestamp: String) -> JSONValue {
    .object([
        "role": .string("assistant"),
        "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
        "timestamp": .string(timestamp),
        "stopReason": .string("stop"),
    ])
}

private func replaceSnapshot(
    messages: [JSONValue],
    sequence: UInt64 = 10,
    streaming: Bool = false
) -> DaemonSnapshot {
    DaemonSnapshot(
        activeSessionId: "fake-replace-1",
        sessionFile: nil,
        snapshot: .object(["state": .object(["isStreaming": .bool(streaming), "status": .string(streaming ? "working" : "idle")])]),
        messages: messages,
        lastEventSequence: sequence,
        lastEventGeneration: "g1",
        chunkCount: 0
    )
}

@Test func replaceKeepsRevisionWhenItemsAreIdentical() {
    let messages = [
        userMessage("Hello from a fake bot.", timestamp: "2026-01-01T00:00:01Z"),
        assistantMessage("OK", timestamp: "2026-01-01T00:00:02Z"),
    ]
    var model = ConversationModel()
    model.load(snapshot: replaceSnapshot(messages: messages))
    let loadedRevision = model.itemsRevision
    #expect(loadedRevision >= 1)
    #expect(model.transcriptEpoch == 0)

    model.replace(snapshot: replaceSnapshot(messages: messages))
    #expect(model.itemsRevision == loadedRevision)
    #expect(model.transcriptEpoch == 0)
    #expect(model.items.count == 2)
}

@Test func replaceReportsTailAppendButNotHeadGrowthWithRenumberedRows() {
    let messages = [
        userMessage("Fake question", timestamp: "2026-01-01T00:00:01Z"),
        assistantMessage("Fake answer", timestamp: "2026-01-01T00:00:02Z"),
    ]
    var model = ConversationModel()
    model.load(snapshot: replaceSnapshot(messages: messages))
    let old = model.items

    let earlier = userMessage("Earlier fake question", timestamp: "2026-01-01T00:00:00Z")
    let headGrown = [earlier] + messages
    model.replace(snapshot: replaceSnapshot(messages: headGrown))
    let new = model.items
    #expect(new.last?.id != old.last?.id)
    let headOutcome = TranscriptWindow.replacementOutcome(
        oldItems: old, newItems: new, previousTailItem: old.last, pinnedStartIndex: nil
    )
    #expect(!headOutcome.tailChanged)

    let appended = assistantMessage("Another fake answer", timestamp: "2026-01-01T00:00:03Z")
    model.replace(snapshot: replaceSnapshot(messages: headGrown + [appended]))
    let appendOutcome = TranscriptWindow.replacementOutcome(
        oldItems: new, newItems: model.items, previousTailItem: new.last, pinnedStartIndex: nil
    )
    #expect(appendOutcome.tailChanged)
}

@Test func replaceInstallsNewModelStateOnIdenticalItems() {
    let messages = [userMessage("Hello from a fake bot.", timestamp: "2026-01-01T00:00:01Z")]
    var model = ConversationModel()
    model.load(snapshot: replaceSnapshot(messages: messages, sequence: 5))
    let loadedRevision = model.itemsRevision
    #expect(!model.isWorking)

    // Same rows, but the replacement carries a new cursor and working flag.
    model.replace(snapshot: replaceSnapshot(messages: messages, sequence: 9, streaming: true))
    #expect(model.itemsRevision == loadedRevision)
    #expect(model.lastEventSequence == 9)
    #expect(model.isWorking)
}

@Test func replaceRaisesRevisionOnAppendAndDiverged() {
    var model = ConversationModel()
    model.load(snapshot: replaceSnapshot(messages: [userMessage("one", timestamp: "2026-01-01T00:00:01Z")]))
    let loadedRevision = model.itemsRevision

    model.replace(snapshot: replaceSnapshot(messages: [
        userMessage("one", timestamp: "2026-01-01T00:00:01Z"),
        assistantMessage("two", timestamp: "2026-01-01T00:00:02Z"),
    ]))
    #expect(model.itemsRevision == loadedRevision + 1)
    #expect(model.transcriptEpoch == 0)

    model.replace(snapshot: replaceSnapshot(messages: [
        assistantMessage("two", timestamp: "2026-01-01T00:00:02Z"),
        userMessage("one", timestamp: "2026-01-01T00:00:01Z"),
    ]))
    // Reordered rows: diverged, but both rows are provable (distinct
    // timestamp + text), so the epoch stays.
    #expect(model.itemsRevision == loadedRevision + 2)
    #expect(model.transcriptEpoch == 0)
}

@Test func replaceRaisesEpochWhenASharedRowIsNotProvable() {
    var model = ConversationModel()
    model.load(snapshot: replaceSnapshot(messages: [
        userMessage("one", timestamp: "2026-01-01T00:00:01Z"),
        assistantMessage("two", timestamp: "2026-01-01T00:00:02Z"),
    ]))
    #expect(model.transcriptEpoch == 0)

    // Same shape, but the first message's text changed under the same
    // generated id: the shared row is not provably the same.
    model.replace(snapshot: replaceSnapshot(messages: [
        userMessage("one edited", timestamp: "2026-01-01T00:00:01Z"),
        assistantMessage("two", timestamp: "2026-01-01T00:00:02Z"),
    ]))
    #expect(model.transcriptEpoch == 1)
    #expect(model.itemsRevision >= 2)

    // A second unprovable replacement raises the epoch again.
    model.replace(snapshot: replaceSnapshot(messages: [
        userMessage("one edited again", timestamp: "2026-01-01T00:00:01Z"),
        assistantMessage("two", timestamp: "2026-01-01T00:00:02Z"),
    ]))
    #expect(model.transcriptEpoch == 2)
}

@Test func replaceOnFreshModelAlwaysPublishes() {
    var model = ConversationModel()
    #expect(model.itemsRevision == 0)
    // No transcript loaded yet: even an empty result publishes a revision.
    model.replace(snapshot: replaceSnapshot(messages: []))
    #expect(model.itemsRevision == 1)
    #expect(model.items.isEmpty)

    var loaded = ConversationModel()
    loaded.load(snapshot: replaceSnapshot(messages: []))
    let loadedRevision = loaded.itemsRevision
    // An empty replace over an already-loaded empty transcript keeps the
    // revision; the rows did not move.
    loaded.replace(snapshot: replaceSnapshot(messages: []))
    #expect(loaded.itemsRevision == loadedRevision)
}

@Test func replaceEqualityIgnoresRevisionAndEpoch() {
    let messages = [
        userMessage("one", timestamp: "2026-01-01T00:00:01Z"),
        assistantMessage("two", timestamp: "2026-01-01T00:00:02Z"),
    ]
    var replaced = ConversationModel()
    replaced.load(snapshot: replaceSnapshot(messages: [
        userMessage("one", timestamp: "2026-01-01T00:00:01Z"),
        assistantMessage("two", timestamp: "2026-01-01T00:00:02Z"),
    ]))
    // The first message's text changes under the same generated id: the
    // shared row is unprovable, so the epoch rises while the content lands
    // where a fresh load of the same messages would put it.
    let edited = [
        userMessage("one edited", timestamp: "2026-01-01T00:00:01Z"),
        assistantMessage("two", timestamp: "2026-01-01T00:00:02Z"),
    ]
    replaced.replace(snapshot: replaceSnapshot(messages: edited))
    #expect(replaced.transcriptEpoch == 1)

    var fresh = ConversationModel()
    fresh.load(snapshot: replaceSnapshot(messages: edited))
    #expect(fresh.transcriptEpoch == 0)
    #expect(replaced.itemsRevision != fresh.itemsRevision)

    // Same content, different render history: equal.
    #expect(replaced == fresh)
}

@Test func loadStillResetsForFirstInstall() {
    var model = ConversationModel()
    model.load(snapshot: replaceSnapshot(messages: [
        userMessage("one", timestamp: "2026-01-01T00:00:01Z"),
    ]))
    #expect(model.itemsRevision == 1)
    // A second load of a different session's content resets the projection
    // and keeps counting revisions (existing behavior).
    model.load(snapshot: replaceSnapshot(messages: [
        userMessage("other", timestamp: "2026-01-02T00:00:01Z"),
    ]))
    #expect(model.itemsRevision == 2)
    #expect(model.items.count == 1)
    #expect(model.transcriptEpoch == 0)
}

// MARK: - Replacement signal (issue #331)

private func liveUserEventFrame(sequence: UInt64) -> DaemonEventFrame {
    DaemonEventFrame(
        type: "session_event",
        value: .object([
            "type": .string("session_event"),
            "activeSessionId": .string("fake-replace-1"),
            "event": .object([
                "type": .string("message_start"),
                "message": .object([
                    "role": .string("user"),
                    "content": .string("Live row \(sequence)"),
                ]),
            ]),
            "meta": .object([
                "sequence": .int(Int64(sequence)),
                "cursor": .object([
                    "generation": .string("g1"),
                    "sequence": .int(Int64(sequence)),
                ]),
            ]),
        ])
    )
}

@Test func replacementRevisionRisesOnlyOnReplaceNotOnLiveOutput() {
    var model = ConversationModel()
    model.load(snapshot: replaceSnapshot(messages: [
        userMessage("one", timestamp: "2026-01-01T00:00:01Z"),
        assistantMessage("two", timestamp: "2026-01-01T00:00:02Z"),
    ]))
    #expect(model.replacementRevision == 0)
    let revisionAfterLoad = model.itemsRevision

    // Live output — a tail change and new rows — re-projects the items but
    // never signals a replacement: a pinned window must not re-anchor on it.
    _ = model.apply(liveUserEventFrame(sequence: 11))
    #expect(model.itemsRevision > revisionAfterLoad)
    #expect(model.items.count == 3)
    #expect(model.replacementRevision == 0)
    _ = model.apply(liveUserEventFrame(sequence: 12))
    #expect(model.items.count == 4)
    #expect(model.replacementRevision == 0)

    // A replacement installs through the planner and signals it, even when
    // the content is identical (which publishes no new items revision).
    model.replace(snapshot: replaceSnapshot(messages: [
        userMessage("one", timestamp: "2026-01-01T00:00:01Z"),
        assistantMessage("two", timestamp: "2026-01-01T00:00:02Z"),
    ]))
    #expect(model.replacementRevision == 1)
    // The live output that follows an identical replacement is not itself a
    // replacement: the signal must not leak into the next re-projection.
    _ = model.apply(liveUserEventFrame(sequence: 13))
    #expect(model.replacementRevision == 1)
    model.replace(snapshot: replaceSnapshot(messages: [
        userMessage("one edited", timestamp: "2026-01-01T00:00:01Z"),
        assistantMessage("two", timestamp: "2026-01-01T00:00:02Z"),
    ]))
    #expect(model.replacementRevision == 2)
    #expect(model.transcriptEpoch == 1)
}

@Test func disclosureStateDoesNotSurviveARowEpochBump() {
    // The epoch signal: a diverged replacement with an unprovable shared row
    // bumps the row epoch (covered above), and the transcript view clears
    // its positional disclosure state on that signal (issue #331). The
    // SwiftUI wiring itself is view-side; this pins the two semantics the
    // wiring connects.
    var state = ActivityTraceDisclosureState()
    let entry = ActivityEntry(
        id: "e-1",
        kind: .toolCall(name: "bash"),
        title: "bash echo hi",
        detail: "hi",
        isError: false,
        isRunning: false,
        timestamp: Date(timeIntervalSince1970: 1_700_000_000),
        duration: 0.4
    )
    state.toggleGroup("group-1")
    state.toggleEntry(entry, inGroup: "group-1")
    #expect(state.isGroupOpen("group-1"))
    #expect(state.isEntryExpanded(entry, inGroup: "group-1"))

    var model = ConversationModel()
    model.load(snapshot: replaceSnapshot(messages: [
        userMessage("one", timestamp: "2026-01-01T00:00:01Z"),
        assistantMessage("two", timestamp: "2026-01-01T00:00:02Z"),
    ]))
    model.replace(snapshot: replaceSnapshot(messages: [
        userMessage("one edited", timestamp: "2026-01-01T00:00:01Z"),
        assistantMessage("two", timestamp: "2026-01-01T00:00:02Z"),
    ]))
    #expect(model.transcriptEpoch == 1)

    state.reset()
    #expect(!state.isGroupOpen("group-1"))
    #expect(!state.isEntryExpanded(entry, inGroup: "group-1"))
}
