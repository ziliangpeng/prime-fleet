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
