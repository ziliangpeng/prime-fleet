import Foundation
import Testing
@testable import FleetCore

// B / S / L / C sidebar tabs (requirements/ui/sidebar.md, requirements/system/roster.md,
// requirements/ui/keyboard.md, requirements/system/persistence.md).

private func makeTempDir(_ prefix: String = "pf-bslc") -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeFleetJSON(_ dir: URL, botsJSON: String) -> FleetFile {
    let url = dir.appendingPathComponent("fleet/fleet.json")
    try! FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    let payload = "{\"version\": 1, \"bots\": [\(botsJSON)]}"
    try! Data(payload.utf8).write(to: url)
    return FleetFile(url: url)
}

private func isoDate(_ raw: String) -> Date {
    ISO8601DateFormatter().date(from: raw)!
}

private final class StaticSessionLister: SessionLister, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [DaemonSessionInfo]

    init(sessions: [DaemonSessionInfo]) {
        self.sessions = sessions
    }

    func setSessions(_ next: [DaemonSessionInfo]) {
        lock.withLock { sessions = next }
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        lock.withLock { sessions }
    }
}

private struct NoopSender: SessionSender {
    func send(activeSessionId: String, message: String, mode: SendMode) async throws {}
    func openSavedSession(sessionPath: String) async throws -> String { "" }
}

private struct NoopAttachedHandle: AttachedSessionHandle {
    func startDeliveringEvents() {}
    func detach() async {}
}

private struct NoopAttacher: SessionAttacher {
    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        AttachResult(
            snapshot: DaemonSnapshot(activeSessionId: activeSessionId, sessionFile: nil, snapshot: .object([:]), messages: [], lastEventSequence: 0, lastEventGeneration: "g0", chunkCount: 0),
            handle: NoopAttachedHandle()
        )
    }
}

// MARK: - Classification & precedence

@Test func explicitLabelsClassifyBotsIntoBSLCWithCronPrecedence() throws {
    let dir = makeTempDir("pf-bslc-classify")
    defer { try? FileManager.default.removeItem(at: dir) }

    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-plain", "sessionId": "fake-sess-plain", "status": "active", "labels": ["priority"]},
        {"name": "bot-long", "sessionId": "fake-sess-long", "status": "active", "labels": ["long-running"]},
        {"name": "bot-cron", "sessionId": "fake-sess-cron", "status": "active", "labels": ["cron"]},
        {"name": "bot-dual", "sessionId": "fake-sess-dual", "status": "active", "labels": ["long-running", "cron"]},
        {"name": "bot-retired", "sessionId": "fake-sess-retired", "status": "retired", "labels": ["long-running"]}
    """#)

    let entries = try fleetFile.load()
    let sessions = [
        DaemonSessionInfo(activeSessionId: "w-plain", sessionId: "fake-sess-plain", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-long", sessionId: "fake-sess-long", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-cron", sessionId: "fake-sess-cron", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-dual", sessionId: "fake-sess-dual", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-other", sessionId: "fake-sess-other", name: "plain-session", hasLiveWorker: true),
    ]

    let merged = mergeRoster(entries: entries, sessions: sessions)
    let byKey = Dictionary(uniqueKeysWithValues: merged.bots.map { ($0.key, $0) })

    #expect(merged.bots.count == 4)
    #expect(byKey["bot-plain"]?.kind == .bots)
    #expect(byKey["bot-long"]?.kind == .longRunning)
    #expect(byKey["bot-cron"]?.kind == .cron)
    // Dual-tagged bot goes exclusively to Cron, never duplicated in Long Running.
    #expect(byKey["bot-dual"]?.kind == .cron)

    // Sessions list excludes all active bots across B, L, and C.
    let activeBotIDs = Set(entries.filter(\.isActive).map(\.sessionId))
    let sessionRows = mergeSessions(sessions: sessions, excludingBotSessionIds: activeBotIDs)
    #expect(sessionRows.map(\.key) == ["fake-sess-other"])
}

@Test @MainActor func viewModelPartitionsTabsAndKeepsEmptyLongRunningAvailable() async throws {
    let dir = makeTempDir("pf-bslc-empty-l")
    defer { try? FileManager.default.removeItem(at: dir) }

    // No long-running bots at all; L must still be selectable and show 0/0/0.
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-sess-alpha", "status": "active"},
        {"name": "bot-cron", "sessionId": "fake-sess-cron", "status": "active", "labels": ["cron"]}
    """#)
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-alpha", sessionId: "fake-sess-alpha", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-cron", sessionId: "fake-sess-cron", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-sess", sessionId: "fake-sess-plain", name: "notes", hasLiveWorker: true),
    ])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopAttacher(),
        sender: NoopSender()
    )
    defer { vm.stop() }
    await vm.refreshNow()

    #expect(vm.entryCount(for: .bots) == 1)
    #expect(vm.entryCount(for: .sessions) == 1)
    #expect(vm.entryCount(for: .longRunning) == 0)
    #expect(vm.entryCount(for: .cron) == 1)

    // Switching to empty L works and reports zero counts.
    vm.setVisibleList(.longRunning)
    #expect(vm.visibleList == .longRunning)
    #expect(vm.visibleEntries.isEmpty)
    #expect(vm.tabCounts(for: .longRunning) == .zero)

    // activeBots spans B, L, and C for @-mention suggestions.
    #expect(Set(vm.activeBots.map(\.key)) == Set(["bot-alpha", "bot-cron"]))
}

// MARK: - Cmd+E cycle & neighbor stepping

@Test @MainActor func cmdECyclesBSLCAndWrapsToBots() async throws {
    let dir = makeTempDir("pf-bslc-cycle")
    defer { try? FileManager.default.removeItem(at: dir) }

    let fleetFile = writeFleetJSON(dir, botsJSON: "")
    let lister = StaticSessionLister(sessions: [])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopAttacher(),
        sender: NoopSender()
    )
    defer { vm.stop() }

    #expect(vm.visibleList == .bots)
    vm.toggleVisibleList()
    #expect(vm.visibleList == .sessions)
    vm.toggleVisibleList()
    #expect(vm.visibleList == .longRunning)
    vm.toggleVisibleList()
    #expect(vm.visibleList == .cron)
    vm.toggleVisibleList()
    #expect(vm.visibleList == .bots)

    // Left / right neighbors step without wrapping.
    #expect(SidebarListKind.bots.leftNeighbor == nil)
    #expect(SidebarListKind.bots.rightNeighbor == .sessions)
    #expect(SidebarListKind.sessions.leftNeighbor == .bots)
    #expect(SidebarListKind.sessions.rightNeighbor == .longRunning)
    #expect(SidebarListKind.longRunning.leftNeighbor == .sessions)
    #expect(SidebarListKind.longRunning.rightNeighbor == .cron)
    #expect(SidebarListKind.cron.leftNeighbor == .longRunning)
    #expect(SidebarListKind.cron.rightNeighbor == nil)
}

// MARK: - Yellow / Green / Total tab counts & row state precedence

@Test @MainActor func tabCountsFollowRowStatePrecedenceAcrossAllFourTabs() async throws {
    let dir = makeTempDir("pf-bslc-counts")
    defer { try? FileManager.default.removeItem(at: dir) }

    let t0 = isoDate("2026-01-01T00:00:00Z")
    let t1 = t0.addingTimeInterval(60)
    let rootPath = dir.appendingPathComponent("fake-lr-root.jsonl").path

    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-idle", "sessionId": "s-b-idle", "status": "active"},
        {"name": "bot-unread", "sessionId": "s-b-unread", "status": "active"},
        {"name": "bot-working-unread", "sessionId": "s-b-work", "status": "active"},
        {"name": "lr-child-running", "sessionId": "s-l-child", "status": "active", "labels": ["long-running"]},
        {"name": "lr-unread", "sessionId": "s-l-unread", "status": "active", "labels": ["long-running"]},
        {"name": "cron-running", "sessionId": "s-c-run", "status": "active", "labels": ["cron", "long-running"]},
        {"name": "cron-idle", "sessionId": "s-c-idle", "status": "active", "labels": ["cron"]}
    """#)

    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    // Seed lastSeenAt = t0 so rows with activity at t1 become unread (yellow).
    var initial = AppState(sidebarList: .bots)
    initial.selected = "bot-idle"
    initial.lastSeenAt = [
        "bot-idle": t0,
        "bot-unread": t0,
        "bot-working-unread": t0,
    ]
    initial.sessionsList = SidebarListState(lastSeenAt: ["s-plain-unread": t0, "s-plain-idle": t0])
    initial.longRunningList = SidebarListState(lastSeenAt: ["lr-child-running": t0, "lr-unread": t0])
    initial.cronList = SidebarListState(lastSeenAt: ["cron-running": t0, "cron-idle": t0])
    try store.save(initial)

    let lister = StaticSessionLister(sessions: [
        // B: 1 idle (selected), 1 unread (yellow), 1 working+unread (green beats yellow)
        DaemonSessionInfo(activeSessionId: "w-b-idle", sessionId: "s-b-idle", activity: "idle", hasLiveWorker: true, lastActivityAt: t0),
        DaemonSessionInfo(activeSessionId: "w-b-unread", sessionId: "s-b-unread", activity: "idle", hasLiveWorker: true, lastActivityAt: t1),
        DaemonSessionInfo(activeSessionId: "w-b-work", sessionId: "s-b-work", activity: "working", hasLiveWorker: true, lastActivityAt: t1),
        // S: 1 unread (yellow), 1 idle
        DaemonSessionInfo(activeSessionId: "w-s-unread", sessionId: "s-plain-unread", name: "s1", activity: "idle", hasLiveWorker: true, lastActivityAt: t1),
        DaemonSessionInfo(activeSessionId: "w-s-idle", sessionId: "s-plain-idle", name: "s2", activity: "idle", hasLiveWorker: true, lastActivityAt: t0),
        // L: 1 idle root with running subagent + newer activity (green beats yellow), 1 unread (yellow)
        DaemonSessionInfo(activeSessionId: "w-l-child", sessionId: "s-l-child", activity: "idle", hasLiveWorker: true, lastActivityAt: t1, sessionFile: rootPath),
        DaemonSessionInfo(activeSessionId: "w-l-sub", activity: "working", hasLiveWorker: true, rlmDepth: 1, parentSessionPath: rootPath),
        DaemonSessionInfo(activeSessionId: "w-l-unread", sessionId: "s-l-unread", activity: "idle", hasLiveWorker: true, lastActivityAt: t1),
        // C: 1 running + newer activity (green), 1 idle (dual-tagged bot-cron-running is ONLY in C)
        DaemonSessionInfo(activeSessionId: "w-c-run", sessionId: "s-c-run", activity: "working", hasLiveWorker: true, lastActivityAt: t1),
        DaemonSessionInfo(activeSessionId: "w-c-idle", sessionId: "s-c-idle", activity: "idle", hasLiveWorker: true, lastActivityAt: t0),
    ])

    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopAttacher(),
        sender: NoopSender(),
        now: { t0 }
    )
    defer { vm.stop() }
    await vm.refreshNow()

    #expect(vm.tabCounts(for: .bots) == SidebarTabCounts(attention: 1, running: 1, total: 3))
    #expect(vm.tabCounts(for: .sessions) == SidebarTabCounts(attention: 1, running: 0, total: 2))
    #expect(vm.tabCounts(for: .longRunning) == SidebarTabCounts(attention: 1, running: 1, total: 2))
    #expect(vm.tabCounts(for: .cron) == SidebarTabCounts(attention: 0, running: 1, total: 2))
}

// MARK: - Labels, tooltips, accessibility, persistence & lifecycle

@Test func tabsExposeShortLettersAndFullNamesInTooltipAndAccessibility() {
    let sample = SidebarTabCounts(attention: 2, running: 1, total: 5)
    let expected: [(SidebarListKind, String, String)] = [
        (.bots, "B", "Bots"),
        (.sessions, "S", "Sessions"),
        (.longRunning, "L", "Long Running"),
        (.cron, "C", "Cron"),
    ]
    for (kind, letter, fullName) in expected {
        #expect(kind.shortLabel == letter)
        #expect(kind.title == fullName)
        let tip = kind.tooltip(counts: sample)
        let a11y = kind.accessibilityLabel(counts: sample)
        #expect(tip.contains(fullName))
        #expect(tip.contains("2 unread"))
        #expect(tip.contains("1 running"))
        #expect(tip.contains("5 total"))
        #expect(a11y.contains(fullName))
        #expect(a11y.contains("2 unread"))
        #expect(a11y.contains("1 running"))
        #expect(a11y.contains("5 total"))
    }
}

@Test func persistenceRoundTripsLongRunningAndCronStateAndDefaultsLegacyFiles() throws {
    let dir = makeTempDir("pf-bslc-store")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = StateStore(url: dir.appendingPathComponent("state.json"))

    var original = AppState(sidebarList: .cron)
    original.longRunningList = SidebarListState(
        pinned: ["bot-long"],
        lastSentAt: ["bot-long": isoDate("2026-02-01T00:00:00Z")],
        selected: "bot-long"
    )
    original.cronList = SidebarListState(
        pinned: ["bot-cron"],
        lastSeenAt: ["bot-cron": isoDate("2026-02-02T00:00:00Z")],
        selected: "bot-cron"
    )
    try store.save(original)
    #expect(store.load() == original)

    // Renames migrate records across all bot tabs (B, L, C).
    var renamed = original
    renamed.applyRenames([
        Rename(from: "bot-long", to: "bot-long-v2"),
        Rename(from: "bot-cron", to: "bot-cron-v2"),
    ])
    #expect(renamed.longRunningList.pinned == ["bot-long-v2"])
    #expect(renamed.longRunningList.selected == "bot-long-v2")
    #expect(renamed.cronList.pinned == ["bot-cron-v2"])
    #expect(renamed.cronList.selected == "bot-cron-v2")

    // Legacy v2 state.json without longRunning/cron loads with empty defaults.
    let legacy = #"{"version": 2, "bots": {"pinned": ["bot-alpha"]}, "sessions": {}, "sidebarList": "bots"}"#
    try Data(legacy.utf8).write(to: store.url)
    let loaded = store.load()
    #expect(loaded.longRunningList == SidebarListState())
    #expect(loaded.cronList == SidebarListState())
}

@Test @MainActor func retireActionWorksFromLongRunningAndCronTabs() async throws {
    let dir = makeTempDir("pf-bslc-retire")
    defer { try? FileManager.default.removeItem(at: dir) }

    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-long", "sessionId": "s-l", "status": "active", "labels": ["long-running"]},
        {"name": "bot-cron", "sessionId": "s-c", "status": "active", "labels": ["cron"]}
    """#)
    let lister = StaticSessionLister(sessions: [])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopAttacher(),
        sender: NoopSender()
    )
    defer { vm.stop() }
    await vm.refreshNow()

    vm.requestRetireBot("bot-long")
    #expect(vm.pendingRetireBot?.key == "bot-long")
    #expect(vm.pendingRetireBot?.kind == .longRunning)
    vm.cancelRetireBot()

    vm.requestRetireBot("bot-cron")
    #expect(vm.pendingRetireBot?.key == "bot-cron")
    #expect(vm.pendingRetireBot?.kind == .cron)
    vm.cancelRetireBot()
}
