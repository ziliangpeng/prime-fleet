import Foundation
import Testing
@testable import FleetCore

// Envelope and frame encode/decode with fake data, mirroring the wire shapes
// of the installed daemon (protocol v7).

@Test func promptEnvelopeEncodesTheWireShape() throws {
    let envelope = CommandEnvelope(
        id: "daemon_1",
        clientId: "fleet-daemon-probe:test",
        command: .prompt(
            activeSessionId: "bot-alpha",
            message: "Hello from a fake bot.",
            behavior: .followUp,
            queueIfBusy: true
        )
    )
    let decoded = try JSONValue.fromString(String(decoding: JSONEncoder().encode(envelope.json), as: UTF8.self))
    #expect(decoded["type"]?.stringValue == "command")
    #expect(decoded["id"]?.stringValue == "daemon_1")
    #expect(decoded["protocol"]?["name"]?.stringValue == "prime-agent.daemon")
    #expect(decoded["protocol"]?["version"]?.intValue == 7)
    #expect(decoded["clientId"]?.stringValue == "fleet-daemon-probe:test")
    #expect(decoded["command"]?["type"]?.stringValue == "prompt")
    #expect(decoded["command"]?["activeSessionId"]?.stringValue == "bot-alpha")
    #expect(decoded["command"]?["message"]?.stringValue == "Hello from a fake bot.")
    #expect(decoded["command"]?["streamingBehavior"]?.stringValue == "followUp")
    #expect(decoded["command"]?["queueIfBusy"]?.boolValue == true)
}

@Test func commandVariantsUseTheDaemonTypeTags() {
    #expect(DaemonCommand.list(all: true).json["type"]?.stringValue == "list")
    #expect(DaemonCommand.list(all: true).json["all"]?.boolValue == true)
    #expect(
        DaemonCommand.steer(activeSessionId: "bot-alpha", message: "m").json["type"]?
            .stringValue == "steer"
    )
    #expect(
        DaemonCommand.followUp(activeSessionId: "bot-alpha", message: "m").json["type"]?
            .stringValue == "follow_up"
    )
    #expect(
        DaemonCommand.kill(activeSessionId: "bot-alpha").json["type"]?.stringValue == "kill"
    )
    #expect(
        DaemonCommand.deleteSavedSession(sessionPath: "/tmp/fake.jsonl").json["type"]?
            .stringValue == "delete_saved_session"
    )
    #expect(
        DaemonCommand.deleteSavedSession(sessionPath: "/tmp/fake.jsonl").json["sessionPath"]?
            .stringValue == "/tmp/fake.jsonl"
    )
    #expect(
        DaemonCommand.create(sessionPath: "/tmp/fake.jsonl", config: nil).json["sessionPath"]?
            .stringValue == "/tmp/fake.jsonl"
    )
    #expect(
        DaemonCommand.create(sessionPath: nil, config: nil).json["sessionPath"] == nil
    )
}

@Test func sideQuestionCommandsKeepSideTurnsSeparateFromPrompt() {
    let start = DaemonCommand.startSideQuestion(activeSessionId: "bot-alpha", sideQuestionId: "run-1",
                                                question: "Now what?", previousTurns: [
            .init(question: "Before?", answer: "Previous answer.")
        ])
    #expect(start.json == .object([
        "type": .string("start_side_question"), "activeSessionId": .string("bot-alpha"),
        "sideQuestionId": .string("run-1"), "question": .string("Now what?"),
        "previousTurns": .array([.object([
            "question": .string("Before?"), "answer": .string("Previous answer.")
        ])])
    ]))
    #expect(DaemonCommand.abortSideQuestion(activeSessionId: "bot-alpha", sideQuestionId: "run-1").json == .object([
        "type": .string("abort_side_question"), "activeSessionId": .string("bot-alpha"),
        "sideQuestionId": .string("run-1")
    ]))
}

@Test func decodesTerminalSideQuestionFrameWithError() throws {
    let line = #"{"type":"side_question_event","activeSessionId":"bot-alpha","event":{"id":"run-1","question":"How?","answer":"Partial","status":"error","errorMessage":"Provider error"}}"#
    guard case let .event(frame) = DaemonLine.decode(line: line) else {
        Issue.record("expected a side question frame")
        return
    }
    #expect(frame.activeSessionId == "bot-alpha")
    #expect(frame.sideQuestionTurn == SideQuestionTurn(id: "run-1", question: "How?", answer: "Partial",
                                                      status: .error, errorMessage: "Provider error"))
}

@Test func attachCarriesCapabilitiesAndResumeCursor() throws {
    let command = DaemonCommand.attach(
        activeSessionId: "bot-alpha",
        capabilities: ["attach_snapshot", "event_sequence", "chunked_snapshot"],
        resumeCursor: ResumeCursor(generation: "g1", sequence: 42)
    )
    let json = command.json
    #expect(json["type"]?.stringValue == "attach")
    #expect(json["activeSessionId"]?.stringValue == "bot-alpha")
    #expect(
        json["capabilities"]?.arrayValue?.compactMap { capability in capability.stringValue }
            == ["attach_snapshot", "event_sequence", "chunked_snapshot"]
    )
    #expect(json["resumeCursor"]?["generation"]?.stringValue == "g1")
    #expect(json["resumeCursor"]?["sequence"]?.intValue == 42)
    #expect(json["resumeCursor"]?["eventSequence"] == nil)
}

@Test func resumeCursorEncodesLegacyShapeOnlyWhenModernPairAbsent() throws {
    let legacy = ResumeCursor(eventSequence: 5)
    let data = try JSONEncoder().encode(legacy)
    let decoded = try JSONValue.fromString(String(decoding: data, as: UTF8.self))
    #expect(decoded["eventSequence"]?.intValue == 5)
    #expect(decoded["sequence"] == nil)

    let roundTrip = try JSONDecoder().decode(ResumeCursor.self, from: data)
    #expect(roundTrip == legacy)
}

@Test func decodesResponseFrame() throws {
    let line = #"{"type":"response","id":"daemon_1","command":"prompt","success":true,"data":{"queued":true}}"#
    guard case let .response(response) = DaemonLine.decode(line: line) else {
        Issue.record("expected a response frame")
        return
    }
    #expect(response.id == "daemon_1")
    #expect(response.command == "prompt")
    #expect(response.success)
    #expect(response.data?["queued"]?.boolValue == true)
    #expect(response.error == nil)
}

@Test func decodesRefusalResponse() throws {
    let line = #"{"type":"response","id":"daemon_2","command":"kill","success":false,"error":"no such session"}"#
    guard case let .response(response) = DaemonLine.decode(line: line) else {
        Issue.record("expected a response frame")
        return
    }
    #expect(!response.success)
    #expect(response.error == "no such session")
}

@Test func decodesHelloFrame() throws {
    let line = #"{"type":"daemon_hello","socketPath":"/tmp/fake-daemon.sock","protocol":{"name":"prime-agent.daemon","version":7},"serverCapabilities":["chunked_snapshot"]}"#
    guard case let .hello(hello) = DaemonLine.decode(line: line) else {
        Issue.record("expected a hello frame")
        return
    }
    #expect(hello["socketPath"]?.stringValue == "/tmp/fake-daemon.sock")
    #expect(hello["protocol"]?["version"]?.intValue == 7)
    #expect(hello["serverCapabilities"]?.arrayValue?.first?.stringValue == "chunked_snapshot")
}

@Test func decodesSnapshotAndSessionEventFrames() throws {
    let begin = #"{"type":"session_snapshot_begin","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-5","snapshot":{"state":{"status":"idle"}},"messageCount":2,"targetChunkBytes":524288,"purpose":"attach"}"#
    guard case let .event(beginFrame) = DaemonLine.decode(line: begin) else {
        Issue.record("expected an event frame")
        return
    }
    #expect(beginFrame.type == "session_snapshot_begin")
    #expect(beginFrame.activeSessionId == "bot-alpha")
    #expect(beginFrame.snapshotId == "bot-alpha-g1-5")
    #expect(beginFrame.value["messageCount"]?.intValue == 2)

    let chunk = #"{"type":"session_snapshot_chunk","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-5","index":0,"messages":[{"role":"user","content":"Hello from a fake bot.","timestamp":1},{"role":"assistant","content":[{"type":"text","text":"OK"}],"timestamp":2}]}"#
    guard case let .event(chunkFrame) = DaemonLine.decode(line: chunk) else {
        Issue.record("expected an event frame")
        return
    }
    let roles = chunkFrame.value["messages"]?.arrayValue?.compactMap { message in message["role"]?.stringValue }
    #expect(roles == ["user", "assistant"])

    let event = #"{"type":"session_event","activeSessionId":"bot-alpha","event":{"type":"message_update","message":{"role":"assistant","content":[{"type":"text","text":"OK"}]}},"meta":{"id":"e1","sequence":7,"cursor":{"generation":"g1","sequence":7}}}"#
    guard case let .event(eventFrame) = DaemonLine.decode(line: event) else {
        Issue.record("expected an event frame")
        return
    }
    #expect(eventFrame.type == "session_event")
    #expect(eventFrame.sessionEventType == "message_update")
    #expect(eventFrame.eventSequence == 7)
    #expect(eventFrame.eventGeneration == "g1")
}

@Test func ignoresUnknownAndUnparsableLines() {
    #expect(DaemonLine.decode(line: #"{"type":"future_frame","payload":1}"#) != nil)
    #expect(DaemonLine.decode(line: "not json at all") == nil)
    #expect(DaemonLine.decode(line: "") == nil)
}


@Test func snapshotAssemblerReassemblesChunkedSnapshot() throws {
    var assembler = SnapshotAssembler(activeSessionId: "bot-alpha")

    let attachData = try JSONValue.fromString(#"""
    {
      "activeSessionId": "bot-alpha",
      "snapshot": {"state": {"sessionFile": "/tmp/fake-bot-alpha.jsonl"}, "messages": []},
      "snapshotStream": {"id": "bot-alpha-g1-10", "messageCount": 3, "targetChunkBytes": 524288},
      "lastEventSequence": 10,
      "lastEventCursor": {"generation": "g1", "sequence": 10}
    }
    """#)

    #expect(assembler.applyAttachResponse(attachData) == .waitingForStream)

    // Feed chunks out of order to verify sorting by index, plus an unrelated snapshotId.
    guard case let .event(begin) = DaemonLine.decode(
        line: #"{"type":"session_snapshot_begin","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-10","snapshot":{"state":{"sessionFile":"/tmp/fake-bot-alpha.jsonl"}}}"#
    ),
        case let .event(chunk1) = DaemonLine.decode(
            line: #"{"type":"session_snapshot_chunk","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-10","index":1,"messages":[{"role":"assistant","content":[{"type":"text","text":"OK"}]}]}"#
        ),
        case let .event(unrelated) = DaemonLine.decode(
            line: #"{"type":"session_snapshot_chunk","activeSessionId":"bot-alpha","snapshotId":"other-id","index":0,"messages":[{"role":"user","content":"ignore me"}]}"#
        ),
        case let .event(chunk0) = DaemonLine.decode(
            line: #"{"type":"session_snapshot_chunk","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-10","index":0,"messages":[{"role":"user","content":"Hello from a fake bot."}]}"#
        ),
        case let .event(end) = DaemonLine.decode(
            line: #"{"type":"session_snapshot_end","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-10","chunkCount":2,"lastEventSequence":10,"lastEventCursor":{"generation":"g1","sequence":10}}"#
        )
    else {
        Issue.record("failed to decode fixture frames")
        return
    }

    #expect(assembler.applyEvent(begin) == .waitingForStream)
    #expect(assembler.applyEvent(chunk1) == .waitingForStream)
    #expect(assembler.applyEvent(unrelated) == .waitingForStream)
    #expect(assembler.applyEvent(chunk0) == .waitingForStream)

    guard case let .completed(snapshot) = assembler.applyEvent(end) else {
        Issue.record("expected completed snapshot")
        return
    }
    #expect(snapshot.activeSessionId == "bot-alpha")
    #expect(snapshot.sessionFile == "/tmp/fake-bot-alpha.jsonl")
    #expect(snapshot.chunkCount == 2)
    #expect(snapshot.messages.count == 2)
    #expect(snapshot.messages[0]["role"]?.stringValue == "user")
    #expect(snapshot.messages[1]["role"]?.stringValue == "assistant")
    #expect(snapshot.resumeCursor == ResumeCursor(activeSessionId: "bot-alpha", generation: "g1", sequence: 10))
}

@Test func snapshotAssemblerKeepsUnindexedChunksInArrivalOrder() throws {
    // A daemon may send chunk frames without an `index`; counting them into
    // the index map could collide with an explicitly indexed chunk.
    var assembler = SnapshotAssembler(activeSessionId: "bot-gamma")
    let attachData = try JSONValue.fromString(
        #"{"activeSessionId": "bot-gamma", "snapshotStream": {"id": "bot-gamma-g1-5"}}"#
    )
    _ = assembler.applyAttachResponse(attachData)

    let lines = [
        #"{"type":"session_snapshot_chunk","activeSessionId":"bot-gamma","snapshotId":"bot-gamma-g1-5","index":0,"messages":[{"role":"user","content":"Hello from a fake bot."}]}"#,
        #"{"type":"session_snapshot_chunk","activeSessionId":"bot-gamma","snapshotId":"bot-gamma-g1-5","messages":[{"role":"assistant","content":[{"type":"text","text":"One"}]}]}"#,
        #"{"type":"session_snapshot_chunk","activeSessionId":"bot-gamma","snapshotId":"bot-gamma-g1-5","messages":[{"role":"assistant","content":[{"type":"text","text":"Two"}]}]}"#,
        #"{"type":"session_snapshot_end","activeSessionId":"bot-gamma","snapshotId":"bot-gamma-g1-5","chunkCount":3}"#,
    ]
    for line in lines {
        guard case let .event(frame) = DaemonLine.decode(line: line) else {
            Issue.record("failed to decode fixture frame")
            return
        }
        _ = assembler.applyEvent(frame)
    }
    guard case let .completed(snapshot) = assembler.currentState() else {
        Issue.record("expected completed snapshot")
        return
    }
    #expect(snapshot.chunkCount == 3)
    #expect(snapshot.messages.count == 3)
    #expect(snapshot.messages[0]["content"]?.stringValue == "Hello from a fake bot.")
    #expect(snapshot.messages[1]["content"]?.arrayValue?.first?["text"]?.stringValue == "One")
    #expect(snapshot.messages[2]["content"]?.arrayValue?.first?["text"]?.stringValue == "Two")
}

@Test func snapshotAssemblerRejectsIncompleteChunkStreams() throws {
    // Issue #325: a gap in the index run means a chunk was lost in transit.
    // The stream must fail instead of installing a truncated transcript,
    // with or without an advertised count on the end frame.
    for endLine in [
        #"{"type":"session_snapshot_end","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-7","chunkCount":3}"#,
        #"{"type":"session_snapshot_end","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-7"}"#,
    ] {
        var assembler = SnapshotAssembler(activeSessionId: "bot-alpha")
        let attachData = try JSONValue.fromString(
            #"{"activeSessionId": "bot-alpha", "snapshotStream": {"id": "bot-alpha-g1-7"}}"#
        )
        _ = assembler.applyAttachResponse(attachData)
        for line in [
            #"{"type":"session_snapshot_begin","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-7","snapshot":{}}"#,
            #"{"type":"session_snapshot_chunk","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-7","index":0,"messages":[{"role":"user","content":"Hello from a fake bot."}]}"#,
            #"{"type":"session_snapshot_chunk","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-7","index":2,"messages":[{"role":"assistant","content":[{"type":"text","text":"OK"}]}]}"#,
            endLine,
        ] {
            guard case let .event(frame) = DaemonLine.decode(line: line) else {
                Issue.record("failed to decode fixture frame")
                return
            }
            _ = assembler.applyEvent(frame)
        }
        #expect(assembler.currentState() == .failed("snapshot stream is missing chunk index 1"))
    }

    // Unindexed chunks have no continuity to check, so only the advertised
    // count can catch a lost chunk.
    var unindexed = SnapshotAssembler(activeSessionId: "bot-alpha")
    _ = unindexed.applyAttachResponse(try JSONValue.fromString(
        #"{"activeSessionId": "bot-alpha", "snapshotStream": {"id": "bot-alpha-g1-8"}}"#
    ))
    for line in [
        #"{"type":"session_snapshot_begin","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-8","snapshot":{}}"#,
        #"{"type":"session_snapshot_chunk","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-8","messages":[{"role":"user","content":"Hello from a fake bot."}]}"#,
        #"{"type":"session_snapshot_chunk","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-8","messages":[{"role":"assistant","content":[{"type":"text","text":"OK"}]}]}"#,
        #"{"type":"session_snapshot_end","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-8","chunkCount":3}"#,
    ] {
        guard case let .event(frame) = DaemonLine.decode(line: line) else {
            Issue.record("failed to decode fixture frame")
            return
        }
        _ = unindexed.applyEvent(frame)
    }
    #expect(unindexed.currentState() == .failed("snapshot stream advertised 3 chunks but delivered 2"))
}

@Test func snapshotAssemblerRejectsRepeatedChunkIndex() throws {
    // A repeated index used to overwrite the earlier chunk silently; the
    // delivered set can still look contiguous, so the repeat is recorded.
    var assembler = SnapshotAssembler(activeSessionId: "bot-alpha")
    let attachData = try JSONValue.fromString(
        #"{"activeSessionId": "bot-alpha", "snapshotStream": {"id": "bot-alpha-g1-9"}}"#
    )
    _ = assembler.applyAttachResponse(attachData)
    for line in [
        #"{"type":"session_snapshot_begin","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-9","snapshot":{}}"#,
        #"{"type":"session_snapshot_chunk","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-9","index":0,"messages":[{"role":"user","content":"Hello from a fake bot."}]}"#,
        #"{"type":"session_snapshot_chunk","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-9","index":1,"messages":[{"role":"assistant","content":[{"type":"text","text":"One"}]}]}"#,
        #"{"type":"session_snapshot_chunk","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-9","index":0,"messages":[{"role":"assistant","content":[{"type":"text","text":"Two"}]}]}"#,
        #"{"type":"session_snapshot_end","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-9","chunkCount":2}"#,
    ] {
        guard case let .event(frame) = DaemonLine.decode(line: line) else {
            Issue.record("failed to decode fixture frame")
            return
        }
        _ = assembler.applyEvent(frame)
    }
    #expect(assembler.currentState() == .failed("snapshot chunk index 0 was delivered more than once"))
}

@Test func snapshotAssemblerAcceptsOlderStreamWithoutChunkMetadata() throws {
    // Older snapshots carry no chunk `index` and no advertised `chunkCount`;
    // there is nothing to validate against, so they still complete.
    var assembler = SnapshotAssembler(activeSessionId: "bot-delta")
    let attachData = try JSONValue.fromString(
        #"{"activeSessionId": "bot-delta", "snapshotStream": {"id": "bot-delta-g1-3"}}"#
    )
    _ = assembler.applyAttachResponse(attachData)
    for line in [
        #"{"type":"session_snapshot_begin","activeSessionId":"bot-delta","snapshotId":"bot-delta-g1-3","snapshot":{}}"#,
        #"{"type":"session_snapshot_chunk","activeSessionId":"bot-delta","snapshotId":"bot-delta-g1-3","messages":[{"role":"user","content":"Hello from a fake bot."}]}"#,
        #"{"type":"session_snapshot_chunk","activeSessionId":"bot-delta","snapshotId":"bot-delta-g1-3","messages":[{"role":"assistant","content":[{"type":"text","text":"OK"}]}]}"#,
        #"{"type":"session_snapshot_end","activeSessionId":"bot-delta","snapshotId":"bot-delta-g1-3"}"#,
    ] {
        guard case let .event(frame) = DaemonLine.decode(line: line) else {
            Issue.record("failed to decode fixture frame")
            return
        }
        _ = assembler.applyEvent(frame)
    }
    guard case let .completed(snapshot) = assembler.currentState() else {
        Issue.record("expected older stream without chunk metadata to complete")
        return
    }
    #expect(snapshot.messages.count == 2)
    #expect(snapshot.chunkCount == 2)

    // An empty chunked stream (advertised zero, nothing delivered) completes
    // with an empty transcript.
    var empty = SnapshotAssembler(activeSessionId: "bot-delta")
    _ = empty.applyAttachResponse(try JSONValue.fromString(
        #"{"activeSessionId": "bot-delta", "snapshotStream": {"id": "bot-delta-g1-4"}}"#
    ))
    for line in [
        #"{"type":"session_snapshot_begin","activeSessionId":"bot-delta","snapshotId":"bot-delta-g1-4","snapshot":{}}"#,
        #"{"type":"session_snapshot_end","activeSessionId":"bot-delta","snapshotId":"bot-delta-g1-4","chunkCount":0}"#,
    ] {
        guard case let .event(frame) = DaemonLine.decode(line: line) else {
            Issue.record("failed to decode fixture frame")
            return
        }
        _ = empty.applyEvent(frame)
    }
    guard case let .completed(emptySnapshot) = empty.currentState() else {
        Issue.record("expected empty chunked stream to complete")
        return
    }
    #expect(emptySnapshot.messages.isEmpty)
    #expect(emptySnapshot.chunkCount == 0)
}

@Test func snapshotAssemblerLeavesInlineSnapshotsUnvalidated() throws {
    // Stray snapshot frames around an inline (non-chunked) response must not
    // fail the attach: completeness applies only to a named chunk stream,
    // and frames no stream id can vouch for are matched by session id.
    var assembler = SnapshotAssembler(activeSessionId: "bot-omega")
    for line in [
        #"{"type":"session_snapshot_chunk","activeSessionId":"bot-omega","snapshotId":"bot-omega-g1-2","index":0,"messages":[{"role":"user","content":"Hello from a fake bot."}]}"#,
        #"{"type":"session_snapshot_end","activeSessionId":"bot-omega","snapshotId":"bot-omega-g1-2","chunkCount":2}"#,
        #"{"type":"session_snapshot_failed","activeSessionId":"bot-other","snapshotId":"bot-other-g1-1","error":"not this session"}"#,
    ] {
        guard case let .event(frame) = DaemonLine.decode(line: line) else {
            Issue.record("failed to decode fixture frame")
            return
        }
        _ = assembler.applyEvent(frame)
    }
    let inlineData = try JSONValue.fromString(#"""
    {
      "activeSessionId": "bot-omega",
      "snapshot": {
        "state": {"sessionFile": "/tmp/fake-bot-omega.jsonl"},
        "messages": [{"role": "user", "content": "Hello from a fake bot."}]
      },
      "lastEventSequence": 3
    }
    """#)
    guard case let .completed(snapshot) = assembler.applyAttachResponse(inlineData) else {
        Issue.record("expected inline snapshot to complete despite stray frames")
        return
    }
    #expect(snapshot.messages.count == 1)
    #expect(snapshot.chunkCount == 0)
}

@Test func snapshotAssemblerValidatesOnlyTheFirstEndFrame() throws {
    // A late chunk after the end frame still updates the assembled display;
    // a second end frame must not re-run completeness over the extended set.
    var assembler = SnapshotAssembler(activeSessionId: "bot-alpha")
    _ = assembler.applyAttachResponse(try JSONValue.fromString(
        #"{"activeSessionId": "bot-alpha", "snapshotStream": {"id": "bot-alpha-g1-5"}}"#
    ))
    for line in [
        #"{"type":"session_snapshot_begin","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-5","snapshot":{}}"#,
        #"{"type":"session_snapshot_chunk","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-5","index":0,"messages":[{"role":"user","content":"Hello from a fake bot."}]}"#,
        #"{"type":"session_snapshot_chunk","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-5","index":1,"messages":[{"role":"assistant","content":[{"type":"text","text":"OK"}]}]}"#,
        #"{"type":"session_snapshot_end","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-5","chunkCount":2}"#,
        #"{"type":"session_snapshot_chunk","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-5","index":2,"messages":[{"role":"user","content":"Late."}]}"#,
        #"{"type":"session_snapshot_end","activeSessionId":"bot-alpha","snapshotId":"bot-alpha-g1-5","chunkCount":2}"#,
    ] {
        guard case let .event(frame) = DaemonLine.decode(line: line) else {
            Issue.record("failed to decode fixture frame")
            return
        }
        _ = assembler.applyEvent(frame)
    }
    guard case let .completed(snapshot) = assembler.currentState() else {
        Issue.record("expected the stream to stay completed after a late chunk and second end")
        return
    }
    #expect(snapshot.messages.count == 3)
}

@Test func snapshotAssemblerHandlesInlineAndFailedSnapshots() throws {
    var inline = SnapshotAssembler(activeSessionId: "bot-beta")
    let inlineData = try JSONValue.fromString(#"""
    {
      "activeSessionId": "bot-beta",
      "snapshot": {
        "state": {"sessionFile": "/tmp/fake-bot-beta.jsonl"},
        "messages": [{"role": "user", "content": "Hello"}]
      },
      "lastEventSequence": 3
    }
    """#)
    guard case let .completed(snapshot) = inline.applyAttachResponse(inlineData) else {
        Issue.record("expected inline snapshot to complete immediately")
        return
    }
    #expect(snapshot.messages.count == 1)
    #expect(snapshot.chunkCount == 0)
    #expect(snapshot.resumeCursor == ResumeCursor(activeSessionId: "bot-beta", eventSequence: 3))

    var failing = SnapshotAssembler(activeSessionId: "bot-beta")
    let streamData = try JSONValue.fromString(#"""
    {"activeSessionId": "bot-beta", "snapshotStream": {"id": "bot-beta-g1-1"}}
    """#)
    _ = failing.applyAttachResponse(streamData)
    guard case let .event(failFrame) = DaemonLine.decode(
        line: #"{"type":"session_snapshot_failed","activeSessionId":"bot-beta","snapshotId":"bot-beta-g1-1","error":"worker gone"}"#
    ) else {
        Issue.record("failed to decode failure frame")
        return
    }
    #expect(failing.applyEvent(failFrame) == .failed("worker gone"))
}
