import Foundation
import os
import Testing
@testable import FleetCore

#if canImport(Darwin)
import Darwin
#endif

/// Minimal fake daemon on a temporary Unix domain socket to test `DaemonClient`
/// framing (including multiple JSONL lines coalesced into one write),
/// chunked snapshot assembly, live events, and refusals. Socket-server
/// lifecycle (unique path, accept-once, idempotent single-closer stop) comes
/// from `FakeSocketDaemon`.
final class FakeDaemonServer: FakeSocketDaemon {
    enum EarlySnapshotTerminal: CaseIterable, Sendable {
        case end, failed
    }

    private let earlySnapshotTerminal: EarlySnapshotTerminal?
    private let lock = NSLock()
    private var recordedCommands: [JSONValue] = []

    init(earlySnapshotTerminal: EarlySnapshotTerminal? = nil) throws {
        self.earlySnapshotTerminal = earlySnapshotTerminal
        try super.init(pathPrefix: "pf-test")
    }

    override func helloLine() -> String {
        #"{"type":"daemon_hello","protocol":{"name":"prime-agent.daemon","version":9},"serverCapabilities":["chunked_snapshot"]}"# + "\n"
    }

    func commands() -> [JSONValue] {
        lock.withLock { recordedCommands }
    }

    override func handle(line: String, fd: Int32) {
        guard let data = line.data(using: .utf8),
            let envelope = try? JSONDecoder().decode(JSONValue.self, from: data),
            let id = envelope["id"]?.stringValue,
            let cmd = envelope["command"],
            let type = cmd["type"]?.stringValue
        else { return }

        lock.withLock { recordedCommands.append(envelope) }

        switch type {
        case "list":
            writeAll(
                fd,
                #"{"type":"response","id":"\#(id)","command":"list","success":true,"data":{"sessions":[{"activeSessionId":"fake-1","sessionName":"bot-alpha","lifecycle":"live","activity":"idle"}]}}"# + "\n"
            )
        case "attach":
            let response = #"{"type":"response","id":"\#(id)","command":"attach","success":true,"data":{"activeSessionId":"fake-1","snapshot":{"state":{"sessionFile":"/tmp/fake-1.jsonl"},"messages":[]},"snapshotStream":{"id":"fake-1-g1-2","messageCount":2,"targetChunkBytes":524288},"lastEventSequence":2,"lastEventCursor":{"generation":"g1","sequence":2}}}"#
            let chunks = [
                #"{"type":"session_snapshot_begin","activeSessionId":"fake-1","snapshotId":"fake-1-g1-2","snapshot":{"state":{"sessionFile":"/tmp/fake-1.jsonl"}},"messageCount":2}"#,
                #"{"type":"session_snapshot_chunk","activeSessionId":"fake-1","snapshotId":"fake-1-g1-2","index":0,"messages":[{"role":"user","content":"Hello from a fake bot."}]}"#,
                #"{"type":"session_snapshot_chunk","activeSessionId":"fake-1","snapshotId":"fake-1-g1-2","index":1,"messages":[{"role":"assistant","content":[{"type":"text","text":"OK"}]}]}"#,
            ]
            let end = #"{"type":"session_snapshot_end","activeSessionId":"fake-1","snapshotId":"fake-1-g1-2","chunkCount":2,"lastEventSequence":2,"lastEventCursor":{"generation":"g1","sequence":2}}"#
            let liveEvent = #"{"type":"session_event","activeSessionId":"fake-1","event":{"type":"turn_end"},"meta":{"sequence":3,"cursor":{"generation":"g1","sequence":3}}}"#
            let lines: [String]
            switch earlySnapshotTerminal {
            case .end:
                lines = chunks + [end, response]
            case .failed:
                lines = [#"{"type":"session_snapshot_failed","activeSessionId":"fake-1","snapshotId":"fake-1-g1-2","error":"fake snapshot failure"}"#, response]
            case nil:
                lines = [response] + chunks + [end, liveEvent]
            }
            // Coalesce frames into one write to exercise buffered JSONL splitting.
            writeAll(fd, lines.joined(separator: "\n") + "\n")
        case "prompt":
            writeAll(
                fd,
                #"{"type":"response","id":"\#(id)","command":"prompt","success":true,"data":{"queued":false}}"# + "\n"
            )
        case "kill":
            writeAll(
                fd,
                #"{"type":"response","id":"\#(id)","command":"kill","success":false,"error":"no such session"}"# + "\n"
            )
        case "create":
            writeAll(
                fd,
                #"{"type":"response","id":"\#(id)","command":"create","success":true,"data":{"activeSessionId":"fake-resumed"}}"# + "\n"
            )
        case "detach":
            writeAll(
                fd,
                #"{"type":"response","id":"\#(id)","command":"detach","success":true,"data":{}}"# + "\n"
            )
        default:
            writeAll(
                fd,
                #"{"type":"response","id":"\#(id)","command":"\#(type)","success":true,"data":{}}"# + "\n"
            )
        }
    }

}

@Test func daemonClientHandlesCoalescedChunkedSnapshotAndLiveEvents() async throws {
    let server = try FakeDaemonServer()
    defer { server.stop() }

    let lock = NSLock()
    var liveEvents: [(frame: DaemonEventFrame, phases: Set<AttachPhase>)] = []
    let metrics = DaemonRPCMetrics()
    let trace = AttachTrace(metrics: metrics, trigger: .selection, clock: .init())
    trace.end(.queueWait)

    let client = DaemonClient(socketPath: server.socketPath, clientId: "test-client", metrics: metrics)
    try client.connect(timeout: 5, trace: trace) { frame in
        if frame.type == "session_event" {
            let phases = Set(metrics.snapshot().attachDataPoints.map { $0.key.phase })
            lock.withLock { liveEvents.append((frame, phases)) }
        }
    }
    defer { client.disconnect() }

    // Server advertised v9, client supports v7 -> negotiated v7.
    #expect(client.negotiatedProtocolVersion == daemonProtocolVersion)

    let sessions = try await client.listSessions()
    #expect(sessions.count == 1)
    #expect(sessions.first?["sessionName"]?.stringValue == "bot-alpha")

    let snapshot = try await client.attach(activeSessionId: "fake-1", trace: trace)
    trace.end(.mainResume)
    trace.installed()
    #expect(snapshot.activeSessionId == "fake-1")
    #expect(snapshot.sessionFile == "/tmp/fake-1.jsonl")
    #expect(snapshot.chunkCount == 2)
    #expect(snapshot.messages.count == 2)
    #expect(snapshot.messages[0]["role"]?.stringValue == "user")
    #expect(snapshot.messages[1]["role"]?.stringValue == "assistant")
    #expect(snapshot.lastEventSequence == 2)

    // Live session_event that arrived in the same write as the snapshot must also be delivered.
    let deadline = Date().addingTimeInterval(2)
    while Date() < deadline {
        if lock.withLock({ !liveEvents.isEmpty }) { break }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    let received = lock.withLock { liveEvents }
    #expect(received.count == 1)
    #expect(received.first?.frame.sessionEventType == "turn_end")
    #expect(received.first?.frame.eventSequence == 3)
    // Both measurements exist on the reader, before any following live event.
    #expect(received.first?.phases.contains(.attachResponse) == true)
    #expect(received.first?.phases.contains(.snapshotStream) == true)
    let measurements = metrics.snapshot()
    for phase: AttachPhase in [.attachResponse, .snapshotStream, .mainResume, .total] {
        #expect(measurements.attachDataPoint(phase: phase, trigger: .selection, outcome: .ok)?.count == 1)
    }
    #expect(measurements.dataPoint(operation: .attach, phase: .rpc, outcome: .ok)?.count == 1)
    #expect(measurements.dataPoint(operation: .attach, phase: .attachSnapshot, outcome: .ok)?.count == 1)

    _ = try await client.prompt(activeSessionId: "fake-1", message: "Hello")
    let resumed = try await client.openSavedSession(sessionPath: "/tmp/fake-1.jsonl")
    #expect(resumed == "fake-resumed")

    do {
        try await client.kill(activeSessionId: "missing")
        Issue.record("expected daemonRefusal error")
    } catch let DaemonClient.ClientError.daemonRefusal(cmd, reason) {
        #expect(cmd == "kill")
        #expect(reason == "no such session")
    }

    try await client.detach(activeSessionId: "fake-1")

    // Verify envelopes used negotiated protocol version 7.
    let sent = server.commands()
    #expect(!sent.isEmpty)
    #expect(sent.allSatisfy { $0["protocol"]?["version"]?.intValue == 7 })
}

@Test(arguments: FakeDaemonServer.EarlySnapshotTerminal.allCases)
func daemonClientRecordsSnapshotTerminalBeforeAttachResponse(
    terminal: FakeDaemonServer.EarlySnapshotTerminal
) async throws {
    let server = try FakeDaemonServer(earlySnapshotTerminal: terminal)
    defer { server.stop() }

    let metrics = DaemonRPCMetrics()
    // Reader timestamps are unshifted. The offset makes a late trace.fail()
    // from the awaiting task distinguishable even if it runs immediately.
    let clock = ConversationTimingClock(now: { ContinuousClock.now + .seconds(1) }, after: { _, _ in })
    let trace = AttachTrace(metrics: metrics, trigger: .selection, clock: clock)
    trace.end(.queueWait)
    let client = DaemonClient(socketPath: server.socketPath, clientId: "test-client", metrics: metrics)
    try client.connect(timeout: 5)
    defer { client.disconnect() }

    let outcome: DaemonRPCMetrics.Outcome
    switch terminal {
    case .end:
        let snapshot = try await client.attach(activeSessionId: "fake-1", timeout: 5, trace: trace)
        #expect(snapshot.chunkCount == 2)
        #expect(snapshot.messages.count == 2)
        trace.end(.mainResume)
        outcome = .ok
    case .failed:
        do {
            _ = try await client.attach(activeSessionId: "fake-1", timeout: 5, trace: trace)
            Issue.record("expected snapshotFailed error")
        } catch let DaemonClient.ClientError.snapshotFailed(reason) {
            #expect(reason == "fake snapshot failure")
        }
        outcome = .snapshotFailed
    }

    let recorded = metrics.snapshot()
    // The reader processes lines in order, so the terminal is already buffered
    // when the response identifies its stream. Both phase boundaries are at
    // that same reader timestamp, not the later task resume.
    let stream = recorded.attachDataPoint(phase: .snapshotStream, trigger: .selection, outcome: outcome)
    #expect(stream?.count == 1)
    #expect(stream?.sumSeconds == 0)
    if terminal == .end {
        #expect(recorded.attachDataPoint(phase: .mainResume, trigger: .selection, outcome: .ok)?.count == 1)
    }
}

@Test func rawRequestDoesNotWriteAfterDisconnectBetweenRegisterAndWrite() async throws {
    let server = try FakeDaemonServer()
    defer { server.stop() }

    let metrics = DaemonRPCMetrics()
    let attemptedWrites = OSAllocatedUnfairLock(initialState: 0)
    let client = DaemonClient(socketPath: server.socketPath, clientId: "test-client", metrics: metrics) { _, _, length in
        // Model a recycled descriptor that accepts the write. Using the real fd
        // number here could overwrite another parallel test's socket.
        attemptedWrites.withLock { $0 += 1 }
        return length
    }
    try client.connect(timeout: 5)
    defer { client.disconnect() }

    let disconnectOnNextRead = OSAllocatedUnfairLock(initialState: false)
    let trace = AttachTrace(metrics: metrics, trigger: .selection, clock: .init(now: {
        let shouldDisconnect = disconnectOnNextRead.withLock { armed in
            defer { armed = false }
            return armed
        }
        if shouldDisconnect {
            Thread.detachNewThread { client.disconnect() }
            // disconnect shuts down the socket before it needs the trace lock
            // held here. Wait for peer EOF, not for disconnect to return.
            // Allow for hosted CI stalls; this is only a hang guard.
            #expect(server.waitForServeExit(timeout: 55))
        }
        return .now
    }, after: { _, _ in }))

    // The next clock read starts .attachResponse inside rawRequest, after
    // registration and before the write.
    disconnectOnNextRead.withLock { $0 = true }
    do {
        _ = try await client.attach(activeSessionId: "fake-1", timeout: 5, trace: trace)
        Issue.record("expected connectionClosed error")
    } catch DaemonClient.ClientError.connectionClosed {
        // This also distinguishes a write suppressed before the syscall from
        // a request rejected at registration or closed while awaiting a reply.
        #expect(metrics.snapshot().dataPoint(operation: .attach, phase: .rpc, outcome: .writeFailed)?.count == 1)
    }
    #expect(attemptedWrites.withLock { $0 } == 0)
    #expect(server.commands().isEmpty)
}

private final class ReaderDisconnectProbe: @unchecked Sendable {
    struct Read {
        let fd: Int32
        let before: ino_t?
        let after: ino_t?
        let result: Int
    }

    private struct State {
        weak var client: DaemonClient?
        var read: Read?
        var waiter: CheckedContinuation<Void, Never>?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func arm(_ client: DaemonClient) {
        state.withLock { $0.client = client }
    }

    func read(fd: Int32, buffer: UnsafeMutableRawPointer, count: Int) -> Int {
        let client = state.withLock { state in
            defer { state.client = nil }
            return state.client
        }
        guard let client else { return Darwin.read(fd, buffer, count) }
        let before = socketInode(fd)
        client.disconnect()
        let after = socketInode(fd)
        let result = Darwin.read(fd, buffer, count)
        let waiter: CheckedContinuation<Void, Never>? = state.withLock { state in
            state.read = Read(fd: fd, before: before, after: after, result: result)
            let waiter = state.waiter
            state.waiter = nil
            return waiter
        }
        // Resume outside the lock: a resumption body must never re-enter it.
        waiter?.resume()
        return result
    }

    var observation: Read? { state.withLock { $0.read } }

    /// Deterministic completion signal for "the hook's read has run" (#527):
    /// the hooked read is the event itself, so a parked continuation replaces
    /// the old sleep-past-deadline poll. No wall-clock deadline — hosted
    /// scheduling starvation cannot expire it (the waitForOpen (#510) / #523
    /// latch idiom).
    func waitForHookRead() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyRead = state.withLock { state in
                if state.read == nil {
                    state.waiter = continuation
                    return false
                }
                return true
            }
            if alreadyRead { continuation.resume(returning: ()) }
        }
    }
}

private func socketInode(_ fd: Int32) -> ino_t? {
    var status = stat()
    guard fstat(fd, &status) == 0 else { return nil }
    return status.st_ino
}

@Test func readerKeepsItsSocketWhenDisconnectRunsBeforeTheRead() async throws {
    let server = try FakeDaemonServer()
    defer { server.stop() }
    let probe = ReaderDisconnectProbe()
    let client = DaemonClient(
        socketPath: server.socketPath, clientId: "test-client", metrics: nil,
        socketWrite: Darwin.write, socketRead: probe.read
    )
    // Stall guards, not timing budgets (#527): hosted scheduling starvation
    // can expire short round-trip bounds, so both get the #523 55 s tier.
    try client.connect(timeout: 55)
    defer { client.disconnect() }

    // The hook runs after poll, immediately before the reader would use the fd.
    probe.arm(client)
    do {
        _ = try await client.listSessions(timeout: 55)
        Issue.record("expected connectionClosed error")
        // Fail fast instead of parking on the latch below: a request that
        // succeeded means the hooked read never ran (final-review finding).
        return
    } catch DaemonClient.ClientError.connectionClosed {}

    // Latched, not polled (#527): the wait ends exactly when the reader
    // thread runs the hook, with no deadline for hosted scheduling
    // starvation to expire.
    await probe.waitForHookRead()
    let read = try #require(probe.observation)
    let inode = try #require(read.before)
    #expect(read.after == inode)
    #expect(read.result == 0)

    // Stall guard, not a timing budget (#527): the reader thread releases its
    // duplicate fd in a bare defer with no observable hook, so polling the
    // inode is the only witness. 55 s absorbs the hosted starvation tier and
    // fails only on a true fd leak (the #507/#519 treatment).
    let closeDeadline = ContinuousClock.now + .seconds(55)
    while socketInode(read.fd) == inode && ContinuousClock.now < closeDeadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(socketInode(read.fd) != inode)
}

private final class WrongProtocolDaemon: FakeSocketDaemon, @unchecked Sendable {
    override func helloLine() -> String {
        #"{"type":"daemon_hello","protocol":{"name":"fake.daemon","version":9}}"# + "\n"
    }
}

@Test func failedHandshakeClosesTheReaderDescriptor() throws {
    let server = try WrongProtocolDaemon(pathPrefix: "pf-wrong-proto")
    defer { server.stop() }
    let descriptor = OSAllocatedUnfairLock(initialState: Optional<(fd: Int32, inode: ino_t)>.none)
    let client = DaemonClient(
        socketPath: server.socketPath, clientId: "test-client", metrics: nil,
        socketWrite: Darwin.write, socketRead: { fd, buffer, count in
            if let inode = socketInode(fd) { descriptor.withLock { $0 = (fd, inode) } }
            return Darwin.read(fd, buffer, count)
        }
    )
    do {
        try client.connect(timeout: 5)
        Issue.record("expected unknownProtocol error")
    } catch let DaemonClient.ClientError.unknownProtocol(name) {
        #expect(name == "fake.daemon")
    }
    let read = try #require(descriptor.withLock { $0 })
    #expect(socketInode(read.fd) != read.inode)
}

@Test func clientRefusesASecondConnectAfterDisconnect() async throws {
    // One connect per instance: reconnecting a disconnected client could
    // leave two reader threads on one socket stealing frames from each other.
    let server = try FakeDaemonServer()
    defer { server.stop() }

    let client = DaemonClient(socketPath: server.socketPath, clientId: "test-client")
    try client.connect(timeout: 5)
    _ = try await client.listSessions()
    client.disconnect()

    do {
        try client.connect(timeout: 5)
        Issue.record("expected reusedClient error")
    } catch let error as DaemonClient.ClientError {
        guard case .reusedClient = error else {
            Issue.record("unexpected error: \(error)")
            return
        }
    } catch {
        Issue.record("unexpected error: \(error)")
    }

    // A failed handshake leaves no reader thread, so the same instance may
    // attempt a fresh connect (the guard must not fire): it fails with
    // handshakeTimeout again, not reusedClient.
    let silent = try SilentDaemon()
    defer { silent.stop() }
    let failed = DaemonClient(socketPath: silent.socketPath, clientId: "test-client")
    for _ in 0..<2 {
        do {
            try failed.connect(timeout: 0.3)
            Issue.record("expected handshakeTimeout error")
        } catch let error as DaemonClient.ClientError {
            guard case .handshakeTimeout = error else {
                Issue.record("unexpected error: \(error)")
                return
            }
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }
}

/// A fake daemon that accepts a connection but never greets, so the client's
/// handshake times out. (Subclassed separately per connect because
/// `FakeSocketDaemon` accepts one client for its whole lifetime.)
final class SilentDaemon: FakeSocketDaemon, @unchecked Sendable {
    init() throws {
        try super.init(pathPrefix: "pf-silent")
    }

    override func helloLine() -> String { "" }
}

/// A fake daemon that greets, then stalls before reading anything, so
/// concurrent client writes block on the full socket buffer mid-message —
/// the reviewer's interleaving repro for #60. It answers only lines that
/// parse as complete `prompt` envelopes; interleaved bytes corrupt a line,
/// its envelope never parses, and the waiting request times out.
final class StalledReadDaemon: FakeSocketDaemon, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [JSONValue] = []

    init() throws {
        try super.init(pathPrefix: "pf-stall")
    }

    override func afterGreeting(fd: Int32) {
        // Long enough for two concurrent prompts to reach their writes and
        // fill the socket buffer, short enough to keep the test fast.
        Thread.sleep(forTimeInterval: 0.5)
    }

    override func handle(line: String, fd: Int32) {
        guard let data = line.data(using: .utf8),
            let envelope = try? JSONDecoder().decode(JSONValue.self, from: data),
            let id = envelope["id"]?.stringValue,
            envelope["command"]?["type"]?.stringValue == "prompt",
            let message = envelope["command"]?["message"]?.stringValue,
            !message.isEmpty
        else { return }
        lock.withLock { recorded.append(envelope) }
        writeAll(fd, #"{"type":"response","id":"\#(id)","command":"prompt","success":true,"data":{"queued":false}}"# + "\n")
    }

    func envelopes() -> [JSONValue] {
        lock.withLock { recorded }
    }
}

@Test func concurrentRequestsOnOneClientDoNotInterleaveWrites() async throws {
    // Regression test for #60: `writeAll` used to run outside any serial
    // queue, so two concurrent requests on one client interleaved bytes on
    // the socket and corrupted both JSONL lines. Writes now go through a
    // dedicated serial write queue, so each frame is written whole.
    let server = try StalledReadDaemon()
    defer { server.stop() }

    let client = DaemonClient(socketPath: server.socketPath, clientId: "test-client")
    try client.connect(timeout: 5)
    defer { client.disconnect() }

    // ~300 KB messages, far over the socket's send buffer, so each frame
    // needs many write() calls; any interleaving corrupts both lines and
    // both prompts below throw (no parseable envelope, no response).
    let filler = String(repeating: "a", count: 300_000)
    async let first = try await client.prompt(
        activeSessionId: "fake-1", message: "first-\(filler)", timeout: 10)
    async let second = try await client.prompt(
        activeSessionId: "fake-1", message: "second-\(filler)", timeout: 10)
    _ = try await (first, second)

    let messages = server.envelopes().compactMap { $0["command"]?["message"]?.stringValue }
    #expect(messages.count == 2)
    #expect(messages.contains { $0.hasPrefix("first-") && $0.count == 300_006 })
    #expect(messages.contains { $0.hasPrefix("second-") && $0.count == 300_007 })
}

/// A fake daemon that completes the handshake and then stalls for the rest
/// of the test without reading, so a client write big enough to fill the
/// socket buffer blocks inside `writeAll` — the hung-peer repro: the polite
/// `detach` must stay bounded instead of joining the blocked write queue.
final class HungPeerDaemon: FakeSocketDaemon, @unchecked Sendable {
    init() throws {
        try super.init(pathPrefix: "pf-hung")
    }

    override func afterGreeting(fd: Int32) {
        // Long enough to cover the whole test; the client's corrective
        // disconnect() is what ends the blocked write, not this sleep.
        Thread.sleep(forTimeInterval: 20)
    }
}

@Test(.timeLimit(.minutes(1)))
func detachStaysBoundedWhileAHungPeerStallsAnEarlierWrite() async throws {
    // Regression test for #479: `rawRequest` submits every frame through a
    // `writeQueue.sync` write, so `detach()` joined the serial write queue
    // behind a write already blocked on a hung peer's full socket buffer and
    // never reached its own response timeout — the caller's corrective
    // `disconnect()` could not run. `detach` now submits without joining the
    // queue, so it stays bounded and the disconnect unblocks the stuck write.
    let server = try HungPeerDaemon()
    defer { server.stop() }

    let client = DaemonClient(socketPath: server.socketPath, clientId: "test-client")
    try client.connect(timeout: 5)

    // A ~2 MB prompt frame, far beyond the socket buffer: its write blocks on
    // the peer that stopped reading after the handshake, occupying the
    // serial write queue.
    let filler = String(repeating: "a", count: 2_000_000)
    let stuck = Task.detached {
        try await client.prompt(activeSessionId: "fake-1", message: filler, timeout: 30)
    }
    // Let the stuck write reach the blocked write(2) before detaching.
    try await Task.sleep(nanoseconds: 300_000_000)

    let clock = ContinuousClock()
    let started = clock.now
    do {
        try await client.detach(activeSessionId: "fake-1", timeout: 0.5)
        Issue.record("expected requestTimeout — the hung peer never replies")
    } catch let error as DaemonClient.ClientError {
        guard case .requestTimeout = error else {
            Issue.record("unexpected error: \(error)")
            return
        }
    }
    // Bounded well beyond the 0.5 s request timeout for hosted-runner stalls,
    // but far below the unbounded join the old code performed.
    #expect(clock.now - started < .seconds(3))

    // The corrective close, as DaemonAttachedHandle.detach() performs it:
    // shutting the socket down unblocks the stuck write.
    client.disconnect()
    do {
        _ = try await client.rawRequest(.listSavedSessions, timeout: 1)
        Issue.record("expected connectionClosed after disconnect")
    } catch DaemonClient.ClientError.connectionClosed {
    } catch let error as DaemonClient.ClientError {
        Issue.record("unexpected error: \(error)")
    }

    // The stuck request's write failed on the shut-down socket, so its task
    // throws instead of hanging forever.
    do {
        _ = try await stuck.value
        Issue.record("expected the stuck request to fail once the socket closes")
    } catch DaemonClient.ClientError.connectionClosed {
    } catch let error as DaemonClient.ClientError {
        Issue.record("unexpected error: \(error)")
    }
}

/// A fake daemon that records every command it receives but never answers,
/// so an in-flight RPC stays pending until its own timeout or the caller's
/// cancellation — the cancelled-attach repro: the failure path's polite
/// `detach` must still reach the daemon.
final class NoReplyDaemon: FakeSocketDaemon, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedCommands: [JSONValue] = []

    init() throws {
        try super.init(pathPrefix: "pf-noreply")
    }

    override func helloLine() -> String {
        #"{"type":"daemon_hello","protocol":{"name":"prime-agent.daemon","version":9},"serverCapabilities":["chunked_snapshot"]}"# + "\n"
    }

    func commands() -> [JSONValue] {
        lock.withLock { recordedCommands }
    }

    override func handle(line: String, fd: Int32) {
        guard let data = line.data(using: .utf8),
            let envelope = try? JSONDecoder().decode(JSONValue.self, from: data),
            envelope["id"]?.stringValue != nil,
            envelope["command"]?["type"]?.stringValue != nil
        else { return }
        lock.withLock { recordedCommands.append(envelope) }
    }
}

@Test func cancelledAttachStillSendsPoliteDetach() async throws {
    // Regression test for the #479 follow-up: `detach` submits its frame
    // asynchronously instead of joining the write queue, but its wait used
    // the caller's cancellation — a cancelled attach threw out of the wait
    // at once, and the failure path's corrective `disconnect()` set closed
    // before the queued frame ran, so the daemon never received the polite
    // detach and kept routing the attach. The wait must outlive the caller's
    // cancellation while staying bounded by its own timeout.
    func runOnce() async throws -> Bool {
        let server = try NoReplyDaemon()
        defer { server.stop() }

        let attacher: any SessionAttacher = DaemonSessionAttacher(socketPath: server.socketPath)
        let attachTask = Task {
            try await attacher.attach(
                activeSessionId: "fake-1",
                resumeCursor: nil,
                trace: nil,
                onEvent: { _ in },
                onDisconnect: {}
            )
        }

        // Wait until the attach is genuinely in flight: the daemon has read
        // the attach command (it never answers, so the RPC stays pending).
        let clock = ContinuousClock()
        let attachDeadline = clock.now + .seconds(10)
        func receivedAttach() -> Bool {
            server.commands().contains { $0["command"]?["type"]?.stringValue == "attach" }
        }
        while !receivedAttach() && clock.now < attachDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try #require(receivedAttach(), "attach command must reach the daemon")

        // A row switch cancels the in-flight attach; the failure path then
        // performs the bounded polite detach from this cancelled task.
        attachTask.cancel()
        _ = try? await attachTask.value

        // The daemon receives the polite detach before the socket closes.
        let detachDeadline = clock.now + .seconds(5)
        func receivedDetach() -> Bool {
            server.commands().contains { $0["command"]?["type"]?.stringValue == "detach" }
        }
        while !receivedDetach() && clock.now < detachDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return receivedDetach()
    }

    // A single run can pass on broken code when cancellation lands late
    // enough; the repeated scenario pins the regression.
    for _ in 0..<5 {
        try #require(await runOnce(), "the cancelled attach must still send the polite detach")
    }
}

@Test func daemonAttachedHandleDetachBlockingFlushesDetachOverSocket() async throws {
    // The quit path (#170): `DaemonAttachedHandle.detachBlocking` must send
    // the polite `detach` command over the socket and close cleanly, bounded
    // by its timeout — no scheduled Task that never runs before exit.
    let server = try FakeDaemonServer()
    defer { server.stop() }

    let metrics = DaemonRPCMetrics()
    let trace = AttachTrace(metrics: metrics, trigger: .selection, clock: .init())
    let attacher: any SessionAttacher = DaemonSessionAttacher(socketPath: server.socketPath, metrics: metrics)
    let result = try await attacher.attach(
        activeSessionId: "fake-1",
        resumeCursor: nil,
        trace: trace,
        onEvent: { _ in },
        onDisconnect: {}
    )
    let measurements = metrics.snapshot()
    #expect(measurements.attachDataPoint(phase: .queueWait, trigger: .selection, outcome: .ok)?.count == 1)
    #expect(measurements.attachDataPoint(phase: .hello, trigger: .selection, round: .first, outcome: .ok)?.count == 1)
    #expect(measurements.attachDataPoint(phase: .snapshotStream, trigger: .selection, outcome: .ok)?.count == 1)
    result.handle.startDeliveringEvents()

    let hangGuard: TimeInterval = 30
    func detachSessionIDs() -> [String?] {
        server.commands().filter {
            $0["command"]?["type"]?.stringValue == "detach"
        }.map { $0["command"]?["activeSessionId"]?.stringValue }
    }

    // Match the quit path: a Task queued on the main actor cannot run before
    // these synchronous checks, even on a fast runner.
    try await MainActor.run {
        result.handle.detachBlocking(timeout: hangGuard)
        // The fake daemon records the command before replying. Check that
        // the RPC has processed the reply when the call returns.
        let acknowledged = metrics.snapshot().dataPoint(operation: .detach, phase: .rpc, outcome: .ok)?.count
        try #require(acknowledged == 1, "detach must receive the daemon reply before returning")
        #expect(detachSessionIDs() == ["fake-1"])

        result.handle.detachBlocking(timeout: hangGuard)
    }

    // Drain the peer before ruling out a second command still in the socket.
    try #require(server.waitForServeExit(timeout: hangGuard), "detach must close the socket")
    #expect(detachSessionIDs() == ["fake-1"])
}

@Test func discoveryReadsFakeCliStatusReport() throws {
    let fixtureCLI = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // FleetCoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // repo root
        .appendingPathComponent("Fixtures/fake-cli/prime-agent")
        .path
    let path = try DaemonDiscovery.socketPath(cliPath: fixtureCLI)
    #expect(path == "/tmp/fake-prime-agent.sock")
}
