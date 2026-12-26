/// Abstraction over attaching to one live daemon session so `FleetViewModel`
/// can be unit-tested with fakes while production uses `DaemonClient` (requirements/system/daemon-client.md).
import Foundation

/// Active attachment to one session. Calling `startDeliveringEvents()` flushes
/// any frames that arrived right after the snapshot and enables live delivery;
/// `detach()` unsubscribes and closes the client socket without stopping the
/// remote session.
public protocol AttachedSessionHandle: Sendable {
    func startDeliveringEvents()
    func detach() async
    /// Synchronous, bounded polite detach for process-exit paths (#170): the
    /// `detach` frame must be flushed to the daemon socket before the app
    /// quits, so the call cannot just schedule an async task.
    func detachBlocking(timeout: TimeInterval)
}

extension AttachedSessionHandle {
    /// Default bounded synchronous detach: run the async `detach()` on a
    /// detached task and wait at most `timeout` seconds for it. Test fakes
    /// only implement `detach()` and get this for free; anything slower than
    /// the bound is abandoned, never deadlocking the caller (#170).
    public func detachBlocking(timeout: TimeInterval) {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await self.detach()
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
    }
}

/// The outcome of attaching to one session: the initial snapshot plus the live handle.
public struct AttachResult: Sendable {
    public let snapshot: DaemonSnapshot
    public let handle: any AttachedSessionHandle

    public init(snapshot: DaemonSnapshot, handle: any AttachedSessionHandle) {
        self.snapshot = snapshot
        self.handle = handle
    }
}

/// Connects to a daemon and attaches to a single live session.
public protocol SessionAttacher: Sendable {
    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult

    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        trace: AttachTrace?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult
}

extension SessionAttacher {
    public func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        trace: AttachTrace?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        try await attach(
            activeSessionId: activeSessionId, resumeCursor: resumeCursor,
            onEvent: onEvent, onDisconnect: onDisconnect
        )
    }
}

/// Production `SessionAttacher`: discovers the daemon socket (unless an explicit
/// `socketPath` is provided), opens one `DaemonClient` for the selected session,
/// attaches with chunked snapshot support, and buffers any coalesced post-snapshot
/// frames until `startDeliveringEvents()` is called.
public struct DaemonSessionAttacher: SessionAttacher {
    public let cliPath: String
    public let socketPath: String?
    public let handshakeTimeout: TimeInterval
    public let attachTimeout: TimeInterval
    public let metrics: DaemonRPCMetrics?

    public init(
        cliPath: String = DaemonDiscovery.cliPath,
        socketPath: String? = nil,
        handshakeTimeout: TimeInterval = DaemonClient.handshakeTimeout,
        attachTimeout: TimeInterval = DaemonClient.requestTimeout,
        metrics: DaemonRPCMetrics? = nil
    ) {
        self.cliPath = cliPath
        self.socketPath = socketPath
        self.handshakeTimeout = handshakeTimeout
        self.attachTimeout = attachTimeout
        self.metrics = metrics
    }

    public func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        try await attach(
            activeSessionId: activeSessionId, resumeCursor: resumeCursor, trace: nil,
            onEvent: onEvent, onDisconnect: onDisconnect
        )
    }

    public func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        trace: AttachTrace?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        let gate = EventGate(onEvent: onEvent, onDisconnect: onDisconnect)
        let cliPath = self.cliPath
        let explicitSocketPath = self.socketPath
        let handshakeTimeout = self.handshakeTimeout
        let metrics = self.metrics

        let client: DaemonClient = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                trace?.end(.queueWait)
                do {
                    // Cached discovery + one stale-socket retry, shared with
                    // every other daemon caller (issue #183).
                    let client = try DaemonDiscovery.connect(
                        cliPath: cliPath,
                        explicitSocketPath: explicitSocketPath,
                        clientId: "prime-fleet-view",
                        timeout: handshakeTimeout,
                        metrics: metrics,
                        trace: trace,
                        onEvent: { frame in
                            guard !frame.type.hasPrefix("session_snapshot_") else { return }
                            gate.receiveEvent(frame)
                        },
                        onDisconnect: {
                            gate.receiveDisconnect()
                        }
                    )
                    continuation.resume(returning: client)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        do {
            let snapshot = try await client.attach(
                activeSessionId: activeSessionId,
                resumeCursor: resumeCursor,
                timeout: attachTimeout,
                trace: trace
            )
            let handle = DaemonAttachedHandle(
                client: client,
                activeSessionId: activeSessionId,
                gate: gate
            )
            return AttachResult(snapshot: snapshot, handle: handle)
        } catch {
            gate.cancel()
            // Best-effort polite detach before closing the socket (#170): a
            // no-op if the daemon never registered the attach, and a cleanup
            // of the routed attach if it did (the failed attach may have
            // already subscribed server-side).
            _ = try? await client.detach(activeSessionId: activeSessionId, timeout: 0.3)
            client.disconnect()
            throw error
        }
    }
}

/// Buffers frames arriving between `connect` and `startDeliveringEvents()` so
/// coalesced events after a snapshot are neither lost nor applied out of order.
private final class EventGate: @unchecked Sendable {
    private let lock = NSLock()
    private let onEvent: @Sendable (DaemonEventFrame) -> Void
    private let onDisconnect: @Sendable () -> Void
    private var started = false
    private var cancelled = false
    private var bufferedEvents: [DaemonEventFrame] = []
    private var disconnectedPending = false

    init(
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) {
        self.onEvent = onEvent
        self.onDisconnect = onDisconnect
    }

    func receiveEvent(_ frame: DaemonEventFrame) {
        let shouldDeliver: Bool = lock.withLock {
            if cancelled { return false }
            if started { return true }
            bufferedEvents.append(frame)
            return false
        }
        if shouldDeliver {
            onEvent(frame)
        }
    }

    func receiveDisconnect() {
        let shouldDeliver: Bool = lock.withLock {
            if cancelled { return false }
            if started { return true }
            disconnectedPending = true
            return false
        }
        if shouldDeliver {
            onDisconnect()
        }
    }

    func start() {
        let (events, disconnected): ([DaemonEventFrame], Bool) = lock.withLock {
            guard !cancelled, !started else { return ([], false) }
            started = true
            let events = bufferedEvents
            bufferedEvents = []
            let disconnected = disconnectedPending
            disconnectedPending = false
            return (events, disconnected)
        }
        for frame in events {
            onEvent(frame)
        }
        if disconnected {
            onDisconnect()
        }
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            bufferedEvents = []
            disconnectedPending = false
        }
    }
}

private final class DaemonAttachedHandle: AttachedSessionHandle, @unchecked Sendable {
    private let client: DaemonClient
    private let activeSessionId: String
    private let gate: EventGate
    private let lock = NSLock()
    private var detached = false

    init(client: DaemonClient, activeSessionId: String, gate: EventGate) {
        self.client = client
        self.activeSessionId = activeSessionId
        self.gate = gate
    }

    func startDeliveringEvents() {
        gate.start()
    }

    func detach() async {
        let alreadyDetached = lock.withLock { () -> Bool in
            if detached { return true }
            detached = true
            return false
        }
        guard !alreadyDetached else { return }
        gate.cancel()
        // Best-effort polite detach with a short timeout, then always close the socket.
        _ = try? await client.detach(activeSessionId: activeSessionId, timeout: 1.0)
        client.disconnect()
    }

    /// Synchronous quit path (#170): send the polite `detach` and close the
    /// socket, bounded by `timeout`, so the frame is flushed before the app
    /// process exits. `DaemonClient` runs entirely on background queues and
    /// reader threads — never the main actor — so waiting here from the main
    /// thread cannot deadlock; the semaphore bound caps the wait if the
    /// daemon is unresponsive. Guarded by the same `detached` flag as
    /// `detach()`, so a double call is a no-op.
    func detachBlocking(timeout: TimeInterval) {
        let alreadyDetached = lock.withLock { () -> Bool in
            if detached { return true }
            detached = true
            return false
        }
        guard !alreadyDetached else { return }
        gate.cancel()
        let done = DispatchSemaphore(value: 0)
        let client = self.client
        let activeSessionId = self.activeSessionId
        Task.detached {
            // Best-effort polite detach with the caller's bound, then always
            // close the socket.
            _ = try? await client.detach(activeSessionId: activeSessionId, timeout: timeout)
            client.disconnect()
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
    }
}
