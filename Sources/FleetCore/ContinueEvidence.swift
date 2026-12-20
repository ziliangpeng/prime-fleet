import Foundation

/// Strict Continue provenance. Do not use the transcript's permissive cursor in
/// this path: a legacy sequence or synthesized route is not live evidence.
struct ContinueEventCursor: Equatable, Sendable {
    let generation: String
    let sequence: UInt64

    fileprivate init?(_ raw: JSONValue?) {
        guard let generation = continueIdentifier(raw?["generation"]),
              case let .int(sequence) = raw?["sequence"], sequence >= 0
        else { return nil }
        self.generation = generation
        self.sequence = UInt64(sequence)
    }

    init?(_ frame: DaemonEventFrame) {
        guard frame.type == "session_event", frame.value["type"] == .string("session_event"),
              let route = continueIdentifier(frame.value["activeSessionId"]),
              let meta = frame.value["meta"], let cursor = Self(meta["cursor"]),
              continueIdentifier(frame.value["event"]?["type"]) != nil,
              [frame.value["replayed"], meta["replayed"]].allSatisfy({ $0 == nil || $0 == .bool(false) }),
              meta["activeSessionId"] == nil || meta["activeSessionId"] == .string(route),
              meta["sequence"] == nil || meta["sequence"] == .int(Int64(cursor.sequence))
        else { return nil }
        self = cursor
    }
}

struct ContinueRoot: Equatable, Sendable {
    let durableID: String
    let liveID: String
    let workerID: String
    let cursor: ContinueEventCursor

    init?(snapshot: DaemonSnapshot, durableID: String, liveID: String) {
        let raw = snapshot.snapshot
        guard continueIdentifier(.string(durableID)) != nil, continueIdentifier(.string(liveID)) != nil,
              snapshot.hasVerifiedAttachIdentity, snapshot.activeSessionId == liveID,
              raw["activeSessionId"] == .string(liveID),
              raw.at("state", "activeSessionId") == .string(liveID), raw.at("state", "sessionId") == .string(durableID),
              let summary = raw["summary"], Self.isRoot(summary), summary["workerState"] == .string("ready"),
              summary["activeSessionId"] == .string(liveID), summary["sessionId"] == .string(durableID),
              let worker = continueIdentifier(summary["workerInstanceId"]),
              let cursor = ContinueEventCursor(raw["lastEventCursor"]),
              raw["lastEventSequence"] == .int(Int64(cursor.sequence)),
              snapshot.lastEventGeneration == cursor.generation, snapshot.lastEventSequence == cursor.sequence
        else { return nil }
        self.durableID = durableID
        self.liveID = liveID
        self.workerID = worker
        self.cursor = cursor
    }

    enum ListScope { case roster, liveOnly }

    private static let workFlags = ["isSessionActive", "isStreaming", "isCompacting", "isBashRunning",
                                    "isRunningTools", "hasRunningSubagents", "isQuotaParked"]

    func idleRow(in rows: [JSONValue], scope: ListScope) -> JSONValue? {
        guard let row = readyRow(in: rows, scope: scope), row["workerInstanceId"] == .string(workerID),
              row["activity"] == .string("idle"), row["unfinishedActionCount"] == .int(0),
              ["statusLabel", "taskState", "streamingMessage"].allSatisfy({ row[$0] == nil || row[$0] == .null }),
              Self.workFlags.allSatisfy({ row[$0] == .bool(false) }),
              Self.actionsAreIdle(row["sessionActions"])
        else { return nil }
        return row
    }

    func hasDifferentWorker(in rows: [JSONValue], scope: ListScope) -> Bool {
        guard let row = readyRow(in: rows, scope: scope) else { return false }
        return row["workerInstanceId"] != .string(workerID)
    }

    func hasKnownWorkOnAttachedWorker(in rows: [JSONValue]) -> Bool {
        guard let row = readyRow(in: rows, scope: .roster), row["workerInstanceId"] == .string(workerID)
        else { return false }
        let actions = row["sessionActions"]
        return row["activity"] == .string("working")
            || Self.workFlags.contains { row[$0] == .bool(true) }
            || Self.isPositiveCount(row["unfinishedActionCount"])
            || Self.isPositiveCount(actions?["queuedCount"])
            || actions?["steering"]?.arrayValue?.isEmpty == false
            || actions?["followUps"]?.arrayValue?.isEmpty == false
            || actions?["active"]?.objectValue != nil
    }

    private static func isPositiveCount(_ value: JSONValue?) -> Bool {
        guard case let .int(count) = value else { return false }
        return count > 0
    }

    fileprivate static func actionsAreIdle(_ value: JSONValue?) -> Bool {
        value?["queuedCount"] == .int(0) && value?["steering"] == .array([]) && value?["followUps"] == .array([])
            && ["active", "rlmChildStatus", "injectedPrompts"].allSatisfy { value?[$0] == nil }
    }

    private static func isRoot(_ row: JSONValue) -> Bool {
        row["rlmDepth"] == .int(0) && (row["runtimeKind"] == nil || row["runtimeKind"] == .string("top-level"))
            && ["parentSessionPath", "parentActiveSessionId", "parentSessionId", "rlmChildId"].allSatisfy {
                row[$0] == nil || row[$0] == .null
            }
    }

    private func readyRow(in rows: [JSONValue], scope: ListScope) -> JSONValue? {
        let ids: Set<String> = [durableID, liveID]
        var result: JSONValue?
        var sawSavedAlias = false
        for row in rows {
            let active = row["activeSessionId"]
            let durable = row["sessionId"]
            let other = row["id"]
            let selectors = [active, durable, other]
            let collides = selectors.contains {
                $0?.stringValue.map { ids.contains($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? false
            }
            if !collides {
                // A row without any readable selector cannot rule out a collision.
                guard selectors.contains(where: { continueIdentifier($0) != nil }) else { return nil }
                continue
            }
            guard Self.isRoot(row), durable == .string(durableID) else { return nil }
            // all:true may contain a recognizable saved alias. It is not proof,
            // nor may it reserve the live axis or resemble a recovering worker.
            if scope == .roster, durableID != liveID, active == .string(durableID),
               other == nil || other == .string(durableID),
               row["workerState"] == nil, row["workerInstanceId"] == nil,
               [.string("live"), .string("draft"), .string("archived")].contains(row["lifecycle"]),
               continueIdentifier(row["sessionFile"]) != nil {
                guard !sawSavedAlias else { return nil }
                sawSavedAlias = true
                continue
            }
            guard result == nil, active == .string(liveID), other == nil || other == .string(liveID),
                  row["workerState"] == .string("ready"), row["lifecycle"] == .string("live"),
                  continueIdentifier(row["workerInstanceId"]) != nil
            else { return nil }
            result = row
        }
        return result
    }
}

struct ContinueFailure: Equatable, Sendable {
    let id: UUID
    let settledAt: ContinuousClock.Instant
}

struct ContinueEpisode: Sendable {
    let root: ContinueRoot
    private(set) var failure: ContinueFailure?

    private enum AssistantEnd: Equatable, Sendable {
        case error(Int64?), aborted, toolUse, success

        init?(_ message: JSONValue?) {
            guard message?["role"] == .string("assistant") else { return nil }
            switch message?["stopReason"]?.stringValue {
            case "aborted": self = .aborted
            case "toolUse", "tool_calls": self = .toolUse
            case "stop", "length": self = .success
            case "error":
                let diagnostics = message?["diagnostics"]?.arrayValue
                let failures = diagnostics?.filter { $0["type"] == .string("provider_stream_failure") }
                if diagnostics?.allSatisfy({ continueIdentifier($0["type"]) != nil }) == true,
                   let failures, failures.count == 1, case let .int(status) = failures[0].at("details", "status"),
                   (100...599).contains(status) {
                    self = .error(status)
                } else {
                    // A valid error boundary still carries an episode through a
                    // retry even when this attempt has no usable HTTP status.
                    self = .error(nil)
                }
            default: return nil
            }
        }
    }

    private enum Phase: Sendable {
        case none, awaitingRetryRun, awaitingTurn, openTurn, endedTurn(AssistantEnd), failedAttempt(Int64?)
    }

    // Keep only the diagnostic classification and retry proof, not the assistant
    // or tool output. This detects a conflicting retransmission even after the
    // high-water mark has advanced past the boundary.
    private enum Boundary: Equatable, Sendable {
        case agentStart, turnStart, turnEnd(AssistantEnd?), agentEnd(AssistantEnd?)
        case retryStart(attempt: Int64?, valid: Bool)
        case retryEnd(attempt: Int64?, success: Bool?, validError: Bool)
        case invalidating
    }

    // Bound the evidence retained from unusually long tool/attempt sequences.
    // The reducer simply cannot qualify an episode it cannot check in full.
    private static let maxRememberedBoundaries = 4_096

    private var phase = Phase.none
    private var witnessedRetryStart = false
    private var canAdmitInitialInput = false
    private var seenInput = false
    private var pairedInputEnd: JSONValue?
    private var sequence: UInt64
    private var boundaries: [UInt64: Boundary] = [:]
    private var generationChanged = false

    init(root: ContinueRoot) {
        self.root = root
        sequence = root.cursor.sequence
    }

    mutating func invalidate() {
        failure = nil
        phase = .none
        witnessedRetryStart = false
        canAdmitInitialInput = false
        seenInput = false
        pairedInputEnd = nil
        boundaries.removeAll(keepingCapacity: true)
    }

    func acceptsLiveFrame(_ frame: DaemonEventFrame) -> Bool {
        guard !generationChanged, let cursor = ContinueEventCursor(frame),
              frame.activeSessionId == root.liveID, cursor.generation == root.cursor.generation
        else { return false }
        return cursor.sequence > sequence && (frame.firstCollapsedSequence.map { $0 > sequence } ?? true)
    }

    static func canCollapse(_ previous: DaemonEventFrame, _ next: DaemonEventFrame) -> Bool {
        guard let old = ContinueEventCursor(previous), let new = ContinueEventCursor(next),
              previous.activeSessionId == next.activeSessionId, old.generation == new.generation,
              old.sequence < new.sequence else { return false }
        return [previous, next].allSatisfy {
            let event = $0.value["event"]
            let message = event?["message"] ?? event?.at("assistantMessageEvent", "partial")
            return event?["type"] == .string("message_update") && message?["role"] == .string("assistant")
                && message?["stopReason"] != .string("aborted")
        }
    }

    mutating func observe(_ frame: DaemonEventFrame, admittedEcho: Bool = false) {
        guard frame.type == "session_event", !generationChanged else { return }
        guard let cursor = ContinueEventCursor(frame), frame.activeSessionId == root.liveID else {
            invalidate()
            return
        }
        guard cursor.generation == root.cursor.generation else {
            invalidate()
            generationChanged = true
            return
        }
        guard let event = frame.value["event"], let type = event["type"]?.stringValue else {
            invalidate()
            return
        }
        if let first = frame.firstCollapsedSequence, first <= sequence {
            sequence = max(sequence, cursor.sequence)
            invalidate()
            return
        }
        if cursor.sequence <= sequence {
            // Old duplicates never re-arm or update time. Only compare proof
            // for boundaries the current episode actually witnessed.
            if let known = boundaries[cursor.sequence], known != Self.boundary(type, event) { invalidate() }
            return
        }
        sequence = cursor.sequence
        if let boundary = Self.boundary(type, event) {
            observe(boundary, at: cursor.sequence, receivedAt: frame.receivedAt)
        } else if type == "message_start" || type == "message_end" || type == "message_update" {
            observeMessage(type, event, admittedEcho: admittedEcho)
        } else if type == "tool_execution_start" {
            if case .openTurn = phase { return }
            invalidate()
        } else if type == "session_action_update", event.at("actions", "active") != nil {
            // The worker clears the completed action after retry_end. Any
            // subsequent active-action update could be a newer pickup.
            if failure != nil || event.at("actions", "active", "phase") == .string("preparing") {
                invalidate()
            }
        }
    }

    private mutating func observe(_ boundary: Boundary, at sequence: UInt64, receivedAt: ContinuousClock.Instant) {
        pairedInputEnd = nil
        switch boundary {
        case .agentStart:
            if case .awaitingRetryRun = phase {
                canAdmitInitialInput = false
            } else {
                // An overlapping start is ambiguous. It cannot donate an end
                // from the old open run to a fresh one.
                switch phase {
                case .awaitingTurn, .openTurn, .endedTurn:
                    invalidate()
                    return
                default: break
                }
                invalidate()
                canAdmitInitialInput = true
            }
            phase = .awaitingTurn
        case .turnStart:
            switch phase {
            case .awaitingTurn: break
            case .endedTurn(.toolUse): canAdmitInitialInput = false
            default: invalidate(); return
            }
            phase = .openTurn
        case let .turnEnd(end):
            guard case .openTurn = phase, let end, end != .aborted else { invalidate(); return }
            phase = .endedTurn(end)
            canAdmitInitialInput = false
        case let .agentEnd(end):
            guard case let .endedTurn(.error(turnStatus)) = phase,
                  case let .error(runStatus) = end else { invalidate(); return }
            phase = .failedAttempt(turnStatus == runStatus ? runStatus : nil)
        case let .retryStart(_, valid):
            guard case .failedAttempt = phase, valid else { invalidate(); return }
            phase = .awaitingRetryRun
            witnessedRetryStart = true
        case let .retryEnd(attempt, success, validError):
            guard case let .failedAttempt(status) = phase, let attempt, success == false, validError,
                  witnessedRetryStart || attempt == 0, status == 429 || status == 502
            else { invalidate(); return }
            failure = ContinueFailure(id: UUID(), settledAt: receivedAt)
            phase = .none
            witnessedRetryStart = false
        case .invalidating:
            invalidate()
            return
        }
        guard boundaries.count < Self.maxRememberedBoundaries else { invalidate(); return }
        boundaries[sequence] = boundary
    }

    private mutating func observeMessage(_ type: String, _ event: JSONValue, admittedEcho: Bool) {
        let message = event["message"] ?? event.at("assistantMessageEvent", "partial")
        let role = message?["role"]?.stringValue
        if role == "assistant" {
            if message?["stopReason"] == .string("aborted") {
                invalidate()
            } else if failure != nil {
                // A new assistant stream without its run boundaries is not
                // evidence of an idle worker holding our earlier failure.
                invalidate()
            } else {
                canAdmitInitialInput = false
            }
            return
        }
        let remoteMainInput = role == "user" || (role == "custom" && ["session_slash_command", "heartbeat_prompt",
            "heartbeat", "async_bash_completion", "factory_progress_notice"].contains(message?["customType"]?.stringValue ?? ""))
        guard type != "message_update", admittedEcho || remoteMainInput, let message else { return }
        guard case .openTurn = phase else { invalidate(); return }
        if type == "message_end", message == pairedInputEnd {
            pairedInputEnd = nil
            return
        }
        guard !seenInput, !witnessedRetryStart, canAdmitInitialInput else { invalidate(); return }
        seenInput = true
        if type == "message_start" { pairedInputEnd = message }
    }

    private static func boundary(_ type: String, _ event: JSONValue) -> Boundary? {
        switch type {
        case "agent_start": return .agentStart
        case "turn_start": return .turnStart
        case "turn_end":
            guard event["error"] == nil else { return .invalidating }
            return .turnEnd(AssistantEnd(event["message"]))
        case "agent_end":
            guard let messages = event["messages"]?.arrayValue,
                  messages.allSatisfy({ continueIdentifier($0["role"]) != nil }),
                  !messages.contains(where: { $0["role"] == .string("assistant") && $0["stopReason"] == .string("aborted") }),
                  let index = messages.lastIndex(where: { $0["role"] == .string("assistant") }),
                  !messages.suffix(from: index + 1).contains(where: { $0["role"] == .string("user") })
            else { return .agentEnd(nil) }
            return .agentEnd(AssistantEnd(messages[index]))
        case "auto_retry_start":
            let attempt = nonnegativeInteger(event["attempt"])
            return .retryStart(attempt: attempt, valid: attempt != nil && nonblank(event["errorMessage"]))
        case "auto_retry_end":
            let error = event["finalError"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .retryEnd(attempt: nonnegativeInteger(event["attempt"]), success: event["success"]?.boolValue,
                             validError: error?.isEmpty == false && error != "Retry cancelled")
        case "session_action_update":
            // The root's own active action is normally still present when
            // auto_retry_end is emitted. Only queued lanes signal newer input.
            let actions = event["actions"]
            guard actions?["queuedCount"] == .int(0), actions?["steering"] == .array([]),
                  actions?["followUps"] == .array([]), actions?["rlmChildStatus"] == nil,
                  actions?["injectedPrompts"] == nil else { return .invalidating }
            return nil
        case "abort", "aborted", "agent_abort", "session_aborted", "bash_start",
             "compaction_start", "compaction_summary_delta", "compaction_end", "session_info_changed", "service_tier_changed":
            return .invalidating
        case "rlm_child_update":
            return event.at("child", "status") == .string("running") ? .invalidating : nil
        default: return nil
        }
    }

    private static func nonnegativeInteger(_ value: JSONValue?) -> Int64? {
        guard case let .int(number) = value, number >= 0 else { return nil }
        return number
    }

    private static func nonblank(_ value: JSONValue?) -> Bool {
        value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }
}

private func continueIdentifier(_ value: JSONValue?) -> String? {
    guard let text = value?.stringValue, !text.isEmpty, text == text.trimmingCharacters(in: .whitespacesAndNewlines)
    else { return nil }
    return text
}
