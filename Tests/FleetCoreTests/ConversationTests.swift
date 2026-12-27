import Foundation
import Testing
@testable import FleetCore

#if canImport(Darwin)
import Darwin
#endif

// Unit tests for ConversationModel against fake snapshots, fake events, and a fake
// Unix-socket daemon (requirements/system/conversation-model.md).

private func json(_ raw: String) throws -> JSONValue {
    try JSONValue.fromString(raw)
}

private func makeSnapshot(
    sessionId: String = "fake-session-1",
    header: JSONValue = .object(["state": .object(["status": .string("idle")])]),
    messages: [JSONValue] = [],
    lastEventSequence: UInt64? = 1,
    lastEventGeneration: String? = "g1"
) -> DaemonSnapshot {
    DaemonSnapshot(
        activeSessionId: sessionId,
        sessionFile: "/tmp/\(sessionId).jsonl",
        snapshot: header,
        messages: messages,
        lastEventSequence: lastEventSequence,
        lastEventGeneration: lastEventGeneration,
        chunkCount: 1
    )
}

private func sessionEventFrame(
    sessionId: String = "fake-session-1",
    sequence: UInt64? = nil,
    generation: String? = "g1",
    emittedAt: String? = nil,
    event: JSONValue
) -> DaemonEventFrame {
    var payload: [String: JSONValue] = [
        "type": .string("session_event"),
        "activeSessionId": .string(sessionId),
        "event": event,
    ]
    if let sequence {
        var meta: [String: JSONValue] = ["sequence": .int(Int64(sequence))]
        if let generation {
            meta["cursor"] = .object([
                "generation": .string(generation),
                "sequence": .int(Int64(sequence)),
            ])
        }
        if let emittedAt {
            meta["emittedAt"] = .string(emittedAt)
        }
        payload["meta"] = .object(meta)
    }
    return DaemonEventFrame(type: "session_event", value: .object(payload))
}

/// One `message_end` event for an assistant message, with the optional event
/// timestamp issue #116 reads as the turn's end.
private func assistantMessageEndEvent(message: JSONValue, eventTimestamp: String?) -> JSONValue {
    var fields: [String: JSONValue] = [
        "type": .string("message_end"),
        "message": message,
    ]
    if let eventTimestamp {
        fields["timestamp"] = .string(eventTimestamp)
    }
    return .object(fields)
}

/// A model after one assistant `message_end` was applied live (no preceding
/// `message_start`): `1767225600000` epoch ms is `2026-01-01T00:00:00Z`.
private func modelAfterAssistantMessageEnd(
    message: JSONValue,
    eventTimestamp: String? = nil,
    emittedAt: String? = nil
) -> ConversationModel {
    var model = ConversationModel(snapshot: makeSnapshot(messages: [], lastEventSequence: 0))
    _ = model.apply(
        sessionEventFrame(
            sequence: 1,
            emittedAt: emittedAt,
            event: assistantMessageEndEvent(message: message, eventTimestamp: eventTimestamp)
        )
    )
    return model
}

/// The first `.thinking` entry of a model's items, if any.
private func firstThinkingEntry(of model: ConversationModel) -> ActivityEntry? {
    for item in model.items {
        if case let .activityGroup(group) = item {
            for entry in group.entries where entry.kind == .thinking {
                return entry
            }
        }
    }
    return nil
}

@Test func firstUserMessageCollapsesToStartPromptAndLaterOnesStayUserBubbles() throws {
    let snapshot = makeSnapshot(
        messages: [
            try json(#"{"role":"user","content":"You are fake bot alpha.","timestamp":"2026-01-01T00:00:00Z"}"#),
            try json(#"{"role":"assistant","content":[{"type":"text","text":"Ready."}],"timestamp":"2026-01-01T00:00:05Z"}"#),
            try json(#"{"role":"user","content":[{"type":"text","text":"Check status"}],"timestamp":1767225610000}"#),
            try json(#"{"role":"user","content":[{"type":"image","data":"AAAA","mimeType":"image/png"}]}"#),
        ]
    )

    let model = ConversationModel(snapshot: snapshot)
    #expect(!model.isWorking)
    #expect(model.items.count == 4)

    guard case let .startPrompt(start) = model.items[0] else {
        Issue.record("expected startPrompt as first item")
        return
    }
    #expect(start.text == "You are fake bot alpha.")
    #expect(start.timestamp != nil)

    guard case let .assistant(reply) = model.items[1] else {
        Issue.record("expected assistant item")
        return
    }
    #expect(reply.text == "Ready.")
    #expect(!reply.isStreaming)
    #expect(reply.blocks == [.paragraph("Ready.")])
    #expect(model.lastAssistantReplyAt == reply.timestamp)

    guard case let .user(second) = model.items[2] else {
        Issue.record("expected normal user bubble for second user message")
        return
    }
    #expect(second.text == "Check status")
    #expect(second.timestamp != nil)

    guard case let .user(imageOnly) = model.items[3] else {
        Issue.record("expected [image] placeholder for image-only user message")
        return
    }
    #expect(imageOnly.text == "[image]")
}

@Test func assistantTextParsesMarkdownBlocks() throws {
    let markdown = "# Status\n\nAll **systems** ok.\n\n- item one\n- item two\n\n```bash\necho ok\n```"
    let snapshot = makeSnapshot(
        messages: [
            .object([
                "role": .string("assistant"),
                "content": .array([
                    .object(["type": .string("text"), "text": .string(markdown)])
                ]),
            ])
        ]
    )

    let model = ConversationModel(snapshot: snapshot)
    guard case let .assistant(msg) = model.items.first else {
        Issue.record("expected assistant item")
        return
    }
    #expect(
        msg.blocks == [
            .heading(level: 1, text: "Status"),
            .paragraph("All **systems** ok."),
            .bulletList([MarkdownBulletItem(text: "item one"), MarkdownBulletItem(text: "item two")]),
            .codeBlock(language: "bash", code: "echo ok"),
        ]
    )
}

@Test func nonChatActivityBetweenVisibleMessagesGroupsIntoCollapsedLine() throws {
    let snapshot = makeSnapshot(
        messages: [
            try json(#"{"role":"user","content":"Start prompt"}"#),
            try json(#"{"role":"user","content":"Run checks"}"#),
            // Hidden bookkeeping custom message must be skipped completely.
            try json(#"{"role":"custom","customType":"harness_digest","content":"[harness-digest]\nsecret","display":false}"#),
            try json(#"{"role":"user","content":"[harness-digest]\nhidden"}"#),
            // Assistant turn with thinking + two tool calls.
            try json(#"""
            {
              "role": "assistant",
              "content": [
                {"type": "thinking", "thinking": "Inspect workspace first."},
                {"type": "toolCall", "id": "tc-1", "name": "bash", "arguments": {"command": "ls -la"}},
                {"type": "toolCall", "id": "tc-2", "name": "python_repl", "arguments": {"code": "print(42)"}}
              ],
              "timestamp": 1767225600000
            }
            """#),
            // Matching tool results pair with tc-1 and tc-2 (no extra tool count).
            try json(#"{"role":"toolResult","toolCallId":"tc-1","toolName":"bash","content":[{"type":"text","text":"README.md"}],"isError":false,"timestamp":1767225602000}"#),
            try json(#"{"role":"toolResult","toolCallId":"tc-2","toolName":"python_repl","content":[{"type":"text","text":"42"}],"isError":false,"timestamp":1767225603000}"#),
            // Subagent reply, peer agent message, and heartbeat between the same visible messages.
            try json(#"{"role":"custom","customType":"agent_message","display":true,"content":"[agent-message from child worker]\nWorker done.","details":{"senderRole":"child"}}"#),
            try json(#"{"role":"custom","customType":"agent_message","display":true,"content":"[agent-message from sibling bot-beta]\nHeads up.","details":{"senderRole":"sibling"}}"#),
            try json(#"{"role":"custom","customType":"heartbeat_prompt","display":true,"content":"Check queue status"}"#),
            try json(#"{"role":"user","content":"[fleet] from: bot-beta\nRelay ping"}"#),
            // Visible assistant text closes the group.
            try json(#"{"role":"assistant","content":[{"type":"text","text":"All checks passed."}]}"#),
            // Orphan tool result after the assistant text forms a new group.
            try json(#"{"role":"toolResult","toolCallId":"tc-orphan","toolName":"read","content":[{"type":"text","text":"orphan output"}],"isError":true}"#),
        ]
    )

    let model = ConversationModel(snapshot: snapshot)
    #expect(model.items.count == 5)
    guard case .startPrompt = model.items[0],
        case .user = model.items[1],
        case let .activityGroup(group) = model.items[2],
        case let .assistant(reply) = model.items[3],
        case let .activityGroup(trailing) = model.items[4]
    else {
        Issue.record("unexpected item layout: \(model.items)")
        return
    }

    #expect(reply.text == "All checks passed.")
    // 1 thinking + 2 paired tool calls + 1 subagent reply + 2 agent messages + 1 heartbeat = 7 entries.
    #expect(group.entries.count == 7)
    #expect(group.toolCount == 2)
    #expect(group.summary == "ran 2 tools · 1 subagent reply · 2 agent messages · 1 heartbeat · thinking")
    #expect(group.duration == nil) // These calls have only message timestamps.

    let bashEntry = group.entries[1]
    #expect(bashEntry.kind == .toolCall(name: "bash"))
    #expect(bashEntry.title == "bash: ls -la")
    #expect(bashEntry.detail.contains("ls -la"))
    #expect(bashEntry.detail.contains("README.md"))
    #expect(!bashEntry.isError)

    #expect(trailing.toolCount == 1)
    #expect(trailing.summary == "ran 1 tool")
    #expect(trailing.entries[0].isError)
    #expect(trailing.entries[0].detail == "orphan output")
}

@Test func activityDetailTruncatesLongContentToSaneLength() throws {
    let longOutput = String(repeating: "x", count: 250)
    let snapshot = makeSnapshot(
        messages: [
            try json(#"{"role":"assistant","content":[{"type":"toolCall","id":"tc-big","name":"bash","arguments":{"command":"cat big.log"}}]}"#),
            .object([
                "role": .string("toolResult"),
                "toolCallId": .string("tc-big"),
                "toolName": .string("bash"),
                "content": .array([.object(["type": .string("text"), "text": .string(longOutput)])]),
                "isError": .bool(false),
            ]),
        ]
    )

    let model = ConversationModel(snapshot: snapshot, maxActivityDetailLength: 100)
    guard case let .activityGroup(group) = model.items.first,
        let entry = group.entries.first
    else {
        Issue.record("expected activity group")
        return
    }
    #expect(entry.isTruncated)
    #expect(entry.detail.hasSuffix("\n… (truncated)"))
    #expect(entry.detail.count < longOutput.count)
}

@Test func compactionPreservesPreCompactionHistoryAndShowsDivider() throws {
    let snapshot = makeSnapshot(
        messages: [
            try json(#"{"role":"user","content":"Start prompt"}"#),
            try json(#"{"role":"assistant","content":[{"type":"text","text":"Before compaction."}]}"#),
            try json(#"{"role":"compactionSummary","summary":"Earlier summary","tokensBefore":157000,"timestamp":1767225700000}"#),
            try json(#"{"role":"user","content":"After compaction question"}"#),
            try json(#"{"role":"assistant","content":[{"type":"text","text":"After compaction reply."}]}"#),
        ],
        lastEventSequence: 5
    )

    var model = ConversationModel(snapshot: snapshot)
    #expect(model.items.count == 5)
    guard case let .compaction(divider) = model.items[2] else {
        Issue.record("expected compaction divider at index 2")
        return
    }
    #expect(divider.label == "context compacted")
    #expect(divider.tokensBefore == 157_000)
    #expect(divider.summary == "Earlier summary")

    // Live compaction_end on success appends another divider.
    let liveCompaction = sessionEventFrame(
        sequence: 6,
        event: try json(#"{"type":"compaction_end","reason":"threshold","result":{"summary":"Second summary","tokensBefore":180000},"aborted":false}"#)
    )
    let compactionApplied = model.apply(liveCompaction)
    #expect(compactionApplied)
    guard case let .compaction(secondDivider) = model.items.last else {
        Issue.record("expected live compaction divider")
        return
    }
    #expect(secondDivider.label == "context compacted")
    #expect(secondDivider.tokensBefore == 180_000)

    // Skipped or aborted compaction_end does NOT append a divider.
    let skipped = sessionEventFrame(
        sequence: 7,
        event: try json(#"{"type":"compaction_end","reason":"manual","result":null,"aborted":false,"errorMessage":"Nothing to compact","errorSeverity":"warning"}"#)
    )
    let skippedApplied = model.apply(skipped)
    #expect(!skippedApplied)
    let aborted = sessionEventFrame(
        sequence: 8,
        event: try json(#"{"type":"compaction_end","reason":"manual","result":null,"aborted":true}"#)
    )
    let abortedApplied = model.apply(aborted)
    #expect(!abortedApplied)
    #expect(model.items.count == 6)
}

@Test func failedAndAbortedAssistantTurnsProduceErrorItems() throws {
    let snapshot = makeSnapshot(
        messages: [
            try json(#"{"role":"user","content":"Start prompt"}"#),
            try json(#"{"role":"assistant","content":[{"type":"text","text":"Partial output"}],"stopReason":"error","errorMessage":"Provider timeout"}"#),
            try json(#"{"role":"assistant","content":[],"stopReason":"aborted","errorMessage":"Request was aborted"}"#),
        ],
        lastEventSequence: 3
    )

    var model = ConversationModel(snapshot: snapshot)
    #expect(model.items.count == 4)

    guard case let .assistant(partial) = model.items[1],
        case let .error(providerErr) = model.items[2],
        case let .error(abortedErr) = model.items[3]
    else {
        Issue.record("expected partial assistant + 2 errors, got \(model.items)")
        return
    }
    #expect(partial.text == "Partial output")
    #expect(providerErr.message == "Provider timeout")
    #expect(!providerErr.isAborted)
    #expect(abortedErr.message == "Operation aborted")
    #expect(abortedErr.isAborted)

    // Live turn_end error after message_end with same error does not duplicate.
    let msgEnd = sessionEventFrame(
        sequence: 4,
        event: try json(#"{"type":"message_end","message":{"role":"assistant","content":[],"stopReason":"error","errorMessage":"Rate limit"}}"#)
    )
    let msgEndApplied = model.apply(msgEnd)
    #expect(msgEndApplied)
    let turnEndDup = sessionEventFrame(
        sequence: 5,
        event: try json(#"{"type":"turn_end","error":"Rate limit"}"#)
    )
    let turnEndDupApplied = model.apply(turnEndDup)
    #expect(!turnEndDupApplied)

    // Live turn_end error with a new error message appends an error item.
    let turnEndNew = sessionEventFrame(
        sequence: 6,
        event: try json(#"{"type":"turn_end","error":"Stream disconnected"}"#)
    )
    let turnEndNewApplied = model.apply(turnEndNew)
    #expect(turnEndNewApplied)
    guard case let .error(lastErr) = model.items.last else {
        Issue.record("expected error item from turn_end")
        return
    }
    #expect(lastErr.message == "Stream disconnected")
}

@Test func streamingAssistantDeltasReplaceInProgressMessageInPlace() throws {
    var model = ConversationModel(snapshot: makeSnapshot(messages: [], lastEventSequence: 0))

    // First user message arriving live still collapses as startPrompt.
    let userStart = sessionEventFrame(
        sequence: 1,
        event: try json(#"{"type":"message_start","message":{"role":"user","content":"Boot prompt"}}"#)
    )
    let userEnd = sessionEventFrame(
        sequence: 2,
        event: try json(#"{"type":"message_end","message":{"role":"user","content":"Boot prompt"}}"#)
    )
    let userStartApplied = model.apply(userStart)
    let userEndApplied = model.apply(userEnd) // message_end twin does not duplicate
    #expect(userStartApplied)
    #expect(!userEndApplied)
    #expect(model.items.count == 1)

    // Turn begins and streams assistant deltas.
    let agentStarted = model.apply(sessionEventFrame(sequence: 3, event: try json(#"{"type":"agent_start"}"#)))
    #expect(agentStarted)
    #expect(model.isWorking)

    _ = model.apply(sessionEventFrame(
        sequence: 4,
        event: try json(#"{"type":"message_start","message":{"role":"assistant","content":[]}}"#)
    ))
    let delta1Applied = model.apply(sessionEventFrame(
        sequence: 5,
        event: try json(#"{"type":"message_update","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Thinking..."},{"type":"text","text":"Hel"}]}}"#)
    ))
    #expect(delta1Applied)
    #expect(model.items.count == 3)
    guard case let .assistant(delta1) = model.items[2] else {
        Issue.record("expected streaming assistant item")
        return
    }
    #expect(delta1.isStreaming)
    #expect(delta1.text == "Hel")
    let stableId = delta1.id

    // Second delta replaces the same in-progress message and skips nameless placeholder toolCall.
    let delta2Applied = model.apply(sessionEventFrame(
        sequence: 6,
        event: try json(#"{"type":"message_update","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Thinking done."},{"type":"text","text":"Hello **world**"},{"type":"toolCall","id":"tc-live","name":"","arguments":{}}]}}"#)
    ))
    #expect(delta2Applied)
    // The streaming render throttle may have deferred this delta (issue #71);
    // the scheduled flush renders the newest partial.
    _ = model.flushPendingStreamingUpdate()
    #expect(model.items.count == 3)
    guard case let .activityGroup(thinkGroup) = model.items[1],
        case let .assistant(delta2) = model.items[2]
    else {
        Issue.record("expected updated thinking + assistant")
        return
    }
    #expect(thinkGroup.entries.count == 1)
    #expect(thinkGroup.entries[0].detail == "Thinking done.")
    #expect(delta2.id == stableId)
    #expect(delta2.isStreaming)
    #expect(delta2.text == "Hello **world**")

    // message_end finalizes the SAME assistant item without duplicating it.
    let finalApplied = model.apply(sessionEventFrame(
        sequence: 7,
        event: try json(#"{"type":"message_end","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Thinking done."},{"type":"text","text":"Hello **world**!"},{"type":"toolCall","id":"tc-live","name":"bash","arguments":{"command":"pwd"}}],"stopReason":"toolUse"}}"#)
    ))
    #expect(finalApplied)
    #expect(model.items.count == 4)
    guard case let .assistant(finalMsg) = model.items[2],
        case let .activityGroup(toolGroup) = model.items[3]
    else {
        Issue.record("expected finalized assistant + tool group")
        return
    }
    #expect(finalMsg.id == stableId)
    #expect(!finalMsg.isStreaming)
    #expect(finalMsg.text == "Hello **world**!")
    #expect(toolGroup.toolCount == 1)
    let toolGroupId = toolGroup.id

    // Live tool execution updates the paired entry in place.
    let toolStartApplied = model.apply(sessionEventFrame(
        sequence: 8,
        event: try json(#"{"type":"tool_execution_start","toolCallId":"tc-live","toolName":"bash","args":{"command":"pwd"}}"#)
    ))
    let toolUpdateApplied = model.apply(sessionEventFrame(
        sequence: 9,
        event: try json(#"{"type":"tool_execution_update","toolCallId":"tc-live","partialResult":{"content":[{"type":"text","text":"/tmp"}]}}"#)
    ))
    let toolEndApplied = model.apply(sessionEventFrame(
        sequence: 10,
        event: try json(#"{"type":"tool_execution_end","toolCallId":"tc-live","toolName":"bash","result":{"content":[{"type":"text","text":"/tmp/demo"}]},"isError":false}"#)
    ))
    #expect(toolStartApplied)
    #expect(toolUpdateApplied)
    #expect(toolEndApplied)
    // Follow-up toolResult message updates same entry without duplicating.
    _ = model.apply(sessionEventFrame(
        sequence: 11,
        event: try json(#"{"type":"message_start","message":{"role":"toolResult","toolCallId":"tc-live","toolName":"bash","content":[{"type":"text","text":"/tmp/demo"}],"isError":false}}"#)
    ))

    guard case let .activityGroup(settledGroup) = model.items[3] else {
        Issue.record("expected settled tool group")
        return
    }
    #expect(settledGroup.id == toolGroupId)
    #expect(settledGroup.entries.count == 1)
    #expect(!settledGroup.entries[0].isRunning)
    #expect(settledGroup.entries[0].detail.contains("/tmp/demo"))
    #expect(!settledGroup.entries[0].detail.contains("/tmp\n")) // partial was replaced

    let agentEnded = model.apply(sessionEventFrame(sequence: 12, event: try json(#"{"type":"agent_end"}"#)))
    #expect(agentEnded)
    #expect(!model.isWorking)
    #expect(model.resumeCursor == ResumeCursor(activeSessionId: "fake-session-1", generation: "g1", sequence: 12))
}

@Test func unknownTypesWrongSessionAndDuplicateSequencesAreSkipped() throws {
    let snapshot = makeSnapshot(
        sessionId: "fake-session-1",
        messages: [
            try json(#"{"role":"future_role","content":"ignored"}"#),
            try json(#"{"role":"assistant","content":[{"type":"future_block","value":1},{"type":"text","text":"Visible"}]}"#),
        ],
        lastEventSequence: 10,
        lastEventGeneration: "g1"
    )

    var model = ConversationModel(snapshot: snapshot)
    #expect(model.items.count == 1)

    // Unknown frame type.
    let unknownFrame = DaemonEventFrame(
        type: "future_daemon_frame",
        value: try json(#"{"type":"future_daemon_frame","activeSessionId":"fake-session-1"}"#)
    )
    let unknownFrameApplied = model.apply(unknownFrame)
    #expect(!unknownFrameApplied)

    // Unknown inner session_event type.
    let unknownInner = sessionEventFrame(
        sequence: 11,
        event: try json(#"{"type":"model_change","provider":"fake","modelId":"fake-1"}"#)
    )
    let unknownInnerApplied = model.apply(unknownInner)
    #expect(!unknownInnerApplied)
    #expect(model.lastEventSequence == 11)

    // Stale / duplicate sequence in the same generation is ignored.
    let staleEvent = sessionEventFrame(
        sequence: 10,
        generation: "g1",
        event: try json(#"{"type":"message_start","message":{"role":"user","content":"Stale duplicate"}}"#)
    )
    let staleApplied = model.apply(staleEvent)
    #expect(!staleApplied)
    #expect(model.items.count == 1)

    // Event for another session is ignored.
    let otherSession = sessionEventFrame(
        sessionId: "fake-session-other",
        sequence: 12,
        event: try json(#"{"type":"message_start","message":{"role":"user","content":"Wrong bot"}}"#)
    )
    let otherSessionApplied = model.apply(otherSession)
    #expect(!otherSessionApplied)
    #expect(model.items.count == 1)

    // New worker generation resets sequence numbering cleanly.
    let newGen = sessionEventFrame(
        sequence: 1,
        generation: "g2",
        event: try json(#"{"type":"message_start","message":{"role":"user","content":"After worker restart"}}"#)
    )
    let newGenApplied = model.apply(newGen)
    #expect(newGenApplied)
    #expect(model.items.count == 2)
    #expect(model.resumeCursor == ResumeCursor(activeSessionId: "fake-session-1", generation: "g2", sequence: 1))

    // session_closed finalizes streaming and clears isWorking.
    _ = model.apply(sessionEventFrame(
        sequence: 2,
        generation: "g2",
        event: try json(#"{"type":"message_update","message":{"role":"assistant","content":[{"type":"text","text":"In flight"}]}}"#)
    ))
    #expect(model.isWorking)
    let closedFrame = DaemonEventFrame(
        type: "session_closed",
        value: try json(#"{"type":"session_closed","activeSessionId":"fake-session-1","reason":"killed"}"#)
    )
    let closedApplied = model.apply(closedFrame)
    #expect(closedApplied)
    #expect(!model.isWorking)
    if case let .assistant(msg) = model.items.last {
        #expect(!msg.isStreaming)
    } else {
        Issue.record("expected finalized assistant message on session_closed")
    }
}

/// Minimal fake Unix-socket daemon that serves an attach snapshot plus live
/// streaming events so we can verify `DaemonClient` -> `ConversationModel` end
/// to end. Socket-server lifecycle (unique path, accept-once, idempotent
/// single-closer stop) comes from `FakeSocketDaemon`.
final class FakeConversationDaemon: FakeSocketDaemon {
    init() throws {
        try super.init(pathPrefix: "pf-conv")
    }

    override func helloLine() -> String {
        #"{"type":"daemon_hello","protocol":{"name":"prime-agent.daemon","version":7},"serverCapabilities":["chunked_snapshot"]}"# + "\n"
    }

    override func handle(line: String, fd: Int32) {
        guard let data = line.data(using: .utf8),
            let envelope = try? JSONDecoder().decode(JSONValue.self, from: data),
            let id = envelope["id"]?.stringValue,
            let type = envelope["command"]?["type"]?.stringValue
        else { return }

        if type == "attach" {
            let frames = [
                #"{"type":"response","id":"\#(id)","command":"attach","success":true,"data":{"activeSessionId":"fake-bot-1","snapshot":{"state":{"status":"idle"}},"snapshotStream":{"id":"snap-1","messageCount":1,"targetChunkBytes":524288},"lastEventSequence":1,"lastEventCursor":{"generation":"g1","sequence":1}}}"#,
                #"{"type":"session_snapshot_begin","activeSessionId":"fake-bot-1","snapshotId":"snap-1","snapshot":{"state":{"status":"idle"}},"messageCount":1}"#,
                #"{"type":"session_snapshot_chunk","activeSessionId":"fake-bot-1","snapshotId":"snap-1","index":0,"messages":[{"role":"user","content":"Fake start prompt"}]}"#,
                #"{"type":"session_snapshot_end","activeSessionId":"fake-bot-1","snapshotId":"snap-1","chunkCount":1,"lastEventSequence":1,"lastEventCursor":{"generation":"g1","sequence":1}}"#,
                #"{"type":"session_event","activeSessionId":"fake-bot-1","event":{"type":"agent_start"},"meta":{"sequence":2,"cursor":{"generation":"g1","sequence":2}}}"#,
                #"{"type":"session_event","activeSessionId":"fake-bot-1","event":{"type":"message_update","message":{"role":"assistant","content":[{"type":"text","text":"Work"}]}},"meta":{"sequence":3,"cursor":{"generation":"g1","sequence":3}}}"#,
                #"{"type":"session_event","activeSessionId":"fake-bot-1","event":{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"Working complete.\n\n- done"}],"stopReason":"stop"}},"meta":{"sequence":4,"cursor":{"generation":"g1","sequence":4}}}"#,
                #"{"type":"session_event","activeSessionId":"fake-bot-1","event":{"type":"agent_end"},"meta":{"sequence":5,"cursor":{"generation":"g1","sequence":5}}}"#,
            ].joined(separator: "\n") + "\n"
            writeAll(fd, frames)
        } else {
            writeAll(fd, #"{"type":"response","id":"\#(id)","command":"\#(type)","success":true,"data":{}}"# + "\n")
        }
    }
}

@Test func conversationModelIntegratesWithDaemonClientOverFakeSocket() async throws {
    let server = try FakeConversationDaemon()
    defer { server.stop() }

    let lock = NSLock()
    var bufferedFrames: [DaemonEventFrame] = []

    let client = DaemonClient(socketPath: server.socketPath, clientId: "conv-test")
    try client.connect(timeout: 5) { frame in
        if frame.type == "session_event" {
            lock.withLock { bufferedFrames.append(frame) }
        }
    }
    defer { client.disconnect() }

    let snapshot = try await client.attach(activeSessionId: "fake-bot-1")

    let deadline = Date().addingTimeInterval(2)
    while Date() < deadline {
        if lock.withLock({ bufferedFrames.count >= 4 }) { break }
        try await Task.sleep(nanoseconds: 20_000_000)
    }

    var model = ConversationModel(snapshot: snapshot)
    for frame in lock.withLock({ bufferedFrames }) {
        model.apply(frame)
    }

    #expect(!model.isWorking)
    #expect(model.items.count == 2)
    guard case let .startPrompt(start) = model.items[0],
        case let .assistant(reply) = model.items[1]
    else {
        Issue.record("expected startPrompt + assistant, got \(model.items)")
        return
    }
    #expect(start.text == "Fake start prompt")
    #expect(!reply.isStreaming)
    #expect(reply.blocks == [.paragraph("Working complete."), .bulletList([MarkdownBulletItem(text: "done")])])
    #expect(model.resumeCursor == ResumeCursor(activeSessionId: "fake-bot-1", generation: "g1", sequence: 5))
}

@Test func snapshotWorkingStateBashExecutionAndReloadResetConversation() throws {
    let busySnapshot = makeSnapshot(
        sessionId: "fake-session-busy",
        header: try json(#"{"state":{"isStreaming":true},"summary":{"activity":"working"}}"#),
        messages: [
            try json(#"{"role":"user","content":"Start prompt"}"#),
            try json(#"{"role":"bashExecution","command":"false","output":"failed","exitCode":1,"cancelled":false,"truncated":false}"#),
        ],
        lastEventSequence: 4
    )

    var model = ConversationModel(snapshot: busySnapshot)
    #expect(model.isWorking)
    #expect(model.items.count == 2)
    guard case let .activityGroup(group) = model.items[1],
        let bashEntry = group.entries.first
    else {
        Issue.record("expected bashExecution activity entry")
        return
    }
    #expect(bashEntry.kind == .toolCall(name: "bash"))
    #expect(bashEntry.isError)
    #expect(bashEntry.detail.contains("false"))
    #expect(bashEntry.detail.contains("failed"))

    // message_update arriving without a prior message_start still streams and replaces in place.
    let update1 = model.apply(sessionEventFrame(
        sessionId: "fake-session-busy",
        sequence: 5,
        event: try json(#"{"type":"message_update","message":{"role":"assistant","content":[{"type":"text","text":"First"}]}}"#)
    ))
    let update2 = model.apply(sessionEventFrame(
        sessionId: "fake-session-busy",
        sequence: 6,
        event: try json(#"{"type":"message_update","message":{"role":"assistant","content":[{"type":"text","text":"First and second"}]}}"#)
    ))
    #expect(update1)
    #expect(update2)
    // The streaming render throttle may have deferred this delta (issue #71);
    // the scheduled flush renders the newest partial.
    _ = model.flushPendingStreamingUpdate()
    #expect(model.items.count == 3)
    guard case let .assistant(streaming) = model.items[2] else {
        Issue.record("expected streaming assistant item")
        return
    }
    #expect(streaming.isStreaming)
    #expect(streaming.text == "First and second")

    // Reloading a fresh snapshot resets previous session state cleanly.
    let fresh = makeSnapshot(
        sessionId: "fake-session-2",
        messages: [try json(#"{"role":"user","content":"Fresh bot start"}"#)],
        lastEventSequence: 1
    )
    model.load(snapshot: fresh)
    #expect(model.activeSessionId == "fake-session-2")
    #expect(!model.isWorking)
    #expect(model.items.count == 1)
    guard case let .startPrompt(freshStart) = model.items[0] else {
        Issue.record("expected fresh startPrompt after reload")
        return
    }
    #expect(freshStart.text == "Fresh bot start")
}

// MARK: - Review cleanup (issue #61)

@Test func toolResultMessageEndTwinDoesNotReapplyWithAnyCallId() throws {
    var model = ConversationModel(snapshot: makeSnapshot(messages: [], lastEventSequence: 0))

    // message_start applies the tool result once...
    let start = sessionEventFrame(
        sequence: 1,
        event: try json(#"{"type":"message_start","message":{"role":"toolResult","toolCallId":"tc-61a","toolName":"bash","content":[{"type":"text","text":"ok"}],"isError":false}}"#)
    )
    let startApplied = model.apply(start)
    #expect(startApplied)
    // ...and its message_end twin is not re-applied just because the call id
    // is present (issue #61): idempotent re-application was redundant work.
    let end = sessionEventFrame(
        sequence: 2,
        event: try json(#"{"type":"message_end","message":{"role":"toolResult","toolCallId":"tc-61a","toolName":"bash","content":[{"type":"text","text":"ok"}],"isError":false}}"#)
    )
    let endApplied = model.apply(end)
    #expect(!endApplied)
    guard case let .activityGroup(group) = model.items.last else {
        Issue.record("expected one tool activity entry")
        return
    }
    #expect(group.toolCount == 1)

    // A message_end without a preceding message_start is still applied.
    let orphanEnd = sessionEventFrame(
        sequence: 3,
        event: try json(#"{"type":"message_end","message":{"role":"toolResult","toolCallId":"tc-61b","toolName":"read","content":[{"type":"text","text":"data"}],"isError":false}}"#)
    )
    let orphanApplied = model.apply(orphanEnd)
    #expect(orphanApplied)
    // The orphan (no message_start) appends its own entry: two tools total.
    guard case let .activityGroup(settled) = model.items.last else {
        Issue.record("expected the orphan tool result entry")
        return
    }
    #expect(settled.toolCount == 2)
}

@Test func interleavedNonAssistantMessagesDoNotDuplicateOnTheirEnds() throws {
    var model = ConversationModel(snapshot: makeSnapshot(messages: [], lastEventSequence: 0))

    // A user message starts, then a custom message starts before the user
    // one ends: interleaved frames of different roles (issue #61 — a single
    // "last started role" slot used to make the earlier message_end re-apply
    // its message).
    _ = model.apply(sessionEventFrame(
        sequence: 1,
        event: try json(#"{"type":"message_start","message":{"role":"user","content":"Typed message"}}"#)
    ))
    _ = model.apply(sessionEventFrame(
        sequence: 2,
        event: try json(#"{"type":"message_start","message":{"role":"custom","customType":"agent_message","display":true,"content":"Notice one"}}"#)
    ))
    #expect(model.items.count == 2) // start prompt + one activity entry

    // Both ends arrive, in reverse order: neither re-applies its message.
    _ = model.apply(sessionEventFrame(
        sequence: 3,
        event: try json(#"{"type":"message_end","message":{"role":"custom","customType":"agent_message","display":true,"content":"Notice one"}}"#)
    ))
    _ = model.apply(sessionEventFrame(
        sequence: 4,
        event: try json(#"{"type":"message_end","message":{"role":"user","content":"Typed message"}}"#)
    ))
    #expect(model.items.count == 2)
    guard case let .activityGroup(group) = model.items[1] else {
        Issue.record("expected exactly one activity entry")
        return
    }
    #expect(group.entries.count == 1)
}

@Test func userMessagesLiterallyStartingWithNoticePrefixesStayBubbles() throws {
    let snapshot = makeSnapshot(messages: [
        try json(#"{"role":"user","content":"You are fake bot alpha."}"#),
        try json(#"{"role":"user","content":"[heartbeat] please summarize the queue"}"#),
        try json(#"{"role":"user","content":"[bash-done pid:1 exit:0] is my own note"}"#),
        try json(#"{"role":"user","content":"[agent-message from child] style header I typed"}"#),
        // The fleet relay is the one bracketed shape that really arrives with
        // role user, so it still collapses (docs/daemon-protocol.md).
        try json(#"{"role":"user","content":"[fleet] from: bot-beta\nRelay ping"}"#),
    ])
    let model = ConversationModel(snapshot: snapshot)

    // One start prompt + three user bubbles + one relay activity entry.
    #expect(model.items.count == 5)
    for (index, item) in model.items.enumerated() {
        if index == 4 {
            guard case .activityGroup = item else {
                Issue.record("expected the fleet relay to collapse")
                continue
            }
        } else if case .activityGroup = item {
            Issue.record("bracketed user text must not become activity (issue #61)")
        }
    }
}

@Test func terminalNoticeWithoutChildIdRendersAsCollapsedSubagentEvent() throws {
    let snapshot = makeSnapshot(messages: [
        try json(#"{"role":"user","content":"Start prompt"}"#),
        try json(#"""
        {"role":"custom","customType":"rlm_child_terminal_notice","display":true,
         "content":"child exited","details":{"kind":"completed","sessionName":"nameless-worker"}}
        """#),
    ])
    let model = ConversationModel(snapshot: snapshot)

    // Without details.childId the notice cannot anchor a spawn line, but it
    // still renders as a collapsed subagent event instead of nothing (issue #61).
    #expect(model.items.count == 2)
    guard case let .activityGroup(group) = model.items[1] else {
        Issue.record("expected a collapsed activity entry for the notice")
        return
    }
    #expect(group.entries.count == 1)
    #expect(group.entries[0].kind == .subagentReply)
}

// MARK: - Thinking durations (issue #116)

@Test func thinkingEntryCarriesAssistantTurnDurationFromMessageEnd() throws {
    var model = ConversationModel(snapshot: makeSnapshot(messages: [], lastEventSequence: 0))

    // Live turn: start, a streaming delta, then message_end with the event's
    // own timestamp as the turn's end.
    _ = model.apply(sessionEventFrame(
        sequence: 1,
        event: try json(#"{"type":"message_start","message":{"role":"assistant","content":[],"timestamp":1767225600000}}"#)
    ))
    _ = model.apply(sessionEventFrame(
        sequence: 2,
        event: try json(#"{"type":"message_update","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Weighing options."},{"type":"text","text":"Ans"}],"timestamp":1767225600000}}"#)
    ))
    // While streaming the turn has not ended: no duration yet.
    #expect(firstThinkingEntry(of: model)?.duration == nil)

    let endApplied = model.apply(sessionEventFrame(
        sequence: 3,
        event: assistantMessageEndEvent(
            message: try json(#"{"role":"assistant","content":[{"type":"thinking","thinking":"Weighing options."},{"type":"text","text":"Answer."}],"timestamp":1767225600000}"#),
            eventTimestamp: "2026-01-01T00:00:16.400Z"
        )
    ))
    #expect(endApplied)

    guard let entry = firstThinkingEntry(of: model), let duration = entry.duration else {
        Issue.record("expected the finalized thinking entry to carry the turn duration")
        return
    }
    #expect(abs(duration - 16.4) < 0.001)
    guard case let .activityGroup(group) = model.items.first else {
        Issue.record("expected the thinking activity group")
        return
    }
    #expect(group.thinkingDuration != nil)
    #expect(group.toolDuration == nil)
    #expect(group.summary == "thinking")
    #expect(group.summaryWithDurations == "thinking 16s")
}

@Test func thinkingDurationFallsBackToFrameEmittedAt() throws {
    // The daemon's live frames carry no event `timestamp`; the frame's
    // `meta.emittedAt` delivery time closes the turn instead.
    let model = try modelAfterAssistantMessageEnd(
        message: try json(#"{"role":"assistant","content":[{"type":"thinking","thinking":"Planning."}],"timestamp":1767225600000}"#),
        emittedAt: "2026-01-01T00:00:09Z"
    )
    guard let duration = firstThinkingEntry(of: model)?.duration else {
        Issue.record("expected a thinking duration from meta.emittedAt")
        return
    }
    #expect(abs(duration - 9.0) < 0.001)
}

@Test func multipleThinkingBlocksAssignTurnDurationOnlyToTheFirst() throws {
    let model = try modelAfterAssistantMessageEnd(
        message: try json(#"{"role":"assistant","content":[{"type":"thinking","thinking":"First pass."},{"type":"thinking","thinking":"Second pass."},{"type":"text","text":"Done."}],"timestamp":1767225600000}"#),
        eventTimestamp: "2026-01-01T00:00:21Z"
    )
    guard case let .activityGroup(group) = model.items.first else {
        Issue.record("expected the thinking activity group")
        return
    }
    #expect(group.entries.count == 2)
    #expect(abs((group.entries[0].duration ?? 0) - 21.0) < 0.001)
    #expect(group.entries[1].duration == nil)
    // The group total counts the turn once, not once per thinking block.
    #expect(abs((group.thinkingDuration ?? 0) - 21.0) < 0.001)
    #expect(group.summaryWithDurations == "thinking 21s")
}

@Test func thinkingDurationOmittedWhenTimestampsMissingOrNotPositive() throws {
    let message = try json(#"{"role":"assistant","content":[{"type":"thinking","thinking":"Hmm."},{"type":"text","text":"Hi."}],"timestamp":1767225600000}"#)

    // No end timestamp on the event or the frame.
    var model = try modelAfterAssistantMessageEnd(message: message, eventTimestamp: nil)
    #expect(firstThinkingEntry(of: model)?.duration == nil)

    // End exactly at start: the difference is not positive.
    model = try modelAfterAssistantMessageEnd(message: message, eventTimestamp: "2026-01-01T00:00:00Z")
    #expect(firstThinkingEntry(of: model)?.duration == nil)

    // End before start (clock skew): ignored.
    model = try modelAfterAssistantMessageEnd(message: message, eventTimestamp: "2025-12-31T23:59:50Z")
    #expect(firstThinkingEntry(of: model)?.duration == nil)

    // No start timestamp on the message: nothing to difference.
    let noStartMessage = try json(#"{"role":"assistant","content":[{"type":"thinking","thinking":"Hmm."},{"type":"text","text":"Hi."}]}"#)
    model = try modelAfterAssistantMessageEnd(message: noStartMessage, eventTimestamp: "2026-01-01T00:00:05Z")
    #expect(firstThinkingEntry(of: model)?.duration == nil)

    // Persisted history (snapshot) carries no finalizing timestamp either:
    // durations stay nil there (issue #116 acceptance criterion 3).
    let historyModel = ConversationModel(snapshot: makeSnapshot(messages: [message]))
    #expect(firstThinkingEntry(of: historyModel)?.duration == nil)
    guard case let .activityGroup(historyGroup) = historyModel.items.first else {
        Issue.record("expected the history thinking group")
        return
    }
    #expect(historyGroup.summaryWithDurations == "thinking")
}

private func fakeHistoryAssistant(
    callId: String = "fake-call-1",
    name: String = "python_repl",
    timestampField: String = #", "timestamp": 1767225600000"#
) throws -> JSONValue {
    try json(#"""
    {
      "role": "assistant",
      "content": [
        {"type": "thinking", "thinking": "Fake reasoning."},
        {"type": "toolCall", "id": "\#(callId)", "name": "\#(name)", "arguments": {}}
      ]\#(timestampField)
    }
    """#)
}

private func fakeHistoryToolResult(
    callId: String = "fake-call-1",
    toolName: String = "python_repl",
    details: String = #"{"status":"ok","kernelRestarted":false,"durationMs":200}"#,
    timestampField: String = #", "timestamp": 1767225660200"#,
    isError: Bool = false,
    text: String = "Fake result."
) throws -> JSONValue {
    try json(#"""
    {
      "role": "toolResult", "toolCallId": "\#(callId)", "toolName": "\#(toolName)",
      "content": [{"type": "text", "text": "\#(text)"}], "isError": \#(isError),
      "details": \#(details)\#(timestampField)
    }
    """#)
}

private func firstActivityGroup(of model: ConversationModel) throws -> ActivityGroup {
    let groups = model.items.compactMap { item -> ActivityGroup? in
        if case let .activityGroup(group) = item { return group }
        return nil
    }
    return try #require(groups.first)
}

@Test func historyUsesMeasuredKernelTimeNotAssistantSpan() throws {
    let assistant = try fakeHistoryAssistant()
    let result = try fakeHistoryToolResult()
    let model = ConversationModel(snapshot: makeSnapshot(messages: [assistant, result]))
    let group = try firstActivityGroup(of: model)
    #expect(group.toolCount == 1)
    #expect(group.entries.count == 2)
    let tool = group.entries[1]
    #expect(tool.toolCallId == "fake-call-1")
    #expect(tool.kind == .toolCall(name: "python_repl"))
    #expect(tool.detail.contains("Fake result."))
    #expect(tool.timestamp == Date(timeIntervalSince1970: 1_767_225_600))
    #expect(tool.duration == 0.2)
    #expect(ActivityTraceAccessibility.entryLabel(for: tool).hasSuffix(", <1s"))
    #expect(group.entries[0].duration == nil)
    #expect(group.thinkingDuration == nil)
    #expect(group.completeToolDuration == 0.2)
}

@Test(arguments: [
    ("ok", "0", 0.0),
    ("error", "86400000", 86_400.0),
    ("aborted", "200.0", 0.2),
])
func historyMeasuresValidKernelDetailsWithoutTimestamps(status: String, duration: String, seconds: Double) throws {
    let assistant = try fakeHistoryAssistant(timestampField: "")
    let result = try fakeHistoryToolResult(
        details: #"{"status":"\#(status)","kernelRestarted":true,"durationMs":\#(duration)}"#,
        timestampField: "",
        isError: status == "error"
    )
    let group = try firstActivityGroup(of: ConversationModel(snapshot: makeSnapshot(messages: [assistant, result])))
    let tool = try #require(group.entries.last)
    #expect(tool.kind == .toolCall(name: "python_repl"))
    #expect(tool.timestamp == nil)
    #expect(tool.duration == seconds)
    #expect(tool.isError == (status == "error"))
    if seconds == 0 {
        #expect(ActivityTraceAccessibility.entryLabel(for: tool).hasSuffix(", <1s"))
    }
}

@Test(arguments: ["-1", "0.5", "true", #""200""#, "86400001", "null"])
func historyRejectsInvalidKernelMilliseconds(_ duration: String) throws {
    let assistant = try fakeHistoryAssistant()
    let result = try fakeHistoryToolResult(
        details: #"{"status":"ok","kernelRestarted":false,"durationMs":\#(duration)}"#
    )
    let group = try firstActivityGroup(of: ConversationModel(snapshot: makeSnapshot(messages: [assistant, result])))
    #expect(group.toolCount == 1)
    #expect(group.toolDuration == nil)
    #expect(try #require(group.entries.last).detail.contains("Fake result."))
}

@Test(arguments: [
    #"{"status":"ok","kernelRestarted":false}"#,
    #"{"status":"ok","durationMs":200}"#,
    #"{"status":"ok","kernelRestarted":0,"durationMs":200}"#,
    #"{"kernelRestarted":false,"durationMs":200}"#,
    #"{"status":"unknown","kernelRestarted":false,"durationMs":200}"#,
])
func historyRejectsIncompleteOrUnrecognizedKernelDetails(_ details: String) throws {
    let assistant = try fakeHistoryAssistant()
    let result = try fakeHistoryToolResult(details: details)
    let group = try firstActivityGroup(of: ConversationModel(snapshot: makeSnapshot(messages: [assistant, result])))
    #expect(group.toolCount == 1)
    #expect(group.toolDuration == nil)
}

@Test(arguments: [
    ("bash", "bash"), ("bash", "python_repl"), ("python_repl", "bash"),
    ("", "python_repl"), ("python_repl", ""), ("Python_repl", "python_repl"),
])
func historyRequiresExactPythonNamesOnPairedRows(callName: String, resultName: String) throws {
    let assistant = try fakeHistoryAssistant(name: callName)
    let result = try fakeHistoryToolResult(toolName: resultName)
    let group = try firstActivityGroup(of: ConversationModel(snapshot: makeSnapshot(messages: [assistant, result])))
    #expect(group.toolCount == 1)
    let tool = try #require(group.entries.last)
    #expect(tool.kind == .toolCall(name: callName.isEmpty ? "tool" : callName))
    #expect(tool.duration == nil)
    #expect(tool.detail.contains("Fake result."))
}

@Test func historyTimesOnlyOwnRowForNamedOrphanResult() throws {
    let assistant = try fakeHistoryAssistant()
    let orphan = try fakeHistoryToolResult(callId: "fake-orphan")
    let noId = try fakeHistoryToolResult(callId: "")
    let group = try firstActivityGroup(of: ConversationModel(snapshot: makeSnapshot(messages: [assistant, orphan, noId])))
    #expect(group.toolCount == 3)
    let tools = Dictionary(uniqueKeysWithValues: group.entries.compactMap { entry -> (String, ActivityEntry)? in
        guard case .toolCall = entry.kind else { return nil }
        return (entry.toolCallId ?? "", entry)
    })
    #expect(try #require(tools["fake-call-1"]).duration == nil)
    #expect(try #require(tools["fake-orphan"]).duration == 0.2)
    #expect(try #require(tools["fake-orphan"]).timestamp == Date(timeIntervalSince1970: 1_767_225_660.2))
    #expect(try #require(tools[""]).duration == nil)
}

@Test(arguments: [
    #"{"role":"user","content":"Fake follow-up.","timestamp":1767225662000}"#,
    #"{"role":"assistant","content":[{"type":"text","text":"Fake reply."}],"timestamp":1767225602000}"#,
])
func historyDoesNotInferThinkingTimeFromFollowingMessages(_ later: String) throws {
    let assistant = try json(#"{"role":"assistant","timestamp":1767225600000,"content":[{"type":"thinking","thinking":"Fake reasoning."},{"type":"text","text":"Fake answer."}]}"#)
    let model = ConversationModel(snapshot: makeSnapshot(messages: [assistant, try json(later)]))
    #expect(try #require(firstThinkingEntry(of: model)).duration == nil)
}

@Test func historyGroupOmitsPartialToolSubtotalInCollapsedAndVoiceOverLabels() throws {
    let assistant = try fakeHistoryAssistant()
    let measured = try fakeHistoryToolResult()
    let unmeasured = try fakeHistoryToolResult(callId: "fake-other", toolName: "bash")
    let model = ConversationModel(snapshot: makeSnapshot(messages: [assistant, measured, unmeasured]))
    let group = try firstActivityGroup(of: model)
    #expect(group.toolCount == 2)
    #expect(group.entries.map(\.duration) == [nil, 0.2, nil])
    #expect(group.toolDuration == 0.2)
    #expect(group.duration == 0.2)
    #expect(group.completeToolDuration == nil)
    #expect(group.summary == "ran 2 tools · thinking")
    #expect(group.summaryWithDurations == group.summary)
    #expect(ActivityTraceAccessibility.groupLabel(for: group) == "Activity trace, ran 2 tools · thinking")
    #expect(ActivityTraceAccessibility.entryLabel(for: group.entries[1]).hasSuffix(", <1s"))

    let secondMeasured = try fakeHistoryToolResult(
        callId: "fake-other", details: #"{"status":"ok","kernelRestarted":false,"durationMs":1800}"#
    )
    let allTimedModel = ConversationModel(snapshot: makeSnapshot(messages: [assistant, measured, secondMeasured]))
    let allTimed = try firstActivityGroup(of: allTimedModel)
    #expect(allTimed.completeToolDuration == 2.0)
    #expect(allTimed.summaryWithDurations == "ran 2 tools 2s · thinking")
    #expect(ActivityTraceAccessibility.groupLabel(for: allTimed) == "Activity trace, ran 2 tools 2s · thinking")

    let allUnknown = try firstActivityGroup(of: ConversationModel(snapshot: makeSnapshot(messages: [assistant, unmeasured])))
    #expect(allUnknown.toolCount == 2)
    #expect(allUnknown.completeToolDuration == nil)
    #expect(allUnknown.summaryWithDurations == allUnknown.summary)
    #expect(ActivityTraceAccessibility.groupLabel(for: allUnknown) == "Activity trace, ran 2 tools · thinking")
}

@Test func historyMeasurementMatchesBetweenInlineAndIndexedChunkAttach() throws {
    let assistant = try fakeHistoryAssistant()
    let result = try fakeHistoryToolResult()
    var inlineAssembler = SnapshotAssembler(activeSessionId: "fake-session-1")
    var chunkAssembler = SnapshotAssembler(activeSessionId: "fake-session-1")
    let inline = inlineAssembler.applyAttachResponse(.object([
        "activeSessionId": .string("fake-session-1"),
        "snapshot": .object(["messages": .array([assistant, result])]),
    ]))
    let waiting = chunkAssembler.applyAttachResponse(try json(#"{"activeSessionId":"fake-session-1","snapshotStream":{"id":"fake-snapshot-1","messageCount":2}}"#))
    #expect(waiting == .waitingForStream)

    func frame(_ type: String, _ fields: [String: JSONValue]) -> DaemonEventFrame {
        let envelope: [String: JSONValue] = [
            "type": .string(type), "snapshotId": .string("fake-snapshot-1"), "activeSessionId": .string("fake-session-1"),
        ]
        return DaemonEventFrame(type: type, value: .object(envelope.merging(fields) { original, _ in original }))
    }
    _ = chunkAssembler.applyEvent(frame("session_snapshot_begin", ["snapshot": .object([:])]))
    _ = chunkAssembler.applyEvent(frame("session_snapshot_chunk", ["index": .int(1), "messages": .array([result])]))
    _ = chunkAssembler.applyEvent(frame("session_snapshot_chunk", ["index": .int(0), "messages": .array([assistant])]))
    let chunk = chunkAssembler.applyEvent(frame("session_snapshot_end", ["chunkCount": .int(2)]))

    guard case let .completed(inlineSnapshot) = inline, case let .completed(chunkSnapshot) = chunk else {
        Issue.record("Expected both attach forms to complete.")
        return
    }
    #expect(inlineSnapshot.chunkCount == 0)
    #expect(chunkSnapshot.chunkCount == 2)
    let inlineModel = ConversationModel(snapshot: inlineSnapshot)
    let chunkModel = ConversationModel(snapshot: chunkSnapshot)
    #expect(inlineModel.items == chunkModel.items)
    let group = try firstActivityGroup(of: chunkModel)
    #expect(group.toolCount == 1)
    #expect(group.completeToolDuration == 0.2)
    #expect(group.thinkingDuration == nil)
}

@Test func snapshotToolCanGainMeasurementWithoutBeingRetimedByLiveFrames() throws {
    let assistant = try fakeHistoryAssistant()
    var model = ConversationModel(snapshot: makeSnapshot(messages: [assistant]))
    let original = try #require(firstActivityGroup(of: model).entries.last)
    let start = try json(#"{"type":"tool_execution_start","toolCallId":"fake-call-1","toolName":"python_repl","timestamp":1767225660000}"#)
    let end = try json(#"{"type":"tool_execution_end","toolCallId":"fake-call-1","toolName":"python_repl","timestamp":1767225660200,"result":{"content":[{"type":"text","text":"Fake execution output."}]}}"#)
    let unmeasured = try fakeHistoryToolResult(details: "{}", text: "Fake unmeasured output.")
    let conflict = try fakeHistoryToolResult(
        details: #"{"status":"ok","kernelRestarted":false,"durationMs":800}"#,
        text: "Fake conflicting output."
    )
    let measured = try fakeHistoryToolResult()
    func messageEnd(_ result: JSONValue) -> JSONValue {
        .object(["type": .string("message_end"), "message": result])
    }

    let started = model.apply(sessionEventFrame(sequence: 2, event: start))
    #expect(started)
    #expect(try #require(firstActivityGroup(of: model).entries.last).isRunning)
    let ended = model.apply(sessionEventFrame(sequence: 3, event: end))
    #expect(ended)
    let settled = try #require(firstActivityGroup(of: model).entries.last)
    #expect(!settled.isRunning)
    #expect(settled.detail.contains("Fake execution output."))
    #expect(settled.duration == nil)
    let appliedUnmeasured = model.apply(sessionEventFrame(sequence: 4, event: messageEnd(unmeasured)))
    #expect(appliedUnmeasured)
    #expect(try #require(firstActivityGroup(of: model).entries.last).duration == nil)

    let appliedMeasured = model.apply(sessionEventFrame(sequence: 5, event: messageEnd(measured)))
    #expect(appliedMeasured)
    let timed = try #require(firstActivityGroup(of: model).entries.last)
    #expect(timed.detail.contains("Fake result."))
    #expect(timed.duration == 0.2)
    let appliedDuplicate = model.apply(sessionEventFrame(sequence: 5, event: messageEnd(conflict)))
    #expect(!appliedDuplicate)
    #expect(try #require(firstActivityGroup(of: model).entries.last) == timed)

    let acceptedLateEnd = model.apply(sessionEventFrame(sequence: 6, event: end))
    #expect(acceptedLateEnd)
    #expect(try #require(firstActivityGroup(of: model).entries.last).duration == 0.2)
    let acceptedLateUnmeasured = model.apply(sessionEventFrame(sequence: 7, event: messageEnd(unmeasured)))
    #expect(acceptedLateUnmeasured)
    #expect(try #require(firstActivityGroup(of: model).entries.last).duration == 0.2)
    let acceptedLateConflict = model.apply(sessionEventFrame(sequence: 8, event: messageEnd(conflict)))
    #expect(acceptedLateConflict)
    let group = try firstActivityGroup(of: model)
    let retained = try #require(group.entries.last)
    #expect(retained.id == original.id)
    #expect(retained.timestamp == original.timestamp)
    #expect(retained.detail.contains("Fake conflicting output."))
    #expect(retained.duration == 0.2)
    #expect(group.toolCount == 1)
    #expect(group.thinkingDuration == nil)
}

@Test func snapshotToolDoesNotGetTimingIdentityFromLiveStart() throws {
    let assistant = try fakeHistoryAssistant(name: "")
    let result = try fakeHistoryToolResult()
    var model = ConversationModel(snapshot: makeSnapshot(messages: [assistant]))
    let start = try json(#"{"type":"tool_execution_start","toolCallId":"fake-call-1","toolName":"python_repl"}"#)
    let started = model.apply(sessionEventFrame(sequence: 2, event: start))
    #expect(started)
    let settled = model.apply(sessionEventFrame(sequence: 3, event: .object(["type": .string("message_end"), "message": result])))
    #expect(settled)
    let group = try firstActivityGroup(of: model)
    let tool = try #require(group.entries.last)
    #expect(group.toolCount == 1)
    #expect(tool.kind == .toolCall(name: "python_repl"))
    #expect(tool.duration == nil)
    #expect(tool.detail.contains("Fake result."))
}

@Test func liveToolWithoutExecutionStartStaysUntimedBesideSnapshotTool() throws {
    let saved = try fakeHistoryToolResult(callId: "fake-saved", details: "{}")
    let assistant = try fakeHistoryAssistant()
    let result = try fakeHistoryToolResult()
    var model = ConversationModel(snapshot: makeSnapshot(messages: [saved]))
    let committedAssistant = model.apply(sessionEventFrame(sequence: 2, event: assistantMessageEndEvent(
        message: assistant, eventTimestamp: "2026-01-01T00:01:00Z"
    )))
    #expect(committedAssistant)
    let appliedResult = model.apply(sessionEventFrame(sequence: 3, event: .object(["type": .string("message_end"), "message": result])))
    #expect(appliedResult)
    let group = try firstActivityGroup(of: model)
    #expect(group.toolCount == 2)
    #expect(group.entries.first?.duration == nil)
    // No tool_execution_start: the assistant message start never times the row.
    #expect(group.entries.last?.duration == nil)
    #expect(group.thinkingDuration == 60.0)
    #expect(group.completeToolDuration == nil)
    #expect(group.summaryWithDurations == "ran 2 tools · thinking 1m")
}

@Test func liveToolDurationRunsFromExecutionStartNotAssistantStart() throws {
    let assistant = try fakeHistoryAssistant()
    var model = ConversationModel(snapshot: makeSnapshot(messages: [], lastEventSequence: 0))
    let committedAssistant = model.apply(sessionEventFrame(sequence: 1, event: assistantMessageEndEvent(
        message: assistant, eventTimestamp: "2026-01-01T00:01:00Z"
    )))
    #expect(committedAssistant)
    let started = model.apply(sessionEventFrame(
        sequence: 2,
        emittedAt: "2026-01-01T00:01:10Z",
        event: try json(#"{"type":"tool_execution_start","toolCallId":"fake-call-1","toolName":"python_repl"}"#)
    ))
    #expect(started)
    let ended = model.apply(sessionEventFrame(
        sequence: 3,
        event: try json(#"{"type":"tool_execution_end","toolCallId":"fake-call-1","toolName":"python_repl","timestamp":"2026-01-01T00:01:13Z","result":{"content":[{"type":"text","text":"Fake execution output."}]}}"#)
    ))
    #expect(ended)
    let group = try firstActivityGroup(of: model)
    let tool = try #require(group.entries.last)
    #expect(tool.toolCallId == "fake-call-1")
    #expect(tool.duration == 3.0) // 00:01:10 → 00:01:13, not 73s back to the assistant start.
    #expect(tool.timestamp == Date(timeIntervalSince1970: 1_767_225_600)) // Display timestamp stays the assistant start.
    #expect(group.completeToolDuration == 3.0)
    #expect(group.thinkingDuration == 60.0)
}

@Test func executionStartEventTimestampWinsOverFrameEmittedAt() throws {
    let assistant = try fakeHistoryAssistant()
    var model = ConversationModel(snapshot: makeSnapshot(messages: [], lastEventSequence: 0))
    let committedAssistant = model.apply(sessionEventFrame(sequence: 1, event: assistantMessageEndEvent(
        message: assistant, eventTimestamp: "2026-01-01T00:01:00Z"
    )))
    #expect(committedAssistant)
    let started = model.apply(sessionEventFrame(
        sequence: 2,
        emittedAt: "2026-01-01T00:01:20Z",
        event: try json(#"{"type":"tool_execution_start","toolCallId":"fake-call-1","toolName":"python_repl","timestamp":"2026-01-01T00:01:05Z"}"#)
    ))
    #expect(started)
    let ended = model.apply(sessionEventFrame(
        sequence: 3,
        event: try json(#"{"type":"tool_execution_end","toolCallId":"fake-call-1","toolName":"python_repl","timestamp":"2026-01-01T00:01:08Z","result":{"content":[{"type":"text","text":"Fake execution output."}]}}"#)
    ))
    #expect(ended)
    let tool = try #require(try firstActivityGroup(of: model).entries.last)
    #expect(tool.duration == 3.0) // The event's 00:01:05 start wins over the frame's 00:01:20.
}

@Test func arrivalClockFallbackTimesLiveToolStart() throws {
    let assistant = try fakeHistoryAssistant()
    var model = ConversationModel(
        snapshot: makeSnapshot(messages: [], lastEventSequence: 0),
        clock: { Date(timeIntervalSince1970: 1_767_225_670) } // 2026-01-01T00:01:10Z
    )
    let committedAssistant = model.apply(sessionEventFrame(sequence: 1, event: assistantMessageEndEvent(
        message: assistant, eventTimestamp: nil
    )))
    #expect(committedAssistant)
    let started = model.apply(sessionEventFrame(
        sequence: 2,
        event: try json(#"{"type":"tool_execution_start","toolCallId":"fake-call-1","toolName":"python_repl"}"#)
    ))
    #expect(started)
    let ended = model.apply(sessionEventFrame(
        sequence: 3,
        emittedAt: "2026-01-01T00:01:14Z",
        event: try json(#"{"type":"tool_execution_end","toolCallId":"fake-call-1","toolName":"python_repl","result":{"content":[{"type":"text","text":"Fake execution output."}]}}"#)
    ))
    #expect(ended)
    let tool = try #require(try firstActivityGroup(of: model).entries.last)
    #expect(tool.duration == 4.0) // Injected arrival clock 00:01:10 → frame emittedAt 00:01:14.
}

@Test func toolResultWithoutExecutionStartLeavesLiveToolUntimed() throws {
    let assistant = try fakeHistoryAssistant()
    let result = try fakeHistoryToolResult()
    var model = ConversationModel(snapshot: makeSnapshot(messages: [], lastEventSequence: 0))
    let committedAssistant = model.apply(sessionEventFrame(sequence: 1, event: assistantMessageEndEvent(
        message: assistant, eventTimestamp: "2026-01-01T00:01:00Z"
    )))
    #expect(committedAssistant)
    let appliedResult = model.apply(sessionEventFrame(sequence: 2, event: .object(["type": .string("message_end"), "message": result])))
    #expect(appliedResult)
    let group = try firstActivityGroup(of: model)
    #expect(group.toolCount == 1)
    #expect(try #require(group.entries.last).duration == nil) // No 60.2s back to the assistant start.
    #expect(group.completeToolDuration == nil)
    #expect(group.summaryWithDurations == "ran 1 tool · thinking 1m")
}

@Test func laterDuplicateEndDoesNotExtendLiveToolDuration() throws {
    let assistant = try fakeHistoryAssistant()
    var model = ConversationModel(snapshot: makeSnapshot(messages: [], lastEventSequence: 0))
    let committedAssistant = model.apply(sessionEventFrame(sequence: 1, event: assistantMessageEndEvent(
        message: assistant, eventTimestamp: "2026-01-01T00:01:00Z"
    )))
    #expect(committedAssistant)
    let started = model.apply(sessionEventFrame(
        sequence: 2,
        event: try json(#"{"type":"tool_execution_start","toolCallId":"fake-call-1","toolName":"python_repl","timestamp":"2026-01-01T00:01:02Z"}"#)
    ))
    #expect(started)
    let ended = model.apply(sessionEventFrame(
        sequence: 3,
        event: try json(#"{"type":"tool_execution_end","toolCallId":"fake-call-1","toolName":"python_repl","timestamp":"2026-01-01T00:01:07Z","result":{"content":[{"type":"text","text":"Fake execution output."}]}}"#)
    ))
    #expect(ended)
    let group = try firstActivityGroup(of: model)
    #expect(try #require(group.entries.last).duration == 5.0)
    // A later duplicate end and a result message must not extend it.
    let duplicateEnd = model.apply(sessionEventFrame(
        sequence: 4,
        event: try json(#"{"type":"tool_execution_end","toolCallId":"fake-call-1","toolName":"python_repl","timestamp":"2026-01-01T00:01:40Z","result":{"content":[{"type":"text","text":"Fake duplicate output."}]}}"#)
    ))
    #expect(duplicateEnd)
    let lateResult = try fakeHistoryToolResult(timestampField: #", "timestamp": 1767225700000"#)
    let appliedLateResult = model.apply(sessionEventFrame(sequence: 5, event: .object(["type": .string("message_end"), "message": lateResult])))
    #expect(appliedLateResult)
    let tool = try #require(try firstActivityGroup(of: model).entries.last)
    #expect(tool.duration == 5.0)
    #expect(tool.detail.contains("Fake result.")) // The late result still updates the output.
    #expect(try firstActivityGroup(of: model).completeToolDuration == 5.0)
}

@Test func parallelToolsKeepIndependentLiveDurations() throws {
    let assistant = try json(#"""
    {
      "role": "assistant",
      "content": [
        {"type": "toolCall", "id": "fake-call-1", "name": "bash", "arguments": {}},
        {"type": "toolCall", "id": "fake-call-2", "name": "bash", "arguments": {}}
      ],
      "timestamp": 1767225600000
    }
    """#)
    var model = ConversationModel(snapshot: makeSnapshot(messages: [], lastEventSequence: 0))
    let committedAssistant = model.apply(sessionEventFrame(sequence: 1, event: assistantMessageEndEvent(
        message: assistant, eventTimestamp: nil
    )))
    #expect(committedAssistant)
    let firstStarted = model.apply(sessionEventFrame(
        sequence: 2,
        event: try json(#"{"type":"tool_execution_start","toolCallId":"fake-call-1","toolName":"bash","timestamp":"2026-01-01T00:01:00Z"}"#)
    ))
    #expect(firstStarted)
    let secondStarted = model.apply(sessionEventFrame(
        sequence: 3,
        event: try json(#"{"type":"tool_execution_start","toolCallId":"fake-call-2","toolName":"bash","timestamp":"2026-01-01T00:01:20Z"}"#)
    ))
    #expect(secondStarted)
    let firstEnded = model.apply(sessionEventFrame(
        sequence: 4,
        event: try json(#"{"type":"tool_execution_end","toolCallId":"fake-call-1","toolName":"bash","timestamp":"2026-01-01T00:01:04Z","result":{"content":[{"type":"text","text":"Fake first output."}]}}"#)
    ))
    #expect(firstEnded)
    let secondEnded = model.apply(sessionEventFrame(
        sequence: 5,
        event: try json(#"{"type":"tool_execution_end","toolCallId":"fake-call-2","toolName":"bash","timestamp":"2026-01-01T00:01:23Z","result":{"content":[{"type":"text","text":"Fake second output."}]}}"#)
    ))
    #expect(secondEnded)
    let group = try firstActivityGroup(of: model)
    #expect(group.toolCount == 2)
    #expect(group.entries.map(\.duration) == [4.0, 3.0])
    #expect(group.completeToolDuration == 7.0)
}

@Test func activityGroupSummarySplitsThinkingAndToolDurations() {
    func tool(_ id: String, _ duration: TimeInterval?) -> ActivityEntry {
        ActivityEntry(id: id, kind: .toolCall(name: "bash"), title: "bash: fake", detail: "", duration: duration)
    }
    func think(_ id: String, _ duration: TimeInterval?) -> ActivityEntry {
        ActivityEntry(id: id, kind: .thinking, title: "thinking: fake", detail: "", duration: duration)
    }

    // Both known: each duration attaches to its own part, no trailing total.
    let both = ActivityGroup(id: "g1", entries: [
        think("t1", 16.0), tool("c1", 0.5), tool("c2", 0.25), tool("c3", 1.25),
    ])
    #expect(both.thinkingDuration == 16.0)
    #expect(both.toolDuration == 2.0)
    #expect(both.summary == "ran 3 tools · thinking")
    #expect(both.summaryWithDurations == "ran 3 tools 2s · thinking 16s")
    #expect(both.duration == 18.0)

    // Only the thinking duration known.
    let thinkingKnown = ActivityGroup(id: "g2", entries: [think("t1", 16.0), tool("c1", nil)])
    #expect(thinkingKnown.toolDuration == nil)
    #expect(thinkingKnown.summaryWithDurations == "ran 1 tool · thinking 16s")

    // Only the tool duration known.
    let toolKnown = ActivityGroup(id: "g3", entries: [think("t1", nil), tool("c1", 2.0), tool("c2", 3.0)])
    #expect(toolKnown.thinkingDuration == nil)
    #expect(toolKnown.summaryWithDurations == "ran 2 tools 5s · thinking")

    // Tools only, no thinking entries.
    let toolsOnly = ActivityGroup(id: "g4", entries: [tool("c1", 2.0), tool("c2", 3.0)])
    #expect(toolsOnly.thinkingDuration == nil)
    #expect(toolsOnly.summaryWithDurations == "ran 2 tools 5s")

    // Thinking only.
    let thinkingOnly = ActivityGroup(id: "g5", entries: [think("t1", 16.0)])
    #expect(thinkingOnly.summaryWithDurations == "thinking 16s")

    // Sub-second and minute-scale durations reuse the row formatting.
    #expect(ActivityGroup(id: "g6", entries: [think("t1", 0.4)]).summaryWithDurations == "thinking <1s")
    #expect(ActivityGroup(id: "g7", entries: [think("t1", 65.0)]).summaryWithDurations == "thinking 1m 5s")
}

// MARK: - Mid-stream attach (issue #462 probe)

/// The interleave of issue #462, in the shape the daemon actually produces
/// (verified against the live wire): an attach lands while an assistant
/// message is streaming, and the snapshot carries only complete messages —
/// the in-flight partial is never in the snapshot; it is replayed as live
/// events after it. Neither install path may duplicate the streaming row.
private func makeMidStreamModel() throws -> ConversationModel {
    var model = ConversationModel(snapshot: makeSnapshot(messages: [], lastEventSequence: 0))
    _ = model.apply(sessionEventFrame(
        sequence: 1,
        event: try json(#"{"type":"message_end","message":{"role":"user","content":"Hello from a fake bot."}}"#)
    ))
    // A first, completed assistant segment.
    _ = model.apply(sessionEventFrame(
        sequence: 2,
        event: assistantMessageEndEvent(
            message: try json(
                #"{"role":"assistant","content":[{"type":"text","text":"Part one."}],"stopReason":"stop"}"#
            ),
            eventTimestamp: nil
        )
    ))
    // A second segment starts streaming and one delta has applied.
    _ = model.apply(sessionEventFrame(
        sequence: 3,
        event: try json(#"{"type":"message_start","message":{"role":"assistant","content":[]}}"#)
    ))
    _ = model.apply(sessionEventFrame(
        sequence: 4,
        event: try json(
            #"{"type":"message_update","message":{"role":"assistant","content":[{"type":"text","text":"Second par"}]}}"#
        )
    ))
    _ = model.flushPendingStreamingUpdate()
    return model
}

/// What the daemon sends for a mid-stream attach: the complete messages
/// only, a streaming header, and the in-flight segment replayed as events
/// after the snapshot cursor.
private func makeMidStreamSnapshot(sequence: UInt64) throws -> DaemonSnapshot {
    makeSnapshot(
        header: try json(#"{"state":{"isStreaming":true},"summary":{"activity":"working"}}"#),
        messages: [
            try json(#"{"role":"user","content":"Hello from a fake bot."}"#),
            try json(
                #"{"role":"assistant","content":[{"type":"text","text":"Part one."}],"stopReason":"stop"}"#
            ),
        ],
        lastEventSequence: sequence
    )
}

private func replayInFlightSegmentAndFinalize(_ model: inout ConversationModel) throws {
    _ = model.apply(sessionEventFrame(
        sequence: 6,
        event: try json(#"{"type":"message_start","message":{"role":"assistant","content":[]}}"#)
    ))
    _ = model.apply(sessionEventFrame(
        sequence: 7,
        event: try json(
            #"{"type":"message_update","message":{"role":"assistant","content":[{"type":"text","text":"Second part"}]}}"#
        )
    ))
    _ = model.flushPendingStreamingUpdate()
    _ = model.apply(sessionEventFrame(
        sequence: 8,
        event: assistantMessageEndEvent(
            message: try json(
                #"{"role":"assistant","content":[{"type":"text","text":"Second part done."}],"stopReason":"stop"}"#
            ),
            eventTimestamp: nil
        )
    ))
}

private func assertAssistantTexts(_ model: ConversationModel, _ expected: [String]) {
    let texts = model.items.compactMap { item -> String? in
        guard case let .assistant(message) = item else { return nil }
        return message.text
    }
    #expect(texts == expected, "assistant rows \(texts) != \(expected); items: \(model.items)")
}

@Test func midStreamAttachViaReplaceDoesNotDuplicateTheStreamingRow() throws {
    var model = try makeMidStreamModel()
    assertAssistantTexts(model, ["Part one.", "Second par"])

    model.replace(snapshot: try makeMidStreamSnapshot(sequence: 5))
    // The snapshot carries only complete messages, so the install shows the
    // settled history; the in-flight row returns with the replayed events.
    assertAssistantTexts(model, ["Part one."])

    try replayInFlightSegmentAndFinalize(&model)
    assertAssistantTexts(model, ["Part one.", "Second part done."])
}

@Test func midStreamAttachViaLoadDoesNotDuplicateTheStreamingRow() throws {
    var model = try makeMidStreamModel()
    assertAssistantTexts(model, ["Part one.", "Second par"])

    model.load(snapshot: try makeMidStreamSnapshot(sequence: 5))
    assertAssistantTexts(model, ["Part one."])

    try replayInFlightSegmentAndFinalize(&model)
    assertAssistantTexts(model, ["Part one.", "Second part done."])
}
