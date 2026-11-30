/// Sending user messages and waking saved sessions through `DaemonClient`
/// (requirements/product.md P6; requirements/architecture.md A3, A7).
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
    public let baselineMatchingCount: Int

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

/// Pure decision logic for Return / Shift+Return / Option+Return / IME
/// composition in the multi-line composer (requirements/product.md P6, #43).
public enum ComposerReturnAction: Equatable, Sendable {
    /// Send now, carrying the mode the keys picked (#43).
    case send(SendMode)
    case insertNewline
    case ignoreForIME
}

public enum ComposerKeyLogic {
    /// Decide what Return should do (#43): Return sends as **steer**,
    /// Option+Return sends as **follow-up**, Shift+Return (or any other
    /// modifier combination) inserts a newline. Return while an input method
    /// (e.g. Chinese IME) is composing must never send.
    public static func actionForReturn(
        hasMarkedText: Bool,
        hadMarkedTextOnKeyDown: Bool,
        shiftPressed: Bool,
        optionPressed: Bool = false,
        otherModifiersPressed: Bool = false
    ) -> ComposerReturnAction {
        if hasMarkedText || hadMarkedTextOnKeyDown {
            return .ignoreForIME
        }
        if shiftPressed || otherModifiersPressed {
            return .insertNewline
        }
        return optionPressed ? .send(.followUp) : .send(.steer)
    }
}

/// Key-cue text for the composer (#43): which key sends in which mode, and a
/// longer form while the target session is busy that says what each mode does.
public enum ComposerHint {
    public static let idle = "↩ steer · ⌥↩ follow-up"
    public static let busy =
        "Busy — ↩ steer (next step) · ⌥↩ follow-up (after it finishes)"

    public static func hint(isBusy: Bool) -> String {
        isBusy ? busy : idle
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
/// daemon protocol (A3, A7).
public protocol SessionSender: Sendable {
    /// Deliver a genuine user message to an online session.
    func send(activeSessionId: String, message: String, mode: SendMode) async throws

    /// Open a saved (offline) session file through the daemon, returning its
    /// live `activeSessionId`.
    func openSavedSession(sessionPath: String) async throws -> String
}

/// Production `SessionSender`: discovers the daemon socket (unless an explicit
/// `socketPath` is given), opens a short-lived `DaemonClient`, and sends
/// `prompt` (`streamingBehavior: followUp | steer`, `queueIfBusy: true`) or
/// `create` (`sessionPath`) — matching the terminal UI.
public struct DaemonSessionSender: SessionSender {
    public let cliPath: String
    public let socketPath: String?
    public let handshakeTimeout: TimeInterval
    public let requestTimeout: TimeInterval

    public init(
        cliPath: String = DaemonDiscovery.cliPath,
        socketPath: String? = nil,
        handshakeTimeout: TimeInterval = DaemonClient.handshakeTimeout,
        requestTimeout: TimeInterval = DaemonClient.requestTimeout
    ) {
        self.cliPath = cliPath
        self.socketPath = socketPath
        self.handshakeTimeout = handshakeTimeout
        self.requestTimeout = requestTimeout
    }

    public func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        let client = try await connectClient()
        defer { client.disconnect() }
        let behavior: StreamingBehavior = (mode == .steer) ? .steer : .followUp
        _ = try await client.prompt(
            activeSessionId: activeSessionId,
            message: message,
            behavior: behavior,
            queueIfBusy: true,
            timeout: requestTimeout
        )
    }

    public func openSavedSession(sessionPath: String) async throws -> String {
        let client = try await connectClient()
        defer { client.disconnect() }
        return try await client.openSavedSession(
            sessionPath: sessionPath,
            timeout: requestTimeout
        )
    }

    private func connectClient() async throws -> DaemonClient {
        let cliPath = self.cliPath
        let explicitSocketPath = self.socketPath
        let handshakeTimeout = self.handshakeTimeout

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let path = try explicitSocketPath ?? DaemonDiscovery.socketPath(cliPath: cliPath)
                    let client = DaemonClient(socketPath: path, clientId: "prime-fleet-send")
                    try client.connect(timeout: handshakeTimeout)
                    continuation.resume(returning: client)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
