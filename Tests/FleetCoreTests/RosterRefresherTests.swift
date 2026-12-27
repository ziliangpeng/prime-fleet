import Foundation
import Testing
@testable import FleetCore

#if canImport(Darwin)
import Darwin
#endif

// The periodic refresh driver (requirements/system/roster.md) and the production session lister.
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

    // 55 s, not 30: the stalling CI runner tier can freeze the process
    // mid-run (an observed ~47 s stall on this suite, PR #417); the healthy
    // cadence here is 3 updates in ~0.15 s, so the bound is a stall guard,
    // sized just under the suite's one-minute per-test limits.
    guard await recorder.waitForCount(3, timeout: 55) else {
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

/// A minimal fake daemon: hello, then a fixed `list` response. Socket-server
/// lifecycle (unique path, accept-once, idempotent single-closer stop) comes
/// from `FakeSocketDaemon`.
final class FakeListDaemon: FakeSocketDaemon {
    private let sessionsJSON: String

    init(sessionsJSON: String) throws {
        self.sessionsJSON = sessionsJSON
        try super.init(pathPrefix: "pf-roster")
    }

    override func handle(line: String, fd: Int32) {
        guard let data = line.data(using: .utf8),
            let envelope = try? JSONDecoder().decode(JSONValue.self, from: data),
            let id = envelope["id"]?.stringValue,
            envelope["command"]?["type"]?.stringValue == "list"
        else { return }
        writeAll(
            fd,
            #"{"type":"response","id":"\#(id)","command":"list","success":true,"data":{"sessions":[\#(sessionsJSON)]}}"# + "\n"
        )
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

@Test(.timeLimit(.minutes(1))) func daemonSessionListerHandshakeHonorsItsOwnTimeout() async throws {
    // The lister is a one-shot connection per refresh: a daemon that accepts
    // but never greets must fail within `listTimeout`, not the 15 s timeout
    // the UI handshake uses.
    let silent = try SilentDaemon()
    defer { silent.stop() }

    let lister = DaemonSessionLister(socketPath: silent.socketPath, listTimeout: 0.5)
    let start = Date()
    do {
        _ = try await lister.listSessions()
        Issue.record("expected handshakeTimeout error")
    } catch let error as DaemonClient.ClientError {
        guard case .handshakeTimeout = error else {
            Issue.record("unexpected error: \(error)")
            return
        }
    } catch {
        Issue.record("unexpected error: \(error)")
    }
    // The wall bound is a hang guard only. The nightly slow CI runners do
    // not just schedule slowly — one tier stalls a test process mid-run:
    // an observed failure measured 47 s of wall for this same 0.5 s budget
    // (PR #417, run 52086468978), so any bound near that stall trips on a
    // healthy handshake. 55 s sits above the observed stall and just under
    // this test's one-minute time limit — the two together mean a real hang
    // fails, while a stall recovers. The semantic guarantee is the error
    // above plus the construction: the lister's handshake budget is
    // min(listTimeout, 15 s) (Roster.swift), so this path budgets the 0.5 s
    // here; the error alone cannot tell the two budgets apart if that
    // construction regresses, and this bound is the backstop that would
    // catch it on a runner slow enough to stretch the failure past it.
    #expect(Date().timeIntervalSince(start) < 55)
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

@Test func daemonSessionListerDefaultsToRequestTimeout() {
    let lister = DaemonSessionLister()
    #expect(lister.listTimeout == DaemonClient.requestTimeout)
    #expect(lister.listTimeout >= 30)
}
