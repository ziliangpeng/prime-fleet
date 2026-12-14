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

    private let lock = NSLock()
    private var records: [SentRecord] = []
    private var sendGate: CheckedContinuation<Void, Error>?
    private var sendStarted: CheckedContinuation<Void, Never>?
    private var holdNextSend = false

    private var wakeGate: CheckedContinuation<String, Error>?
    private var wakeStarted: CheckedContinuation<Void, Never>?
    private var holdNextWake = false
    private var defaultWakeID = "w-woken"

    var sent: [SentRecord] { lock.withLock { records } }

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
}

private final class StreamingAttacher: SessionAttacher, @unchecked Sendable {
    private final class ReadyHandle: AttachedSessionHandle, @unchecked Sendable {
        let onStart: @Sendable () -> Void
        init(onStart: @escaping @Sendable () -> Void) { self.onStart = onStart }
        func startDeliveringEvents() { onStart() }
        func detach() async {}
    }

    private let lock = NSLock()
    private var handlers: [String: @Sendable (DaemonEventFrame) -> Void] = [:]
    private var started: Set<String> = []
    private var waiters: [String: CheckedContinuation<Void, Never>] = [:]

    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        lock.withLock { handlers[activeSessionId] = onEvent }
        let handle = ReadyHandle { [weak self] in
            guard let self else { return }
            let waiter: CheckedContinuation<Void, Never>? = self.lock.withLock {
                self.started.insert(activeSessionId)
                return self.waiters.removeValue(forKey: activeSessionId)
            }
            waiter?.resume()
        }
        return AttachResult(
            snapshot: DaemonSnapshot(
                activeSessionId: activeSessionId,
                sessionFile: nil,
                snapshot: .object([:]),
                messages: [],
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

@Test @MainActor func perTabPinOrderSortSelectionShortcutsAndSendTimesStayIndependentAcrossReload() async throws {
    let dir = makeTempDir("pf-bslc-pertab")
    defer { try? FileManager.default.removeItem(at: dir) }

    let t1 = isoDate("2026-01-01T00:01:00Z")
    let t2 = isoDate("2026-01-01T00:02:00Z")
    let t3 = isoDate("2026-01-01T00:03:00Z")
    let sentTime = isoDate("2026-01-01T00:10:00Z")

    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-b1", "sessionId": "s-b1", "status": "active"},
        {"name": "bot-l1", "sessionId": "s-l1", "status": "active", "labels": ["long-running"]},
        {"name": "bot-l2", "sessionId": "s-l2", "status": "active", "labels": ["long-running"]},
        {"name": "bot-c1", "sessionId": "s-c1", "status": "active", "labels": ["cron"]},
        {"name": "bot-c2", "sessionId": "s-c2", "status": "active", "labels": ["cron"]}
    """#)
    let lister = StaticSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "w-b1", sessionId: "s-b1", hasLiveWorker: true, lastActivityAt: t1),
        DaemonSessionInfo(activeSessionId: "w-s1", sessionId: "s-plain1", name: "plain-1", hasLiveWorker: true, lastActivityAt: t2),
        DaemonSessionInfo(activeSessionId: "w-l1", sessionId: "s-l1", hasLiveWorker: true, lastActivityAt: t1),
        DaemonSessionInfo(activeSessionId: "w-l2", sessionId: "s-l2", hasLiveWorker: true, lastActivityAt: t3),
        DaemonSessionInfo(activeSessionId: "w-c1", sessionId: "s-c1", hasLiveWorker: true, lastActivityAt: t2),
        DaemonSessionInfo(activeSessionId: "w-c2", sessionId: "s-c2", hasLiveWorker: true, lastActivityAt: t1),
    ])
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

    // B stays unpinned; Sessions menu noun is "Session".
    #expect(vm.pinnedEntries.isEmpty)
    vm.setVisibleList(.sessions)
    #expect(vm.goToMenuTitle(position: 1) == "Go to Session 1 — plain-1")

    // L: pin both rows, reorder manually, then sort pinned by lastActivityAt (t3 > t1).
    vm.setVisibleList(.longRunning)
    #expect(vm.goToMenuTitle(position: 1).hasPrefix("Go to Bot 1 —"))
    vm.pin("bot-l1")
    vm.pin("bot-l2")
    #expect(vm.pinnedEntries.map(\.key) == ["bot-l1", "bot-l2"])
    #expect(vm.shortcutNumber(for: vm.pinnedEntries[0]) == 1)
    #expect(vm.shortcutNumber(for: vm.pinnedEntries[1]) == 2)

    vm.movePinned(fromOffsets: IndexSet(integer: 1), toOffset: 0)
    #expect(vm.pinnedEntries.map(\.key) == ["bot-l2", "bot-l1"])

    // Move back, then test sortPinnedByLastActivity (newest t3 first -> bot-l2, bot-l1).
    vm.movePinned(fromOffsets: IndexSet(integer: 1), toOffset: 0)
    #expect(vm.pinnedEntries.map(\.key) == ["bot-l1", "bot-l2"])
    vm.sortPinnedByLastActivity()
    #expect(vm.pinnedEntries.map(\.key) == ["bot-l2", "bot-l1"])

    vm.select(atSidebarIndex: 1)
    #expect(vm.selectedKey == "bot-l1")
    vm.setDraft("ping long", for: "bot-l1")
    await vm.sendMessage(for: "bot-l1")

    // C: independent pin, unpin, selection, and shortcut indexing.
    vm.setVisibleList(.cron)
    #expect(vm.pinnedEntries.isEmpty)
    #expect(vm.goToMenuTitle(position: 1).hasPrefix("Go to Bot 1 —"))
    vm.pin("bot-c2")
    #expect(vm.pinnedEntries.map(\.key) == ["bot-c2"])
    vm.select(atSidebarIndex: 1)
    #expect(vm.selectedKey == "bot-c1")
    vm.unpin("bot-c2")
    #expect(vm.pinnedEntries.isEmpty)
    vm.pin("bot-c1")
    vm.stop()

    // Reload into a fresh FleetViewModel and verify zero cross-tab leakage.
    let persisted = store.load()
    #expect(persisted.listState(.bots).pinned.isEmpty)
    #expect(persisted.sessionsList.pinned.isEmpty)
    #expect(persisted.longRunningList.pinned == ["bot-l2", "bot-l1"])
    #expect(persisted.longRunningList.selected == "bot-l1")
    #expect(persisted.longRunningList.lastSentAt["bot-l1"] == sentTime)
    #expect(persisted.listState(.bots).lastSentAt["bot-l1"] == nil)
    #expect(persisted.cronList.pinned == ["bot-c1"])
    #expect(persisted.cronList.selected == "bot-c1")

    let reloaded = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopAttacher(),
        sender: sender
    )
    defer { reloaded.stop() }
    await reloaded.refreshNow()
    #expect(reloaded.visibleList == .cron)
    #expect(reloaded.pinnedEntries.map(\.key) == ["bot-c1"])
    reloaded.setVisibleList(.longRunning)
    #expect(reloaded.pinnedEntries.map(\.key) == ["bot-l2", "bot-l1"])
    #expect(reloaded.selectedKey == "bot-l1")
    reloaded.setVisibleList(.bots)
    #expect(reloaded.pinnedEntries.isEmpty)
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
    let lister = StaticSessionLister(sessions: [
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
    await vm.reinstateBot("lr-a")
    await vm.reinstateBot("cron-only")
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

    // B -> L: no duplicates, B falls back to bot-stay, draft follows bot-mover into L.
    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-mover", "sessionId": "s-mover", "status": "active", "labels": ["long-running"]},
        {"name": "bot-stay", "sessionId": "s-stay", "status": "active"}
    """#)
    await vm.refreshNow()
    #expect(vm.tabCounts(for: .bots).total == 1)
    #expect(vm.tabCounts(for: .longRunning).total == 1)
    #expect(vm.tabCounts(for: .cron).total == 0)
    #expect(vm.selectedKey == "bot-stay")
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

// MARK: - Live tabCounts transitions, new session from L/C, and Agent Effort on L/C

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

@Test @MainActor func agentEffortDefaultsToBalancedAndConvertsPlainSessionsIntoLongRunningAndCron() async throws {
    let dir = makeTempDir("pf-bslc-effort")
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

    // Existing L and C bots default to Balanced; plain sessions default to Interactive.
    vm.setVisibleList(.longRunning)
    #expect(vm.selectedEntry.map { vm.agentEffort(for: $0) } == .balanced)
    vm.setVisibleList(.cron)
    #expect(vm.selectedEntry.map { vm.agentEffort(for: $0) } == .balanced)
    vm.setVisibleList(.sessions)
    let plainL = vm.visibleEntries.first { $0.key == "s-conv-l" }!
    let plainC = vm.visibleEntries.first { $0.key == "s-conv-c" }!
    #expect(vm.agentEffort(for: plainL) == .interactive)
    #expect(vm.agentEffort(for: plainC) == .interactive)

    // Convert those two plain sessions directly into an L bot and a C bot in fleet.json.
    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-l-init", "sessionId": "s-l-init", "status": "active", "labels": ["long-running"]},
        {"name": "bot-c-init", "sessionId": "s-c-init", "status": "active", "labels": ["cron"]},
        {"name": "bot-conv-l", "sessionId": "s-conv-l", "status": "active", "labels": ["long-running"]},
        {"name": "bot-conv-c", "sessionId": "s-conv-c", "status": "active", "labels": ["cron"]}
    """#)
    await vm.refreshNow()

    vm.setVisibleList(.longRunning)
    let convertedL = vm.visibleEntries.first { $0.key == "bot-conv-l" }!
    #expect(vm.agentEffort(for: convertedL) == .balanced)

    vm.setVisibleList(.cron)
    let convertedC = vm.visibleEntries.first { $0.key == "bot-conv-c" }!
    #expect(vm.agentEffort(for: convertedC) == .balanced)

    let persisted = store.load()
    #expect(persisted.pendingBalancedSessionIDs.contains("s-conv-l"))
    #expect(persisted.pendingBalancedSessionIDs.contains("s-conv-c"))
}

