import Foundation
import Testing
@testable import FleetCore

#if canImport(Darwin)
import Darwin
#endif

/// Minimal fake daemon on a temporary Unix domain socket to test `DaemonClient`
/// framing (including multiple JSONL lines coalesced into one write),
/// chunked snapshot assembly, live events, and refusals.
private final class FakeDaemonServer: @unchecked Sendable {
    let socketPath: String
    private let listenFD: Int32
    private var stopped = false
    private let lock = NSLock()
    private var recordedCommands: [JSONValue] = []

    init() throws {
        // Keep socket path short (Unix sockaddr_un sun_path limit is 104 bytes on macOS).
        let shortId = UUID().uuidString.prefix(8)
        self.socketPath = "/tmp/pf-test-\(shortId).sock"
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "FakeDaemon", code: 1) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
        }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 4) == 0 else {
            close(fd)
            throw NSError(domain: "FakeDaemon", code: 2)
        }
        self.listenFD = fd

        let thread = Thread { [weak self] in self?.serve() }
        thread.name = "fake-daemon-server"
        thread.start()
    }

    deinit { stop() }

    func stop() {
        lock.withLock {
            if stopped { return }
            stopped = true
        }
        shutdown(listenFD, Int32(SHUT_RDWR))
        close(listenFD)
        unlink(socketPath)
    }

    func commands() -> [JSONValue] {
        lock.withLock { recordedCommands }
    }

    private func serve() {
        let clientFD = accept(listenFD, nil, nil)
        guard clientFD >= 0 else { return }
        defer { close(clientFD) }

        send(
            clientFD,
            #"{"type":"daemon_hello","protocol":{"name":"prime-agent.daemon","version":9},"serverCapabilities":["chunked_snapshot"]}"# + "\n"
        )

        var buffer = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[..<nl], as: UTF8.self)
                buffer.removeSubrange(...nl)
                handleLine(line, fd: clientFD)
            }
            let n = read(clientFD, &chunk, chunk.count)
            guard n > 0 else { break }
            buffer.append(contentsOf: chunk[..<n])
        }
    }

    private func handleLine(_ line: String, fd: Int32) {
        guard let data = line.data(using: .utf8),
            let envelope = try? JSONDecoder().decode(JSONValue.self, from: data),
            let id = envelope["id"]?.stringValue,
            let cmd = envelope["command"],
            let type = cmd["type"]?.stringValue
        else { return }

        lock.withLock { recordedCommands.append(envelope) }

        switch type {
        case "list":
            send(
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
            send(fd, combined)
        case "prompt":
            send(
                fd,
                #"{"type":"response","id":"\#(id)","command":"prompt","success":true,"data":{"queued":false}}"# + "\n"
            )
        case "kill":
            send(
                fd,
                #"{"type":"response","id":"\#(id)","command":"kill","success":false,"error":"no such session"}"# + "\n"
            )
        case "create":
            send(
                fd,
                #"{"type":"response","id":"\#(id)","command":"create","success":true,"data":{"activeSessionId":"fake-resumed"}}"# + "\n"
            )
        case "detach":
            send(
                fd,
                #"{"type":"response","id":"\#(id)","command":"detach","success":true,"data":{}}"# + "\n"
            )
        default:
            send(
                fd,
                #"{"type":"response","id":"\#(id)","command":"\#(type)","success":true,"data":{}}"# + "\n"
            )
        }
    }

    private func send(_ fd: Int32, _ text: String) {
        let data = Data(text.utf8)
        data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            var offset = 0
            while offset < buf.count {
                let n = Darwin.write(fd, base.advanced(by: offset), buf.count - offset)
                if n <= 0 { return }
                offset += n
            }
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
