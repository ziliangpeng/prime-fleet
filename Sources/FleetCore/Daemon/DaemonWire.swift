import Foundation

/// Wire types of the Prime Agent daemon protocol v7 (0.10.x). The protocol
/// is JSONL on a local Unix socket: the daemon sends `daemon_hello`
/// immediately on connect, clients send `type: "command"` envelopes, and the
/// daemon answers with `type: "response"` frames matched by envelope id.
/// Everything else the daemon sends is an event (session transcript events,
/// streamed snapshot chunks, list progress, closing notices).

public let daemonProtocolName = "prime-agent.daemon"
public let daemonProtocolVersion: UInt64 = 7

/// `protocol` field of the envelope and hello.
public struct DaemonProtocolInfo: Equatable, Codable, Sendable {
    public var name: String
    public var version: UInt64

    public init(name: String = daemonProtocolName, version: UInt64 = daemonProtocolVersion) {
        self.name = name
        self.version = version
    }
}

/// `streamingBehavior` of the prompt family: `steer` inserts into the running
/// turn, `followUp` queues behind it.
public enum StreamingBehavior: String, Codable, Sendable {
    case steer
    case followUp = "followUp"
}

/// Resume cursor accepted on attach: the generation/sequence pair of the last
/// event the client applied, or the legacy bare `eventSequence`.
public struct ResumeCursor: Equatable, Codable, Sendable {
    public var activeSessionId: String?
    public var generation: String?
    public var sequence: UInt64?
    public var eventSequence: UInt64?

    public init(
        activeSessionId: String? = nil,
        generation: String? = nil,
        sequence: UInt64? = nil,
        eventSequence: UInt64? = nil
    ) {
        self.activeSessionId = activeSessionId
        self.generation = generation
        self.sequence = sequence
        self.eventSequence = eventSequence
    }

    enum CodingKeys: String, CodingKey {
        case activeSessionId, generation, sequence, eventSequence
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        activeSessionId = try container.decodeIfPresent(String.self, forKey: .activeSessionId)
        generation = try container.decodeIfPresent(String.self, forKey: .generation)
        sequence = try container.decodeIfPresent(UInt64.self, forKey: .sequence)
        eventSequence = try container.decodeIfPresent(UInt64.self, forKey: .eventSequence)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(activeSessionId, forKey: .activeSessionId)
        try container.encodeIfPresent(generation, forKey: .generation)
        try container.encodeIfPresent(sequence, forKey: .sequence)
        if sequence == nil {
            // The legacy shape only when the modern pair is absent.
            try container.encodeIfPresent(eventSequence, forKey: .eventSequence)
        }
    }
}

/// The command subset Prime Fleet needs. `json` mirrors the daemon's wire
/// shape exactly (snake_case `type`, camelCase fields).
public enum DaemonCommand: Equatable, Sendable {
    case list(all: Bool?)
    case create(sessionPath: String?, config: JSONValue?)
    case attach(
        activeSessionId: String,
        capabilities: [String],
        resumeCursor: ResumeCursor?
    )
    case detach(activeSessionId: String?)
    case prompt(
        activeSessionId: String,
        message: String,
        behavior: StreamingBehavior?,
        queueIfBusy: Bool?
    )
    case steer(activeSessionId: String, message: String)
    case followUp(activeSessionId: String, message: String)
    case kill(activeSessionId: String)
    case deleteSavedSession(sessionPath: String)
    case listSavedSessions
    case getAvailableModels(activeSessionId: String)
    case setModel(activeSessionId: String, provider: String, modelId: String)
    case setThinkingLevel(activeSessionId: String, level: String)
    case cronList(activeSessionId: String, includeInactive: Bool?)
    case getRlmChildren(activeSessionId: String)
    case getSessionStats(activeSessionId: String)
    case getCommands(activeSessionId: String)
    case startSideQuestion(activeSessionId: String, sideQuestionId: String, question: String,
                           previousTurns: [SideQuestionPreviousTurn])
    case abortSideQuestion(activeSessionId: String, sideQuestionId: String)

    /// The daemon's `type` tag for this command.
    public var type: String {
        switch self {
        case .list: return "list"
        case .create: return "create"
        case .attach: return "attach"
        case .detach: return "detach"
        case .prompt: return "prompt"
        case .steer: return "steer"
        case .followUp: return "follow_up"
        case .kill: return "kill"
        case .deleteSavedSession: return "delete_saved_session"
        case .listSavedSessions: return "list_saved_sessions"
        case .getAvailableModels: return "get_available_models"
        case .setModel: return "set_model"
        case .setThinkingLevel: return "set_thinking_level"
        case .cronList: return "cron_list"
        case .getRlmChildren: return "get_rlm_children"
        case .getSessionStats: return "get_session_stats"
        case .getCommands: return "get_commands"
        case .startSideQuestion: return "start_side_question"
        case .abortSideQuestion: return "abort_side_question"
        }
    }

    /// Fields after the `type` tag, camelCase like the daemon serializes them.
    public var json: JSONValue {
        var fields: [String: JSONValue] = ["type": .string(type)]
        switch self {
        case let .list(all):
            if let all { fields["all"] = .bool(all) }
        case let .create(sessionPath, config):
            if let sessionPath { fields["sessionPath"] = .string(sessionPath) }
            if let config { fields["config"] = config }
        case let .attach(activeSessionId, capabilities, resumeCursor):
            fields["activeSessionId"] = .string(activeSessionId)
            fields["capabilities"] = .array(capabilities.map { .string($0) })
            if let resumeCursor {
                fields["resumeCursor"] = resumeCursorJSON(resumeCursor)
            }
        case let .detach(activeSessionId):
            if let activeSessionId { fields["activeSessionId"] = .string(activeSessionId) }
        case let .prompt(activeSessionId, message, behavior, queueIfBusy):
            fields["activeSessionId"] = .string(activeSessionId)
            fields["message"] = .string(message)
            if let behavior { fields["streamingBehavior"] = .string(behavior.rawValue) }
            if let queueIfBusy { fields["queueIfBusy"] = .bool(queueIfBusy) }
        case let .steer(activeSessionId, message):
            fields["activeSessionId"] = .string(activeSessionId)
            fields["message"] = .string(message)
        case let .followUp(activeSessionId, message):
            fields["activeSessionId"] = .string(activeSessionId)
            fields["message"] = .string(message)
        case let .kill(activeSessionId):
            fields["activeSessionId"] = .string(activeSessionId)
        case let .deleteSavedSession(sessionPath):
            fields["sessionPath"] = .string(sessionPath)
        case .listSavedSessions:
            fields["scope"] = .string("all")
        case let .getAvailableModels(activeSessionId):
            fields["activeSessionId"] = .string(activeSessionId)
        case let .setModel(activeSessionId, provider, modelId):
            fields["activeSessionId"] = .string(activeSessionId)
            fields["provider"] = .string(provider)
            fields["modelId"] = .string(modelId)
        case let .setThinkingLevel(activeSessionId, level):
            fields["activeSessionId"] = .string(activeSessionId)
            fields["level"] = .string(level)
        case let .cronList(activeSessionId, includeInactive):
            fields["activeSessionId"] = .string(activeSessionId)
            if let includeInactive { fields["includeInactive"] = .bool(includeInactive) }
        case let .getRlmChildren(activeSessionId):
            fields["activeSessionId"] = .string(activeSessionId)
        case let .getSessionStats(activeSessionId):
            fields["activeSessionId"] = .string(activeSessionId)
        case let .getCommands(activeSessionId):
            fields["activeSessionId"] = .string(activeSessionId)
        case let .startSideQuestion(activeSessionId, sideQuestionId, question, previousTurns):
            fields["activeSessionId"] = .string(activeSessionId)
            fields["sideQuestionId"] = .string(sideQuestionId)
            fields["question"] = .string(question)
            if !previousTurns.isEmpty {
                fields["previousTurns"] = .array(previousTurns.map {
                    .object(["question": .string($0.question), "answer": .string($0.answer)])
                })
            }
        case let .abortSideQuestion(activeSessionId, sideQuestionId):
            fields["activeSessionId"] = .string(activeSessionId)
            fields["sideQuestionId"] = .string(sideQuestionId)
        }
        return .object(fields)
    }
}

/// Standard attach capabilities requested by Prime Fleet (matching `pa-tui`
/// with chunked snapshot delivery).
public let defaultAttachCapabilities: [String] = [
    "attach_snapshot",
    "event_sequence",
    "slim_attach",
    "chunked_snapshot",
]

/// `type: "command"` envelope wrapping one command.
public struct CommandEnvelope: Equatable, Sendable {
    public var id: String
    public var clientId: String
    public var protocolVersion: UInt64
    public var command: DaemonCommand

    public init(
        id: String,
        clientId: String,
        protocolVersion: UInt64 = daemonProtocolVersion,
        command: DaemonCommand
    ) {
        self.id = id
        self.clientId = clientId
        self.protocolVersion = protocolVersion
        self.command = command
    }

    public var json: JSONValue {
        .object([
            "type": .string("command"),
            "id": .string(id),
            "protocol": .object([
                "name": .string(daemonProtocolName),
                "version": .int(Int64(protocolVersion)),
            ]),
            "clientId": .string(clientId),
            "command": command.json,
        ])
    }
}

/// A `ResumeCursor` as the wire object attach carries.
func resumeCursorJSON(_ cursor: ResumeCursor) -> JSONValue {
    var fields: [String: JSONValue] = [:]
    if let activeSessionId = cursor.activeSessionId {
        fields["activeSessionId"] = .string(activeSessionId)
    }
    if let generation = cursor.generation {
        fields["generation"] = .string(generation)
    }
    if let sequence = cursor.sequence {
        fields["sequence"] = .int(Int64(sequence))
    }
    if cursor.sequence == nil, let eventSequence = cursor.eventSequence {
        fields["eventSequence"] = .int(Int64(eventSequence))
    }
    return .object(fields)
}

/// `type: "response"`: the outcome of one command.
public struct DaemonResponse: Equatable, Sendable {
    public var id: String?
    public var command: String
    public var success: Bool
    public var data: JSONValue?
    public var error: String?
    public var errorInfo: JSONValue?
    public var errorInfoCode: String? { errorInfo?["code"]?.stringValue }
    // The ordinary decoder supports old typeless responses; they are not
    // valid evidence at the guarded admission boundary.
    var isExplicitResponse = true

    public init(
        id: String? = nil,
        command: String,
        success: Bool,
        data: JSONValue? = nil,
        error: String? = nil,
        errorInfo: JSONValue? = nil
    ) {
        self.id = id
        self.command = command
        self.success = success
        self.data = data
        self.error = error
        self.errorInfo = errorInfo
    }

    public static func decode(from value: JSONValue) -> DaemonResponse? {
        guard value["type"]?.stringValue == "response" || value["type"] == nil,
            let command = value["command"]?.stringValue,
            let success = value["success"]?.boolValue
        else { return nil }
        var response = DaemonResponse(
            id: value["id"]?.stringValue,
            command: command,
            success: success,
            data: value["data"],
            error: value["error"]?.stringValue,
            errorInfo: value["errorInfo"]
        )
        let error = value["error"]
        response.isExplicitResponse = value["type"] == .string("response")
            && (error == nil || error == .null || (!success && error?.stringValue != nil))
        return response
    }

    /// Correlation by envelope ID is already enforced by `DaemonClient`.
    var strictSessionRows: [JSONValue]? {
        guard isExplicitResponse, command == "list", success else { return nil }
        return data?["sessions"]?.arrayValue
    }
}

/// One non-response frame from the daemon, kept as the raw JSON plus the
/// frame `type` the client dispatches on.
public struct DaemonEventFrame: Equatable, Sendable {
    public var type: String
    public var value: JSONValue
    var receivedAt: ContinuousClock.Instant = .now
    var firstCollapsedSequence: UInt64?

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.type == rhs.type && lhs.value == rhs.value
    }

    public init(type: String, value: JSONValue) {
        self.type = type
        self.value = value
    }

    public static func decode(from value: JSONValue) -> DaemonEventFrame? {
        guard let type = value["type"]?.stringValue, type != "response", type != "daemon_hello"
        else { return nil }
        return DaemonEventFrame(type: type, value: value)
    }

    /// Convenience accessors for the frame families the probe reports on.

    public var activeSessionId: String? { value["activeSessionId"]?.stringValue }

    /// `session_event`: the event sequence from `meta.sequence` (or
    /// `meta.cursor.sequence`), for reconnect cursors.
    public var eventSequence: UInt64? {
        guard let meta = value["meta"] else { return nil }
        return meta["sequence"]?.intValue.flatMap(UInt64.init(exactly:))
            ?? meta["cursor"]?["sequence"]?.intValue.flatMap(UInt64.init(exactly:))
    }

    public var eventGeneration: String? { value["meta"]?["cursor"]?["generation"]?.stringValue }

    /// `session_event`: the inner event's own `type` (`message_start`,
    /// `message_update`, `turn_end`, ...).
    public var sessionEventType: String? { value["event"]?["type"]?.stringValue }

    public var snapshotId: String? { value["snapshotId"]?.stringValue }

    public var sideQuestionTurn: SideQuestionTurn? {
        guard type == "side_question_event", let event = value["event"],
              let id = event["id"]?.stringValue,
              let question = event["question"]?.stringValue,
              let answer = event["answer"]?.stringValue,
              let status = event["status"]?.stringValue.flatMap(SideQuestionStatus.init(rawValue:))
        else { return nil }
        return SideQuestionTurn(id: id, question: question, answer: answer, status: status,
                                errorMessage: event["errorMessage"]?.stringValue)
    }
}

/// Decode one JSONL line from the daemon into a response, an event frame, or
/// the hello. Used by both `DaemonClient` and the unit tests.
public enum DaemonLine: Equatable, Sendable {
    case hello(JSONValue)
    case response(DaemonResponse)
    case event(DaemonEventFrame)

    public static func decode(line: String) -> DaemonLine? {
        guard let data = line.data(using: .utf8),
            let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return nil }
        if value["type"]?.stringValue == "daemon_hello" {
            return .hello(value)
        }
        if let response = DaemonResponse.decode(from: value) {
            return .response(response)
        }
        if let event = DaemonEventFrame.decode(from: value) {
            return .event(event)
        }
        return nil
    }
}

/// The assembled result of an `attach` command, whether delivered inline in
/// the attach response or streamed via `session_snapshot_begin` / `chunk` / `end`.
public struct DaemonSnapshot: Equatable, Sendable {
    public var activeSessionId: String
    public var sessionFile: String?
    public var snapshot: JSONValue
    public var messages: [JSONValue]
    public var lastEventSequence: UInt64?
    public var lastEventGeneration: String?
    public var chunkCount: Int
    // The ordinary activeSessionId may be synthesized from the request.
    var hasVerifiedAttachIdentity = false

    public init(
        activeSessionId: String,
        sessionFile: String?,
        snapshot: JSONValue,
        messages: [JSONValue],
        lastEventSequence: UInt64?,
        lastEventGeneration: String?,
        chunkCount: Int
    ) {
        self.activeSessionId = activeSessionId
        self.sessionFile = sessionFile
        self.snapshot = snapshot
        self.messages = messages
        self.lastEventSequence = lastEventSequence
        self.lastEventGeneration = lastEventGeneration
        self.chunkCount = chunkCount
    }

    public var resumeCursor: ResumeCursor? {
        if let generation = lastEventGeneration, let sequence = lastEventSequence {
            return ResumeCursor(
                activeSessionId: activeSessionId,
                generation: generation,
                sequence: sequence
            )
        }
        if let sequence = lastEventSequence {
            return ResumeCursor(activeSessionId: activeSessionId, eventSequence: sequence)
        }
        return nil
    }
}

/// Assembles a chunked (or inline) snapshot from an `attach` response and
/// subsequent `session_snapshot_*` frames.
public struct SnapshotAssembler: Sendable {
    public enum State: Equatable, Sendable {
        case waitingForStream
        case completed(DaemonSnapshot)
        case failed(String)
    }

    private var attachData: JSONValue?
    private var requestedSessionId: String
    private var expectedSnapshotId: String?
    private var bufferedFrames: [DaemonEventFrame] = []
    private var chunksByIndex: [Int: [JSONValue]] = [:]
    /// Chunks that carry no `index`, kept in arrival order (frames on one
    /// socket always arrive in order). Counting them into `chunksByIndex`
    /// could collide with an explicitly indexed chunk.
    private var unindexedChunks: [[JSONValue]] = []
    private var beginHeader: JSONValue?
    private var beginFrame: DaemonEventFrame?
    private var endFrame: DaemonEventFrame?
    private var failureReason: String?

    public init(activeSessionId: String) {
        self.requestedSessionId = activeSessionId
    }

    /// Record the `attach` response `data` payload. Returns `.completed`
    /// immediately if the snapshot was delivered inline (no `snapshotStream`)
    /// or if all streamed frames had already arrived before this call.
    public mutating func applyAttachResponse(_ data: JSONValue) -> State {
        attachData = data
        expectedSnapshotId = Self.streamID(in: data)
        let queued = bufferedFrames
        bufferedFrames = []
        for frame in queued {
            ingest(frame)
        }
        return currentState()
    }

    /// Feed one event frame. Unrelated frames are ignored.
    public mutating func applyEvent(_ frame: DaemonEventFrame) -> State {
        guard frame.type.hasPrefix("session_snapshot_") else {
            return currentState()
        }
        if attachData == nil {
            if Self.canBuffer(frame, for: requestedSessionId) {
                bufferedFrames.append(frame)
            }
            return .waitingForStream
        }
        ingest(frame)
        return currentState()
    }

    static func streamID(in data: JSONValue) -> String? {
        data["snapshotStream"]?["id"]?.stringValue
    }

    private static func canBuffer(_ frame: DaemonEventFrame, for sessionID: String) -> Bool {
        frame.activeSessionId == nil || frame.activeSessionId == sessionID
    }

    private static func accepts(_ frameID: String?, streamID: String?) -> Bool {
        guard let streamID, let frameID else { return true }
        return frameID == streamID
    }

    enum Terminal: String {
        case end = "session_snapshot_end"
        case failed = "session_snapshot_failed"
    }

    /// The reader sees these frames before the polling task applies the response.
    func bufferedTerminal(for streamID: String?) -> Terminal? {
        var terminal: Terminal?
        for frame in bufferedFrames {
            switch self.terminal(in: frame, for: streamID) {
            case .failed: return .failed
            case .end: terminal = .end
            case nil: break
            }
        }
        return terminal
    }

    func terminal(in frame: DaemonEventFrame, for streamID: String?) -> Terminal? {
        guard attachData != nil || Self.canBuffer(frame, for: requestedSessionId),
              Self.accepts(frame.snapshotId, streamID: streamID) else { return nil }
        return Terminal(rawValue: frame.type)
    }

    private mutating func ingest(_ frame: DaemonEventFrame) {
        guard Self.accepts(frame.snapshotId, streamID: expectedSnapshotId) else { return }
        switch Terminal(rawValue: frame.type) {
        case .end:
            endFrame = frame
            return
        case .failed:
            failureReason = frame.value["error"]?.stringValue ?? "snapshot transfer failed"
            return
        case nil:
            break
        }
        switch frame.type {
        case "session_snapshot_begin":
            beginHeader = frame.value["snapshot"]
            beginFrame = frame
        case "session_snapshot_chunk":
            let messages = frame.value["messages"]?.arrayValue ?? []
            if let rawIndex = frame.value["index"]?.intValue {
                chunksByIndex[Int(rawIndex)] = messages
            } else {
                unindexedChunks.append(messages)
            }
        default:
            break
        }
    }

    public func currentState() -> State {
        if let reason = failureReason {
            return .failed(reason)
        }
        guard let data = attachData else {
            return .waitingForStream
        }
        let snapshotHeader = beginHeader ?? data["snapshot"] ?? .null
        let sessionId = data["activeSessionId"]?.stringValue ?? requestedSessionId
        let sessionFile = snapshotHeader["state"]?["sessionFile"]?.stringValue

        if expectedSnapshotId != nil {
            guard let end = endFrame else {
                return .waitingForStream
            }
            // Accepted tradeoff (issue #63): in a mixed stream of indexed
            // and unindexed chunks, the unindexed ones land after all
            // indexed ones regardless of arrival order. Real daemons send
            // only one style per snapshot.
            let orderedMessages = chunksByIndex.keys.sorted().flatMap { chunksByIndex[$0] ?? [] }
                + unindexedChunks.flatMap { $0 }
            let lastSeq = (end.value["lastEventSequence"] ?? data["lastEventSequence"])?
                .intValue.flatMap(UInt64.init(exactly:))
            let lastGen = (end.value["lastEventCursor"]?["generation"]
                ?? data["lastEventCursor"]?["generation"])?.stringValue
            let chunkCount = Int(
                end.value["chunkCount"]?.intValue
                    ?? Int64(chunksByIndex.count + unindexedChunks.count)
            )
            var snapshot = DaemonSnapshot(
                activeSessionId: sessionId, sessionFile: sessionFile, snapshot: snapshotHeader,
                messages: orderedMessages, lastEventSequence: lastSeq, lastEventGeneration: lastGen,
                chunkCount: chunkCount
            )
            snapshot.hasVerifiedAttachIdentity = data["activeSessionId"] == .string(requestedSessionId)
                && beginFrame?.activeSessionId == requestedSessionId && beginFrame?.snapshotId == expectedSnapshotId
                && end.activeSessionId == requestedSessionId && end.snapshotId == expectedSnapshotId
            return .completed(snapshot)
        }

        // Inline (non-chunked) snapshot.
        let inlineMessages = snapshotHeader["messages"]?.arrayValue
            ?? data["messages"]?.arrayValue
            ?? []
        let lastSeq = data["lastEventSequence"]?.intValue.flatMap(UInt64.init(exactly:))
        let lastGen = data["lastEventCursor"]?["generation"]?.stringValue
        var snapshot = DaemonSnapshot(
            activeSessionId: sessionId, sessionFile: sessionFile, snapshot: snapshotHeader,
            messages: inlineMessages, lastEventSequence: lastSeq, lastEventGeneration: lastGen, chunkCount: 0
        )
        snapshot.hasVerifiedAttachIdentity = data["activeSessionId"] == .string(requestedSessionId)
        return .completed(snapshot)
    }
}

