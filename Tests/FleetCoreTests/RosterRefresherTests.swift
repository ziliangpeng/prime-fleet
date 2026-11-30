import Foundation
import Testing
@testable import FleetCore

#if canImport(Darwin)
import Darwin
#endif

// The periodic refresh driver (P2) and the production session lister.
// All daemon interaction goes through fakes; no real daemon is contacted.

private final class UpdateRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [RosterSnapshot] = []

    func record(_ snapshot: RosterSnapshot) {
        lock.withLock { snapshots.append(snapshot) }
    }

    var count: Int { lock.withLock { snapshots.count } }
    var all: [RosterSnapshot] { lock.withLock { snapshots } }

    func waitForCount(_ target: Int, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if count >= target { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return count >= target
    }
}

/// Counts refresh calls from @Sendable closures.
private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.withLock { count += 1 }
    }

    var value: Int { lock.withLock { count } }
}

@Test func refresherDeliversSnapshotsOnItsCadenceAndStops() async throws {
    let recorder = UpdateRecorder()
    let counter = CallCounter()
    let refresher = RosterRefresher(
        refresh: {
            counter.increment()
            return RosterSnapshot(bots: [], renames: [], fetchedAt: Date())
        },
        interval: { 0.05 },
        onUpdate: { recorder.record($0) }
    )

    refresher.start()
    // A second start must not start a second loop.
    refresher.start()

    guard await recorder.waitForCount(3, timeout: 5) else {
        Issue.record("expected at least 3 updates, got \(recorder.count)")
        return
    }
    refresher.stop()

    // After stop, an in-flight refresh may deliver once more, but no new
    // refresh may start.
    try await Task.sleep(nanoseconds: 300_000_000)
    let callsAfterStop = counter.value
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(counter.value == callsAfterStop)
}

@Test func refreshNowDeliversOutsideTheLoop() async throws {
    let recorder = UpdateRecorder()
    let refresher = RosterRefresher(
        refresh: { RosterSnapshot(bots: [], renames: [], fetchedAt: Date()) },
        interval: { 3600 },
        onUpdate: { recorder.record($0) }
    )
    let snapshot = await refresher.refreshNow()
    #expect(snapshot.failure == nil)
    #expect(recorder.count == 1)
    refresher.stop()
}

// MARK: - DaemonSessionLister against a fake daemon socket

/// A minimal fake daemon: hello, then a fixed `list` response.
private final class FakeListDaemon: @unchecked Sendable {
    let socketPath: String
    private let listenFD: Int32
    private let sessionsJSON: String

    init(sessionsJSON: String) throws {
        let shortId = UUID().uuidString.prefix(8)
        self.socketPath = "/tmp/pf-roster-\(shortId).sock"
        self.sessionsJSON = sessionsJSON
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "FakeListDaemon", code: 1) }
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
            throw NSError(domain: "FakeListDaemon", code: 2)
        }
        self.listenFD = fd

        let thread = Thread { [weak self] in self?.serve() }
        thread.name = "fake-list-daemon"
        thread.start()
    }

    deinit { stop() }

    func stop() {
        shutdown(listenFD, Int32(SHUT_RDWR))
        close(listenFD)
        unlink(socketPath)
    }

    private func serve() {
        let clientFD = accept(listenFD, nil, nil)
        guard clientFD >= 0 else { return }
        defer { close(clientFD) }
        send(
            clientFD,
            #"{"type":"daemon_hello","protocol":{"name":"prime-agent.daemon","version":7}}"# + "\n"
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
            envelope["command"]?["type"]?.stringValue == "list"
        else { return }
        send(
            fd,
            #"{"type":"response","id":"\#(id)","command":"list","success":true,"data":{"sessions":[\#(sessionsJSON)]}}"# + "\n"
        )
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

@Test func daemonSessionListerParsesSessionsFromTheSocket() async throws {
    // The sessions array must be one line: it is embedded inside a JSONL frame.
    let sessionsJSON = [
        #"{"activeSessionId": "fake-live-1", "sessionId": "fake-session-alpha", "sessionName": "bot-alpha", "lifecycle": "live", "activity": "working", "attachedClients": 2, "lastActivityAt": "2026-01-02T03:04:05.678Z"}"#,
        #"{"activeSessionId": "fake-live-2", "sessionName": "bot-beta", "lifecycle": "live", "activity": "idle", "lastActivityAt": "2026-01-02T03:04:05Z"}"#,
    ].joined(separator: ",")
    let daemon = try FakeListDaemon(sessionsJSON: sessionsJSON)
    defer { daemon.stop() }

    let lister = DaemonSessionLister(socketPath: daemon.socketPath)
    let sessions = try await lister.listSessions()

    #expect(sessions.count == 2)
    #expect(sessions[0].sessionId == "fake-session-alpha")
    #expect(sessions[0].activity == "working")
    #expect(sessions[0].attachedClients == 2)
    #expect(sessions[0].lastActivityAt == RosterDates.parse("2026-01-02T03:04:05.678Z"))
    #expect(sessions[1].sessionId == nil)
    #expect(sessions[1].lastActivityAt == RosterDates.parse("2026-01-02T03:04:05Z"))
}

@Test func daemonSessionListerReportsUnreachableSocket() async {
    // A path with no listener: discovery is skipped, connect must fail.
    let lister = DaemonSessionLister(socketPath: "/tmp/pf-roster-no-such-\(UUID().uuidString.prefix(8)).sock")
    do {
        _ = try await lister.listSessions()
        Issue.record("expected connectFailed error")
    } catch let error as DaemonClient.ClientError {
        guard case .connectFailed = error else {
            Issue.record("unexpected error: \(error)")
            return
        }
    } catch {
        Issue.record("unexpected error: \(error)")
    }
}
