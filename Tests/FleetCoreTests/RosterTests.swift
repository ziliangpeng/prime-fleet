import Foundation
import Testing
@testable import FleetCore

// Roster rules from requirements/system/roster.md.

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

@Test func unreadableFleetFileThrowsInsteadOfLoadingEmpty() throws {
    // A fleet.json that exists but cannot be read (permissions) is an error,
    // not an empty fleet: the caller keeps its last good roster (requirements/system/roster.md).
    let dir = tempDir()
    let url = dir.appendingPathComponent("fleet/fleet.json")
    try! FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! fleetJSON(#"{\"name\": \"bot-alpha\", \"sessionId\": \"fake-session-alpha\", \"status\": \"active\"}"#)
        .data(using: .utf8)!.write(to: url)
    try! FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)

    do {
        _ = try FleetFile(url: url).load()
        Issue.record("expected unreadable error")
    } catch let error as FleetFileError {
        #expect(String(describing: error).contains("unreadable"))
    }
}

@Test func mergeShowsOnlyActiveBots() {
    let entries = [
        FleetEntry(name: "bot-alpha", sessionId: "fake-session-alpha", status: "active"),
        FleetEntry(name: "bot-retired", sessionId: "fake-session-retired", status: "retired"),
    ]
    let (bots, _) = mergeRoster(entries: entries, sessions: [])
    #expect(bots.map(\.key) == ["bot-alpha"])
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
            hasLiveWorker: true,
            lastActivityAt: date("2026-01-02T03:04:05.678Z")
        ),
        DaemonSessionInfo(
            activeSessionId: "fake-live-2",
            sessionId: "fake-session-beta",
            activity: "idle",
            hasLiveWorker: true,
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
    let sessions = [
        DaemonSessionInfo(
            activeSessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true
        )
    ]
    let (bots, _) = mergeRoster(entries: entries, sessions: sessions)
    #expect(bots[0].isOnline)
    #expect(bots[0].activeSessionId == "fake-session-alpha")
}

@Test func mergePrefersALiveRowOverASavedRowWithTheSameId() {
    // If the daemon ever lists both a saved and a live row for one session,
    // the live worker must win no matter which row comes first, so the bot
    // does not show offline.
    let entries = [
        FleetEntry(name: "bot-alpha", sessionId: "fake-session-alpha", status: "active"),
    ]
    let savedFirst = [
        DaemonSessionInfo(
            activeSessionId: "fake-saved-1",
            sessionId: "fake-session-alpha",
            lifecycle: "saved",
            lastActivityAt: date("2026-01-01T00:00:00Z")
        ),
        DaemonSessionInfo(
            activeSessionId: "fake-live-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: date("2026-01-02T00:00:00Z")
        ),
    ]
    let (bots, _) = mergeRoster(entries: entries, sessions: savedFirst)
    #expect(bots[0].isOnline)
    #expect(bots[0].activeSessionId == "fake-live-1")
    #expect(bots[0].lastActivityAt == date("2026-01-02T00:00:00Z"))
}

@Test func lineageRootProjectsOnceAsTheBotRow() {
    // #536: a root created by another session (`rlm.create_session`; a
    // rebirth successor is one instance) carries `parentSessionPath` lineage. It
    // still projects as the bot's online row exactly once, and the archived
    // predecessor stays out of both lists.
    let entries = [
        FleetEntry(name: "bot-alpha", sessionId: "fake-session-reborn", status: "active",
                   previousSessionIds: ["fake-session-old"]),
    ]
    let supersededFile = "/tmp/fake-old.jsonl"
    let reborn = DaemonSessionInfo(
        activeSessionId: "fake-live-reborn",
        sessionId: "fake-session-reborn",
        name: "bot-alpha",
        activity: "idle",
        hasLiveWorker: true,
        sessionFile: "/tmp/fake-reborn.jsonl",
        parentSessionPath: supersededFile
    )
    let superseded = DaemonSessionInfo(
        activeSessionId: "fake-live-old",
        sessionId: "fake-session-old",
        name: "bot-alpha-old",
        lifecycle: "archived",
        sessionFile: supersededFile
    )
    let (bots, _) = mergeRoster(entries: entries, sessions: [superseded, reborn])
    #expect(bots.count == 1)
    #expect(bots[0].key == "bot-alpha")
    #expect(bots[0].isOnline)
    #expect(bots[0].activeSessionId == "fake-live-reborn")

    let sessionRows = mergeSessions(sessions: [superseded, reborn], excludingBotSessionIds: ["fake-session-reborn"])
    #expect(sessionRows.isEmpty)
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
                          activity: "working", hasLiveWorker: true,
                          lastActivityAt: date("2026-01-02T00:00:00Z")),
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
    #expect(snapshot.bots.map(\.key) == ["bot-alpha"])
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
                          activity: "idle", hasLiveWorker: true,
                          lastActivityAt: date("2026-01-02T00:00:00Z")),
    ])

    snapshot = await service.refresh()
    #expect(snapshot.bots.map(\.key) == ["bot-alpha"])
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
                          activity: "idle", hasLiveWorker: true,
                          lastActivityAt: date("2026-01-02T00:00:00Z")),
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

@Test func cliNotFoundSurfacesAsItsOwnFailureAndKeepsLastGoodBots() async throws {
    // GUI PATH without the CLI (#34): the failure must say the CLI is missing
    // (with the PRIME_FLEET_CLI fix), not "daemon unreachable", and the last
    // good rows stay so the sidebar is never just empty.
    let dir = tempDir()
    let url = writeFleetFile(dir, fleetJSON(#"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"}
    """#))
    let lister = FakeLister(sessions: [
        DaemonSessionInfo(activeSessionId: "fake-live-1", sessionId: "fake-session-alpha",
                          activity: "idle", hasLiveWorker: true,
                          lastActivityAt: date("2026-01-02T00:00:00Z")),
    ])
    let service = RosterService(fleetFile: FleetFile(url: url), lister: lister)

    var snapshot = await service.refresh()
    let goodBots = snapshot.bots
    #expect(snapshot.bots[0].isOnline)

    lister.setError(DaemonDiscovery.DiscoveryError.cliNotFound("prime-agent"))
    snapshot = await service.refresh()
    guard case let .cliNotFound(reason) = snapshot.failure else {
        Issue.record("expected cliNotFound failure, got \(String(describing: snapshot.failure))")
        return
    }
    #expect(reason.contains("prime-agent CLI not found"))
    #expect(reason.contains("PRIME_FLEET_CLI"))
    // The full failure text says "CLI not found" exactly once.
    #expect(snapshot.failure?.description.components(separatedBy: "prime-agent CLI not found").count == 2)
    #expect(snapshot.bots == goodBots)

    // Recovery returns to a clean snapshot.
    lister.setError(nil)
    snapshot = await service.refresh()
    #expect(snapshot.failure == nil)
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

// MARK: - Sessions list merge (issue #24)

private func row(
    _ id: String,
    name: String? = nil,
    lifecycle: String = "live",
    depth: Int = 0,
    online: Bool = true,
    activity: String = "idle",
    firstMessage: String? = nil,
    sessionFile: String? = nil,
    lastActivityAt: Date? = nil
) -> DaemonSessionInfo {
    DaemonSessionInfo(
        activeSessionId: id,
        sessionId: id,
        name: name,
        activity: activity,
        lifecycle: lifecycle,
        hasLiveWorker: online,
        lastActivityAt: lastActivityAt,
        rlmDepth: depth,
        firstMessage: firstMessage,
        sessionFile: sessionFile ?? "/tmp/pf-demo-sessions/\(id).jsonl"
    )
}

@Test func sessionsListMembershipAndDisplayNames() {
    let sessions = [
        row("fake-live-1", name: "research-notes", online: true, activity: "working",
            lastActivityAt: date("2026-01-02T00:00:00Z")),
        row("fake-session-alpha", name: "bot-alpha"),
        row("fake-sub-worker", name: "worker", depth: 1),
        row("fake-old-notes", lifecycle: "archived"),
        row("fake-draft-plan", lifecycle: "draft", online: false),
        row("fake-saved-notes", name: "notes-review", online: false),
        row("fake-unnamed", online: false, firstMessage: "Summarize the quarterly fake metrics report."),
    ]
    let entries = mergeSessions(sessions: sessions, excludingBotSessionIds: ["fake-session-alpha"])

    #expect(entries.map(\.key) == ["fake-live-1", "fake-draft-plan", "fake-saved-notes", "fake-unnamed"])

    let live = entries[0]
    #expect(live.isOnline)
    #expect(live.isWorking)
    #expect(live.activeSessionId == "fake-live-1")
    #expect(live.displayName == "research-notes")
    #expect(!live.isDisplayNameDerived)
    #expect(live.savedSessionPath == "/tmp/pf-demo-sessions/fake-live-1.jsonl")

    let draft = entries[1]
    #expect(!draft.isOnline)
    #expect(draft.activeSessionId == nil)
    #expect(draft.displayName == "fake-draft-plan")
    #expect(!draft.isDisplayNameDerived)

    let saved = entries[2]
    #expect(!saved.isOnline)
    #expect(saved.displayName == "notes-review")

    let unnamed = entries[3]
    #expect(unnamed.displayName == "Summarize the quarterly fake metrics report.")
    #expect(unnamed.isDisplayNameDerived)
}

@Test func unnamedSessionTitlesUseTheFirstMessageLine() {
    let rows = [
        DaemonSessionInfo(activeSessionId: "fake-plain", firstMessage: "Summarize this report"),
        DaemonSessionInfo(activeSessionId: "fake-bracketed", firstMessage: "[draft]\nSummarize this report"),
        DaemonSessionInfo(activeSessionId: "fake-crlf", firstMessage: "First line\r\nSecond line"),
    ]
    let entries = mergeSessions(sessions: rows, excludingBotSessionIds: [])
    #expect(entries.map(\.displayName) == ["Summarize this report", "[draft]", "First line"])
    #expect(entries.map(\.isDisplayNameDerived) == [true, true, true])
}

@Test func onlineBotExcludedFromSessionsByActiveSessionIdMatch() {
    // A bot's online row may be matched by either id shape.
    let sessions = [
        DaemonSessionInfo(
            activeSessionId: "fake-live-gamma",
            sessionId: "fake-session-gamma",
            activity: "idle",
            hasLiveWorker: true
        ),
    ]
    let entries = mergeSessions(sessions: sessions, excludingBotSessionIds: ["fake-session-gamma"])
    #expect(entries.isEmpty)
}

@Test func sessionDisplayNamesAreSingleLineAndTruncated() {
    #expect(SessionDisplayName.from(firstMessage: nil) == nil)
    #expect(SessionDisplayName.from(firstMessage: "   \n  ") == nil)
    #expect(SessionDisplayName.from(firstMessage: "Hello from a fake bot.") == "Hello from a fake bot.")
    // Only the first line, with collapsed whitespace.
    #expect(
        SessionDisplayName.from(firstMessage: "First line\n  second    line") == "First line"
    )
    // Long messages are truncated with an ellipsis.
    let long = String(repeating: "a", count: 60)
    #expect(SessionDisplayName.from(firstMessage: long) == String(repeating: "a", count: 48) + "…")
}

@Test func sessionDisplayNameSkipsRetiredEffortTagLine() {
    // The removed effort feature (#399) wrote a leading tag line into the
    // first message; the derived title uses the next non-empty line so such
    // sessions stay distinguishable (#413).
    #expect(
        SessionDisplayName.from(firstMessage: "[agent-effort: deep]\n\nHello from a fake bot.")
            == "Hello from a fake bot."
    )
    #expect(
        SessionDisplayName.from(
            firstMessage: "  [agent-effort: balanced]  \nSecond line    continues"
        ) == "Second line continues"
    )
    // CRLF after the tag behaves like a plain newline.
    #expect(
        SessionDisplayName.from(firstMessage: "[agent-effort: deep]\r\nHello from a fake bot.")
            == "Hello from a fake bot."
    )
    // A tag-only message, or one with just blank lines after the tag, keeps
    // the tag as its title.
    #expect(
        SessionDisplayName.from(firstMessage: "[agent-effort: interactive]")
            == "[agent-effort: interactive]"
    )
    #expect(
        SessionDisplayName.from(firstMessage: "[agent-effort: interactive]\n  \n")
            == "[agent-effort: interactive]"
    )
    // Anything else in brackets is a normal first line, not a retired tag.
    #expect(
        SessionDisplayName.from(firstMessage: "[not-a-tag]\nSecond line") == "[not-a-tag]"
    )
    #expect(
        SessionDisplayName.from(firstMessage: "[agent-effort: other]\nSecond line")
            == "[agent-effort: other]"
    )
}

@Test func serviceMergesBothListsAndExcludesBotsFromSessions() async throws {
    let dir = tempDir()
    let url = writeFleetFile(dir, fleetJSON(#"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"}
    """#))
    let lister = FakeLister(sessions: [
        DaemonSessionInfo(activeSessionId: "fake-live-1", sessionId: "fake-session-alpha",
                          activity: "idle", hasLiveWorker: true,
                          lastActivityAt: date("2026-01-02T00:00:00Z")),
        DaemonSessionInfo(activeSessionId: "fake-session-research", sessionId: "fake-session-research",
                          name: "research-notes", activity: "idle", hasLiveWorker: true,
                          lastActivityAt: date("2026-01-01T00:00:00Z")),
    ])
    let service = RosterService(fleetFile: FleetFile(url: url), lister: lister)

    let snapshot = await service.refresh()
    #expect(snapshot.bots.map(\.key) == ["bot-alpha"])
    #expect(snapshot.bots[0].isOnline)
    #expect(snapshot.sessions.map(\.key) == ["fake-session-research"])
    #expect(snapshot.sessions[0].displayName == "research-notes")

    // Daemon errors keep the last good sessions list too.
    lister.setError(DaemonClient.ClientError.connectFailed("/tmp/fake-prime-agent.sock"))
    let failed = await service.refresh()
    #expect(failed.failure != nil)
    #expect(failed.sessions == snapshot.sessions)
}
