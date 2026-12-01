import Foundation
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
    private let lock = NSLock()
    private var recordedCommands: [JSONValue] = []

    init() throws {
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
            // Deliberately coalesce response + begin + 2 chunks + end + live event
            // into ONE write() call to verify buffered JSONL line splitting.
            let combined = [
                #"{"type":"response","id":"\#(id)","command":"attach","success":true,"data":{"activeSessionId":"fake-1","snapshot":{"state":{"sessionFile":"/tmp/fake-1.jsonl"},"messages":[]},"snapshotStream":{"id":"fake-1-g1-2","messageCount":2,"targetChunkBytes":524288},"lastEventSequence":2,"lastEventCursor":{"generation":"g1","sequence":2}}}"#,
                #"{"type":"session_snapshot_begin","activeSessionId":"fake-1","snapshotId":"fake-1-g1-2","snapshot":{"state":{"sessionFile":"/tmp/fake-1.jsonl"}},"messageCount":2}"#,
                #"{"type":"session_snapshot_chunk","activeSessionId":"fake-1","snapshotId":"fake-1-g1-2","index":0,"messages":[{"role":"user","content":"Hello from a fake bot."}]}"#,
                #"{"type":"session_snapshot_chunk","activeSessionId":"fake-1","snapshotId":"fake-1-g1-2","index":1,"messages":[{"role":"assistant","content":[{"type":"text","text":"OK"}]}]}"#,
                #"{"type":"session_snapshot_end","activeSessionId":"fake-1","snapshotId":"fake-1-g1-2","chunkCount":2,"lastEventSequence":2,"lastEventCursor":{"generation":"g1","sequence":2}}"#,
                #"{"type":"session_event","activeSessionId":"fake-1","event":{"type":"turn_end"},"meta":{"sequence":3,"cursor":{"generation":"g1","sequence":3}}}"#,
            ].joined(separator: "\n") + "\n"
            writeAll(fd, combined)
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
    var liveEvents: [DaemonEventFrame] = []

    let client = DaemonClient(socketPath: server.socketPath, clientId: "test-client")
    try client.connect(timeout: 5) { frame in
        if frame.type == "session_event" {
            lock.withLock { liveEvents.append(frame) }
        }
    }
    defer { client.disconnect() }

    // Server advertised v9, client supports v7 -> negotiated v7.
    #expect(client.negotiatedProtocolVersion == daemonProtocolVersion)

    let sessions = try await client.listSessions()
    #expect(sessions.count == 1)
    #expect(sessions.first?["sessionName"]?.stringValue == "bot-alpha")

    let snapshot = try await client.attach(activeSessionId: "fake-1")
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
    #expect(received.first?.sessionEventType == "turn_end")
    #expect(received.first?.eventSequence == 3)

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
