/// Sending user messages and waking saved sessions through `DaemonClient`
/// (requirements/system/sending.md; requirements/system/waking.md).
import Foundation

/// A user message that has been submitted from the input bar and has not yet
/// appeared in the session transcript.
public struct PendingMessage: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let text: String
    public let mode: SendMode
    public let sentAt: Date
    /// Number of matching user messages already in the transcript (plus earlier
    /// pending messages with the same text) before this send. The bubble clears
    /// once the transcript count exceeds this baseline.
    public internal(set) var baselineMatchingCount: Int
    var guardedDurableID: String? = nil
    var echoBoundary: SendEchoBoundary? = nil
    var echoEffort: String? = nil
    public var isPreparing: Bool { guardedDurableID != nil && echoBoundary == nil }

    public init(
        id: UUID = UUID(),
        text: String,
        mode: SendMode,
        sentAt: Date = Date(),
        baselineMatchingCount: Int = 0
    ) {
        self.id = id
        self.text = text
        self.mode = mode
        self.sentAt = sentAt
        self.baselineMatchingCount = baselineMatchingCount
    }
}

struct SendEchoBoundary: Equatable, Sendable {
    let receipt: ContinuousClock.Instant
    let wallMilliseconds: Int64

    init(receipt: ContinuousClock.Instant = .now, wall: Date = Date()) {
        self.receipt = receipt
        self.wallMilliseconds = Int64((wall.timeIntervalSince1970 * 1000).rounded(.down))
    }
}

struct GuardedEchoReconciler {
    private struct Signature: Hashable {
        let text: String
        let timestamp: Date?
        let effort: String?
    }

    private struct Witness: Hashable {
        let signature: Signature
        let occurrence: Int
    }

    private var usedRows: [String: Set<Witness>] = [:]

    mutating func matchingBubbles(durableID: String, items: [ConversationItem],
                                  pending: [PendingMessage]) -> Set<UUID> {
        var pending = pending.filter { $0.guardedDurableID == durableID && !$0.isPreparing }
        guard !pending.isEmpty else { return [] }
        var consumed: Set<UUID> = []
        var occurrences: [Signature: Int] = [:]
        for item in items {
            let user: UserMessageItem
            switch item {
            case let .startPrompt(row), let .user(row): user = row
            default: continue
            }
            let signature = Signature(text: user.text, timestamp: user.timestamp, effort: user.echoEffort)
            let occurrence = occurrences[signature, default: 0]
            occurrences[signature] = occurrence + 1
            let witness = Witness(signature: signature, occurrence: occurrence)
            guard usedRows[durableID]?.contains(witness) != true,
                  let index = pending.firstIndex(where: { bubble in
                      guard let boundary = bubble.echoBoundary, bubble.text == signature.text,
                            bubble.echoEffort == signature.effort else { return false }
                      if let receipt = user.echoReceipt, receipt <= boundary.receipt { return false }
                      if let timestamp = user.timestamp {
                          return timestamp.timeIntervalSince1970 * 1000 >= Double(boundary.wallMilliseconds) - 0.001
                      }
                      return user.echoReceipt != nil
                  }) else { continue }
            usedRows[durableID, default: []].insert(witness)
            consumed.insert(pending.remove(at: index).id)
            if pending.isEmpty { break }
        }
        return consumed
    }

    mutating func retainOnly(_ durableIDs: Set<String>) {
        usedRows = usedRows.filter { durableIDs.contains($0.key) }
    }
}

struct GuardedSendModel: Equatable, Sendable {
    let provider: String
    let id: String

    init?(provider: String?, id: String?) {
        guard let provider, !provider.isEmpty, let id, !id.isEmpty else { return nil }
        self.provider = provider
        self.id = id
    }

    init?(_ node: JSONValue?) {
        self.init(provider: node?["model"]?["provider"]?.stringValue, id: node?["model"]?["id"]?.stringValue)
    }
}

struct GuardedSendList: Sendable {
    let rows: [JSONValue]

    init?(_ response: DaemonResponse) {
        guard let rows = response.strictSessionRows, response.errorInfo == nil || response.errorInfo == .null else {
            return nil
        }
        self.rows = rows
    }

    func matches(_ attachment: ProvenAttachment, model: GuardedSendModel) -> Bool {
        let live = JSONValue.string(attachment.liveSessionId)
        let durable = JSONValue.string(attachment.durableSessionId)
        let candidates = rows.filter { row in
            [row["activeSessionId"], row["sessionId"]].contains { $0 == live || $0 == durable }
        }
        guard candidates.count == 1, let row = candidates.first,
              let workerID = attachment.workerInstanceId, !workerID.isEmpty else { return false }
        func absent(_ field: String) -> Bool { row[field] == nil || row[field] == .null }
        return row["activeSessionId"] == live && row["sessionId"] == durable
            && row["workerInstanceId"] == .string(workerID) && row["workerState"] == .string("ready")
            && row["rlmDepth"] == .int(0) && (absent("runtimeKind") || row["runtimeKind"] == .string("top-level"))
            && ["rlmChildId", "parentActiveSessionId", "parentSessionId", "historyBeforeEntryId"].allSatisfy(absent)
            && GuardedSendModel(row) == model
    }
}

/// Pure decision logic for the composer's Return keys, driven by the AppKit
/// `doCommandBy:` selector they resolve to (requirements/ui/composer.md, #43).
public enum ComposerReturnAction: Equatable, Sendable {
    /// Submit the current draft in the given mode.
    case send(SendMode)
    /// A newline (or line break) should be inserted: the coordinator lets the
    /// text system run its own command.
    case insertNewline
    /// Let the selector's own AppKit default run. For `noop:` (Command+Return)
    /// that does nothing; for `insertNewlineIgnoringFieldEditor:` arriving
    /// without Option (e.g. Control+O's open-line) it keeps AppKit's meaning.
    case appkitDefault
    /// An input method was composing when the key went down (live marked text,
    /// or marked text at `keyDown` that the IME has since committed): send
    /// nothing and insert nothing. The coordinator swallows the event so
    /// AppKit inserts no newline either.
    case ignoreForIME
}

public enum ComposerKeyLogic {
    /// Real `doCommandBy:` selector names a Return key resolves to (macOS
    /// `StandardKeyBinding.dict`). Return (also Shift+Return) is
    /// `insertNewline:`; Option+Return (`~\r`, also Shift+Option+Return) is
    /// `insertNewlineIgnoringFieldEditor:`; Control+Return (`^\r`) is
    /// `insertLineBreak:`; Command+Return is unbound and arrives as `noop:`.
    /// Control+O (`^o`) also resolves to `insertNewlineIgnoringFieldEditor:`
    /// (followed by `moveBackward:`) — it is not a Return key.
    public static let insertNewlineSelector = "insertNewline:"
    public static let insertNewlineIgnoringFieldEditorSelector =
        "insertNewlineIgnoringFieldEditor:"
    public static let insertLineBreakSelector = "insertLineBreak:"
    public static let noopSelector = "noop:"

    /// Map a `doCommandBy:` selector name plus the modifier state captured at
    /// `keyDown` to the composer action (#43). Returns nil for selectors that
    /// are not Return-key commands; the coordinator leaves those to AppKit.
    ///
    /// Return and Option+Return send as steer. Shift+Return and
    /// Shift+Option+Return insert a newline. Control+Return inserts a line
    /// break; Command+Return does nothing (`noop:`). Any Return command
    /// while an input method is composing — live marked text, or marked text
    /// at `keyDown` that the IME has since committed — sends nothing and
    /// inserts nothing (the event is swallowed, so AppKit's default newline
    /// never lands in the composition).
    public static func actionForReturnSelector(
        selectorName: String,
        hasMarkedText: Bool,
        hadMarkedTextOnKeyDown: Bool,
        shiftPressed: Bool,
        optionPressed: Bool,
        controlOrCommandPressed: Bool = false
    ) -> ComposerReturnAction? {
        switch selectorName {
        case insertNewlineSelector, insertNewlineIgnoringFieldEditorSelector,
            insertLineBreakSelector, noopSelector:
            break
        default:
            return nil
        }

        if hasMarkedText || hadMarkedTextOnKeyDown {
            return .ignoreForIME
        }

        switch selectorName {
        case insertNewlineSelector, insertNewlineIgnoringFieldEditorSelector:
            if shiftPressed || controlOrCommandPressed {
                return .insertNewline
            }
            // The ignoring selector without Option or Shift may come from
            // a non-Return binding, so let AppKit handle it.
            if selectorName == insertNewlineSelector || optionPressed {
                return .send(.steer)
            }
            return .appkitDefault
        case insertLineBreakSelector:
            // Control+Return: AppKit inserts a line break itself.
            return .insertNewline
        case noopSelector:
            // Command+Return: AppKit's no-op.
            return .appkitDefault
        default:
            return nil
        }
    }
}

public extension SendMode {
    /// Short tag shown next to a pending message until the daemon delivers it (#43).
    var label: String {
        self == .steer ? "steer" : "follow-up"
    }
}

/// Abstraction over sending user messages and waking offline sessions so
/// `FleetViewModel` can be unit-tested with fakes while production speaks the
/// daemon protocol (requirements/system/sending.md).
public protocol SessionSender: Sendable {
    /// Deliver a genuine user message to an online session.
    func send(activeSessionId: String, message: String, mode: SendMode) async throws

    /// Open a saved (offline) session file through the daemon, returning its
    /// live `activeSessionId`.
    func openSavedSession(sessionPath: String) async throws -> String

    func startSideQuestion(activeSessionId: String, sideQuestionId: String, question: String,
                           previousTurns: [SideQuestionPreviousTurn]) async throws -> AsyncThrowingStream<SideQuestionTurn, Error>
    func abortSideQuestion(activeSessionId: String, sideQuestionId: String) async throws
}

public extension SessionSender {
    func startSideQuestion(activeSessionId: String, sideQuestionId: String, question: String,
                           previousTurns: [SideQuestionPreviousTurn]) async throws -> AsyncThrowingStream<SideQuestionTurn, Error> {
        throw SideQuestionNotStarted(underlying: SideQuestionTransportError.unsupported)
    }

    func abortSideQuestion(activeSessionId: String, sideQuestionId: String) async throws {
        throw SideQuestionTransportError.unsupported
    }
}

enum RebirthDeliveryOutcome: Equatable, Sendable {
    case preHandshake
    case preAdmission
    case daemonRefusal
    case postDispatchUnknown
    case accepted
}

/// The callback may submit the prompt once, synchronously in its MainActor
/// validation closure. It cannot retain the dispatch closure for later.
typealias RebirthAdmission = @MainActor @Sendable (RebirthEvidence, _ dispatch: () -> Bool) -> Bool

protocol RebirthSessionSender: SessionSender {
    func sendRebirth(activeSessionId: String, message: String, fleetFile: FleetFile,
                     admit: RebirthAdmission) async -> RebirthDeliveryOutcome
}

/// Like Rebirth, the validated caller must submit synchronously in its
/// MainActor admission closure. Continue has its own eligibility policy.
typealias ContinueAdmission = @MainActor @Sendable (ContinueListSample, _ dispatch: () -> Bool) -> Bool

protocol ContinueSessionSender: SessionSender {
    func sendContinue(activeSessionId: String, message: String,
                      admit: ContinueAdmission) async -> RebirthDeliveryOutcome
}

typealias GuardedPromptAdmission = @MainActor @Sendable (GuardedSendList, () -> Bool) -> Bool

protocol GuardedSessionSender: SessionSender {
    func sendGuarded(activeSessionId: String, message: String, mode: SendMode,
                     admit: GuardedPromptAdmission) async -> RebirthDeliveryOutcome
}

struct MainPromptNotStarted: Error, CustomStringConvertible {
    let underlying: any Error
    var description: String { String(describing: underlying) }
}

/// The caller can retire its work marker only when no start could have
/// reached daemon admission. Keep the original user-visible error text.
struct SideQuestionNotStarted: Error, CustomStringConvertible {
    let underlying: any Error
    var description: String { String(describing: underlying) }
}

private enum SideQuestionTransportError: Error, CustomStringConvertible {
    case unsupported
    case previousTurnsUnsupported
    case duplicateRun

    var description: String {
        switch self {
        case .unsupported: return "This connection does not support side questions."
        case .previousTurnsUnsupported: return "Update the Prime Agent daemon to continue a side question thread."
        case .duplicateRun: return "This side question is already running."
        }
    }
}

/// Production `SessionSender`: discovers the daemon socket (unless an explicit
/// `socketPath` is given), opens a short-lived `DaemonClient`, and sends
/// `prompt` (`streamingBehavior: followUp | steer`, `queueIfBusy: true`) or
/// `create` (`sessionPath`) — matching the terminal UI.
public struct DaemonSessionSender: RebirthSessionSender, ContinueSessionSender, GuardedSessionSender {
    public let cliPath: String
    public let socketPath: String?
    public let handshakeTimeout: TimeInterval
    public let requestTimeout: TimeInterval
    public let metrics: DaemonRPCMetrics?
    private let sideQuestionRuns = SideQuestionConnections()
    private var readRebirthFleetRows: @Sendable (FleetFile) async throws -> [JSONValue]? = { try $0.readRosterRows() }

    public init(
        cliPath: String = DaemonDiscovery.cliPath,
        socketPath: String? = nil,
        handshakeTimeout: TimeInterval = DaemonClient.handshakeTimeout,
        requestTimeout: TimeInterval = DaemonClient.requestTimeout,
        metrics: DaemonRPCMetrics? = nil
    ) {
        self.cliPath = cliPath
        self.socketPath = socketPath
        self.handshakeTimeout = handshakeTimeout
        self.requestTimeout = requestTimeout
        self.metrics = metrics
    }

    /// Test injection for holding the final FleetFile read independently of the socket.
    init(socketPath: String, readRebirthFleetRows: @escaping @Sendable (FleetFile) async throws -> [JSONValue]?) {
        self.init(socketPath: socketPath)
        self.readRebirthFleetRows = readRebirthFleetRows
    }

    public func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        try await sendPrompt(activeSessionId: activeSessionId, message: message, mode: mode, willDispatch: nil)
    }

    func sendObservingDispatch(activeSessionId: String, message: String, mode: SendMode,
                               willDispatch: @escaping @MainActor @Sendable () -> Void) async throws {
        try await sendPrompt(activeSessionId: activeSessionId, message: message, mode: mode, willDispatch: willDispatch)
    }

    private func sendPrompt(activeSessionId: String, message: String, mode: SendMode,
                            willDispatch: (@MainActor @Sendable () -> Void)?) async throws {
        let client: DaemonClient
        do {
            client = try await connectClient()
        } catch {
            throw MainPromptNotStarted(underlying: error)
        }
        defer { client.disconnect() }
        let behavior: StreamingBehavior = (mode == .steer) ? .steer : .followUp
        if let willDispatch { await willDispatch() }
        let response = try await client.rawRequest(
            .prompt(activeSessionId: activeSessionId, message: message, behavior: behavior, queueIfBusy: true),
            timeout: requestTimeout
        )
        if !response.success {
            let error = DaemonClient.ClientError.daemonRefusal(response.command, response.error)
            if Self.isUnadmittedPrompt(response, activeSessionId: activeSessionId) {
                throw MainPromptNotStarted(underlying: error)
            }
            throw error
        }
    }

    private static func isUnadmittedPrompt(_ response: DaemonResponse, activeSessionId: String) -> Bool {
        guard response.isExplicitResponse, response.command == "prompt", !response.success,
              response.data == nil || response.data == .null else { return false }
        if response.errorInfoCode == "update_restarting" || response.errorInfoCode == "worker_overloaded" {
            return true
        }
        guard response.errorInfo == nil || response.errorInfo == .null else { return false }
        return response.error == "Unknown active session: \(activeSessionId)"
            || response.error == "no such session" || response.error == "no such session: \(activeSessionId)"
    }

    func sendGuarded(activeSessionId: String, message: String, mode: SendMode,
                     admit: GuardedPromptAdmission) async -> RebirthDeliveryOutcome {
        let client: DaemonClient
        do {
            try Task.checkCancellation()
            client = try await connectClient()
        } catch {
            return .preHandshake
        }
        defer { client.disconnect() }
        do {
            try Task.checkCancellation()
            let prepared = try await client.prepare(activeSessionId: activeSessionId, message: message,
                                                    behavior: mode == .steer ? .steer : .followUp)
            let list: GuardedSendList
            do {
                try Task.checkCancellation()
                guard let verified = GuardedSendList(try await client.listResponse(all: false, timeout: requestTimeout)) else {
                    await client.discard(prepared)
                    return .preAdmission
                }
                list = verified
            } catch {
                await client.discard(prepared)
                return .preAdmission
            }
            let receipt = await MainActor.run {
                var receipt: DaemonClient.RequestReceipt?
                if !Task.isCancelled {
                    _ = admit(list) {
                        guard receipt == nil else { return false }
                        receipt = client.submit(prepared)
                        return receipt != nil
                    }
                }
                if receipt == nil { client.discard(prepared) }
                return receipt
            }
            guard let receipt else { return .preAdmission }
            guard let response = try? await client.waitForResponse(receipt, timeout: requestTimeout),
                  response.isExplicitResponse, response.command == "prompt" else { return .postDispatchUnknown }
            if response.success, response.errorInfo == nil || response.errorInfo == .null { return .accepted }
            return Self.isUnadmittedPrompt(response, activeSessionId: activeSessionId) ? .daemonRefusal : .postDispatchUnknown
        } catch {
            return .preAdmission
        }
    }

    func sendRebirth(activeSessionId: String, message: String, fleetFile: FleetFile,
                     admit: RebirthAdmission) async -> RebirthDeliveryOutcome {
        let client: DaemonClient
        do {
            try Task.checkCancellation()
            client = try await connectClient()
        } catch {
            return .preHandshake
        }
        defer { client.disconnect() }
        let evidence: RebirthEvidence
        do {
            try Task.checkCancellation()
            guard let daemonRows = try await client.listResponse(timeout: requestTimeout).strictSessionRows,
                let fleetRows = try await Task.detached(operation: { try await readRebirthFleetRows(fleetFile) }).value
            else { return .preAdmission }
            evidence = RebirthEvidence(fleetRows: fleetRows, daemonRows: daemonRows)
        } catch {
            return .preAdmission
        }

        return await guardedFollowUp(on: client, activeSessionId: activeSessionId, message: message,
                                     evidence: evidence, admit: admit)
    }

    func sendContinue(activeSessionId: String, message: String,
                      admit: ContinueAdmission) async -> RebirthDeliveryOutcome {
        let client: DaemonClient
        do {
            try Task.checkCancellation()
            client = try await connectClient()
        } catch {
            return .preHandshake
        }
        defer { client.disconnect() }

        let sample: ContinueListSample
        do {
            try Task.checkCancellation()
            let startedAt = ContinuousClock.now
            let response = try await client.listResponse(all: false, timeout: requestTimeout)
            guard let rows = response.strictSessionRows, response.errorInfo == nil || response.errorInfo == .null
            else { return .preAdmission }
            sample = ContinueListSample(rows: rows, startedAt: startedAt)
        } catch {
            return .preAdmission
        }

        return await guardedFollowUp(on: client, activeSessionId: activeSessionId, message: message,
                                     evidence: sample, requireStrictAcknowledgement: true, admit: admit)
    }

    private func guardedFollowUp<Evidence: Sendable>(
        on client: DaemonClient, activeSessionId: String, message: String, evidence: Evidence,
        requireStrictAcknowledgement: Bool = false,
        admit: @MainActor @Sendable (Evidence, _ dispatch: () -> Bool) -> Bool
    ) async -> RebirthDeliveryOutcome {
        let receipt = await MainActor.run {
            guard !Task.isCancelled else { return nil as DaemonClient.RequestReceipt? }
            var receipt: DaemonClient.RequestReceipt?
            var dispatchStarted = false
            _ = admit(evidence) {
                guard !dispatchStarted else { return false }
                dispatchStarted = true
                receipt = try? client.dispatchFollowUpPrompt(activeSessionId: activeSessionId, message: message)
                return receipt != nil
            }
            // Only the actual handoff determines whether a prompt might have
            // reached the daemon, not the gate's own return value.
            return receipt
        }
        guard let receipt else { return .preAdmission }
        guard let response = try? await client.waitForResponse(receipt, timeout: requestTimeout),
            response.isExplicitResponse, response.command == "prompt"
        else { return .postDispatchUnknown }
        // Continue treats cancellation after handoff as uncertain, even if
        // a refusal is readable concurrently. Rebirth keeps its policy.
        if requireStrictAcknowledgement {
            guard !Task.isCancelled, !response.success || response.errorInfo == nil || response.errorInfo == .null
            else { return .postDispatchUnknown }
        }
        if response.success { return .accepted }
        return Self.isUnadmittedPrompt(response, activeSessionId: activeSessionId)
            ? .daemonRefusal : .postDispatchUnknown
    }

    public func openSavedSession(sessionPath: String) async throws -> String {
        let client = try await connectClient()
        defer { client.disconnect() }
        return try await client.openSavedSession(
            sessionPath: sessionPath,
            timeout: requestTimeout
        )
    }

    public func startSideQuestion(activeSessionId: String, sideQuestionId: String, question: String,
                                  previousTurns: [SideQuestionPreviousTurn]) async throws -> AsyncThrowingStream<SideQuestionTurn, Error> {
        let (stream, continuation) = AsyncThrowingStream<SideQuestionTurn, Error>.makeStream()
        let runs = sideQuestionRuns
        let run: SideQuestionConnections.Run
        do {
            run = try runs.reserve(activeSessionId: activeSessionId, sideQuestionId: sideQuestionId)
        } catch {
            throw SideQuestionNotStarted(underlying: error)
        }
        let abortCommand = DaemonCommand.abortSideQuestion(activeSessionId: activeSessionId, sideQuestionId: sideQuestionId)
        let timeout = requestTimeout
        continuation.onTermination = { [weak runs, weak run] reason in
            guard case .cancelled = reason, let runs, let run else { return }
            Task {
                if let client = runs.requestAbort(run) {
                    _ = try? await client.request(abortCommand, timeout: timeout)
                }
                runs.finish(run)
            }
        }

        var client: DaemonClient?
        var startSent = false
        var provenNotStarted = true
        do {
            try Task.checkCancellation()
            let pinned = try await connectClient(
                onEvent: { [weak runs, weak run] frame in
                    guard let runs, let run, frame.activeSessionId == activeSessionId else { return }
                    if let turn = frame.sideQuestionTurn, turn.id == sideQuestionId {
                        continuation.yield(turn)
                        if turn.status != .running {
                            continuation.finish()
                            runs.finish(run)
                        }
                    } else if frame.type == "session_closed" || frame.type == "session_detached" {
                        continuation.finish(throwing: DaemonClient.ClientError.connectionClosed)
                        runs.finish(run)
                    }
                },
                onDisconnect: { [weak runs, weak run] in
                    continuation.finish(throwing: DaemonClient.ClientError.connectionClosed)
                    if let run { runs?.finish(run) }
                }
            )
            client = pinned
            try Task.checkCancellation()
            let capabilities = pinned.hello?["serverCapabilities"]?.arrayValue ?? []
            if !previousTurns.isEmpty, !capabilities.contains(.string("side_question_transcript")) {
                throw SideQuestionTransportError.previousTurnsUnsupported
            }
            // The supervisor publishes side events only to attached clients. This
            // snapshot is not applied to the timeline or used as a resume cursor.
            _ = try await pinned.attach(activeSessionId: activeSessionId, timeout: timeout)
            try Task.checkCancellation()
            if runs.wasAbortRequested(run) {
                continuation.yield(SideQuestionTurn(id: sideQuestionId, question: question, status: .cancelled))
                continuation.finish()
                runs.finish(run)
                pinned.disconnect()
                return stream
            }
            let command = DaemonCommand.startSideQuestion(activeSessionId: activeSessionId,
                                                          sideQuestionId: sideQuestionId, question: question,
                                                          previousTurns: previousTurns)
            startSent = true
            provenNotStarted = false
            let response = try await pinned.rawRequest(command, timeout: timeout)
            defer {
                if !runs.isLive(run) { pinned.disconnect() }
            }
            guard response.command == command.type else {
                throw DaemonClient.ClientError.unexpectedResponse(response.command)
            }
            guard response.success else {
                // Preserve ordinary transport behavior for every correlated
                // refusal. Only its explicit wire form proves non-admission.
                startSent = false
                provenNotStarted = response.isExplicitResponse
                throw DaemonClient.ClientError.daemonRefusal(response.command, response.error)
            }
            try Task.checkCancellation()
            if runs.acknowledge(run, client: pinned) {
                do {
                    try await abortSideQuestion(activeSessionId: activeSessionId, sideQuestionId: sideQuestionId)
                } catch {
                    continuation.yield(SideQuestionTurn(id: sideQuestionId, question: question, answer: "",
                                                        status: .running, errorMessage: String(describing: error)))
                }
            }
            return stream
        } catch {
            if let client, startSent {
                // The request may have reached the daemon even if its reply did not.
                _ = await Task { try? await client.request(abortCommand, timeout: timeout) }.value
            }
            continuation.finish(throwing: error)
            runs.finish(run)
            client?.disconnect()
            if provenNotStarted { throw SideQuestionNotStarted(underlying: error) }
            throw error
        }
    }

    public func abortSideQuestion(activeSessionId: String, sideQuestionId: String) async throws {
        let runs = sideQuestionRuns
        guard let (run, client) = runs.requestAbort(activeSessionId: activeSessionId, sideQuestionId: sideQuestionId)
        else { return }
        do {
            _ = try await client.request(.abortSideQuestion(activeSessionId: activeSessionId, sideQuestionId: sideQuestionId),
                                         timeout: requestTimeout)
        } catch {
            // A terminal frame can end the stream and close the socket before the abort reply.
            if runs.isLive(run) { throw error }
        }
    }

    private func connectClient(
        onEvent: (@Sendable (DaemonEventFrame) -> Void)? = nil,
        onDisconnect: (@Sendable () -> Void)? = nil
    ) async throws -> DaemonClient {
        let cliPath = self.cliPath
        let explicitSocketPath = self.socketPath
        let handshakeTimeout = self.handshakeTimeout
        let metrics = self.metrics

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    // Cached discovery + one stale-socket retry, shared with
                    // every other daemon caller (issue #183).
                    let client = try DaemonDiscovery.connect(
                        cliPath: cliPath,
                        explicitSocketPath: explicitSocketPath,
                        clientId: "prime-fleet-send",
                        timeout: handshakeTimeout,
                        metrics: metrics,
                        onEvent: onEvent,
                        onDisconnect: onDisconnect
                    )
                    continuation.resume(returning: client)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

/// Serializes abort intent and start acknowledgement. Events stay on the
/// client's reader thread, so the consumer sees the daemon's update order.
private final class SideQuestionConnections: @unchecked Sendable {
    final class Run: Sendable {
        let activeSessionId: String
        let id: String

        init(activeSessionId: String, id: String) {
            self.activeSessionId = activeSessionId
            self.id = id
        }
    }

    private struct Entry {
        let run: Run
        var client: DaemonClient?
        var abortRequested = false
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    deinit {
        for entry in entries.values { entry.client?.disconnect() }
    }

    func reserve(activeSessionId: String, sideQuestionId: String) throws -> Run {
        try lock.withLock {
            guard entries[sideQuestionId] == nil else { throw SideQuestionTransportError.duplicateRun }
            let run = Run(activeSessionId: activeSessionId, id: sideQuestionId)
            entries[sideQuestionId] = Entry(run: run)
            return run
        }
    }

    func requestAbort(activeSessionId: String, sideQuestionId: String) -> (Run, DaemonClient)? {
        lock.withLock {
            guard let entry = entries[sideQuestionId], entry.run.activeSessionId == activeSessionId else { return nil }
            entries[sideQuestionId]?.abortRequested = true
            return entry.client.map { (entry.run, $0) }
        }
    }

    func requestAbort(_ run: Run) -> DaemonClient? {
        lock.withLock {
            guard entries[run.id]?.run === run else { return nil }
            entries[run.id]?.abortRequested = true
            return entries[run.id]?.client
        }
    }

    func wasAbortRequested(_ run: Run) -> Bool {
        lock.withLock { entries[run.id]?.run === run && entries[run.id]?.abortRequested == true }
    }

    func isLive(_ run: Run) -> Bool {
        lock.withLock { entries[run.id]?.run === run }
    }

    func acknowledge(_ run: Run, client: DaemonClient) -> Bool {
        lock.withLock {
            guard entries[run.id]?.run === run else { return false }
            entries[run.id]?.client = client
            return entries[run.id]?.abortRequested == true
        }
    }

    func finish(_ run: Run) {
        let client = lock.withLock {
            guard entries[run.id]?.run === run else { return nil as DaemonClient? }
            return entries.removeValue(forKey: run.id)?.client
        }
        client?.disconnect()
    }
}
