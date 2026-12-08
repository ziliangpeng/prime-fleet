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

/// Pure decision logic for the composer's Return keys, driven by the AppKit
/// `doCommandBy:` selector they resolve to (requirements/product.md P6, #43).
public enum ComposerReturnAction: Equatable, Sendable {
    /// Send now, carrying the mode the keys picked (#43).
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
    /// Decisions: Return sends as **steer**, Option+Return sends as
    /// **follow-up**, Shift+Return (and Shift+Option+Return) inserts a
    /// newline. Control+Return inserts a line break (AppKit's own meaning for
    /// the key); Command+Return does nothing (`noop:`). Any Return command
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
            if optionPressed {
                return .send(.followUp)
            }
            // Option+Return arrives as insertNewlineIgnoringFieldEditor:;
            // insertNewline: without Option is a plain Return. The ignoring
            // selector without Option or Shift is not a Return key at all
            // (Control+O), so AppKit's own meaning is kept.
            return selectorName == insertNewlineSelector ? .send(.steer) : .appkitDefault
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
                    // Cached discovery + one stale-socket retry, shared with
                    // every other daemon caller (issue #183).
                    let client = try DaemonDiscovery.connect(
                        cliPath: cliPath,
                        explicitSocketPath: explicitSocketPath,
                        clientId: "prime-fleet-send",
                        timeout: handshakeTimeout
                    )
                    continuation.resume(returning: client)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
