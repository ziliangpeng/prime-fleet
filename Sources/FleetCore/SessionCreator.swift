/// Creating new root Prime Agent sessions through the daemon (issue #27,
/// requirements/system/session-lifecycle.md): the
/// "+" button sends `create` without `sessionPath`, with `config` carrying the
/// working directory and an optional provider/model — exactly like starting
/// `prime-agent` in a terminal.
import Foundation

public enum NewSessionConfigError: Error, Equatable, CustomStringConvertible {
    case missingWorkingDirectory
    case invalidModelSpec(String)

    public var description: String {
        switch self {
        case .missingWorkingDirectory:
            return "working directory is required"
        case let .invalidModelSpec(spec):
            return "model must look like provider/id (got \"\(spec)\")"
        }
    }
}

/// The `config` payload of a `create` command without `sessionPath`
/// (docs/daemon-protocol.md): the directory the new session runs in, plus an
/// optional provider/model pair. The session's model is chosen here, not per
/// message; an empty model means the daemon/CLI default.
public struct NewSessionConfig: Equatable, Sendable {
    public let cwd: String
    public let provider: String?
    public let model: String?

    /// Parse the New Session sheet's inputs: a working directory plus an
    /// optional `provider/id` string (split like the CLI's `--model p/id`).
    /// Anything malformed is rejected before the daemon is contacted.
    public init(cwd: String, modelSpec: String?) throws {
        let trimmedCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCwd.isEmpty else {
            throw NewSessionConfigError.missingWorkingDirectory
        }
        self.cwd = trimmedCwd
        if let spec = modelSpec?.trimmingCharacters(in: .whitespacesAndNewlines), !spec.isEmpty {
            let parts = spec.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
                throw NewSessionConfigError.invalidModelSpec(spec)
            }
            self.provider = parts[0]
            self.model = parts[1]
        } else {
            self.provider = nil
            self.model = nil
        }
    }

    /// The daemon `create` command's `config` object. `executionMode:
    /// "interactive"` matches the shape the issue #1 spike verified live and
    /// the terminal UI's own new sessions.
    public var wireValue: JSONValue {
        var fields: [String: JSONValue] = [
            "cwd": .string(cwd),
            "executionMode": .string("interactive"),
        ]
        if let provider { fields["provider"] = .string(provider) }
        if let model { fields["model"] = .string(model) }
        return .object(fields)
    }
}

/// The result of a successful `create` without `sessionPath`: the live
/// `activeSessionId` to attach to (plus the durable ids when the daemon
/// reports them, used to find the row in the Sessions list).
public struct CreatedSession: Equatable, Sendable {
    public let activeSessionId: String
    public let sessionId: String?
    public let sessionFile: String?

    public init(activeSessionId: String, sessionId: String? = nil, sessionFile: String? = nil) {
        self.activeSessionId = activeSessionId
        self.sessionId = sessionId
        self.sessionFile = sessionFile
    }

    public init?(data: JSONValue) {
        guard let activeId = (data["activeSessionId"] ?? data["id"])?.stringValue, !activeId.isEmpty else {
            return nil
        }
        self.init(
            activeSessionId: activeId,
            sessionId: data["sessionId"]?.stringValue,
            sessionFile: data["sessionFile"]?.stringValue
        )
    }
}

/// Anything that can start a new root session through the daemon, so
/// `FleetViewModel` is unit-tested with fakes while production speaks the
/// daemon protocol (requirements/system/session-lifecycle.md).
public protocol SessionCreator: Sendable {
    func createSession(config: NewSessionConfig) async throws -> CreatedSession
}

/// Production `SessionCreator`: discovers the daemon socket (unless an
/// explicit `socketPath` is given), opens a short-lived `DaemonClient`, and
/// sends `create` without `sessionPath` — the same command the terminal UI
/// uses to start a new session.
public struct DaemonSessionCreator: SessionCreator {
    public let cliPath: String
    public let socketPath: String?
    public let handshakeTimeout: TimeInterval
    public let requestTimeout: TimeInterval
    public let metrics: DaemonRPCMetrics?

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

    public func createSession(config: NewSessionConfig) async throws -> CreatedSession {
        let client = try await connectClient()
        defer { client.disconnect() }
        let data = try await client.request(
            .create(sessionPath: nil, config: config.wireValue),
            timeout: requestTimeout
        )
        guard let created = CreatedSession(data: data) else {
            throw DaemonClient.ClientError.unexpectedResponse("create returned no session id")
        }
        return created
    }

    private func connectClient() async throws -> DaemonClient {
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
                        clientId: "prime-fleet-create",
                        timeout: handshakeTimeout,
                        metrics: metrics
                    )
                    continuation.resume(returning: client)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
