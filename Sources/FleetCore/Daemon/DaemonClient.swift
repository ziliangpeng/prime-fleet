import Foundation

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// A thin client of the Prime Agent daemon's public local socket, like the
/// terminal UI's own client: connect, read `daemon_hello`, send command
/// envelopes, match responses by id, and receive every other frame as an
/// event. It adds no agent behaviour and never touches session files.
public final class DaemonClient: @unchecked Sendable {
    public enum ClientError: Error, CustomStringConvertible, Sendable {
        case connectFailed(String)
        case reusedClient
        case handshakeTimeout
        case connectionClosed
        case unknownProtocol(String)
        case requestTimeout(String)
        case daemonRefusal(String, String?)
        case snapshotFailed(String)
        case unexpectedResponse(String)

        public var description: String {
            switch self {
            case let .connectFailed(socket):
                return "failed to connect to the Prime Agent daemon socket \(socket)"
            case .reusedClient:
                return "this DaemonClient has already connected once; create a new instance to reconnect"
            case .handshakeTimeout:
                return "timed out waiting for the daemon handshake"
            case .connectionClosed:
                return "the daemon connection closed"
            case let .unknownProtocol(name):
                return "the daemon speaks an unknown protocol \(name)"
            case let .requestTimeout(command):
                return "timed out waiting for the daemon response to \(command)"
            case let .daemonRefusal(command, error):
                return "the daemon refused \(command)\(error.map { ": \($0)" } ?? "")"
            case let .snapshotFailed(reason):
                return "daemon snapshot failed: \(reason)"
            case let .unexpectedResponse(reason):
                return "unexpected daemon response: \(reason)"
            }
        }
    }

    typealias SocketWrite = @Sendable (Int32, UnsafeRawPointer, Int) -> Int
    typealias SocketRead = @Sendable (Int32, UnsafeMutableRawPointer, Int) -> Int

    private struct WriteFailed: Error {}

    private enum ReadError: Error {
        case timeout
        case closed
    }

    /// The full `daemon_hello` frame (schema id, app version, capabilities).
    public private(set) var hello: JSONValue?
    /// The negotiated protocol version (`min(client, server)`).
    public private(set) var negotiatedProtocolVersion: UInt64 = daemonProtocolVersion
    public let socketPath: String

    private let clientId: String
    private let metrics: DaemonRPCMetrics?
    private let socketWrite: SocketWrite
    private let socketRead: SocketRead
    private var nextRequestId = 0
    private let queue: DispatchQueue
    /// Serializes `writeAll` calls only. The main queue must never host a
    /// stalled write (it also runs event dispatch), so writes get their own
    /// queue: two concurrent requests on one client write whole lines one
    /// after the other instead of interleaving bytes on the socket (#60).
    private let writeQueue: DispatchQueue
    private let preparedNow: @Sendable () -> ContinuousClock.Instant
    private let encodePrepared: @Sendable (JSONValue) throws -> Data
    private let duplicatePreparedSocket: @Sendable (Int32) -> Int32
    private var pending: [String: PendingSlot] = [:]
    private var eventSink: ((DaemonEventFrame) -> Void)?
    private var disconnectSink: (() -> Void)?
    private var eventTaps: [UUID: (DaemonEventFrame) -> Void] = [:]
    private var socketFD: Int32 = -1
    private var closed = false
    /// Set once a reader thread has been spawned for this instance. A second
    /// `connect` would spawn a second reader thread; two threads reading one
    /// socket steal frames from each other, so reuse is refused instead.
    private var readerStarted = false
    /// Persistent unread byte buffer owned exclusively by the single reader
    /// path (`connect` before spawning the reader thread, then `readLoop`).
    private var readBuffer: [UInt8] = []

    /// Timeout budget for the hello handshake (a daemon loading a very large
    /// session can take a while to greet).
    public static let handshakeTimeout: TimeInterval = 15

    /// Default per-request timeout, mirroring the official clients.
    public static let requestTimeout: TimeInterval = 30

    public convenience init(
        socketPath: String,
        clientId: String = "prime-fleet",
        metrics: DaemonRPCMetrics? = nil
    ) {
        self.init(socketPath: socketPath, clientId: clientId, metrics: metrics, socketWrite: Darwin.write)
    }

    // Tests inject the syscalls to observe reads and writes around a
    // disconnect, and the prepared-prompt dependencies.
    init(
        socketPath: String,
        clientId: String = "prime-fleet",
        metrics: DaemonRPCMetrics? = nil,
        socketWrite: @escaping SocketWrite,
        socketRead: @escaping SocketRead = Darwin.read,
        queue: DispatchQueue = DispatchQueue(label: "fleet.daemon-client"),
        writeQueue: DispatchQueue = DispatchQueue(label: "fleet.daemon-client.write"),
        preparedNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        encodePrepared: @escaping @Sendable (JSONValue) throws -> Data = { try JSONEncoder().encode($0) },
        duplicatePreparedSocket: @escaping @Sendable (Int32) -> Int32 = { dup($0) }
    ) {
        self.socketPath = socketPath
        self.clientId = clientId + ":" + UUID().uuidString
        self.metrics = metrics
        self.socketWrite = socketWrite
        self.socketRead = socketRead
        self.queue = queue
        self.writeQueue = writeQueue
        self.preparedNow = preparedNow
        self.encodePrepared = encodePrepared
        self.duplicatePreparedSocket = duplicatePreparedSocket
    }

    deinit {
        disconnect()
    }

    /// Connect and complete the `daemon_hello` handshake. `onEvent` receives
    /// every non-response frame while the client stays connected, and
    /// `onDisconnect` runs if the connection closes unexpectedly.
    ///
    /// One connect per instance: `disconnect` does not wait for the reader
    /// thread to drain, so reconnecting the same instance could leave two
    /// readers on one socket. Create a new `DaemonClient` to reconnect (every
    /// caller already does).
    public func connect(
        timeout: TimeInterval = DaemonClient.handshakeTimeout,
        trace: AttachTrace? = nil,
        onEvent: ((DaemonEventFrame) -> Void)? = nil,
        onDisconnect: (() -> Void)? = nil
    ) throws {
        try connect(timeout: timeout, trace: trace, round: .first, onEvent: onEvent, onDisconnect: onDisconnect) {
            trace?.fail($0)
        }
    }

    func connect(
        timeout: TimeInterval,
        trace: AttachTrace?,
        round: ConnectRound,
        onEvent: ((DaemonEventFrame) -> Void)?,
        onDisconnect: (() -> Void)?,
        onFailure: (DaemonRPCMetrics.Outcome) -> Void
    ) throws {
        let socketConnectStarted = ContinuousClock.now
        trace?.begin(.socketConnect, round: round, at: socketConnectStarted)
        func socketFinished(_ outcome: DaemonRPCMetrics.Outcome, at ended: ContinuousClock.Instant = .now) {
            metrics?.record(operation: .connect, phase: .socketConnect, outcome: outcome,
                            started: socketConnectStarted, ended: ended)
            trace?.end(.socketConnect, round: round, outcome: outcome, at: ended)
            if outcome != .ok { onFailure(outcome) }
        }
        if queue.sync(execute: { readerStarted }) {
            socketFinished(.protocolError)
            throw ClientError.reusedClient
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            socketFinished(.connectFailed)
            throw ClientError.connectFailed(socketPath)
        }
        #if canImport(Darwin)
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        #endif

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            socketFinished(.connectFailed)
            throw ClientError.connectFailed(socketPath)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in pathBytes.enumerated() {
                buffer[index] = byte
            }
        }

        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            close(fd)
            socketFinished(.connectFailed)
            throw ClientError.connectFailed(socketPath)
        }
        // The reader keeps its own descriptor, so disconnect() cannot let its number be reused mid-read.
        let readerFD = dup(fd)
        guard readerFD >= 0 else {
            close(fd)
            socketFinished(.connectFailed)
            throw ClientError.connectFailed(socketPath)
        }
        var readerThreadOwnsFD = false
        defer { if !readerThreadOwnsFD { close(readerFD) } }

        let handshakeStarted = ContinuousClock.now
        socketFinished(.ok, at: handshakeStarted)
        trace?.begin(.hello, round: round, at: handshakeStarted)
        func helloFinished(_ outcome: DaemonRPCMetrics.Outcome) {
            let ended = ContinuousClock.now
            metrics?.record(operation: .connect, phase: .helloHandshake, outcome: outcome,
                            started: handshakeStarted, ended: ended)
            trace?.end(.hello, round: round, outcome: outcome, at: ended)
            if outcome != .ok { onFailure(outcome) }
        }

        queue.sync {
            closed = false
            socketFD = fd
            eventSink = onEvent
            disconnectSink = onDisconnect
        }
        readBuffer.removeAll(keepingCapacity: true)

        // The daemon greets immediately on connect; only after the hello may
        // commands flow.
        let helloFrame: String
        do {
            helloFrame = try readLine(fd: readerFD, timeout: timeout)
        } catch ReadError.timeout {
            helloFinished(.timeout)
            disconnect()
            throw ClientError.handshakeTimeout
        } catch {
            helloFinished(.connectionClosed)
            disconnect()
            throw ClientError.connectionClosed
        }
        guard let line = DaemonLine.decode(line: helloFrame),
            case let .hello(value) = line
        else {
            helloFinished(.protocolError)
            disconnect()
            throw ClientError.handshakeTimeout
        }
        let name = value["protocol"]?["name"]?.stringValue ?? ""
        guard name == daemonProtocolName else {
            helloFinished(.protocolError)
            disconnect()
            throw ClientError.unknownProtocol(name)
        }
        let serverVersion = value["protocol"]?["version"]?.intValue.flatMap { $0 > 0 ? UInt64($0) : nil }
            ?? daemonProtocolVersion
        let negotiated = min(daemonProtocolVersion, serverVersion)
        queue.sync {
            hello = value
            negotiatedProtocolVersion = negotiated
        }

        // Reader thread: dispatch frames for the rest of the connection. The
        // flag is claimed under the lock so a concurrent second `connect`
        // cannot spawn two readers either.
        let spawnReader = queue.sync { () -> Bool in
            if readerStarted { return false }
            readerStarted = true
            return true
        }
        guard spawnReader else {
            helloFinished(.protocolError)
            disconnect()
            throw ClientError.reusedClient
        }
        let thread = Thread { [weak self] in
            defer { close(readerFD) }
            self?.readLoop(fd: readerFD)
        }
        thread.name = "fleet-daemon-reader"
        readerThreadOwnsFD = true
        thread.start()
        helloFinished(.ok)
    }

    /// Register an additional event observer. Returns a token for `removeEventObserver`.
    @discardableResult
    public func addEventObserver(_ handler: @escaping (DaemonEventFrame) -> Void) -> UUID {
        let token = UUID()
        queue.sync {
            eventTaps[token] = handler
        }
        return token
    }

    public func removeEventObserver(_ token: UUID) {
        queue.sync {
            _ = eventTaps.removeValue(forKey: token)
        }
    }

    // MARK: - High-level commands

    public func listSessions(
        all: Bool? = nil,
        timeout: TimeInterval = DaemonClient.requestTimeout
    ) async throws -> [JSONValue] {
        let data = try await request(.list(all: all), timeout: timeout)
        return data["sessions"]?.arrayValue ?? []
    }

    /// A roster refresh keeps its ordinary projection even when the raw
    /// response cannot establish strict proof. Guarded sends use only strict
    /// rows, never the permissive fallback; Continue requests live rows only.
    func listResponse(all: Bool = true, timeout: TimeInterval) async throws -> DaemonResponse {
        let response = try await rawRequest(.list(all: all), timeout: timeout)
        guard response.success else { throw ClientError.daemonRefusal(response.command, response.error) }
        return response
    }

    /// Attach to one live session and assemble its snapshot (whether streamed
    /// in chunks or delivered inline).
    public func attach(
        activeSessionId: String,
        capabilities: [String] = defaultAttachCapabilities,
        resumeCursor: ResumeCursor? = nil,
        durableSessionId: String? = nil,
        timeout: TimeInterval = DaemonClient.requestTimeout,
        trace: AttachTrace? = nil
    ) async throws -> DaemonSnapshot {
        let lock = NSLock()
        var assembler = SnapshotAssembler(
            activeSessionId: activeSessionId,
            resumeCursor: resumeCursor,
            capabilities: capabilities,
            durableSessionId: durableSessionId
        )
        var latestState: SnapshotAssembler.State = .waitingForStream
        var tracedStreamID: String?

        func finishStream(_ terminal: SnapshotAssembler.Terminal, at receivedAt: ContinuousClock.Instant) {
            tracedStreamID = nil
            switch terminal {
            case .end:
                trace?.transition(from: .snapshotStream, to: .mainResume, at: receivedAt)
            case .failed:
                trace?.fail(.snapshotFailed, at: receivedAt)
            }
        }

        // Register BEFORE sending `attach` so streamed snapshot frames that
        // arrive immediately after the response are never missed.
        let token = addEventObserver { frame in
            guard frame.type.hasPrefix("session_snapshot_") else { return }
            lock.withLock {
                if let streamID = tracedStreamID, let terminal = assembler.terminal(in: frame, for: streamID) {
                    finishStream(terminal, at: frame.receivedAt)
                }
                latestState = assembler.applyEvent(frame)
            }
        }
        defer { removeEventObserver(token) }

        // Only the reader can separate the response and stream from the time
        // it takes the polling task (and then the main actor) to resume.
        let onResponse: PendingSlot.ResponseObserver? = trace.map { trace in
            { response, receivedAt in
                guard response.success else {
                    trace.fail(.daemonRefusal, at: receivedAt)
                    return
                }
                lock.withLock {
                    if let streamID = SnapshotAssembler.streamID(in: response.data ?? .null) {
                        trace.transition(from: .attachResponse, to: .snapshotStream, at: receivedAt)
                        tracedStreamID = streamID
                        if let terminal = assembler.bufferedTerminal(for: streamID) {
                            // The daemon can send frames before the response. The
                            // snapshot is not usable until the response identifies it.
                            finishStream(terminal, at: receivedAt)
                        }
                    } else if assembler.bufferedTerminal(for: nil) == .failed {
                        trace.fail(.snapshotFailed, at: receivedAt)
                    } else {
                        trace.transition(from: .attachResponse, to: .mainResume, at: receivedAt)
                    }
                }
            }
        }
        let response = try await rawRequest(
            .attach(
                activeSessionId: activeSessionId,
                capabilities: capabilities,
                resumeCursor: resumeCursor
            ),
            timeout: timeout,
            trace: trace,
            onResponse: onResponse
        )
        guard response.success else { throw ClientError.daemonRefusal(response.command, response.error) }
        let snapshotStarted = ContinuousClock.now
        lock.withLock {
            latestState = assembler.applyAttachResponse(
                response.data ?? .null,
                explicitSuccessfulAttach: response.isExplicitResponse && response.command == "attach"
            )
        }

        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let state = lock.withLock { latestState }
            switch state {
            case var .completed(snapshot):
                snapshot.hasVerifiedAttachIdentity = snapshot.hasVerifiedAttachIdentity
                    && response.isExplicitResponse && response.command == "attach"
                metrics?.record(
                    operation: .attach,
                    phase: .attachSnapshot,
                    outcome: .ok,
                    started: snapshotStarted
                )
                return snapshot
            case let .failed(reason):
                trace?.fail(.snapshotFailed)
                metrics?.record(
                    operation: .attach,
                    phase: .attachSnapshot,
                    outcome: .snapshotFailed,
                    started: snapshotStarted
                )
                throw ClientError.snapshotFailed(reason)
            case .waitingForStream:
                if isClosed {
                    trace?.fail(.connectionClosed)
                    metrics?.record(
                        operation: .attach,
                        phase: .attachSnapshot,
                        outcome: .connectionClosed,
                        started: snapshotStarted
                    )
                    throw ClientError.connectionClosed
                }
                if Date() >= deadline {
                    trace?.fail(.timeout)
                    metrics?.record(
                        operation: .attach,
                        phase: .attachSnapshot,
                        outcome: .timeout,
                        started: snapshotStarted
                    )
                    throw ClientError.requestTimeout("attach_snapshot")
                }
                do {
                    try await Task.sleep(nanoseconds: 10_000_000)
                } catch {
                    trace?.fail(.cancelled)
                    metrics?.record(
                        operation: .attach,
                        phase: .attachSnapshot,
                        outcome: .cancelled,
                        started: snapshotStarted
                    )
                    throw error
                }
            }
        }
    }

    public func detach(
        activeSessionId: String? = nil,
        timeout: TimeInterval = DaemonClient.requestTimeout
    ) async throws {
        // Never join the serial write queue: a hung peer can leave an earlier
        // write blocked on a full socket buffer, and detach is the caller's
        // way out of that state — the caller's own disconnect() then unblocks
        // the stuck write. The submission mirrors dispatchFollowUpPrompt, so
        // only the bounded response wait below caps this call.
        let request = try register(.detach(activeSessionId: activeSessionId))
        writeQueue.async { [self] in
            // Hold a reference to this exact socket while using it. If it
            // closed since handoff, do not write to a recycled descriptor.
            let fd = queue.sync { closed ? -1 : dup(socketFD) }
            guard fd >= 0 else {
                failWrite(request)
                return
            }
            defer { close(fd) }
            if !writeAll(fd: fd, data: request.frame) { failWrite(request) }
        }
        // The wait must outlive the caller's cancellation: a cancelled caller
        // throws out of a structured wait at once, and its corrective
        // disconnect() would overtake the queued frame above. The wait stays
        // bounded by `timeout`.
        let response = try await Task { try await waitForResponse(request, timeout: timeout) }.value
        guard response.success else {
            throw ClientError.daemonRefusal(response.command, response.error)
        }
    }

    /// Open a saved (offline) session file through the daemon, returning its
    /// live `activeSessionId`.
    public func openSavedSession(
        sessionPath: String,
        timeout: TimeInterval = DaemonClient.requestTimeout
    ) async throws -> String {
        let data = try await request(.create(sessionPath: sessionPath, config: nil), timeout: timeout)
        guard let activeId = (data["activeSessionId"] ?? data["id"])?.stringValue, !activeId.isEmpty else {
            throw ClientError.unexpectedResponse("create(sessionPath) returned no activeSessionId")
        }
        return activeId
    }

    public func prompt(
        activeSessionId: String,
        message: String,
        behavior: StreamingBehavior? = .followUp,
        queueIfBusy: Bool? = true,
        timeout: TimeInterval = DaemonClient.requestTimeout
    ) async throws -> JSONValue {
        try await request(
            .prompt(
                activeSessionId: activeSessionId,
                message: message,
                behavior: behavior,
                queueIfBusy: queueIfBusy
            ),
            timeout: timeout
        )
    }

    public func followUp(
        activeSessionId: String,
        message: String,
        timeout: TimeInterval = DaemonClient.requestTimeout
    ) async throws -> JSONValue {
        try await request(.followUp(activeSessionId: activeSessionId, message: message), timeout: timeout)
    }

    public func steer(
        activeSessionId: String,
        message: String,
        timeout: TimeInterval = DaemonClient.requestTimeout
    ) async throws -> JSONValue {
        try await request(.steer(activeSessionId: activeSessionId, message: message), timeout: timeout)
    }

    public func kill(
        activeSessionId: String,
        timeout: TimeInterval = DaemonClient.requestTimeout
    ) async throws {
        _ = try await request(.kill(activeSessionId: activeSessionId), timeout: timeout)
    }

    /// The models this session can switch to (`get_available_models`), issue #38.
    public func getAvailableModels(
        activeSessionId: String,
        timeout: TimeInterval = DaemonClient.requestTimeout
    ) async throws -> [JSONValue] {
        let data = try await request(.getAvailableModels(activeSessionId: activeSessionId), timeout: timeout)
        return data["models"]?.arrayValue ?? []
    }

    /// Switch the session's model (`set_model`); the response `data` is the
    /// new model object. The daemon sends no session event afterwards, so the
    /// caller refreshes the roster itself (issue #38).
    public func setModel(
        activeSessionId: String,
        provider: String,
        modelId: String,
        timeout: TimeInterval = DaemonClient.requestTimeout
    ) async throws -> JSONValue {
        try await request(
            .setModel(activeSessionId: activeSessionId, provider: provider, modelId: modelId),
            timeout: timeout
        )
    }

    /// Switch the session's thinking level (`set_thinking_level`; issue #38).
    public func setThinkingLevel(
        activeSessionId: String,
        level: String,
        timeout: TimeInterval = DaemonClient.requestTimeout
    ) async throws -> JSONValue {
        try await request(
            .setThinkingLevel(activeSessionId: activeSessionId, level: level),
            timeout: timeout
        )
    }

    /// The session's registered cron jobs (`cron_list`, heartbeats; issue #38).
    public func cronList(
        activeSessionId: String,
        includeInactive: Bool? = false,
        timeout: TimeInterval = DaemonClient.requestTimeout
    ) async throws -> [JSONValue] {
        let data = try await request(
            .cronList(activeSessionId: activeSessionId, includeInactive: includeInactive),
            timeout: timeout
        )
        return data["jobs"]?.arrayValue ?? []
    }

    /// The session's running subagents (`get_rlm_children`; issue #38).
    public func getRlmChildren(
        activeSessionId: String,
        timeout: TimeInterval = DaemonClient.requestTimeout
    ) async throws -> [JSONValue] {
        let data = try await request(.getRlmChildren(activeSessionId: activeSessionId), timeout: timeout)
        return data["children"]?.arrayValue ?? []
    }

    /// The session's cumulative stats (`get_session_stats`; issue #42). The
    /// response `data` carries message counts, cumulative token/cost totals
    /// and the `contextUsage` object the status line's context item reads.
    public func getSessionStats(
        activeSessionId: String,
        timeout: TimeInterval = DaemonClient.requestTimeout
    ) async throws -> JSONValue {
        try await request(.getSessionStats(activeSessionId: activeSessionId), timeout: timeout)
    }

    /// The session's slash commands (`get_commands`; issue #94): prompt
    /// templates and skills. The response `data` carries a `commands` array;
    /// the caller decodes the entries it needs (`SkillCommand.skills`).
    public func getCommands(
        activeSessionId: String,
        timeout: TimeInterval = DaemonClient.requestTimeout
    ) async throws -> JSONValue {
        try await request(.getCommands(activeSessionId: activeSessionId), timeout: timeout)
    }

    public func deleteSavedSession(
        sessionPath: String,
        timeout: TimeInterval = DaemonClient.requestTimeout
    ) async throws {
        _ = try await request(.deleteSavedSession(sessionPath: sessionPath), timeout: timeout)
    }

    // MARK: - Low-level request/response

    /// Send one command and wait for its response; a `success: false`
    /// response surfaces as `ClientError.daemonRefusal`.
    public func request(
        _ command: DaemonCommand,
        timeout: TimeInterval = DaemonClient.requestTimeout
    ) async throws -> JSONValue {
        let response = try await rawRequest(command, timeout: timeout)
        guard response.success else {
            throw ClientError.daemonRefusal(response.command, response.error)
        }
        return response.data ?? .null
    }

    /// Send one command and wait for its response frame, whatever it says.
    ///
    /// The pending slot is registered before the frame is written (like the
    /// official clients), so a response that races the write cannot be lost.
    public func rawRequest(
        _ command: DaemonCommand,
        timeout: TimeInterval = DaemonClient.requestTimeout
    ) async throws -> DaemonResponse {
        try await rawRequest(command, timeout: timeout, trace: nil, onResponse: nil)
    }

    private func rawRequest(
        _ command: DaemonCommand,
        timeout: TimeInterval,
        trace: AttachTrace?,
        onResponse: PendingSlot.ResponseObserver?
    ) async throws -> DaemonResponse {
        let request = try register(command, trace: trace, onResponse: onResponse)
        if !writeQueue.sync(execute: {
            trace?.begin(.attachResponse)
            // Keep the descriptor valid until the write finishes, even if the original is closed.
            let fd = queue.sync { closed ? -1 : dup(socketFD) }
            guard fd >= 0 else { return false }
            defer { close(fd) }
            return writeAll(fd: fd, data: request.frame)
        }) {
            failWrite(request)
            metrics?.record(operation: request.operation, phase: .rpc, outcome: .writeFailed, started: request.started)
            throw ClientError.connectionClosed
        }
        return try await waitForResponse(request, timeout: timeout)
    }

    /// A validated caller starts this synchronously on MainActor. Registration,
    /// encoding and submission are one handoff; the socket write itself stays
    /// off MainActor. The returned receipt can only await, not start, a prompt.
    @MainActor
    func dispatchFollowUpPrompt(activeSessionId: String, message: String) throws -> RequestReceipt {
        try Task.checkCancellation()
        let request = try register(.prompt(
            activeSessionId: activeSessionId, message: message, behavior: .followUp, queueIfBusy: true
        ))
        writeQueue.async { [self] in
            // Hold a reference to this exact socket while using it. If it
            // closed since handoff, do not write to a recycled descriptor.
            let fd = queue.sync { closed ? -1 : dup(socketFD) }
            guard fd >= 0 else {
                failWrite(request)
                return
            }
            defer { close(fd) }
            if !writeAll(fd: fd, data: request.frame) { failWrite(request) }
        }
        return request
    }

    /// A prompt with no registered response slot until the writer takes it.
    /// Only the main actor may consume or discard the bytes.
    final class PreparedPrompt: Sendable {
        fileprivate let ownerID: String
        fileprivate let id: String
        fileprivate let fd: Int32
        fileprivate let slot = PendingSlot(trace: nil, onResponse: nil)
        @MainActor fileprivate var bytes: Data?

        fileprivate init(ownerID: String, id: String, fd: Int32, bytes: Data) {
            self.ownerID = ownerID
            self.id = id
            self.fd = fd
            self.bytes = bytes
        }
    }

    func prepare(activeSessionId: String, message: String, behavior: StreamingBehavior) async throws -> PreparedPrompt {
        try Task.checkCancellation()
        let prompt = try await Task.detached(priority: .userInitiated) { [self] in
            let (envelope, fd) = try queue.sync {
                guard readerStarted, !closed, socketFD >= 0 else { throw ClientError.connectionClosed }
                nextRequestId += 1
                return (CommandEnvelope(
                    id: "daemon_\(nextRequestId)", clientId: clientId,
                    protocolVersion: negotiatedProtocolVersion,
                    command: .prompt(activeSessionId: activeSessionId, message: message,
                                     behavior: behavior, queueIfBusy: true)
                ), socketFD)
            }
            var bytes = try encodePrepared(envelope.json)
            bytes.append(0x0A)
            return PreparedPrompt(ownerID: clientId, id: envelope.id, fd: fd, bytes: bytes)
        }.value
        try Task.checkCancellation()
        return prompt
    }

    /// No connection state or socket is touched by the caller. The writer
    /// registers the response slot and pins the original socket before writing.
    @MainActor
    func submit(_ prompt: PreparedPrompt) -> RequestReceipt? {
        guard prompt.ownerID == clientId, let bytes = prompt.bytes else { return nil }
        prompt.bytes = nil
        let request = RequestReceipt(id: prompt.id, command: "prompt", operation: .prompt,
                                     started: preparedNow(), frame: bytes, fd: prompt.fd, slot: prompt.slot,
                                     isPrepared: true)
        writeQueue.async { [self] in
            let fd = queue.sync { () -> Int32 in
                guard !closed, socketFD == request.fd else { return -1 }
                let fd = duplicatePreparedSocket(socketFD)
                if fd >= 0, request.slot.take() == nil { pending[request.id] = request.slot }
                return fd
            }
            guard fd >= 0 else {
                failWrite(request)
                return
            }
            defer { close(fd) }
            if !writeAll(fd: fd, data: request.frame) { failWrite(request) }
        }
        return request
    }

    @MainActor
    func discard(_ prompt: PreparedPrompt) {
        guard prompt.ownerID == clientId else { return }
        prompt.bytes = nil
    }

    struct RequestReceipt: Sendable {
        fileprivate let id: String
        fileprivate let command: String
        fileprivate let operation: DaemonRPCMetrics.Operation
        fileprivate let started: ContinuousClock.Instant
        fileprivate let frame: Data
        fileprivate let fd: Int32
        fileprivate let slot: PendingSlot
        fileprivate let isPrepared: Bool
    }

    private func register(
        _ command: DaemonCommand,
        trace: AttachTrace? = nil,
        onResponse: PendingSlot.ResponseObserver? = nil
    ) throws -> RequestReceipt {
        let operation = DaemonRPCMetrics.Operation(command: command)
        let started = ContinuousClock.now
        return try queue.sync {
            guard !closed, socketFD >= 0 else {
                metrics?.record(operation: operation, phase: .rpc, outcome: .connectionClosed, started: started)
                trace?.begin(.attachResponse, at: started)
                trace?.fail(.connectionClosed)
                throw ClientError.connectionClosed
            }
            nextRequestId += 1
            let envelope = CommandEnvelope(
                id: "daemon_\(nextRequestId)", clientId: clientId,
                protocolVersion: negotiatedProtocolVersion, command: command
            )
            var frame: Data
            do {
                frame = try JSONEncoder().encode(envelope.json)
            } catch {
                metrics?.record(operation: operation, phase: .rpc, outcome: .protocolError, started: started)
                trace?.begin(.attachResponse, at: started)
                trace?.fail(.protocolError)
                throw ClientError.connectionClosed
            }
            frame.append(0x0A)
            let slot = PendingSlot(trace: trace, onResponse: onResponse)
            pending[envelope.id] = slot
            return RequestReceipt(id: envelope.id, command: command.type, operation: operation,
                                  started: started, frame: frame, fd: socketFD, slot: slot, isPrepared: false)
        }
    }

    private func failWrite(_ request: RequestReceipt) {
        queue.sync {
            if pending[request.id] === request.slot { pending.removeValue(forKey: request.id) }
            request.slot.fail(WriteFailed(), outcome: .writeFailed)
        }
    }

    func waitForResponse(_ request: RequestReceipt, timeout: TimeInterval) async throws -> DaemonResponse {
        let operation = request.operation
        let started = request.started
        let id = request.id
        let slot = request.slot
        let deadline = Date().addingTimeInterval(timeout)
        let preparedDeadline = request.isPrepared ? started + .seconds(timeout) : nil
        func now() -> ContinuousClock.Instant { request.isPrepared ? preparedNow() : .now }
        while true {
            if let result = slot.take() {
                switch result {
                case let .success(response):
                    metrics?.record(
                        operation: operation,
                        phase: .rpc,
                        outcome: response.success ? .ok : .daemonRefusal,
                        started: started, ended: now()
                    )
                    return response
                case let .failure(error):
                    metrics?.record(
                        operation: operation,
                        phase: .rpc,
                        outcome: error is WriteFailed ? .writeFailed : .connectionClosed,
                        started: started, ended: now()
                    )
                    throw error is WriteFailed ? ClientError.connectionClosed : error
                }
            }
            if preparedDeadline.map({ now() >= $0 }) ?? (Date() >= deadline) {
                let dropped: Bool = queue.sync {
                    if request.isPrepared {
                        // The writer may still be queued. Settle the local
                        // slot even if it has not entered `pending` yet.
                        guard slot.fail(ClientError.requestTimeout(request.command), outcome: .timeout) else {
                            return false
                        }
                        if pending[id] === slot { pending.removeValue(forKey: id) }
                        return true
                    }
                    if pending[id] === slot {
                        pending.removeValue(forKey: id)
                        slot.trace?.fail(.timeout)
                        return true
                    }
                    return false
                }
                if dropped {
                    metrics?.record(
                        operation: operation,
                        phase: .rpc,
                        outcome: .timeout,
                        started: started, ended: now()
                    )
                    throw ClientError.requestTimeout(request.command)
                }
                // The slot was resolved concurrently; loop once more.
                continue
            }
            do {
                try await Task.sleep(nanoseconds: 10_000_000)
            } catch {
                slot.trace?.fail(.cancelled)
                metrics?.record(
                    operation: operation,
                    phase: .rpc,
                    outcome: .cancelled,
                    started: started, ended: now()
                )
                throw error
            }
        }
    }

    /// Close the socket. The daemon keeps running; attached sessions keep
    /// running (closing a client detaches it, it does not stop the worker).
    ///
    /// Accepted tradeoff (issue #63): shut down the shared socket to unblock
    /// reads and writes, then close the original fd without waiting for them to drain.
    /// The reader and each writer keep and close their own duplicate fd.
    public func disconnect() {
        queue.sync {
            if closed { return }
            closed = true
            let fd = socketFD
            socketFD = -1
            if fd >= 0 {
                shutdown(fd, Int32(SHUT_RDWR))
                close(fd)
            }
            let waiting = pending
            pending = [:]
            eventSink = nil
            disconnectSink = nil
            eventTaps = [:]
            for slot in waiting.values {
                slot.fail(ClientError.connectionClosed, outcome: .connectionClosed)
            }
        }
    }

    // MARK: - Reader

    private func readLoop(fd: Int32) {
        while true {
            let line: String
            do {
                line = try readLine(fd: fd, timeout: 5)
            } catch ReadError.timeout {
                if isClosed {
                    failPendingOnClose()
                    return
                }
                continue
            } catch {
                failPendingOnClose()
                return
            }
            let receivedAt = ContinuousClock.now
            guard let decoded = DaemonLine.decode(line: line) else { continue }
            switch decoded {
            case .hello:
                // A repeated hello is ignored; the first one was consumed at
                // connect time.
                break
            case let .response(response):
                let slot: PendingSlot? = queue.sync {
                    pending.removeValue(forKey: response.id ?? "")
                }
                slot?.receive(response, at: receivedAt)
            case .event(var frame):
                frame.receivedAt = receivedAt
                let handlers: [(DaemonEventFrame) -> Void] = queue.sync {
                    if closed { return [] }
                    var list: [(DaemonEventFrame) -> Void] = Array(eventTaps.values)
                    if let sink = eventSink { list.append(sink) }
                    return list
                }
                // Handlers run on this reader thread, so a client request
                // issued from inside one blocks frame dispatch until its
                // response arrives — and if the socket write stalls, until
                // the stall clears. Accepted tradeoff (issue #63): no caller
                // issues requests from inside an event handler.
                for handler in handlers {
                    handler(frame)
                }
            }
        }
    }

    private var isClosed: Bool {
        queue.sync { closed }
    }

    private func failPendingOnClose() {
        let (waiting, onDisconnect): ([String: PendingSlot], (() -> Void)?) = queue.sync {
            let unexpected = !closed
            closed = true
            let fd = socketFD
            socketFD = -1
            if fd >= 0 {
                shutdown(fd, Int32(SHUT_RDWR))
                close(fd)
            }
            let waiting = pending
            pending = [:]
            eventSink = nil
            eventTaps = [:]
            let sink = unexpected ? disconnectSink : nil
            disconnectSink = nil
            return (waiting, sink)
        }
        for slot in waiting.values {
            slot.fail(ClientError.connectionClosed, outcome: .connectionClosed)
        }
        onDisconnect?()
    }

    /// Write all bytes of `data`, retrying short writes and `EINTR`.
    private func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return true }
            var offset = 0
            while offset < rawBuffer.count {
                let written = socketWrite(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    /// Read one newline-terminated line with a deadline, preserving leftover
    /// bytes in `readBuffer` across calls so coalesced frames are never lost.
    private func readLine(fd: Int32, timeout: TimeInterval) throws -> String {
        var chunk = [UInt8](repeating: 0, count: 16_384)
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let index = readBuffer.firstIndex(of: 0x0A) {
                var lineEnd = index
                if lineEnd > 0 && readBuffer[lineEnd - 1] == 0x0D {
                    lineEnd -= 1
                }
                let line = String(decoding: readBuffer[..<lineEnd], as: UTF8.self)
                readBuffer.removeSubrange(...index)
                return line
            }
            guard !isClosed else {
                throw ReadError.closed
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                throw ReadError.timeout
            }
            // Slice poll to at most 0.5s so disconnect() wakes promptly.
            let sliceMs = Int32(max(1, min(remaining, 0.5) * 1000))
            var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pollFD, 1, sliceMs)
            if ready < 0 {
                if errno == EINTR { continue }
                throw ReadError.closed
            }
            if ready == 0 {
                continue
            }
            if pollFD.revents & Int16(POLLNVAL) != 0 {
                throw ReadError.closed
            }
            if pollFD.revents & Int16(POLLHUP | POLLERR) != 0 && pollFD.revents & Int16(POLLIN) == 0 {
                throw ReadError.closed
            }
            let chunkCount = chunk.count
            let count = chunk.withUnsafeMutableBytes { pointer in
                socketRead(fd, pointer.baseAddress!, chunkCount)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw ReadError.closed
            }
            guard count > 0 else {
                throw ReadError.closed
            }
            readBuffer.append(contentsOf: chunk[..<count])
        }
    }
}

/// One in-flight request: the reader thread stores the outcome, the waiting
/// task polls for it.
final class PendingSlot: @unchecked Sendable {
    typealias ResponseObserver = (DaemonResponse, ContinuousClock.Instant) -> Void

    let trace: AttachTrace?
    private let lock = NSLock()
    private var outcome: Result<DaemonResponse, Error>?
    private let onResponse: ResponseObserver?

    init(trace: AttachTrace?, onResponse: ResponseObserver?) {
        self.trace = trace
        self.onResponse = onResponse
    }

    func receive(_ response: DaemonResponse, at receivedAt: ContinuousClock.Instant) {
        lock.withLock {
            guard outcome == nil else { return }
            onResponse?(response, receivedAt)
            outcome = .success(response)
        }
    }

    @discardableResult
    func fail(_ error: Error, outcome failure: DaemonRPCMetrics.Outcome) -> Bool {
        lock.withLock {
            guard outcome == nil else { return false }
            trace?.fail(failure)
            outcome = .failure(error)
            return true
        }
    }

    func take() -> Result<DaemonResponse, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return outcome
    }
}
