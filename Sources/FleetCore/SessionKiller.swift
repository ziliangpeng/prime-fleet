/// Stopping a live session worker through the daemon `kill` command
/// (issue #99). Retire Bot and Archive Session can stop a live worker
/// before updating sidebar membership, without sending prompts.
import Foundation

/// Abstraction over the daemon `kill` so `FleetViewModel` is unit-tested with
/// a recording fake while production speaks the real protocol (requirements/system/session-lifecycle.md).
public protocol SessionKiller: Sendable {
    /// Stop the live worker of `activeSessionId`. A saved (offline) session
    /// keeps its file; `create` with its path brings it back.
    func kill(activeSessionId: String) async throws
}

/// Production `SessionKiller`: discover the daemon socket (unless an explicit
/// `socketPath` is given), open a short-lived `DaemonClient`, send `kill`,
/// disconnect — the same shape as the sender, creator and status controller.
public struct DaemonSessionKiller: SessionKiller {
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

    public func kill(activeSessionId: String) async throws {
        let client = try await connectClient()
        defer { client.disconnect() }
        let response = try await client.rawRequest(.kill(activeSessionId: activeSessionId), timeout: requestTimeout)
        guard response.isExplicitResponse, response.command == "kill" else {
            throw DaemonClient.ClientError.unexpectedResponse("expected an explicit kill response")
        }
        guard response.success else { throw DaemonClient.ClientError.daemonRefusal("kill", response.error) }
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
                        clientId: "prime-fleet-kill",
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
