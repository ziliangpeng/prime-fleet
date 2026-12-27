import Foundation
import Testing
@testable import FleetCore

// Issue #331 WP5: the full-snapshot proof. A production-shaped attach over a
// fake Unix socket is proven; breaking exactly one condition of the proof
// table makes it not proven while display keeps working. The verdict comes
// from raw wire facts only, so two scripts with identical assembled output
// can differ in proof.

private enum ProofRig {
    static let liveID = "fake-root-1"
    static let durableID = "fake-durable-1"
    static let streamID = "fake-root-1-g1-5"
    static let workerID = "fake-instance-1"

    static let firstMessage = #"{"role":"user","content":"Hello from a fake bot."}"#
    static let secondMessage = #"{"role":"assistant","content":[{"type":"text","text":"OK"}]}"#

    static func quoted(_ text: String) -> String { "\"\(text)\"" }

    static func cursorText(generation: String = "g1", sequenceText: String = "5") -> String {
        #"{"generation":"\#(generation)","sequence":\#(sequenceText)}"#
    }

    /// The snapshot header, as the begin frame and the response `data` carry it.
    static func headerText(
        activeID: String = liveID,
        stateActiveID: String = liveID,
        stateSessionID: String = durableID,
        summaryActiveID: String = liveID,
        summarySessionID: String = durableID,
        depthText: String = "0",
        runtimeKind: String? = "top-level",
        childMarker: Bool = false,
        workerState: String = "ready",
        workerID: String? = workerID,
        parentPath: Bool = false,
        historyText: String? = nil,
        lastEventSequenceText: String? = "5",
        cursor: String? = cursorText()
    ) -> String {
        var fields = #"{"activeSessionId":"\#(activeID)""#
        fields += #","state":{"activeSessionId":"\#(stateActiveID)","sessionId":"\#(stateSessionID)","sessionFile":"/tmp/fake-root-1.jsonl"}"#
        fields += #","summary":{"activeSessionId":"\#(summaryActiveID)","sessionId":"\#(summarySessionID)","rlmDepth":\#(depthText),"activity":"idle""#
        if let runtimeKind {
            fields += #","runtimeKind":"\#(runtimeKind)""#
        }
        if childMarker {
            fields += #","rlmChildId":"fake-child""#
        }
        if parentPath {
            fields += #","parentSessionPath":"/tmp/fake-parent.jsonl""#
        }
        fields += #","workerState":"\#(workerState)""#
        if let workerID {
            fields += #","workerInstanceId":"\#(workerID)""#
        }
        fields += "}"
        if let historyText {
            fields += #","historyBeforeEntryId":\#(historyText)"#
        }
        if let lastEventSequenceText {
            fields += #","lastEventSequence":\#(lastEventSequenceText)"#
        }
        if let cursor {
            fields += #","lastEventCursor":\#(cursor)"#
        }
        return fields + "}"
    }

    static func responseData(
        activeID: String? = liveID,
        streamID: String = streamID,
        messageCountText: String = "2",
        lastEventSequenceText: String? = "5",
        cursor: String? = cursorText(),
        historyText: String? = nil,
        snapshot: String? = headerText()
    ) -> String {
        var fields = "{"
        if let activeID {
            fields += #""activeSessionId":"\#(activeID)","#
        }
        if let snapshot {
            fields += #""snapshot":\#(snapshot),"#
        }
        fields += #""snapshotStream":{"id":"\#(streamID)","messageCount":\#(messageCountText),"targetChunkBytes":524288}"#
        if let historyText {
            fields += #","historyBeforeEntryId":\#(historyText)"#
        }
        if let lastEventSequenceText {
            fields += #","lastEventSequence":\#(lastEventSequenceText)"#
        }
        if let cursor {
            fields += #","lastEventCursor":\#(cursor)"#
        }
        return fields + "}"
    }

    static func beginLine(
        snapshot: String = headerText(),
        messageCountText: String = "2",
        purpose: String? = "attach",
        activeID: String = liveID,
        snapshotID: String? = streamID
    ) -> String {
        var fields = #"{"type":"session_snapshot_begin","activeSessionId":"\#(activeID)""#
        if let snapshotID {
            fields += #","snapshotId":"\#(snapshotID)""#
        }
        fields += #","snapshot":\#(snapshot),"messageCount":\#(messageCountText)"#
        if let purpose {
            fields += #","purpose":"\#(purpose)""#
        }
        return fields + "}"
    }

    static func chunkLine(
        position: Int,
        indexText: String? = nil,
        includeIndex: Bool = true,
        activeID: String? = liveID,
        snapshotID: String? = streamID,
        includeMessages: Bool = true
    ) -> String {
        var fields = #"{"type":"session_snapshot_chunk""#
        if let activeID {
            fields += #","activeSessionId":"\#(activeID)""#
        }
        if let snapshotID {
            fields += #","snapshotId":"\#(snapshotID)""#
        }
        if includeIndex {
            fields += #","index":\#(indexText ?? "\(position)")"#
        }
        if includeMessages {
            fields += #","messages":[\#(position == 0 ? firstMessage : secondMessage)]"#
        }
        return fields + "}"
    }

    static func endLine(
        chunkCountText: String = "2",
        lastEventSequenceText: String? = "5",
        cursor: String? = cursorText(),
        activeID: String = liveID,
        snapshotID: String = streamID
    ) -> String {
        var fields = #"{"type":"session_snapshot_end","activeSessionId":"\#(activeID)","snapshotId":"\#(snapshotID)","chunkCount":\#(chunkCountText)"#
        if let lastEventSequenceText {
            fields += #","lastEventSequence":\#(lastEventSequenceText)"#
        }
        if let cursor {
            fields += #","lastEventCursor":\#(cursor)"#
        }
        return fields + "}"
    }

    static func script() -> ProofScript {
        ProofScript(
            responseData: responseData(),
            frameLines: [beginLine(), chunkLine(position: 0), chunkLine(position: 1), endLine()],
            resumeCursor: nil,
            capabilities: nil,
            durableSessionId: durableID
        )
    }
}

private struct ProofScript {
    var responseData: String
    var frameLines: [String]
    var resumeCursor: ResumeCursor?
    var capabilities: [String]?
    var durableSessionId: String?
}

/// One broken condition per case; everything else stays exactly as the
/// proven fixture.
private enum SnapshotBreak: String, CaseIterable {
    case resumeCursorSent
    case windowedSnapshotCapability
    case responseActiveSessionIdAbsent
    case responseActiveSessionIdForeign
    case responseStreamIdEmpty
    case chunkForeignActiveSessionId
    case chunkMissingSnapshotId
    case duplicateBegin
    case chunkBeforeBegin
    case beginPurposeReplay
    case chunkMessagesAbsent
    case dataMessageCountWrong
    case beginMessageCountWrong
    case beginCursorMissing
    case endLastEventSequenceMissing
    case cursorGenerationMismatch
    case summaryLiveIDForeign
    case durableIDNotCaptured
    case stateSessionIDForeign
    case summaryChildMarker
    case summaryRuntimeKindSubagent
    case summaryWorkerStateStarting
    case summaryWorkerInstanceMissing
    case summaryDepthOne
    case historyBeforeInSnapshot
    case historyBeforeInData

    var script: ProofScript {
        var script = ProofRig.script()
        switch self {
        case .resumeCursorSent:
            script.resumeCursor = ResumeCursor(generation: "g1", sequence: 4)
        case .windowedSnapshotCapability:
            script.capabilities = defaultAttachCapabilities + ["windowed_snapshot"]
        case .responseActiveSessionIdAbsent:
            // The assembler falls back to the requested id; the proof must not.
            script.responseData = ProofRig.responseData(activeID: nil)
        case .responseActiveSessionIdForeign:
            script.responseData = ProofRig.responseData(activeID: "other-root")
        case .responseStreamIdEmpty:
            script.responseData = ProofRig.responseData(streamID: "")
            script.frameLines = [
                ProofRig.beginLine(snapshotID: ""),
                ProofRig.chunkLine(position: 0, snapshotID: ""),
                ProofRig.chunkLine(position: 1, snapshotID: ""),
                ProofRig.endLine(snapshotID: ""),
            ]
        case .chunkForeignActiveSessionId:
            script.frameLines[2] = ProofRig.chunkLine(position: 1, activeID: "other-root")
        case .chunkMissingSnapshotId:
            script.frameLines[2] = ProofRig.chunkLine(position: 1, snapshotID: nil)
        case .duplicateBegin:
            script.frameLines = [
                ProofRig.beginLine(), ProofRig.beginLine(),
                ProofRig.chunkLine(position: 0), ProofRig.chunkLine(position: 1),
                ProofRig.endLine(),
            ]
        case .chunkBeforeBegin:
            script.frameLines = [
                ProofRig.chunkLine(position: 0), ProofRig.beginLine(),
                ProofRig.chunkLine(position: 1), ProofRig.endLine(),
            ]
        case .beginPurposeReplay:
            script.frameLines[0] = ProofRig.beginLine(purpose: "replay")
        case .chunkMessagesAbsent:
            script.frameLines[2] = ProofRig.chunkLine(position: 1, includeMessages: false)
        case .dataMessageCountWrong:
            script.responseData = ProofRig.responseData(messageCountText: "3")
        case .beginMessageCountWrong:
            script.frameLines[0] = ProofRig.beginLine(messageCountText: "3")
        case .beginCursorMissing:
            script.frameLines[0] = ProofRig.beginLine(
                snapshot: ProofRig.headerText(cursor: nil)
            )
        case .endLastEventSequenceMissing:
            // The assembler falls back to the response; the proof must not.
            script.frameLines[3] = ProofRig.endLine(lastEventSequenceText: nil)
        case .cursorGenerationMismatch:
            script.responseData = ProofRig.responseData(cursor: ProofRig.cursorText(generation: "g2"))
        case .summaryLiveIDForeign:
            script.frameLines[0] = ProofRig.beginLine(
                snapshot: ProofRig.headerText(summaryActiveID: "other-root")
            )
        case .durableIDNotCaptured:
            script.durableSessionId = nil
        case .stateSessionIDForeign:
            script.frameLines[0] = ProofRig.beginLine(
                snapshot: ProofRig.headerText(stateSessionID: "other-durable")
            )
        case .summaryChildMarker:
            script.frameLines[0] = ProofRig.beginLine(
                snapshot: ProofRig.headerText(childMarker: true)
            )
        case .summaryRuntimeKindSubagent:
            script.frameLines[0] = ProofRig.beginLine(
                snapshot: ProofRig.headerText(runtimeKind: "subagent")
            )
        case .summaryWorkerStateStarting:
            script.frameLines[0] = ProofRig.beginLine(
                snapshot: ProofRig.headerText(workerState: "starting")
            )
        case .summaryWorkerInstanceMissing:
            script.frameLines[0] = ProofRig.beginLine(
                snapshot: ProofRig.headerText(workerID: nil)
            )
        case .summaryDepthOne:
            script.frameLines[0] = ProofRig.beginLine(
                snapshot: ProofRig.headerText(depthText: "1")
            )
        case .historyBeforeInSnapshot:
            script.frameLines[0] = ProofRig.beginLine(
                snapshot: ProofRig.headerText(historyText: #""entry-9""#)
            )
        case .historyBeforeInData:
            script.responseData = ProofRig.responseData(
                snapshot: ProofRig.headerText(historyText: #""entry-9""#)
            )
        }
        return script
    }
}

private func attachOverSocket(_ script: ProofScript) async throws -> DaemonSnapshot {
    let server = try ScriptedSnapshotDaemon(
        responseData: script.responseData,
        linesAfterResponse: script.frameLines
    )
    defer { server.stop() }
    let client = DaemonClient(socketPath: server.socketPath, clientId: "proof-test")
    defer { client.disconnect() }
    try client.connect(timeout: 5)
    return try await client.attach(
        activeSessionId: ProofRig.liveID,
        capabilities: script.capabilities ?? defaultAttachCapabilities,
        resumeCursor: script.resumeCursor,
        durableSessionId: script.durableSessionId,
        timeout: 5
    )
}

@Test func fullSnapshotProofProvesProductionShapedAttachOverSocket() async throws {
    let snapshot = try await attachOverSocket(ProofRig.script())
    #expect(snapshot.messages.count == 2)
    #expect(snapshot.proof != nil)
    #expect(snapshot.proof?.proven == true)
    #expect(snapshot.proof?.facts.durableSessionId == ProofRig.durableID)
    #expect(snapshot.proof?.facts.frames.count == 4)
}

@Test(arguments: SnapshotBreak.allCases)
private func fullSnapshotProofFailsWhenExactlyOneConditionBreaks(_ snapshotBreak: SnapshotBreak) async throws {
    let snapshot = try await attachOverSocket(snapshotBreak.script)
    // Display keeps working in every broken shape; only the verdict flips.
    #expect(snapshot.proof != nil)
    #expect(snapshot.proof?.proven == false, "\(snapshotBreak.rawValue) must not be proven")
}

/// Incomplete chunk streams (issue #325) never reach a proof verdict: the
/// assembler fails the attach outright, so a truncated transcript cannot be
/// installed as a displayable, unproven snapshot.
private enum SnapshotIncomplete: String, CaseIterable {
    case duplicateChunkIndex
    case missingChunkIndex
    case negativeChunkIndex
    case endChunkCountWrong

    var script: ProofScript {
        var script = ProofRig.script()
        switch self {
        case .duplicateChunkIndex:
            // The third frame reuses index 0; the delivered set still looks
            // contiguous, so only the recorded repeat catches it.
            script.frameLines[2] = ProofRig.chunkLine(position: 1, indexText: "0")
        case .missingChunkIndex:
            script.frameLines[2] = ProofRig.chunkLine(position: 1, indexText: "2")
        case .negativeChunkIndex:
            script.frameLines[2] = ProofRig.chunkLine(position: 1, indexText: "-1")
        case .endChunkCountWrong:
            script.frameLines[3] = ProofRig.endLine(chunkCountText: "3")
        }
        return script
    }
}

@Test(arguments: SnapshotIncomplete.allCases)
private func snapshotCompletenessFailsIncompleteChunkStreams(_ incomplete: SnapshotIncomplete) async {
    do {
        _ = try await attachOverSocket(incomplete.script)
        Issue.record("\(incomplete.rawValue) must fail the attach")
    } catch let DaemonClient.ClientError.snapshotFailed(reason) {
        #expect(!reason.isEmpty)
    } catch {
        Issue.record("\(incomplete.rawValue) failed with an unexpected error: \(error)")
    }
}

@Test func snapshotCompletenessIsTimingIndependentForForeignSessionChunks() async throws {
    // The same bytes must give the same verdict whether the reader buffers
    // them before the attach response or delivers them after it: once the
    // response names the stream, frames are matched by snapshot id, never
    // dropped by session id first (a daemon stamps frames with the worker's
    // resolved id, which may differ from the requested one).
    let frames = [
        ProofRig.beginLine(),
        ProofRig.chunkLine(position: 0),
        ProofRig.chunkLine(position: 1, activeID: "other-root"),
        ProofRig.endLine(),
    ]
    for buffered in [false, true] {
        let server = try ScriptedSnapshotDaemon(
            linesBeforeResponse: buffered ? frames : [],
            responseData: ProofRig.responseData(),
            linesAfterResponse: buffered ? [] : frames
        )
        defer { server.stop() }
        let client = DaemonClient(socketPath: server.socketPath, clientId: "proof-test")
        defer { client.disconnect() }
        try client.connect(timeout: 5)
        let snapshot = try await client.attach(
            activeSessionId: ProofRig.liveID,
            durableSessionId: ProofRig.durableID,
            timeout: 5
        )
        #expect(snapshot.messages.count == 2, buffered ? "buffered delivery" : "direct delivery")
        #expect(snapshot.proof?.proven == false, buffered ? "buffered delivery" : "direct delivery")
    }
}

@Test func fullSnapshotProofProvesRootWithParentSessionPath() async throws {
    var script = ProofRig.script()
    script.frameLines[0] = ProofRig.beginLine(
        snapshot: ProofRig.headerText(parentPath: true)
    )
    let snapshot = try await attachOverSocket(script)
    #expect(snapshot.proof?.proven == true)
}

@Test func fullSnapshotProofProvesEmptyTranscript() async throws {
    var script = ProofRig.script()
    script.responseData = ProofRig.responseData(
        messageCountText: "0",
        snapshot: ProofRig.headerText()
    )
    script.frameLines = [
        ProofRig.beginLine(snapshot: ProofRig.headerText(), messageCountText: "0"),
        ProofRig.endLine(chunkCountText: "0"),
    ]
    let snapshot = try await attachOverSocket(script)
    #expect(snapshot.messages.isEmpty)
    #expect(snapshot.proof?.proven == true)
}

@Test func fullSnapshotProofAcceptsEquivalentWholeNumberForms() async throws {
    // `2`, `2.0` and `2e0` are the same count; same for the sequence 5.
    var script = ProofRig.script()
    script.responseData = ProofRig.responseData(
        messageCountText: "2.0",
        lastEventSequenceText: "5.0",
        cursor: ProofRig.cursorText(sequenceText: "5e0")
    )
    script.frameLines = [
        ProofRig.beginLine(
            snapshot: ProofRig.headerText(
                lastEventSequenceText: "5e0",
                cursor: ProofRig.cursorText(sequenceText: "5")
            ),
            messageCountText: "2e0"
        ),
        ProofRig.chunkLine(position: 0, indexText: "0.0"),
        ProofRig.chunkLine(position: 1, indexText: "1e0"),
        ProofRig.endLine(
            lastEventSequenceText: "5.0",
            cursor: ProofRig.cursorText(sequenceText: "5e0")
        ),
    ]
    let snapshot = try await attachOverSocket(script)
    #expect(snapshot.messages.count == 2)
    #expect(snapshot.proof?.proven == true)
}

private enum IntegerTarget: String {
    case dataMessageCount
    case chunkIndex
    case cursorSequence

    /// The rejected forms, applied to this target's field.
    var rejectedForms: [(String)] {
        switch self {
        case .dataMessageCount: return ["2.5", "\"2\"", "true", "null", "-2", "2e30"]
        case .chunkIndex: return ["0.5", "\"0\"", "true", "null", "1e30"]
        case .cursorSequence: return ["5.5", "\"5\"", "true", "null", "-5", "5e30"]
        }
    }

    func script(form: String) -> ProofScript {
        var script = ProofRig.script()
        switch self {
        case .dataMessageCount:
            script.responseData = ProofRig.responseData(messageCountText: form)
        case .chunkIndex:
            script.frameLines[2] = ProofRig.chunkLine(position: 1, indexText: form)
        case .cursorSequence:
            script.responseData = ProofRig.responseData(cursor: ProofRig.cursorText(sequenceText: form))
        }
        return script
    }
}

@Test(arguments: [.dataMessageCount, .chunkIndex, .cursorSequence] as [IntegerTarget])
private func fullSnapshotProofRejectsNonWholeNumberForms(target: IntegerTarget) async throws {
    for form in target.rejectedForms {
        let snapshot = try await attachOverSocket(target.script(form: form))
        #expect(snapshot.proof?.proven == false, "\(target.rawValue) \(form) must not be proven")
    }
}

@Test func fullSnapshotProofCannotComeFromAssembledFields() async throws {
    // Chunks without an index take the assembler's unindexed fallback: the
    // assembled messages are identical to the indexed fixture, yet the proof
    // is not proven — the verdict cannot be a function of the display fields.
    var script = ProofRig.script()
    script.frameLines = [
        ProofRig.beginLine(),
        ProofRig.chunkLine(position: 0, includeIndex: false),
        ProofRig.chunkLine(position: 1, includeIndex: false),
        ProofRig.endLine(),
    ]
    let snapshot = try await attachOverSocket(script)
    #expect(snapshot.messages.count == 2)
    #expect(snapshot.messages[0]["role"]?.stringValue == "user")
    #expect(snapshot.messages[1]["role"]?.stringValue == "assistant")
    #expect(snapshot.proof?.proven == false)
}

@Test func fullSnapshotProofIgnoresFramesAfterTheEndFrame() throws {
    // Span rule: the verdict covers frames up to the first end frame. A
    // later chunk still changes the assembled display (existing behavior)
    // but says nothing about the proof.
    var assembler = SnapshotAssembler(
        activeSessionId: ProofRig.liveID,
        durableSessionId: ProofRig.durableID
    )
    _ = assembler.applyAttachResponse(
        try JSONValue.fromString(ProofRig.responseData()),
        explicitSuccessfulAttach: true
    )
    var states: [SnapshotAssembler.State] = []
    for line in ProofRig.script().frameLines {
        guard case let .event(frame) = DaemonLine.decode(line: line) else {
            Issue.record("failed to decode fixture frame")
            return
        }
        states.append(assembler.applyEvent(frame))
    }
    guard case let .completed(first) = states.last else {
        Issue.record("expected completed snapshot")
        return
    }
    #expect(first.proof?.proven == true)

    let lateChunk = #"{"type":"session_snapshot_chunk","activeSessionId":"fake-root-1","snapshotId":"fake-root-1-g1-5","index":2,"messages":[{"role":"user","content":"late"}]}"#
    guard case let .event(lateFrame) = DaemonLine.decode(line: lateChunk) else {
        Issue.record("failed to decode late chunk")
        return
    }
    _ = assembler.applyEvent(lateFrame)
    guard case let .completed(updated) = assembler.currentState() else {
        Issue.record("expected updated snapshot")
        return
    }
    #expect(updated.messages.count == 3)
    #expect(updated.proof?.proven == true)
}
