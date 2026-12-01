import Foundation
import Testing
@testable import FleetCore

// Issue #71: the stress check that reproduced the transcript freeze on main
// (a multi-thousand-item session plus a streaming burst made every frame cost
// O(total transcript bytes), pegging the main thread). The assertions here use
// generous time bounds: slow CI machines pass, but a regression to the old
// behavior (measured ~40 ms per frame on main, ~0.4 ms after the fix, on the
// development machine) fails by an order of magnitude. All data is fake.

private func stressSnapshot(
    sessionId: String = "fake-stress-1",
    turns: Int,
    toolOutputLineCount: Int = 200
) -> DaemonSnapshot {
    let toolOutput = String(
        repeating: "tool output line with some padding text. ",
        count: toolOutputLineCount
    )
    var messages: [JSONValue] = []
    for i in 0..<turns {
        messages.append(.object([
            "role": .string("user"),
            "content": .string("Fake user message \(i) asking for a synthetic check."),
            "timestamp": .int(Int64(1_700_000_000_000 + i * 1000)),
        ]))
        messages.append(.object([
            "role": .string("assistant"),
            "content": .array([
                .object(["type": .string("toolCall"), "id": .string("tc-\(i)"), "name": .string("bash"),
                         "arguments": .object(["command": .string("echo fake-check-\(i)")])]),
                .object(["type": .string("text"), "text": .string("Fake reply \(i) with **markdown**.")]),
            ]),
            "timestamp": .int(Int64(1_700_000_000_500 + i * 1000)),
        ]))
        messages.append(.object([
            "role": .string("toolResult"),
            "toolCallId": .string("tc-\(i)"),
            "toolName": .string("bash"),
            "content": .array([.object(["type": .string("text"), "text": .string(toolOutput)])]),
            "isError": .bool(false),
            "timestamp": .int(Int64(1_700_000_001_000 + i * 1000)),
        ]))
        messages.append(.object([
            "role": .string("user"),
            "content": .string("Fake follow-up \(i)."),
            "timestamp": .int(Int64(1_700_000_002_000 + i * 1000)),
        ]))
    }
    return DaemonSnapshot(
        activeSessionId: sessionId,
        sessionFile: "/tmp/\(sessionId).jsonl",
        snapshot: .object(["state": .object(["status": .string("idle")])]),
        messages: messages,
        lastEventSequence: 5_000,
        lastEventGeneration: "g1",
        chunkCount: 1
    )
}

/// A `session_event` frame carrying `event`, with an advancing cursor.
private func stressEventFrame(
    _ event: [String: JSONValue],
    sessionId: String = "fake-stress-1",
    sequence: UInt64
) -> DaemonEventFrame {
    DaemonEventFrame(
        type: "session_event",
        value: .object([
            "type": .string("session_event"),
            "activeSessionId": .string(sessionId),
            "event": .object(event),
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

private func messageUpdateEvent(_ text: String) -> [String: JSONValue] {
    [
        "type": .string("message_update"),
        "message": .object([
            "role": .string("assistant"),
            "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
        ]),
    ]
}

@Test func longSessionStreamingBurstAppliesFastAndCorrectly() throws {
    // 800 turns x 4 messages = 3,200 snapshot messages -> 3,200+ items.
    var model = ConversationModel(snapshot: stressSnapshot(turns: 800))
    #expect(model.items.count == 3_200)

    var streamingText = ""
    let start = Date()
    for i in 0..<300 {
        streamingText += "Streaming delta \(i) with *markdown* to parse and a little more text.\n"
        let changed = model.apply(
            stressEventFrame(messageUpdateEvent(streamingText), sequence: 5_001 + UInt64(i))
        )
        #expect(changed)
    }
    let elapsed = Date().timeIntervalSince(start)

    // Correctness: the streamed text landed as the (still streaming) tail.
    // A throttled delta may still be waiting to be re-projected (issue #71),
    // so flush before asserting on the visible tail.
    _ = model.flushPendingStreamingUpdate()
    #expect(model.isWorking)
    guard case let .assistant(last)? = model.items.last else {
        Issue.record("expected a streaming assistant item at the tail")
        return
    }
    #expect(last.isStreaming)
    // The partial exceeded the streaming render bound, so the item carries
    // its tail (issue #71); the suffix check pins the newest content.
    #expect(last.text.hasSuffix(String(streamingText.suffix(ConversationLimits.maxStreamingTextLength))))
    #expect(last.text.count <= ConversationLimits.maxStreamingTextLength + 100)

    // Perf: on main this burst averaged ~7 ms per apply (2.9 s total); after
    // the fix ~1.4 ms in release. The bound is deliberately loose for CI.
    #expect(elapsed < 5.0, "300 streaming deltas on a 3,200-item session took \(elapsed)s")
}

@Test func giantToolOutputsStayCappedAndFast() throws {
    var model = ConversationModel(snapshot: stressSnapshot(turns: 800))

    let start = Date()
    for i in 0..<300 {
        // Issue #73: every update carries a unique string. One shared
        // string hides the real retention cost behind copy-on-write.
        let giantOutput = String(repeating: "x", count: 99_000) + " unique #\(i) tail"
        _ = model.apply(
            stressEventFrame(
                [
                    "type": .string("tool_execution_update"),
                    "toolCallId": .string("tc-\(i % 800)"),
                    "partialResult": .object([
                        "content": .array([.object(["type": .string("text"), "text": .string(giantOutput)])]),
                    ]),
                ],
                sequence: 5_001 + UInt64(i)
            )
        )
    }
    let elapsed = Date().timeIntervalSince(start)

    // The updates actually applied and every activity detail stays capped at
    // the configured limit (plus the truncation marker), no matter how large
    // the daemon's tool output was: retained memory per record is bounded.
    var truncatedEntries = 0
    for case let .activityGroup(group) in model.items {
        for entry in group.entries {
            #expect(entry.detail.count <= ConversationLimits.maxActivityDetailLength + 20)
            if entry.isTruncated {
                truncatedEntries += 1
            }
        }
    }
    #expect(truncatedEntries >= 300)

    // Perf: on main this averaged ~40 ms per apply (79 s for 2,000 frames);
    // after the fix ~2.6 ms in release. Loose bound for CI.
    #expect(elapsed < 15.0, "300 giant tool updates on a 3,200-item session took \(elapsed)s")
}

@Test func itemsRevisionBumpsOnlyForRealChanges() throws {
    var model = ConversationModel(snapshot: stressSnapshot(turns: 2))
    let baseline = model.itemsRevision
    #expect(model.items.count > 0)

    // A frame for another session is ignored: no rebuild, no revision bump.
    let otherSession = stressEventFrame(
        messageUpdateEvent("other session"),
        sessionId: "fake-other-session",
        sequence: 9_001
    )
    let ignoredOtherSession = model.apply(otherSession)
    #expect(!ignoredOtherSession)
    #expect(model.itemsRevision == baseline)

    // A duplicate cursor is ignored the same way.
    let duplicate = stressEventFrame(messageUpdateEvent("dup"), sequence: 1)
    let ignoredDuplicate = model.apply(duplicate)
    #expect(!ignoredDuplicate)
    #expect(model.itemsRevision == baseline)

    // A real streaming delta rebuilds and bumps the revision once.
    let changed = model.apply(stressEventFrame(messageUpdateEvent("delta"), sequence: 9_002))
    #expect(changed)
    #expect(model.itemsRevision == baseline + 1)
}

@Test func streamingDeltasReProjectAtMostOncePerRenderInterval() throws {
    // Issue #71: full-message deltas are re-projected (and re-rendered) at
    // most once per render interval; a throttled delta is flushed by
    // `flushPendingStreamingUpdate()`, and any non-streaming event rebuilds
    // immediately.
    final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_000)
    }
    let clock = Clock()
    var model = ConversationModel(
        snapshot: stressSnapshot(turns: 1),
        clock: { clock.now }
    )
    let baseline = model.itemsRevision

    // First delta renders right away.
    let first = model.apply(stressEventFrame(messageUpdateEvent("delta one"), sequence: 5_001))
    #expect(first)
    #expect(model.itemsRevision == baseline + 1)
    #expect(!model.isStreamingRebuildPending)

    // 40 ms later: accepted, throttled — no re-projection yet.
    clock.now = clock.now.addingTimeInterval(0.04)
    let throttled = model.apply(stressEventFrame(messageUpdateEvent("delta two"), sequence: 5_002))
    #expect(throttled)
    #expect(model.itemsRevision == baseline + 1)
    #expect(model.isStreamingRebuildPending)

    // The scheduled flush renders the newest partial.
    let flushed = model.flushPendingStreamingUpdate()
    #expect(flushed)
    #expect(model.itemsRevision == baseline + 2)
    #expect(!model.isStreamingRebuildPending)

    // 40 ms later again: throttled once more…
    clock.now = clock.now.addingTimeInterval(0.04)
    _ = model.apply(stressEventFrame(messageUpdateEvent("delta three"), sequence: 5_003))
    #expect(model.isStreamingRebuildPending)
    #expect(model.itemsRevision == baseline + 2)

    // …and a non-streaming event (the message ends) rebuilds immediately,
    // flushing the throttled state with the final text.
    clock.now = clock.now.addingTimeInterval(0.01)
    _ = model.apply(
        stressEventFrame(
            [
                "type": .string("message_end"),
                "message": .object([
                    "role": .string("assistant"),
                    "content": .array([.object(["type": .string("text"), "text": .string("final text")])]),
                ]),
            ],
            sequence: 5_004
        )
    )
    #expect(model.itemsRevision == baseline + 3)
    #expect(!model.isStreamingRebuildPending)
    guard case let .assistant(final)? = model.items.last else {
        Issue.record("expected a finalized assistant item")
        return
    }
    #expect(final.text == "final text")
    #expect(!final.isStreaming)

    // Past the interval, a delta renders immediately again.
    clock.now = clock.now.addingTimeInterval(0.5)
    let immediate = model.apply(stressEventFrame(messageUpdateEvent("next delta"), sequence: 5_005))
    #expect(immediate)
    #expect(model.itemsRevision == baseline + 4)
    #expect(!model.isStreamingRebuildPending)
}

@Test func veryLongStreamingPartialRendersOnlyItsTail() throws {
    // Issue #71: full-message streaming deltas of a very long reply re-render
    // the whole partial text per frame; while streaming, only the tail is
    // rendered (bounded), and the complete text returns at message_end.
    var model = ConversationModel(snapshot: stressSnapshot(turns: 1))
    let longText = String(repeating: "a very long streaming sentence.\n", count: 1_000)
    _ = model.apply(
        stressEventFrame(messageUpdateEvent(longText), sequence: 5_001)
    )
    guard case let .assistant(streaming)? = model.items.last else {
        Issue.record("expected a streaming assistant item")
        return
    }
    #expect(streaming.isStreaming)
    #expect(streaming.text.hasPrefix("… earlier streaming output elided"))
    #expect(streaming.text.count <= ConversationLimits.maxStreamingTextLength + 100)

    // The finished message carries the complete text.
    _ = model.apply(
        stressEventFrame(
            [
                "type": .string("message_end"),
                "message": .object([
                    "role": .string("assistant"),
                    "content": .array([.object(["type": .string("text"), "text": .string(longText)])]),
                ]),
            ],
            sequence: 5_002
        )
    )
    guard case let .assistant(final)? = model.items.last else {
        Issue.record("expected a finalized assistant item")
        return
    }
    #expect(!final.isStreaming)
    #expect(final.text == longText)
    #expect(!final.text.hasPrefix("… earlier streaming output elided"))
}

@Test func memoizedProjectionsTrackInPlaceRecordUpdates() throws {
    // The entry cache must follow in-place tool updates: after a tool result
    // changes a record's output, the projected entry reflects the new text.
    var model = ConversationModel(snapshot: stressSnapshot(turns: 800))
    _ = model.apply(
        stressEventFrame(
            [
                "type": .string("tool_execution_update"),
                "toolCallId": .string("tc-42"),
                "partialResult": .object([
                    "content": .array([.object(["type": .string("text"), "text": .string("fresh partial output")])]),
                ]),
            ],
            sequence: 5_001
        )
    )
    let found = model.items.contains { item in
        if case let .activityGroup(group) = item {
            return group.entries.contains { $0.detail.contains("fresh partial output") }
        }
        return false
    }
    #expect(found, "the in-place tool update must be visible in the projection")

    // And a later rebuild (another event) still shows it — the cached entry
    // for the updated record was invalidated, not served stale.
    _ = model.apply(stressEventFrame(messageUpdateEvent("more"), sequence: 5_002))
    let stillThere = model.items.contains { item in
        if case let .activityGroup(group) = item {
            return group.entries.contains { $0.detail.contains("fresh partial output") }
        }
        return false
    }
    #expect(stillThere, "the memoized projection must not serve a stale entry")
}

@Test func sessionClosedAfterThrottledDeltaClearsPendingRebuild() throws {
    // Issue #73: the session_closed path used to leave `streamingRebuildPending`
    // set after a throttled delta (it self-heals on the next flush, but a stale
    // flag keeps the view model's flush timer alive for a dead session).
    final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_000)
    }
    let clock = Clock()
    var model = ConversationModel(
        snapshot: stressSnapshot(turns: 1),
        clock: { clock.now }
    )
    // First delta renders; the next one, inside the render interval, is
    // throttled.
    _ = model.apply(stressEventFrame(messageUpdateEvent("delta one"), sequence: 5_001))
    clock.now = clock.now.addingTimeInterval(0.04)
    _ = model.apply(stressEventFrame(messageUpdateEvent("delta two"), sequence: 5_002))
    #expect(model.isStreamingRebuildPending)

    let closed = DaemonEventFrame(
        type: "session_closed",
        value: .object([
            "type": .string("session_closed"),
            "activeSessionId": .string("fake-stress-1"),
            "reason": .string("killed"),
        ])
    )
    let closedApplied = model.apply(closed)
    #expect(closedApplied)
    #expect(!model.isWorking)
    // The pending re-projection is cleared with the stream, so a later flush
    // is a no-op and does not bump the render revision.
    #expect(!model.isStreamingRebuildPending)
    let revision = model.itemsRevision
    let flushed = model.flushPendingStreamingUpdate()
    #expect(!flushed)
    #expect(model.itemsRevision == revision)
    guard case let .assistant(final)? = model.items.last else {
        Issue.record("expected a finalized assistant item")
        return
    }
    #expect(!final.isStreaming)
}

@Test func repeatedToolExecutionUpdateWithIdenticalOutputReportsNoChange() throws {
    // Issue #73: a repeated `tool_execution_update` whose output did not
    // change reported a change, rebuilding items and bumping the render
    // revision for a frame with no visible difference.
    var model = ConversationModel(snapshot: stressSnapshot(turns: 800))
    let partial: [String: JSONValue] = [
        "type": .string("tool_execution_update"),
        "toolCallId": .string("tc-42"),
        "partialResult": .object([
            "content": .array([
                .object(["type": .string("text"), "text": .string("same partial output every time")])
            ]),
        ]),
    ]
    let baseline = model.itemsRevision

    // The first update flips the record to running: a real change.
    let firstApplied = model.apply(stressEventFrame(partial, sequence: 5_001))
    #expect(firstApplied)
    #expect(model.itemsRevision == baseline + 1)

    // The identical repeat changes nothing visible: no rebuild, no bump.
    let repeatApplied = model.apply(stressEventFrame(partial, sequence: 5_002))
    #expect(!repeatApplied)
    #expect(model.itemsRevision == baseline + 1)

    // A genuinely different output still applies.
    var changed = partial
    changed["partialResult"] = .object([
        "content": .array([
            .object(["type": .string("text"), "text": .string("a different partial output")])
        ]),
    ])
    let changedApplied = model.apply(stressEventFrame(changed, sequence: 5_003))
    #expect(changedApplied)
    #expect(model.itemsRevision == baseline + 2)
}
