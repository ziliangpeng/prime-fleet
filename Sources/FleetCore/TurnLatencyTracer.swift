import Foundation

/// Writes only typed timing and count fields, never the transcript or daemon payloads.
public final class TurnLatencyTracer: Sendable {
    static let maximumFileBytes: UInt64 = 5_000_000
    public static var defaultLogURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/PrimeFleet/turn-latency.jsonl")
    }

    private let queue = DispatchQueue(label: "PrimeFleet.turn-latency", qos: .utility)
    private let sink: @Sendable (Data) throws -> Void

    public convenience init(logURL: URL = TurnLatencyTracer.defaultLogURL) {
        self.init { line in try Self.append(line, to: logURL) }
    }

    /// Receives one encoded line, including its newline, on a serial background queue.
    public init(sink: @escaping @Sendable (Data) throws -> Void) {
        self.sink = sink
    }

    /// Waits for already enqueued writes without blocking the caller (used by tests).
    func drain() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    private func record(_ record: Record) {
        queue.async { [sink] in
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard var line = try? encoder.encode(record) else { return }
            line.append(0x0A)
            try? sink(line)
        }
    }

    private static func append(_ line: Data, to url: URL) throws {
        guard UInt64(line.count) <= maximumFileBytes else { return }
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if manager.fileExists(atPath: url.path) {
            let attrs = try manager.attributesOfItem(atPath: url.path)
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            if size > maximumFileBytes - UInt64(line.count) {
                let previous = url.appendingPathExtension("1")
                if manager.fileExists(atPath: previous.path) { try manager.removeItem(at: previous) }
                try manager.moveItem(at: url, to: previous)
            } else {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
                return
            }
        }
        try line.write(to: url, options: .atomic)
    }

    /// Scalar metadata for one traced send (issue #227): the durable session
    /// id, the active model, and the thinking level at send time. All fields
    /// are optional and omitted when unknown; none is ever a display name or
    /// a transcript payload.
    struct SendMetadata: Equatable, Sendable {
        let sessionId: String?
        let model: String?
        let thinkingLevel: String?

        /// Resolves the scalars from a sidebar row. `sessionId` is kept only
        /// when it is a durable id: session rows are keyed by theirs, while a
        /// bot row whose `sessionId` equals its key only carries the bot-name
        /// fallback (no durable id), which is never logged. `model` is
        /// `provider/id` when both are known, else the bare id. A blank
        /// thinking level resolves to `nil`.
        static func from(entry: SidebarEntry) -> SendMetadata {
            let durable = entry.durableSessionId.flatMap { id -> String? in
                let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            let model: String?
            if let id = entry.status?.modelId, !id.isEmpty {
                if let provider = entry.status?.modelProvider, !provider.isEmpty {
                    model = "\(provider)/\(id)"
                } else {
                    model = id
                }
            } else {
                model = nil
            }
            let level = entry.status?.thinkingLevel?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return SendMetadata(
                sessionId: durable.flatMap { $0.isEmpty ? nil : $0 },
                model: model,
                thinkingLevel: level.flatMap { $0.isEmpty ? nil : $0 }
            )
        }
    }

    enum EventKind: String, Codable, Sendable {
        case agentStart = "agent_start", agentEnd = "agent_end"
        case turnStart = "turn_start", turnEnd = "turn_end"
        case messageStart = "message_start", messageUpdate = "message_update", messageEnd = "message_end"
        case toolStart = "tool_execution_start", toolUpdate = "tool_execution_update", toolEnd = "tool_execution_end"
        case other
    }

    enum Outcome: String, Codable, Sendable {
        case completed, aborted, failed, unobserved
    }

    struct Record: Codable, Sendable {
        let turnTraceId: UUID
        let sendClicked: Date
        let wasOffline: Bool
        let wasBusy: Bool
        let sendMode: SendMode
        let sessionId: String?
        let model: String?
        let thinkingLevel: String?
        var sendToPendingMs: Double?
        var sendToWakeMs: Double?
        var sendToAcceptedMs: Double?
        var sendToFirstEventMs: Double?
        var eventKind: EventKind?
        var sendToFirstReasoningMs: Double?
        var sendToFirstTextMs: Double?
        var sendToDoneMs: Double?
        var toolCount = 0
        var coalescerDropCount = 0
        var outcome: Outcome?
        var abortClicked: Bool?
        var abortVisualStoppedMs: Double?

        enum CodingKeys: String, CodingKey {
            case turnTraceId, wasOffline, wasBusy, sendMode, eventKind, toolCount, coalescerDropCount, outcome
            case sessionId, model, thinkingLevel
            case sendClicked = "send_clicked"
            case sendToPendingMs = "send_to_pending_ms"
            case sendToWakeMs = "send_to_wake_ms"
            case sendToAcceptedMs = "send_to_accepted_ms"
            case sendToFirstEventMs = "send_to_first_event_ms"
            case sendToFirstReasoningMs = "send_to_first_reasoning_ms"
            case sendToFirstTextMs = "send_to_first_text_ms"
            case sendToDoneMs = "send_to_done_ms"
            case abortClicked = "abort_clicked"
            case abortVisualStoppedMs = "abort_visual_stopped_ms"
        }
    }

    @MainActor
    final class Turn {
        private let tracer: TurnLatencyTracer
        private let started: ContinuousClock.Instant
        private var record: Record
        private var sendResolved = false
        private var written = false
        private var terminalHint: Outcome?
        private var lastStepEnd: ContinuousClock.Instant?
        private(set) var dispatchedAt: ContinuousClock.Instant?

        var id: UUID { record.turnTraceId }
        var wasBusy: Bool { record.wasBusy }
        var mode: SendMode { record.sendMode }
        var needsProjection: Bool { record.sendToFirstReasoningMs == nil || record.sendToFirstTextMs == nil }

        init(tracer: TurnLatencyTracer, wasOffline: Bool, wasBusy: Bool, mode: SendMode,
             sessionId: String? = nil, model: String? = nil, thinkingLevel: String? = nil,
             startedAt: ContinuousClock.Instant = .now, clickedAt: Date = Date()) {
            self.tracer = tracer
            started = startedAt
            record = Record(turnTraceId: UUID(), sendClicked: clickedAt, wasOffline: wasOffline,
                            wasBusy: wasBusy, sendMode: mode,
                            sessionId: sessionId, model: model, thinkingLevel: thinkingLevel)
        }

        func pendingShown(at instant: ContinuousClock.Instant = .now) { record.sendToPendingMs = elapsed(to: instant) }
        func woke() { record.sendToWakeMs = elapsed() }
        func dispatched(at boundary: ContinuousClock.Instant = .now) { dispatchedAt = boundary }

        func accepted() {
            record.sendToAcceptedMs = elapsed()
            sendResolved = true
            writeIfReady()
        }

        func sendFailed() {
            sendResolved = true
            finish(.failed)
        }

        func received(kind: EventKind, at instant: ContinuousClock.Instant, drops: Int = 0) {
            guard let dispatchedAt, instant >= dispatchedAt, record.outcome == nil else { return }
            if record.sendToFirstEventMs == nil {
                record.sendToFirstEventMs = elapsed(to: instant)
                record.eventKind = kind
            }
            record.coalescerDropCount += drops
            if kind == .toolStart { record.toolCount += 1 }
        }

        func projected(reasoning: Bool, text: Bool) {
            if reasoning, record.sendToFirstReasoningMs == nil { record.sendToFirstReasoningMs = elapsed() }
            if text, record.sendToFirstTextMs == nil { record.sendToFirstTextMs = elapsed() }
        }

        func noteStep(outcome: Outcome?, endedAt: ContinuousClock.Instant? = nil) {
            if let outcome { terminalHint = outcome }
            if let endedAt { lastStepEnd = endedAt }
        }

        func finished(at instant: ContinuousClock.Instant) {
            finish(terminalHint ?? .completed, at: instant)
        }

        func replacedByNextUserMessage() {
            if let lastStepEnd {
                finished(at: lastStepEnd)
            } else {
                finish(terminalHint ?? .unobserved)
            }
        }

        func finish(_ outcome: Outcome, at instant: ContinuousClock.Instant = .now) {
            if record.outcome == nil || (record.outcome == .unobserved && outcome == .failed) {
                record.outcome = outcome
                if outcome != .unobserved { record.sendToDoneMs = elapsed(to: instant) }
            }
            writeIfReady()
        }

        private func writeIfReady() {
            guard !written, sendResolved, record.outcome != nil else { return }
            written = true
            tracer.record(record)
        }

        private func elapsed(to instant: ContinuousClock.Instant = .now) -> Double {
            let parts = started.duration(to: instant).components
            return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1_000_000_000_000_000
        }
    }
}
