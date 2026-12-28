import Foundation
import Testing
@testable import FleetCore

// View-model unit tests and end-to-end fake-daemon integration tests for issue #6
// (requirements/system.md).
// All daemon interactions go through fakes; no real daemon is ever contacted.

private func makeTempDir(_ prefix: String = "pf-vm") -> URL {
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

private func waitUntil(
    // Stall guard, not a timing budget (#501): scheduling starvation
    // expires short-bounded waiters together — the deliberate load-50 run of
    // #500's full suite failed the generation-ring wait here while the same
    // tree passed standalone. 55 s absorbs that tier (matches the #500/#507
    // hardened helpers).
    timeout: TimeInterval = 55,
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() {
            return true
        }
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    return await condition()
}

// MARK: - In-memory fakes

private final class FakeSessionLister: SessionLister, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [DaemonSessionInfo]
    private var failure: Error?

    init(sessions: [DaemonSessionInfo] = [], failure: Error? = nil) {
        self.sessions = sessions
        self.failure = failure
    }

    func setSessions(_ sessions: [DaemonSessionInfo]) {
        lock.withLock { self.sessions = sessions }
    }

    func setFailure(_ failure: Error?) {
        lock.withLock { self.failure = failure }
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        try lock.withLock {
            if let failure { throw failure }
            return sessions
        }
    }
}

private final class FakeAttachedHandle: AttachedSessionHandle, @unchecked Sendable {
    private let lock = NSLock()
    private let onEvent: @Sendable (DaemonEventFrame) -> Void
    private let onDisconnect: @Sendable () -> Void
    private var started = false
    private(set) var detached = false

    init(
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) {
        self.onEvent = onEvent
        self.onDisconnect = onDisconnect
    }

    func startDeliveringEvents() {
        lock.withLock { started = true }
    }

    func detach() async {
        lock.withLock { detached = true }
    }

    func sendEvent(_ frame: DaemonEventFrame) {
        let canSend = lock.withLock { started && !detached }
        if canSend { onEvent(frame) }
    }

    func isDetached() -> Bool {
        lock.withLock { detached }
    }

    func triggerDisconnect() {
        let canSend = lock.withLock { started && !detached }
        if canSend { onDisconnect() }
    }
}

private final class FakeSessionAttacher: SessionAttacher, @unchecked Sendable {
    struct Call: Sendable {
        let activeSessionId: String
        let resumeCursor: ResumeCursor?
        let durableSessionId: String?
    }

    private let lock = NSLock()
    private var snapshots: [String: DaemonSnapshot]
    private var failure: Error?
    private var recordedCalls: [Call] = []
    private var latestHandles: [String: FakeAttachedHandle] = [:]
    private var holdsNextAttach = false
    private var heldReleases: [CheckedContinuation<Void, Never>] = []

    init(snapshots: [String: DaemonSnapshot] = [:]) {
        self.snapshots = snapshots
    }

    func setSnapshot(_ snapshot: DaemonSnapshot, for activeSessionId: String) {
        lock.withLock { snapshots[activeSessionId] = snapshot }
    }

    func setFailure(_ failure: Error?) {
        lock.withLock { self.failure = failure }
    }

    func calls() -> [Call] {
        lock.withLock { recordedCalls }
    }

    func latestHandle(for activeSessionId: String) -> FakeAttachedHandle? {
        lock.withLock { latestHandles[activeSessionId] }
    }

    /// Hold the next attach's response until `releaseHeldAttach()` (#331
    /// commit-staleness tests: the result arrives after the world moved on).
    func holdNextAttach() {
        lock.withLock { holdsNextAttach = true }
    }

    /// True once a held attach has parked on its release continuation, so a
    /// test can wait for the park before releasing (a release that lands
    /// between the hold request and the park is lost and parks the attach
    /// forever).
    func hasHeldAttach() -> Bool {
        lock.withLock { !heldReleases.isEmpty }
    }

    func releaseHeldAttach() {
        let held: [CheckedContinuation<Void, Never>] = lock.withLock {
            holdsNextAttach = false
            let continuations = heldReleases
            heldReleases = []
            return continuations
        }
        held.forEach { $0.resume() }
    }

    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        try await attachRecorded(
            activeSessionId: activeSessionId, resumeCursor: resumeCursor, durableSessionId: nil,
            onEvent: onEvent, onDisconnect: onDisconnect)
    }

    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        trace: AttachTrace?,
        durableSessionId: String?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        try await attachRecorded(
            activeSessionId: activeSessionId, resumeCursor: resumeCursor, durableSessionId: durableSessionId,
            onEvent: onEvent, onDisconnect: onDisconnect)
    }

    private func attachRecorded(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        durableSessionId: String?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        let (snapshot, failure, hold): (DaemonSnapshot?, Error?, Bool) = lock.withLock {
            recordedCalls.append(Call(activeSessionId: activeSessionId, resumeCursor: resumeCursor,
                                      durableSessionId: durableSessionId))
            return (snapshots[activeSessionId], self.failure, holdsNextAttach)
        }
        // The handle exists before an optional hold so tests can observe the
        // held attachment's handle while its result is still in flight.
        let handle = FakeAttachedHandle(onEvent: onEvent, onDisconnect: onDisconnect)
        lock.withLock { latestHandles[activeSessionId] = handle }
        if hold {
            lock.withLock { holdsNextAttach = false }
            await withCheckedContinuation { continuation in
                lock.withLock { heldReleases.append(continuation) }
            }
        }
        if let failure { throw failure }
        guard let snapshot else {
            throw DaemonClient.ClientError.daemonRefusal("attach", "no such session")
        }
        return AttachResult(snapshot: snapshot, handle: handle)
    }
}

private func fakeSnapshot(
    sessionId: String,
    messages: [JSONValue] = [],
    working: Bool = false,
    sequence: UInt64 = 1,
    generation: String = "g1"
) -> DaemonSnapshot {
    DaemonSnapshot(
        activeSessionId: sessionId,
        sessionFile: "/tmp/\(sessionId).jsonl",
        snapshot: .object([
            "state": .object([
                "status": .string(working ? "working" : "idle"),
                "isStreaming": .bool(working),
            ]),
        ]),
        messages: messages,
        lastEventSequence: sequence,
        lastEventGeneration: generation,
        chunkCount: 1
    )
}

// MARK: - Quick replies

private actor QuickReplySender: SessionSender {
    struct Send: Equatable, Sendable {
        let activeSessionId: String
        let message: String
        let mode: SendMode
    }

    private(set) var sends: [Send] = []
    private(set) var openedPaths: [String] = []
    private let beforeSendReturns: @Sendable () async throws -> Void
    private let beforeOpenReturns: @Sendable () async -> Void

    init(
        beforeSendReturns: @escaping @Sendable () async throws -> Void = {},
        beforeOpenReturns: @escaping @Sendable () async -> Void = {}
    ) {
        self.beforeSendReturns = beforeSendReturns
        self.beforeOpenReturns = beforeOpenReturns
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        sends.append(Send(activeSessionId: activeSessionId, message: message, mode: mode))
        if sends.count == 1 { try await beforeSendReturns() }
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        openedPaths.append(sessionPath)
        if openedPaths.count == 1 { await beforeOpenReturns() }
        return "woken-beta"
    }
}

@MainActor
private func makeQuickReplyViewModel(sender: QuickReplySender, dir: URL) async throws -> FleetViewModel {
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-beta", "status": "active"}
    """#)
    let lister = FakeSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: "fake-alpha", activity: "idle", hasLiveWorker: true),
    ])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(selected: "bot-alpha"))
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: FakeSessionAttacher(snapshots: ["live-alpha": fakeSnapshot(sessionId: "live-alpha")]),
        sender: sender,
        sessionPath: { dir.appendingPathComponent("\($0).jsonl").path }
    )
    await vm.refreshNow()
    return vm
}

@Test @MainActor func quickReplySendsToSelectedOnlineRowAndPreservesDraft() async throws {
    let sender = QuickReplySender()
    let vm = try await makeQuickReplyViewModel(sender: sender, dir: makeTempDir())
    defer { vm.stop() }
    let draft = "  An unfinished draft\n"
    vm.setDraft(draft, for: "bot-alpha")

    #expect(vm.selectedKey == "bot-alpha")
    #expect(vm.canSendQuickReply(for: "bot-alpha"))
    await vm.sendQuickReply("  OK\n")

    #expect(await sender.sends == [.init(activeSessionId: "live-alpha", message: "OK", mode: .steer)])
    #expect(await sender.openedPaths.isEmpty)
    #expect(vm.draft(for: "bot-alpha") == draft)
    #expect(vm.pendingMessages(for: "bot-alpha").map(\.text) == ["OK"])
    #expect(vm.sendError(for: "bot-alpha") == nil)
}

@Test @MainActor func quickReplyFailureShowsErrorWithoutTouchingDraft() async throws {
    let sender = QuickReplySender(beforeSendReturns: {
        throw DaemonClient.ClientError.daemonRefusal("prompt", "Fake send failure")
    })
    let vm = try await makeQuickReplyViewModel(sender: sender, dir: makeTempDir())
    defer { vm.stop() }
    let draft = "  Leave this draft alone\n"
    vm.setDraft(draft, for: "bot-alpha")

    await vm.sendQuickReply("OK", for: "bot-alpha")

    #expect(vm.draft(for: "bot-alpha") == draft)
    #expect(vm.sendError(for: "bot-alpha")?.contains("Fake send failure") == true)
    #expect(vm.pendingMessages(for: "bot-alpha").isEmpty)
    #expect(vm.canSendQuickReply(for: "bot-alpha"))
}

@Test @MainActor func quickReplyWakesOfflineTargetBeforeDelivery() async throws {
    let dir = makeTempDir()
    let openGate = AsyncStream<Void>.makeStream()
    let sender = QuickReplySender(beforeOpenReturns: {
        for await _ in openGate.stream { }
    })
    let vm = try await makeQuickReplyViewModel(sender: sender, dir: dir)
    defer { vm.stop() }
    vm.setDraft("Draft for another row", for: "bot-beta")

    #expect(vm.selectedKey == "bot-alpha")
    #expect(vm.canSendQuickReply(for: "bot-beta"))
    let reply = Task { await vm.sendQuickReply("OK", for: "bot-beta", mode: .followUp) }
    #expect(await waitUntil { vm.isWaking("bot-beta") })
    #expect(await sender.sends.isEmpty)
    #expect(!vm.canSendQuickReply(for: "bot-beta"))
    await vm.sendQuickReply("OK", for: "bot-beta")
    openGate.continuation.finish()
    await reply.value

    #expect(await sender.openedPaths == [dir.appendingPathComponent("fake-beta.jsonl").path])
    #expect(await sender.sends == [.init(activeSessionId: "woken-beta", message: "OK", mode: .followUp)])
    #expect(!vm.isWaking("bot-beta"))
    #expect(vm.draft(for: "bot-beta") == "Draft for another row")
}

@Test @MainActor func quickReplyIgnoresBlankTextAndMissingTarget() async throws {
    let sender = QuickReplySender()
    let vm = try await makeQuickReplyViewModel(sender: sender, dir: makeTempDir())
    defer { vm.stop() }

    #expect(!vm.canSendQuickReply(for: "bot-missing"))
    await vm.sendQuickReply("OK", for: "bot-missing")
    await vm.sendQuickReply("", for: "bot-alpha")
    await vm.sendQuickReply(" \t\n", for: "bot-beta")

    #expect(await sender.sends.isEmpty)
    #expect(await sender.openedPaths.isEmpty)
    #expect(vm.pendingMessages(for: "bot-alpha").isEmpty)
    #expect(vm.pendingMessages(for: "bot-beta").isEmpty)
}

@Test @MainActor func quickReplyRejectsDuplicateWhileSendIsInFlight() async throws {
    let sendGate = AsyncStream<Void>.makeStream()
    let sender = QuickReplySender(beforeSendReturns: {
        for await _ in sendGate.stream { }
    })
    let vm = try await makeQuickReplyViewModel(sender: sender, dir: makeTempDir())
    defer { vm.stop() }

    let first = Task { await vm.sendQuickReply("OK", for: "bot-alpha") }
    #expect(await waitUntil { vm.isSending("bot-alpha") })
    #expect(!vm.canSendQuickReply(for: "bot-alpha"))

    await vm.sendQuickReply("OK", for: "bot-alpha")
    sendGate.continuation.finish()
    await first.value

    #expect(await sender.sends == [.init(activeSessionId: "live-alpha", message: "OK", mode: .steer)])
    #expect(vm.pendingMessages(for: "bot-alpha").count == 1)
    #expect(vm.canSendQuickReply(for: "bot-alpha"))
}

// MARK: - Sidebar ordering, pinning, drag reorder, and restart persistence

@Test @MainActor func sidebarVisibilityChangesSurviveRestart() throws {
    let dir = makeTempDir("pf-sidebar-visibility")
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(selected: "bot-alpha"))
    let roster = RosterService(fleetFile: writeFleetJSON(dir, botsJSON: ""), lister: FakeSessionLister())
    func restart() -> FleetViewModel {
        FleetViewModel(store: store, rosterService: roster, attacher: FakeSessionAttacher())
    }

    let initial = restart()
    #expect(initial.isSidebarVisible)
    initial.toggleSidebar()
    #expect(!initial.isSidebarVisible)

    let hidden = restart()
    #expect(!hidden.isSidebarVisible)
    #expect(hidden.state.selected == "bot-alpha")
    hidden.setSidebarVisible(true)
    #expect(hidden.isSidebarVisible)

    let shown = restart()
    #expect(shown.isSidebarVisible)
    #expect(shown.state.sidebarVisible == true)
    shown.setSidebarVisible(false)
    #expect(!restart().isSidebarVisible)
}

@Test @MainActor func pinnedOrderLockFollowsActivityThenKeepsVisibleSlotsWithoutReselecting() async throws {
    let dir = makeTempDir("pf-pinned-order-lock")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let t1 = isoDate("2026-01-01T00:00:00Z")
    let t2 = t1.addingTimeInterval(10)
    let t3 = t2.addingTimeInterval(10)
    let t4 = t3.addingTimeInterval(10)
    let clock = t4.addingTimeInterval(10)
    let alreadySeen = clock.addingTimeInterval(10)
    let alpha = "fake-session-alpha"
    let beta = "fake-session-beta"
    let absent = "fake-session-absent"
    let otherAbsent = "fake-session-other-absent"
    let originalPins = [alpha, absent, beta, otherAbsent]
    let botPins = ["bot-alpha", "bot-beta"]
    try store.save(AppState(
        pinned: botPins,
        lastSeenAt: ["bot-alpha": alreadySeen],
        selected: "bot-alpha",
        sessionsList: SidebarListState(pinned: originalPins, lastSeenAt: [alpha: alreadySeen], selected: alpha),
        sidebarList: .sessions
    ))
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-bot-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-bot-beta", "status": "active"}
    """#)
    func session(_ key: String, at date: Date) -> DaemonSessionInfo {
        DaemonSessionInfo(activeSessionId: key, sessionId: key, name: key, activity: "idle",
                          hasLiveWorker: true, lastActivityAt: date)
    }
    let botSessions = [session("fake-bot-alpha", at: t1), session("fake-bot-beta", at: t3)]
    let lister = FakeSessionLister(sessions: botSessions + [session(alpha, at: t1), session(beta, at: t2)])
    let attacher = FakeSessionAttacher(snapshots: [alpha: fakeSnapshot(sessionId: alpha)])
    let vm = FleetViewModel(store: store, rosterService: RosterService(fleetFile: fleetFile, lister: lister),
                            attacher: attacher, now: { clock })
    defer { vm.stop() }
    await vm.refreshNow()
    try #require(await waitUntil { vm.connectionState == .attached && vm.conversation.activeSessionId == alpha })
    let selectedID = SidebarEntryID(.sessions, alpha)
    let draft = "An unfinished fake draft"
    vm.setDraft(draft, for: alpha)
    #expect(vm.isPinnedOrderLocked)
    #expect(vm.pinnedEntries.map(\.key) == [alpha, beta])
    vm.togglePinnedOrderLock(for: .bots) // A stale header action must do nothing.
    #expect(vm.isPinnedOrderLocked)

    vm.togglePinnedOrderLock(for: .sessions)
    #expect(!vm.isPinnedOrderLocked)
    #expect(vm.pinnedEntries.map(\.key) == [beta, alpha])
    #expect(vm.entry(atSidebarIndex: 0)?.key == beta)
    #expect(vm.shortcutNumber(for: try #require(vm.selectedEntry)) == 2)
    #expect(vm.goToMenuTitle(position: 1) == "Go to Session 1 — \(beta)")
    vm.select(atSidebarIndex: 1) // This position would select beta in saved manual order.
    #expect(vm.selectedEntry?.listID == selectedID)
    let unlockedState = store.load().sessionsList
    #expect(unlockedState.pinned == originalPins)
    #expect(!unlockedState.pinnedOrderLocked)
    let oldModification = Date(timeIntervalSince1970: 60)
    try FileManager.default.setAttributes([.modificationDate: oldModification], ofItemAtPath: store.url.path)

    lister.setSessions(botSessions + [session(alpha, at: t3), session(beta, at: t2)])
    await vm.refreshNow()
    #expect(vm.pinnedEntries.map(\.key) == [alpha, beta])
    #expect(vm.shortcutNumber(for: try #require(vm.selectedEntry)) == 1)

    lister.setFailure(DaemonClient.ClientError.connectFailed("/tmp/missing.sock"))
    lister.setSessions(botSessions + [session(alpha, at: t3), session(beta, at: t4)])
    await vm.refreshNow()
    #expect(vm.rosterFailure != nil)
    #expect(!vm.isPinnedOrderLocked)
    #expect(vm.pinnedEntries.map(\.key) == [alpha, beta])

    lister.setFailure(nil)
    await vm.refreshNow()
    #expect(vm.rosterFailure == nil)
    #expect(vm.pinnedEntries.map(\.key) == [beta, alpha])
    #expect(store.load().sessionsList == unlockedState)
    let modification = try store.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    #expect(modification == oldModification)

    vm.togglePinnedOrderLock(for: .sessions)
    #expect(vm.isPinnedOrderLocked)
    #expect(vm.pinnedEntries.map(\.key) == [beta, alpha])
    #expect(store.load().sessionsList.pinned == [beta, absent, alpha, otherAbsent])
    #expect(store.load().sessionsList.pinnedOrderLocked)

    lister.setSessions(botSessions + [session(alpha, at: t4), session(beta, at: t1), session(absent, at: t2)])
    await vm.refreshNow()
    #expect(vm.pinnedEntries.map(\.key) == [beta, absent, alpha])
    #expect(vm.selectedEntry?.listID == selectedID)
    #expect(vm.conversation.activeSessionId == alpha)
    #expect(vm.connectionState == .attached)
    #expect(vm.draft(for: alpha) == draft)
    #expect(attacher.calls().map(\.activeSessionId) == [alpha])

    vm.setVisibleList(.bots)
    #expect(vm.isPinnedOrderLocked)
    #expect(vm.pinnedEntries.map(\.key) == botPins)
    #expect(store.load().pinned == botPins)
}

@Test @MainActor func pinnedOrderLockDragAndPinShortcutOnlyChangeModeOnAnActualMove() async throws {
    let dir = makeTempDir("pf-pinned-order-drag")
    defer { try? FileManager.default.removeItem(at: dir) }
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-beta", "status": "active"},
        {"name": "bot-gamma", "sessionId": "fake-gamma", "status": "active"}
    """#)
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let pins = ["bot-alpha", "bot-absent", "bot-beta"]
    try store.save(AppState(pinned: pins, selected: "bot-gamma"))
    let t1 = isoDate("2026-01-01T00:00:00Z")
    let lister = FakeSessionLister(sessions: ["fake-alpha", "fake-beta", "fake-gamma"].enumerated().map { offset, key in
        DaemonSessionInfo(activeSessionId: key, sessionId: key, lastActivityAt: t1.addingTimeInterval(Double(offset)))
    })
    let vm = FleetViewModel(store: store, rosterService: RosterService(fleetFile: fleetFile, lister: lister),
                            attacher: FakeSessionAttacher())
    defer { vm.stop() }
    await vm.refreshNow()
    let gamma = SidebarEntryID(.bots, "bot-gamma")

    vm.togglePinnedOrderLock(for: .bots)
    #expect(vm.pinnedEntries.map(\.key) == ["bot-beta", "bot-alpha"])
    vm.movePinned(fromOffsets: IndexSet(integer: 0), toOffset: 1)
    vm.movePinned(fromOffsets: IndexSet(integer: 3), toOffset: 0)
    #expect(vm.pinnedEntries.map(\.key) == ["bot-beta", "bot-alpha"])
    #expect(!vm.isPinnedOrderLocked)
    #expect(!store.load().pinnedOrderLocked)
    #expect(store.load().pinned == pins)

    vm.togglePinSelected()
    #expect(vm.pinnedEntries.map(\.key) == ["bot-gamma", "bot-beta", "bot-alpha"])
    #expect(vm.selectedEntry?.listID == gamma)
    #expect(!vm.isPinnedOrderLocked)
    #expect(store.load().pinned == pins + ["bot-gamma"])
    vm.togglePinSelected()
    #expect(vm.recentEntries.first?.listID == gamma)
    #expect(vm.selectedEntry?.listID == gamma)
    #expect(!vm.isPinnedOrderLocked)

    // The move is real relative to the activity order, even though it restores the old manual order.
    vm.movePinned(fromOffsets: IndexSet(integer: 0), toOffset: 2)
    #expect(vm.pinnedEntries.map(\.key) == ["bot-alpha", "bot-beta"])
    #expect(vm.isPinnedOrderLocked)
    #expect(store.load().pinned == pins)
    #expect(store.load().pinnedOrderLocked)
    #expect(vm.selectedEntry?.listID == gamma)

    vm.togglePinSelected()
    #expect(vm.pinnedEntries.map(\.key) == ["bot-alpha", "bot-beta", "bot-gamma"])
    #expect(vm.selectedEntry?.listID == gamma)
    #expect(vm.isPinnedOrderLocked)

    vm.togglePinnedOrderLock(for: .bots)
    vm.togglePinSelected()
    vm.select("bot-beta")
    vm.togglePinSelected()
    #expect(vm.pinnedEntries.map(\.key) == ["bot-alpha"])
    vm.togglePinnedOrderLock(for: .bots)
    vm.movePinned(fromOffsets: IndexSet(integer: 0), toOffset: 1)
    #expect(!vm.isPinnedOrderLocked)
    #expect(!store.load().pinnedOrderLocked)
    #expect(store.load().pinned == ["bot-alpha", "bot-absent"])
    vm.select("bot-alpha")
    vm.togglePinSelected()
    #expect(vm.pinnedEntries.isEmpty)
    vm.togglePinnedOrderLock(for: .bots)
    #expect(!vm.isPinnedOrderLocked)
    #expect(!store.load().pinnedOrderLocked)
    #expect(store.load().pinned == ["bot-absent"])
}

@Test @MainActor func pinnedOrderLockRebirthReordersWhileKeepingTheRowAndReattaching() async throws {
    let dir = makeTempDir("pf-pinned-order-rebirth")
    defer { try? FileManager.default.removeItem(at: dir) }
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-alpha-1", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-beta", "status": "active"}
    """#)
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let pins = ["bot-alpha", "bot-absent", "bot-beta"]
    try store.save(AppState(pinned: pins, selected: "bot-alpha", pinnedOrderLocked: false))
    let old = isoDate("2026-01-01T00:00:00Z")
    let middle = old.addingTimeInterval(10)
    let latest = middle.addingTimeInterval(10)
    func session(_ key: String, at date: Date) -> DaemonSessionInfo {
        DaemonSessionInfo(activeSessionId: "live-\(key)", sessionId: key, activity: "idle",
                          hasLiveWorker: true, lastActivityAt: date)
    }
    let beta = session("fake-beta", at: middle)
    let lister = FakeSessionLister(sessions: [session("fake-alpha-1", at: old), beta])
    let attacher = FakeSessionAttacher(snapshots: [
        "live-fake-alpha-1": fakeSnapshot(sessionId: "live-fake-alpha-1"),
        "live-fake-alpha-2": fakeSnapshot(sessionId: "live-fake-alpha-2")
    ])
    let vm = FleetViewModel(store: store, rosterService: RosterService(fleetFile: fleetFile, lister: lister),
                            attacher: attacher)
    defer { vm.stop() }
    await vm.refreshNow()
    try #require(await waitUntil { vm.connectionState == .attached && vm.conversation.activeSessionId == "live-fake-alpha-1" })
    let alpha = SidebarEntryID(.bots, "bot-alpha")
    #expect(vm.pinnedEntries.map(\.key) == ["bot-beta", "bot-alpha"])
    #expect(vm.selectedEntry?.listID == alpha)

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-alpha-2", "status": "active", "previousSessionIds": ["fake-alpha-1"]},
        {"name": "bot-beta", "sessionId": "fake-beta", "status": "active"}
    """#)
    lister.setSessions([session("fake-alpha-2", at: latest), beta])
    await vm.refreshNow()
    try #require(await waitUntil { vm.connectionState == .attached && vm.conversation.activeSessionId == "live-fake-alpha-2" })
    #expect(vm.selectedEntry?.listID == alpha)
    #expect(vm.selectedEntry?.durableSessionId == "fake-alpha-2")
    #expect(vm.pinnedEntries.map(\.key) == ["bot-alpha", "bot-beta"])
    #expect(attacher.calls().map(\.activeSessionId) == ["live-fake-alpha-1", "live-fake-alpha-2"])
    #expect(!vm.isPinnedOrderLocked)
    #expect(!store.load().pinnedOrderLocked)
    #expect(store.load().pinned == pins)
}

@Test @MainActor func sidebarOrderMatchesStateAndPinsSurviveRestart() async throws {
    let dir = makeTempDir("pf-pins")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"},
        {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"},
        {"name": "bot-retired", "sessionId": "fake-session-retired", "status": "retired"}
    """#)

    let storeURL = dir.appendingPathComponent("state.json")
    let store = StateStore(url: storeURL)
    let initialState = AppState(
        pinned: ["bot-gamma", "bot-retired", "bot-alpha"],
        lastSentAt: ["bot-beta": isoDate("2026-01-03T00:00:00Z")],
        selected: "bot-alpha"
    )
    try store.save(initialState)

    let lister = FakeSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "fake-session-alpha", sessionId: "fake-session-alpha", activity: "idle", hasLiveWorker: true, lastActivityAt: isoDate("2026-01-01T00:00:00Z")),
        DaemonSessionInfo(activeSessionId: "fake-session-beta", sessionId: "fake-session-beta", activity: "working", hasLiveWorker: true, lastActivityAt: isoDate("2026-01-02T00:00:00Z")),
    ])
    let attacher = FakeSessionAttacher(snapshots: [
        "fake-session-alpha": fakeSnapshot(sessionId: "fake-session-alpha"),
        "fake-session-beta": fakeSnapshot(sessionId: "fake-session-beta", working: true),
    ])

    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher
    )
    await vm.refreshNow()

    // Pinned respects user order and hides retired bots; Recent has bot-beta.
    #expect(vm.pinnedEntries.map(\.key) == ["bot-gamma", "bot-alpha"])
    #expect(vm.recentEntries.map(\.key) == ["bot-beta"])
    #expect(vm.selectedKey == "bot-alpha")

    // Pin bot-beta -> appends to end of Pinned.
    vm.pin("bot-beta")
    #expect(vm.pinnedEntries.map(\.key) == ["bot-gamma", "bot-alpha", "bot-beta"])
    #expect(vm.recentEntries.isEmpty)

    // Drag bot-beta (index 2) to top (offset 0) while preserving retired record in state.pinned.
    vm.movePinned(fromOffsets: IndexSet(integer: 2), toOffset: 0)
    #expect(vm.pinnedEntries.map(\.key) == ["bot-beta", "bot-gamma", "bot-alpha"])
    #expect(vm.state.pinned.contains("bot-retired"))

    // Unpin bot-gamma -> moves to Recent.
    vm.unpin("bot-gamma")
    #expect(vm.pinnedEntries.map(\.key) == ["bot-beta", "bot-alpha"])
    #expect(vm.recentEntries.map(\.key) == ["bot-gamma"])

    vm.stop()

    // Restart: new FleetViewModel with the same StateStore restores exact pins, order, and selection.
    let restarted = FleetViewModel(
        store: StateStore(url: storeURL),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher
    )
    await restarted.refreshNow()
    #expect(restarted.pinnedEntries.map(\.key) == ["bot-beta", "bot-alpha"])
    #expect(restarted.recentEntries.map(\.key) == ["bot-gamma"])
    #expect(restarted.selectedKey == "bot-alpha")
    restarted.stop()
}

@Test @MainActor func togglePinSelectedBotPinsUnpinsPersistsAndIgnoresNoSelection() async throws {
    let dir = makeTempDir("pf-toggle-pin")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"},
        {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
    """#)

    let t1 = isoDate("2026-01-01T00:00:00Z")
    let t2 = isoDate("2026-01-02T00:00:00Z")
    let t3 = isoDate("2026-01-03T00:00:00Z")

    let storeURL = dir.appendingPathComponent("state.json")
    let store = StateStore(url: storeURL)
    try store.save(AppState(
        pinned: ["bot-alpha"],
        lastSentAt: ["bot-beta": t1, "bot-gamma": t2],
        selected: "bot-beta"
    ))

    let lister = FakeSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "fake-session-alpha", sessionId: "fake-session-alpha", activity: "idle", hasLiveWorker: true, lastActivityAt: t3),
        DaemonSessionInfo(activeSessionId: "fake-session-beta", sessionId: "fake-session-beta", activity: "idle", hasLiveWorker: true, lastActivityAt: t2),
        DaemonSessionInfo(activeSessionId: "fake-session-gamma", sessionId: "fake-session-gamma", activity: "idle", hasLiveWorker: true, lastActivityAt: t1),
    ])
    let attacher = FakeSessionAttacher(snapshots: [
        "fake-session-alpha": fakeSnapshot(sessionId: "fake-session-alpha"),
        "fake-session-beta": fakeSnapshot(sessionId: "fake-session-beta"),
        "fake-session-gamma": fakeSnapshot(sessionId: "fake-session-gamma"),
    ])

    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher
    )

    // Before roster loads (no selected bot), toggle is a no-op.
    #expect(vm.selectedEntry == nil)
    #expect(!vm.isSelectedEntryPinned)
    vm.togglePinSelected()
    #expect(vm.state.pinned == ["bot-alpha"])

    await vm.refreshNow()
    #expect(vm.selectedKey == "bot-beta")
    #expect(!vm.isSelectedEntryPinned)
    #expect(vm.pinnedEntries.map(\.key) == ["bot-alpha"])
    #expect(vm.recentEntries.map(\.key) == ["bot-beta", "bot-gamma"])

    // Toggle on unpinned selected bot -> appends to end of Pinned and persists.
    vm.togglePinSelected()
    #expect(vm.isSelectedEntryPinned)
    #expect(vm.selectedKey == "bot-beta")
    #expect(vm.pinnedEntries.map(\.key) == ["bot-alpha", "bot-beta"])
    #expect(vm.recentEntries.map(\.key) == ["bot-gamma"])
    #expect(StateStore(url: storeURL).load().pinned == ["bot-alpha", "bot-beta"])

    // Toggle again on pinned selected bot -> returns to Recent by last activity and persists.
    vm.togglePinSelected()
    #expect(!vm.isSelectedEntryPinned)
    #expect(vm.selectedKey == "bot-beta")
    #expect(vm.pinnedEntries.map(\.key) == ["bot-alpha"])
    #expect(vm.recentEntries.map(\.key) == ["bot-beta", "bot-gamma"])
    #expect(StateStore(url: storeURL).load().pinned == ["bot-alpha"])

    // Toggle on an already-pinned bot (bot-alpha) -> its newer lastActivityAt puts it first in Recent.
    vm.select("bot-alpha")
    #expect(vm.isSelectedEntryPinned)
    vm.togglePinSelected()
    #expect(!vm.isSelectedEntryPinned)
    #expect(vm.pinnedEntries.isEmpty)
    #expect(vm.recentEntries.map(\.key) == ["bot-alpha", "bot-beta", "bot-gamma"])
    #expect(StateStore(url: storeURL).load().pinned.isEmpty)

    // Clear selection -> toggle is a no-op and state stays persisted.
    vm.select(nil)
    #expect(vm.selectedEntry == nil)
    #expect(!vm.isSelectedEntryPinned)
    vm.togglePinSelected()
    #expect(vm.pinnedEntries.isEmpty)
    #expect(StateStore(url: storeURL).load().pinned.isEmpty)

    // Direct togglePin(_:) pins and unpins the named bot.
    vm.togglePin("bot-gamma")
    #expect(vm.pinnedEntries.map(\.key) == ["bot-gamma"])
    vm.togglePin("bot-gamma")
    #expect(vm.pinnedEntries.isEmpty)

    vm.stop()
}

private struct NoopSessionSender: SessionSender {
    func send(activeSessionId: String, message: String, mode: SendMode) async throws {}
    func openSavedSession(sessionPath: String) async throws -> String { "fake-woken" }
}

@Test @MainActor func selectBotAtSidebarIndexFollowsPinnedThenRecentOrderAndUpdatesAfterReorder() async throws {
    let dir = makeTempDir("pf-shortcuts")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"},
        {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"},
        {"name": "bot-delta", "sessionId": "fake-session-delta", "status": "active"},
        {"name": "bot-retired", "sessionId": "fake-session-retired", "status": "retired"}
    """#)

    let t1 = isoDate("2026-01-01T00:00:00Z")
    let t2 = isoDate("2026-01-02T00:00:00Z")
    let t3 = isoDate("2026-01-03T00:00:00Z")
    let t4 = isoDate("2026-01-04T00:00:00Z")

    let storeURL = dir.appendingPathComponent("state.json")
    let store = StateStore(url: storeURL)
    try store.save(AppState(
        pinned: ["bot-gamma", "bot-retired", "bot-alpha"],
        lastSentAt: ["bot-beta": t2],
        lastSeenAt: ["bot-gamma": t3, "bot-alpha": t3, "bot-beta": t1, "bot-delta": t1],
        selected: "bot-gamma"
    ))

    let lister = FakeSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "fake-session-alpha", sessionId: "fake-session-alpha", activity: "idle", hasLiveWorker: true, lastActivityAt: t1),
        DaemonSessionInfo(activeSessionId: "fake-session-beta", sessionId: "fake-session-beta", activity: "idle", hasLiveWorker: true, lastActivityAt: t3),
        DaemonSessionInfo(activeSessionId: "fake-session-gamma", sessionId: "fake-session-gamma", activity: "idle", hasLiveWorker: true, lastActivityAt: t1),
        // bot-delta is offline (not in live daemon list).
    ])
    let attacher = FakeSessionAttacher(snapshots: [
        "fake-session-alpha": fakeSnapshot(sessionId: "fake-session-alpha"),
        "fake-session-beta": fakeSnapshot(sessionId: "fake-session-beta"),
        "fake-session-gamma": fakeSnapshot(sessionId: "fake-session-gamma"),
    ])

    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        sender: NoopSessionSender(),
        now: { t4 }
    )

    // Before roster loads: sidebar is empty and any index is a no-op.
    #expect(vm.visibleEntries.isEmpty)
    #expect(vm.entry(atSidebarIndex: 0) == nil)
    #expect(vm.entry(atSidebarIndex: -1) == nil)
    vm.select(atSidebarIndex: 0)
    #expect(vm.selectedKey == nil)

    await vm.refreshNow()

    // Visible order: Pinned [bot-gamma, bot-alpha] (retired skipped), then Recent [bot-beta, bot-delta].
    #expect(vm.pinnedEntries.map(\.key) == ["bot-gamma", "bot-alpha"])
    #expect(vm.recentEntries.map(\.key) == ["bot-beta", "bot-delta"])
    #expect(vm.visibleEntries.map(\.key) == ["bot-gamma", "bot-alpha", "bot-beta", "bot-delta"])
    #expect(vm.entry(atSidebarIndex: 0)?.key == "bot-gamma")
    #expect(vm.entry(atSidebarIndex: 1)?.key == "bot-alpha")
    #expect(vm.entry(atSidebarIndex: 2)?.key == "bot-beta")
    #expect(vm.entry(atSidebarIndex: 3)?.key == "bot-delta")
    #expect(vm.entry(atSidebarIndex: -1) == nil)
    #expect(vm.entry(atSidebarIndex: 4) == nil)
    #expect(vm.entry(atSidebarIndex: 8) == nil)

    // bot-beta had newer activity (t3 > lastSeenAt t1) while unselected -> unread.
    #expect(vm.isUnread("bot-beta"))

    // Cmd+3 (index 2) -> selects 1st Recent bot (bot-beta), attaches, clears unread, persists, does not reorder Recent.
    vm.select(atSidebarIndex: 2)
    #expect(vm.selectedKey == "bot-beta")
    #expect(!vm.isUnread("bot-beta"))
    #expect(vm.recentEntries.map(\.key) == ["bot-beta", "bot-delta"])
    #expect(StateStore(url: storeURL).load().selected == "bot-beta")
    let attachedBeta = await waitUntil {
        vm.connectionState == .attached && vm.conversation.activeSessionId == "fake-session-beta"
    }
    #expect(attachedBeta)

    // Cmd+4 (index 3) -> selects offline bot-delta.
    vm.select(atSidebarIndex: 3)
    #expect(vm.selectedKey == "bot-delta")
    #expect(vm.connectionState == .offline)

    // Out-of-range indices (negative and beyond list length) are no-ops.
    vm.select(atSidebarIndex: -1)
    vm.select(atSidebarIndex: 4)
    vm.select(atSidebarIndex: 8)
    #expect(vm.selectedKey == "bot-delta")

    // Reorder Pinned (drag bot-alpha before bot-gamma) -> index 0/1 follow the new order.
    vm.movePinned(fromOffsets: IndexSet(integer: 1), toOffset: 0)
    #expect(vm.visibleEntries.map(\.key) == ["bot-alpha", "bot-gamma", "bot-beta", "bot-delta"])
    vm.select(atSidebarIndex: 0)
    #expect(vm.selectedKey == "bot-alpha")
    let attachedAlpha = await waitUntil {
        vm.connectionState == .attached && vm.conversation.activeSessionId == "fake-session-alpha"
    }
    #expect(attachedAlpha)
    vm.select(atSidebarIndex: 1)
    #expect(vm.selectedKey == "bot-gamma")

    // Pin bot-delta and unpin bot-alpha -> Pinned [bot-gamma, bot-delta], Recent [bot-beta, bot-alpha].
    vm.pin("bot-delta")
    vm.unpin("bot-alpha")
    #expect(vm.pinnedEntries.map(\.key) == ["bot-gamma", "bot-delta"])
    #expect(vm.recentEntries.map(\.key) == ["bot-beta", "bot-alpha"])
    vm.select(atSidebarIndex: 1)
    #expect(vm.selectedKey == "bot-delta")
    vm.select(atSidebarIndex: 3)
    #expect(vm.selectedKey == "bot-alpha")

    // Sending to the last row records the send time without changing the visible order.
    vm.setDraft("Hello from test", for: "bot-alpha")
    await vm.sendMessage(for: "bot-alpha")
    #expect(store.load().lastSentAt["bot-alpha"] == t4)
    #expect(vm.recentEntries.map(\.key) == ["bot-beta", "bot-alpha"])
    #expect(vm.visibleEntries.map(\.key) == ["bot-gamma", "bot-delta", "bot-beta", "bot-alpha"])
    vm.select(atSidebarIndex: 2)
    #expect(vm.selectedKey == "bot-beta")
    vm.select(atSidebarIndex: 3)
    #expect(vm.selectedKey == "bot-alpha")

    vm.stop()
}

// MARK: - New, retired, reborn, and renamed bots within one refresh

@Test @MainActor func newRetiredRebornAndRenamedBotsUpdateWithinOneRefresh() async throws {
    let dir = makeTempDir("pf-lifecycle")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-alpha-1", "status": "active"},
        {"name": "bot-old-name", "sessionId": "fake-old-1", "status": "active"}
    """#)

    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(pinned: ["bot-alpha", "bot-old-name"], selected: "bot-alpha"))

    let lister = FakeSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "fake-alpha-1", sessionId: "fake-alpha-1", activity: "idle", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "fake-old-1", sessionId: "fake-old-1", activity: "idle", hasLiveWorker: true),
    ])
    let attacher = FakeSessionAttacher(snapshots: [
        "fake-alpha-1": fakeSnapshot(
            sessionId: "fake-alpha-1",
            messages: [.object(["role": .string("assistant"), "content": .string("Old life")])]
        ),
        "fake-alpha-2": fakeSnapshot(
            sessionId: "fake-alpha-2",
            messages: [.object(["role": .string("assistant"), "content": .string("Reborn life")])]
        ),
        "fake-delta-1": fakeSnapshot(sessionId: "fake-delta-1"),
    ])

    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher
    )
    await vm.refreshNow()
    let attachedFirst = await waitUntil { vm.connectionState == .attached }
    #expect(attachedFirst)
    #expect(vm.conversation.items.count == 1)

    // 1. Rebirth bot-alpha (new sessionId), rename bot-old-name -> bot-renamed, add bot-delta.
    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-alpha-2", "status": "active", "previousSessionIds": ["fake-alpha-1"]},
        {"name": "bot-renamed", "sessionId": "fake-old-1", "status": "active", "previousNames": ["bot-old-name"]},
        {"name": "bot-delta", "sessionId": "fake-delta-1", "status": "active"}
    """#)
    lister.setSessions([
        DaemonSessionInfo(activeSessionId: "fake-alpha-2", sessionId: "fake-alpha-2", activity: "idle", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "fake-old-1", sessionId: "fake-old-1", activity: "idle", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "fake-delta-1", sessionId: "fake-delta-1", activity: "idle", hasLiveWorker: true),
    ])

    await vm.refreshNow()
    let reattached = await waitUntil { vm.conversation.activeSessionId == "fake-alpha-2" }
    #expect(reattached)
    // bot-alpha kept its pin and first position; bot-old-name migrated to bot-renamed; bot-delta appeared in Recent.
    #expect(vm.pinnedEntries.map(\.key) == ["bot-alpha", "bot-renamed"])
    #expect(vm.recentEntries.map(\.key) == ["bot-delta"])
    if case let .assistant(reply) = vm.conversation.items.first {
        #expect(reply.text == "Reborn life")
    } else {
        Issue.record("expected reborn session message")
    }

    // 2. Retire the currently selected bot (bot-alpha) -> disappears and selection falls back to first bot.
    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-alpha-2", "status": "retired"},
        {"name": "bot-renamed", "sessionId": "fake-old-1", "status": "active", "previousNames": ["bot-old-name"]},
        {"name": "bot-delta", "sessionId": "fake-delta-1", "status": "active"}
    """#)
    await vm.refreshNow()
    #expect(vm.pinnedEntries.map(\.key) == ["bot-renamed"])
    #expect(vm.recentEntries.map(\.key) == ["bot-delta"])
    #expect(vm.selectedKey == "bot-renamed")
    vm.stop()
}

// MARK: - Unread indicator and selection not reordering Recent

@Test @MainActor func unreadDotTriggersOnNewActivityAndClearsOnSelectWithoutReorderingRecent() async throws {
    let dir = makeTempDir("pf-unread")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-beta", "status": "active"}
    """#)

    let t1 = isoDate("2026-01-01T00:00:00Z")
    let t2 = isoDate("2026-01-01T01:00:00Z")
    let t3 = isoDate("2026-01-01T02:00:00Z")

    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(
        lastSentAt: ["bot-alpha": t2, "bot-beta": t1],
        lastSeenAt: ["bot-alpha": t2, "bot-beta": t1],
        selected: "bot-alpha"
    ))

    let lister = FakeSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "fake-alpha", sessionId: "fake-alpha", activity: "idle", hasLiveWorker: true, lastActivityAt: t2),
        DaemonSessionInfo(activeSessionId: "fake-beta", sessionId: "fake-beta", activity: "idle", hasLiveWorker: true, lastActivityAt: t3),
    ])
    let attacher = FakeSessionAttacher(snapshots: [
        "fake-alpha": fakeSnapshot(sessionId: "fake-alpha"),
        "fake-beta": fakeSnapshot(sessionId: "fake-beta"),
    ])

    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        now: { t3 }
    )
    await vm.refreshNow()

    // bot-beta had activity (t3) newer than lastSeenAt (t1) while unselected -> unread.
    #expect(vm.isUnread("bot-beta"))
    #expect(!vm.isUnread("bot-alpha"))
    #expect(vm.recentEntries.map(\.key) == ["bot-beta", "bot-alpha"])

    // Selecting bot-beta clears its unread dot and does NOT reorder Recent (requirements/ui/sidebar.md, requirements/system/roster.md).
    vm.select("bot-beta")
    #expect(!vm.isUnread("bot-beta"))
    #expect(vm.recentEntries.map(\.key) == ["bot-beta", "bot-alpha"])
    vm.stop()
}

// MARK: - Bot-link navigation

private actor BotLinkRPCRecorder: SessionSender, SessionStatusController {
    private(set) var calls: [String] = []

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        calls.append("send:\(activeSessionId)")
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        calls.append("open:\(sessionPath)")
        return "fake-woken"
    }

    func startSideQuestion(activeSessionId: String, sideQuestionId: String, question: String,
                           previousTurns: [SideQuestionPreviousTurn]) async throws -> AsyncThrowingStream<SideQuestionTurn, Error> {
        calls.append("btw:\(activeSessionId)")
        return AsyncThrowingStream { $0.finish() }
    }

    func abortSideQuestion(activeSessionId: String, sideQuestionId: String) async throws {
        calls.append("abortBTW:\(activeSessionId)")
    }

    func availableModels(activeSessionId: String) async throws -> [AvailableModel] {
        calls.append("models:\(activeSessionId)")
        return []
    }

    func setModel(activeSessionId: String, provider: String, modelId: String) async throws -> AvailableModel {
        calls.append("model:\(activeSessionId)")
        return AvailableModel(provider: provider, id: modelId)
    }

    func setThinkingLevel(activeSessionId: String, level: String) async throws {
        calls.append("thinking:\(activeSessionId)")
    }

    func heartbeats(activeSessionId: String) async throws -> [HeartbeatJob] {
        calls.append("heartbeats:\(activeSessionId)")
        return []
    }

    func subagents(activeSessionId: String) async throws -> [SubagentChild] {
        calls.append("subagents:\(activeSessionId)")
        return []
    }

    func contextStats(activeSessionId: String) async throws -> ContextStats? {
        calls.append("context:\(activeSessionId)")
        return nil
    }

    func slashCommands(activeSessionId: String) async throws -> [SkillCommand] {
        calls.append("skills:\(activeSessionId)")
        return []
    }
}

@MainActor
private struct BotLinkSelectionFixture {
    let directory = makeTempDir("pf-bot-link")
    let vm: FleetViewModel
    let fleetFile: FleetFile
    let store: StateStore
    let originalFleet: Data
    let attacher: FakeSessionAttacher
    let recorder = BotLinkRPCRecorder()

    init() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let previous = now.addingTimeInterval(-10)
        let sessionIds = ["fake-alpha", "fake-beta", "fake-gamma", "bot-projected"]
        let sessions = sessionIds.map { id in
            DaemonSessionInfo(activeSessionId: "live-\(id)", sessionId: id, activity: "idle",
                              hasLiveWorker: true, lastActivityAt: now)
        }
        let snapshots = Dictionary(uniqueKeysWithValues: sessions.map {
            ($0.activeSessionId, fakeSnapshot(sessionId: $0.activeSessionId))
        })
        attacher = FakeSessionAttacher(snapshots: snapshots)
        fleetFile = writeFleetJSON(directory, botsJSON: #"""
            {"name":"bot-alpha","sessionId":"fake-alpha","status":"active"},
            {"name":"bot-beta","sessionId":"fake-beta","status":"active","labels":["long-running"],"previousNames":["bot-former"]},
            {"name":"bot-gamma","sessionId":"fake-gamma","status":"active","labels":["cron"]},
            {"name":"bot-retired","sessionId":"fake-retired","status":"retired"}
            """#)
        originalFleet = try Data(contentsOf: fleetFile.url)
        store = StateStore(url: directory.appendingPathComponent("state.json"))
        try store.save(AppState(
            lastSeenAt: ["bot-alpha": previous],
            selected: "bot-alpha",
            sessionsList: SidebarListState(selected: "bot-projected"),
            longRunningList: SidebarListState(lastSeenAt: ["bot-beta": previous]),
            cronList: SidebarListState(lastSeenAt: ["bot-gamma": previous]),
            sidebarList: .sessions,
            botsSessions: ["bot-projected"]
        ))
        vm = FleetViewModel(
            store: store, rosterService: RosterService(fleetFile: fleetFile, lister: FakeSessionLister(sessions: sessions)),
            attacher: attacher, sender: recorder, statusController: recorder, killer: nil, now: { now }
        )
    }

    func start() async throws {
        await vm.refreshNow()
        try await waitForAttachment(activeID: "live-bot-projected", callCount: 4)
    }

    func waitForAttachment(activeID: String, callCount: Int) async throws {
        try #require(await waitUntil { vm.connectionState == .attached && vm.conversation.activeSessionId == activeID })
        // Let both the proactive selection fetches and the post-attach fetches
        // finish. Stall guard, not a timing budget (#501): same class as the
        // file's waitUntil bound above.
        let deadline = ContinuousClock.now + .seconds(55)
        while await recorder.calls.count < callCount, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await recorder.calls.count == callCount)
    }

    func close() {
        vm.stop()
        try? FileManager.default.removeItem(at: directory)
    }
}

@Test @MainActor func botLinkNavigationMatchesSelectionAcrossBotTabs() async throws {
    let targets: [(name: String, list: SidebarListKind, activeID: String)] = [
        ("bot-alpha", .bots, "live-fake-alpha"),
        ("bot-beta", .longRunning, "live-fake-beta"),
        ("bot-gamma", .cron, "live-fake-gamma"),
    ]
    for (name, list, activeID) in targets {
        let link = try BotLinkSelectionFixture()
        defer { link.close() }
        let normal = try BotLinkSelectionFixture()
        defer { normal.close() }
        try await link.start()
        try await normal.start()
        #expect(link.vm.botLinkRoster.names == ["bot-alpha", "bot-beta", "bot-gamma"])
        // The Long Running bot's unread row is projected into Bots (#516): the Bots
        // tab counts it in addition to its own unread row, while every row's own
        // tab still counts exactly its own unread row.
        #expect(link.vm.tabCounts(for: list).attention == (list == .bots ? 2 : 1))

        #expect(link.vm.openBotLink(named: name))
        #expect(normal.vm.select(key: name, in: list))
        try await link.waitForAttachment(activeID: activeID, callCount: 8)
        try await normal.waitForAttachment(activeID: activeID, callCount: 8)

        #expect(link.vm.visibleList == list)
        #expect(link.vm.visibleList == normal.vm.visibleList)
        #expect(link.vm.selectedEntry?.listID == SidebarEntryID(list, name))
        #expect(link.vm.selectedEntry?.listID == normal.vm.selectedEntry?.listID)
        #expect(link.vm.state == normal.vm.state)
        #expect(!link.vm.isUnread(name))
        let attaches = link.attacher.calls()
        #expect(attaches.map(\.activeSessionId) == ["live-bot-projected", activeID])
        #expect(attaches.map(\.activeSessionId) == normal.attacher.calls().map(\.activeSessionId))
        #expect(attaches.map(\.resumeCursor) == normal.attacher.calls().map(\.resumeCursor))
        // The two proactive status requests are independent tasks, so compare their call multisets.
        let calls = await link.recorder.calls.sorted()
        #expect(calls == ["context:live-bot-projected", "heartbeats:live-bot-projected",
                          "context:\(activeID)", "heartbeats:\(activeID)"].flatMap { [$0, $0] }.sorted())
        #expect(calls == (await normal.recorder.calls.sorted()))
        #expect(try Data(contentsOf: link.store.url) == Data(contentsOf: normal.store.url))
        #expect(try Data(contentsOf: link.fleetFile.url) == link.originalFleet)
        #expect(try Data(contentsOf: normal.fleetFile.url) == normal.originalFleet)
    }
}

@Test @MainActor func botLinkRejectsProjectedSessionWithoutSelectionOrWrites() async throws {
    let fixture = try BotLinkSelectionFixture()
    defer { fixture.close() }
    try await fixture.start()
    fixture.vm.setVisibleList(.bots)
    try await fixture.waitForAttachment(activeID: "live-fake-alpha", callCount: 8)
    #expect(fixture.vm.visibleEntries.contains { $0.key == "bot-projected" && $0.kind == .sessions })
    let stateBefore = try Data(contentsOf: fixture.store.url)
    let callsBefore = await fixture.recorder.calls
    let attachesBefore = fixture.attacher.calls().count
    #expect(!fixture.vm.openBotLink(named: "bot-projected"))
    #expect(fixture.vm.visibleList == .bots)
    #expect(fixture.vm.selectedKey == "bot-alpha")
    #expect(fixture.vm.botLinkNotice == "bot-projected is not in the sidebar.")
    #expect(await fixture.recorder.calls == callsBefore)
    #expect(fixture.attacher.calls().count == attachesBefore)
    #expect(try Data(contentsOf: fixture.store.url) == stateBefore)
    #expect(try Data(contentsOf: fixture.fleetFile.url) == fixture.originalFleet)

    fixture.vm.clearBotLinkNotice()
    #expect(fixture.vm.botLinkNotice == nil)
    #expect(!fixture.vm.openBotLink(named: "bot-projected"))
    fixture.vm.setVisibleList(.sessions)
    #expect(fixture.vm.botLinkNotice == nil)
}

@Test(arguments: [false, true]) @MainActor
func botLinkRejectsCapturedNameAfterRetireOrRename(rename: Bool) async throws {
    let fixture = try BotLinkSelectionFixture()
    defer { fixture.close() }
    try await fixture.start()
    let captured = "bot-beta"
    #expect(fixture.vm.botLinkRoster.names.contains(captured))
    let bot = rename
        ? #"{"name":"bot-epsilon","sessionId":"fake-beta","status":"active","labels":["long-running"],"previousNames":["bot-beta"]}"#
        : #"{"name":"bot-beta","sessionId":"fake-beta","status":"retired","labels":["long-running"]}"#
    let replacement = Data(#"{"version":1,"bots":[{"name":"bot-alpha","sessionId":"fake-alpha","status":"active"},"#.utf8)
        + Data(bot.utf8) + Data("]}".utf8)
    try replacement.write(to: fixture.fleetFile.url)
    await fixture.vm.refreshNow()
    #expect(fixture.vm.botLinkRoster.names == (rename ? ["bot-alpha", "bot-epsilon"] : ["bot-alpha"]))
    let stateBefore = try Data(contentsOf: fixture.store.url)
    let callsBefore = await fixture.recorder.calls
    let attachesBefore = fixture.attacher.calls().count
    let selectedBefore = fixture.vm.selectedEntry?.listID
    #expect(!fixture.vm.openBotLink(named: captured))
    #expect(fixture.vm.botLinkNotice == "bot-beta is not in the sidebar.")
    #expect(fixture.vm.visibleList == .sessions)
    #expect(fixture.vm.selectedEntry?.listID == selectedBefore)
    #expect(await fixture.recorder.calls == callsBefore)
    #expect(fixture.attacher.calls().count == attachesBefore)
    #expect(try Data(contentsOf: fixture.store.url) == stateBefore)
    #expect(try Data(contentsOf: fixture.fleetFile.url) == replacement)
}

// A root reconnect installs a fresh full snapshot (#331): the unfinished
// live text is not in the daemon's saved history, so it disappears until a
// new update re-creates it — still unlinked; only a real `message_end`
// makes bot links appear.
@Test(arguments: [false, true]) @MainActor
func rootReconnectReplacesUnfinishedTextAndOnlyAnAssistantEndLinksIt(endArrives: Bool) async throws {
    let dir = makeTempDir("pf-bot-link-reconnect")
    defer { try? FileManager.default.removeItem(at: dir) }
    let fleetFile = writeFleetJSON(dir, botsJSON: #"{"name":"bot-alpha","sessionId":"fake-alpha","status":"active"}"#)
    let lister = FakeSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: "fake-alpha", hasLiveWorker: true),
    ])
    func message(_ text: String) -> JSONValue {
        .object(["role": .string("assistant"), "content": .array([
            .object(["type": .string("text"), "text": .string(text)]),
        ])])
    }
    func frame(_ type: String, sequence: Int64, message text: String? = nil) -> DaemonEventFrame {
        var event: [String: JSONValue] = ["type": .string(type)]
        if let text { event["message"] = message(text) }
        return DaemonEventFrame(type: "session_event", value: .object([
            "activeSessionId": .string("live-alpha"),
            "event": .object(event),
            "meta": .object(["sequence": .int(sequence), "cursor": .object(["generation": .string("g1"), "sequence": .int(sequence)])]),
        ]))
    }
    let history = "History mentions @bot-alpha."
    let live = "An answer mentions @bot-alpha."
    let attacher = FakeSessionAttacher(snapshots: [
        "live-alpha": fakeSnapshot(sessionId: "live-alpha", messages: [message(history)], working: true, sequence: 1),
    ])
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister), attacher: attacher,
        sender: BotLinkRPCRecorder(), killer: nil, reconnectDelay: 0
    )
    defer { vm.stop() }
    func mentions() -> [[String]] {
        vm.conversation.items.compactMap { item in
            guard case let .assistant(message) = item else { return nil }
            return MarkdownMentionIndex.build(blocks: message.blocks, roster: vm.botLinkRoster,
                                              linkable: message.isFinal && !message.isElided,
                                              sourceGuards: message.botLinkGuards).mentions.map(\.name)
        }
    }
    await vm.refreshNow()
    try #require(await waitUntil { vm.connectionState == .attached })
    // The attach carries the row's captured durable id (#331).
    #expect(attacher.calls().last?.durableSessionId == "fake-alpha")
    #expect(mentions() == [["bot-alpha"]])
    let original = try #require(attacher.latestHandle(for: "live-alpha"))
    original.sendEvent(frame("message_update", sequence: 2, message: live))
    try #require(await waitUntil { mentions() == [["bot-alpha"], []] })

    // The reconnect asks for a fresh full snapshot with no cursor; the saved
    // history only contains the finished message, so the unfinished text is
    // gone. The old view stays readable until the commit.
    attacher.setSnapshot(fakeSnapshot(sessionId: "live-alpha", messages: [message(history)], sequence: 3),
                         for: "live-alpha")
    // Hold the re-attach so .reconnecting is a stable state, not a race
    // between the poll and the immediate (delay 0) reconnect commit.
    attacher.holdNextAttach()
    original.triggerDisconnect()
    try #require(await waitUntil { vm.connectionState == .reconnecting("Reconnecting to daemon…") })
    try #require(await waitUntil { attacher.hasHeldAttach() }) // parked before release
    #expect(mentions() == [["bot-alpha"], []])
    attacher.releaseHeldAttach()
    try #require(await waitUntil { attacher.calls().count == 2 && vm.connectionState == .attached })
    #expect(attacher.calls().last?.resumeCursor == nil)
    #expect(mentions() == [["bot-alpha"]])
    let replay = try #require(attacher.latestHandle(for: "live-alpha"))
    // A new update brings the unfinished text back, still unlinked.
    replay.sendEvent(frame("message_update", sequence: 4, message: live))
    try #require(await waitUntil { mentions() == [["bot-alpha"], []] })
    if endArrives {
        replay.sendEvent(frame("message_end", sequence: 5, message: live))
        try #require(await waitUntil { mentions() == [["bot-alpha"], ["bot-alpha"]] })
    } else {
        replay.sendEvent(frame("agent_end", sequence: 5))
        try #require(await waitUntil { vm.conversation.resumeCursor?.sequence == 5 })
        #expect(mentions() == [["bot-alpha"], []])
    }

    // An offline roster update also retains the loaded conversation. The
    // next online attach loads persisted history (no cursor either).
    lister.setSessions([])
    await vm.refreshNow()
    #expect(vm.connectionState == .offline)
    #expect(mentions() == [["bot-alpha"], endArrives ? ["bot-alpha"] : []])
    attacher.setSnapshot(fakeSnapshot(sessionId: "live-alpha", messages: [message(history), message(live)], sequence: 6),
                         for: "live-alpha")
    lister.setSessions([DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: "fake-alpha", hasLiveWorker: true)])
    await vm.refreshNow()
    try #require(await waitUntil { attacher.calls().count == 3 && vm.connectionState == .attached })
    #expect(attacher.calls().last?.resumeCursor == nil)
    #expect(mentions() == [["bot-alpha"], ["bot-alpha"]])
}

// MARK: - Offline bot, auto-attach on online, live streaming, reconnect, daemon error

@Test @MainActor func offlineBotReconnectsByFullSnapshotReplacement() async throws {
    let dir = makeTempDir("pf-stream")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-alpha", "status": "active"}
    """#)

    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let lister = FakeSessionLister(sessions: []) // initially offline
    func user(_ text: String) -> JSONValue {
        .object(["role": .string("user"), "content": .string(text)])
    }
    func assistant(_ text: String) -> JSONValue {
        .object(["role": .string("assistant"), "content": .string(text)])
    }
    let attacher = FakeSessionAttacher(snapshots: [
        "fake-alpha": fakeSnapshot(
            sessionId: "fake-alpha",
            messages: [user("Start prompt"), assistant("Initial reply")],
            sequence: 5
        ),
    ])

    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        reconnectDelay: 0.02
    )
    await vm.refreshNow()

    // Offline bot does not trigger attach.
    #expect(vm.selectedKey == "bot-alpha")
    #expect(vm.connectionState == .offline)
    #expect(attacher.calls().isEmpty)

    // Bot comes online -> automatically attaches with no cursor.
    lister.setSessions([
        DaemonSessionInfo(activeSessionId: "fake-alpha", sessionId: "fake-alpha", activity: "idle", hasLiveWorker: true),
    ])
    await vm.refreshNow()
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)
    #expect(vm.conversation.items.count == 2)
    #expect(attacher.calls().count == 1)
    #expect(attacher.calls()[0].resumeCursor == nil)

    // Push a live assistant streaming update: the session goes busy.
    let firstHandle = attacher.latestHandle(for: "fake-alpha")!
    firstHandle.sendEvent(
        DaemonEventFrame(
            type: "session_event",
            value: .object([
                "type": .string("session_event"),
                "activeSessionId": .string("fake-alpha"),
                "event": .object([
                    "type": .string("message_update"),
                    "message": .object([
                        "role": .string("assistant"),
                        "content": .array([.object(["type": .string("text"), "text": .string("Streaming delta")])]),
                    ]),
                ]),
                "meta": .object([
                    "sequence": .int(6),
                    "cursor": .object(["generation": .string("g1"), "sequence": .int(6)]),
                ]),
            ])
        )
    )
    let streamed = await waitUntil { vm.conversation.items.count == 3 && vm.conversation.isWorking }
    #expect(streamed)

    // Reconnect: the root asks for a fresh full snapshot with NO cursor; the
    // full content replaces the streaming row, and the idle header moves the
    // session busy -> idle as soon as the snapshot installs (#331).
    attacher.setSnapshot(
        DaemonSnapshot(
            activeSessionId: "fake-alpha",
            sessionFile: "/tmp/fake-alpha.jsonl",
            snapshot: .object([
                "state": .object([
                    "status": .string("idle"),
                    "isStreaming": .bool(false),
                ]),
            ]),
            messages: [user("Start prompt"), assistant("Initial reply"), assistant("Final reply")],
            lastEventSequence: 7,
            lastEventGeneration: "g1",
            chunkCount: 1
        ),
        for: "fake-alpha"
    )
    // Hold the re-attach so .reconnecting is a stable state, not a race
    // with the 0.02 s reconnect schedule.
    attacher.holdNextAttach()
    firstHandle.triggerDisconnect()
    let noticedDrop = await waitUntil { vm.connectionState == .reconnecting("Reconnecting to daemon…") }
    #expect(noticedDrop)
    try #require(await waitUntil { attacher.hasHeldAttach() }) // parked before release
    #expect(vm.conversation.items.count == 3) // old view readable until the commit
    attacher.releaseHeldAttach()
    let reconnected = await waitUntil { attacher.calls().count == 2 && vm.connectionState == .attached }
    #expect(reconnected)
    #expect(attacher.calls()[1].resumeCursor == nil)
    #expect(vm.conversation.isWorking == false)
    let texts = vm.conversation.items.compactMap { item -> String? in
        guard case let .assistant(a) = item else { return nil }
        return a.text
    }
    #expect(texts == ["Initial reply", "Final reply"])

    // A busy snapshot header moves idle -> busy on install, before any event.
    attacher.setSnapshot(
        DaemonSnapshot(
            activeSessionId: "fake-alpha",
            sessionFile: "/tmp/fake-alpha.jsonl",
            snapshot: .object([
                "state": .object([
                    "status": .string("working"),
                    "isStreaming": .bool(true),
                ]),
            ]),
            messages: [user("Start prompt"), assistant("Initial reply"), assistant("Final reply")],
            lastEventSequence: 8,
            lastEventGeneration: "g1",
            chunkCount: 1
        ),
        for: "fake-alpha"
    )
    let secondHandle = attacher.latestHandle(for: "fake-alpha")!
    secondHandle.triggerDisconnect()
    let reconnectedBusy = await waitUntil {
        attacher.calls().count == 3 && vm.connectionState == .attached && vm.conversation.isWorking
    }
    #expect(reconnectedBusy, "Attach calls: \(attacher.calls().count), state: \(vm.connectionState), busy: \(vm.conversation.isWorking)")
    guard attacher.calls().count > 2 else { return }
    #expect(attacher.calls()[2].resumeCursor == nil)

    // A truly empty full snapshot clears the view.
    attacher.setSnapshot(
        DaemonSnapshot(
            activeSessionId: "fake-alpha",
            sessionFile: "/tmp/fake-alpha.jsonl",
            snapshot: .object([:]),
            messages: [],
            lastEventSequence: 9,
            lastEventGeneration: "g1",
            chunkCount: 1
        ),
        for: "fake-alpha"
    )
    let thirdHandle = attacher.latestHandle(for: "fake-alpha")!
    thirdHandle.triggerDisconnect()
    let cleared = await waitUntil {
        attacher.calls().count == 4 && vm.connectionState == .attached && vm.conversation.items.isEmpty
    }
    #expect(cleared)

    // Daemon becomes unreachable on roster refresh -> keeps last good bots and reports failure.
    lister.setFailure(DaemonClient.ClientError.connectFailed("/tmp/missing.sock"))
    await vm.refreshNow()
    #expect(vm.recentEntries.map(\.key) == ["bot-alpha"])
    if case .daemonUnreachable = vm.rosterFailure {
        // expected
    } else {
        Issue.record("expected daemonUnreachable rosterFailure")
    }

    // App foreground/background cadence switches between 3s and 15s (requirements/system/roster.md).
    vm.setAppActive(false)
    #expect(vm.currentRefreshInterval == RosterRefresher.backgroundInterval)
    vm.setAppActive(true)
    #expect(vm.currentRefreshInterval == RosterRefresher.foregroundInterval)

    vm.stop()
}

@Test @MainActor func cliNotFoundSurfacesToViewModelInsteadOfEmptyLists() async throws {
    // A GUI launch whose PATH lacks the CLI (#34): the roster keeps its last
    // good rows and the view model reports the dedicated failure, so the
    // sidebar shows the error banner instead of empty lists.
    let dir = makeTempDir("pf-vm-cli-missing")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"}
    """#)
    let lister = FakeSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "fake-live-1", sessionId: "fake-session-alpha",
                          activity: "idle", hasLiveWorker: true,
                          lastActivityAt: isoDate("2026-01-02T00:00:00Z")),
    ])
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: FakeSessionAttacher()
    )
    await vm.refreshNow()
    #expect(vm.recentEntries.map(\.key) == ["bot-alpha"])

    lister.setFailure(DaemonDiscovery.DiscoveryError.cliNotFound("prime-agent"))
    await vm.refreshNow()
    #expect(vm.recentEntries.map(\.key) == ["bot-alpha"])
    guard case let .cliNotFound(reason) = vm.rosterFailure else {
        Issue.record("expected cliNotFound rosterFailure, got \(String(describing: vm.rosterFailure))")
        return
    }
    #expect(reason.contains("prime-agent CLI not found"))

    vm.stop()
}

// MARK: - End-to-end integration test with DemoEnvironment + real Unix-socket DaemonClient

@Test @MainActor func demoEnvironmentWiresFullStackOverFakeUnixSocket() async throws {
    let dir = makeTempDir("pf-demo-e2e")
    let demo = try DemoEnvironment(
        agentDirectory: dir,
        stateURL: dir.appendingPathComponent("state.json"),
        resetFleetFile: true,
        enablePeriodicDemoEvents: false
    )
    defer { demo.stop() }

    let vm = demo.makeViewModel(foregroundInterval: 0.1, backgroundInterval: 0.5, reconnectDelay: 0.05)
    defer { vm.stop() }

    await vm.refreshNow()

    // Active bots from DemoFixtures: bot-alpha (online), bot-beta (online working), bot-gamma (offline);
    // bot-retired is filtered out.
    let allNames = Set((vm.pinnedEntries + vm.recentEntries).map(\.key))
    #expect(allNames == Set(["bot-alpha", "bot-beta", "bot-gamma"]))
    #expect(!allNames.contains("bot-retired"))
    #expect(vm.rosterFailure == nil)

    // Select bot-alpha -> attaches over real Unix socket and loads rich fixture transcript.
    vm.select("bot-alpha")
    let attachedAlpha = await waitUntil {
        vm.connectionState == .attached && vm.conversation.activeSessionId == "fake-session-alpha"
    }
    #expect(attachedAlpha)
    #expect(vm.conversation.items.contains { if case .startPrompt = $0 { return true }; return false })
    #expect(vm.conversation.items.contains { if case .activityGroup = $0 { return true }; return false })
    #expect(vm.conversation.items.contains { if case .compaction = $0 { return true }; return false })
    #expect(vm.conversation.items.contains { if case .error = $0 { return true }; return false })

    // Push a live event from DemoDaemonServer -> arrives through DaemonClient into ConversationModel.
    demo.server.pushEvent(
        activeSessionId: "fake-session-alpha",
        event: .object([
            "type": .string("message_end"),
            "message": .object([
                "role": .string("assistant"),
                "content": .array([.object(["type": .string("text"), "text": .string("Live socket push OK")])]),
            ]),
        ])
    )
    let receivedLive = await waitUntil {
        vm.conversation.items.contains { item in
            if case let .assistant(a) = item { return a.text == "Live socket push OK" }
            return false
        }
    }
    #expect(receivedLive)

    // Pin bot-alpha, verify state.json persists across a fresh ViewModel instance.
    vm.pin("bot-alpha")
    #expect(vm.pinnedEntries.map(\.key) == ["bot-alpha"])

    // Disconnect client sockets -> FleetViewModel reconnects over the Unix
    // socket with a fresh full snapshot: no resume cursor for the root (#331).
    let attachCountBeforeDrop = demo.server.recordedAttachCursors().count
    demo.server.disconnectAllClients()
    let reconnectedFresh = await waitUntil {
        demo.server.recordedAttachCursors().count > attachCountBeforeDrop
            && vm.connectionState == .attached
    }
    #expect(reconnectedFresh)
    #expect(demo.server.recordedAttachCursors().last! == nil)

    // Select offline bot-gamma -> switches cleanly to .offline.
    vm.select("bot-gamma")
    #expect(vm.connectionState == .offline)
    #expect(vm.conversation.items.isEmpty)

    // Mutate fleet.json (retire bot-gamma, add bot-delta) -> updates on next refresh.
    let updatedFleet = #"""
    {
      "version": 1,
      "bots": [
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"},
        {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "retired"},
        {"name": "bot-delta", "sessionId": "fake-session-delta", "status": "active"}
      ]
    }
    """#
    try Data(updatedFleet.utf8).write(to: dir.appendingPathComponent("fleet/fleet.json"))
    await vm.refreshNow()
    let namesAfter = Set((vm.pinnedEntries + vm.recentEntries).map(\.key))
    #expect(namesAfter == Set(["bot-alpha", "bot-beta", "bot-delta"]))
    #expect(vm.selectedKey == "bot-alpha") // fell back to first pinned bot after bot-gamma retired

    // Restart ViewModel against the same DemoEnvironment -> pin persists.
    vm.stop()
    let vm2 = demo.makeViewModel()
    defer { vm2.stop() }
    await vm2.refreshNow()
    #expect(vm2.pinnedEntries.map(\.key) == ["bot-alpha"])
}

// MARK: - Live reconnect with a fresh full snapshot over the fake Unix socket (#331)

@Test @MainActor func socketDropReconnectsWithFreshFullSnapshotAndStreamsOnce() async throws {
    let dir = makeTempDir("pf-reconnect-e2e")
    let demo = try DemoEnvironment(
        agentDirectory: dir,
        stateURL: dir.appendingPathComponent("state.json"),
        resetFleetFile: true,
        enablePeriodicDemoEvents: false
    )
    defer { demo.stop() }
    let vm = demo.makeViewModel(foregroundInterval: 60, backgroundInterval: 60, reconnectDelay: 0.05)
    defer { vm.stop() }

    await vm.refreshNow()
    // The roster refresh auto-selects the first bot (and attaches to it);
    // switching to bot-alpha is the attachment under test.
    vm.select("bot-alpha")
    let attached = await waitUntil {
        vm.connectionState == .attached && vm.conversation.activeSessionId == "fake-session-alpha"
    }
    #expect(attached)
    let attachCountBefore = demo.server.recordedAttachCursors().count
    #expect(attachCountBefore >= 1)
    #expect(demo.server.recordedAttachCursors().last! == nil) // the root never sends a cursor

    // A live event over the socket: the conversation tracks its cursor.
    demo.server.pushEvent(
        activeSessionId: "fake-session-alpha",
        event: .object([
            "type": .string("message_end"),
            "message": .object([
                "role": .string("assistant"),
                "content": .array([.object(["type": .string("text"), "text": .string("Before the drop")])]),
            ]),
        ])
    )
    let gotEvent = await waitUntil {
        vm.conversation.items.contains { item in
            if case let .assistant(a) = item { return a.text == "Before the drop" }
            return false
        }
    }
    #expect(gotEvent)
    let cursor = vm.conversation.resumeCursor
    #expect(cursor?.generation == "demo-g1")

    // While the daemon is unreachable it still saves the session's history:
    // a message completed during the outage lands in the saved transcript.
    var alpha = DemoFixtures.defaultSessions().first { $0.activeSessionId == "fake-session-alpha" }!
    alpha.messages.append(.object([
        "role": .string("assistant"),
        "content": .array([.object(["type": .string("text"), "text": .string("Saved while offline")])]),
    ]))
    demo.server.upsertSession(alpha)

    // The daemon drops every client socket. The view model notices, then
    // reconnects on its backoff schedule with a fresh full attach — no
    // resume cursor (#331).
    demo.server.disconnectAllClients()
    // No .reconnecting poll here: the state is transient (0.05 s reconnect
    // delay) and polling for it can false-fail under load. The attach-count
    // wait below proves the drop was noticed and the reconnect happened.
    let reconnected = await waitUntil {
        vm.connectionState == .attached && demo.server.recordedAttachCursors().count > attachCountBefore
    }
    #expect(reconnected)
    #expect(demo.server.recordedAttachCursors().count == attachCountBefore + 1)
    #expect(demo.server.recordedAttachCursors().last! == nil)
    // The message saved during the outage appears through the full snapshot.
    let gotSaved = await waitUntil {
        vm.conversation.items.contains { item in
            if case let .assistant(a) = item { return a.text == "Saved while offline" }
            return false
        }
    }
    #expect(gotSaved)

    // The first new live event on the reconnected socket appears exactly once.
    demo.server.pushEvent(
        activeSessionId: "fake-session-alpha",
        event: .object([
            "type": .string("message_end"),
            "message": .object([
                "role": .string("assistant"),
                "content": .array([.object(["type": .string("text"), "text": .string("After the drop")])]),
            ]),
        ])
    )
    let streamed = await waitUntil {
        let count = vm.conversation.items.filter { item in
            if case let .assistant(a) = item { return a.text == "After the drop" }
            return false
        }.count
        return count == 1
    }
    #expect(streamed)
}

// MARK: - Error-state retry backoff, durable-id capture, stale results (#331)

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_700_000_000)

    func advance(_ seconds: TimeInterval) {
        lock.withLock { date = date.addingTimeInterval(seconds) }
    }

    var now: Date {
        lock.withLock { date }
    }
}

@Test @MainActor func errorStateRetriesBackOffAcrossRosterTicksButManualRetryIsImmediate() async throws {
    let dir = makeTempDir("pf-error-backoff")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"{"name":"bot-alpha","sessionId":"fake-alpha","status":"active"}"#)
    let lister = FakeSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: "fake-alpha", hasLiveWorker: true),
    ])
    let clock = MutableClock()
    struct AttachFailed: Error {}
    let attacher = FakeSessionAttacher(snapshots: [
        "live-alpha": fakeSnapshot(sessionId: "live-alpha", messages: [
            .object(["role": .string("user"), "content": .string("Hello")]),
        ]),
    ])
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        reconnectDelay: 60,
        now: { clock.now }
    )
    defer { vm.stop() }

    // The first attach fails: the row lands in .error.
    attacher.setFailure(AttachFailed())
    await vm.refreshNow()
    try #require(await waitUntil { vm.connectionState != .attaching && vm.connectionState != .none })
    guard case .error = vm.connectionState else {
        Issue.record("expected .error after a failed first attach")
        return
    }
    let failedAt = attacher.calls().count
    #expect(failedAt == 1)

    // Roster ticks inside the backoff window (60 s for one failure) do not retry.
    clock.advance(10)
    await vm.refreshNow()
    try #require(await waitUntil { vm.rosterFailure == nil })
    #expect(attacher.calls().count == failedAt)

    // A manual Retry attaches at once and succeeds; the counter resets.
    // The synchronous .attaching check is what proves "at once": the 55 s
    // stall guard on the waits below can no longer catch a Retry that
    // waits out the backoff before attaching.
    attacher.setFailure(nil)
    vm.retryAttach()
    #expect(vm.connectionState == .attaching)
    try #require(await waitUntil { vm.connectionState == .attached })
    #expect(attacher.calls().count == failedAt + 1)

    // Failing again: one consecutive failure waits the base window (60 s).
    attacher.setFailure(AttachFailed())
    vm.retryAttach()
    #expect(vm.connectionState == .attaching) // still immediate
    try #require(await waitUntil {
        if case .error = vm.connectionState { return true }
        return false
    })
    clock.advance(30)
    await vm.refreshNow()
    #expect(attacher.calls().count == failedAt + 2) // still inside the window
    clock.advance(31)
    await vm.refreshNow()
    try #require(await waitUntil { attacher.calls().count == failedAt + 3 })
    if case .error = vm.connectionState {
        // The backed-off retry failed again, as expected.
    } else {
        Issue.record("expected .error after the backed-off retry")
    }
}

@Test @MainActor func retryAfterFailedReconnectReplacesLoadedTranscript() async throws {
    // A failed attach lands in the error state with the transcript still
    // loaded; the next retry installs over that transcript without the
    // reconnect flag, so the install must still go through the replacement
    // planner (#331 review): a diverged snapshot with an unprovable shared
    // row raises the row epoch, and a shorter snapshot installs fewer items.
    let dir = makeTempDir("pf-retry-replace")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"{"name": "bot-alpha", "sessionId": "fake-alpha", "status": "active"}"#)
    let lister = FakeSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "fake-alpha", sessionId: "fake-alpha", activity: "idle", hasLiveWorker: true),
    ])
    func user(_ text: String) -> JSONValue {
        .object(["role": .string("user"), "content": .string(text)])
    }
    func assistant(_ text: String) -> JSONValue {
        .object(["role": .string("assistant"), "content": .string(text)])
    }
    let attacher = FakeSessionAttacher(snapshots: [
        "fake-alpha": fakeSnapshot(
            sessionId: "fake-alpha",
            messages: [user("One"), assistant("Two")],
            sequence: 5
        ),
    ])
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        reconnectDelay: 0.02
    )
    defer { vm.stop() }

    await vm.refreshNow()
    try #require(await waitUntil { vm.connectionState == .attached })
    #expect(vm.conversation.items.count == 2)
    let epochAfterFirstInstall = vm.conversation.transcriptEpoch

    // The retry of a failed attach fails too: the row lands in the error
    // state while the loaded transcript stays visible.
    struct DaemonDown: Error {}
    attacher.setFailure(DaemonDown())
    vm.retryAttach()
    try #require(await waitUntil {
        if case .error = vm.connectionState { return true }
        return false
    })
    #expect(vm.conversation.items.count == 2)

    // The next retry is not a reconnect install, yet it goes through the
    // planner: the shared first row changed under the same generated id, so
    // the row epoch rises (expanded state and the quote pill rebind).
    attacher.setFailure(nil)
    attacher.setSnapshot(
        fakeSnapshot(
            sessionId: "fake-alpha",
            messages: [user("One edited"), assistant("Two")],
            sequence: 5
        ),
        for: "fake-alpha"
    )
    vm.retryAttach()
    try #require(await waitUntil {
        vm.connectionState == .attached && vm.conversation.items.count == 2
    })
    #expect(vm.conversation.transcriptEpoch == epochAfterFirstInstall + 1)
    // The session's first user row collapses into the start-prompt item.
    switch vm.conversation.items.first {
    case let .startPrompt(first), let .user(first):
        #expect(first.text == "One edited")
    default:
        Issue.record("expected the edited user row first")
    }

    // A shorter (non-empty shrink) snapshot installs fewer items.
    attacher.setSnapshot(
        fakeSnapshot(
            sessionId: "fake-alpha",
            messages: [assistant("Two")],
            sequence: 6
        ),
        for: "fake-alpha"
    )
    vm.retryAttach()
    try #require(await waitUntil {
        vm.connectionState == .attached && vm.conversation.items.count == 1
    })
    if case let .assistant(only) = vm.conversation.items.first {
        #expect(only.text == "Two")
    } else {
        Issue.record("expected the kept assistant row only")
    }
}

@Test @MainActor func theGenerationRingResetsWhenTheRowsLiveIdChanges() async throws {
    // The ring belongs to the live id (#331): a new live id for the same
    // row starts an empty ring, so its daemon's generations (which start
    // over) are not mistaken for the old worker's.
    let dir = makeTempDir("pf-ring-liveid")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"{"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"}"#)
    let lister = FakeSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "live-1", sessionId: "fake-session-alpha",
                          activity: "idle", hasLiveWorker: true),
    ])
    func user(_ text: String) -> JSONValue {
        .object(["role": .string("user"), "content": .string(text)])
    }
    let attacher = FakeSessionAttacher(snapshots: [
        "live-1": fakeSnapshot(sessionId: "live-1", messages: [user("One")],
                               sequence: 10, generation: "g1"),
    ])
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        reconnectDelay: 0.02
    )
    defer { vm.stop() }
    await vm.refreshNow()
    try #require(await waitUntil { vm.connectionState == .attached })

    // A reconnect commits a second generation for live-1: ring [g1, g2].
    attacher.setSnapshot(
        fakeSnapshot(sessionId: "live-1", messages: [user("One")],
                     sequence: 20, generation: "g2"),
        for: "live-1"
    )
    try #require(attacher.latestHandle(for: "live-1")).triggerDisconnect()
    try #require(await waitUntil { vm.conversation.lastEventGeneration == "g2" })

    // The row comes back under a NEW live id (worker replaced while
    // offline); its daemon's generations start over at g1.
    lister.setSessions([
        DaemonSessionInfo(activeSessionId: "live-2", sessionId: "fake-session-alpha",
                          activity: "idle", hasLiveWorker: true),
    ])
    attacher.setSnapshot(
        fakeSnapshot(sessionId: "live-2", messages: [user("One")],
                     sequence: 5, generation: "g1"),
        for: "live-2"
    )
    await vm.refreshNow()
    try #require(await waitUntil {
        vm.connectionState == .attached && vm.conversation.lastEventSequence == 5
    })

    // A frame of the NEW live id's g2 is unknown — the old ring's g2 must
    // not apply — so exactly one immediate fresh full attach follows.
    let handle = try #require(attacher.latestHandle(for: "live-2"))
    handle.sendEvent(DaemonEventFrame(
        type: "session_event",
        value: .object([
            "type": .string("session_event"),
            "activeSessionId": .string("live-2"),
            "event": .object(["type": .string("agent_start")]),
            "meta": .object([
                "sequence": .int(6),
                "cursor": .object(["generation": .string("g2"), "sequence": .int(6)]),
            ]),
        ])
    ))
    let attachesBefore = attacher.calls().filter { $0.activeSessionId == "live-2" }.count
    try #require(await waitUntil {
        attacher.calls().filter { $0.activeSessionId == "live-2" }.count == attachesBefore + 1
    })
    try #require(await waitUntil { vm.connectionState == .attached })
}

@Test(.timeLimit(.minutes(1))) @MainActor
func rootReplacementDetachesCapturedHandleEvenWhenCloseSupersedesTheWait() async throws {
    let directory = makeTempDir("pf-replacement-close")
    let fleet = writeFleetJSON(directory, botsJSON:
        #"{"name":"fake-bot","sessionId":"fake-live","status":"active"}"#)
    let lister = FakeSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "fake-live", sessionId: "fake-live", activity: "idle", hasLiveWorker: true),
    ])
    let attacher = FakeSessionAttacher(snapshots: ["fake-live": fakeSnapshot(sessionId: "fake-live")])
    let vm = FleetViewModel(store: StateStore(url: directory.appendingPathComponent("state.json")),
                            rosterService: RosterService(fleetFile: fleet, lister: lister), attacher: attacher,
                            reconnectDelay: 60)
    defer { vm.stop(); try? FileManager.default.removeItem(at: directory) }
    await vm.refreshNow()
    await vm.attachTask?.value
    #expect(vm.connectionState == .attached)
    let original = try #require(attacher.latestHandle(for: "fake-live"))
    let frames = try #require(vm.rootFrameCoalescer)
    frames.flushBudget = 60 // Drain both fixture frames in one actor turn.
    // Keep the roster refresh offline rather than starting an independent attach.
    lister.setSessions([])
    frames.enqueue(.init(type: "session_event", value: .object([
        "activeSessionId": .string("fake-live"),
        "meta": .object(["cursor": .object(["generation": .string("fake-new-generation")])]),
    ])))
    frames.enqueue(.init(type: "session_closed", value: .object(["activeSessionId": .string("fake-live")])))
    // The close is already queued behind the unknown generation. Whatever
    // order the subsequent tasks run in, the displaced handle is detached.
    try #require(await waitUntil { vm.connectionState == .offline && original.isDetached() })
    await vm.attachTask?.value
    #expect(attacher.calls().count == 1)
}

@Test @MainActor func rootAttachCarriesTheRowsCapturedDurableId() async throws {
    let dir = makeTempDir("pf-durable-capture")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"{"name": "bot-unused", "sessionId": "fake-unused", "status": "retired"}"#)
    // A live-only session row has no durable id; a confirmed row carries it.
    // Both attach without a resume cursor (#331).
    let lister = FakeSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "live-legacy", sessionId: nil, name: "legacy session",
                          hasLiveWorker: true, lastActivityAt: isoDate("2026-01-02T00:00:00Z")),
        DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: "fake-alpha", name: "confirmed session",
                          hasLiveWorker: true, lastActivityAt: isoDate("2026-01-01T00:00:00Z")),
    ])
    let attacher = FakeSessionAttacher(snapshots: [
        "live-legacy": fakeSnapshot(sessionId: "live-legacy"),
        "live-alpha": fakeSnapshot(sessionId: "live-alpha"),
    ])
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        reconnectDelay: 0
    )
    defer { vm.stop() }
    vm.setVisibleList(.sessions)
    await vm.refreshNow()
    // The most recent session row auto-selects: the live-only row, whose
    // durable id is unknown at capture time.
    try #require(await waitUntil { vm.connectionState == .attached })
    #expect(attacher.calls().last?.durableSessionId == nil)
    #expect(attacher.calls().last?.resumeCursor == nil)

    vm.select("fake-alpha")
    try #require(await waitUntil { attacher.calls().count == 2 && vm.connectionState == .attached })
    #expect(attacher.calls().last?.durableSessionId == "fake-alpha")
    #expect(attacher.calls().last?.resumeCursor == nil)
}

@Test @MainActor func lateAttachResultAfterReselectDetachesOnceAndInstallsNothing() async throws {
    let dir = makeTempDir("pf-stale-result")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-beta", "status": "active"}
        """#)
    let lister = FakeSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: "fake-alpha", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "live-beta", sessionId: "fake-beta", hasLiveWorker: true),
    ])
    let attacher = FakeSessionAttacher(snapshots: [
        "live-alpha": fakeSnapshot(sessionId: "live-alpha", messages: [
            .object(["role": .string("user"), "content": .string("Alpha first")]),
        ]),
        "live-beta": fakeSnapshot(sessionId: "live-beta", messages: [
            .object(["role": .string("user"), "content": .string("Beta history")]),
        ]),
    ])
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        reconnectDelay: 0
    )
    defer { vm.stop() }

    // Hold bot-alpha's first attach (A) while the user moves to beta (B) and
    // back to alpha (A): the delayed A result must detach once and install
    // nothing — the conversation shows the second alpha attach's history.
    attacher.holdNextAttach()
    await vm.refreshNow() // auto-selects bot-alpha; the attach is held
    try #require(await waitUntil { attacher.calls().count == 1 })
    let heldHandleID = attacher.latestHandle(for: "live-alpha")

    // A fresh alpha snapshot for the re-attach (distinct content).
    attacher.setSnapshot(fakeSnapshot(sessionId: "live-alpha", messages: [
        .object(["role": .string("user"), "content": .string("Alpha first")]),
        .object(["role": .string("user"), "content": .string("Alpha second")]),
    ], sequence: 2), for: "live-alpha")

    vm.select("bot-beta")
    try #require(await waitUntil { attacher.calls().count == 2 && vm.connectionState == .attached })
    vm.select("bot-alpha")
    try #require(await waitUntil { attacher.calls().count == 3 && vm.connectionState == .attached })
    #expect(vm.conversation.items.count == 2) // the second alpha attach's history

    // Release the held first attach: stale, detached once, nothing installed.
    attacher.releaseHeldAttach()
    try #require(await waitUntil { heldHandleID?.isDetached() == true })
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(attacher.calls().count == 3) // no fourth attach
    #expect(vm.connectionState == .attached)
    #expect(vm.conversation.items.count == 2) // still the second attach's content
    #expect(attacher.latestHandle(for: "live-alpha")?.isDetached() == false)
}

// MARK: - Sidebar menu "Go to …" items name their target row (issue #11)

@Test @MainActor func goToMenuTitlesNameTheTargetRow() async throws {
    let dir = makeTempDir("pf-goto-title")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "s-beta", "status": "active"}
    """#)
    let lister = FakeSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "s-alpha", sessionId: "s-alpha", name: "bot-alpha",
                          activity: "idle", hasLiveWorker: true,
                          lastActivityAt: isoDate("2026-01-02T00:00:00Z")),
        DaemonSessionInfo(activeSessionId: "s-beta", sessionId: "s-beta", name: "bot-beta",
                          activity: "idle", hasLiveWorker: true,
                          lastActivityAt: isoDate("2026-01-01T00:00:00Z")),
        DaemonSessionInfo(activeSessionId: "live-s1", sessionId: "live-s1", name: "session-one",
                          activity: "idle", hasLiveWorker: true,
                          lastActivityAt: isoDate("2026-01-03T00:00:00Z")),
    ])
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: FakeSessionAttacher()
    )
    await vm.refreshNow()

    // Bots list: items 1 and 2 name their rows; 3+ (no row there) stays positional.
    #expect(vm.goToMenuTitle(position: 1) == "Go to Bot 1 — bot-alpha")
    #expect(vm.goToMenuTitle(position: 2) == "Go to Bot 2 — bot-beta")
    #expect(vm.goToMenuTitle(position: 3) == "Go to Bot 3")

    // The Sessions list uses its own noun and the session's display name.
    vm.setVisibleList(SidebarListKind.sessions)
    #expect(vm.goToMenuTitle(position: 1) == "Go to Session 1 — session-one")
    #expect(vm.goToMenuTitle(position: 9) == "Go to Session 9")
    vm.stop()
}

// MARK: - Cmd+1…9 shortcut numbers shown while Command is held (issue #22, requirements/ui/keyboard.md)

@Test @MainActor func shortcutNumbersMatchCmdPlusNTargets() async throws {
    let dir = makeTempDir("pf-shortcut")
    // 2 pinned + 9 recent bots = 11 visible rows; only the first 9 get numbers.
    let names = (0..<9).map { "bot-recent-\($0)" }
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-pinned-1", "sessionId": "s-p1", "status": "active"},
        {"name": "bot-pinned-2", "sessionId": "s-p2", "status": "active"},
    """# + names.map { "{\"name\": \"\($0)\", \"sessionId\": \"s-\($0)\", \"status\": \"active\"}" }
        .joined(separator: ",\n        "))

    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(pinned: ["bot-pinned-2", "bot-pinned-1"]))

    // Recent order: equal activity timestamps, so the stable
    // name tie-break gives bot-recent-0 … bot-recent-8.
    let lister = FakeSessionLister(sessions: (["s-p1", "s-p2"] + names.map { "s-\($0)" })
        .enumerated()
        .map { _, sessionId in
            // Same activity timestamp for all: order among equals is stable via name.
            DaemonSessionInfo(
                activeSessionId: sessionId,
                sessionId: sessionId,
                activity: "idle",
                hasLiveWorker: true,
                lastActivityAt: isoDate("2026-01-01T00:00:00Z")
            )
        })
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: FakeSessionAttacher()
    )
    await vm.refreshNow()

    // Visible order: Pinned first (user order), then Recent.
    #expect(vm.pinnedEntries.map(\.key) == ["bot-pinned-2", "bot-pinned-1"])
    #expect(vm.recentEntries.count == 9)
    #expect(vm.visibleEntries.count == 11)

    // Badge number equals the Cmd+N index: rows 1…9 numbered, 10 and 11 nil.
    for (index, bot) in vm.visibleEntries.enumerated() {
        #expect(vm.shortcutNumber(for: bot) == (index < 9 ? index + 1 : nil))
        if index < 9 {
            // The bot badged N is the bot Cmd+N selects.
            #expect(vm.entry(atSidebarIndex: index)?.key == bot.key)
        }
    }
    #expect(vm.shortcutNumber(for: vm.visibleEntries[8]) == 9)
    #expect(vm.shortcutNumber(for: vm.visibleEntries[9]) == nil)
    #expect(vm.shortcutNumber(for: vm.visibleEntries[10]) == nil)

    // Unpinning shifts the numbers to the new visible order.
    vm.unpin("bot-pinned-1")
    #expect(vm.visibleEntries.first?.key == "bot-pinned-2")
    for (index, bot) in vm.visibleEntries.enumerated() {
        #expect(vm.shortcutNumber(for: bot) == (index < 9 ? index + 1 : nil))
    }

    // Unknown keys never get a number.
    let stranger = vm.visibleEntries[0]
    #expect(vm.shortcutNumber(for: SidebarEntry(
        kind: .bots,
        key: "bot-stranger",
        sessionId: stranger.sessionId,
        activeSessionId: stranger.activeSessionId,
        isOnline: stranger.isOnline,
        isWorking: stranger.isWorking,
        lastActivityAt: stranger.lastActivityAt
    )) == nil)
}

// MARK: - Reconnect backoff (issue #61)

@Test func reconnectBackoffDoublesPerAttemptAndCaps() {
    #expect(ReconnectBackoff.delay(base: 1, attempt: 0) == 1)
    #expect(ReconnectBackoff.delay(base: 1, attempt: 1) == 2)
    #expect(ReconnectBackoff.delay(base: 1, attempt: 2) == 4)
    #expect(ReconnectBackoff.delay(base: 1, attempt: 3) == 8)
    // Capped at the maximum delay.
    #expect(ReconnectBackoff.delay(base: 1, attempt: 10) == 30)
    #expect(ReconnectBackoff.delay(base: 1, attempt: 100) == ReconnectBackoff.maxDelay)
    // A non-positive base means no delay (tests use 0).
    #expect(ReconnectBackoff.delay(base: 0, attempt: 5) == 0)
}

@Test func replacementAttachPacingSpacesRepeatsAndStartsTheFirstAtOnce() {
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    var pacing = ReplacementAttachPacing()
    var now = start
    for delay in [0.0, 1, 2, 4, 8, 16, 30, 30] {
        #expect(pacing.nextDelay(liveID: "fake-1", now: now, base: 1) == delay)
        now = now.addingTimeInterval(delay)
    }
    #expect(pacing.nextDelay(liveID: "fake-1", now: now.addingTimeInterval(30), base: 1) == 0)
    #expect(pacing.nextDelay(liveID: "fake-2", now: now.addingTimeInterval(30), base: 1) == 0)
    #expect(pacing.nextDelay(liveID: "fake-2", now: now.addingTimeInterval(-3_600), base: 1) == 1)

    var partial = ReplacementAttachPacing()
    #expect(partial.nextDelay(liveID: "fake-1", now: start, base: 1) == 0)
    #expect(abs(partial.nextDelay(liveID: "fake-1", now: start.addingTimeInterval(0.4), base: 1) - 0.6) < 0.000_001)

    var spaced = ReplacementAttachPacing()
    #expect(spaced.nextDelay(liveID: "fake-1", now: start, base: 1) == 0)
    #expect(spaced.nextDelay(liveID: "fake-1", now: start.addingTimeInterval(1), base: 1) == 0)
}

// MARK: - Per-list entry counts (issue #177)

@Test @MainActor func entryCountReturnsOwnListCountRegardlessOfVisibleList() async throws {
    let dir = makeTempDir("pf-entry-count")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"},
        {"name": "bot-retired", "sessionId": "fake-session-retired", "status": "retired"}
    """#)

    // The daemon lists the bot sessions plus non-bot root sessions;
    // fake-session-archived is user-archived in state (issue #99), so it
    // must stay out of the Sessions count.
    let lister = FakeSessionLister(sessions: [
        DaemonSessionInfo(activeSessionId: "fake-session-alpha", sessionId: "fake-session-alpha", lastActivityAt: isoDate("2026-01-01T00:00:00Z")),
        DaemonSessionInfo(activeSessionId: "fake-session-beta", sessionId: "fake-session-beta", lastActivityAt: isoDate("2026-01-02T00:00:00Z")),
        DaemonSessionInfo(activeSessionId: "fake-session-gamma", sessionId: "fake-session-gamma", lastActivityAt: isoDate("2026-01-03T00:00:00Z")),
        DaemonSessionInfo(activeSessionId: "fake-session-delta", sessionId: "fake-session-delta", lastActivityAt: isoDate("2026-01-04T00:00:00Z")),
        DaemonSessionInfo(activeSessionId: "fake-session-archived", sessionId: "fake-session-archived", lastActivityAt: isoDate("2026-01-05T00:00:00Z")),
    ])

    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(
        pinned: ["bot-alpha"],
        selected: "bot-alpha",
        sessionsList: SidebarListState(pinned: ["fake-session-gamma"]),
        sidebarList: .bots,
        archivedSessionKeys: ["fake-session-archived"]
    ))

    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: FakeSessionAttacher()
    )
    await vm.refreshNow()

    // Retired bots and archived sessions never count: 2 active bots,
    // 2 non-archived sessions.
    func expectCounts() {
        #expect(vm.entryCount(for: .bots) == 2)
        #expect(vm.entryCount(for: .sessions) == 2)
    }

    // While the Bots list is visible, the Sessions count is the Sessions
    // count, not the visible (Bots) rows the old computed property read.
    #expect(vm.visibleList == .bots)
    expectCounts()

    vm.setVisibleList(.sessions)
    #expect(vm.visibleList == .sessions)
    expectCounts()

    // Pinned + Recent split per list, still independent of visibleList.
    #expect(vm.pinnedEntries.map(\.key) == ["fake-session-gamma"])
    #expect(vm.recentEntries.map(\.key) == ["fake-session-delta"])
    expectCounts()

    vm.setVisibleList(.bots)
    #expect(vm.visibleList == .bots)
    #expect(vm.pinnedEntries.map(\.key) == ["bot-alpha"])
    #expect(vm.recentEntries.map(\.key) == ["bot-beta"])
    expectCounts()

    vm.stop()
}

// MARK: - Sidebar row status tints (issue #223)

private func botLabelsJSON(for list: SidebarListKind) -> String {
    switch list {
    case .longRunning: return #", "labels": ["long-running"]"#
    case .cron: return #", "labels": ["cron"]"#
    case .bots, .sessions: return ""
    }
}

@Test(arguments: SidebarListKind.allCases)
@MainActor func sidebarRowTintsFollowWorkUnreadAndSelection(list: SidebarListKind) async throws {
    let dir = makeTempDir("pf-row-tint")
    defer { try? FileManager.default.removeItem(at: dir) }
    let lbl = botLabelsJSON(for: list)
    let fleetFile = writeFleetJSON(dir, botsJSON: list.isBotList ? """
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"\(lbl)},
        {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"\(lbl)},
        {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"\(lbl)}
        """ : "")
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let alphaKey = list.isBotList ? "bot-alpha" : "fake-session-alpha"
    let betaKey = list.isBotList ? "bot-beta" : "fake-session-beta"
    let gammaKey = list.isBotList ? "bot-gamma" : "fake-session-gamma"
    var initial = AppState(sidebarList: list)
    initial.updateList(list, with: SidebarListState(selected: alphaKey))
    try store.save(initial)
    let baseline = isoDate("2026-01-01T00:00:00Z")
    let updated = baseline.addingTimeInterval(1)
    func rows(activity: String, betaActivityAt: Date, gammaActivityAt: Date) -> [DaemonSessionInfo] {
        [
            DaemonSessionInfo(activeSessionId: "fake-worker-alpha", sessionId: "fake-session-alpha"),
            DaemonSessionInfo(
                activeSessionId: "fake-worker-beta", sessionId: "fake-session-beta",
                activity: activity, hasLiveWorker: true, lastActivityAt: betaActivityAt
            ),
            DaemonSessionInfo(
                activeSessionId: "fake-worker-gamma", sessionId: "fake-session-gamma",
                lastActivityAt: gammaActivityAt
            ),
        ]
    }
    let lister = FakeSessionLister(sessions: rows(activity: "working", betaActivityAt: baseline, gammaActivityAt: baseline))
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: FakeSessionAttacher(snapshots: ["fake-worker-beta": fakeSnapshot(sessionId: "fake-worker-beta")]),
        sender: NoopSessionSender(),
        now: { baseline }
    )
    defer { vm.stop() }
    func entry(_ key: String) throws -> SidebarEntry {
        try #require(vm.visibleEntries.first { $0.key == key })
    }

    await vm.refreshNow()
    #expect(vm.visibleList == list)
    #expect(vm.selectedKey == alphaKey)
    let offlineRead = try entry(gammaKey)
    #expect(!offlineRead.isOnline)
    #expect(vm.rowStatusTint(for: offlineRead) == .idle)
    #expect(!vm.isUnread(betaKey))
    #expect(vm.rowStatusTint(for: try entry(betaKey)) == .running)

    lister.setSessions(rows(activity: "working", betaActivityAt: updated, gammaActivityAt: updated))
    await vm.refreshNow()
    #expect(vm.isUnread(betaKey))
    #expect(vm.rowStatusTint(for: try entry(betaKey)) == .running)
    let offlineUnread = try entry(gammaKey)
    #expect(!offlineUnread.isOnline)
    #expect(vm.rowStatusTint(for: offlineUnread) == .needsAttention)

    lister.setSessions(rows(activity: "idle", betaActivityAt: updated, gammaActivityAt: updated))
    await vm.refreshNow()
    let idleUnread = try entry(betaKey)
    #expect(idleUnread.isOnline)
    #expect(vm.rowStatusTint(for: idleUnread) == .needsAttention)
    vm.select(betaKey)
    #expect(!vm.isUnread(betaKey))
    #expect(vm.rowStatusTint(for: idleUnread) == .idle)
    vm.select(alphaKey)
    #expect(vm.rowStatusTint(for: try entry(betaKey)) == .idle)
}

@Test(arguments: SidebarListKind.allCases)
@MainActor func sidebarRowTintTracksRunningDescendantsWhileAttached(list: SidebarListKind) async throws {
    let dir = makeTempDir("pf-row-tint-child")
    defer { try? FileManager.default.removeItem(at: dir) }
    let lbl = botLabelsJSON(for: list)
    let fleetFile = writeFleetJSON(dir, botsJSON: list.isBotList
        ? #"{"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active""# + lbl + "}" : "")
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(sidebarList: list))
    let rootPath = dir.appendingPathComponent("fake-root.jsonl").path
    let childPath = dir.appendingPathComponent("fake-child.jsonl").path
    let root = DaemonSessionInfo(
        activeSessionId: "fake-worker-alpha", sessionId: "fake-session-alpha",
        activity: "idle", hasLiveWorker: true, sessionFile: rootPath
    )
    let idleChild = DaemonSessionInfo(
        activeSessionId: "fake-worker-child", activity: "idle", hasLiveWorker: true,
        rlmDepth: 1, sessionFile: childPath, parentSessionPath: rootPath
    )
    let runningGrandchild = DaemonSessionInfo(
        activeSessionId: "fake-worker-grandchild", activity: "working", hasLiveWorker: true,
        rlmDepth: 2, parentSessionPath: childPath
    )
    let lister = FakeSessionLister(sessions: [root, idleChild, runningGrandchild])
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: FakeSessionAttacher(snapshots: ["fake-worker-alpha": fakeSnapshot(sessionId: "fake-worker-alpha")]),
        sender: NoopSessionSender()
    )
    defer { vm.stop() }

    await vm.refreshNow()
    #expect(await waitUntil { vm.connectionState == .attached })
    let selected = try #require(vm.selectedEntry)
    #expect(!vm.isWorking(selected))
    #expect(vm.rowStatusTint(for: selected) == .running)

    lister.setSessions([root, idleChild])
    await vm.refreshNow()
    #expect(vm.rowStatusTint(for: try #require(vm.selectedEntry)) == .idle)
}

@Test(arguments: SidebarListKind.allCases)
@MainActor func sidebarRowTintReturnsDirectlyToIdleWhenSelectedRootFinishes(list: SidebarListKind) async throws {
    let dir = makeTempDir("pf-row-tint-finish")
    defer { try? FileManager.default.removeItem(at: dir) }
    let lbl = botLabelsJSON(for: list)
    let fleetFile = writeFleetJSON(dir, botsJSON: list.isBotList
        ? #"{"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active""# + lbl + "}" : "")
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(sidebarList: list))
    let workerID = "fake-worker-alpha"
    let startedAt = isoDate("2026-01-01T00:00:00Z")
    func root(activity: String, at date: Date) -> DaemonSessionInfo {
        DaemonSessionInfo(
            activeSessionId: workerID, sessionId: "fake-session-alpha",
            activity: activity, hasLiveWorker: true, lastActivityAt: date
        )
    }
    let lister = FakeSessionLister(sessions: [root(activity: "working", at: startedAt)])
    let attacher = FakeSessionAttacher(snapshots: [workerID: fakeSnapshot(sessionId: workerID, working: true)])
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        sender: NoopSessionSender(),
        now: { startedAt }
    )
    defer { vm.stop() }

    await vm.refreshNow()
    #expect(await waitUntil { vm.connectionState == .attached })
    let selected = try #require(vm.selectedEntry)
    #expect(vm.rowStatusTint(for: selected) == .running)
    #expect(!vm.isUnread(selected.key))

    // The attached conversation learns about completion before the roster does.
    let handle = try #require(attacher.latestHandle(for: workerID))
    handle.sendEvent(DaemonEventFrame(type: "session_event", value: .object([
        "activeSessionId": .string(workerID),
        "event": .object(["type": .string("agent_end")]),
        "meta": .object(["sequence": .int(2)]),
    ])))
    #expect(await waitUntil { !vm.isSelectedEntryWorking })
    #expect(vm.selectedKey == selected.key)
    #expect(vm.rowStatusTint(for: selected) == .idle)
    #expect(!vm.isUnread(selected.key))

    // The later roster update also must not mark the still-selected row unread.
    lister.setSessions([root(activity: "idle", at: startedAt.addingTimeInterval(1))])
    await vm.refreshNow()
    let finished = try #require(vm.selectedEntry)
    #expect(finished.key == selected.key)
    #expect(vm.rowStatusTint(for: finished) == .idle)
    #expect(!vm.isUnread(finished.key))
}

// MARK: - Opt-in root timing

private final class TimingExportSink: OTLPMetricsTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [Data] = []
    var lastBody: Data? { lock.withLock { bodies.last } }

    func startPost(body: Data, to endpoint: OTLPMetricsEndpoint, timeout: TimeInterval)
        -> @Sendable () async throws -> OTLPHTTPResponse {
        lock.withLock { bodies.append(body) }
        return { OTLPHTTPResponse(statusCode: 200) }
    }
}

private actor TimedTestAttacher: SessionAttacher {
    struct Pending: Sendable {
        let liveID: String
        let trace: AttachTrace?
        let result: CheckedContinuation<AttachResult, any Error>
        let handle: FakeAttachedHandle
    }

    private let calls = AsyncStream<Pending>.makeStream()
    nonisolated var requests: AsyncStream<Pending> { calls.stream }

    func attach(activeSessionId: String, resumeCursor: ResumeCursor?,
                onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
                onDisconnect: @escaping @Sendable () -> Void) async throws -> AttachResult {
        try await attach(activeSessionId: activeSessionId, resumeCursor: resumeCursor, trace: nil,
                         durableSessionId: nil, onEvent: onEvent, onDisconnect: onDisconnect)
    }

    func attach(activeSessionId: String, resumeCursor: ResumeCursor?, trace: AttachTrace?,
                durableSessionId: String?,
                onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
                onDisconnect: @escaping @Sendable () -> Void) async throws -> AttachResult {
        trace?.end(.queueWait)
        trace?.begin(.discovery, round: .first)
        return try await withCheckedThrowingContinuation { result in
            calls.continuation.yield(Pending(liveID: activeSessionId, trace: trace, result: result,
                handle: FakeAttachedHandle(onEvent: onEvent, onDisconnect: onDisconnect)))
        }
    }
}

private struct TimedHeartbeatController: SessionStatusController {
    struct Pending: Sendable {
        let liveID: String
        let completion: CheckedContinuation<Void, Never>
    }

    private let calls = AsyncStream<Pending>.makeStream()
    var requests: AsyncStream<Pending> { calls.stream }

    func heartbeats(activeSessionId: String) async throws -> [HeartbeatJob] {
        await withCheckedContinuation { completion in
            calls.continuation.yield(Pending(liveID: activeSessionId, completion: completion))
        }
        return []
    }

    func availableModels(activeSessionId: String) async throws -> [AvailableModel] { [] }
    func setModel(activeSessionId: String, provider: String, modelId: String) async throws -> AvailableModel {
        AvailableModel(provider: provider, id: modelId)
    }
    func setThinkingLevel(activeSessionId: String, level: String) async throws {}
    func subagents(activeSessionId: String) async throws -> [SubagentChild] { [] }
    func contextStats(activeSessionId: String) async throws -> ContextStats? { nil }
}

@MainActor private struct RootTimingFixture {
    let vm: FleetViewModel
    let lister: FakeSessionLister
    let attacher: TimedTestAttacher
    let sink: TimingExportSink
    let metrics: DaemonRPCMetrics
    let dir: URL
    let time: TimingClock

    init(online: Bool = true, exporter: Bool = true, sender: any SessionSender = QuickReplySender(),
         time: TimingClock = TimingClock(), statusController: (any SessionStatusController)? = nil) throws {
        self.time = time
        dir = makeTempDir("pf-root-timing")
        let fleet = writeFleetJSON(dir, botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "fake-alpha", "status": "active"},
            {"name": "bot-beta", "sessionId": "fake-beta", "status": "active"}
        """#)
        lister = FakeSessionLister(sessions: online ? [
            .init(activeSessionId: "live-alpha", sessionId: "fake-alpha", activity: "idle", hasLiveWorker: true),
            .init(activeSessionId: "live-beta", sessionId: "fake-beta", activity: "idle", hasLiveWorker: true),
        ] : [])
        attacher = TimedTestAttacher()
        sink = TimingExportSink()
        metrics = exporter
            ? DaemonRPCMetrics(endpoint: try #require(OTLPMetricsEndpoint.parse("http://localhost:4318")), transport: sink)
            : DaemonRPCMetrics()
        let store = StateStore(url: dir.appendingPathComponent("state.json"))
        try store.save(AppState(selected: "bot-alpha"))
        let clock = time.clock
        let origin = clock.now()
        let epoch = Date(timeIntervalSince1970: 1_700_000_000)
        let sessionDir = dir
        vm = FleetViewModel(store: store, rosterService: RosterService(fleetFile: fleet, lister: lister),
                            attacher: attacher, sender: sender, statusController: statusController,
                            killer: nil, sessionPath: { sessionDir.appendingPathComponent("\($0).jsonl").path },
                            reconnectDelay: 0,
                            now: { epoch.addingTimeInterval(DaemonRPCMetrics.elapsedSeconds(from: origin, to: clock.now())) },
                            sleep: { time.advance(.seconds($0)) }, rpcMetrics: metrics)
        vm.conversationTimingClock = clock
    }

    func observeSpinner() {
        vm.observeConversationPresentation(vm.conversationPresentation(showingSpinner: true))
    }

    func present() {
        let signal = vm.conversationPresentation(showingSpinner: false)
        vm.observeConversationPresentation(signal)
        if let signal { vm.finishConversationPresentation(signal) }
    }
}

private extension TimedTestAttacher.Pending {
    func succeed(withTranscript: Bool = false) {
        trace?.end(.discovery, round: .first)
        trace?.begin(.mainResume)
        let message: JSONValue = .object(["role": .string("assistant"), "content": .string("Fake answer")])
        result.resume(returning: AttachResult(
            snapshot: fakeSnapshot(sessionId: liveID, messages: withTranscript ? [message] : []), handle: handle
        ))
    }

    func timeOut() { result.resume(throwing: DaemonDiscovery.DiscoveryError.timedOut) }
}

// Wait for a state transition, not elapsed wall time. Yield the executor so
// the task that owns the transition can run; the test harness bounds failures.
@MainActor private func timingState(_ predicate: () -> Bool) async -> Bool {
    for _ in 0..<10_000 {
        if predicate() { return true }
        await Task.yield()
    }
    return predicate()
}

@Test @MainActor func timedDiscoveryTimeoutKeepsRosterRowsAndCountsSeparateRetrySpinners() async throws {
    let fixture = try RootTimingFixture()
    let vm = fixture.vm
    defer { vm.stop(); try? FileManager.default.removeItem(at: fixture.dir) }
    var requests = fixture.attacher.requests.makeAsyncIterator()
    await vm.refreshNow()
    let first = try #require(await requests.next())
    fixture.observeSpinner()
    fixture.time.advance(.seconds(10))
    first.timeOut()
    try #require(await timingState { if case .error = vm.connectionState { true } else { false } })
    guard case let .error(reason) = vm.connectionState else { return }
    #expect(reason == DaemonDiscovery.DiscoveryError.timedOut.description)
    fixture.present()
    fixture.lister.setFailure(DaemonDiscovery.DiscoveryError.timedOut)
    await vm.refreshNow()
    #expect(vm.recentEntries.map(\.key).contains("bot-alpha"))
    guard case .daemonUnreachable = vm.rosterFailure else { Issue.record("Expected last-good roster failure"); return }
    fixture.lister.setFailure(nil)
    for _ in 0..<3 {
        await vm.refreshNow()
        let attempt = try #require(await requests.next())
        fixture.observeSpinner()
        fixture.time.advance(.seconds(1))
        attempt.timeOut()
        try #require(await timingState { if case .error = vm.connectionState { true } else { false } })
        fixture.present()
    }
    vm.retryAttach()
    let retry = try #require(await requests.next())
    retry.succeed(withTranscript: true)
    try #require(await timingState { vm.connectionState == .attached })
    fixture.present()
    let metrics = fixture.metrics.snapshot()
    #expect(metrics.attachDataPoint(phase: .total, trigger: .selection, outcome: .timeout)?.count == 1)
    #expect(metrics.attachDataPoint(phase: .attachingVisible, trigger: .roster, outcome: .ok)?.sumSeconds == 3)
    #expect(metrics.attachDataPoint(phase: .total, trigger: .userRetry, outcome: .ok)?.count == 1)
    #expect(metrics.selectionDataPoint(phase: .liveTotal, start: .launch, outcome: .timeout)?.count == 1)
    #expect(metrics.selectionDataPoint(phase: .liveTotal, start: .launch, result: .transcript, outcome: .ok) == nil)
}

@Test @MainActor func timedSelectionRejectsOldSuccessOverABAAndFlushesCancellation() async throws {
    let fixture = try RootTimingFixture()
    let vm = fixture.vm
    defer { vm.stop(); try? FileManager.default.removeItem(at: fixture.dir) }
    var requests = fixture.attacher.requests.makeAsyncIterator()
    await vm.refreshNow()
    let firstA = try #require(await requests.next())
    fixture.observeSpinner()
    vm.select("bot-beta")
    let b = try #require(await requests.next())
    fixture.observeSpinner()
    vm.select("bot-alpha")
    let currentA = try #require(await requests.next())
    fixture.observeSpinner()
    #expect(firstA.liveID == currentA.liveID)
    #expect(firstA.trace?.id != currentA.trace?.id)
    firstA.succeed(withTranscript: true)
    b.succeed(withTranscript: true)
    // Terminate while the final selection is still outstanding.
    vm.stopBlocking()
    let body = try #require(fixture.sink.lastBody)
    let decoded = try checkOTLP(body, gauge: true, histograms: [],
                               conversation: ["primefleet.attach.phase.duration", "primefleet.selection.phase.duration"])
    #expect(!decoded.isEmpty)
    currentA.succeed(withTranscript: true)
    let snapshot = fixture.metrics.snapshot()
    #expect(snapshot.attachDataPoint(phase: .total, trigger: .selection, outcome: .cancelled)?.count == 3)
    #expect(snapshot.attachDataPoint(phase: .attachingVisible, trigger: .selection, outcome: .cancelled)?.count == 3)
    #expect(snapshot.attachDataPoint(phase: .total, trigger: .selection, outcome: .ok) == nil)
    #expect(snapshot.selectionDataPoint(phase: .visibleTotal, start: .online, outcome: .cancelled)?.count == 2)
}

@Test @MainActor func timedRestoredOfflineSelectionDoesNotDwellAndWakeAttachesWithOwnTrigger() async throws {
    let fixture = try RootTimingFixture(online: false)
    let vm = fixture.vm
    defer { vm.stop(); try? FileManager.default.removeItem(at: fixture.dir) }
    var requests = fixture.attacher.requests.makeAsyncIterator()
    await vm.refreshNow()
    fixture.present()
    let restored = fixture.metrics.snapshot()
    #expect(restored.selectionDataPoint(phase: .visibleTotal, start: .launch, result: .offlineIdle, outcome: .ok)?.count == 1)
    #expect(restored.selectionDataPoints.allSatisfy { $0.key.phase != .dwell })
    let wake = Task { await vm.wake("bot-alpha") }
    let request = try #require(await requests.next())
    request.succeed()
    await wake.value
    fixture.present()
    #expect(fixture.metrics.snapshot().attachDataPoint(phase: .total, trigger: .wake, outcome: .ok)?.count == 1)
}

@Test @MainActor func timedOfflineSelectionRecordsDwellWakeAndWakePostAttach() async throws {
    let time = TimingClock()
    let sender = QuickReplySender(beforeOpenReturns: { time.advance(.seconds(2)) })
    let status = TimedHeartbeatController()
    let fixture = try RootTimingFixture(online: false, sender: sender, time: time, statusController: status)
    let vm = fixture.vm
    defer { vm.stop(); try? FileManager.default.removeItem(at: fixture.dir) }
    var attaches = fixture.attacher.requests.makeAsyncIterator()
    var heartbeats = status.requests.makeAsyncIterator()
    await vm.refreshNow()
    vm.select("bot-beta")
    #expect(vm.isDwellingWake("bot-beta"))

    // The injected dwell sleep advances the clock by one tick. The open
    // advances it separately, and reaching attach means that wake has ended.
    let attach = try #require(await attaches.next())
    #expect(attach.liveID == "woken-beta")
    let opened = fixture.metrics.snapshot()
    let dwell = opened.selectionDataPoint(phase: .dwell, start: .offline, outcome: .ok)
    #expect(dwell?.count == 1)
    #expect(dwell?.sumSeconds == WakeCoordinator.dwellDuration)
    let wake = opened.selectionDataPoint(phase: .wake, start: .offline, outcome: .ok)
    #expect(wake?.count == 1)
    #expect(wake?.sumSeconds == 2)

    attach.succeed(withTranscript: true)
    let heartbeat = try #require(await heartbeats.next())
    #expect(heartbeat.liveID == attach.liveID)
    #expect(vm.connectionState == .attached)
    #expect(fixture.metrics.snapshot().attachDataPoint(phase: .postAttach, trigger: .wake, outcome: .ok) == nil)
    time.advance(.seconds(3))
    heartbeat.completion.resume()
    try #require(await timingState { !vm.isSelectedEntryWaking })
    let postAttach = fixture.metrics.snapshot().attachDataPoint(phase: .postAttach, trigger: .wake, outcome: .ok)
    #expect(postAttach?.count == 1)
    #expect(postAttach?.sumSeconds == 3)
}

@Test @MainActor func timedRootAttachRecordsPostAttachAfterHeartbeatRefresh() async throws {
    let status = TimedHeartbeatController()
    let fixture = try RootTimingFixture(statusController: status)
    let vm = fixture.vm
    defer { vm.stop(); try? FileManager.default.removeItem(at: fixture.dir) }
    var attaches = fixture.attacher.requests.makeAsyncIterator()
    var heartbeats = status.requests.makeAsyncIterator()
    await vm.refreshNow()
    let attach = try #require(await attaches.next())

    // The online selection fetches heartbeats even before its snapshot arrives.
    // Release that fetch first so only the post-install fetch remains in flight.
    let selectionHeartbeat = try #require(await heartbeats.next())
    #expect(selectionHeartbeat.liveID == attach.liveID)
    selectionHeartbeat.completion.resume()
    try #require(await timingState { !vm.isFetchingHeartbeats })
    fixture.time.advance(.seconds(1))
    attach.succeed(withTranscript: true)

    let heartbeat = try #require(await heartbeats.next())
    #expect(heartbeat.liveID == attach.liveID)
    #expect(vm.connectionState == .attached)
    #expect(fixture.metrics.snapshot().attachDataPoint(phase: .postAttach, trigger: .selection, outcome: .ok) == nil)
    fixture.time.advance(.seconds(2))
    heartbeat.completion.resume()
    try #require(await timingState { !vm.isFetchingHeartbeats })
    let postAttach = fixture.metrics.snapshot().attachDataPoint(phase: .postAttach, trigger: .selection, outcome: .ok)
    #expect(postAttach?.count == 1)
    #expect(postAttach?.sumSeconds == 2)
}

@Test @MainActor func successfulSelectionReportsTranscriptOnlyOnceAcrossReconnect() async throws {
    let fixture = try RootTimingFixture()
    let vm = fixture.vm
    defer { vm.stop(); try? FileManager.default.removeItem(at: fixture.dir) }
    var requests = fixture.attacher.requests.makeAsyncIterator()
    await vm.refreshNow()
    let first = try #require(await requests.next())
    first.succeed(withTranscript: true)
    try #require(await timingState { vm.connectionState == .attached })
    fixture.present()
    first.handle.triggerDisconnect()
    let reconnect = try #require(await requests.next())
    #expect(reconnect.trace?.id != first.trace?.id)
    reconnect.succeed()
    try #require(await timingState { vm.connectionState == .attached })
    fixture.present()
    let snapshot = fixture.metrics.snapshot()
    #expect(snapshot.attachDataPoint(phase: .total, trigger: .reconnect, outcome: .ok)?.count == 1)
    #expect(snapshot.selectionDataPoint(phase: .liveTotal, start: .launch, result: .transcript, outcome: .ok)?.count == 1)
    #expect(snapshot.selectionDataPoint(phase: .visibleTotal, start: .launch, result: .transcript, outcome: .ok)?.count == 1)
    #expect(snapshot.selectionDataPoints.filter { $0.key.phase == .liveTotal }.count == 1)
}

@Test @MainActor func conversationTimingOffDoesNotPassTraceOrScheduleTimer() async throws {
    let fixture = try RootTimingFixture(exporter: false)
    let vm = fixture.vm
    defer { vm.stop(); try? FileManager.default.removeItem(at: fixture.dir) }
    var requests = fixture.attacher.requests.makeAsyncIterator()
    await vm.refreshNow()
    let request = try #require(await requests.next())
    #expect(request.trace == nil)
    #expect(vm.conversationPresentation(showingSpinner: true) == nil)
    #expect(fixture.time.scheduleCount == 0)
    request.succeed()
    #expect(fixture.metrics.snapshot().isEmpty)
}
