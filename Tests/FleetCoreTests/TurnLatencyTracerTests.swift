import Foundation
import Testing
@testable import FleetCore

@Test @MainActor func turnLatencyWaitsForAcceptanceIfStreamFinishesFirst() async throws {
    let lines = TraceLines()
    let tracer = TurnLatencyTracer(sink: lines.append)
    let turn = TurnLatencyTracer.Turn(tracer: tracer, wasOffline: false, wasBusy: false, mode: .steer)
    turn.pendingShown()
    turn.dispatched()
    turn.received(kind: .messageStart, at: .now)
    turn.finished(at: .now)
    await tracer.drain()
    #expect(lines.values.isEmpty)
    turn.accepted()
    turn.finished(at: .now)
    await tracer.drain()
    let line = try #require(lines.values.first)
    #expect(lines.values.count == 1)
    let row = try decodeTrace(line)
    #expect(row.outcome == .completed)
    let done = try #require(row.sendToDoneMs)
    let accepted = try #require(row.sendToAcceptedMs)
    #expect(done <= accepted)
    #expect(row.sendToFirstReasoningMs == nil && row.sendToFirstTextMs == nil)
}

@Test @MainActor func turnLatencySinkFailureDoesNotStopLaterWrites() async throws {
    let lines = TraceLines()
    let tracer = TurnLatencyTracer { line in
        if try decodeTrace(line).outcome == .failed { throw CocoaError(.fileWriteUnknown) }
        lines.append(line)
    }
    let failed = TurnLatencyTracer.Turn(tracer: tracer, wasOffline: true, wasBusy: false, mode: .steer)
    failed.pendingShown()
    failed.sendFailed()
    let detached = TurnLatencyTracer.Turn(tracer: tracer, wasOffline: false, wasBusy: false, mode: .steer)
    detached.pendingShown()
    detached.finish(.unobserved)
    detached.accepted()
    await tracer.drain()
    #expect(lines.values.count == 1)
    let row = try decodeTrace(try #require(lines.values.first))
    #expect(row.outcome == .unobserved)
    #expect(row.sendToDoneMs == nil && row.sendToAcceptedMs != nil)
}

@Test @MainActor func turnLatencyRotatesAtFiveMBAndOnlyKeepsOnePredecessor() async throws {
    let manager = FileManager.default
    let dir = manager.temporaryDirectory.appendingPathComponent("fake-latency-\(UUID())", isDirectory: true)
    try manager.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: dir) }
    let log = dir.appendingPathComponent("turn-latency.jsonl")
    let previous = log.appendingPathExtension("1")
    let tracer = TurnLatencyTracer(logURL: log)
    let cap = 5_000_000
    // Pad a valid JSON record with whitespace to exactly the production cap.
    var full = Data("{}".utf8)
    full.append(Data(repeating: 0x20, count: cap - 3))
    full.append(0x0A)
    try full.write(to: log)
    try Data(#"{"old":true}"#.utf8).write(to: previous)

    let turn = TurnLatencyTracer.Turn(tracer: tracer, wasOffline: false, wasBusy: false, mode: .steer)
    turn.accepted()
    turn.finished(at: .now)
    await tracer.drain()
    let next = TurnLatencyTracer.Turn(tracer: tracer, wasOffline: false, wasBusy: false, mode: .steer)
    next.accepted()
    next.finished(at: .now)
    await tracer.drain()

    let active = try Data(contentsOf: log)
    let older = try Data(contentsOf: previous)
    let records = active.split(separator: 0x0A)
    #expect(records.count == 2 && active.count < cap)
    #expect(try records.map { try decodeTrace(Data($0)).turnTraceId } == [turn.id, next.id])
    #expect(older == full)
    #expect(try Set(manager.contentsOfDirectory(atPath: dir.path)) == [log.lastPathComponent, previous.lastPathComponent])
}

@Test @MainActor func turnLatencySerializesSendMetadataWhenPresent() async throws {
    let lines = TraceLines()
    let tracer = TurnLatencyTracer(sink: lines.append)
    let turn = TurnLatencyTracer.Turn(
        tracer: tracer, wasOffline: false, wasBusy: false, mode: .steer,
        sessionId: "11111111-2222-4333-8444-555555555555",
        model: "provider-alpha/model-beta",
        thinkingLevel: "medium"
    )
    turn.pendingShown()
    turn.accepted()
    turn.finished(at: .now)
    await tracer.drain()
    let line = try #require(lines.values.first)
    let row = try decodeTrace(line)
    #expect(row.sessionId == "11111111-2222-4333-8444-555555555555")
    #expect(row.model == "provider-alpha/model-beta")
    #expect(row.thinkingLevel == "medium")
    let raw = String(decoding: line, as: UTF8.self)
    #expect(raw.contains("\"sessionId\"") && raw.contains("\"model\"") && raw.contains("\"thinkingLevel\""))
}

@Test @MainActor func turnLatencyOmitsSendMetadataWhenNil() async throws {
    let lines = TraceLines()
    let tracer = TurnLatencyTracer(sink: lines.append)
    let turn = TurnLatencyTracer.Turn(tracer: tracer, wasOffline: false, wasBusy: false, mode: .steer)
    turn.pendingShown()
    turn.accepted()
    turn.finished(at: .now)
    await tracer.drain()
    let line = try #require(lines.values.first)
    let row = try decodeTrace(line)
    #expect(row.sessionId == nil && row.model == nil && row.thinkingLevel == nil)
    let raw = String(decoding: line, as: UTF8.self)
    #expect(!raw.contains("\"sessionId\"") && !raw.contains("\"model\"") && !raw.contains("\"thinkingLevel\""))
}

@Test func sendMetadataUsesDurableSessionIdAndFormatsModel() {
    let session = SidebarEntry(
        kind: .sessions, key: "11111111-2222-4333-8444-555555555555",
        status: SessionStatus(modelId: "model-beta", modelProvider: "provider-alpha", thinkingLevel: "high")
    )
    #expect(TurnLatencyTracer.SendMetadata.from(entry: session) ==
        TurnLatencyTracer.SendMetadata(
            sessionId: "11111111-2222-4333-8444-555555555555",
            model: "provider-alpha/model-beta",
            thinkingLevel: "high"
        ))

    let bareId = SidebarEntry(
        kind: .sessions, key: "session-id-2",
        status: SessionStatus(modelId: "model-beta", modelProvider: "")
    )
    #expect(TurnLatencyTracer.SendMetadata.from(entry: bareId).model == "model-beta")

    let unknown = SidebarEntry(kind: .sessions, key: "session-id-3")
    let unknownMetadata = TurnLatencyTracer.SendMetadata.from(entry: unknown)
    #expect(unknownMetadata.model == nil && unknownMetadata.thinkingLevel == nil)

    let blankLevel = SidebarEntry(
        kind: .sessions, key: "session-id-4",
        status: SessionStatus(modelId: "model-beta", thinkingLevel: "  ")
    )
    let blankMetadata = TurnLatencyTracer.SendMetadata.from(entry: blankLevel)
    #expect(blankMetadata.model == "model-beta" && blankMetadata.thinkingLevel == nil)
}

@Test func sendMetadataNeverLogsBotDisplayNameAsSessionId() {
    // A bot row without a durable session id falls back to the bot name as
    // its `sessionId`; that display name must never reach the trace.
    let fallback = SidebarEntry(kind: .bots, key: "bot-alpha", displayName: "Bot Alpha")
    #expect(TurnLatencyTracer.SendMetadata.from(entry: fallback).sessionId == nil)

    // A bot row with a durable id (distinct from its bot-name key) passes it.
    let durable = SidebarEntry(kind: .bots, key: "bot-alpha", sessionId: "durable-session-id")
    #expect(TurnLatencyTracer.SendMetadata.from(entry: durable).sessionId == "durable-session-id")

    // A session row with an explicit durable id passes it.
    let sessionRow = SidebarEntry(kind: .sessions, key: "session-id-1")
    #expect(TurnLatencyTracer.SendMetadata.from(entry: sessionRow).sessionId == "session-id-1")
}

@Test func sendMetadataOmitsLiveAliasWhenSessionsRowLacksDurableId() {
    let aliasOnly = DaemonSessionInfo(
        activeSessionId: "live-alias-only",
        sessionId: nil,
        name: nil,
        lifecycle: "live",
        rlmDepth: 0,
        firstMessage: "Hello",
        status: SessionStatus(modelId: "model-beta", modelProvider: "provider-alpha", thinkingLevel: "low")
    )
    let matchingDurable = DaemonSessionInfo(
        activeSessionId: "same-id-durable",
        sessionId: "same-id-durable",
        name: nil,
        lifecycle: "live",
        rlmDepth: 0,
        firstMessage: "Hello",
        status: nil
    )
    let rows = mergeSessions(sessions: [aliasOnly, matchingDurable], excludingBotSessionIds: [])
    let byKey = Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0) })

    let aliasRow = byKey["live-alias-only"]!
    #expect(aliasRow.durableSessionId == nil)
    #expect(TurnLatencyTracer.SendMetadata.from(entry: aliasRow).sessionId == nil)
    #expect(TurnLatencyTracer.SendMetadata.from(entry: aliasRow).model == "provider-alpha/model-beta")
    #expect(TurnLatencyTracer.SendMetadata.from(entry: aliasRow).thinkingLevel == "low")
    #expect(TurnLatencyTracer.SendMetadata.from(entry: aliasRow.withLiveState(
        activeSessionId: "live-alias-only", isOnline: true, isWorking: false, lastActivityAt: nil
    )).sessionId == nil)

    // When the daemon explicitly reports a durable id that equals activeSessionId, keep it.
    let durableRow = byKey["same-id-durable"]!
    #expect(durableRow.durableSessionId == "same-id-durable")
    #expect(TurnLatencyTracer.SendMetadata.from(entry: durableRow).sessionId == "same-id-durable")
}

private func decodeTrace(_ data: Data) throws -> TurnLatencyTracer.Record {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(TurnLatencyTracer.Record.self, from: data)
}

private final class TraceLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [Data] = []
    var values: [Data] { lock.withLock { lines } }
    func append(_ line: Data) { lock.withLock { lines.append(line) } }
}
