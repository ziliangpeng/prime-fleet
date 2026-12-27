/// In-process fake Unix-socket daemon and demo workspace for `--fixtures` /
/// `PRIME_FLEET_DEMO=1` and end-to-end integration tests (requirements/invariants.md).
/// Uses strictly fake data — never touches real bots or real session files.
import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// One fake session served by `DemoDaemonServer` (requirements/invariants.md: strictly fake data).
/// Mirrors the fields of a daemon `list` row the app reads: root sessions and
/// subagents, live/saved/draft lifecycles, named and unnamed sessions (#24).
public struct DemoSession: Sendable {
    public var activeSessionId: String
    public var sessionId: String
    public var sessionName: String?
    public var activity: String
    /// "live" or "draft" ("archived" rows are excluded by the app anyway).
    public var lifecycle: String
    /// 0 for root sessions, 1+ for subagents.
    public var rlmDepth: Int
    /// True while a fake worker is live (the daemon's `workerState`).
    public var online: Bool
    public var lastActivityAt: Date
    public var sessionFile: String
    public var firstMessage: String?
    public var messages: [JSONValue]
    /// Runtime status fields echoed into the fake `list` row (issue #32):
    /// model, thinking level, activity detail flags, subagents, cron, queued
    /// messages and usage, so the status line is visible in demo mode.
    public var status: SessionStatus?
    /// Fake heartbeats served by `cron_list` (issue #38).
    public var heartbeats: [HeartbeatJob]
    /// Fake subagents served by `get_rlm_children` (issue #38).
    public var children: [SubagentChild]
    /// The parent session's file path (`parentSessionPath`); set on fake
    /// subagent rows so the roster links them into a tree (issue #50).
    public var parentSessionPath: String?
    /// The child id within its parent (`rlmChildId`; issue #50).
    public var rlmChildId: String?
    /// When the session was created (`created`; the tree's spawn order, #50).
    public var createdAt: Date?
    /// The task outcome the daemon reports (`taskState`: "error",
    /// "completed", "cancelled"; issue #50).
    public var taskState: String?
    /// Thinking levels echoed into the attach snapshot's `state`
    /// (issue #38); nil means the snapshot omits the field.
    public var availableThinkingLevels: [String]?
    /// Fake context usage served by `get_session_stats` (issue #42); nil
    /// means the response omits `contextUsage` (older-daemon shape, so the
    /// context item hides).
    public var stats: ContextStats?

    public init(
        activeSessionId: String,
        sessionId: String? = nil,
        sessionName: String? = nil,
        activity: String = "idle",
        lifecycle: String = "live",
        rlmDepth: Int = 0,
        online: Bool = true,
        lastActivityAt: Date = Date(),
        sessionFile: String? = nil,
        firstMessage: String? = nil,
        messages: [JSONValue] = [],
        status: SessionStatus? = nil,
        heartbeats: [HeartbeatJob] = [],
        children: [SubagentChild] = [],
        parentSessionPath: String? = nil,
        rlmChildId: String? = nil,
        createdAt: Date? = nil,
        taskState: String? = nil,
        availableThinkingLevels: [String]? = nil,
        stats: ContextStats? = nil
    ) {
        self.activeSessionId = activeSessionId
        self.sessionId = sessionId ?? activeSessionId
        self.sessionName = sessionName
        self.activity = activity
        self.lifecycle = lifecycle
        self.rlmDepth = rlmDepth
        self.online = online
        self.lastActivityAt = lastActivityAt
        self.sessionFile = sessionFile ?? "/tmp/pf-demo-sessions/\(self.sessionId).jsonl"
        self.firstMessage = firstMessage ?? DemoSession.firstUserMessage(in: messages)
        self.messages = messages
        self.status = status
        self.heartbeats = heartbeats
        self.children = children
        self.parentSessionPath = parentSessionPath
        self.rlmChildId = rlmChildId
        self.createdAt = createdAt
        self.taskState = taskState
        self.availableThinkingLevels = availableThinkingLevels
        self.stats = stats
    }

    /// The session's first user message, as the daemon reports it in `firstMessage`.
    public static func firstUserMessage(in messages: [JSONValue]) -> String? {
        for message in messages where message["role"]?.stringValue == "user" {
            if let text = message["content"]?.stringValue {
                return text
            }
        }
        return nil
    }
}

/// Multi-client fake daemon speaking `prime-agent.daemon` v7 JSONL on a local
/// Unix domain socket. Supports concurrent `list` polls and persistent `attach`
/// connections, chunked snapshots, live `session_event` broadcasts, and
/// programmatic mutation for tests.
public final class DemoDaemonServer: @unchecked Sendable {
    public struct RecordedSend: Equatable, Sendable {
        public let command: String
        public let activeSessionId: String
        public let message: String
        public let streamingBehavior: String?
        public let queueIfBusy: Bool?
    }

    public let socketPath: String

    private let listenFD: Int32
    private let enablePeriodicDemoEvents: Bool
    private let lock = NSLock()
    private var stopped = false
    /// Signals that the accept thread has exited, so it can no longer call
    /// `accept()`; `stop()` closes the listening socket only after this (#37).
    private let acceptExited = DispatchSemaphore(value: 0)
    private var sessions: [String: DemoSession] = [:]
    private var savedSessions: [String: DemoSession] = [:]
    private var sequenceBySession: [String: UInt64] = [:]
    // Serialize writes and connection changes so an old run never writes to
    // a new client that happens to have the same fd number.
    private let sideQuestionQueue = DispatchQueue(label: "pf-demo-daemon-writer")
    private var connections: [UUID: Int32] = [:]
    private var attachments: [String: Set<UUID>] = [:]
    private struct DemoSideRun {
        let activeSessionId: String
        let connection: UUID
        let question: String
        var lastSentAnswer = ""
        var terminal = false
    }
    private var runs: [String: DemoSideRun] = [:]
    private var sideQuestionWrites: [String: [(status: String, answer: String)]] = [:]
    // Test latch (#523): runs whose frames are parked at start time instead
    // of armed as timers, plus the parked frames. Only mutated on
    // sideQuestionQueue, like every other run state above.
    private var heldFrameRuns: Set<String> = []
    private var heldFrames: [(runId: String, token: UUID, answer: String, status: String)] = []
    private var attachCursors: [ResumeCursor?] = []
    private var sends: [RecordedSend] = []
    private var creates: [String] = []
    private var newSessionCreates: [JSONValue] = []
    private var createdSessionCount = 0
    private var sendFailureMessage: String?
    private var createFailureMessage: String?
    // Issue #38: raw command objects of the status-line commands, by type.
    private var statusCommands: [String: [JSONValue]] = [:]
    private var setModelFailureMessage: String?
    private var setThinkingFailureMessage: String?
    private var statusQueryFailureMessage: String?
    /// Issue #99: `activeSessionId`s the fake daemon was asked to `kill`.
    private var killedSessions: [String] = []

    public init(
        sessions: [DemoSession] = DemoFixtures.defaultSessions(),
        enablePeriodicDemoEvents: Bool = false
    ) throws {
        // Full UUID: an 8-char prefix left a real (if tiny) collision chance
        // between the parallel test servers, and the full id still fits the
        // sockaddr_un sun_path limit with room to spare (#37).
        self.socketPath = "/tmp/pf-demo-\(UUID().uuidString).sock"
        self.enablePeriodicDemoEvents = enablePeriodicDemoEvents
        unlink(socketPath)

        for session in sessions {
            self.sessions[session.activeSessionId] = session
            self.sequenceBySession[session.activeSessionId] = UInt64(max(1, session.messages.count))
            // Offline rows behave like saved sessions: waking them (`create`
            // with their sessionFile) restores their history.
            if !session.online {
                self.savedSessions[session.sessionId] = session
            }
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw Self.socketSetupError(code: 1, step: "socket")
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            throw NSError(domain: "DemoDaemonServer", code: 2)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
        }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            let error = Self.socketSetupError(code: 3, step: bound != 0 ? "bind" : "listen")
            close(fd)
            throw error
        }
        self.listenFD = fd

        let acceptThread = Thread { [weak self] in
            defer { self?.acceptExited.signal() }
            self?.acceptLoop()
        }
        acceptThread.name = "pf-demo-daemon-accept"
        acceptThread.start()
    }

    deinit {
        stop()
    }

    /// A socket setup failure carrying the failing syscall and its errno, so
    /// a failed socket/bind/listen is diagnosable instead of an opaque code.
    private static func socketSetupError(code: Int, step: String) -> NSError {
        let errnoValue = Int32(errno)
        return NSError(
            domain: "DemoDaemonServer",
            code: code,
            userInfo: [
                "step": step,
                "errno": Int(errnoValue),
                "strerror": String(cString: strerror(errnoValue)),
            ]
        )
    }

    /// Tear the server down. The accept loop exits before its listening fd
    /// is closed, and each serving thread closes its own client fd (#37).
    public func stop() {
        let firstStop: Bool = lock.withLock {
            if stopped { return false }
            stopped = true
            return true
        }
        guard firstStop else { return }

        disconnectAllClients()
        // Wake the accept thread and wait until it can no longer call
        // accept() on this fd; only then is closing the listening socket safe.
        // A blocked accept() is not woken by shutdown() on macOS, so a
        // throw-away connection does the waking. (On timeout the fd is left
        // open rather than risk closing a number another socket already
        // reused; the process exits soon anyway.)
        wakeAcceptLoop()
        if acceptExited.wait(timeout: .now() + 2) == .success {
            close(listenFD)
        }
        unlink(socketPath)
    }

    // MARK: - Test & demo mutators

    public func setSessions(_ newSessions: [DemoSession]) {
        lock.withLock {
            sessions.removeAll()
            for session in newSessions {
                sessions[session.activeSessionId] = session
                if sequenceBySession[session.activeSessionId] == nil {
                    sequenceBySession[session.activeSessionId] = UInt64(max(1, session.messages.count))
                }
            }
        }
    }

    public func upsertSession(_ session: DemoSession) {
        lock.withLock {
            sessions[session.activeSessionId] = session
            if sequenceBySession[session.activeSessionId] == nil {
                sequenceBySession[session.activeSessionId] = UInt64(max(1, session.messages.count))
            }
        }
    }

    public func removeSession(activeSessionId: String) {
        sideQuestionQueue.sync {
            _ = lock.withLock { sessions.removeValue(forKey: activeSessionId) }
            attachments.removeValue(forKey: activeSessionId)
        }
    }

    /// Broadcast a `session_event` to every client currently attached to `activeSessionId`.
    public func pushEvent(activeSessionId: String, event: JSONValue) {
        sideQuestionQueue.sync { broadcastEvent(activeSessionId: activeSessionId, event: event) }
    }

    private func broadcastEvent(activeSessionId: String, event: JSONValue) {
        let seq: UInt64 = lock.withLock {
            let nextSeq = (sequenceBySession[activeSessionId] ?? 0) + 1
            sequenceBySession[activeSessionId] = nextSeq
            if var s = sessions[activeSessionId] {
                s.lastActivityAt = Date()
                if event["type"]?.stringValue == "agent_end" {
                    s.activity = "idle"
                } else if event["type"]?.stringValue == "agent_start" {
                    s.activity = "working"
                }
                sessions[activeSessionId] = s
            }
            return nextSeq
        }
        let frame: JSONValue = .object([
            "type": .string("session_event"),
            "activeSessionId": .string(activeSessionId),
            "event": event,
            "meta": .object([
                "sequence": .int(Int64(seq)),
                "cursor": .object([
                    "generation": .string("demo-g1"),
                    "sequence": .int(Int64(seq)),
                ]),
            ]),
        ])
        guard let line = encodeLine(frame) else { return }
        for token in attachments[activeSessionId] ?? [] {
            guard let fd = connections[token] else { continue }
            writeAll(fd: fd, text: line)
        }
    }

    /// Simulate a daemon drop. Invalidate each token before shutdown wakes
    /// its reader. Only the serve thread closes its fd, after the last read.
    public func disconnectAllClients() {
        sideQuestionQueue.sync {
            let fds = Array(connections.values)
            connections.removeAll()
            attachments.removeAll()
            runs.removeAll()
            for fd in fds {
                shutdown(fd, Int32(SHUT_RDWR))
            }
        }
    }

    public func recordedSideQuestionWrites() -> [String: [(status: String, answer: String)]] {
        sideQuestionQueue.sync { sideQuestionWrites }
    }

    func connectedClientFDs() -> Set<Int32> {
        sideQuestionQueue.sync { Set(connections.values) }
    }

    /// Test latch (#523): park `runId`'s side-question frames at start time
    /// instead of arming the fixed 0.4/0.8/1.6 s write timers. Arm before the
    /// run starts; a held run then has no timers, and the test fires or
    /// releases frames on demand. Hosted scheduling starvation could
    /// otherwise let a scheduled frame win the race against a test's request.
    func holdSideQuestionFrames(runId: String) {
        sideQuestionQueue.sync { _ = heldFrameRuns.insert(runId) }
    }

    /// Fire the earliest held frame of `runId` now, synchronously on the
    /// write queue. Returns the frame the test asked to fire, or nil when
    /// none is held. The return value does not prove a write happened: the
    /// run, terminal and connection guards may still suppress it.
    @discardableResult
    func fireHeldSideQuestionFrame(runId: String) -> (status: String, answer: String)? {
        sideQuestionQueue.sync {
            guard let index = heldFrames.firstIndex(where: { $0.runId == runId }) else { return nil }
            let frame = heldFrames.remove(at: index)
            writeSideQuestionEvent(runId: frame.runId, token: frame.token, answer: frame.answer, status: frame.status)
            return (frame.status, frame.answer)
        }
    }

    /// Fire every held frame of `runId` now. The normal run, terminal and
    /// connection guards decide which writes actually happen, so a test can
    /// prove that no held frame survives an abort or a disconnect.
    func releaseHeldSideQuestionFrames(runId: String) {
        sideQuestionQueue.sync {
            let frames = heldFrames.filter { $0.runId == runId }
            heldFrames.removeAll { $0.runId == runId }
            for frame in frames {
                writeSideQuestionEvent(runId: frame.runId, token: frame.token, answer: frame.answer, status: frame.status)
            }
        }
    }

    public func recordedAttachCursors() -> [ResumeCursor?] {
        lock.withLock { attachCursors }
    }

    public func recordedSends() -> [RecordedSend] {
        lock.withLock { sends }
    }

    public func recordedCreates() -> [String] {
        lock.withLock { creates }
    }

    /// The `config` objects of `create` commands without `sessionPath`
    /// (new sessions, issue #27), in order.
    public func recordedNewSessionConfigs() -> [JSONValue] {
        lock.withLock { newSessionCreates }
    }

    public func registerSavedSession(_ session: DemoSession) {
        lock.withLock {
            savedSessions[session.sessionId] = session
        }
    }

    public func setSendFailure(_ message: String?) {
        lock.withLock { sendFailureMessage = message }
    }

    public func setCreateFailure(_ message: String?) {
        lock.withLock { createFailureMessage = message }
    }

    /// The raw command objects of the issue #38 status commands, by `type`
    /// (`get_available_models`, `set_model`, `set_thinking_level`,
    /// `cron_list`, `get_rlm_children`), in order.
    public func recordedStatusCommands() -> [String: [JSONValue]] {
        lock.withLock { statusCommands }
    }

    /// Make the next `set_model` respond `success: false` (issue #38 tests).
    public func setSetModelFailure(_ message: String?) {
        lock.withLock { setModelFailureMessage = message }
    }

    /// Make the next `set_thinking_level` respond `success: false`.
    public func setSetThinkingFailure(_ message: String?) {
        lock.withLock { setThinkingFailureMessage = message }
    }

    /// Make the next read-only status query (`get_available_models`,
    /// `cron_list`, `get_rlm_children`) respond `success: false`.
    public func setStatusQueryFailure(_ message: String?) {
        lock.withLock { statusQueryFailureMessage = message }
    }

    /// The `activeSessionId`s of every `kill` the fake daemon received, in
    /// order (issue #99).
    public func recordedKills() -> [String] {
        lock.withLock { killedSessions }
    }

    /// Broadcast a bare `{"type":"heartbeats_changed"}` frame to every
    /// attached client, as the real daemon does when a session's cron jobs
    /// change (issue #38).
    public func pushHeartbeatsChanged() {
        sideQuestionQueue.sync {
            let frame: JSONValue = .object(["type": .string("heartbeats_changed")])
            guard let line = encodeLine(frame) else { return }
            for fd in connections.values {
                writeAll(fd: fd, text: line)
            }
        }
    }

    // MARK: - Socket server

    /// Connect a throw-away client so a blocked `accept()` returns and the
    /// accept loop can observe `stopped` and exit (shutdown() alone does not
    /// wake a blocked accept() on macOS).
    private func wakeAcceptLoop() {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
        }
        _ = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        close(fd)
    }

    private func acceptLoop() {
        while true {
            // Never call accept() once stop() is tearing the socket down: the
            // fd could already be closed and its number reused by another
            // concurrently running test's socket (#37).
            guard !lock.withLock({ stopped }) else { return }
            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 {
                if lock.withLock({ stopped }) { return }
                if errno == EINTR { continue }
                return
            }
            #if canImport(Darwin)
            var noSigPipe: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            #endif
            let token = UUID()
            let shouldServe = sideQuestionQueue.sync {
                guard !lock.withLock({ stopped }) else { return false }
                connections[token] = clientFD
                return true
            }
            if !shouldServe {
                close(clientFD)
                return
            }
            let thread = Thread { [weak self] in
                guard let self else {
                    close(clientFD)
                    return
                }
                self.serveClient(fd: clientFD, token: token)
            }
            thread.name = "pf-demo-daemon-client"
            thread.start()
        }
    }

    private func serveClient(fd: Int32, token: UUID) {
        defer {
            sideQuestionQueue.sync {
                connections.removeValue(forKey: token)
                removeAttachments(for: token)
                runs = runs.filter { $0.value.connection != token }
                close(fd)
            }
        }

        let greeted = sideQuestionQueue.sync {
            guard connections[token] != nil else { return false }
            let hello: JSONValue = .object([
                "type": .string("daemon_hello"),
                "protocol": .object([
                    "name": .string(daemonProtocolName),
                    "version": .int(Int64(daemonProtocolVersion)),
                ]),
                "serverCapabilities": .array([.string("chunked_snapshot"), .string("side_question_transcript")]),
            ])
            guard let helloLine = encodeLine(hello) else { return false }
            return writeAll(fd: fd, text: helloLine)
        }
        guard greeted else { return }

        var buffer = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[..<nl], as: UTF8.self)
                buffer.removeSubrange(...nl)
                sideQuestionQueue.sync {
                    guard connections[token] != nil else { return }
                    handleLine(line, fd: fd, token: token)
                }
            }
            let count = read(fd, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            buffer.append(contentsOf: chunk[..<count])
        }
    }

    private func removeAttachments(for token: UUID) {
        for key in Array(attachments.keys) {
            attachments[key]?.remove(token)
        }
    }

    private func handleLine(_ line: String, fd: Int32, token: UUID) {
        guard let data = line.data(using: .utf8),
            let envelope = try? JSONDecoder().decode(JSONValue.self, from: data),
            let id = envelope["id"]?.stringValue,
            let cmd = envelope["command"],
            let type = cmd["type"]?.stringValue
        else { return }

        switch type {
        case "list":
            // Rows mirror `prime-agent list --all --json`: root sessions and
            // subagents, drafts included, `workerState` only while a worker
            // is live (#24).
            let rows: [JSONValue] = lock.withLock {
                sessions.values.map { session in
                    var row: [String: JSONValue] = [
                        "activeSessionId": .string(session.activeSessionId),
                        "sessionId": .string(session.sessionId),
                        "sessionName": .string(session.sessionName),
                        "lifecycle": .string(session.lifecycle),
                        "activity": .string(session.activity),
                        "attachedClients": .int(Int64(attachments[session.activeSessionId]?.count ?? 0)),
                        "lastActivityAt": .string(isoString(session.lastActivityAt)),
                        "rlmDepth": .int(Int64(session.rlmDepth)),
                        "firstMessage": .string(session.firstMessage),
                        "sessionFile": .string(session.sessionFile),
                    ]
                    if let parentPath = session.parentSessionPath {
                        row["parentSessionPath"] = .string(parentPath)
                    }
                    if let childId = session.rlmChildId {
                        row["rlmChildId"] = .string(childId)
                    }
                    if let createdAt = session.createdAt {
                        row["created"] = .string(isoString(createdAt))
                    }
                    if let taskState = session.taskState {
                        row["taskState"] = .string(taskState)
                    }
                    if session.online {
                        row["workerState"] = .string("ready")
                        row["workerInstanceId"] = .string("fixture-instance-\(session.activeSessionId)")
                        row["runtimeKind"] = .string(session.rlmDepth == 0 ? "top-level" : "subagent")
                    }
                    if let status = session.status {
                        if let modelName = status.modelName {
                            var modelFields: [String: JSONValue] = [
                                "id": .string(status.modelId ?? modelName),
                                "name": .string(modelName),
                            ]
                            if let provider = status.modelProvider {
                                modelFields["provider"] = .string(provider)
                            }
                            if let reasoning = status.modelReasoning {
                                modelFields["reasoning"] = .bool(reasoning)
                            }
                            row["model"] = .object(modelFields)
                        }
                        if let thinkingLevel = status.thinkingLevel {
                            row["thinkingLevel"] = .string(thinkingLevel)
                        }
                        row["isSessionActive"] = .bool(session.activity == "working" || status.queuedCount > 0 || status.isCompacting)
                        row["isStreaming"] = .bool(status.isStreaming)
                        row["isRunningTools"] = .bool(status.isRunningTools)
                        row["isBashRunning"] = .bool(status.isBashRunning)
                        row["isCompacting"] = .bool(status.isCompacting)
                        row["isQuotaParked"] = .bool(status.isQuotaParked)
                        row["hasRunningSubagents"] = .bool(status.hasRunningSubagents)
                        row["hasRegisteredCronJob"] = .bool(status.hasRegisteredCronJob)
                        row["sessionActions"] = .object([
                            "queuedCount": .int(Int64(status.queuedCount)),
                            "steering": .array(
                                (0..<status.steeringCount).map { .string("demo-steer-\($0)") }
                            ),
                            "followUps": .array(
                                (0..<status.followUpCount).map { .string("demo-follow-up-\($0)") }
                            ),
                        ])
                        row["usage"] = .object([
                            "inputTokens": .int(Int64(status.inputTokens)),
                            "outputTokens": .int(Int64(status.outputTokens)),
                            "cost": .double(status.cost),
                        ])
                    }
                    return .object(row)
                }
            }
            let response: JSONValue = .object([
                "type": .string("response"),
                "id": .string(id),
                "command": .string("list"),
                "success": .bool(true),
                "data": .object(["sessions": .array(rows)]),
            ])
            if let encoded = encodeLine(response) {
                writeAll(fd: fd, text: encoded)
            }

        case "attach":
            let activeId = cmd["activeSessionId"]?.stringValue ?? ""
            let resumeCursor = decodeResumeCursor(cmd["resumeCursor"])
            let lookup: (DemoSession, UInt64)? = lock.withLock {
                attachCursors.append(resumeCursor)
                guard let session = sessions[activeId] else { return nil }
                let seq = sequenceBySession[activeId] ?? UInt64(max(1, session.messages.count))
                return (session, seq)
            }
            guard let (session, lastSeq) = lookup else {
                let err: JSONValue = .object([
                    "type": .string("response"),
                    "id": .string(id),
                    "command": .string("attach"),
                    "success": .bool(false),
                    "error": .string("no such session: \(activeId)"),
                ])
                if let encoded = encodeLine(err) { writeAll(fd: fd, text: encoded) }
                return
            }

            let firstAttachment = attachments[activeId, default: []].isEmpty
            attachments[activeId, default: []].insert(token)
            let snapshotId = "\(activeId)-demo-g1-\(lastSeq)"
            let status = session.status ?? SessionStatus()
            let actions = JSONValue.object([
                "queuedCount": .int(Int64(status.queuedCount)),
                "steering": .array((0..<status.steeringCount).map { .string("demo-steer-\($0)") }),
                "followUps": .array((0..<status.followUpCount).map { .string("demo-follow-up-\($0)") }),
            ])
            var stateFields: [String: JSONValue] = [
                "activeSessionId": .string(activeId), "sessionId": .string(session.sessionId),
                "sessionName": .string(session.sessionName), "sessionFile": .string(session.sessionFile),
                "isStreaming": .bool(session.activity == "working" || status.isStreaming),
                "isCompacting": .bool(status.isCompacting), "isBashRunning": .bool(status.isBashRunning),
                "sessionActions": actions,
            ]
            if let provider = status.modelProvider, let modelID = status.modelId {
                stateFields["model"] = .object(["provider": .string(provider), "id": .string(modelID)])
            }
            if let levels = session.availableThinkingLevels {
                stateFields["availableThinkingLevels"] = .array(levels.map { .string($0) })
            }
            var summaryFields = stateFields
            summaryFields["activity"] = .string(session.activity)
            summaryFields["workerInstanceId"] = .string("fixture-instance-\(activeId)")
            if session.online { summaryFields["workerState"] = .string("ready") }
            summaryFields["rlmDepth"] = .int(Int64(session.rlmDepth))
            summaryFields["runtimeKind"] = .string(session.rlmDepth == 0 ? "top-level" : "subagent")
            let cursor: JSONValue = .object(["generation": .string("demo-g1"), "sequence": .int(Int64(lastSeq))])
            summaryFields["isSessionActive"] = .bool(session.activity == "working" || status.queuedCount > 0 || status.isCompacting)
            summaryFields["isRunningTools"] = .bool(status.isRunningTools)
            summaryFields["isQuotaParked"] = .bool(status.isQuotaParked)
            summaryFields["hasRunningSubagents"] = .bool(status.hasRunningSubagents)
            let header: JSONValue = .object([
                "activeSessionId": .string(activeId),
                "state": .object(stateFields), "summary": .object(summaryFields),
                "lastEventCursor": cursor, "lastEventSequence": .int(Int64(lastSeq)),
            ])
            let frames: [JSONValue] = [
                .object([
                    "type": .string("response"),
                    "id": .string(id),
                    "command": .string("attach"),
                    "success": .bool(true),
                    "data": .object([
                        "activeSessionId": .string(activeId),
                        "snapshot": header,
                        "snapshotStream": .object([
                            "id": .string(snapshotId),
                            "messageCount": .int(Int64(session.messages.count)),
                            "targetChunkBytes": .int(524_288),
                        ]),
                        "lastEventSequence": .int(Int64(lastSeq)),
                        "lastEventCursor": cursor,
                    ]),
                ]),
                .object([
                    "type": .string("session_snapshot_begin"),
                    "activeSessionId": .string(activeId),
                    "snapshotId": .string(snapshotId),
                    "snapshot": header,
                    "purpose": .string("attach"),
                    "messageCount": .int(Int64(session.messages.count)),
                ]),
                .object([
                    "type": .string("session_snapshot_chunk"),
                    "activeSessionId": .string(activeId),
                    "snapshotId": .string(snapshotId),
                    "index": .int(0),
                    "messages": .array(session.messages),
                ]),
                .object([
                    "type": .string("session_snapshot_end"),
                    "activeSessionId": .string(activeId),
                    "snapshotId": .string(snapshotId),
                    "chunkCount": .int(1),
                    "lastEventSequence": .int(Int64(lastSeq)),
                    "lastEventCursor": cursor,
                ]),
            ]
            let combined = frames.compactMap(encodeLine).joined()
            if writeAll(fd: fd, text: combined), enablePeriodicDemoEvents, firstAttachment {
                if session.activity == "working" {
                    scheduleDemoLiveStream(activeSessionId: activeId)
                }
                scheduleDemoChildUpdate(activeSessionId: activeId)
            }

        case "detach":
            let activeId = cmd["activeSessionId"]?.stringValue
            if let activeId {
                attachments[activeId]?.remove(token)
            } else {
                removeAttachments(for: token)
            }
            let response: JSONValue = .object([
                "type": .string("response"),
                "id": .string(id),
                "command": .string("detach"),
                "success": .bool(true),
                "data": .object([:]),
            ])
            if let encoded = encodeLine(response) {
                writeAll(fd: fd, text: encoded)
            }

        case "create":
            let sessionPath = cmd["sessionPath"]?.stringValue ?? ""

            // A create without sessionPath starts a NEW session (issue #27):
            // config carries cwd and an optional provider/model; the response
            // hands back the live id to attach to.
            if sessionPath.isEmpty {
                let config = cmd["config"]
                let result: (session: DemoSession?, err: String?) = lock.withLock {
                    newSessionCreates.append(config ?? .null)
                    if let err = createFailureMessage {
                        return (nil, err)
                    }
                    guard let config,
                        let cwd = config["cwd"]?.stringValue,
                        !cwd.isEmpty
                    else {
                        return (nil, "missing config.cwd")
                    }
                    createdSessionCount += 1
                    let durableId = "fake-session-new-\(createdSessionCount)"
                    let activeId = "new-session-\(createdSessionCount)"
                    let session = DemoSession(
                        activeSessionId: activeId,
                        sessionId: durableId,
                        activity: "idle",
                        lifecycle: "draft",
                        online: true,
                        lastActivityAt: Date(),
                        messages: []
                    )
                    sessions[activeId] = session
                    sequenceBySession[activeId] = 1
                    return (session, nil)
                }
                let response: JSONValue
                if let session = result.session {
                    response = .object([
                        "type": .string("response"),
                        "id": .string(id),
                        "command": .string("create"),
                        "success": .bool(true),
                        "data": .object([
                            "activeSessionId": .string(session.activeSessionId),
                            "sessionId": .string(session.sessionId),
                        ]),
                    ])
                } else {
                    response = .object([
                        "type": .string("response"),
                        "id": .string(id),
                        "command": .string("create"),
                        "success": .bool(false),
                        "error": .string(result.err ?? "create failed"),
                    ])
                }
                if let encoded = encodeLine(response) {
                    writeAll(fd: fd, text: encoded)
                }
                return
            }

            // A create with sessionPath wakes a saved (offline) session.
            let createResult: (ok: String?, err: String?) = lock.withLock {
                creates.append(sessionPath)
                if let err = createFailureMessage {
                    return (nil, err)
                }
                let durableId = URL(fileURLWithPath: sessionPath)
                    .deletingPathExtension()
                    .lastPathComponent
                // A live worker already serves this session: reuse it.
                if let existing = sessions.values.first(where: { $0.sessionId == durableId && $0.online }) {
                    return (existing.activeSessionId, nil)
                }
                // Waking a saved (offline) session makes it live: drop the
                // offline row so the list reports one live session.
                for (activeId, session) in sessions where session.sessionId == durableId && !session.online {
                    sessions.removeValue(forKey: activeId)
                    attachments.removeValue(forKey: activeId)
                }
                let wokenId = "woken-\(durableId)"
                var session: DemoSession
                if var saved = savedSessions[durableId] {
                    saved.activeSessionId = wokenId
                    saved.online = true
                    saved.activity = "idle"
                    saved.lastActivityAt = Date()
                    session = saved
                } else {
                    session = DemoSession(
                        activeSessionId: wokenId,
                        sessionId: durableId,
                        sessionName: durableId,
                        activity: "idle",
                        lastActivityAt: Date(),
                        messages: [
                            .object([
                                "role": .string("user"),
                                "content": .string("Initial saved prompt for \(durableId)."),
                                "timestamp": .string(isoString(Date().addingTimeInterval(-3600))),
                            ]),
                            .object([
                                "role": .string("assistant"),
                                "content": .array([
                                    .object([
                                        "type": .string("text"),
                                        "text": .string("Saved session \(durableId) restored."),
                                    ]),
                                ]),
                                "timestamp": .string(isoString(Date().addingTimeInterval(-3540))),
                            ]),
                        ]
                    )
                }
                sessions[wokenId] = session
                sequenceBySession[wokenId] = UInt64(max(1, session.messages.count))
                return (wokenId, nil)
            }
            let response: JSONValue
            if let wokenId = createResult.ok {
                response = .object([
                    "type": .string("response"),
                    "id": .string(id),
                    "command": .string("create"),
                    "success": .bool(true),
                    "data": .object([
                        "activeSessionId": .string(wokenId),
                    ]),
                ])
            } else {
                response = .object([
                    "type": .string("response"),
                    "id": .string(id),
                    "command": .string("create"),
                    "success": .bool(false),
                    "error": .string(createResult.err ?? "create failed"),
                ])
            }
            if let encoded = encodeLine(response) {
                writeAll(fd: fd, text: encoded)
            }

        case "prompt", "follow_up", "steer":
            let activeId = cmd["activeSessionId"]?.stringValue ?? ""
            let messageText = cmd["message"]?.stringValue ?? ""
            let behavior = cmd["streamingBehavior"]?.stringValue
            let queueIfBusy = cmd["queueIfBusy"]?.boolValue
            let nowDate = Date()
            let userMessage: JSONValue = .object([
                "role": .string("user"),
                "content": .string(messageText),
                "timestamp": .string(isoString(nowDate)),
            ])

            let outcome: (sessionName: String?, err: String?) = lock.withLock {
                sends.append(
                    RecordedSend(
                        command: type,
                        activeSessionId: activeId,
                        message: messageText,
                        streamingBehavior: behavior,
                        queueIfBusy: queueIfBusy
                    )
                )
                if let err = sendFailureMessage {
                    return (nil, err)
                }
                guard var session = sessions[activeId] else {
                    return (nil, "no such session: \(activeId)")
                }
                session.messages.append(userMessage)
                session.lastActivityAt = nowDate
                sessions[activeId] = session
                return (session.sessionName, nil)
            }

            if let reason = outcome.err {
                let err: JSONValue = .object([
                    "type": .string("response"),
                    "id": .string(id),
                    "command": .string(type),
                    "success": .bool(false),
                    "error": .string(reason),
                ])
                if let encoded = encodeLine(err) {
                    writeAll(fd: fd, text: encoded)
                }
            } else if let sessionName = outcome.sessionName {
                let response: JSONValue = .object([
                    "type": .string("response"),
                    "id": .string(id),
                    "command": .string(type),
                    "success": .bool(true),
                    "data": .object([:]),
                ])
                if let encoded = encodeLine(response) {
                    writeAll(fd: fd, text: encoded)
                }
                broadcastEvent(
                    activeSessionId: activeId,
                    event: .object([
                        "type": .string("message_start"),
                        "message": userMessage,
                    ])
                )
                broadcastEvent(
                    activeSessionId: activeId,
                    event: .object([
                        "type": .string("message_end"),
                        "message": userMessage,
                    ])
                )
                if enablePeriodicDemoEvents {
                    scheduleDemoReply(
                        activeSessionId: activeId,
                        sessionName: sessionName,
                        replyingTo: messageText,
                        behavior: behavior
                    )
                }
            }

        case "get_available_models":
            recordStatusCommand(type, cmd)
            let failure: String? = lock.withLock { statusQueryFailureMessage }
            let response: JSONValue
            if let failure {
                response = refusal(id, type, failure)
            } else {
                response = .object([
                    "type": .string("response"),
                    "id": .string(id),
                    "command": .string(type),
                    "success": .bool(true),
                    "data": .object([
                        "models": .array(Self.fakeAvailableModels.map(Self.encodeModel)),
                    ]),
                ])
            }
            if let encoded = encodeLine(response) {
                writeAll(fd: fd, text: encoded)
            }

        case "set_model":
            recordStatusCommand(type, cmd)
            let activeId = cmd["activeSessionId"]?.stringValue ?? ""
            let provider = cmd["provider"]?.stringValue ?? ""
            let modelId = cmd["modelId"]?.stringValue ?? ""
            let response: JSONValue = lock.withLock {
                if let err = setModelFailureMessage { return refusal(id, type, err) }
                guard var session = sessions[activeId] else {
                    return refusal(id, type, "no such session: \(activeId)")
                }
                let model = Self.fakeAvailableModels.first {
                    $0.provider == provider && $0.id == modelId
                } ?? AvailableModel(provider: provider, id: modelId)
                let levels = ThinkingLevelMenu.levels(for: model) ?? ["off", "low", "high"]
                session.availableThinkingLevels = levels
                session.status = Self.status(session.status, model: model, levels: levels)
                sessions[activeId] = session
                return .object([
                    "type": .string("response"),
                    "id": .string(id),
                    "command": .string(type),
                    "success": .bool(true),
                    "data": Self.encodeModel(model),
                ])
            }
            if let encoded = encodeLine(response) {
                writeAll(fd: fd, text: encoded)
            }

        case "set_thinking_level":
            recordStatusCommand(type, cmd)
            let activeId = cmd["activeSessionId"]?.stringValue ?? ""
            let level = cmd["level"]?.stringValue ?? ""
            let err: String? = lock.withLock {
                if let err = setThinkingFailureMessage { return err }
                guard var session = sessions[activeId] else {
                    return "no such session: \(activeId)"
                }
                session.status = Self.status(session.status, thinkingLevel: level)
                sessions[activeId] = session
                return nil
            }
            let response: JSONValue
            if let err {
                response = refusal(id, type, err)
            } else {
                response = .object([
                    "type": .string("response"),
                    "id": .string(id),
                    "command": .string(type),
                    "success": .bool(true),
                    "data": .object([:]),
                ])
            }
            if let encoded = encodeLine(response) {
                writeAll(fd: fd, text: encoded)
            }

        case "cron_list":
            recordStatusCommand(type, cmd)
            let activeId = cmd["activeSessionId"]?.stringValue ?? ""
            let failure: String? = lock.withLock { statusQueryFailureMessage }
            let jobs: [HeartbeatJob]
            if failure != nil {
                jobs = []
            } else {
                jobs = lock.withLock { sessions[activeId]?.heartbeats ?? [] }
            }
            let response: JSONValue
            if let failure {
                response = refusal(id, type, failure)
            } else {
                response = .object([
                    "type": .string("response"),
                    "id": .string(id),
                    "command": .string(type),
                    "success": .bool(true),
                    "data": .object(["jobs": .array(jobs.map(Self.encodeHeartbeat))]),
                ])
            }
            if let encoded = encodeLine(response) {
                writeAll(fd: fd, text: encoded)
            }

        case "get_rlm_children":
            recordStatusCommand(type, cmd)
            let activeId = cmd["activeSessionId"]?.stringValue ?? ""
            let failure: String? = lock.withLock { statusQueryFailureMessage }
            let children: [SubagentChild]
            if failure != nil {
                children = []
            } else {
                children = lock.withLock { sessions[activeId]?.children ?? [] }
            }
            let response: JSONValue
            if let failure {
                response = refusal(id, type, failure)
            } else {
                response = .object([
                    "type": .string("response"),
                    "id": .string(id),
                    "command": .string(type),
                    "success": .bool(true),
                    "data": .object(["children": .array(children.map(Self.encodeChild))]),
                ])
            }
            if let encoded = encodeLine(response) {
                writeAll(fd: fd, text: encoded)
            }

        case "get_session_stats":
            // Issue #42: the context item's read-only source. The response
            // mirrors the real daemon's `data` shape with fake values;
            // a session without `stats` omits `contextUsage` (older daemon),
            // so the context item simply hides.
            recordStatusCommand(type, cmd)
            let activeId = cmd["activeSessionId"]?.stringValue ?? ""
            let outcome: (session: DemoSession?, err: String?) = lock.withLock {
                if let err = statusQueryFailureMessage { return (nil, err) }
                return (sessions[activeId], nil)
            }
            let response: JSONValue
            if let err = outcome.err {
                response = refusal(id, type, err)
            } else if let session = outcome.session {
                var data: [String: JSONValue] = [
                    "sessionFile": .string(session.sessionFile),
                    "sessionId": .string(session.sessionId),
                    "userMessages": .int(Int64(session.messages.filter { $0["role"]?.stringValue == "user" }.count)),
                    "assistantMessages": .int(Int64(session.messages.filter { $0["role"]?.stringValue == "assistant" }.count)),
                    "totalMessages": .int(Int64(session.messages.count)),
                    "tokens": .object([
                        "input": .int(6),
                        "output": .int(1_219),
                        "cacheRead": .int(0),
                        "cacheWrite": .int(56_830),
                        "total": .int(58_055),
                    ]),
                    "cost": .double(0.31),
                ]
                if let stats = session.stats {
                    data["contextUsage"] = .object([
                        "tokens": .int(Int64(stats.contextTokens)),
                        "contextWindow": .int(Int64(stats.contextWindow)),
                        "percent": .double(Double(stats.percent)),
                    ])
                }
                response = .object([
                    "type": .string("response"),
                    "id": .string(id),
                    "command": .string(type),
                    "success": .bool(true),
                    "data": .object(data),
                ])
            } else {
                response = refusal(id, type, "no such session: \(activeId)")
            }
            if let encoded = encodeLine(response) {
                writeAll(fd: fd, text: encoded)
            }

        case "get_commands":
            // Issue #94: the slash popover's skill rows. The response
            // mirrors the real daemon's `data.commands` shape (prompt
            // templates first, then skills — the app decodes skills only),
            // with strictly fake data.
            recordStatusCommand(type, cmd)
            let activeId = cmd["activeSessionId"]?.stringValue ?? ""
            let (known, failure): (Bool, String?) = lock.withLock {
                (sessions[activeId] != nil, statusQueryFailureMessage)
            }
            let response: JSONValue
            if let failure {
                response = refusal(id, type, failure)
            } else if !known {
                response = refusal(id, type, "no such session: \(activeId)")
            } else {
                response = .object([
                    "type": .string("response"),
                    "id": .string(id),
                    "command": .string(type),
                    "success": .bool(true),
                    "data": .object([
                        "commands": .array([
                            // A prompt template (not a slash command for the
                            // app; its decoder must skip it).
                            .object([
                                "name": .string("demo-template"),
                                "source": .string("prompt"),
                                "sourceInfo": .string("~/agent-dir/demo"),
                                "argumentHint": .string("<topic>"),
                                "description": .string("A fake prompt template."),
                            ]),
                            // Two fake skills.
                            .object([
                                "name": .string("skill:demo-research"),
                                "source": .string("skill"),
                                "sourceInfo": .string("~/agent-dir/skills/demo-research"),
                                "description": .string("Research a fake topic."),
                            ]),
                            .object([
                                "name": .string("skill:demo-notes"),
                                "source": .string("skill"),
                                "sourceInfo": .string("~/agent-dir/skills/demo-notes"),
                            ]),
                        ])
                    ]),
                ])
            }
            if let encoded = encodeLine(response) {
                writeAll(fd: fd, text: encoded)
            }

        case "start_side_question", "abort_side_question":
            handleSideQuestion(id: id, type: type, command: cmd, token: token, fd: fd)

        case "kill":
            // Issue #99: stop the session's live worker. The session keeps
            // its row (like the real daemon's `list all`, which keeps saved
            // sessions) but reports no `workerState`, so it turns offline.
            let activeId = cmd["activeSessionId"]?.stringValue ?? ""
            let known: Bool = lock.withLock {
                killedSessions.append(activeId)
                guard var session = sessions[activeId] else { return false }
                session.online = false
                session.activity = "idle"
                session.lastActivityAt = Date()
                if session.messages.isEmpty {
                    // Keep a minimal saved row so a later wake (create with
                    // the session file) has history to restore.
                    savedSessions[session.sessionId, default: session].messages = [
                        .object([
                            "role": .string("user"),
                            "content": .string("Hello from a fake bot."),
                            "timestamp": .string(isoString(Date().addingTimeInterval(-3600))),
                        ]),
                    ]
                }
                sessions[activeId] = session
                return true
            }
            let response: JSONValue
            if known {
                response = .object([
                    "type": .string("response"),
                    "id": .string(id),
                    "command": .string("kill"),
                    "success": .bool(true),
                    "data": .object([:]),
                ])
            } else {
                response = refusal(id, "kill", "no such session: \(activeId)")
            }
            if let encoded = encodeLine(response) {
                writeAll(fd: fd, text: encoded)
            }

        default:
            let err: JSONValue = .object([
                "type": .string("response"),
                "id": .string(id),
                "command": .string(type),
                "success": .bool(false),
                "error": .string("unsupported demo command: \(type)"),
            ])
            if let encoded = encodeLine(err) {
                writeAll(fd: fd, text: encoded)
            }
        }
    }

    private func handleSideQuestion(id: String, type: String, command: JSONValue, token: UUID, fd: Int32) {
        let activeId = command["activeSessionId"]?.stringValue ?? ""
        let runId = command["sideQuestionId"]?.stringValue ?? ""
        let success: JSONValue = .object([
            "type": .string("response"),
            "id": .string(id),
            "command": .string(type),
            "success": .bool(true),
            "data": .object([:]),
        ])
        guard let reply = encodeLine(success) else { return }
        if type == "abort_side_question" {
            if let run = runs[runId], run.activeSessionId == activeId, run.connection == token {
                writeSideQuestionEvent(runId: runId, token: token, answer: run.lastSentAnswer, status: "cancelled")
            }
            writeAll(fd: fd, text: reply)
            return
        }

        guard attachments[activeId]?.contains(token) == true,
              !runId.isEmpty, runs[runId] == nil,
              let question = command["question"]?.stringValue else {
            if let line = encodeLine(refusal(id, type, "invalid demo side question")) {
                writeAll(fd: fd, text: line)
            }
            return
        }
        runs[runId] = DemoSideRun(activeSessionId: activeId, connection: token, question: question)
        guard writeAll(fd: fd, text: reply) else {
            runs.removeValue(forKey: runId)
            return
        }

        let finalAnswer = """
        Ask @bot-alpha about the fake table.

        ## From @bot-beta

        | Bot |
        | --- |
        | @bot-gamma |

        See [example](https://example.com).
        """
        let frames: [(Double, String, String)] = [
            (0.4, "running", "Ask @bot-alpha about"),
            (0.8, "running", "Ask @bot-alpha about the fake table.\n\nThen ping"),
            (1.6, "complete", finalAnswer),
        ]
        if heldFrameRuns.contains(runId) {
            // Held runs park every frame at start time (#523): no timer can
            // fire while a test drives the run, so a request never races the
            // fixed schedule under scheduling starvation.
            for (_, status, answer) in frames {
                heldFrames.append((runId, token, answer, status))
            }
        } else {
            let start = DispatchTime.now()
            for (delay, status, answer) in frames {
                sideQuestionQueue.asyncAfter(deadline: start + delay) { [weak self] in
                    self?.writeSideQuestionEvent(runId: runId, token: token, answer: answer, status: status)
                }
            }
        }
    }

    private func writeSideQuestionEvent(runId: String, token: UUID, answer: String, status: String) {
        guard var run = runs[runId], run.connection == token, !run.terminal,
              let fd = connections[token] else { return }
        let frame: JSONValue = .object([
            "type": .string("side_question_event"),
            "activeSessionId": .string(run.activeSessionId),
            "event": .object([
                "id": .string(runId),
                "question": .string(run.question),
                "answer": .string(answer),
                "status": .string(status),
            ]),
        ])
        guard let line = encodeLine(frame), writeAll(fd: fd, text: line) else { return }
        sideQuestionWrites[runId, default: []].append((status, answer))
        if status == "running" {
            run.lastSentAnswer = answer
        } else {
            run.terminal = true
        }
        runs[runId] = run
    }

    private func recordStatusCommand(_ type: String, _ cmd: JSONValue) {
        lock.withLock {
            statusCommands[type, default: []].append(cmd)
        }
    }

    private func refusal(_ id: String, _ command: String, _ error: String) -> JSONValue {
        .object([
            "type": .string("response"),
            "id": .string(id),
            "command": .string(command),
            "success": .bool(false),
            "error": .string(error),
        ])
    }

    /// The fake model catalogue `get_available_models` serves (requirements/invariants.md: fake data).
    /// `contextWindow` is optional on the wire: most entries omit it (the
    /// older-daemon shape), `demo-flash-2` reports a small window so the
    /// context-exceeds-window warning can be exercised in demo mode (#89).
    private static let baseFakeModels: [
        (provider: String, id: String, name: String?, reasoning: Bool?, contextWindow: Int?)
    ] = [
        ("demo-provider", "demo-opus-5", "demo-opus-5.5", true, nil),
        ("demo-provider", "demo-glm-5", "demo-glm-5.3", false, nil),
        ("demo-alt", "demo-neon-4", "demo-neon-4", nil, nil),
        ("demo-alt", "demo-flash-2", "demo-flash-2", nil, 32_000),
        // The same model id under two providers, with different names: the
        // menu must key rows by provider/id, not the bare id.
        ("demo-provider", "demo-echo-1", "demo-echo-one", true, nil),
        ("demo-alt", "demo-echo-1", "demo-alt-echo-one", nil, nil),
    ]

    private static let fakeAvailableModels = baseFakeModels.map { model in
        AvailableModel(
            provider: model.provider, id: model.id, name: model.name,
            contextWindow: model.contextWindow, reasoning: model.reasoning
        )
    } + [
        AvailableModel(provider: "demo-provider", id: "demo-auto", reasoning: false),
        AvailableModel(provider: "demo-provider", id: "demo-plain", reasoning: false),
        AvailableModel(provider: "demo-provider", id: "demo-fixed-think", availableThinkingLevels: ["high"]),
        AvailableModel(
            provider: "demo-provider", id: "demo-reasoner", reasoning: true,
            thinkingLevelMap: ["off": nil, "minimal": nil, "low": nil, "max": "max"]
        ),
    ]

    private static func encodeModel(_ model: AvailableModel) -> JSONValue {
        var fields: [String: JSONValue] = [
            "provider": .string(model.provider),
            "id": .string(model.id),
            "name": .string(model.displayName),
        ]
        if let reasoning = model.reasoning { fields["reasoning"] = .bool(reasoning) }
        if let window = model.contextWindow { fields["contextWindow"] = .int(Int64(window)) }
        if let levels = model.availableThinkingLevels {
            fields["availableThinkingLevels"] = .array(levels.map { .string($0) })
        }
        if let map = model.thinkingLevelMap {
            fields["thinkingLevelMap"] = .object(map.mapValues { JSONValue.string($0) })
        }
        return .object(fields)
    }

    /// A copy of `status` with the model replaced (the fake `set_model`).
    private static func status(
        _ status: SessionStatus?,
        model: AvailableModel,
        levels: [String]
    ) -> SessionStatus {
        let level = status?.thinkingLevel.flatMap { levels.contains($0) ? $0 : nil } ?? levels.first
        return SessionStatus(
            modelName: model.displayName,
            modelId: model.id,
            modelProvider: model.provider,
            modelReasoning: model.reasoning,
            thinkingLevel: level,
            isStreaming: status?.isStreaming ?? false,
            isRunningTools: status?.isRunningTools ?? false,
            isBashRunning: status?.isBashRunning ?? false,
            isCompacting: status?.isCompacting ?? false,
            isQuotaParked: status?.isQuotaParked ?? false,
            hasRunningSubagents: status?.hasRunningSubagents ?? false,
            hasRegisteredCronJob: status?.hasRegisteredCronJob ?? false,
            queuedCount: status?.queuedCount ?? 0,
            steeringCount: status?.steeringCount ?? 0,
            followUpCount: status?.followUpCount ?? 0,
            inputTokens: status?.inputTokens ?? 0,
            outputTokens: status?.outputTokens ?? 0,
            cost: status?.cost ?? 0
        )
    }

    /// A copy of `status` with the thinking level replaced (fake `set_thinking_level`).
    private static func status(_ status: SessionStatus?, thinkingLevel: String) -> SessionStatus {
        SessionStatus(
            modelName: status?.modelName,
            modelId: status?.modelId,
            modelProvider: status?.modelProvider,
            modelReasoning: status?.modelReasoning,
            thinkingLevel: thinkingLevel,
            isStreaming: status?.isStreaming ?? false,
            isRunningTools: status?.isRunningTools ?? false,
            isBashRunning: status?.isBashRunning ?? false,
            isCompacting: status?.isCompacting ?? false,
            isQuotaParked: status?.isQuotaParked ?? false,
            hasRunningSubagents: status?.hasRunningSubagents ?? false,
            hasRegisteredCronJob: status?.hasRegisteredCronJob ?? false,
            queuedCount: status?.queuedCount ?? 0,
            steeringCount: status?.steeringCount ?? 0,
            followUpCount: status?.followUpCount ?? 0,
            inputTokens: status?.inputTokens ?? 0,
            outputTokens: status?.outputTokens ?? 0,
            cost: status?.cost ?? 0
        )
    }

    private static func encodeHeartbeat(_ job: HeartbeatJob) -> JSONValue {
        var fields: [String: JSONValue] = [:]
        if let label = job.label { fields["label"] = .string(label) }
        if let expression = job.scheduleExpression {
            fields["schedule"] = .object([
                "kind": .string("cron"),
                "expression": .string(expression),
            ])
        }
        if let next = job.nextRunAt { fields["nextRunAt"] = .string(isoStatic(next)) }
        if let last = job.lastRunAt { fields["lastRunAt"] = .string(isoStatic(last)) }
        if let status = job.status { fields["status"] = .string(status) }
        if let mode = job.deliveryMode { fields["deliveryMode"] = .string(mode) }
        fields["runCount"] = .int(Int64(job.runCount))
        if let prompt = job.prompt { fields["prompt"] = .string(prompt) }
        return .object(fields)
    }

    private static func encodeChild(_ child: SubagentChild) -> JSONValue {
        var fields: [String: JSONValue] = ["id": .string(child.id)]
        if let name = child.sessionName { fields["sessionName"] = .string(name) }
        if let model = child.model { fields["model"] = .string(model) }
        if let status = child.status { fields["status"] = .string(status) }
        if let durationMs = child.durationMs { fields["durationMs"] = .int(Int64(durationMs)) }
        if let label = child.label { fields["label"] = .string(label) }
        return .object(fields)
    }

    private static func isoStatic(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    /// Issue #52: after a client attaches, emit one live `rlm_child_update`
    /// session event for the parent's running child (fake data) — the live
    /// half of the spawn-line demo (the history half is the fake
    /// `rlm_child_terminal_notice` in bot-alpha's transcript). No-op when the
    /// parent has no running child in the fake roster.
    private func scheduleDemoChildUpdate(activeSessionId: String) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, !self.lock.withLock({ self.stopped }) else { return }
            let child: DemoSession? = self.lock.withLock {
                guard let parent = self.sessions[activeSessionId] else { return nil }
                return self.sessions.values
                    .filter {
                        $0.rlmDepth == parent.rlmDepth + 1
                            && $0.parentSessionPath == parent.sessionFile
                            && $0.online
                            && $0.activity == "working"
                    }
                    .min {
                        ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast)
                    }
            }
            guard let child else { return }
            var childFields: [String: JSONValue] = [
                "id": .string(child.rlmChildId ?? child.sessionId),
                "activeSessionId": .string(child.activeSessionId),
                "sessionName": .string(child.sessionName ?? child.activeSessionId),
                "status": .string("running"),
                "durationMs": .int(0),
            ]
            if let firstMessage = child.firstMessage {
                childFields["label"] = .string(firstMessage)
            }
            if let model = child.status?.modelName {
                childFields["model"] = .string(model)
            }
            self.pushEvent(
                activeSessionId: activeSessionId,
                event: .object([
                    "type": .string("rlm_child_update"),
                    "child": .object(childFields),
                ])
            )
        }
    }

    private func scheduleDemoLiveStream(activeSessionId: String) {
        sideQuestionQueue.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, !self.lock.withLock({ self.stopped }) else { return }
            self.broadcastEvent(
                activeSessionId: activeSessionId,
                event: .object([
                    "type": .string("tool_execution_start"),
                    "toolCallId": .string("demo-live-call-1"),
                    "toolName": .string("bash"),
                    "args": .object(["command": .string("echo checking-demo-build")]),
                    "timestamp": .string(self.isoString(Date())),
                ])
            )
            self.sideQuestionQueue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, !self.lock.withLock({ self.stopped }) else { return }
                self.broadcastEvent(
                    activeSessionId: activeSessionId,
                    event: .object([
                        "type": .string("tool_execution_end"),
                        "toolCallId": .string("demo-live-call-1"),
                        "toolName": .string("bash"),
                        "result": .string("checking-demo-build\nall checks green"),
                        "isError": .bool(false),
                        "timestamp": .string(self.isoString(Date())),
                    ])
                )
                if activeSessionId == "fake-session-beta" {
                    let handoff = "Handing off to @bot-alpha"
                    let final = handoff + ".\n\nNext step"
                    self.broadcastDemoAssistantText(handoff, type: "message_update", activeSessionId: activeSessionId)
                    let start = DispatchTime.now()
                    for (delay, type) in [(0.8, "message_update"), (1.6, "message_end")] {
                        self.sideQuestionQueue.asyncAfter(deadline: start + delay) { [weak self] in
                            guard let self, !self.lock.withLock({ self.stopped }) else { return }
                            self.broadcastDemoAssistantText(final, type: type, activeSessionId: activeSessionId)
                        }
                    }
                } else {
                    self.broadcastDemoAssistantText("Live update from **bot-beta**: demo check finished cleanly.", type: "message_update", activeSessionId: activeSessionId)
                }
            }
        }
    }

    private func broadcastDemoAssistantText(_ text: String, type: String, activeSessionId: String) {
        broadcastEvent(
            activeSessionId: activeSessionId,
            event: .object([
                "type": .string(type),
                "message": .object([
                    "role": .string("assistant"),
                    "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
                    "timestamp": .string(isoString(Date())),
                ]),
            ])
        )
    }

    private func scheduleDemoReply(
        activeSessionId: String,
        sessionName: String?,
        replyingTo: String,
        behavior: String?
    ) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, !self.lock.withLock({ self.stopped }) else { return }
            self.pushEvent(
                activeSessionId: activeSessionId,
                event: .object(["type": .string("agent_start")])
            )
            let modeNote = behavior.map { " (`\($0)`)" } ?? ""
            let replyName = sessionName ?? activeSessionId
            let replyMessage: JSONValue = .object([
                "role": .string("assistant"),
                "content": .array([
                    .object([
                        "type": .string("text"),
                        "text": .string("Demo reply from **\(replyName)**\(modeNote): received \"\(replyingTo)\"."),
                    ]),
                ]),
                "timestamp": .string(self.isoString(Date())),
            ])
            self.lock.withLock {
                if var s = self.sessions[activeSessionId] {
                    s.messages.append(replyMessage)
                    s.activity = "idle"
                    s.lastActivityAt = Date()
                    self.sessions[activeSessionId] = s
                }
            }
            self.pushEvent(
                activeSessionId: activeSessionId,
                event: .object([
                    "type": .string("message_start"),
                    "message": replyMessage,
                ])
            )
            self.pushEvent(
                activeSessionId: activeSessionId,
                event: .object([
                    "type": .string("message_end"),
                    "message": replyMessage,
                ])
            )
            self.pushEvent(
                activeSessionId: activeSessionId,
                event: .object(["type": .string("agent_end")])
            )
        }
    }

    private func decodeResumeCursor(_ value: JSONValue?) -> ResumeCursor? {
        guard let value, !value.isNull else { return nil }
        return ResumeCursor(
            activeSessionId: value["activeSessionId"]?.stringValue,
            generation: value["generation"]?.stringValue,
            sequence: value["sequence"]?.intValue.map(UInt64.init),
            eventSequence: value["eventSequence"]?.intValue.map(UInt64.init)
        )
    }

    private func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private func encodeLine(_ value: JSONValue) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    /// Invoked only by the writer queue, which also owns shutdown and close.
    @discardableResult
    private func writeAll(fd: Int32, text: String) -> Bool {
        let bytes = Array(text.utf8)
        return bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }
}

/// Fake demo fixtures for `--fixtures` mode and tests.
public enum DemoFixtures {
    public static let defaultFleetJSON = #"""
    {
      "version": 1,
      "labels": {
        "priority": {"displayName": "Priority", "color": "blue", "description": "Example priority label"},
        "ops": {"displayName": "Ops", "color": "amber", "description": "Example operations label"}
      },
      "bots": [
        {
          "name": "bot-alpha",
          "sessionId": "fake-session-alpha",
          "status": "active",
          "labels": ["priority", "ops"],
          "previousSessionIds": ["fake-session-alpha-old"]
        },
        {
          "name": "bot-beta",
          "sessionId": "fake-session-beta",
          "status": "active",
          "labels": ["ops"],
          "previousSessionIds": []
        },
        {
          "name": "bot-gamma",
          "sessionId": "fake-session-gamma",
          "status": "active",
          "previousNames": ["bot-gamma-old"],
          "previousSessionIds": []
        },
        {
          "name": "bot-retired",
          "sessionId": "fake-session-retired",
          "status": "retired",
          "previousSessionIds": []
        }
      ]
    }
    """#

    public static func defaultSessions(now: Date = Date()) -> [DemoSession] {
        let t1 = now.addingTimeInterval(-3600)
        let t2 = now.addingTimeInterval(-3540)
        let t3 = now.addingTimeInterval(-600)
        let t4 = now.addingTimeInterval(-590)
        let t5 = now.addingTimeInterval(-585)
        let t6 = now.addingTimeInterval(-580)
        let t7 = now.addingTimeInterval(-300)
        let t8 = now.addingTimeInterval(-120)

        let iso = { (d: Date) -> String in
            ISO8601DateFormatter().string(from: d)
        }

        let alphaMarkdown = """
        # Demo Overview

        Hello from **bot-alpha**! This fixture exercises all *Markdown* elements, `inline code`, and [example links](https://example.com).

        - Pinned bots stay in your order when locked and follow Recent when unlocked
        - Recent bots sort by last activity

        1. Select a row to attach via the daemon socket
        2. Expand collapsed tool groups with one click

        ```swift
        let greeting = "Hello from a fake bot."
        print(greeting)
        ```

        | Bot | Status | Notes |
        | :--- | :---: | ---: |
        | bot-alpha | online | idle |
        | bot-beta | online | working |
        | bot-gamma | offline | saved |
        | @bot-gamma | online | link test |

        Ask @bot-beta about it, not `@bot-gamma` or @bot-retired; mail user@example.com.

        ## Status from @bot-gamma

        > Handoff noted by @bot-beta

        ```text
        @bot-beta
        ```
        """

        let alphaMessages: [JSONValue] = [
            .object([
                "role": .string("user"),
                "content": .string("You are fake demo bot-alpha. Summarize mock metrics on request."),
                "timestamp": .string(iso(t1)),
            ]),
            .object([
                "role": .string("assistant"),
                "content": .array([
                    .object([
                        "type": .string("text"),
                        "text": .string(alphaMarkdown),
                    ]),
                ]),
                "timestamp": .string(iso(t2)),
            ]),
            .object([
                "role": .string("user"),
                "content": .string("Run a quick synthetic check and summarize."),
                "timestamp": .string(iso(t3)),
            ]),
            .object([
                "role": .string("assistant"),
                "content": .array([
                    .object([
                        "type": .string("thinking"),
                        "thinking": .string("Checking fake counters before replying."),
                    ]),
                    .object([
                        "type": .string("toolCall"),
                        "id": .string("demo-call-1"),
                        "name": .string("bash"),
                        "arguments": .object(["command": .string("echo fake-check-ok")]),
                    ]),
                    .object([
                        "type": .string("toolCall"),
                        "id": .string("demo-call-2"),
                        "name": .string("python_repl"),
                        "arguments": .object(["code": .string("print(2 + 2)")]),
                    ]),
                ]),
                "timestamp": .string(iso(t4)),
            ]),
            .object([
                "role": .string("toolResult"),
                "toolCallId": .string("demo-call-1"),
                "toolName": .string("bash"),
                "content": .string("fake-check-ok"),
                "isError": .bool(false),
                "timestamp": .string(iso(t5)),
            ]),
            .object([
                "role": .string("toolResult"),
                "toolCallId": .string("demo-call-2"),
                "toolName": .string("python_repl"),
                "content": .string("4"),
                "isError": .bool(false),
                "timestamp": .string(iso(t5)),
            ]),
            .object([
                "role": .string("custom"),
                "customType": .string("subagent_result"),
                "display": .bool(true),
                "content": .string("Fake worker finished synthetic audit."),
                "timestamp": .string(iso(t6)),
            ]),
            // Issue #51: the daemon's child-terminal notice for the finished
            // demo child — the source of the child summary page's final
            // answer preview (fake data).
            .object([
                "role": .string("custom"),
                "customType": .string("rlm_child_terminal_notice"),
                "display": .bool(true),
                "content": .string("[child-exited: completed child:audit-worker]"),
                "details": .object([
                    "kind": .string("completed"),
                    "childId": .string("sub-2"),
                    "sessionName": .string("audit-worker"),
                    "lastAssistantTextPreview": .string(
                        "Synthetic audit finished: 12 fake checks ran, 0 failed. All findings are mock data."
                    ),
                ]),
                "timestamp": .string(iso(t6)),
            ]),
            .object([
                "role": .string("assistant"),
                "content": .array([
                    .object([
                        "type": .string("text"),
                        "text": .string("All synthetic checks passed (`4` returned)."),
                    ]),
                ]),
                "timestamp": .string(iso(t6)),
            ]),
            .object([
                "role": .string("compactionSummary"),
                "tokensBefore": .int(157_000),
                "summary": .string("Earlier demo messages compacted."),
                "timestamp": .string(iso(t7)),
            ]),
            .object([
                "role": .string("user"),
                "content": .string("Any errors after compaction?"),
                "timestamp": .string(iso(t8)),
            ]),
            .object([
                "role": .string("assistant"),
                "content": .array([
                    .object([
                        "type": .string("text"),
                        "text": .string("History before compaction is still visible above. Below is a simulated error line:"),
                    ]),
                ]),
                "stopReason": .string("error"),
                "errorMessage": .string("Simulated provider timeout (fixture)"),
                "timestamp": .string(iso(t8)),
            ]),
        ]

        let betaMessages: [JSONValue] = [
            .object([
                "role": .string("user"),
                "content": .string("You are fake demo bot-beta."),
                "timestamp": .string(iso(t1)),
            ]),
            .object([
                "role": .string("assistant"),
                "content": .array([
                    .object([
                        "type": .string("text"),
                        "text": .string("Working on a simulated task now…"),
                    ]),
                ]),
                "timestamp": .string(iso(t8)),
            ]),
        ]

        let researchMessages: [JSONValue] = [
            .object([
                "role": .string("user"),
                "content": .string("Collect fake release notes for the demo."),
                "timestamp": .string(iso(t1)),
            ]),
            .object([
                "role": .string("assistant"),
                "content": .array([
                    .object([
                        "type": .string("text"),
                        "text": .string("Three fake highlights collected. Nothing real here."),
                    ]),
                ]),
                "timestamp": .string(iso(t2)),
            ]),
        ]

        let unnamedMessages: [JSONValue] = [
            .object([
                "role": .string("user"),
                "content": .string("Summarize the quarterly fake metrics report and list open questions."),
                "timestamp": .string(iso(t1)),
            ]),
        ]

        return [
            // Active fleet bots (excluded from the Sessions list by fleet.json).
            DemoSession(
                activeSessionId: "fake-session-alpha",
                sessionName: "bot-alpha",
                activity: "idle",
                lastActivityAt: t8,
                messages: alphaMessages,
                status: SessionStatus(
                    modelName: "demo-opus-5.5",
                    modelId: "demo-opus-5",
                    modelProvider: "demo-provider",
                    modelReasoning: true,
                    thinkingLevel: "off",
                    hasRunningSubagents: true,
                    inputTokens: 257_000,
                    outputTokens: 2_400,
                    cost: 0.29
                ),
                children: [
                    SubagentChild(
                        sessionName: "research-worker",
                        model: "demo-provider/demo-glm-5.3",
                        status: "running",
                        durationMs: 84_000,
                        label: "Collect fake release notes for the demo."
                    ),
                    SubagentChild(
                        sessionName: "audit-worker",
                        model: "demo-alt/demo-neon-4",
                        status: "completed",
                        durationMs: 12_500,
                        label: "Run the synthetic audit and report."
                    ),
                ],
                availableThinkingLevels: ["off", "low", "high"],
                stats: ContextStats(contextTokens: 90_000, contextWindow: 300_000)
            ),
            // Fake subagent tree under bot-alpha (issue #50): a running
            // child with a finished grandchild, a finished child (folded into
            // "+ N finished") and a failed one (red, red dot on the row
            // until the panel is opened).
            DemoSession(
                activeSessionId: "fake-sub-research",
                sessionName: "research-worker",
                activity: "working",
                rlmDepth: 1,
                lastActivityAt: now.addingTimeInterval(-90),
                // Issue #51: a live child the demo can drill into — the
                // read-only child conversation attaches to it.
                firstMessage: "Collect fake release notes for the demo and list three highlights.",
                messages: [
                    .object([
                        "role": .string("user"),
                        "content": .string("Collect fake release notes for the demo and list three highlights."),
                        "timestamp": .string(iso(now.addingTimeInterval(-600))),
                    ]),
                    .object([
                        "role": .string("assistant"),
                        "content": .array([
                            .object([
                                "type": .string("text"),
                                "text": .string(
                                    "Two fake highlights so far; the third is still being collected. All data is mock.\n\nReport goes to @bot-gamma."
                                ),
                            ]),
                        ]),
                        "timestamp": .string(iso(now.addingTimeInterval(-120))),
                    ]),
                ],
                status: SessionStatus(modelName: "demo-glm-5.3", thinkingLevel: "high"),
                parentSessionPath: "/tmp/pf-demo-sessions/fake-session-alpha.jsonl",
                rlmChildId: "sub-1",
                createdAt: now.addingTimeInterval(-27 * 3_600),
                stats: ContextStats(contextTokens: 61_000, contextWindow: 300_000)
            ),
            DemoSession(
                activeSessionId: "fake-sub-notes",
                sessionName: "release-notes-synthesis-worker",
                activity: "idle",
                rlmDepth: 2,
                online: false,
                lastActivityAt: t8,
                firstMessage: "Draft the fake release-notes bullet points.",
                status: SessionStatus(modelName: "demo-glm-5.3", thinkingLevel: "medium"),
                parentSessionPath: "/tmp/pf-demo-sessions/fake-sub-research.jsonl",
                rlmChildId: "sub-1-1",
                createdAt: t8.addingTimeInterval(-86_399),
                taskState: "completed"
            ),
            DemoSession(
                activeSessionId: "fake-sub-audit",
                sessionName: "audit-worker",
                activity: "idle",
                rlmDepth: 1,
                online: false,
                lastActivityAt: now.addingTimeInterval(-420),
                // Issue #51: a finished child for the summary page (fm-031:
                // no wake, no load button). Its final answer preview comes
                // from the parent's terminal notice above.
                firstMessage: "Run the synthetic audit and report the fake findings.",
                status: SessionStatus(thinkingLevel: "xhigh"),
                parentSessionPath: "/tmp/pf-demo-sessions/fake-session-alpha.jsonl",
                rlmChildId: "sub-2",
                createdAt: now.addingTimeInterval(-420 - 53 * 3_600),
                taskState: "completed"
            ),
            DemoSession(
                activeSessionId: "fake-sub-cleanup",
                sessionName: "cleanup-worker",
                activity: "idle",
                rlmDepth: 1,
                online: false,
                lastActivityAt: now.addingTimeInterval(-240),
                // Issue #51: the failed child — its summary page shows the
                // task and no captured answer.
                firstMessage: "Clean up the fake scratch files and report.",
                status: SessionStatus(modelName: "demo-neon-4", thinkingLevel: "demo-unknown"),
                parentSessionPath: "/tmp/pf-demo-sessions/fake-session-alpha.jsonl",
                rlmChildId: "sub-3",
                createdAt: now.addingTimeInterval(-300),
                taskState: "error"
            ),
            DemoSession(
                activeSessionId: "fake-session-beta",
                sessionName: "bot-beta",
                activity: "working",
                lastActivityAt: now.addingTimeInterval(-30),
                messages: betaMessages,
                status: SessionStatus(
                    modelName: "demo-glm-5.3",
                    modelId: "demo-glm-5",
                    modelReasoning: false,
                    thinkingLevel: "high",
                    isStreaming: true,
                    isBashRunning: true,
                    hasRegisteredCronJob: true,
                    queuedCount: 2,
                    steeringCount: 1,
                    inputTokens: 12_400,
                    outputTokens: 858,
                    cost: 1.5758
                ),
                heartbeats: [

                    HeartbeatJob(
                        label: "demo-check",
                        scheduleExpression: "*/5 * * * *",
                        nextRunAt: now.addingTimeInterval(120),
                        lastRunAt: now.addingTimeInterval(-180),
                        status: "active",
                        deliveryMode: "steer",
                        runCount: 42,
                        prompt: "Check the fake demo metrics and report only what changed."
                    ),
                    HeartbeatJob(
                        label: "demo-digest",
                        scheduleExpression: "0 9 * * 1",
                        nextRunAt: now.addingTimeInterval(86_400),
                        status: "active",
                        deliveryMode: "follow_up",
                        runCount: 3,
                        prompt: "Write the weekly fake digest."
                    ),
                ],
                availableThinkingLevels: ["off", "low", "medium", "high"],
                // 85% of the window: the demo shows the orange warning color.
                stats: ContextStats(contextTokens: 255_000, contextWindow: 300_000)
            ),
            // bot-gamma is an active bot whose worker is not live: a saved
            // row with history, woken through `create` on demand.
            DemoSession(
                activeSessionId: "fake-session-gamma",
                sessionName: "bot-gamma",
                activity: "idle",
                online: false,
                lastActivityAt: now.addingTimeInterval(-3 * 86_400),
                messages: [
                    .object([
                        "role": .string("user"),
                        "content": .string("You are fake demo bot-gamma, currently saved."),
                        "timestamp": .string(iso(t1)),
                    ]),
                    .object([
                        "role": .string("assistant"),
                        "content": .array([
                            .object([
                                "type": .string("text"),
                                "text": .string("Saved fake session ready to wake."),
                            ]),
                        ]),
                        "timestamp": .string(iso(t2)),
                    ]),
                ]
            ),
            // Non-bot root sessions for the Sessions list (#24): a named
            // online session, an unnamed online session (first message shown
            // as its name), an offline saved session, and a draft.
            DemoSession(
                activeSessionId: "fake-session-research",
                sessionName: "research-notes",
                activity: "idle",
                lastActivityAt: now.addingTimeInterval(-240),
                messages: researchMessages,
                status: SessionStatus(
                    modelName: "gemini-4-neon",
                    thinkingLevel: "low",
                    inputTokens: 4_511_168,
                    outputTokens: 12_245,
                    cost: 6.1483
                ),
                stats: ContextStats(contextTokens: 120_000, contextWindow: 200_000)
            ),
            DemoSession(
                activeSessionId: "fake-session-unnamed",
                activity: "idle",
                lastActivityAt: now.addingTimeInterval(-900),
                messages: unnamedMessages
            ),
            DemoSession(
                activeSessionId: "fake-session-saved-notes",
                sessionName: "notes-review",
                activity: "idle",
                online: false,
                lastActivityAt: now.addingTimeInterval(-2 * 86_400),
                messages: researchMessages
            ),
            DemoSession(
                activeSessionId: "fake-session-draft-plan",
                activity: "idle",
                lifecycle: "draft",
                online: false,
                lastActivityAt: now.addingTimeInterval(-86_400),
                messages: unnamedMessages
            ),
            // A subagent: never shown in either list.
            DemoSession(
                activeSessionId: "fake-session-sub-worker",
                sessionName: "worker",
                activity: "working",
                rlmDepth: 1,
                lastActivityAt: now.addingTimeInterval(-15),
                parentSessionPath: "/tmp/pf-demo-sessions/fake-session-research.jsonl",
                rlmChildId: "sub-notes-worker"
            ),
        ]
    }
}

/// Self-contained demo workspace (`--fixtures` / `PRIME_FLEET_DEMO=1`):
/// starts `DemoDaemonServer`, prepares a fake `fleet.json` + fake CLI script
/// pointing at the fake daemon socket, and keeps state in a demo `state.json`.
public final class DemoEnvironment: @unchecked Sendable {
    public let agentDirectory: URL
    public let stateURL: URL
    public let cliPath: String
    public let server: DemoDaemonServer
    private let includeRebirthFixture: Bool

    public init(
        agentDirectory: URL? = nil,
        stateURL: URL? = nil,
        sessions: [DemoSession] = DemoFixtures.defaultSessions(),
        resetFleetFile: Bool = false,
        enablePeriodicDemoEvents: Bool = true,
        includeRebirthFixture: Bool = false
    ) throws {
        self.includeRebirthFixture = includeRebirthFixture
        let env = ProcessInfo.processInfo.environment
        let root: URL
        if let agentDirectory {
            root = agentDirectory
        } else if let envRoot = env["PRIME_FLEET_ROOT"], !envRoot.isEmpty {
            root = URL(fileURLWithPath: envRoot, isDirectory: true)
        } else {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("prime-fleet-demo", isDirectory: true)
        }

        let fleetDir = root.appendingPathComponent("fleet", isDirectory: true)
        let sessionsDir = root.appendingPathComponent("sessions", isDirectory: true)
        let binDir = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: fleetDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)

        let fleetURL = fleetDir.appendingPathComponent("fleet.json")
        if resetFleetFile || !FileManager.default.fileExists(atPath: fleetURL.path) {
            let data: Data
            if includeRebirthFixture {
                let value = try JSONDecoder().decode(JSONValue.self, from: Data(DemoFixtures.defaultFleetJSON.utf8))
                var fields = value.objectValue ?? [:]
                var bots = fields["bots"]?.arrayValue ?? []
                bots.append(.object([
                    "name": .string("bot-delta"), "sessionId": .string("fake-session-delta"),
                    "status": .string("active"),
                ]))
                fields["bots"] = .array(bots)
                data = try JSONEncoder().encode(JSONValue.object(fields))
            } else {
                data = Data(DemoFixtures.defaultFleetJSON.utf8)
            }
            try data.write(to: fleetURL)
        }

        // Seed an offline transcript file for bot-gamma so its mtime supplies offline lastActivityAt.
        let gammaURL = sessionsDir.appendingPathComponent("fake-session-gamma.jsonl")
        if !FileManager.default.fileExists(atPath: gammaURL.path) {
            let line = #"{"type":"message","role":"user","content":"Hello from offline fake bot."}"# + "\n"
            try Data(line.utf8).write(to: gammaURL)
            let threeDaysAgo = Date().addingTimeInterval(-3 * 86_400)
            try? FileManager.default.setAttributes([.modificationDate: threeDaysAgo], ofItemAtPath: gammaURL.path)
        }

        var fixtureSessions = sessions
        if includeRebirthFixture {
            fixtureSessions.append(DemoSession(
                activeSessionId: "fake-session-delta", sessionName: "bot-delta",
                lastActivityAt: Date().addingTimeInterval(-600),
                messages: [.object(["role": .string("assistant"), "content": .string("Ready for a fixture request.")])],
                status: SessionStatus(modelName: "demo-model-with-a-long-name", thinkingLevel: "medium"),
                stats: ContextStats(contextTokens: 160_000, contextWindow: 200_000)
            ))
        }
        self.server = try DemoDaemonServer(
            sessions: fixtureSessions,
            enablePeriodicDemoEvents: enablePeriodicDemoEvents
        )
        self.agentDirectory = root

        if let stateURL {
            self.stateURL = stateURL
        } else if let envState = env["PRIME_FLEET_STATE"], !envState.isEmpty {
            self.stateURL = URL(fileURLWithPath: envState)
        } else {
            self.stateURL = root.appendingPathComponent("state.json")
        }

        // Write a fake `prime-agent` CLI whose `status --json` points at this DemoDaemonServer socket.
        let cliURL = binDir.appendingPathComponent("prime-agent")
        let script = """
        #!/bin/bash
        case "$1 $2" in
            "status --json")
                echo '[{"isDefault": true, "socketPath": "\(self.server.socketPath)"}]'
                ;;
            *)
                echo "demo-cli: unsupported command: $*" >&2
                exit 1
                ;;
        esac
        """
        try Data(script.utf8).write(to: cliURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cliURL.path)
        self.cliPath = cliURL.path
    }

    @MainActor
    public func makeViewModel(
        foregroundInterval: TimeInterval = RosterRefresher.foregroundInterval,
        backgroundInterval: TimeInterval = RosterRefresher.backgroundInterval,
        reconnectDelay: TimeInterval = 1.0,
        onCorruptState: @escaping @Sendable (StateStore.CorruptStateRecovery) -> Void = { _ in },
        onCorruptIndex: @escaping @Sendable (VoiceClipStore.CorruptIndexRecovery) -> Void = { _ in }
    ) -> FleetViewModel {
        let fleetFile = FleetFile(agentDirectory: agentDirectory)
        let fixtureSocket = includeRebirthFixture ? server.socketPath : nil
        let lister = DaemonSessionLister(cliPath: cliPath, socketPath: fixtureSocket)
        let dir = agentDirectory
        let offlineLastActivity: @Sendable (String) -> Date? = { sessionId in
            let url = AgentPaths.transcriptURL(sessionId: sessionId, agentDirectory: dir)
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            return attrs?[.modificationDate] as? Date
        }
        let rosterService = RosterService(
            fleetFile: fleetFile,
            lister: lister,
            offlineLastActivity: offlineLastActivity
        )
        let attacher = DaemonSessionAttacher(cliPath: cliPath, socketPath: fixtureSocket)
        let sender = DaemonSessionSender(cliPath: cliPath, socketPath: fixtureSocket)
        let creator = DaemonSessionCreator(cliPath: cliPath, socketPath: fixtureSocket)
        let statusController = DaemonStatusController(cliPath: cliPath, socketPath: fixtureSocket)
        let killer = DaemonSessionKiller(cliPath: cliPath, socketPath: fixtureSocket)
        let resolveSessionPath: @Sendable (String) -> String = { sessionId in
            AgentPaths.transcriptURL(sessionId: sessionId, agentDirectory: dir).path
        }
        let viewModel = FleetViewModel(
            store: StateStore(url: stateURL, onCorruptState: onCorruptState),
            rosterService: rosterService,
            attacher: attacher,
            sender: sender,
            onCorruptIndex: onCorruptIndex,
            creator: creator,
            statusController: statusController,
            fleetStore: FleetStore(url: fleetFile.url),
            killer: killer,
            sessionPath: resolveSessionPath,
            isDemoMode: true,
            foregroundInterval: foregroundInterval,
            backgroundInterval: backgroundInterval,
            reconnectDelay: reconnectDelay
        )
        if includeRebirthFixture { viewModel.enableRebirth() }
        return viewModel
    }

    public func stop() {
        server.stop()
    }
}
