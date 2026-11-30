import Foundation
import Testing
@testable import FleetCore

// Roster rules from requirements/product.md P2, P4 and architecture.md A2, A4.

private func tempDir() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("prime-fleet-roster-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeFleetFile(_ dir: URL, _ json: String) -> URL {
    let url = dir.appendingPathComponent("fleet/fleet.json")
    try! FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data(json.utf8).write(to: url)
    return url
}

private func fleetJSON(_ bots: String) -> String {
    "{\"version\": 1, \"bots\": [\(bots)]}"
}

private func date(_ s: String) -> Date {
    RosterDates.parse(s)!
}

/// A `SessionLister` the tests control; never talks to a real daemon.
private final class FakeLister: SessionLister, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [DaemonSessionInfo]
    private var error: Error?
    private(set) var calls = 0

    init(sessions: [DaemonSessionInfo] = [], error: Error? = nil) {
        self.sessions = sessions
        self.error = error
    }

    func setSessions(_ sessions: [DaemonSessionInfo]) {
        lock.withLock { self.sessions = sessions }
    }

    func setError(_ error: Error?) {
        lock.withLock { self.error = error }
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        try lock.withLock {
            calls += 1
            if let error { throw error }
            return sessions
        }
    }
}

// MARK: - fleet.json loading

@Test func missingFleetFileLoadsAsEmptyFleet() throws {
    let file = FleetFile(url: tempDir().appendingPathComponent("fleet/fleet.json"))
    #expect(try file.load().isEmpty)
}

@Test func fleetFileParsesEntriesAndSkipsIncompleteOnes() throws {
    let dir = tempDir()
    let url = writeFleetFile(dir, fleetJSON(#"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active",
         "previousNames": ["bot-alpha-old"], "previousSessionIds": ["fake-session-alpha-old"]},
        {"name": "bot-retired", "sessionId": "fake-session-retired", "status": "retired"},
        {"sessionId": "fake-session-anonymous", "status": "active"}
    """#))
    let entries = try FleetFile(url: url).load()
    #expect(entries.map(\.name) == ["bot-alpha", "bot-retired"])
    #expect(entries[0].isActive)
    #expect(entries[0].previousNames == ["bot-alpha-old"])
    #expect(entries[0].previousSessionIds == ["fake-session-alpha-old"])
    #expect(!entries[1].isActive)
}

@Test func corruptFleetFileThrowsUnreadable() throws {
    let dir = tempDir()
    let url = dir.appendingPathComponent("fleet/fleet.json")
    try! FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data("not json".utf8).write(to: url)
    #expect(throws: FleetFileError.self) { try FleetFile(url: url).load() }
}

// MARK: - merge

@Test func mergeShowsOnlyActiveBots() {
    let entries = [
        FleetEntry(name: "bot-alpha", sessionId: "fake-session-alpha", status: "active"),
        FleetEntry(name: "bot-retired", sessionId: "fake-session-retired", status: "retired"),
    ]
    let (bots, _) = mergeRoster(entries: entries, sessions: [])
    #expect(bots.map(\.name) == ["bot-alpha"])
}

@Test func mergeMarksOnlineWorkingAndOfflineBots() {
    let entries = [
        FleetEntry(name: "bot-alpha", sessionId: "fake-session-alpha", status: "active"),
        FleetEntry(name: "bot-beta", sessionId: "fake-session-beta", status: "active"),
    ]
    let sessions = [
        DaemonSessionInfo(
            activeSessionId: "fake-live-1",
            sessionId: "fake-session-alpha",
            activity: "working",
            lastActivityAt: date("2026-01-02T03:04:05.678Z")
        ),
        DaemonSessionInfo(
            activeSessionId: "fake-live-2",
            sessionId: "fake-session-beta",
            activity: "idle",
            lastActivityAt: date("2026-01-02T03:04:05Z")
        ),
    ]
    var mtimeBySession: [String: Date] = ["fake-session-beta": date("2026-01-01T00:00:00Z")]
    let (bots, _) = mergeRoster(
        entries: entries, sessions: sessions,
        offlineLastActivity: { mtimeBySession[$0] }
    )

    let alpha = bots[0]
    #expect(alpha.isOnline)
    #expect(alpha.isWorking)
    #expect(alpha.activeSessionId == "fake-live-1")
    #expect(alpha.lastActivityAt == date("2026-01-02T03:04:05.678Z"))

    let beta = bots[1]
    #expect(beta.isOnline)
    #expect(!beta.isWorking)
    #expect(beta.lastActivityAt == date("2026-01-02T03:04:05Z"))

    // An entry absent from the daemon list is offline, with the fallback
    // activity time (the transcript file mtime in production).
    mtimeBySession.removeValue(forKey: "fake-session-beta")
    let (bots2, _) = mergeRoster(
        entries: entries, sessions: [],
        offlineLastActivity: { mtimeBySession[$0] }
    )
    let offlineBeta = bots2[1]
    #expect(!offlineBeta.isOnline)
    #expect(!offlineBeta.isWorking)
    #expect(offlineBeta.activeSessionId == nil)
    #expect(offlineBeta.lastActivityAt == nil)
    #expect(bots2[0].lastActivityAt == nil)
}

@Test func mergeMatchesSessionListedByActiveSessionIdOnly() {
    // Some list shapes (the fake CLI fixture) carry only one id.
    let entries = [FleetEntry(name: "bot-alpha", sessionId: "fake-session-alpha", status: "active")]
    let sessions = [DaemonSessionInfo(activeSessionId: "fake-session-alpha", activity: "idle")]
    let (bots, _) = mergeRoster(entries: entries, sessions: sessions)
    #expect(bots[0].isOnline)
    #expect(bots[0].activeSessionId == "fake-session-alpha")
}

@Test func mergeProducesRenamesFromPreviousNames() {
    let entries = [
        FleetEntry(name: "bot-gamma", sessionId: "fake-session-gamma", status: "active",
                   previousNames: ["bot-gamma-old", "bot-gamma-older"]),
    ]
    let (_, renames) = mergeRoster(entries: entries, sessions: [])
    #expect(renames == [
        Rename(from: "bot-gamma-old", to: "bot-gamma"),
        Rename(from: "bot-gamma-older", to: "bot-gamma"),
    ])
}

// MARK: - RosterService

@Test func serviceMergesFleetFileWithSessionList() async throws {
    let dir = tempDir()
    let url = writeFleetFile(dir, fleetJSON(#"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"}
    """#))
    let lister = FakeLister(sessions: [
        DaemonSessionInfo(activeSessionId: "fake-live-1", sessionId: "fake-session-alpha",
                          activity: "working", lastActivityAt: date("2026-01-02T00:00:00Z")),
    ])
    let service = RosterService(fleetFile: FleetFile(url: url), lister: lister)

    let snapshot = await service.refresh()
    #expect(snapshot.failure == nil)
    #expect(snapshot.bots.count == 2)
    #expect(snapshot.bots[0].isOnline)
    #expect(snapshot.bots[0].isWorking)
    #expect(!snapshot.bots[1].isOnline)
}

@Test func rebirthUpdatesSessionIdUnderSameName() async throws {
    let dir = tempDir()
    var url = writeFleetFile(dir, fleetJSON(#"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha-old", "status": "active"}
    """#))
    let lister = FakeLister(sessions: [])
    let service = RosterService(fleetFile: FleetFile(url: url), lister: lister)

    var snapshot = await service.refresh()
    #expect(snapshot.bots.map(\.name) == ["bot-alpha"])
    #expect(snapshot.bots[0].sessionId == "fake-session-alpha-old")
    #expect(!snapshot.bots[0].isOnline)

    // Rebirth: fleet.json keeps the name, gains a new session id that is now
    // live in the daemon.
    url = writeFleetFile(dir, fleetJSON(#"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active",
         "previousSessionIds": ["fake-session-alpha-old"]}
    """#))
    lister.setSessions([
        DaemonSessionInfo(activeSessionId: "fake-live-1", sessionId: "fake-session-alpha",
                          activity: "idle", lastActivityAt: date("2026-01-02T00:00:00Z")),
    ])

    snapshot = await service.refresh()
    #expect(snapshot.bots.map(\.name) == ["bot-alpha"])
    #expect(snapshot.bots[0].sessionId == "fake-session-alpha")
    #expect(snapshot.bots[0].isOnline)
    #expect(snapshot.bots[0].activeSessionId == "fake-live-1")
}

@Test func daemonErrorKeepsLastGoodBotsAndSetsFailure() async throws {
    let dir = tempDir()
    let url = writeFleetFile(dir, fleetJSON(#"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"}
    """#))
    let lister = FakeLister(sessions: [
        DaemonSessionInfo(activeSessionId: "fake-live-1", sessionId: "fake-session-alpha",
                          activity: "idle", lastActivityAt: date("2026-01-02T00:00:00Z")),
    ])
    let service = RosterService(fleetFile: FleetFile(url: url), lister: lister)

    var snapshot = await service.refresh()
    #expect(snapshot.bots[0].isOnline)
    let goodBots = snapshot.bots

    lister.setError(DaemonClient.ClientError.connectFailed("/tmp/fake-prime-agent.sock"))
    snapshot = await service.refresh()
    #expect(snapshot.failure == .daemonUnreachable("failed to connect to the Prime Agent daemon socket /tmp/fake-prime-agent.sock"))
    #expect(snapshot.bots == goodBots)

    // Recovery returns to a clean snapshot.
    lister.setError(nil)
    snapshot = await service.refresh()
    #expect(snapshot.failure == nil)
    #expect(snapshot.bots == goodBots)
}

@Test func corruptFleetFileKeepsLastGoodBotsAndSetsFailure() async throws {
    let dir = tempDir()
    let url = writeFleetFile(dir, fleetJSON(#"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"}
    """#))
    let service = RosterService(
        fleetFile: FleetFile(url: url),
        lister: FakeLister(sessions: [])
    )
    let first = await service.refresh()
    #expect(first.bots.count == 1)

    try! Data("garbage".utf8).write(to: url)
    let second = await service.refresh()
    #expect(second.failure != nil)
    #expect(second.bots == first.bots)
}

@Test func offlineActivityFallsBackToTranscriptFileMtime() async throws {
    let dir = tempDir()
    let url = writeFleetFile(dir, fleetJSON(#"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"}
    """#))
    let transcript = AgentPaths.transcriptURL(sessionId: "fake-session-alpha", agentDirectory: dir)
    try! FileManager.default.createDirectory(
        at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data("[]".utf8).write(to: transcript)
    let mtime = date("2026-01-05T12:00:00Z")
    try! FileManager.default.setAttributes(
        [.modificationDate: mtime], ofItemAtPath: transcript.path)

    let service = RosterService(
        fleetFile: FleetFile(url: url),
        lister: FakeLister(sessions: []),
        offlineLastActivity: { sessionId in
            let file = AgentPaths.transcriptURL(sessionId: sessionId, agentDirectory: dir)
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey])
            return values?.contentModificationDate
        }
    )
    let snapshot = await service.refresh()
    #expect(snapshot.bots[0].lastActivityAt == mtime)
}
