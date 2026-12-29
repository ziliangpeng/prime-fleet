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

// MARK: - Fixed Bots rows

@Test @MainActor func fixedBotsLeadSidebarNavigationAndBotConsumers() async throws {
    let dir = makeTempDir("pf-fixed-sidebar")
    defer { try? FileManager.default.removeItem(at: dir) }
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "s-beta", "status": "active"},
        {"name": "bot-pinned", "sessionId": "s-pinned", "status": "active"},
        {"name": "bot-alias-current", "sessionId": "s-current", "status": "active", "previousNames": ["bot-alias-old"]},
        {"name": "bot-long", "sessionId": "s-long", "status": "active", "labels": ["long-running"]},
        {"name": "bot-cron", "sessionId": "s-cron", "status": "active", "labels": ["cron"]},
        {"name": "bot-retired", "sessionId": "s-retired", "status": "retired"}
    """#)
    let time = isoDate("2026-01-01T00:00:00Z")
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-alpha", sessionId: "s-alpha", hasLiveWorker: true, lastActivityAt: time),
        DaemonSessionInfo(activeSessionId: "w-later", sessionId: "s-ordinary", name: "bot-retired", hasLiveWorker: true),
    ])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    var state = AppState(pinned: ["bot-pinned"])
    state.sessionsList.pinned = ["s-ordinary"]
    try store.save(state)
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopAttacher(),
        sender: NoopSender(),
        now: { time },
        sleep: { _ in throw CancellationError() },
        fixedBotNames: ["bot-beta", "bot-alpha", "bot-missing", "bot-retired", "bot-alias-old", "BOT-ALIAS-CURRENT", "bot-long", "bot-cron"]
    )
    defer { vm.stop() }
    #expect(await vm.refreshNow().failure == nil)
    #expect(vm.fixedEntries.map(\.key) == ["bot-beta", "bot-alpha"])
    #expect(vm.fixedEntries.map(\.isOnline) == [false, true])
    let offlineID = SidebarEntryID(.bots, "bot-beta")
    let onlineID = SidebarEntryID(.bots, "bot-alpha")
    #expect(vm.selectedEntry?.listID == offlineID)
    #expect(!vm.isDwellingWake("bot-beta"))

    vm.setVisibleList(.sessions)
    let session = try #require(vm.pinnedEntries.first)
    #expect(session.listID == SidebarEntryID(.sessions, "s-ordinary"))
    vm.setShownInBots(true, for: session)
    #expect(vm.showsBotsBadge(session))
    vm.setVisibleList(.bots)
    let rowKeys = ["bot-beta", "bot-alpha", "bot-pinned", "s-ordinary", "bot-alias-current"]
    #expect(vm.visibleEntries.map(\.key) == rowKeys)
    #expect(vm.visibleEntries.map { vm.shortcutNumber(for: $0) } == [1, 2, 3, 4, 5])
    #expect(vm.goToMenuTitle(position: 1) == "Go to Bot 1 — bot-beta")
    #expect(vm.goToMenuTitle(position: 4) == "Go to Session 4 — bot-retired")
    #expect(SidebarListKind.allCases.map { vm.tabCounts(for: $0).total } == [5, 1, 1, 1])
    #expect(vm.activeBots.map(\.key) == ["bot-beta", "bot-alpha", "bot-pinned", "bot-alias-current", "bot-long", "bot-cron"])
    #expect(Set(vm.botLinkRoster.names) == Set(["bot-beta", "bot-alpha", "bot-pinned", "bot-alias-current", "bot-long", "bot-cron"]))
    #expect(!vm.showsBotsBadge(session))
    #expect(!vm.canPin(session))

    let search = QuickSearchMatcher.results(for: "", in: vm.allSearchableEntries)
    #expect(search.map(\.key) == rowKeys + ["bot-long", "bot-cron"])
    #expect(vm.quickSearchTab(for: session) == .bots)
    let hit = try #require(search.first { $0.listID == onlineID })
    #expect(vm.quickSearchTab(for: hit) == .bots)
    vm.select(atSidebarIndex: 3)
    #expect(vm.selectedEntry?.listID == session.listID)
    vm.setShownInBots(false, for: session)
    #expect(vm.selectedEntry?.listID == offlineID)
    #expect(!vm.isDwellingWake("bot-beta"))
    #expect(vm.quickSearchTab(for: session) == .sessions)

    vm.select(atSidebarIndex: 1)
    #expect(vm.selectedEntry?.listID == onlineID)
    for (kind, expectedKey) in [(SidebarListKind.sessions, "s-ordinary"), (.longRunning, "bot-long"), (.cron, "bot-cron")] {
        vm.toggleVisibleList()
        #expect(vm.visibleList == kind)
        #expect(vm.visibleEntries.map(\.key) == [expectedKey])
        #expect(vm.fixedEntries.isEmpty)
        if kind == .sessions {
            #expect(vm.pinnedEntries.map(\.key) == [expectedKey])
            #expect(!vm.showsBotsBadge(session))
        } else {
            vm.pin(expectedKey)
            #expect(vm.pinnedEntries.map(\.key) == [expectedKey])
        }
    }
    vm.toggleVisibleList()
    #expect(vm.selectedEntry?.listID == onlineID)
    for kind in [SidebarListKind.cron, .longRunning, .sessions] {
        vm.toggleVisibleListBackward()
        #expect(vm.visibleList == kind)
        #expect(vm.selectSearchResult(hit, in: vm.quickSearchTab(for: hit)))
        #expect(vm.visibleList == .bots)
        #expect(vm.selectedEntry?.listID == onlineID)
        // Resume the reverse walk from the tab where search started.
        vm.setVisibleList(kind)
    }
    vm.toggleVisibleListBackward()
    #expect(vm.visibleList == .bots)
    #expect(vm.selectedEntry?.listID == onlineID)
}

@Test @MainActor func fixedBotsKeepSavedPinSlotsWithoutJoiningPinControls() async throws {
    let dir = makeTempDir("pf-fixed-pins")
    defer { try? FileManager.default.removeItem(at: dir) }
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "s-beta", "status": "active"},
        {"name": "bot-older", "sessionId": "s-older", "status": "active"},
        {"name": "bot-newer", "sessionId": "s-newer", "status": "active"}
    """#)
    let now = isoDate("2026-01-01T00:02:00Z")
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-older", sessionId: "s-older", hasLiveWorker: true, lastActivityAt: now.addingTimeInterval(-60)),
        DaemonSessionInfo(activeSessionId: "w-newer", sessionId: "s-newer", hasLiveWorker: true, lastActivityAt: now),
    ])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let initialPins = ["bot-older", "bot-alpha"]
    try store.save(AppState(pinned: initialPins, selected: "bot-alpha"))
    let rosterService = RosterService(fleetFile: fleetFile, lister: lister)
    let vm = FleetViewModel(
        store: store,
        rosterService: rosterService,
        attacher: NoopAttacher(),
        sender: NoopSender(),
        now: { now },
        fixedBotNames: ["bot-beta", "bot-alpha"]
    )
    defer { vm.stop() }
    #expect(await vm.refreshNow().failure == nil)
    let fixedID = SidebarEntryID(.bots, "bot-alpha")
    #expect(vm.selectedEntry?.listID == fixedID)
    #expect(vm.pinnedEntries.map(\.key) == ["bot-older"])
    #expect(!vm.canPinSelectedEntry)
    #expect(!vm.isSelectedEntryPinned)
    vm.unpin("bot-alpha")
    vm.pin("bot-beta")
    vm.togglePinSelected()
    vm.togglePinnedOrderLock(for: .bots)
    #expect(vm.isPinnedOrderLocked)
    #expect(store.load().pinned == initialPins)

    vm.pin("bot-newer")
    #expect(vm.pinnedEntries.map(\.key) == ["bot-older", "bot-newer"])
    vm.togglePinnedOrderLock(for: .bots)
    #expect(!vm.isPinnedOrderLocked)
    #expect(vm.pinnedEntries.map(\.key) == ["bot-newer", "bot-older"])
    #expect(store.load().pinned == ["bot-older", "bot-alpha", "bot-newer"])
    vm.togglePinnedOrderLock(for: .bots)
    #expect(vm.isPinnedOrderLocked)
    #expect(store.load().pinned == ["bot-newer", "bot-alpha", "bot-older"])
    vm.movePinned(fromOffsets: IndexSet(integer: 1), toOffset: 0)
    #expect(vm.pinnedEntries.map(\.key) == ["bot-older", "bot-newer"])
    #expect(vm.fixedEntries.map(\.key) == ["bot-beta", "bot-alpha"])
    #expect(vm.selectedEntry?.listID == fixedID)
    let savedPins = ["bot-older", "bot-alpha", "bot-newer"]
    #expect(store.load().pinned == savedPins)

    let reloaded = FleetViewModel(store: store, rosterService: rosterService, attacher: NoopAttacher(), sender: NoopSender())
    defer { reloaded.stop() }
    #expect(await reloaded.refreshNow().failure == nil)
    #expect(reloaded.fixedEntries.isEmpty)
    #expect(reloaded.pinnedEntries.map(\.key) == savedPins)
    #expect(reloaded.canPinSelectedEntry)
    #expect(reloaded.isSelectedEntryPinned)
    #expect(store.load().pinned == savedPins)
}

@Test @MainActor func fixedBotsFollowRebirthRetireReinstateAndRuntimeClassification() async throws {
    let dir = makeTempDir("pf-fixed-lifecycle")
    defer { try? FileManager.default.removeItem(at: dir) }
    func writeRoster(session: String, labels: String = "[]") -> FleetFile {
        writeFleetJSON(dir, botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "\#(session)", "status": "active", "labels": \#(labels)},
            {"name": "bot-beta", "sessionId": "s-beta", "status": "active"}
        """#)
    }
    let fleetFile = writeRoster(session: "s-alpha-old")
    let time = isoDate("2026-01-01T00:00:00Z")
    let oldWorker = DaemonSessionInfo(activeSessionId: "w-alpha-old", sessionId: "s-alpha-old", hasLiveWorker: true)
    let newWorker = DaemonSessionInfo(activeSessionId: "w-alpha-new", sessionId: "s-alpha-new", hasLiveWorker: true)
    let lister = StaticSessionLister(sessions: [oldWorker])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(selected: "bot-alpha"))
    let attacher = StreamingAttacher()
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        sender: NoopSender(),
        fleetStore: FleetStore(url: fleetFile.url),
        killer: nil,
        now: { time },
        sleep: { _ in throw CancellationError() },
        fixedBotNames: ["bot-alpha", "bot-beta"]
    )
    defer { vm.stop() }
    #expect(await vm.refreshNow().failure == nil)
    let id = SidebarEntryID(.bots, "bot-alpha")
    #expect(vm.selectedEntry?.listID == id)
    #expect(vm.selectedEntry?.durableSessionId == "s-alpha-old")
    await attacher.waitForStart(activeSessionId: "w-alpha-old")

    _ = writeRoster(session: "s-alpha-new")
    #expect(await vm.refreshNow().failure == nil)
    #expect(vm.selectedEntry?.listID == id)
    #expect(vm.fixedEntries.map(\.key) == ["bot-alpha", "bot-beta"])
    #expect(vm.selectedEntry?.durableSessionId == "s-alpha-new")
    #expect(vm.selectedEntry?.activeSessionId == nil)
    #expect(attacher.attachedIDs == ["w-alpha-old"])
    lister.setSessions([oldWorker, newWorker])
    #expect(await vm.refreshNow().failure == nil)
    #expect(vm.selectedEntry?.activeSessionId == "w-alpha-new")
    await attacher.waitForStart(activeSessionId: "w-alpha-new")
    #expect(attacher.attachedIDs == ["w-alpha-old", "w-alpha-new"])

    // Retire the now-offline bot through the real confirmation path; no worker kill is needed.
    lister.setSessions([oldWorker])
    vm.requestRetireBot("bot-alpha")
    #expect(vm.pendingRetireBot?.listID == id)
    await vm.confirmRetireBot(vm.pendingRetireBot)
    #expect(vm.retiredBots.map(\.name) == ["bot-alpha"])
    #expect(vm.fixedEntries.map(\.key) == ["bot-beta"])
    #expect(vm.selectedKey == "bot-beta")
    #expect(!vm.isDwellingWake("bot-beta"))
    let retired = try #require(vm.retiredBots.first { $0.name == "bot-alpha" })
    await vm.reinstateBot(retired)
    #expect(vm.fixedEntries.map(\.key) == ["bot-alpha", "bot-beta"])
    #expect(vm.selectedKey == "bot-beta")

    _ = writeRoster(session: "s-alpha-new", labels: #"["long-running"]"#)
    #expect(await vm.refreshNow().failure == nil)
    #expect(vm.fixedEntries.map(\.key) == ["bot-beta"])
    #expect(vm.allSearchableEntries.filter { $0.key == "bot-alpha" }.map(\.kind) == [.longRunning])
    vm.setVisibleList(.longRunning)
    #expect(vm.fixedEntries.isEmpty)
    #expect(vm.canPinSelectedEntry)
}

@Test @MainActor func fixedBotsProductionWiringReadsPreferenceOnceWithoutWritingIt() async throws {
    let suite = "local.prime-fleet.test.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let key = "fixedBotNames"
    let initial = ["bot-beta", "bot-missing", "bot-beta", "bot-alpha"]
    defaults.set(initial, forKey: key)
    let dir = makeTempDir("pf-fixed-production")
    defer { try? FileManager.default.removeItem(at: dir) }
    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "s-beta", "status": "active"}
    """#)
    let server = try DemoDaemonServer(sessions: [], enablePeriodicDemoEvents: false)
    defer { server.stop() }
    let vm = FleetViewModel.makeProduction(
        agentDirectory: dir,
        stateStore: StateStore(url: dir.appendingPathComponent("state.json")),
        socketPath: server.socketPath,
        userDefaults: defaults
    )
    defer { vm.stop() }
    #expect(vm.rpcMetrics == nil)
    #expect(await vm.refreshNow().failure == nil)
    #expect(vm.visibleEntries.map(\.key) == ["bot-beta", "bot-alpha"])
    #expect(vm.fixedEntries.map(\.key) == ["bot-beta", "bot-alpha"])
    #expect(defaults.persistentDomain(forName: suite)?[key] as? [String] == initial)

    let edited = ["bot-alpha"]
    defaults.set(edited, forKey: key)
    #expect(await vm.refreshNow().failure == nil)
    #expect(vm.fixedEntries.map(\.key) == ["bot-beta", "bot-alpha"])
    #expect(defaults.persistentDomain(forName: suite)?[key] as? [String] == edited)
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

// MARK: - Cmd+Shift+E reverse cycle

@Test @MainActor func cmdShiftECyclesBSLCBackwardAndWrapsToBots() async throws {
    let dir = makeTempDir("pf-bslc-reverse-cycle")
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

    // Reverse cycle: B → C → L → S → B, persisted like the forward cycle.
    #expect(vm.visibleList == .bots)
    vm.toggleVisibleListBackward()
    #expect(vm.visibleList == .cron)
    #expect(vm.state.sidebarList == .cron)
    vm.toggleVisibleListBackward()
    #expect(vm.visibleList == .longRunning)
    vm.toggleVisibleListBackward()
    #expect(vm.visibleList == .sessions)
    vm.toggleVisibleListBackward()
    #expect(vm.visibleList == .bots)
    #expect(vm.state.sidebarList == .bots)

    // `previous` mirrors `next` around the same B | S | L | C order.
    #expect(SidebarListKind.bots.previous == .cron)
    #expect(SidebarListKind.cron.previous == .longRunning)
    #expect(SidebarListKind.longRunning.previous == .sessions)
    #expect(SidebarListKind.sessions.previous == .bots)

    // Forward and reverse cancel out from any starting tab.
    vm.setVisibleList(.longRunning)
    vm.toggleVisibleList()
    vm.toggleVisibleListBackward()
    #expect(vm.visibleList == .longRunning)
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

@Test @MainActor func sidebarInventoryCountsTheShippedTabsAndOnlyRetainedKnownRecords() async throws {
    let dir = makeTempDir("pf-inventory")
    defer { try? FileManager.default.removeItem(at: dir) }
    let t0 = isoDate("2026-01-01T00:00:00Z")
    let t1 = t0.addingTimeInterval(60)
    let rootPath = dir.appendingPathComponent("fake-offline-root.jsonl").path
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-idle", "sessionId": "s-idle", "status": "active"},
        {"name": "bot-working", "sessionId": "s-working", "status": "active"},
        {"name": "bot-unread", "sessionId": "s-unread", "status": "active"},
        {"name": "bot-current", "sessionId": "s-current", "status": "active", "labels": ["cron", "long-running"],
         "previousNames": ["bot-old-name"], "previousSessionIds": ["s-superseded"]},
        {"name": "bot-archived-root", "sessionId": "w-archived-bot", "status": "active", "labels": ["long-running"]},
        {"name": "bot-retired", "sessionId": "s-retired", "status": "retired"},
        {"name": "bot-retired-dual", "sessionId": "s-retired-dual", "status": "retired", "labels": ["long-running", "cron"]},
        {"name": "bot-retired-dual", "sessionId": "s-retired-dual", "status": "retired"},
        {"name": "bot-current", "sessionId": "s-other", "status": "retired", "labels": ["long-running"]},
        {"name": "bot-unknown", "sessionId": "s-unknown", "status": "unknown"}
    """#)
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    var initial = AppState(sidebarList: .bots)
    initial.selected = "bot-idle"
    initial.pinned = ["bot-idle"]
    initial.lastSeenAt = ["bot-working": t0, "bot-unread": t0]
    initial.archivedSessionKeys = ["w-archive", "s-archive", "s-orphan", "w-visible", "s-local-only"]
    initial.botsSessions = ["s-superseded", "s-shown-unread", "s-archive", "s-idle"]
    initial.sessionsList.lastSeenAt = ["s-shown-unread": t0]
    try store.save(initial)
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-idle", sessionId: "s-idle", activity: "idle", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-working", sessionId: "s-working", activity: "working", hasLiveWorker: true, lastActivityAt: t1),
        DaemonSessionInfo(activeSessionId: "w-unread", sessionId: "s-unread", lastActivityAt: t1),
        DaemonSessionInfo(activeSessionId: "w-current", sessionId: "s-current", lifecycle: "archived"),
        DaemonSessionInfo(activeSessionId: "w-archived-bot", sessionId: "s-archived-bot", lifecycle: "archived"),
        DaemonSessionInfo(activeSessionId: "s-retired", sessionId: "s-retired"),
        DaemonSessionInfo(activeSessionId: "s-superseded", sessionId: "s-superseded", sessionFile: rootPath),
        DaemonSessionInfo(activeSessionId: "w-child", activity: "working", hasLiveWorker: true, rlmDepth: 1, parentSessionPath: rootPath),
        DaemonSessionInfo(activeSessionId: "w-shown-unread", sessionId: "s-shown-unread", hasLiveWorker: true, lastActivityAt: t1),
        DaemonSessionInfo(activeSessionId: "w-archive", sessionId: "s-archive", lifecycle: "archived"),
        DaemonSessionInfo(activeSessionId: "s-daemon-only", sessionId: "s-daemon-only", lifecycle: "archived"),
        DaemonSessionInfo(activeSessionId: "w-visible", sessionId: "s-visible", lifecycle: "archived"),
        DaemonSessionInfo(activeSessionId: "w-visible", sessionId: "s-visible", lifecycle: "draft"),
        DaemonSessionInfo(activeSessionId: "s-local-only", sessionId: "s-local-only"),
        DaemonSessionInfo(activeSessionId: "w-archived-child", lifecycle: "archived", rlmDepth: 1),
    ])
    let endpoint = try #require(OTLPMetricsEndpoint.parse("http://127.0.0.1:4318/v1/metrics"))
    let metrics = DaemonRPCMetrics(endpoint: endpoint, now: { t1 })
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopAttacher(),
        sender: NoopSender(),
        now: { t0 },
        rpcMetrics: metrics
    )
    defer { vm.stop() }
    let snapshot = await vm.refreshNow()
    #expect(snapshot.failure == nil)
    #expect(vm.isUnread("bot-working"))
    #expect(Set(snapshot.sessions.map(\.key)).isSuperset(of: ["s-retired", "s-superseded"]))
    #expect(Set(vm.sessionsInBotsEntries.map(\.key)) == ["s-superseded", "s-shown-unread"])

    let sample = try #require(metrics.snapshot().sidebarSample)
    let inventory = sample.inventory
    #expect(inventory[.bots] == .init(total: 6, visible: 5, online: 3, running: 2, unread: 2))
    #expect(inventory[.sessions] == .init(total: 8, visible: 4, online: 1, running: 1, unread: 1))
    #expect(inventory[.longRunning] == .init(total: 1, visible: 1, online: 0, running: 0, unread: 0))
    #expect(inventory[.cron] == .init(total: 2, visible: 1, online: 0, running: 0, unread: 0))
    for tab in SidebarListKind.allCases {
        let ui = vm.tabCounts(for: tab)
        #expect(inventory[tab].visible == ui.total)
        #expect(inventory[tab].running == ui.running)
        #expect(inventory[tab].unread == ui.attention)
    }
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

// MARK: - Test doubles for end-to-end lifecycle, streaming, and in-flight sends

private final class RecordingKiller: SessionKiller, @unchecked Sendable {
    private let lock = NSLock()
    private var killed: [String] = []

    var killedIDs: [String] { lock.withLock { killed } }

    func kill(activeSessionId: String) async throws {
        lock.withLock { killed.append(activeSessionId) }
    }
}

private final class StaticSessionCreator: SessionCreator, @unchecked Sendable {
    private let created: CreatedSession

    init(created: CreatedSession) {
        self.created = created
    }

    func createSession(config: NewSessionConfig) async throws -> CreatedSession {
        created
    }
}

private final class ControlledSender: SessionSender, @unchecked Sendable {
    struct SentRecord: Equatable {
        let activeSessionId: String
        let message: String
        let mode: SendMode
    }

    struct SideQuestionStart: Equatable, Sendable {
        let activeSessionId: String
        let runId: String
        let question: String
        let previousTurns: [SideQuestionPreviousTurn]
    }

    private let lock = NSLock()
    private var records: [SentRecord] = []
    private var sendGate: CheckedContinuation<Void, Error>?
    private var sendStarted: CheckedContinuation<Void, Never>?
    private var holdNextSend = false

    private var wakeGate: CheckedContinuation<String, Error>?
    private var wakeStarted: CheckedContinuation<Void, Never>?
    private var holdNextWake = false
    private var defaultWakeID = "w-woken"

    private var sideStarts: [SideQuestionStart] = []
    private var sideStreams: [String: AsyncThrowingStream<SideQuestionTurn, Error>.Continuation] = [:]

    var sent: [SentRecord] { lock.withLock { records } }
    var sideQuestionStarts: [SideQuestionStart] { lock.withLock { sideStarts } }

    func setHoldNextSend(_ hold: Bool) {
        lock.withLock { holdNextSend = hold }
    }

    func setHoldNextWake(_ hold: Bool, defaultID: String = "w-woken") {
        lock.withLock {
            holdNextWake = hold
            defaultWakeID = defaultID
        }
    }

    func waitForSendStart() async {
        await withCheckedContinuation { cont in
            lock.withLock {
                if sendGate != nil {
                    cont.resume()
                } else {
                    sendStarted = cont
                }
            }
        }
    }

    func completeSend(error: Error? = nil) {
        let gate: CheckedContinuation<Void, Error>? = lock.withLock {
            defer { sendGate = nil }
            return sendGate
        }
        if let error {
            gate?.resume(throwing: error)
        } else {
            gate?.resume()
        }
    }

    func waitForWakeStart() async {
        await withCheckedContinuation { cont in
            lock.withLock {
                if wakeGate != nil {
                    cont.resume()
                } else {
                    wakeStarted = cont
                }
            }
        }
    }

    func completeWake(activeSessionId: String? = nil, error: Error? = nil) {
        let gate: CheckedContinuation<String, Error>? = lock.withLock {
            defer { wakeGate = nil }
            return wakeGate
        }
        if let error {
            gate?.resume(throwing: error)
        } else {
            gate?.resume(returning: activeSessionId ?? defaultWakeID)
        }
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        let shouldHold: Bool = lock.withLock {
            records.append(SentRecord(activeSessionId: activeSessionId, message: message, mode: mode))
            let hold = holdNextSend
            holdNextSend = false
            return hold
        }
        if shouldHold {
            try await withCheckedThrowingContinuation { cont in
                let started: CheckedContinuation<Void, Never>? = lock.withLock {
                    sendGate = cont
                    defer { sendStarted = nil }
                    return sendStarted
                }
                started?.resume()
            }
        }
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        let (shouldHold, fallback): (Bool, String) = lock.withLock {
            let hold = holdNextWake
            holdNextWake = false
            return (hold, defaultWakeID)
        }
        if shouldHold {
            return try await withCheckedThrowingContinuation { cont in
                let started: CheckedContinuation<Void, Never>? = lock.withLock {
                    wakeGate = cont
                    defer { wakeStarted = nil }
                    return wakeStarted
                }
                started?.resume()
            }
        }
        return fallback
    }

    func startSideQuestion(
        activeSessionId: String,
        sideQuestionId: String,
        question: String,
        previousTurns: [SideQuestionPreviousTurn]
    ) async throws -> AsyncThrowingStream<SideQuestionTurn, Error> {
        let (stream, continuation) = AsyncThrowingStream<SideQuestionTurn, Error>.makeStream()
        lock.withLock {
            sideStarts.append(
                SideQuestionStart(
                    activeSessionId: activeSessionId,
                    runId: sideQuestionId,
                    question: question,
                    previousTurns: previousTurns
                )
            )
            sideStreams[sideQuestionId] = continuation
        }
        return stream
    }

    func abortSideQuestion(activeSessionId: String, sideQuestionId: String) async throws {
        emitSideQuestion(runId: sideQuestionId, answer: "", status: .cancelled)
    }

    func emitSideQuestion(
        runId: String,
        answer: String,
        status: SideQuestionStatus,
        errorMessage: String? = nil
    ) {
        let (question, continuation): (String?, AsyncThrowingStream<SideQuestionTurn, Error>.Continuation?) =
            lock.withLock {
                let q = sideStarts.first { $0.runId == runId }?.question
                let cont = status == .running ? sideStreams[runId] : sideStreams.removeValue(forKey: runId)
                return (q, cont)
            }
        guard let question, let continuation else { return }
        continuation.yield(
            SideQuestionTurn(
                id: runId,
                question: question,
                answer: answer,
                status: status,
                errorMessage: errorMessage
            )
        )
        if status != .running {
            continuation.finish()
        }
    }
}

private final class ControlledVoiceTranscriber: VoiceTranscribing, @unchecked Sendable {
    private let lock = NSLock()
    private var holdNext = false
    private var gate: CheckedContinuation<String, Error>?
    private var started: CheckedContinuation<Void, Never>?
    private var defaultResult: Result<String, Error> = .success("fake transcript")

    func setHoldNext(_ hold: Bool, defaultResult: Result<String, Error> = .success("fake transcript")) {
        lock.withLock {
            holdNext = hold
            self.defaultResult = defaultResult
        }
    }

    func waitForStart() async {
        await withCheckedContinuation { cont in
            lock.withLock {
                if gate != nil {
                    cont.resume()
                } else {
                    started = cont
                }
            }
        }
    }

    func complete(result: Result<String, Error>) {
        let continuation: CheckedContinuation<String, Error>? = lock.withLock {
            defer { gate = nil }
            return gate
        }
        switch result {
        case .success(let text): continuation?.resume(returning: text)
        case .failure(let error): continuation?.resume(throwing: error)
        }
    }

    func transcribe(audioURL: URL, config: VoiceInputConfig) async throws -> String {
        let (shouldHold, fallback): (Bool, Result<String, Error>) = lock.withLock {
            let hold = holdNext
            holdNext = false
            return (hold, defaultResult)
        }
        if shouldHold {
            return try await withCheckedThrowingContinuation { cont in
                let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
                    gate = cont
                    defer { started = nil }
                    return started
                }
                waiter?.resume()
            }
        }
        return try fallback.get()
    }
}

private final class StreamingAttacher: SessionAttacher, @unchecked Sendable {
    private final class ReadyHandle: AttachedSessionHandle, @unchecked Sendable {
        let onStart: @Sendable () -> Void
        let onDetach: @Sendable () -> Void
        init(
            onStart: @escaping @Sendable () -> Void,
            onDetach: @escaping @Sendable () -> Void = {}
        ) {
            self.onStart = onStart
            self.onDetach = onDetach
        }
        func startDeliveringEvents() { onStart() }
        func detach() async { onDetach() }
    }

    private let lock = NSLock()
    private let messagesBySession: [String: [JSONValue]]
    private var handlers: [String: @Sendable (DaemonEventFrame) -> Void] = [:]
    private var started: Set<String> = []
    private var waiters: [String: CheckedContinuation<Void, Never>] = [:]
    private var attached: [String] = []
    private var detached: [String] = []

    init(messagesBySession: [String: [JSONValue]] = [:]) {
        self.messagesBySession = messagesBySession
    }

    var attachedIDs: [String] { lock.withLock { attached } }
    var detachedIDs: [String] { lock.withLock { detached } }

    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        lock.withLock {
            handlers[activeSessionId] = onEvent
            attached.append(activeSessionId)
        }
        let handle = ReadyHandle(
            onStart: { [weak self] in
                guard let self else { return }
                let waiter: CheckedContinuation<Void, Never>? = self.lock.withLock {
                    self.started.insert(activeSessionId)
                    return self.waiters.removeValue(forKey: activeSessionId)
                }
                waiter?.resume()
            },
            onDetach: { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.detached.append(activeSessionId) }
            }
        )
        return AttachResult(
            snapshot: DaemonSnapshot(
                activeSessionId: activeSessionId,
                sessionFile: nil,
                snapshot: .object([:]),
                messages: messagesBySession[activeSessionId] ?? [],
                lastEventSequence: 0,
                lastEventGeneration: "g0",
                chunkCount: 0
            ),
            handle: handle
        )
    }

    func waitForStart(activeSessionId: String) async {
        await withCheckedContinuation { cont in
            let alreadyStarted: Bool = lock.withLock {
                if started.contains(activeSessionId) { return true }
                waiters[activeSessionId] = cont
                return false
            }
            if alreadyStarted { cont.resume() }
        }
    }

    func emit(activeSessionId: String, frame: DaemonEventFrame) {
        let handler = lock.withLock { handlers[activeSessionId] }
        handler?(frame)
    }
}

private struct FakeSendError: Error, CustomStringConvertible {
    let description: String
}

// MARK: - Persistence: empty omission, legacy v1 migration, sidebarList reload

@Test @MainActor func persistenceOmitsEmptyLongRunningAndCronMigratesV1AndRestoresSidebarList() async throws {
    let dir = makeTempDir("pf-bslc-json")
    defer { try? FileManager.default.removeItem(at: dir) }
    let stateURL = dir.appendingPathComponent("state.json")
    let store = StateStore(url: stateURL)

    // Saving default state with empty longRunning/cron must omit those keys on disk.
    try store.save(AppState(pinned: ["bot-alpha"], sidebarList: .bots))
    let rawEmpty = try JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as! [String: Any]
    #expect(rawEmpty["longRunning"] == nil)
    #expect(rawEmpty["cron"] == nil)

    // Saving populated longRunning/cron includes them in JSON.
    var populated = AppState(sidebarList: .longRunning)
    populated.longRunningList = SidebarListState(pinned: ["bot-long"], selected: "bot-long")
    populated.cronList = SidebarListState(pinned: ["bot-cron"])
    try store.save(populated)
    let rawPopulated = try JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as! [String: Any]
    #expect(rawPopulated["longRunning"] != nil)
    #expect(rawPopulated["cron"] != nil)
    #expect(rawPopulated["sidebarList"] as? String == "longRunning")

    // Legacy v1 flat state.json migrates into bots and leaves S/L/C empty.
    let v1JSON = #"""
    {
      "pinned": ["bot-legacy"],
      "lastSentAt": {"bot-legacy": "2026-01-10T00:00:00Z"},
      "lastSeenAt": {"bot-legacy": "2026-01-11T00:00:00Z"},
      "selected": "bot-legacy"
    }
    """#
    try Data(v1JSON.utf8).write(to: stateURL)
    let migrated = store.load()
    #expect(migrated.listState(.bots).pinned == ["bot-legacy"])
    #expect(migrated.listState(.bots).selected == "bot-legacy")
    #expect(migrated.listState(.bots).lastSentAt["bot-legacy"] == isoDate("2026-01-10T00:00:00Z"))
    #expect(migrated.sessionsList == SidebarListState())
    #expect(migrated.longRunningList == SidebarListState())
    #expect(migrated.cronList == SidebarListState())
    #expect(migrated.sidebarList == .bots)

    // sidebarList = .longRunning / .cron persists across a FleetViewModel restart.
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-long", "sessionId": "s-l", "status": "active", "labels": ["long-running"]},
        {"name": "bot-cron", "sessionId": "s-c", "status": "active", "labels": ["cron"]}
    """#)
    let lister = StaticSessionLister(sessions: [])

    let vm1 = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopAttacher(),
        sender: NoopSender()
    )
    await vm1.refreshNow()
    vm1.setVisibleList(.cron)
    vm1.stop()

    let vm2 = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopAttacher(),
        sender: NoopSender()
    )
    defer { vm2.stop() }
    #expect(vm2.visibleList == .cron)
    await vm2.refreshNow()
    #expect(vm2.selectedKey == "bot-cron")
}

// MARK: - Independent per-tab VM state & actions across B/S/L/C

@Test @MainActor func perTabPinOrderLockSelectionShortcutsAndSendTimesStayIndependentAcrossReload() async throws {
    let dir = makeTempDir("pf-bslc-pertab")
    defer { try? FileManager.default.removeItem(at: dir) }

    let t1 = isoDate("2026-01-01T00:01:00Z")
    let t2 = isoDate("2026-01-01T00:02:00Z")
    let t3 = isoDate("2026-01-01T00:03:00Z")
    let t4 = isoDate("2026-01-01T00:04:00Z")
    let sentTime = isoDate("2026-01-01T00:10:00Z")

    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-b1", "sessionId": "s-b1", "status": "active"},
        {"name": "bot-b2", "sessionId": "s-b2", "status": "active"},
        {"name": "bot-l1", "sessionId": "s-l1", "status": "active", "labels": ["long-running"]},
        {"name": "bot-l2", "sessionId": "s-l2", "status": "active", "labels": ["long-running"]},
        {"name": "bot-c1", "sessionId": "s-c1", "status": "active", "labels": ["cron"]},
        {"name": "bot-c2", "sessionId": "s-c2", "status": "active", "labels": ["cron"]}
    """#)
    func sessions(b1Activity: Date, b2Activity: Date, l1Activity: Date) -> [DaemonSessionInfo] {
        [
            DaemonSessionInfo(activeSessionId: "w-b1", sessionId: "s-b1", hasLiveWorker: true, lastActivityAt: b1Activity),
            DaemonSessionInfo(activeSessionId: "w-b2", sessionId: "s-b2", hasLiveWorker: true, lastActivityAt: b2Activity),
            DaemonSessionInfo(activeSessionId: "w-s1", sessionId: "s-plain1", name: "plain-1", hasLiveWorker: true, lastActivityAt: t2),
            DaemonSessionInfo(activeSessionId: "w-l1", sessionId: "s-l1", hasLiveWorker: true, lastActivityAt: l1Activity),
            DaemonSessionInfo(activeSessionId: "w-l2", sessionId: "s-l2", hasLiveWorker: true, lastActivityAt: t3),
            DaemonSessionInfo(activeSessionId: "w-c1", sessionId: "s-c1", hasLiveWorker: true, lastActivityAt: t2),
            DaemonSessionInfo(activeSessionId: "w-c2", sessionId: "s-c2", hasLiveWorker: true, lastActivityAt: t1),
        ]
    }
    let lister = StaticSessionLister(sessions: sessions(b1Activity: t1, b2Activity: t2, l1Activity: t1))
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let sender = ControlledSender()

    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopAttacher(),
        sender: sender,
        now: { sentTime }
    )
    await vm.refreshNow()

    #expect(vm.isPinnedOrderLocked)
    vm.pin("bot-b1")
    vm.pin("bot-b2")
    #expect(vm.pinnedEntries.map(\.key) == ["bot-b1", "bot-b2"])
    vm.select(atSidebarIndex: 0)
    vm.togglePinnedOrderLock(for: .bots)
    #expect(!vm.isPinnedOrderLocked)
    #expect(vm.pinnedEntries.map(\.key) == ["bot-b2", "bot-b1"])
    #expect(vm.selectedKey == "bot-b1")

    vm.setVisibleList(.sessions)
    #expect(vm.isPinnedOrderLocked)
    #expect(vm.pinnedEntries.isEmpty)
    #expect(vm.goToMenuTitle(position: 1) == "Go to Session 1 — plain-1")

    vm.setVisibleList(.longRunning)
    #expect(vm.isPinnedOrderLocked)
    #expect(vm.goToMenuTitle(position: 1).hasPrefix("Go to Bot 1 —"))
    vm.pin("bot-l1")
    vm.pin("bot-l2")
    #expect(vm.pinnedEntries.map(\.key) == ["bot-l1", "bot-l2"])
    #expect(vm.pinnedEntries.map { vm.shortcutNumber(for: $0) } == [1, 2])

    vm.movePinned(fromOffsets: IndexSet(integer: 1), toOffset: 0)
    #expect(vm.pinnedEntries.map(\.key) == ["bot-l2", "bot-l1"])
    vm.movePinned(fromOffsets: IndexSet(integer: 1), toOffset: 0)
    #expect(vm.pinnedEntries.map(\.key) == ["bot-l1", "bot-l2"])

    vm.togglePinnedOrderLock(for: .longRunning)
    #expect(!vm.isPinnedOrderLocked)
    #expect(vm.pinnedEntries.map(\.key) == ["bot-l2", "bot-l1"])
    vm.select(atSidebarIndex: 1)
    #expect(vm.selectedKey == "bot-l1")
    vm.togglePinnedOrderLock(for: .longRunning)
    #expect(vm.isPinnedOrderLocked)
    #expect(vm.pinnedEntries.map(\.key) == ["bot-l2", "bot-l1"])
    #expect(vm.selectedKey == "bot-l1")
    vm.setDraft("ping long", for: "bot-l1")
    await vm.sendMessage(for: "bot-l1")

    // C: independent pin, unpin, selection, and shortcut indexing.
    vm.setVisibleList(.cron)
    #expect(vm.isPinnedOrderLocked)
    #expect(vm.pinnedEntries.isEmpty)
    #expect(vm.goToMenuTitle(position: 1).hasPrefix("Go to Bot 1 —"))
    vm.pin("bot-c2")
    #expect(vm.pinnedEntries.map(\.key) == ["bot-c2"])
    vm.select(atSidebarIndex: 1)
    #expect(vm.selectedKey == "bot-c1")
    vm.unpin("bot-c2")
    #expect(vm.pinnedEntries.isEmpty)
    vm.pin("bot-c1")

    // Both hidden tabs get newer activity, but only the unlocked one reorders.
    lister.setSessions(sessions(b1Activity: t4, b2Activity: t2, l1Activity: t4))
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    #expect(!vm.isPinnedOrderLocked)
    #expect(vm.pinnedEntries.map(\.key) == ["bot-b1", "bot-b2"])
    #expect(vm.selectedKey == "bot-b1")
    vm.setVisibleList(.longRunning)
    #expect(vm.isPinnedOrderLocked)
    #expect(vm.pinnedEntries.map(\.key) == ["bot-l2", "bot-l1"])
    #expect(vm.selectedKey == "bot-l1")
    vm.setVisibleList(.cron)
    #expect(vm.selectedKey == "bot-c1")
    vm.stop()

    let persisted = store.load()
    let bots = persisted.listState(.bots)
    #expect(!bots.pinnedOrderLocked)
    #expect(bots.pinned == ["bot-b1", "bot-b2"])
    #expect(bots.selected == "bot-b1")
    #expect(bots.lastSentAt["bot-l1"] == nil)
    #expect(persisted.sessionsList.pinnedOrderLocked)
    #expect(persisted.sessionsList.pinned.isEmpty)
    #expect(persisted.sessionsList.selected == "s-plain1")
    #expect(persisted.longRunningList.pinnedOrderLocked)
    #expect(persisted.longRunningList.pinned == ["bot-l2", "bot-l1"])
    #expect(persisted.longRunningList.selected == "bot-l1")
    #expect(persisted.longRunningList.lastSentAt["bot-l1"] == sentTime)
    #expect(persisted.cronList.pinnedOrderLocked)
    #expect(persisted.cronList.pinned == ["bot-c1"])
    #expect(persisted.cronList.selected == "bot-c1")

    // Fresh roster puts B's displayed order at odds with its saved manual order.
    lister.setSessions(sessions(b1Activity: t4, b2Activity: t4.addingTimeInterval(60), l1Activity: t4))
    let reloaded = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopAttacher(),
        sender: sender,
        now: { sentTime }
    )
    defer { reloaded.stop() }
    await reloaded.refreshNow()
    #expect(reloaded.visibleList == .cron)
    #expect(reloaded.isPinnedOrderLocked)
    #expect(reloaded.visibleEntries.map(\.key) == ["bot-c1", "bot-c2"])
    #expect(reloaded.selectedKey == "bot-c1")
    reloaded.setVisibleList(.longRunning)
    #expect(reloaded.isPinnedOrderLocked)
    #expect(reloaded.pinnedEntries.map(\.key) == ["bot-l2", "bot-l1"])
    #expect(reloaded.selectedKey == "bot-l1")
    reloaded.setVisibleList(.sessions)
    #expect(reloaded.isPinnedOrderLocked)
    #expect(reloaded.visibleEntries.map(\.key) == ["s-plain1"])
    #expect(reloaded.selectedKey == "s-plain1")
    reloaded.setVisibleList(.bots)
    #expect(!reloaded.isPinnedOrderLocked)
    #expect(reloaded.pinnedEntries.map(\.key) == ["bot-b2", "bot-b1"])
    #expect(reloaded.selectedKey == "bot-b1")
}

// MARK: - End-to-end rename migration via FleetViewModel on L and C

@Test @MainActor func endToEndRenameMigratesRuntimeAndPersistedStateOnLongRunningAndCron() async throws {
    let dir = makeTempDir("pf-bslc-rename")
    defer { try? FileManager.default.removeItem(at: dir) }

    let t0 = isoDate("2026-01-01T00:00:00Z")
    let t1 = t0.addingTimeInterval(60)

    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "lr-old", "sessionId": "s-lr", "status": "active", "labels": ["long-running"]},
        {"name": "cron-old", "sessionId": "s-cron", "status": "active", "labels": ["cron"]}
    """#)
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-lr", sessionId: "s-lr", hasLiveWorker: true, lastActivityAt: t1),
        DaemonSessionInfo(activeSessionId: "w-cron", sessionId: "s-cron", hasLiveWorker: true, lastActivityAt: t1),
    ])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    var seeded = AppState(sidebarList: .longRunning)
    seeded.longRunningList = SidebarListState(pinned: ["lr-old"], lastSeenAt: ["lr-old": t0], selected: "lr-old")
    seeded.cronList = SidebarListState(pinned: ["cron-old"], lastSeenAt: ["cron-old": t0], selected: "cron-old")
    try store.save(seeded)

    let sender = ControlledSender()
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopAttacher(),
        sender: sender,
        now: { t1 }
    )
    defer { vm.stop() }
    await vm.refreshNow()

    // Seed draft on C (hidden, unread) and an in-flight send on L (visible).
    vm.setVisibleList(.cron)
    vm.setDraft("cron draft", for: "cron-old")
    vm.setVisibleList(.longRunning)
    // Mark cron-old unread again by advancing activity after viewing.
    lister.setSessions([
        DaemonSessionInfo(activeSessionId: "w-lr", sessionId: "s-lr", hasLiveWorker: true, lastActivityAt: t1),
        DaemonSessionInfo(activeSessionId: "w-cron", sessionId: "s-cron", hasLiveWorker: true, lastActivityAt: t1.addingTimeInterval(30)),
    ])
    await vm.refreshNow()
    #expect(vm.tabCounts(for: .cron).attention == 1)

    sender.setHoldNextSend(true)
    vm.setDraft("in-flight lr", for: "lr-old")
    let sendTask = Task { await vm.sendMessage(for: "lr-old") }
    await sender.waitForSendStart()
    #expect(vm.isSending("lr-old"))
    #expect(vm.pendingMessages(for: "lr-old").count == 1)

    // Rename both bots in fleet.json via previousNames while the L send is in flight.
    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "lr-new", "previousNames": ["lr-old"], "sessionId": "s-lr", "status": "active", "labels": ["long-running"]},
        {"name": "cron-new", "previousNames": ["cron-old"], "sessionId": "s-cron", "status": "active", "labels": ["cron"]}
    """#)
    await vm.refreshNow()

    #expect(vm.selectedKey == "lr-new")
    #expect(vm.pinnedEntries.map(\.key) == ["lr-new"])
    #expect(vm.isSending("lr-new"))
    #expect(vm.pendingMessages(for: "lr-new").count == 1)
    #expect(vm.tabCounts(for: .cron).attention == 1)

    sender.completeSend()
    await sendTask.value
    #expect(!vm.isSending("lr-new"))
    #expect(store.load().longRunningList.lastSentAt["lr-new"] == t1)

    vm.setVisibleList(.cron)
    #expect(vm.selectedKey == "cron-new")
    #expect(vm.pinnedEntries.map(\.key) == ["cron-new"])
    #expect(vm.draft(for: "cron-new") == "cron draft")
}

// MARK: - End-to-end retire & reinstate on L and C

@Test @MainActor func confirmRetireAndReinstateOperateWithinLongRunningAndCronTabs() async throws {
    let dir = makeTempDir("pf-bslc-retire-e2e")
    defer { try? FileManager.default.removeItem(at: dir) }

    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-plain", "sessionId": "s-b", "status": "active"},
        {"name": "lr-a", "sessionId": "s-la", "status": "active", "labels": ["long-running"]},
        {"name": "lr-b", "sessionId": "s-lb", "status": "active", "labels": ["long-running"]},
        {"name": "cron-only", "sessionId": "s-c", "status": "active", "labels": ["cron"]}
    """#)
    let lister = LifecycleSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-b", sessionId: "s-b", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-la", sessionId: "s-la", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-lb", sessionId: "s-lb", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-c", sessionId: "s-c", hasLiveWorker: true),
    ])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let killer = RecordingKiller()
    let fleetStore = FleetStore(url: fleetFile.url)

    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopAttacher(),
        sender: NoopSender(),
        fleetStore: fleetStore,
        killer: killer
    )
    defer { vm.stop() }
    await vm.refreshNow()

    // Pin and select lr-a on L, then retire it: worker is killed, fleet.json updated,
    // selection falls back to lr-b (within L), tabCounts decrements.
    vm.setVisibleList(.longRunning)
    vm.pin("lr-a")
    vm.select("lr-a")
    vm.requestRetireBot("lr-a")
    let capturedLR = vm.pendingRetireBot
    await vm.confirmRetireBot(capturedLR)

    #expect(killer.killedIDs == ["w-la"])
    #expect(vm.tabCounts(for: .longRunning).total == 1)
    #expect(vm.selectedKey == "lr-b")
    #expect(vm.retiredBots.map(\.name) == ["lr-a"])
    let retiredRecord = try fleetFile.load().first { $0.name == "lr-a" }
    #expect(retiredRecord?.isActive == false)

    // Pin and retire the only Cron bot: selection becomes nil (does not jump to B).
    vm.setVisibleList(.cron)
    vm.pin("cron-only")
    vm.select("cron-only")
    vm.requestRetireBot("cron-only")
    await vm.confirmRetireBot(vm.pendingRetireBot)

    #expect(killer.killedIDs == ["w-la", "w-c"])
    #expect(vm.tabCounts(for: .cron) == .zero)
    #expect(vm.selectedKey == nil)
    #expect(vm.tabCounts(for: .bots).total == 1)

    // Reinstate both: each returns to its labeled tab (L / C, not B) with its pin intact.
    let retiredLongRunning = try #require(vm.retiredBots.first { $0.name == "lr-a" })
    let retiredCron = try #require(vm.retiredBots.first { $0.name == "cron-only" })
    await vm.reinstateBot(retiredLongRunning)
    await vm.reinstateBot(retiredCron)
    #expect(vm.tabCounts(for: .bots).total == 1)
    #expect(vm.tabCounts(for: .longRunning).total == 2)
    #expect(vm.tabCounts(for: .cron).total == 1)
    #expect(vm.pinnedEntries.map(\.key) == ["cron-only"])
    vm.setVisibleList(.longRunning)
    #expect(vm.pinnedEntries.map(\.key) == ["lr-a"])
}

// MARK: - Runtime label reclassification, drafts, in-flight sends, and rebirth isolation

@Test @MainActor func runtimeLabelReclassificationMovesDraftsWithoutDuplicatesAndFallsBackSelection() async throws {
    let dir = makeTempDir("pf-bslc-reclass")
    defer { try? FileManager.default.removeItem(at: dir) }

    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-mover", "sessionId": "s-mover", "status": "active"},
        {"name": "bot-stay", "sessionId": "s-stay", "status": "active"}
    """#)
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-mover", sessionId: "s-mover", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-stay", sessionId: "s-stay", hasLiveWorker: true),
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

    vm.select("bot-mover")
    vm.setDraft("keep this draft", for: "bot-mover")
    #expect(vm.tabCounts(for: .bots).total == 2)

    // B -> L without opt-in: Bots falls back to bot-stay, but the draft follows bot-mover.
    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-mover", "sessionId": "s-mover", "status": "active", "labels": ["long-running"]},
        {"name": "bot-stay", "sessionId": "s-stay", "status": "active"}
    """#)
    await vm.refreshNow()
    #expect(vm.tabCounts(for: .bots).total == 1)
    #expect(vm.tabCounts(for: .longRunning).total == 1)
    #expect(vm.tabCounts(for: .cron).total == 0)
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.bots, "bot-stay"))
    vm.setVisibleList(.longRunning)
    #expect(vm.draft(for: "bot-mover") == "keep this draft")

    // L -> C: draft follows into C, L becomes empty.
    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-mover", "sessionId": "s-mover", "status": "active", "labels": ["long-running", "cron"]},
        {"name": "bot-stay", "sessionId": "s-stay", "status": "active"}
    """#)
    await vm.refreshNow()
    #expect(vm.tabCounts(for: .longRunning).total == 0)
    #expect(vm.tabCounts(for: .cron).total == 1)
    #expect(vm.selectedKey == nil)
    vm.setVisibleList(.cron)
    #expect(vm.draft(for: "bot-mover") == "keep this draft")

    // C -> B: draft follows back into B.
    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-mover", "sessionId": "s-mover", "status": "active"},
        {"name": "bot-stay", "sessionId": "s-stay", "status": "active"}
    """#)
    await vm.refreshNow()
    #expect(vm.tabCounts(for: .cron).total == 0)
    #expect(vm.tabCounts(for: .bots).total == 2)
    vm.setVisibleList(.bots)
    #expect(vm.draft(for: "bot-mover") == "keep this draft")
}

@Test @MainActor func inFlightSendAndFailureSurviveRuntimeLabelChangeAcrossBotTabs() async throws {
    let dir = makeTempDir("pf-bslc-inflight-send")
    defer { try? FileManager.default.removeItem(at: dir) }

    let sendTime = isoDate("2026-03-01T12:00:00Z")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-mover", "sessionId": "s-mover", "status": "active"}
    """#)
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-mover", sessionId: "s-mover", hasLiveWorker: true),
    ])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let sender = ControlledSender()
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopAttacher(),
        sender: sender,
        now: { sendTime }
    )
    defer { vm.stop() }
    await vm.refreshNow()

    // 1. Online send in flight while bot moves B -> L: completes on L, records lastSentAt on L.
    sender.setHoldNextSend(true)
    vm.setDraft("hello across tabs", for: "bot-mover")
    let okTask = Task { await vm.sendMessage(for: "bot-mover") }
    await sender.waitForSendStart()

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-mover", "sessionId": "s-mover", "status": "active", "labels": ["long-running"]}
    """#)
    await vm.refreshNow()

    vm.setVisibleList(.longRunning)
    #expect(vm.isSending("bot-mover"))
    #expect(vm.pendingMessages(for: "bot-mover").count == 1)

    sender.completeSend()
    await okTask.value
    #expect(!vm.isSending("bot-mover"))
    let saved = store.load()
    #expect(saved.longRunningList.lastSentAt["bot-mover"] == sendTime)
    #expect(saved.listState(.bots).lastSentAt["bot-mover"] == nil)

    // 2. Failing send in flight while bot moves L -> C: restores draft and error on C.
    sender.setHoldNextSend(true)
    vm.setDraft("must restore on failure", for: "bot-mover")
    let failTask = Task { await vm.sendMessage(for: "bot-mover") }
    await sender.waitForSendStart()

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-mover", "sessionId": "s-mover", "status": "active", "labels": ["cron"]}
    """#)
    await vm.refreshNow()
    vm.setVisibleList(.cron)
    #expect(vm.isSending("bot-mover"))

    sender.completeSend(error: FakeSendError(description: "simulated daemon error"))
    await failTask.value
    #expect(!vm.isSending("bot-mover"))
    #expect(vm.draft(for: "bot-mover") == "must restore on failure")
    #expect(vm.sendError(for: "bot-mover")?.contains("simulated daemon error") == true)
    // The failed send's pending bubble is removed while the earlier accepted send's bubble stays until echoed.
    #expect(vm.pendingMessages(for: "bot-mover").map(\.text) == ["hello across tabs"])
}

@Test @MainActor func offlineWakeThenSendSurvivesRuntimeLabelChangeWithoutCrossRebirthLeak() async throws {
    let dir = makeTempDir("pf-bslc-wake-send")
    defer { try? FileManager.default.removeItem(at: dir) }

    let sendTime = isoDate("2026-03-02T12:00:00Z")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-offline", "sessionId": "s-off-1", "status": "active"}
    """#)
    let lister = StaticSessionLister(sessions: [])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let sender = ControlledSender()
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopAttacher(),
        sender: sender,
        now: { sendTime }
    )
    defer { vm.stop() }
    await vm.refreshNow()

    // Send to offline bot in B; while waking, label changes to long-running (same sessionId).
    sender.setHoldNextWake(true, defaultID: "w-woken-1")
    vm.setDraft("wake and send", for: "bot-offline")
    let wakeSendTask = Task { await vm.sendMessage(for: "bot-offline") }
    await sender.waitForWakeStart()

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-offline", "sessionId": "s-off-1", "status": "active", "labels": ["long-running"]}
    """#)
    await vm.refreshNow()
    vm.setVisibleList(.longRunning)
    #expect(vm.isWaking("bot-offline"))
    #expect(vm.isSending("bot-offline"))

    sender.completeWake(activeSessionId: "w-woken-1")
    await wakeSendTask.value

    #expect(!vm.isWaking("bot-offline"))
    #expect(!vm.isSending("bot-offline"))
    #expect(sender.sent.last?.activeSessionId == "w-woken-1")
    #expect(store.load().longRunningList.lastSentAt["bot-offline"] == sendTime)

    // Rebirth + label change simultaneously (L -> C with NEW sessionId): in-flight failure
    // from the old session must NOT restore draft or publish sendError onto the reborn bot.
    lister.setSessions([
        DaemonSessionInfo(activeSessionId: "w-woken-1", sessionId: "s-off-1", hasLiveWorker: true),
    ])
    await vm.refreshNow()

    sender.setHoldNextSend(true)
    vm.setDraft("old session prompt", for: "bot-offline")
    let rebornSendTask = Task { await vm.sendMessage(for: "bot-offline") }
    await sender.waitForSendStart()

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-offline", "sessionId": "s-off-2", "status": "active", "labels": ["cron"]}
    """#)
    lister.setSessions([
        DaemonSessionInfo(activeSessionId: "w-new-2", sessionId: "s-off-2", hasLiveWorker: true),
    ])
    await vm.refreshNow()

    sender.completeSend(error: FakeSendError(description: "old session failed"))
    await rebornSendTask.value

    vm.setVisibleList(.cron)
    #expect(!vm.isSending("bot-offline"))
    #expect(vm.draft(for: "bot-offline").isEmpty)
    #expect(vm.sendError(for: "bot-offline") == nil)
    #expect(vm.pendingMessages(for: "bot-offline").isEmpty)
}

// MARK: - Live tabCounts transitions and new session from L/C

@Test @MainActor func liveTabCountsClearAttentionOnTabSwitchAndReflectStreamingAndSubagents() async throws {
    let dir = makeTempDir("pf-bslc-live-counts")
    defer { try? FileManager.default.removeItem(at: dir) }

    let t0 = isoDate("2026-01-01T00:00:00Z")
    let t1 = t0.addingTimeInterval(60)

    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-b", "sessionId": "s-b", "status": "active"},
        {"name": "bot-l", "sessionId": "s-l", "status": "active", "labels": ["long-running"]},
        {"name": "bot-c", "sessionId": "s-c", "status": "active", "labels": ["cron"]}
    """#)
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    var seeded = AppState(sidebarList: .bots)
    seeded.longRunningList = SidebarListState(lastSeenAt: ["bot-l": t0], selected: "bot-l")
    seeded.cronList = SidebarListState(lastSeenAt: ["bot-c": t0], selected: "bot-c")
    try store.save(seeded)

    let attacher = StreamingAttacher()
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-b", sessionId: "s-b", activity: "idle", hasLiveWorker: true, lastActivityAt: t0),
        DaemonSessionInfo(activeSessionId: "w-l", sessionId: "s-l", activity: "idle", hasLiveWorker: true, lastActivityAt: t1),
        DaemonSessionInfo(
            activeSessionId: "w-c",
            sessionId: "s-c",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: t1,
            status: SessionStatus(hasRunningSubagents: true)
        ),
    ])

    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        sender: NoopSender(),
        now: { t1 }
    )
    defer { vm.stop() }
    await vm.refreshNow()

    // L has 1 unread (yellow); C has status.hasRunningSubagents -> 1 running (green, overrides unread).
    #expect(vm.tabCounts(for: .longRunning) == SidebarTabCounts(attention: 1, running: 0, total: 1))
    #expect(vm.tabCounts(for: .cron) == SidebarTabCounts(attention: 0, running: 1, total: 1))

    // Switching to L clears its selected row's attention count immediately.
    vm.setVisibleList(.longRunning)
    #expect(vm.tabCounts(for: .longRunning) == SidebarTabCounts(attention: 0, running: 0, total: 1))

    // Wait for attach to start delivering events, then emit live agent_start -> conversation.isWorking updates tabCounts.
    await attacher.waitForStart(activeSessionId: "w-l")
    attacher.emit(
        activeSessionId: "w-l",
        frame: DaemonEventFrame(
            type: "session_event",
            value: .object([
                "type": .string("session_event"),
                "activeSessionId": .string("w-l"),
                "event": .object(["type": .string("agent_start")]),
            ])
        )
    )
    for _ in 0..<20 where vm.tabCounts(for: .longRunning).running != 1 {
        await Task.yield()
    }
    #expect(vm.tabCounts(for: .longRunning) == SidebarTabCounts(attention: 0, running: 1, total: 1))

    attacher.emit(
        activeSessionId: "w-l",
        frame: DaemonEventFrame(
            type: "session_event",
            value: .object([
                "type": .string("session_event"),
                "activeSessionId": .string("w-l"),
                "event": .object(["type": .string("agent_end")]),
            ])
        )
    )
    for _ in 0..<20 where vm.tabCounts(for: .longRunning).running != 0 {
        await Task.yield()
    }
    #expect(vm.tabCounts(for: .longRunning) == SidebarTabCounts(attention: 0, running: 0, total: 1))
}

@Test @MainActor func creatingNewSessionFromLongRunningOrCronSwitchesToSessions() async throws {
    let dir = makeTempDir("pf-bslc-create")
    defer { try? FileManager.default.removeItem(at: dir) }

    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-l", "sessionId": "s-l", "status": "active", "labels": ["long-running"]},
        {"name": "bot-c", "sessionId": "s-c", "status": "active", "labels": ["cron"]}
    """#)
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-l", sessionId: "s-l", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-c", sessionId: "s-c", hasLiveWorker: true),
    ])
    let creator = StaticSessionCreator(
        created: CreatedSession(activeSessionId: "w-new", sessionId: "s-new")
    )
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopAttacher(),
        sender: NoopSender(),
        creator: creator
    )
    defer { vm.stop() }
    await vm.refreshNow()

    vm.setVisibleList(.longRunning)
    let okL = await vm.createSession(cwd: dir.path, modelSpec: nil)
    #expect(okL)
    #expect(vm.visibleList == .sessions)
    #expect(vm.selectedKey == "s-new")

    vm.setVisibleList(.cron)
    let okC = await vm.createSession(cwd: dir.path, modelSpec: nil)
    #expect(okC)
    #expect(vm.visibleList == .sessions)
}

@Test @MainActor func plainSessionsConvertIntoLongRunningAndCronBots() async throws {
    let dir = makeTempDir("pf-bslc-conversion")
    defer { try? FileManager.default.removeItem(at: dir) }

    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-l-init", "sessionId": "s-l-init", "status": "active", "labels": ["long-running"]},
        {"name": "bot-c-init", "sessionId": "s-c-init", "status": "active", "labels": ["cron"]}
    """#)
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-l-init", sessionId: "s-l-init", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-c-init", sessionId: "s-c-init", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-conv-l", sessionId: "s-conv-l", name: "plain-to-l", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-conv-c", sessionId: "s-conv-c", name: "plain-to-c", hasLiveWorker: true),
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

    // The plain sessions list in Sessions before any fleet.json entry claims them.
    vm.setVisibleList(.sessions)
    #expect(vm.visibleEntries.contains { $0.key == "s-conv-l" })
    #expect(vm.visibleEntries.contains { $0.key == "s-conv-c" })

    // Convert those two plain sessions directly into an L bot and a C bot in fleet.json.
    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-l-init", "sessionId": "s-l-init", "status": "active", "labels": ["long-running"]},
        {"name": "bot-c-init", "sessionId": "s-c-init", "status": "active", "labels": ["cron"]},
        {"name": "bot-conv-l", "sessionId": "s-conv-l", "status": "active", "labels": ["long-running"]},
        {"name": "bot-conv-c", "sessionId": "s-conv-c", "status": "active", "labels": ["cron"]}
    """#)
    await vm.refreshNow()

    vm.setVisibleList(.longRunning)
    #expect(vm.visibleEntries.contains { $0.key == "bot-conv-l" })

    vm.setVisibleList(.cron)
    #expect(vm.visibleEntries.contains { $0.key == "bot-conv-c" })
}

// MARK: - Hidden-tab wake non-hijack, standalone wake, voice, and BTW runtime moves & rebirth

private func assistantSnapshotMessage(_ text: String) -> JSONValue {
    .object([
        "role": .string("assistant"),
        "content": .array([
            .object([
                "type": .string("text"),
                "text": .string(text),
            ])
        ]),
    ])
}

@MainActor
private func waitForCondition(_ predicate: () -> Bool) async -> Bool {
    // Stall guard, not a timing budget (#501): the 2 s deadline converted
    // scheduling starvation into a false failure in #500's deliberate
    // load-50 full-suite run while the same tree passed standalone. 55 s
    // absorbs that tier (matches the #500/#507 hardened helpers).
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(55)
    while !predicate(), clock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
    return predicate()
}

private func writeVoiceEnabledState(
    _ store: StateStore,
    mutate: (inout AppState) -> Void = { _ in }
) throws {
    var state = AppState(sidebarList: .bots)
    state.voiceInput = VoiceInputConfig(
        endpointURL: "https://api.example.com/v1/audio/transcriptions",
        model: "whisper-1"
    )
    mutate(&state)
    try store.save(state)
}

@Test @MainActor func hiddenTabWakeDoesNotHijackVisibleConversationOrClearHiddenUnread() async throws {
    let dir = makeTempDir("pf-bslc-hidden-wake")
    defer { try? FileManager.default.removeItem(at: dir) }

    let t0 = isoDate("2026-03-03T10:00:00Z")
    let t1 = t0.addingTimeInterval(120)

    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-offline", "sessionId": "s-off-1", "status": "active"},
        {"name": "bot-stay", "sessionId": "s-stay", "status": "active"},
        {"name": "bot-off-2", "sessionId": "s-off-2", "status": "active"}
    """#)
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-stay", sessionId: "s-stay", activity: "idle", hasLiveWorker: true, lastActivityAt: t1),
        DaemonSessionInfo(activeSessionId: "w-plain", sessionId: "s-plain", name: "plain-session", activity: "idle", hasLiveWorker: true, lastActivityAt: t0),
    ])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    var seeded = AppState(sidebarList: .bots)
    seeded.updateList(.bots, with: SidebarListState(selected: "bot-offline"))
    seeded.cronList = SidebarListState(lastSeenAt: ["bot-offline": t0])
    try store.save(seeded)

    let attacher = StreamingAttacher(messagesBySession: [
        "w-stay": [assistantSnapshotMessage("Visible stay transcript")],
        "w-off-1": [assistantSnapshotMessage("Hidden woken transcript")],
        "w-plain": [assistantSnapshotMessage("Plain session transcript")],
        "w-off-2": [assistantSnapshotMessage("Second hidden woken transcript")],
    ])
    let sender = ControlledSender()
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(
            fleetFile: fleetFile,
            lister: lister,
            offlineLastActivity: { sessionId in
                sessionId == "s-off-1" ? t1 : t0
            }
        ),
        attacher: attacher,
        sender: sender,
        now: { t1 }
    )
    defer { vm.stop() }
    await vm.refreshNow()

    // 1. Offline bot moves from visible B to hidden C while its wake is in flight.
    #expect(vm.visibleList == .bots)
    #expect(vm.selectedKey == "bot-offline")
    sender.setHoldNextWake(true, defaultID: "w-off-1")
    let moveWakeTask = Task { await vm.wake("bot-offline") }
    await sender.waitForWakeStart()

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-offline", "sessionId": "s-off-1", "status": "active", "labels": ["cron"]},
        {"name": "bot-stay", "sessionId": "s-stay", "status": "active"},
        {"name": "bot-off-2", "sessionId": "s-off-2", "status": "active"}
    """#)
    await vm.refreshNow()

    // Visible B falls back to bot-stay and attaches to w-stay; hidden C auto-selects bot-offline with unread attention.
    #expect(vm.visibleList == .bots)
    #expect(vm.selectedKey == "bot-stay")
    await attacher.waitForStart(activeSessionId: "w-stay")
    #expect(vm.connectionState == .attached)
    #expect(vm.conversation.activeSessionId == "w-stay")
    #expect(vm.tabCounts(for: .cron) == SidebarTabCounts(attention: 1, running: 0, total: 1))

    // Resolve the hidden wake while user remains on B viewing bot-stay.
    lister.setSessions([
        DaemonSessionInfo(activeSessionId: "w-stay", sessionId: "s-stay", activity: "idle", hasLiveWorker: true, lastActivityAt: t1),
        DaemonSessionInfo(activeSessionId: "w-plain", sessionId: "s-plain", name: "plain-session", activity: "idle", hasLiveWorker: true, lastActivityAt: t0),
        DaemonSessionInfo(activeSessionId: "w-off-1", sessionId: "s-off-1", activity: "idle", hasLiveWorker: true, lastActivityAt: t1),
    ])
    sender.completeWake(activeSessionId: "w-off-1")
    await moveWakeTask.value
    await vm.refreshNow()

    // Visible pane MUST stay attached to w-stay and hidden tab C MUST keep its unread count.
    #expect(vm.visibleList == .bots)
    #expect(vm.selectedKey == "bot-stay")
    #expect(vm.connectionState == .attached)
    #expect(vm.conversation.activeSessionId == "w-stay")
    #expect(!attacher.attachedIDs.contains("w-off-1"))
    #expect(!attacher.detachedIDs.contains("w-stay"))
    let visibleTexts = vm.conversation.items.compactMap { item -> String? in
        if case let .assistant(msg) = item { return msg.text }
        return nil
    }
    #expect(visibleTexts == ["Visible stay transcript"])
    #expect(vm.tabCounts(for: .cron) == SidebarTabCounts(attention: 1, running: 0, total: 1))

    // Switching to C now attaches to the woken session and clears its unread count.
    vm.setVisibleList(.cron)
    await attacher.waitForStart(activeSessionId: "w-off-1")
    #expect(vm.selectedKey == "bot-offline")
    #expect(vm.connectionState == .attached)
    #expect(vm.conversation.activeSessionId == "w-off-1")
    #expect(!vm.isWaking("bot-offline"))
    #expect(vm.tabCounts(for: .cron) == SidebarTabCounts(attention: 0, running: 0, total: 1))

    // 2. User manually switches tabs (B -> S) while a wake is in flight on B (no label move).
    vm.setVisibleList(.bots)
    vm.select("bot-off-2")
    #expect(vm.selectedKey == "bot-off-2")
    sender.setHoldNextWake(true, defaultID: "w-off-2")
    let tabSwitchWakeTask = Task { await vm.wake("bot-off-2") }
    await sender.waitForWakeStart()

    vm.setVisibleList(.sessions)
    await attacher.waitForStart(activeSessionId: "w-plain")
    #expect(vm.connectionState == .attached)
    #expect(vm.conversation.activeSessionId == "w-plain")

    sender.completeWake(activeSessionId: "w-off-2")
    await tabSwitchWakeTask.value
    #expect(vm.visibleList == .sessions)
    #expect(vm.selectedKey == "s-plain")
    #expect(vm.connectionState == .attached)
    #expect(vm.conversation.activeSessionId == "w-plain")
    #expect(!attacher.attachedIDs.contains("w-off-2"))
    #expect(!attacher.detachedIDs.contains("w-plain"))

    // 3. Last offline bot moves out of visible B to hidden C mid-wake, leaving B empty (selectedEntry == nil).
    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-last", "sessionId": "s-last", "status": "active"}
    """#)
    lister.setSessions([])
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    #expect(vm.selectedKey == "bot-last")

    sender.setHoldNextWake(true, defaultID: "w-last")
    let emptyTabWakeTask = Task { await vm.wake("bot-last") }
    await sender.waitForWakeStart()

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-last", "sessionId": "s-last", "status": "active", "labels": ["cron"]}
    """#)
    await vm.refreshNow()
    #expect(vm.visibleList == .bots)
    #expect(vm.selectedEntry == nil)
    #expect(vm.connectionState == .none)

    sender.completeWake(activeSessionId: "w-last")
    await emptyTabWakeTask.value
    #expect(vm.visibleList == .bots)
    #expect(vm.selectedEntry == nil)
    #expect(vm.connectionState == .none)
    #expect(vm.conversation.items.isEmpty)
    #expect(!attacher.attachedIDs.contains("w-last"))
}

@Test @MainActor func standaloneWakeMigratesFailureAndCleanupAcrossTabsAndIsolatesRebirth() async throws {
    let dir = makeTempDir("pf-bslc-standalone-wake")
    defer { try? FileManager.default.removeItem(at: dir) }

    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-wake", "sessionId": "s-wake-1", "status": "active"},
        {"name": "bot-wake-2", "sessionId": "s-w2-old", "status": "active", "labels": ["long-running"]}
    """#)
    let lister = StaticSessionLister(sessions: [])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let attacher = StreamingAttacher()
    let sender = ControlledSender()
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        sender: sender
    )
    defer { vm.stop() }
    await vm.refreshNow()

    // 1. Standalone wake fails after bot moves B -> L: failure lands on L and activeWakeTasks/endWake clean up.
    sender.setHoldNextWake(true)
    let failWakeTask = Task { await vm.wake("bot-wake") }
    await sender.waitForWakeStart()

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-wake", "sessionId": "s-wake-1", "status": "active", "labels": ["long-running"]},
        {"name": "bot-wake-2", "sessionId": "s-w2-old", "status": "active", "labels": ["long-running"]}
    """#)
    await vm.refreshNow()
    vm.setVisibleList(.longRunning)
    vm.select("bot-wake")
    #expect(vm.isWaking("bot-wake"))

    sender.completeWake(error: FakeSendError(description: "daemon wake refused"))
    await failWakeTask.value
    #expect(!vm.isWaking("bot-wake"))
    #expect(vm.wakeError(for: "bot-wake")?.contains("daemon wake refused") == true)

    // Subsequent retry on L starts and succeeds cleanly (proving activeWakeTasks + wakeCoordinator cleaned up).
    sender.setHoldNextWake(false, defaultID: "w-wake-retry")
    await vm.wake("bot-wake")
    #expect(!vm.isWaking("bot-wake"))
    #expect(vm.wakeError(for: "bot-wake") == nil)
    #expect(vm.selectedEntry?.isOnline == true)
    #expect(vm.selectedEntry?.activeSessionId == "w-wake-retry")

    // 2. Rebirth + move L -> C during failing standalone wake: no error or stuck waking state leaks to C.
    vm.select("bot-wake-2")
    sender.setHoldNextWake(true)
    let rebornFailTask = Task { await vm.wake("bot-wake-2") }
    await sender.waitForWakeStart()

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-wake", "sessionId": "s-wake-1", "status": "active", "labels": ["long-running"]},
        {"name": "bot-wake-2", "sessionId": "s-w2-new", "status": "active", "labels": ["cron"]}
    """#)
    await vm.refreshNow()

    sender.completeWake(error: FakeSendError(description: "old session wake error"))
    await rebornFailTask.value
    vm.setVisibleList(.cron)
    #expect(!vm.isWaking("bot-wake-2"))
    #expect(vm.wakeError(for: "bot-wake-2") == nil)
    #expect(vm.selectedEntry?.isOnline == false)

    // 3. Rebirth + move C -> B during succeeding standalone wake: stale live ID never attaches or marks reborn bot online.
    sender.setHoldNextWake(true, defaultID: "w-stale-old")
    let rebornSuccessTask = Task { await vm.wake("bot-wake-2") }
    await sender.waitForWakeStart()

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-wake", "sessionId": "s-wake-1", "status": "active", "labels": ["long-running"]},
        {"name": "bot-wake-2", "sessionId": "s-w2-newest", "status": "active"}
    """#)
    await vm.refreshNow()

    sender.completeWake(activeSessionId: "w-stale-old")
    await rebornSuccessTask.value
    vm.setVisibleList(.bots)
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.bots, "bot-wake-2"))
    #expect(!vm.isWaking("bot-wake-2"))
    #expect(vm.wakeError(for: "bot-wake-2") == nil)
    #expect(vm.selectedEntry?.isOnline == false)
    #expect(!attacher.attachedIDs.contains("w-stale-old"))
}

private final class PathGatedWakeSender: SessionSender, @unchecked Sendable {
    private let lock = NSLock()
    private var opens: [String] = []
    private var sends: [String: [String]] = [:]
    private var openWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private let gates: [String: (stream: AsyncStream<String>, continuation: AsyncStream<String>.Continuation)]

    init(paths: [String]) {
        gates = Dictionary(uniqueKeysWithValues: paths.map { ($0, AsyncStream<String>.makeStream()) })
    }

    var openedPaths: [String] { lock.withLock { opens } }
    var sentMessages: [String: [String]] { lock.withLock { sends } }

    func release(_ path: String, as liveID: String) {
        gates[path]?.continuation.yield(liveID)
        gates[path]?.continuation.finish()
    }

    func finish() {
        for gate in gates.values { gate.continuation.finish() }
        let waiters = lock.withLock {
            let waiters = openWaiters
            openWaiters = [:]
            return waiters
        }
        for continuations in waiters.values {
            for continuation in continuations { continuation.resume(returning: ()) }
        }
    }

    /// Deterministic completion signal for "an `openSavedSession` call for
    /// this path has started" — no wall-clock deadline (a polling window
    /// once failed this test on a slow hosted runner).
    func waitForOpen(_ path: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyOpened = lock.withLock {
                if opens.contains(path) { return true }
                openWaiters[path, default: []].append(continuation)
                return false
            }
            if alreadyOpened { continuation.resume(returning: ()) }
        }
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        lock.withLock { sends[activeSessionId, default: []].append(message) }
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        var waitersToResume: [CheckedContinuation<Void, Never>] = []
        let firstOpen = lock.withLock {
            let firstOpen = !opens.contains(sessionPath)
            opens.append(sessionPath)
            waitersToResume = openWaiters.removeValue(forKey: sessionPath) ?? []
            return firstOpen
        }
        for continuation in waitersToResume { continuation.resume(returning: ()) }
        guard firstOpen, let gate = gates[sessionPath] else { throw CancellationError() }
        var iterator = gate.stream.makeAsyncIterator()
        guard let liveID = await iterator.next() else { throw CancellationError() }
        return liveID
    }
}

private enum WakeCollisionOrder: CaseIterable {
    case oldThenNew, newThenOld, sendThenNew
}

@Test(arguments: WakeCollisionOrder.allCases) @MainActor
private func wakeCollisionKeepsTheWakeOfTheRowsCurrentSession(order: WakeCollisionOrder) async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let fleet = writeFleetJSON(dir, botsJSON: #"{"name":"bot-x","sessionId":"s-old","status":"active"}"#)
    let sender = PathGatedWakeSender(paths: ["s-old", "s-new"])
    let attacher = StreamingAttacher()
    let time = isoDate("2026-01-01T00:00:00Z")
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleet, lister: StaticSessionLister(sessions: [])),
        attacher: attacher, sender: sender, sessionPath: { $0 }, now: { time },
        sleep: { _ in throw CancellationError() }
    )
    defer { vm.stop(); sender.finish() }
    await vm.refreshNow()
    vm.select("bot-x")
    let oldWake: Task<Void, Never>
    if order == .sendThenNew {
        vm.setDraft("Fake send to the old session", for: "bot-x")
        oldWake = Task { await vm.sendMessage(for: "bot-x") }
    } else {
        oldWake = Task { await vm.wake("bot-x") }
    }
    await sender.waitForOpen("s-old")

    _ = writeFleetJSON(dir, botsJSON: #"{"name":"bot-x","sessionId":"s-new","status":"active","labels":["long-running"]}"#)
    await vm.refreshNow()
    vm.setVisibleList(.longRunning)
    let newWake = Task { await vm.wake("bot-x") }
    await sender.waitForOpen("s-new")
    #expect(sender.openedPaths == ["s-old", "s-new"])

    _ = writeFleetJSON(dir, botsJSON: #"{"name":"bot-x","sessionId":"s-new","status":"active"}"#)
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.select("bot-x")
    try #require(vm.selectedEntry?.sessionId == "s-new")

    if order == .newThenOld {
        sender.release("s-new", as: "w-new")
        await newWake.value
        #expect(!vm.isWaking("bot-x"))
        #expect(vm.selectedEntry?.activeSessionId == "w-new")
        sender.release("s-old", as: "w-old")
        await oldWake.value
    } else {
        sender.release("s-old", as: "w-old")
        await oldWake.value
        #expect(vm.isWaking("bot-x"))
        #expect(vm.selectedEntry?.isOnline == false)
        await vm.wake("bot-x")
        #expect(sender.openedPaths == ["s-old", "s-new"])
        sender.release("s-new", as: "w-new")
        await newWake.value
        #expect(!vm.isWaking("bot-x"))
        #expect(vm.selectedEntry?.activeSessionId == "w-new")
    }

    await vm.refreshNow()
    #expect(vm.selectedEntry?.isOnline == true)
    #expect(vm.selectedEntry?.activeSessionId == "w-new")
    #expect(vm.wakeError(for: "bot-x") == nil)
    #expect(!attacher.attachedIDs.contains("w-old"))
}

@Test @MainActor func aStaleTrackedWakeDoesNotHoldWakingPastASendForTheCurrentSession() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let fleet = writeFleetJSON(dir, botsJSON: #"{"name":"bot-x","sessionId":"s-old","status":"active","labels":["long-running"]}"#)
    let sender = PathGatedWakeSender(paths: ["s-old", "s-new"])
    let attacher = StreamingAttacher()
    let time = isoDate("2026-01-01T00:00:00Z")
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleet, lister: StaticSessionLister(sessions: [])),
        attacher: attacher, sender: sender, sessionPath: { $0 }, now: { time },
        sleep: { _ in throw CancellationError() }
    )
    defer { vm.stop(); sender.finish() }
    await vm.refreshNow()
    vm.setVisibleList(.longRunning)
    try #require(vm.selectedEntry?.sessionId == "s-old")
    let oldWake = Task { await vm.wake("bot-x") }
    await sender.waitForOpen("s-old")

    // A rebirth that also changes tabs leaves the old session's wake behind.
    _ = writeFleetJSON(dir, botsJSON: #"{"name":"bot-x","sessionId":"s-new","status":"active"}"#)
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    try #require(vm.selectedEntry?.sessionId == "s-new")
    let firstSend = Task { await vm.sendQuickReply("First fake message", for: "bot-x") }
    await sender.waitForOpen("s-new")
    #expect(sender.openedPaths == ["s-old", "s-new"])

    // A label-only edit moves the current send onto the row with the stale wake.
    _ = writeFleetJSON(dir, botsJSON: #"{"name":"bot-x","sessionId":"s-new","status":"active","labels":["long-running"]}"#)
    await vm.refreshNow()
    vm.setVisibleList(.longRunning)
    try #require(vm.selectedEntry?.sessionId == "s-new")
    try #require(vm.isSending("bot-x") && vm.isWaking("bot-x"))

    sender.release("s-new", as: "w-new")
    await firstSend.value
    #expect(!vm.isWaking("bot-x"))
    #expect(sender.sentMessages == ["w-new": ["First fake message"]])
    await vm.sendQuickReply("Second fake message", for: "bot-x")
    #expect(sender.sentMessages == ["w-new": ["First fake message", "Second fake message"]])

    sender.release("s-old", as: "w-old")
    await oldWake.value
    await vm.refreshNow()
    #expect(vm.selectedEntry?.isOnline == true)
    #expect(vm.selectedEntry?.activeSessionId == "w-new")
    #expect(vm.wakeError(for: "bot-x") == nil)
    #expect(!attacher.attachedIDs.contains("w-old"))
}

@Test @MainActor func aReusedOldNameDoesNotTakeTheRenamedRowsWake() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let fleet = writeFleetJSON(dir, botsJSON: #"""
        {"name":"bot-gamma","sessionId":"s-gamma","status":"active","previousNames":["bot-beta"]},
        {"name":"bot-beta","sessionId":"s-beta","status":"active"}
    """#)
    let sender = PathGatedWakeSender(paths: ["s-gamma", "s-beta"])
    let time = isoDate("2026-01-01T00:00:00Z")
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleet, lister: StaticSessionLister(sessions: [])),
        attacher: NoopAttacher(), sender: sender, sessionPath: { $0 }, now: { time },
        sleep: { _ in throw CancellationError() }
    )
    defer { vm.stop(); sender.finish() }
    await vm.refreshNow()
    vm.select("bot-gamma")
    let renamedWake = Task { await vm.wake("bot-gamma") }
    await sender.waitForOpen("s-gamma")
    let reusedWake = Task { await vm.wake("bot-beta") }
    await sender.waitForOpen("s-beta")
    #expect(sender.openedPaths == ["s-gamma", "s-beta"])
    await vm.refreshNow()

    sender.release("s-beta", as: "w-beta")
    await reusedWake.value
    #expect(vm.isWaking("bot-gamma"))

    sender.release("s-gamma", as: "w-gamma")
    await renamedWake.value
    #expect(!vm.isWaking("bot-gamma"))
    #expect(vm.selectedEntry?.isOnline == true)
    #expect(vm.selectedEntry?.activeSessionId == "w-gamma")
}

@Test @MainActor func voiceRecordingTranscriptionAndOfflineWakeMigrateAcrossTabsAndIsolateRebirth() async throws {
    let dir = makeTempDir("pf-bslc-voice-move")
    defer { try? FileManager.default.removeItem(at: dir) }

    let sendTime = isoDate("2026-03-04T12:00:00Z")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-voice", "sessionId": "s-voice-1", "status": "active"},
        {"name": "bot-reborn-rec", "sessionId": "s-rec-1", "status": "active"},
        {"name": "bot-reborn-tx", "sessionId": "s-tx-1", "status": "active"}
    """#)
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-rec-1", sessionId: "s-rec-1", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-tx-1", sessionId: "s-tx-1", hasLiveWorker: true),
    ])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try writeVoiceEnabledState(store) { $0.updateList(.bots, with: SidebarListState(selected: "bot-voice")) }

    let recorder = FakeVoiceRecorder()
    let transcriber = ControlledVoiceTranscriber()
    let clipStore = VoiceClipStore(clipsDirectory: dir.appendingPathComponent("voice-clips", isDirectory: true))
    let sender = ControlledSender()
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopAttacher(),
        sender: sender,
        voiceRecorder: recorder,
        voiceTranscriber: transcriber,
        voiceClipStore: clipStore,
        now: { sendTime }
    )
    defer { vm.stop() }
    await vm.refreshNow()

    // 1. Offline voice recording: start on B (triggers wake), move B -> L while recording (voiceTarget + activeWakeTasks),
    //    stop on L, move L -> C while transcribing (transcribingVoiceClips + activeWakeTasks), deliver on C after wake resolves.
    sender.setHoldNextWake(true, defaultID: "w-voice-1")
    transcriber.setHoldNext(true)
    let offlineVoiceEntry = try #require(vm.selectedEntry)
    vm.startVoiceRecording(for: offlineVoiceEntry)
    await sender.waitForWakeStart()

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-voice", "sessionId": "s-voice-1", "status": "active", "labels": ["long-running"]},
        {"name": "bot-reborn-rec", "sessionId": "s-rec-1", "status": "active"},
        {"name": "bot-reborn-tx", "sessionId": "s-tx-1", "status": "active"}
    """#)
    await vm.refreshNow()

    await vm.stopAndSendVoiceRecording()
    await transcriber.waitForStart()

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-voice", "sessionId": "s-voice-1", "status": "active", "labels": ["cron"]},
        {"name": "bot-reborn-rec", "sessionId": "s-rec-1", "status": "active"},
        {"name": "bot-reborn-tx", "sessionId": "s-tx-1", "status": "active"}
    """#)
    await vm.refreshNow()
    vm.setVisibleList(.cron)
    #expect(vm.isWaking("bot-voice"))

    // Transcription finishes while wake is still held; delivery waits for the migrated activeWakeTasks entry.
    transcriber.complete(result: .success("voice transcript across tabs"))
    await Task.yield()
    #expect(sender.sent.isEmpty)

    sender.completeWake(activeSessionId: "w-voice-1")
    await vm.awaitPendingVoiceTranscriptions()

    #expect(sender.sent.count == 1)
    #expect(sender.sent.first?.activeSessionId == "w-voice-1")
    #expect(sender.sent.first?.mode == .steer)
    #expect(sender.sent.first?.message.hasSuffix("voice transcript across tabs") == true)
    #expect(!vm.isWaking("bot-voice"))
    #expect(vm.voiceInputError == nil)
    #expect(store.load().cronList.lastSentAt["bot-voice"] == sendTime)
    let migratedClips = vm.voiceClipsByKey["bot-voice"] ?? []
    #expect(migratedClips.count == 1)
    #expect(migratedClips.first?.isTranscribing == false)
    #expect(migratedClips.first?.transcriptionError == nil)

    // 2. Rebirth + label move (B -> L) during active voice recording: no clip, send, or error leaks to reborn bot.
    vm.setVisibleList(.bots)
    vm.select("bot-reborn-rec")
    let recEntry = try #require(vm.selectedEntry)
    transcriber.setHoldNext(false, defaultResult: .success("old recording transcript"))
    vm.startVoiceRecording(for: recEntry)

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-voice", "sessionId": "s-voice-1", "status": "active", "labels": ["cron"]},
        {"name": "bot-reborn-rec", "sessionId": "s-rec-2", "status": "active", "labels": ["long-running"]},
        {"name": "bot-reborn-tx", "sessionId": "s-tx-1", "status": "active"}
    """#)
    lister.setSessions([
        DaemonSessionInfo(activeSessionId: "w-rec-2", sessionId: "s-rec-2", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-tx-1", sessionId: "s-tx-1", hasLiveWorker: true),
    ])
    await vm.refreshNow()
    vm.setVisibleList(.longRunning)

    await vm.stopAndSendVoiceRecording()
    await vm.awaitPendingVoiceTranscriptions()

    #expect(!sender.sent.contains { $0.activeSessionId == "w-rec-2" })
    #expect(vm.voiceInputError == nil)
    #expect((vm.voiceClipsByKey["bot-reborn-rec"] ?? []).isEmpty)

    // 3. Rebirth + label move (B -> C) during active voice transcription: no clip, send, or error leaks to reborn bot.
    vm.setVisibleList(.bots)
    vm.select("bot-reborn-tx")
    let txEntry = try #require(vm.selectedEntry)
    transcriber.setHoldNext(true)
    vm.startVoiceRecording(for: txEntry)
    await vm.stopAndSendVoiceRecording()
    await transcriber.waitForStart()

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-voice", "sessionId": "s-voice-1", "status": "active", "labels": ["cron"]},
        {"name": "bot-reborn-rec", "sessionId": "s-rec-2", "status": "active", "labels": ["long-running"]},
        {"name": "bot-reborn-tx", "sessionId": "s-tx-2", "status": "active", "labels": ["cron"]}
    """#)
    lister.setSessions([
        DaemonSessionInfo(activeSessionId: "w-rec-2", sessionId: "s-rec-2", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-tx-2", sessionId: "s-tx-2", hasLiveWorker: true),
    ])
    await vm.refreshNow()
    vm.setVisibleList(.cron)
    vm.select("bot-reborn-tx")

    transcriber.complete(result: .success("stale transcription"))
    await vm.awaitPendingVoiceTranscriptions()

    #expect(!sender.sent.contains { $0.activeSessionId == "w-tx-2" })
    #expect(vm.voiceInputError == nil)
    #expect((vm.voiceClipsByKey["bot-reborn-tx"] ?? []).isEmpty)
}

@Test @MainActor func sideQuestionsTextAndVoiceMigrateAcrossTabsAndIsolateRebirth() async throws {
    let dir = makeTempDir("pf-bslc-btw-move")
    defer { try? FileManager.default.removeItem(at: dir) }

    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-btw", "sessionId": "s-btw-1", "status": "active"},
        {"name": "bot-btw-voice", "sessionId": "s-btwv-1", "status": "active", "labels": ["long-running"]},
        {"name": "bot-stay-l", "sessionId": "s-stay-l", "status": "active", "labels": ["long-running"]}
    """#)
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-btw-1", sessionId: "s-btw-1", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-stay-l", sessionId: "s-stay-l", hasLiveWorker: true),
    ])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try writeVoiceEnabledState(store) {
        $0.updateList(.bots, with: SidebarListState(selected: "bot-btw"))
        $0.longRunningList = SidebarListState(selected: "bot-btw-voice")
    }

    let attacher = StreamingAttacher(messagesBySession: [
        "w-stay-l": [assistantSnapshotMessage("Long-running stay transcript")],
        "w-btwv-1": [assistantSnapshotMessage("Hidden voice BTW woken transcript")],
    ])
    let recorder = FakeVoiceRecorder()
    let transcriber = ControlledVoiceTranscriber()
    let clipStore = VoiceClipStore(clipsDirectory: dir.appendingPathComponent("voice-clips", isDirectory: true))
    let sender = ControlledSender()
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        sender: sender,
        voiceRecorder: recorder,
        voiceTranscriber: transcriber,
        voiceClipStore: clipStore
    )
    defer { vm.stop() }
    await vm.refreshNow()

    // 1. Text BTW streaming across B -> L keeps thread state, delivers events to L, and carries context into follow-up.
    await vm.submitSideQuestion("What changed?")
    let run1 = try #require(sender.sideQuestionStarts.first)
    #expect(run1.activeSessionId == "w-btw-1")

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-btw", "sessionId": "s-btw-1", "status": "active", "labels": ["long-running"]},
        {"name": "bot-btw-voice", "sessionId": "s-btwv-1", "status": "active", "labels": ["long-running"]},
        {"name": "bot-stay-l", "sessionId": "s-stay-l", "status": "active", "labels": ["long-running"]}
    """#)
    await vm.refreshNow()
    vm.setVisibleList(.longRunning)
    vm.select("bot-btw")
    #expect(vm.sideQuestions.isRunning)
    #expect(vm.sideQuestions.turns.count == 1)

    sender.emitSideQuestion(runId: run1.runId, answer: "Checking...", status: .running)
    #expect(await waitForCondition { vm.sideQuestions.turns.first?.answer == "Checking..." })
    sender.emitSideQuestion(runId: run1.runId, answer: "All good.", status: .complete)
    #expect(await waitForCondition { !vm.sideQuestions.isRunning })
    #expect(vm.sideQuestions.turns.first?.status == .complete)
    #expect(vm.sideQuestions.turns.first?.answer == "All good.")

    await vm.submitSideQuestion("And next?")
    let run2 = try #require(sender.sideQuestionStarts.last)
    #expect(run2.previousTurns == [SideQuestionPreviousTurn(question: "What changed?", answer: "All good.")])
    sender.emitSideQuestion(runId: run2.runId, answer: "Ready.", status: .complete)
    #expect(await waitForCondition { !vm.sideQuestions.isRunning })

    // 2. Voice BTW on offline bot in L: record + wake starts on L, bot moves L -> C during transcription & wake
    //    while user remains on L viewing bot-stay-l -> waits for migrated wake, starts side question on C,
    //    and does NOT hijack visible L attachment.
    vm.select("bot-btw-voice")
    if !vm.isSideQuestionModeActive {
        vm.toggleSideQuestionMode()
    }
    sender.setHoldNextWake(true, defaultID: "w-btwv-1")
    transcriber.setHoldNext(true)
    let offlineBtwEntry = try #require(vm.selectedEntry)
    vm.startVoiceRecording(for: offlineBtwEntry)
    await sender.waitForWakeStart()

    await vm.stopAndSendVoiceRecording()
    await transcriber.waitForStart()

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-btw", "sessionId": "s-btw-1", "status": "active", "labels": ["long-running"]},
        {"name": "bot-btw-voice", "sessionId": "s-btwv-1", "status": "active", "labels": ["cron"]},
        {"name": "bot-stay-l", "sessionId": "s-stay-l", "status": "active", "labels": ["long-running"]}
    """#)
    await vm.refreshNow()
    vm.select("bot-stay-l")
    await attacher.waitForStart(activeSessionId: "w-stay-l")
    #expect(vm.conversation.activeSessionId == "w-stay-l")

    let startsBeforeVoiceBtw = sender.sideQuestionStarts.count
    transcriber.complete(result: .success("Spoken side question"))
    await Task.yield()
    #expect(sender.sideQuestionStarts.count == startsBeforeVoiceBtw)

    sender.completeWake(activeSessionId: "w-btwv-1")
    await vm.awaitPendingVoiceTranscriptions()

    #expect(sender.sideQuestionStarts.count == startsBeforeVoiceBtw + 1)
    let voiceRun = try #require(sender.sideQuestionStarts.last)
    #expect(voiceRun.activeSessionId == "w-btwv-1")
    #expect(voiceRun.question == "Spoken side question")
    #expect(vm.visibleList == .longRunning)
    #expect(vm.selectedKey == "bot-stay-l")
    #expect(vm.conversation.activeSessionId == "w-stay-l")
    #expect(!attacher.attachedIDs.contains("w-btwv-1"))

    sender.emitSideQuestion(runId: voiceRun.runId, answer: "Voice BTW answer.", status: .complete)
    vm.setVisibleList(.cron)
    #expect(await waitForCondition { vm.sideQuestions.turns.last?.status == .complete })
    #expect(vm.sideQuestions.turns.last?.question == "Spoken side question")
    #expect(vm.sideQuestions.turns.last?.answer == "Voice BTW answer.")

    // 3. Rebirth + label move isolates both active text BTW (L -> C) and in-flight voice BTW (C -> B).
    vm.setVisibleList(.longRunning)
    vm.select("bot-btw")
    await vm.submitSideQuestion("Old session text btw")
    let staleTextRun = try #require(sender.sideQuestionStarts.last)

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-btw", "sessionId": "s-btw-2", "status": "active", "labels": ["cron"]},
        {"name": "bot-btw-voice", "sessionId": "s-btwv-1", "status": "active", "labels": ["cron"]},
        {"name": "bot-stay-l", "sessionId": "s-stay-l", "status": "active", "labels": ["long-running"]}
    """#)
    lister.setSessions([
        DaemonSessionInfo(activeSessionId: "w-btw-2", sessionId: "s-btw-2", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-stay-l", sessionId: "s-stay-l", hasLiveWorker: true),
    ])
    await vm.refreshNow()
    sender.emitSideQuestion(runId: staleTextRun.runId, answer: "Stale answer", status: .complete)

    vm.setVisibleList(.cron)
    vm.select("bot-btw")
    #expect(vm.sideQuestions.turns.isEmpty)
    #expect(!vm.sideQuestions.isRunning)

    // Now start a voice BTW on bot-btw (s-btw-2) on C, then rebirth + move to B while transcribing.
    if !vm.isSideQuestionModeActive {
        vm.toggleSideQuestionMode()
    }
    transcriber.setHoldNext(true)
    let rebornBtwEntry = try #require(vm.selectedEntry)
    vm.startVoiceRecording(for: rebornBtwEntry)
    await vm.stopAndSendVoiceRecording()
    await transcriber.waitForStart()

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-btw", "sessionId": "s-btw-3", "status": "active"},
        {"name": "bot-btw-voice", "sessionId": "s-btwv-1", "status": "active", "labels": ["cron"]},
        {"name": "bot-stay-l", "sessionId": "s-stay-l", "status": "active", "labels": ["long-running"]}
    """#)
    lister.setSessions([
        DaemonSessionInfo(activeSessionId: "w-btw-3", sessionId: "s-btw-3", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-stay-l", sessionId: "s-stay-l", hasLiveWorker: true),
    ])
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.select("bot-btw")

    let startsBeforeRebornVoice = sender.sideQuestionStarts.count
    transcriber.complete(result: .success("Stale spoken btw"))
    await vm.awaitPendingVoiceTranscriptions()

    #expect(sender.sideQuestionStarts.count == startsBeforeRebornVoice)
    #expect(vm.sideQuestions.turns.isEmpty)
    #expect(vm.voiceInputError == nil)
}



// MARK: - Long Running bots shown in Bots

/// Shared roster: two plain bots, a Long Running bot, and a dual-labelled Cron bot.
@MainActor
private func makeLongRunningProjectionViewModel(
    dir: URL,
    lister: StaticSessionLister,
    store: StateStore? = nil,
    fixedBotNames: [String] = [],
    botsJSON: String = #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-gamma", "sessionId": "s-gamma", "status": "active"},
        {"name": "bot-long", "sessionId": "s-long", "status": "active", "labels": ["long-running"]},
        {"name": "bot-cron", "sessionId": "s-cron", "status": "active", "labels": ["cron", "long-running"]}
        """#
) -> FleetViewModel {
    FleetViewModel(
        store: store ?? StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: writeFleetJSON(dir, botsJSON: botsJSON), lister: lister),
        attacher: NoopAttacher(),
        sender: NoopSender(),
        now: { isoDate("2026-01-03T00:00:00Z") },
        sleep: { _ in throw CancellationError() },
        fixedBotNames: fixedBotNames
    )
}

@Test @MainActor func longRunningBotsInterleaveWithNativeRecentAndLeaveSessionsSectionInPlace() async throws {
    let dir = makeTempDir("pf-lr-bots")
    defer { try? FileManager.default.removeItem(at: dir) }
    let older = isoDate("2026-01-01T00:00:00Z")
    let newer = isoDate("2026-01-02T00:00:00Z")
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-alpha", sessionId: "s-alpha", hasLiveWorker: true, lastActivityAt: newer),
        DaemonSessionInfo(activeSessionId: "w-gamma", sessionId: "s-gamma", hasLiveWorker: true, lastActivityAt: older),
        DaemonSessionInfo(activeSessionId: "w-long", sessionId: "s-long", hasLiveWorker: true, lastActivityAt: newer),
        DaemonSessionInfo(activeSessionId: "w-cron", sessionId: "s-cron", hasLiveWorker: true, lastActivityAt: newer),
        DaemonSessionInfo(activeSessionId: "w-notes", sessionId: "session-notes", hasLiveWorker: true, lastActivityAt: older),
    ])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(selected: "bot-alpha", botsSessions: ["session-notes"], botsLongRunning: ["bot-long": "s-long", "bot-cron": "s-cron"]))
    let vm = makeLongRunningProjectionViewModel(dir: dir, lister: lister, store: store)
    defer { vm.stop() }
    #expect(await vm.refreshNow().failure == nil)

    // Sessions stays above Recent. The Long Running bot sorts by activity with native rows;
    // the dual-labelled Cron bot stays out even if its name is in saved membership.
    #expect(vm.visibleEntries.map(\.listID) == [
        SidebarEntryID(.sessions, "session-notes"),
        SidebarEntryID(.bots, "bot-alpha"),
        SidebarEntryID(.longRunning, "bot-long"),
        SidebarEntryID(.bots, "bot-gamma"),
    ])
    #expect(vm.sessionsInBotsEntries.map(\.listID) == [SidebarEntryID(.sessions, "session-notes")])
    #expect(vm.recentEntries.map(\.key) == ["bot-alpha", "bot-long", "bot-gamma"])
    #expect(vm.visibleEntries.map { vm.shortcutNumber(for: $0) } == [1, 2, 3, 4])
    #expect(vm.allSearchableEntries.map(\.key) == vm.visibleEntries.map(\.key) + ["bot-cron"])

    // The L tab itself is unchanged: native rows, own sections.
    vm.setVisibleList(.longRunning)
    #expect(vm.visibleEntries.map(\.key) == ["bot-long"])
    vm.setVisibleList(.cron)
    #expect(vm.visibleEntries.map(\.key) == ["bot-cron"])
    let cron = try #require(vm.visibleEntries.first)
    #expect(!vm.canChangeBotsVisibility(cron))
    #expect(!vm.showsBotsBadge(cron))
}

@Test @MainActor func longRunningProjectionSkipsNameCollisionsWithNativeBotsRows() async throws {
    let dir = makeTempDir("pf-lr-collide")
    defer { try? FileManager.default.removeItem(at: dir) }
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-alpha", sessionId: "s-alpha", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-dupe-l", sessionId: "s-dupe-l", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-dupe-b", sessionId: "s-dupe-b", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-long", sessionId: "s-long", hasLiveWorker: true),
    ])
    // bot-dupe appears twice with the same name — once plain, once long-running —
    // so the roster does not dedupe it across lists. The projection must not
    // present it twice in Bots: the resolver prefers the native plain row, so
    // the long-running copy stays a Long Running tab row only.
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(botsLongRunning: ["bot-long": "s-long", "bot-dupe": "s-dupe-l"]))
    let vm = makeLongRunningProjectionViewModel(
        dir: dir,
        lister: lister,
        store: store,
        botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-dupe", "sessionId": "s-dupe-b", "status": "active"},
        {"name": "bot-dupe", "sessionId": "s-dupe-l", "status": "active", "labels": ["long-running"]},
        {"name": "bot-long", "sessionId": "s-long", "status": "active", "labels": ["long-running"]}
        """#
    )
    defer { vm.stop() }
    #expect(await vm.refreshNow().failure == nil)

    // Bots: one bot-dupe row (the native plain one), plus the unshadowed bot-long.
    #expect(vm.visibleEntries.filter { $0.key == "bot-dupe" }.count == 1)
    #expect(vm.visibleEntries.first { $0.key == "bot-dupe" }?.kind == .bots)
    #expect(vm.recentEntries.filter { $0.kind == .longRunning }.map(\.key) == ["bot-long"])
    vm.select("bot-dupe")
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.bots, "bot-dupe"))

    // The Long Running tab still shows both long-running rows, including the
    // colliding copy, keyed by its own session.
    vm.setVisibleList(.longRunning)
    #expect(vm.visibleEntries.map(\.key) == ["bot-dupe", "bot-long"])
    let dupe = try #require(vm.visibleEntries.first { $0.key == "bot-dupe" })
    #expect(dupe.sessionId == "s-dupe-l")
    #expect(vm.isShownInBots(dupe))
    #expect(!vm.showsBotsBadge(dupe))
    #expect(vm.canChangeBotsVisibility(dupe))
    vm.setShownInBots(false, for: dupe)
    #expect(!vm.canChangeBotsVisibility(dupe))
    vm.setShownInBots(true, for: dupe)
    #expect(store.load().botsLongRunning == ["bot-long": "s-long"])
}

@Test @MainActor func longRunningProjectionSkipsStaffAndGivesOptedInSessionPrecedence() async throws {
    let dir = makeTempDir("pf-lr-order")
    defer { try? FileManager.default.removeItem(at: dir) }
    let older = isoDate("2026-01-01T00:00:00Z")
    let newer = isoDate("2026-01-02T00:00:00Z")
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-alpha", sessionId: "s-alpha", hasLiveWorker: true, lastActivityAt: newer),
        DaemonSessionInfo(activeSessionId: "w-lr-new", sessionId: "s-lr-new", hasLiveWorker: true, lastActivityAt: newer),
        DaemonSessionInfo(activeSessionId: "w-lr-old", sessionId: "s-lr-old", hasLiveWorker: true, lastActivityAt: older),
        DaemonSessionInfo(activeSessionId: "w-staff-lr", sessionId: "s-staff-lr", hasLiveWorker: true, lastActivityAt: newer),
        DaemonSessionInfo(activeSessionId: "w-bot-collide", sessionId: "s-bot-collide", hasLiveWorker: true, lastActivityAt: older),
        DaemonSessionInfo(activeSessionId: "w-collide", sessionId: "s-collide", hasLiveWorker: true, lastActivityAt: older),
    ])
    // staff-lr carries the long-running label but is staff: it stays a fixed Bots
    // row and never reaches the Long Running list, so the projection skips it.
    // The bot named "s-collide" collides with an opted-in session's durable id:
    // the session wins the resolver, so it presents in the Sessions section while
    // the bot stays a Long Running tab row only.
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "lr-new", "sessionId": "s-lr-new", "status": "active", "labels": ["long-running"]},
        {"name": "lr-old", "sessionId": "s-lr-old", "status": "active", "labels": ["long-running"]},
        {"name": "staff-lr", "sessionId": "s-staff-lr", "status": "active", "labels": ["long-running"]},
        {"name": "s-collide", "sessionId": "s-bot-collide", "status": "active", "labels": ["long-running"]}
        """#)
    try Data(#"""
        {"version": 1, "staff": [{"name": "staff-lr", "reportsTo": null}]}
        """#.utf8).write(to: dir.appendingPathComponent("fleet/staff.json"))
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(selected: "bot-alpha", botsSessions: ["s-collide"], botsLongRunning: ["lr-new": "s-lr-new", "lr-old": "s-lr-old", "staff-lr": "s-staff-lr", "s-collide": "s-bot-collide"]))
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopAttacher(),
        sender: NoopSender(),
        now: { newer }
    )
    defer { vm.stop() }
    #expect(await vm.refreshNow().failure == nil)

    // Staff stays in its own section; the colliding
    // session presents in Sessions while its same-named bot does not project.
    #expect(vm.fixedEntries.map(\.key) == ["staff-lr"])
    #expect(vm.sessionsInBotsEntries.map(\.key) == ["s-collide"])
    #expect(vm.sessionsInBotsEntries.map(\.kind) == [.sessions])
    #expect(vm.recentEntries.filter { $0.kind == .longRunning }.map(\.key) == ["lr-new", "lr-old"])
    #expect(vm.visibleEntries.map(\.listID) == [
        SidebarEntryID(.bots, "staff-lr"),
        SidebarEntryID(.sessions, "s-collide"),
        SidebarEntryID(.bots, "bot-alpha"),
        SidebarEntryID(.longRunning, "lr-new"),
        SidebarEntryID(.longRunning, "lr-old"),
    ])
    vm.select("s-collide")
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.sessions, "s-collide"))
    // The Long Running tab itself keeps every long-running bot except the staff one.
    vm.setVisibleList(.longRunning)
    #expect(vm.visibleEntries.map(\.key) == ["lr-new", "lr-old", "s-collide"])
    let collidingBot = try #require(vm.visibleEntries.first { $0.key == "s-collide" })
    #expect(store.load().botsLongRunning[collidingBot.key] == collidingBot.sessionId)
    #expect(!vm.showsBotsBadge(collidingBot))
    vm.setVisibleList(.sessions)
    let collidingSession = try #require(vm.visibleEntries.first { $0.key == "s-collide" })
    vm.setVisibleList(.bots)
    vm.setShownInBots(false, for: collidingSession)
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.bots, "staff-lr"))
    vm.setVisibleList(.longRunning)
    #expect(vm.showsBotsBadge(collidingBot))
    vm.setVisibleList(.bots)
    vm.select("s-collide")
    #expect(vm.selectedEntry?.listID == collidingBot.listID)

    vm.setShownInBots(true, for: collidingSession)
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.bots, "staff-lr"))
    vm.select("s-collide")
    #expect(vm.selectedEntry?.listID == collidingSession.listID)
    await vm.archiveSession("s-collide")
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.bots, "staff-lr"))
}

@Test @MainActor func longRunningProjectionSelectionCountsShortcutsAndPins() async throws {
    let dir = makeTempDir("pf-lr-select")
    defer { try? FileManager.default.removeItem(at: dir) }
    let older = isoDate("2026-01-01T00:00:00Z")
    let newer = isoDate("2026-01-02T00:00:00Z")
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-alpha", sessionId: "s-alpha", hasLiveWorker: true, lastActivityAt: newer),
        DaemonSessionInfo(activeSessionId: "w-long", sessionId: "s-long", activity: "working", hasLiveWorker: true, lastActivityAt: older),
    ])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    var seeded = AppState(selected: "bot-alpha")
    seeded.longRunningList.pinned = ["bot-long"]
    try store.save(seeded)
    let vm = makeLongRunningProjectionViewModel(dir: dir, lister: lister, store: store)
    defer { vm.stop() }
    #expect(await vm.refreshNow().failure == nil)
    vm.setVisibleList(.longRunning)
    let source = try #require(vm.pinnedEntries.first)
    #expect(!vm.showsBotsBadge(source))
    #expect(vm.canChangeBotsVisibility(source))
    vm.setShownInBots(true, for: source)
    #expect(vm.showsBotsBadge(source))
    #expect(vm.visibleList == .longRunning)
    #expect(vm.state.selected == "bot-alpha")
    vm.setVisibleList(.bots)
    let projected = try #require(vm.recentEntries.first { $0.listID == source.listID })
    #expect(!vm.showsBotsBadge(projected))
    #expect(vm.isShownInBots(projected))
    #expect(vm.canChangeBotsVisibility(projected))

    // Selecting the projected row keeps the canonical identity and Bots' own selection.
    vm.select("bot-long")
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.longRunning, "bot-long"))
    #expect(vm.state.selected == "bot-long")
    // Not pinnable from Bots; a pin attempt changes neither list.
    #expect(!vm.canPinSelectedEntry)
    vm.togglePinSelected()
    vm.pin("bot-long")
    #expect(vm.state.pinned.isEmpty)
    #expect(vm.state.longRunningList.pinned == ["bot-long"])

    // Counts, shortcuts, and index navigation cover the projected row.
    #expect(vm.tabCounts(for: .bots) == SidebarTabCounts(running: 1, total: 3))
    #expect(vm.tabCounts(for: .longRunning) == SidebarTabCounts(running: 1, total: 1))
    #expect(vm.visibleEntries.map { vm.shortcutNumber(for: $0) } == [1, 2, 3])
    vm.select(atSidebarIndex: 1)
    #expect(vm.selectedEntry?.key == "bot-long")
    #expect(vm.entry(atSidebarIndex: 1)?.listID == SidebarEntryID(.longRunning, "bot-long"))

    // Bots keeps its selection; L keeps its own, independently.
    vm.setVisibleList(.longRunning)
    vm.select("bot-long")
    vm.setVisibleList(.bots)
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.longRunning, "bot-long"))

    // Bots' selection survives a restart; L's selection is untouched by it.
    #expect(store.load().botsLongRunning == ["bot-long": "s-long"])
    let restarted = makeLongRunningProjectionViewModel(dir: dir, lister: lister, store: store)
    defer { restarted.stop() }
    #expect(await restarted.refreshNow().failure == nil)
    #expect(restarted.selectedEntry?.listID == SidebarEntryID(.longRunning, "bot-long"))
}

@Test @MainActor func longRunningBotsDefaultOffAndOptOutRepairsSelectionPassively() async throws {
    let dir = makeTempDir("pf-lr-default")
    defer { try? FileManager.default.removeItem(at: dir) }
    let older = isoDate("2026-01-01T00:00:00Z")
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-long", sessionId: "s-long", hasLiveWorker: true, lastActivityAt: older),
    ])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    var seeded = AppState()
    seeded.longRunningList = SidebarListState(lastSeenAt: ["bot-long": isoDate("2025-12-31T00:00:00Z")])
    try store.save(seeded)
    let vm = makeLongRunningProjectionViewModel(dir: dir, lister: lister, store: store)
    defer { vm.stop() }
    #expect(await vm.refreshNow().failure == nil)

    // A newer Long Running bot does not change the default Bots rows or their shortcuts.
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.bots, "bot-alpha"))
    #expect(vm.state.botsLongRunning.isEmpty)
    #expect(vm.visibleEntries.map(\.key) == ["bot-alpha", "bot-gamma"])
    #expect(vm.visibleEntries.map { vm.shortcutNumber(for: $0) } == [1, 2])
    #expect(vm.tabCounts(for: .bots) == SidebarTabCounts(total: 2))
    #expect(vm.tabCounts(for: .longRunning) == SidebarTabCounts(attention: 1, total: 1))
    #expect(!vm.isUnread("bot-long"))
    #expect(!vm.select(key: "bot-long", in: .bots))
    vm.setVisibleList(.longRunning)
    let source = try #require(vm.visibleEntries.first)
    vm.setShownInBots(true, for: source)
    vm.setVisibleList(.bots)
    vm.select("bot-long")
    #expect(vm.selectedEntry?.listID == source.listID)
    let projected = try #require(vm.selectedEntry)
    vm.setShownInBots(false, for: projected)
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.bots, "bot-alpha"))
    #expect(!vm.isDwellingWake("bot-alpha"))
    #expect(store.load().botsLongRunning.isEmpty)
    #expect(vm.tabCounts(for: .bots) == SidebarTabCounts(total: 2))
    vm.setVisibleList(.longRunning)
    #expect(vm.selectedEntry?.listID == source.listID)
    #expect(!vm.showsBotsBadge(source))

    // A Bots list with zero native bots falls back to the projected long-running row.
    let emptyDir = makeTempDir("pf-lr-only")
    defer { try? FileManager.default.removeItem(at: emptyDir) }
    let onlyLister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-long", sessionId: "s-long", hasLiveWorker: true, lastActivityAt: older),
    ])
    let onlyStore = StateStore(url: emptyDir.appendingPathComponent("state.json"))
    try onlyStore.save(AppState(botsLongRunning: ["bot-long": "s-long"]))
    let onlyVM = makeLongRunningProjectionViewModel(
        dir: emptyDir,
        lister: onlyLister,
        store: onlyStore,
        botsJSON: #"{"name": "bot-long", "sessionId": "s-long", "status": "active", "labels": ["long-running"]}"#
    )
    defer { onlyVM.stop() }
    #expect(await onlyVM.refreshNow().failure == nil)
    #expect(onlyVM.selectedEntry?.listID == SidebarEntryID(.longRunning, "bot-long"))
    #expect(onlyVM.tabCounts(for: .bots) == SidebarTabCounts(total: 1))
    let onlyRow = try #require(onlyVM.selectedEntry)
    onlyVM.setShownInBots(false, for: onlyRow)
    #expect(onlyVM.selectedEntry == nil)
    #expect(onlyVM.tabCounts(for: .bots) == .zero)
}

@Test @MainActor func longRunningProjectionQuickSearchAndBotLinksOpenDifferentTabs() async throws {
    let dir = makeTempDir("pf-lr-search")
    defer { try? FileManager.default.removeItem(at: dir) }
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-alpha", sessionId: "s-alpha", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-long", sessionId: "s-long", hasLiveWorker: true),
    ])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(botsLongRunning: ["bot-long": "s-long"]))
    let vm = makeLongRunningProjectionViewModel(dir: dir, lister: lister, store: store)
    defer { vm.stop() }
    #expect(await vm.refreshNow().failure == nil)

    // Quick search lists the bot once, at its Bots position, and activates it in Bots.
    let row = try #require(vm.allSearchableEntries.first { $0.key == "bot-long" })
    #expect(vm.allSearchableEntries.filter { $0.listID == row.listID }.count == 1)
    #expect(vm.quickSearchTab(for: row) == .bots)
    #expect(vm.selectSearchResult(row, in: .bots))
    #expect(vm.visibleList == .bots)
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.longRunning, "bot-long"))

    // A bot link opens the canonical Long Running tab instead.
    #expect(vm.openBotLink(named: "bot-long"))
    #expect(vm.visibleList == .longRunning)
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.longRunning, "bot-long"))
    vm.setShownInBots(false, for: row)
    #expect(vm.allSearchableEntries.filter { $0.listID == row.listID }.count == 1)
    #expect(vm.quickSearchTab(for: row) == .longRunning)
}

@Test @MainActor func longRunningProjectionReclassificationAndRetirementFallbacks() async throws {
    let dir = makeTempDir("pf-lr-move")
    defer { try? FileManager.default.removeItem(at: dir) }
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-alpha", sessionId: "s-alpha", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "w-mover", sessionId: "s-mover", hasLiveWorker: true),
    ])
    var botsJSON = #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-mover", "sessionId": "s-mover", "status": "active", "labels": ["long-running"]}
        """#
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(botsLongRunning: ["bot-mover": "s-mover"]))
    let vm = makeLongRunningProjectionViewModel(dir: dir, lister: lister, store: store, botsJSON: botsJSON)
    defer { vm.stop() }
    #expect(await vm.refreshNow().failure == nil)
    vm.setVisibleList(.bots)
    vm.select("bot-mover")
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.longRunning, "bot-mover"))

    // L -> B: the bot becomes a native Bots row, so Bots keeps the selection.
    botsJSON = #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-mover", "sessionId": "s-mover", "status": "active"}
        """#
    _ = writeFleetJSON(dir, botsJSON: botsJSON)
    await vm.refreshNow()
    #expect(vm.recentEntries.filter { $0.kind == .longRunning }.isEmpty)
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.bots, "bot-mover"))

    // With saved membership, B -> L keeps the selected name; L -> C then falls back.
    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-mover", "sessionId": "s-mover", "status": "active", "labels": ["long-running"]}
        """#)
    await vm.refreshNow()
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.longRunning, "bot-mover"))
    botsJSON = #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-mover", "sessionId": "s-mover", "status": "active", "labels": ["cron"]}
        """#
    _ = writeFleetJSON(dir, botsJSON: botsJSON)
    await vm.refreshNow()
    #expect(vm.recentEntries.filter { $0.kind == .longRunning }.isEmpty)
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.bots, "bot-alpha"))

    // Retire the projected bot while selected in Bots: same fallback, and a reinstate returns it.
    botsJSON = #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-mover", "sessionId": "s-mover", "status": "active", "labels": ["long-running"]}
        """#
    _ = writeFleetJSON(dir, botsJSON: botsJSON)
    await vm.refreshNow()
    #expect(vm.recentEntries.filter { $0.kind == .longRunning }.map(\.key) == ["bot-mover"])
    vm.select("bot-mover")
    botsJSON = #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-mover", "sessionId": "s-mover", "status": "retired", "labels": ["long-running"]}
        """#
    _ = writeFleetJSON(dir, botsJSON: botsJSON)
    await vm.refreshNow()
    #expect(vm.recentEntries.filter { $0.kind == .longRunning }.isEmpty)
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.bots, "bot-alpha"))

    botsJSON = #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-mover", "sessionId": "s-mover", "status": "active", "labels": ["long-running"]}
        """#
    _ = writeFleetJSON(dir, botsJSON: botsJSON)
    await vm.refreshNow()
    #expect(vm.recentEntries.filter { $0.kind == .longRunning }.map(\.key) == ["bot-mover"])
    vm.select("bot-mover")

    // A rename keeps the Bots-side selection on the new name.
    botsJSON = #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-mover-2", "sessionId": "s-mover", "status": "active", "labels": ["long-running"], "previousNames": ["bot-mover"]}
        """#
    _ = writeFleetJSON(dir, botsJSON: botsJSON)
    await vm.refreshNow()
    #expect(vm.recentEntries.filter { $0.kind == .longRunning }.map(\.key) == ["bot-mover-2"])
    #expect(store.load().botsLongRunning == ["bot-mover-2": "s-mover"])
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.longRunning, "bot-mover-2"))
}

@Test @MainActor func longRunningProjectionFollowsTheRenamedBotNotTheRecycledName() async throws {
    let dir = makeTempDir("pf-lr-alias")
    defer { try? FileManager.default.removeItem(at: dir) }
    let lister = StaticSessionLister(sessions: [])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(botsLongRunning: ["bot-old": "s-original"]))
    let vm = makeLongRunningProjectionViewModel(dir: dir, lister: lister, store: store, botsJSON: #"""
        {"name":"bot-renamed","sessionId":"s-original","status":"active","labels":["long-running"],"previousNames":["bot-old"]},
        {"name":"bot-old","sessionId":"s-reused","status":"active","labels":["long-running"]}
        """#)
    defer { vm.stop() }
    #expect(await vm.refreshNow().failure == nil)
    #expect(vm.recentEntries.map(\.key) == ["bot-renamed"])
    #expect(store.load().botsLongRunning == ["bot-renamed": "s-original"])

    vm.setVisibleList(.longRunning)
    let reused = try #require(vm.visibleEntries.first { $0.key == "bot-old" })
    let renamed = try #require(vm.visibleEntries.first { $0.key == "bot-renamed" })
    vm.setShownInBots(true, for: reused)
    vm.setVisibleList(.bots)
    vm.select("bot-old")
    #expect(vm.selectedEntry?.sessionId == "s-reused")
    #expect(await vm.refreshNow().failure == nil)
    #expect(vm.selectedEntry?.sessionId == "s-reused")
    #expect(store.load().listState(.bots).selected == "bot-old")
    vm.setShownInBots(false, for: renamed)
    for status in ["retired", "active"] {
        _ = writeFleetJSON(dir, botsJSON: #"""
            {"name":"bot-renamed","sessionId":"s-original","status":"active","labels":["long-running"],"previousNames":["bot-old"]},
            {"name":"bot-old","sessionId":"s-reused","status":"\#(status)","labels":["long-running"]}
            """#)
        #expect(await vm.refreshNow().failure == nil)
        vm.setVisibleList(.bots)
        #expect(vm.recentEntries.map(\.key) == (status == "active" ? ["bot-old"] : []))
        #expect(store.load().botsLongRunning == ["bot-old": "s-reused"])
    }
}

@Test @MainActor func changingLongRunningVisibilityDoesNotEraseAnAmbiguousAlias() async throws {
    let dir = makeTempDir("pf-lr-ambiguous-visibility")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(botsLongRunning: ["bot-origin": "s-origin"]))
    let vm = makeLongRunningProjectionViewModel(dir: dir, lister: StaticSessionLister(sessions: []), store: store, botsJSON: #"""
        {"name":"bot-origin","sessionId":"s-origin","status":"active","labels":["long-running"]},
        {"name":"bot-other","sessionId":"s-other","status":"active","labels":["long-running"],"previousNames":["bot-origin"],"previousSessionIds":["s-origin"]}
        """#)
    defer { vm.stop() }
    #expect(await vm.refreshNow().failure == nil)
    vm.setVisibleList(.longRunning)
    let other = try #require(vm.visibleEntries.first { $0.key == "bot-other" })
    vm.setShownInBots(true, for: other)
    #expect(store.load().botsLongRunning == ["bot-origin": "s-origin", "bot-other": "s-other"])
    vm.setShownInBots(false, for: other)
    #expect(store.load().botsLongRunning == ["bot-origin": "s-origin"])
    #expect(await vm.refreshNow().failure == nil)
    vm.setVisibleList(.bots)
    #expect(vm.recentEntries.map(\.key) == ["bot-origin"])
}

@Test @MainActor func missingSavedLongRunningSelectionDoesNotFollowAnUnverifiedAliasOnLaunch() async throws {
    let dir = makeTempDir("pf-lr-alias-launch")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(pinned: ["bot-first"], selected: "bot-old", botsLongRunning: ["bot-old": "s-old", "bot-other": "s-other"]))
    let vm = makeLongRunningProjectionViewModel(dir: dir, lister: StaticSessionLister(sessions: []), store: store, botsJSON: #"""
        {"name":"bot-first","sessionId":"s-first","status":"active"},
        {"name":"bot-other","sessionId":"s-other","status":"active","labels":["long-running"],"previousNames":["bot-old"]}
        """#)
    defer { vm.stop() }
    #expect(await vm.refreshNow().failure == nil)
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.bots, "bot-first"))
    #expect(store.load().listState(.bots).selected == "bot-first")
}

@Test @MainActor func renamingShadowedLongRunningBotDoesNotSelectItOverTheProjectedSession() async throws {
    let dir = makeTempDir("pf-lr-rename-shadowed")
    defer { try? FileManager.default.removeItem(at: dir) }
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-session", sessionId: "s-shared", hasLiveWorker: true),
    ])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(selected: "s-shared", botsSessions: ["s-shared"], botsLongRunning: ["s-shared": "s-bot"]))
    let vm = makeLongRunningProjectionViewModel(dir: dir, lister: lister, store: store, botsJSON: #"""
        {"name":"s-shared","sessionId":"s-bot","status":"active","labels":["long-running"]}
        """#)
    defer { vm.stop() }
    #expect(await vm.refreshNow().failure == nil)
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.sessions, "s-shared"))
    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name":"bot-renamed","sessionId":"s-bot","status":"active","labels":["long-running"],"previousNames":["s-shared"]}
        """#)
    #expect(await vm.refreshNow().failure == nil)
    #expect(vm.recentEntries.map(\.key) == ["bot-renamed"])
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.sessions, "s-shared"))
    #expect(store.load().listState(.bots).selected == "s-shared")
    let renamed = try #require(vm.recentEntries.first { $0.key == "bot-renamed" })
    vm.setShownInBots(false, for: renamed)
    #expect(await vm.refreshNow().failure == nil)
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.sessions, "s-shared"))
}

@Test @MainActor func longRunningProjectionEmptyLeavesBotsAndLUnchanged() async throws {
    let dir = makeTempDir("pf-lr-empty")
    defer { try? FileManager.default.removeItem(at: dir) }
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-alpha", sessionId: "s-alpha", hasLiveWorker: true),
    ])
    let vm = makeLongRunningProjectionViewModel(
        dir: dir,
        lister: lister,
        botsJSON: #"{"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"}"#
    )
    defer { vm.stop() }
    #expect(await vm.refreshNow().failure == nil)
    #expect(vm.recentEntries.filter { $0.kind == .longRunning }.isEmpty)
    #expect(vm.visibleEntries.map(\.key) == ["bot-alpha"])
    vm.setVisibleList(.longRunning)
    #expect(vm.visibleEntries.isEmpty)
    #expect(vm.tabCounts(for: .longRunning) == SidebarTabCounts.zero)
}
