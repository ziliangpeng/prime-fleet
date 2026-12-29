import Foundation
import Testing
@testable import FleetCore

// Issue #24: the Bots / Sessions sidebar toggle — list membership, display
// names, per-list pins/order/selection/unread, shortcut scope, sending and
// waking sessions through the (fake) daemon, and the Ctrl+Tab toggle.
// All daemon interactions go through fakes; no real daemon is ever contacted.

private func makeTempDir(_ prefix: String = "pf-sessions") -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeFleetJSON(_ dir: URL, botsJSON: String) -> FleetFile {
    let url = dir.appendingPathComponent("fleet/fleet.json")
    try! FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let payload = "{\"version\": 1, \"bots\": [\(botsJSON)]}"
    try! Data(payload.utf8).write(to: url)
    return FleetFile(url: url)
}

private func isoDate(_ raw: String) -> Date {
    ISO8601DateFormatter().date(from: raw)!
}

private func waitUntil(
    // Stall guard, not a timing budget (#500): hosted scheduling starvation
    // has expired 5 s dwell-attach waits three times (dwell sighting #3 on
    // run of #496). 55 s absorbs that tier; a false condition still fails.
    timeout: TimeInterval = 55,
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    return await condition()
}

// MARK: - In-memory fakes

private final class FakeLister: SessionLister, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [DaemonSessionInfo]

    init(sessions: [DaemonSessionInfo] = []) {
        self.sessions = sessions
    }

    func setSessions(_ sessions: [DaemonSessionInfo]) {
        lock.withLock { self.sessions = sessions }
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        lock.withLock { sessions }
    }
}

private final class FakeHandle: AttachedSessionHandle, @unchecked Sendable {
    private let lock = NSLock()
    private let onEvent: @Sendable (DaemonEventFrame) -> Void
    private var started = false
    private(set) var detached = false

    init(onEvent: @escaping @Sendable (DaemonEventFrame) -> Void) {
        self.onEvent = onEvent
    }

    func startDeliveringEvents() {
        lock.withLock { started = true }
    }

    func detach() async {
        lock.withLock { detached = true }
    }

    func push(_ frame: DaemonEventFrame) {
        let ready = lock.withLock { started && !detached }
        if ready { onEvent(frame) }
    }
}

private final class FakeAttacher: SessionAttacher, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [String: DaemonSnapshot]
    private var handles: [String: FakeHandle] = [:]
    private var attachedIds: [String] = []

    init(snapshots: [String: DaemonSnapshot] = [:]) {
        self.snapshots = snapshots
    }

    func setSnapshot(_ snapshot: DaemonSnapshot, for activeSessionId: String) {
        lock.withLock { snapshots[activeSessionId] = snapshot }
    }

    func latestHandle(for activeSessionId: String) -> FakeHandle? {
        lock.withLock { handles[activeSessionId] }
    }

    func recordedAttachedIds() -> [String] {
        lock.withLock { attachedIds }
    }

    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        let snapshot: DaemonSnapshot? = lock.withLock {
            attachedIds.append(activeSessionId)
            return snapshots[activeSessionId]
        }
        guard let snapshot else {
            throw DaemonClient.ClientError.daemonRefusal("attach", "no such session")
        }
        let handle = FakeHandle(onEvent: onEvent)
        lock.withLock { handles[activeSessionId] = handle }
        return AttachResult(snapshot: snapshot, handle: handle)
    }
}

private final class FakeSender: SessionSender, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [(activeSessionId: String, message: String, mode: SendMode)] = []
    private var openedPaths: [String] = []
    private var wokenIds: [String: String] = [:]
    private var sendFailure: String?

    func setSendFailure(_ message: String?) {
        lock.withLock { sendFailure = message }
    }

    /// Makes `openSavedSession` return `wokenId` for every path.
    func setWokenId(_ wokenId: String) {
        lock.withLock { wokenIds["*"] = wokenId }
    }

    func recordedSends() -> [(activeSessionId: String, message: String, mode: SendMode)] {
        lock.withLock { sent }
    }

    func recordedOpenedPaths() -> [String] {
        lock.withLock { openedPaths }
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        try lock.withLock {
            if let sendFailure { throw DaemonClient.ClientError.daemonRefusal("prompt", sendFailure) }
            sent.append((activeSessionId, message, mode))
        }
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        lock.withLock {
            openedPaths.append(sessionPath)
            return wokenIds["*"] ?? "woken-fake"
        }
    }
}

private func fakeSnapshot(sessionId: String, messages: [JSONValue] = []) -> DaemonSnapshot {
    DaemonSnapshot(
        activeSessionId: sessionId,
        sessionFile: "/tmp/\(sessionId).jsonl",
        snapshot: .object([
            "state": .object([
                "status": .string("idle"),
                "isStreaming": .bool(false),
            ]),
        ]),
        messages: messages,
        lastEventSequence: 1,
        lastEventGeneration: "g1",
        chunkCount: 1
    )
}

/// A daemon `list` row, in the shape `prime-agent list --all --json` returns.
private func listRow(
    _ id: String,
    durableId: String? = nil,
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
        sessionId: durableId ?? id,
        name: name,
        activity: activity,
        lifecycle: lifecycle,
        hasLiveWorker: online,
        lastActivityAt: lastActivityAt,
        rlmDepth: depth,
        firstMessage: firstMessage,
        sessionFile: sessionFile ?? "/tmp/pf-fake-sessions/\(id).jsonl"
    )
}

@MainActor
private func makeViewModel(
    dir: URL,
    lister: FakeLister,
    botsJSON: String = #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
        """#,
    attacher: FakeAttacher = FakeAttacher(),
    sender: FakeSender = FakeSender(),
    now: @escaping @Sendable () -> Date = { Date() }
) -> FleetViewModel {
    FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: writeFleetJSON(dir, botsJSON: botsJSON), lister: lister),
        attacher: attacher,
        sender: sender,
        sessionPath: { sessionId in "/tmp/pf-fake-agent/sessions/\(sessionId).jsonl" },
        now: now
    )
}

// MARK: - List membership and display names

@Test @MainActor func sessionsListMembershipAndDisplayNamesInViewModel() async throws {
    let dir = makeTempDir()
    let t1 = isoDate("2026-01-01T00:00:00Z")
    let t2 = isoDate("2026-01-02T00:00:00Z")
    let t3 = isoDate("2026-01-03T00:00:00Z")
    let lister = FakeLister(sessions: [
        listRow("live-alpha", durableId: "fake-session-alpha", name: "bot-alpha", online: true, lastActivityAt: t3),
        listRow("live-gamma", durableId: "fake-session-gamma", name: "bot-gamma", online: false, lastActivityAt: t1),
        listRow("live-research", name: "research-notes", online: true, lastActivityAt: t3),
        listRow("live-unnamed", online: true, firstMessage: "Summarize the quarterly fake metrics report.",
                lastActivityAt: t2),
        listRow("fake-sub-worker", name: "worker", depth: 1, online: true, lastActivityAt: t3),
        listRow("fake-old-notes", name: "old-notes", lifecycle: "archived", lastActivityAt: t3),
        listRow("fake-draft-plan", lifecycle: "draft", online: false, lastActivityAt: t1),
    ])
    let vm = makeViewModel(dir: dir, lister: lister)
    await vm.refreshNow()

    // Bots list unchanged: only active fleet bots.
    #expect(vm.visibleList == .bots)
    #expect(Set(vm.visibleEntries.map(\.key)) == Set(["bot-alpha", "bot-gamma"]))

    // Sessions list: root, non-bot, non-archived sessions only.
    vm.setVisibleList(.sessions)
    #expect(vm.visibleEntries.map(\.key) == ["live-research", "live-unnamed", "fake-draft-plan"])

    let research = vm.visibleEntries[0]
    #expect(research.displayName == "research-notes")
    #expect(!research.isDisplayNameDerived)
    #expect(research.isOnline)
    #expect(research.activeSessionId == "live-research")

    // An unnamed session shows its first message (single line, truncated).
    let unnamed = vm.visibleEntries[1]
    #expect(unnamed.displayName == "Summarize the quarterly fake metrics report.")
    #expect(unnamed.isDisplayNameDerived)

    // A draft is offline and keyed by its session id.
    let draft = vm.visibleEntries[2]
    #expect(draft.key == "fake-draft-plan")
    #expect(!draft.isOnline)
    #expect(draft.activeSessionId == nil)
    vm.stop()
}

// MARK: - Toggle: switches lists, persists, keeps per-list selection

@Test @MainActor func toggleSwitchesListsAndKeepsPerListSelection() async throws {
    let dir = makeTempDir()
    let lister = FakeLister(sessions: [
        listRow("live-alpha", durableId: "fake-session-alpha", name: "bot-alpha", online: true),
        listRow("live-research", name: "research-notes", online: true),
    ])
    let vm = makeViewModel(dir: dir, lister: lister)
    await vm.refreshNow()

    vm.select("bot-alpha")
    #expect(vm.visibleList == .bots)
    #expect(vm.selectedKey == "bot-alpha")

    // Switching lists switches the conversation pane to that list's selection.
    vm.setVisibleList(.sessions)
    #expect(vm.selectedKey == "live-research")
    vm.select("live-research")

    // Cmd+E / Ctrl+Tab cycles B → S → L → C → B; each list keeps its own selection.
    vm.toggleVisibleList()
    #expect(vm.visibleList == .longRunning)
    vm.toggleVisibleList()
    #expect(vm.visibleList == .cron)
    vm.toggleVisibleList()
    #expect(vm.visibleList == .bots)
    #expect(vm.selectedKey == "bot-alpha")
    vm.toggleVisibleList()
    #expect(vm.visibleList == .sessions)
    #expect(vm.selectedKey == "live-research")
    vm.stop()

    // The choice and both selections survive a restart.
    let restarted = makeViewModel(dir: dir, lister: lister)
    #expect(restarted.visibleList == .sessions)
    await restarted.refreshNow()
    #expect(restarted.selectedKey == "live-research")
    restarted.setVisibleList(.bots)
    #expect(restarted.selectedKey == "bot-alpha")
    restarted.stop()
}

// MARK: - Per-list pins, ordering and shortcut scope

@Test @MainActor func pinsOrderingAndShortcutsArePerList() async throws {
    let dir = makeTempDir()
    let t1 = isoDate("2026-01-01T00:00:00Z")
    let t2 = isoDate("2026-01-02T00:00:00Z")
    let t3 = isoDate("2026-01-03T00:00:00Z")
    let lister = FakeLister(sessions: [
        listRow("live-alpha", durableId: "fake-session-alpha", name: "bot-alpha", online: true, lastActivityAt: t3),
        listRow("live-s1", name: "session-one", online: true, lastActivityAt: t1),
        listRow("live-s2", name: "session-two", online: true, lastActivityAt: t2),
        listRow("live-s3", name: "session-three", online: true, lastActivityAt: t3),
    ])
    let vm = makeViewModel(dir: dir, lister: lister)
    await vm.refreshNow()

    // Pin a bot, then switch and pin a session: records stay separate.
    vm.pin("bot-alpha")
    vm.setVisibleList(.sessions)
    vm.pin("live-s2")
    #expect(vm.pinnedEntries.map(\.key) == ["live-s2"])
    #expect(vm.recentEntries.map(\.key) == ["live-s3", "live-s1"])
    #expect(vm.state.pinned == ["bot-alpha"])
    #expect(vm.state.sessionsList.pinned == ["live-s2"])

    // Cmd+1..9 and the number badges act only on the visible list.
    #expect(vm.shortcutNumber(for: vm.visibleEntries[0]) == 1)
    let botEntry = SidebarEntry(kind: .bots, key: "bot-alpha")
    #expect(vm.shortcutNumber(for: botEntry) == nil)
    vm.select(atSidebarIndex: 1)
    #expect(vm.selectedKey == "live-s3")

    // Drag-reorder within the sessions Pinned section leaves bots pins alone.
    vm.movePinned(fromOffsets: IndexSet(integer: 0), toOffset: 1)
    #expect(vm.state.sessionsList.pinned == ["live-s2"])
    vm.pin("live-s1")
    vm.movePinned(fromOffsets: IndexSet(integer: 0), toOffset: 2)
    #expect(vm.state.sessionsList.pinned == ["live-s1", "live-s2"])
    #expect(vm.state.pinned == ["bot-alpha"])

    // Cmd+Shift+X (togglePinSelected) acts on the visible list's selection.
    vm.select("live-s2")
    vm.togglePinSelected()
    #expect(vm.state.sessionsList.pinned == ["live-s1"])
    #expect(vm.state.pinned == ["bot-alpha"])

    // Unpin from the bots list does not touch session records.
    vm.setVisibleList(.bots)
    vm.unpin("bot-alpha")
    #expect(vm.state.pinned == [])
    #expect(vm.state.sessionsList.pinned == ["live-s1"])
    vm.stop()
}

// MARK: - Unread per list

@Test @MainActor func unreadAccumulatesPerListAndClearsOnSelect() async throws {
    let dir = makeTempDir()
    let t0 = isoDate("2025-12-31T00:00:00Z")
    let t1 = isoDate("2026-01-01T00:00:00Z")
    let later = isoDate("2026-06-01T00:00:00Z")
    let lister = FakeLister(sessions: [
        listRow("live-alpha", durableId: "fake-session-alpha", name: "bot-alpha", online: true, lastActivityAt: t1),
        listRow("live-delta", durableId: "fake-session-delta", name: "bot-delta", online: true, lastActivityAt: t1),
        listRow("live-s1", name: "session-one", online: true, lastActivityAt: t1),
        listRow("live-s2", name: "session-two", online: true, lastActivityAt: t1),
    ])
    let vm = makeViewModel(
        dir: dir,
        lister: lister,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
            {"name": "bot-delta", "sessionId": "fake-session-delta", "status": "active"}
            """#,
        now: { t0 }
    )
    await vm.refreshNow()
    #expect(vm.selectedKey == "bot-alpha")
    vm.setVisibleList(.sessions)
    #expect(vm.selectedKey == "live-s1")
    vm.select("live-s1")

    // While the Sessions list is visible, new activity on the unselected
    // bot-delta accumulates unread state on the hidden Bots list.
    lister.setSessions([
        listRow("live-alpha", durableId: "fake-session-alpha", name: "bot-alpha", online: true, lastActivityAt: t1),
        listRow("live-delta", durableId: "fake-session-delta", name: "bot-delta", online: true, lastActivityAt: later),
        listRow("live-s1", name: "session-one", online: true, lastActivityAt: t1),
        listRow("live-s2", name: "session-two", online: true, lastActivityAt: t1),
    ])
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    #expect(vm.isUnread("bot-delta"))
    vm.select("bot-delta")
    #expect(!vm.isUnread("bot-delta"))

    // Symmetrically: session activity while Bots is visible marks an
    // unselected session unread.
    lister.setSessions([
        listRow("live-alpha", durableId: "fake-session-alpha", name: "bot-alpha", online: true, lastActivityAt: t1),
        listRow("live-delta", durableId: "fake-session-delta", name: "bot-delta", online: true, lastActivityAt: later),
        listRow("live-s1", name: "session-one", online: true, lastActivityAt: t1),
        listRow("live-s2", name: "session-two", online: true, lastActivityAt: later),
    ])
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    #expect(vm.selectedKey == "live-s1")
    #expect(vm.isUnread("live-s2"))
    vm.select("live-s2")
    #expect(!vm.isUnread("live-s2"))
    vm.stop()
}

// MARK: - Sending to a session and waking an offline session

@Test @MainActor func sendingToOnlineSessionGoesThroughTheDaemon() async throws {
    let dir = makeTempDir()
    let sender = FakeSender()
    let attacher = FakeAttacher(snapshots: ["live-research": fakeSnapshot(sessionId: "live-research")])
    let lister = FakeLister(sessions: [
        listRow("live-alpha", durableId: "fake-session-alpha", name: "bot-alpha", online: true),
        listRow("live-research", name: "research-notes", online: true),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, sender: sender)
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    vm.select("live-research")
    _ = await waitUntil { vm.connectionState == .attached }

    vm.currentDraft = "Hello session"
    await vm.sendMessage(mode: .followUp)

    let sent = sender.recordedSends()
    #expect(sent.count == 1)
    #expect(sent[0].activeSessionId == "live-research")
    #expect(sent[0].message == "Hello session")
    #expect(sent[0].mode == .followUp)
    #expect(sender.recordedOpenedPaths().isEmpty)

    // lastSentAt lands in the sessions list's records and reorders Recent.
    #expect(vm.state.sessionsList.lastSentAt["live-research"] != nil)
    #expect(vm.state.lastSentAt.isEmpty)
    vm.stop()
}

@Test @MainActor func wakingOfflineSessionUsesTheDaemonRowSessionFile() async throws {
    let dir = makeTempDir()
    let sender = FakeSender()
    sender.setWokenId("woken-fake-draft-plan")
    let attacher = FakeAttacher(
        snapshots: ["woken-fake-draft-plan": fakeSnapshot(sessionId: "fake-draft-plan")]
    )
    let lister = FakeLister(sessions: [
        listRow("fake-draft-plan", lifecycle: "draft", online: false,
                firstMessage: "Draft a plan for the fake fixture rollout.",
                sessionFile: "/tmp/pf-fake-sessions/fake-draft-plan.jsonl"),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, sender: sender)
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    vm.select("fake-draft-plan")
    #expect(vm.connectionState == .offline)

    vm.currentDraft = "Wake the draft"
    await vm.sendMessage()

    // The wake goes through the daemon with the row's sessionFile, then the
    // message is sent to the woken live id — exactly like waking a bot.
    #expect(sender.recordedOpenedPaths() == ["/tmp/pf-fake-sessions/fake-draft-plan.jsonl"])
    let sent = sender.recordedSends()
    #expect(sent.count == 1)
    #expect(sent[0].activeSessionId == "woken-fake-draft-plan")
    #expect(sent[0].message == "Wake the draft")
    #expect(attacher.recordedAttachedIds().last == "woken-fake-draft-plan")
    vm.stop()
}

// MARK: - Explicit list selection (issue #26) is idempotent

@Test @MainActor func setVisibleListToTheAlreadyVisibleListIsIdempotent() async throws {
    let dir = makeTempDir()
    let lister = FakeLister(sessions: [
        listRow("live-alpha", durableId: "fake-session-alpha", name: "bot-alpha", online: true),
        listRow("live-research", name: "research-notes", online: true),
    ])
    let vm = makeViewModel(dir: dir, lister: lister)
    await vm.refreshNow()

    vm.select("bot-alpha")
    vm.setVisibleList(.sessions)
    #expect(vm.visibleList == .sessions)
    vm.select("live-research")

    // Cmd+Shift+] / Right while Sessions is already shown: nothing changes.
    vm.setVisibleList(.sessions)
    #expect(vm.visibleList == .sessions)
    #expect(vm.selectedKey == "live-research")
    #expect(vm.state.sidebarList == .sessions)

    // Switching to Bots keeps the bots list's own selection where it was.
    vm.setVisibleList(.bots)
    #expect(vm.visibleList == .bots)
    #expect(vm.selectedKey == "bot-alpha")

    // Cmd+Shift+[ while Bots is already shown: still idempotent.
    vm.setVisibleList(.bots)
    #expect(vm.visibleList == .bots)
    #expect(vm.selectedKey == "bot-alpha")
    #expect(vm.state.sidebarList == .bots)
    vm.stop()
}

// MARK: - Ctrl+Tab toggle key logic

@Test func ctrlTabToggleKeyLogicMatchesOnlyPlainControlTab() {
    #expect(SidebarToggleKeyLogic.shouldToggle(
        charactersIgnoringModifiers: "\t",
        controlPressed: true, optionPressed: false, commandPressed: false, shiftPressed: false
    ))
    #expect(!SidebarToggleKeyLogic.shouldToggle(
        charactersIgnoringModifiers: "\t",
        controlPressed: false, optionPressed: false, commandPressed: false, shiftPressed: false
    ))
    // Other keys and modifier combinations are left to AppKit.
    #expect(!SidebarToggleKeyLogic.shouldToggle(
        charactersIgnoringModifiers: "a",
        controlPressed: true, optionPressed: false, commandPressed: false, shiftPressed: false
    ))
    #expect(!SidebarToggleKeyLogic.shouldToggle(
        charactersIgnoringModifiers: "\t",
        controlPressed: true, optionPressed: true, commandPressed: false, shiftPressed: false
    ))
    #expect(!SidebarToggleKeyLogic.shouldToggle(
        charactersIgnoringModifiers: "\t",
        controlPressed: true, optionPressed: false, commandPressed: true, shiftPressed: false
    ))
    #expect(!SidebarToggleKeyLogic.shouldToggle(
        charactersIgnoringModifiers: "\t",
        controlPressed: true, optionPressed: false, commandPressed: false, shiftPressed: true
    ))
    #expect(!SidebarToggleKeyLogic.shouldToggle(
        charactersIgnoringModifiers: nil,
        controlPressed: true, optionPressed: false, commandPressed: false, shiftPressed: false
    ))
}

// MARK: - Cmd+Shift+E reverse-cycle key logic

@Test func reverseCycleKeyLogicMatchesOnlyExactCmdShiftE() {
    // Exact Cmd+Shift+E matches on either character case.
    #expect(SidebarToggleKeyLogic.shouldReverseCycle(
        charactersIgnoringModifiers: "E",
        controlPressed: false, optionPressed: false, commandPressed: true, shiftPressed: true
    ))
    #expect(SidebarToggleKeyLogic.shouldReverseCycle(
        charactersIgnoringModifiers: "e",
        controlPressed: false, optionPressed: false, commandPressed: true, shiftPressed: true
    ))
    // Plain Cmd+E stays with the menu item's forward cycle.
    #expect(!SidebarToggleKeyLogic.shouldReverseCycle(
        charactersIgnoringModifiers: "e",
        controlPressed: false, optionPressed: false, commandPressed: true, shiftPressed: false
    ))
    // Extra modifiers, missing modifiers, other keys, and missing
    // characters are left to AppKit's normal behavior.
    #expect(!SidebarToggleKeyLogic.shouldReverseCycle(
        charactersIgnoringModifiers: "E",
        controlPressed: false, optionPressed: true, commandPressed: true, shiftPressed: true
    ))
    #expect(!SidebarToggleKeyLogic.shouldReverseCycle(
        charactersIgnoringModifiers: "E",
        controlPressed: true, optionPressed: false, commandPressed: true, shiftPressed: true
    ))
    #expect(!SidebarToggleKeyLogic.shouldReverseCycle(
        charactersIgnoringModifiers: "E",
        controlPressed: false, optionPressed: false, commandPressed: false, shiftPressed: true
    ))
    #expect(!SidebarToggleKeyLogic.shouldReverseCycle(
        charactersIgnoringModifiers: "E",
        controlPressed: false, optionPressed: false, commandPressed: false, shiftPressed: false
    ))
    #expect(!SidebarToggleKeyLogic.shouldReverseCycle(
        charactersIgnoringModifiers: "f",
        controlPressed: false, optionPressed: false, commandPressed: true, shiftPressed: true
    ))
    #expect(!SidebarToggleKeyLogic.shouldReverseCycle(
        charactersIgnoringModifiers: "\t",
        controlPressed: true, optionPressed: false, commandPressed: false, shiftPressed: false
    ))
    #expect(!SidebarToggleKeyLogic.shouldReverseCycle(
        charactersIgnoringModifiers: nil,
        controlPressed: false, optionPressed: false, commandPressed: true, shiftPressed: true
    ))
}

// MARK: - Demo mode includes fake non-bot sessions

@Test @MainActor func demoModeIncludesNonBotSessions() async throws {
    let dir = makeTempDir("pf-sessions-demo")
    let env = try DemoEnvironment(agentDirectory: dir, resetFleetFile: true, enablePeriodicDemoEvents: false)
    defer { env.stop() }
    let vm = env.makeViewModel(foregroundInterval: 60, backgroundInterval: 60)
    await vm.refreshNow()

    vm.setVisibleList(.sessions)
    let keys = Set(vm.visibleEntries.map(\.key))
    #expect(keys.contains("fake-session-research"))
    #expect(keys.contains("fake-session-unnamed"))
    #expect(keys.contains("fake-session-saved-notes"))
    #expect(keys.contains("fake-session-draft-plan"))
    // Active bots and the subagent never appear in the Sessions list.
    #expect(!keys.contains("fake-session-alpha"))
    #expect(!keys.contains("fake-session-beta"))
    #expect(!keys.contains("fake-session-gamma"))
    #expect(!keys.contains("fake-session-sub-worker"))

    // The unnamed session shows its first message in italics.
    let unnamed = vm.visibleEntries.first { $0.key == "fake-session-unnamed" }
    #expect(unnamed?.isDisplayNameDerived == true)
    #expect(unnamed?.displayName.hasPrefix("Summarize the quarterly fake metrics") == true)
    vm.stop()
}

// MARK: - Sessions projected into Bots

@Test @MainActor func botsBadgeShowsOnlyOnOptedInSessionsTabRows() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let old = isoDate("2026-01-01T00:00:00Z")
    let lister = FakeLister(sessions: [
        listRow("live-notes", durableId: "session-notes", lastActivityAt: old),
        listRow("live-plan", durableId: "session-plan", lastActivityAt: old),
    ])
    let vm = makeViewModel(dir: dir, lister: lister)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    let notes = try #require(vm.recentEntries.first { $0.key == "session-notes" })
    let plan = try #require(vm.recentEntries.first { $0.key == "session-plan" })
    #expect(!vm.showsBotsBadge(notes))
    #expect(!vm.showsBotsBadge(plan))

    vm.setShownInBots(true, for: notes)
    #expect(vm.showsBotsBadge(notes))
    #expect(!vm.showsBotsBadge(plan))

    // The same session's projected row in Bots never carries the badge.
    vm.setVisibleList(.bots)
    let projected = try #require(vm.sessionsInBotsEntries.first { $0.key == "session-notes" })
    #expect(!vm.showsBotsBadge(projected))
    #expect(vm.visibleEntries.allSatisfy { !vm.showsBotsBadge($0) })

    // Opt-out reflects immediately, without a restart.
    vm.setVisibleList(.sessions)
    vm.setShownInBots(false, for: notes)
    #expect(!vm.showsBotsBadge(notes))
}

@Test @MainActor func sessionsInBotsFollowSidebarOrderAndKeepIndependentPinsAndSelections() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let old = isoDate("2026-01-01T00:00:00Z")
    let recent = isoDate("2026-01-02T00:00:00Z")
    let lister = FakeLister(sessions: [
        listRow("live-notes", durableId: "session-notes", lastActivityAt: old),
        listRow("live-plan", durableId: "session-plan", activity: "working", lastActivityAt: recent),
        listRow("live-tie", durableId: "session-tie", lastActivityAt: recent),
        DaemonSessionInfo(activeSessionId: "live-alias", hasLiveWorker: true),
    ])
    let vm = makeViewModel(dir: dir, lister: lister)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.pin("bot-alpha")
    vm.setVisibleList(.sessions)
    vm.pin("session-notes")
    vm.select("session-notes")
    for row in vm.visibleEntries { vm.setShownInBots(true, for: row) }
    #expect(vm.state.botsSessions == ["session-notes", "session-plan", "session-tie"])
    #expect(vm.selectedKey == "session-notes")
    #expect(vm.pinnedEntries.map(\.key) == ["session-notes"])

    vm.setVisibleList(.bots)
    let order = ["bot-alpha", "session-plan", "session-tie", "session-notes", "bot-gamma"]
    #expect(vm.visibleEntries.map(\.key) == order)
    #expect(vm.sessionsInBotsEntries.map(\.kind) == [.sessions, .sessions, .sessions])
    #expect(vm.visibleEntries.map { vm.shortcutNumber(for: $0) } == [1, 2, 3, 4, 5])
    #expect(vm.tabCounts(for: .bots) == SidebarTabCounts(running: 1, total: 5))
    #expect(vm.tabCounts(for: .sessions) == SidebarTabCounts(running: 1, total: 4))
    #expect(vm.activeBots.map(\.key) == ["bot-alpha", "bot-gamma"])
    vm.select(atSidebarIndex: 1)
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.sessions, "session-plan"))
    #expect(!vm.canPinSelectedEntry)
    vm.togglePinSelected()
    vm.pin("session-plan")
    #expect(vm.state.pinned == ["bot-alpha"])
    #expect(vm.state.sessionsList.pinned == ["session-notes"])

    let restarted = makeViewModel(dir: dir, lister: lister)
    defer { restarted.stop() }
    await restarted.refreshNow()
    #expect(restarted.visibleEntries.map(\.key) == order)
    #expect(restarted.selectedEntry?.listID == SidebarEntryID(.sessions, "session-plan"))
    restarted.setVisibleList(.sessions)
    #expect(restarted.selectedKey == "session-notes")
    #expect(restarted.isSelectedEntryPinned)
}

@Test @MainActor func sessionsInBotsShareAttachmentDraftSendAndUnreadWithSessions() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let now = isoDate("2026-01-01T00:00:00Z")
    let later = now.addingTimeInterval(10)
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(
        selected: "bot-alpha",
        sessionsList: SidebarListState(lastSeenAt: ["session-notes": now], selected: "session-notes"),
        botsSessions: ["session-notes"]
    ))
    let lister = FakeLister(sessions: [listRow("live-notes", durableId: "session-notes", lastActivityAt: later)])
    let sender = FakeSender()
    let attacher = FakeAttacher(snapshots: ["live-notes": fakeSnapshot(sessionId: "live-notes")])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, sender: sender, now: { now })
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(vm.isUnread("session-notes"))
    #expect(vm.tabCounts(for: .bots).attention == 1)
    #expect(vm.tabCounts(for: .sessions).attention == 1)

    let row = try #require(vm.allSearchableEntries.first { $0.key == "session-notes" })
    #expect(vm.allSearchableEntries.filter { $0.listID == row.listID }.count == 1)
    #expect(vm.quickSearchTab(for: row) == .bots)
    vm.setVisibleList(.sessions)
    #expect(await waitUntil { vm.connectionState == .attached })
    vm.currentDraft = "Fake prompt across tabs"
    let tab = vm.quickSearchTab(for: row)
    #expect(vm.selectSearchResult(row, in: tab))
    #expect(vm.visibleList == .bots)
    #expect(vm.connectionState == .attached)
    #expect(vm.currentDraft == "Fake prompt across tabs")
    #expect(!vm.isUnread("session-notes"))
    #expect(vm.tabCounts(for: .sessions).attention == 0)
    await vm.sendMessage()
    #expect(sender.recordedSends().map(\.activeSessionId) == ["live-notes"])
    #expect(sender.recordedSends().map(\.message) == ["Fake prompt across tabs"])
    #expect(vm.state.sessionsList.lastSentAt["session-notes"] == now)
    #expect(vm.state.lastSentAt["session-notes"] == nil)
    vm.setVisibleList(.sessions)
    #expect(vm.selectedKey == "session-notes")
    #expect(vm.connectionState == .attached)
    #expect(vm.currentDraft.isEmpty)
    #expect(attacher.recordedAttachedIds().filter { $0 == "live-notes" } == ["live-notes"])
}

@Test @MainActor func sessionsInBotsArchiveUndoRestoreAndOptOutUseVisibleFallback() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let row = listRow("live-notes", durableId: "session-notes", online: false)
    let lister = FakeLister(sessions: [row])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(selected: "session-notes", botsSessions: ["session-notes"]))
    let vm = makeViewModel(dir: dir, lister: lister)
    defer { vm.stop() }
    await vm.refreshNow()
    let session = try #require(vm.selectedEntry)
    #expect(session.kind == .sessions)
    await vm.archiveSession(session.key)
    #expect(vm.undoBanner?.key == session.key)
    #expect(vm.selectedKey == "bot-alpha")
    #expect(vm.sessionsInBotsEntries.isEmpty)
    #expect(!vm.allSearchableEntries.contains { $0.listID == session.listID })
    #expect(store.load().botsSessions == [session.key])
    vm.undoArchiveSession()
    #expect(await waitUntil { vm.sessionsInBotsEntries == [session] })

    await vm.archiveSession(session.key)
    vm.setVisibleList(.sessions)
    #expect(vm.archivedSessions.map(\.key) == [session.key])
    vm.restoreArchivedSession(session.key)
    #expect(await waitUntil { vm.selectedEntry == session })
    vm.setVisibleList(.bots)
    #expect(vm.sessionsInBotsEntries == [session])
    vm.select(session.key)
    #expect(vm.isDwellingWake(session.key))
    vm.setShownInBots(false, for: session)
    #expect(!vm.isDwellingWake(session.key))
    #expect(vm.selectedKey == "bot-alpha")
    #expect(vm.sessionsInBotsEntries.isEmpty)
    #expect(vm.quickSearchTab(for: session) == .sessions)
    #expect(!vm.selectSearchResult(session, in: .bots))
    #expect(store.load().botsSessions.isEmpty)
    vm.setVisibleList(.sessions)
    #expect(vm.selectedEntry == session)
}

@Test @MainActor func sessionsInBotsDwellWakesAndAttachesViaSavedSessionFile() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let path = "/tmp/pf-fake-saved/session-notes.jsonl"
    let lister = FakeLister(sessions: [listRow("saved-notes", durableId: "session-notes", online: false, sessionFile: path)])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(botsSessions: ["session-notes"]))
    let sender = FakeSender()
    let attacher = FakeAttacher(snapshots: ["woken-fake": fakeSnapshot(sessionId: "woken-fake")])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, sender: sender)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    vm.select("session-notes")
    #expect(vm.isDwellingWake("session-notes"))
    #expect(await waitUntil { vm.connectionState == .attached })
    #expect(vm.visibleList == .bots)
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.sessions, "session-notes"))
    #expect(sender.recordedOpenedPaths() == [path])
    #expect(sender.recordedSends().isEmpty)
    #expect(attacher.recordedAttachedIds().last == "woken-fake")
}

@Test @MainActor func sessionsInBotsKeepMembershipAcrossAbsenceAndBotConversion() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let id = "session-notes"
    let session = listRow("saved-notes", durableId: id, online: false)
    let lister = FakeLister(sessions: [session])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(botsSessions: [id]))
    let vm = makeViewModel(dir: dir, lister: lister, botsJSON: "")
    defer { vm.stop() }
    await vm.refreshNow()
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.sessions, id))
    lister.setSessions([])
    await vm.refreshNow()
    #expect(vm.visibleEntries.isEmpty)
    #expect(vm.selectedEntry == nil)
    #expect(store.load().botsSessions == [id])
    lister.setSessions([session])
    _ = writeFleetJSON(dir, botsJSON: #"{"name":"bot-notes","sessionId":"session-notes","status":"active"}"#)
    await vm.refreshNow()
    #expect(vm.visibleEntries.map(\.key) == ["bot-notes"])
    #expect(vm.sessionsInBotsEntries.isEmpty)
    #expect(store.load().botsSessions == [id])
    _ = writeFleetJSON(dir, botsJSON: "")
    await vm.refreshNow()
    #expect(vm.visibleEntries.map(\.listID) == [SidebarEntryID(.sessions, id)])
}


// MARK: - Long Running bots in Bots: shared runtime state

@Test @MainActor func longRunningInBotsSharesUnreadSeenSendAndDraftWithLongRunningTab() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let t0 = isoDate("2026-01-01T00:00:00Z")
    let t1 = t0.addingTimeInterval(10)
    let lister = FakeLister(sessions: [
        listRow("live-alpha", durableId: "fake-session-alpha", name: "bot-alpha", online: true, lastActivityAt: t1),
        listRow("live-long", durableId: "s-long", name: "bot-long", online: true, lastActivityAt: t1),
    ])
    let botsJSON = #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-long", "sessionId": "s-long", "status": "active", "labels": ["long-running"]}
        """#
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    var seeded = AppState(lastSeenAt: ["bot-alpha": t0], selected: "bot-alpha", botsLongRunning: ["bot-long": "s-long"])
    seeded.longRunningList = SidebarListState(lastSeenAt: ["bot-long": t0])
    try store.save(seeded)
    let sender = FakeSender()
    let attacher = FakeAttacher(snapshots: [
        "live-alpha": fakeSnapshot(sessionId: "live-alpha"),
        "live-long": fakeSnapshot(sessionId: "live-long"),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, botsJSON: botsJSON, attacher: attacher, sender: sender, now: { t1 })
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.bots)

    // The projected row is selectable in Bots Recent and keeps its canonical identity.
    let projected = try #require(vm.recentEntries.first { $0.key == "bot-long" })
    #expect(projected.listID == SidebarEntryID(.longRunning, "bot-long"))

    // The unread dot is canonical: it shows on the projected row in Bots and counts
    // in the Long Running tab's attention tally; selecting it from Bots marks it
    // seen under the Long Running key.
    #expect(vm.isUnread("bot-long"))
    #expect(vm.tabCounts(for: .longRunning).attention == 1)
    #expect(vm.tabCounts(for: .bots).attention == 1)
    vm.select("bot-long")
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.longRunning, "bot-long"))
    #expect(!vm.isUnread("bot-long"))
    vm.setVisibleList(.longRunning)
    #expect(!vm.isUnread("bot-long"))
    #expect(vm.state.longRunningList.lastSeenAt["bot-long"] == t1)
    #expect(vm.state.lastSeenAt["bot-long"] == nil)

    // A send from Bots lands in the Long Running list's records, not the Bots list's.
    #expect(await waitUntil { vm.connectionState == .attached })
    vm.setVisibleList(.bots)
    vm.select("bot-long")
    vm.currentDraft = "Fake projected send"
    await vm.sendMessage()
    #expect(sender.recordedSends().map(\.activeSessionId) == ["live-long"])
    #expect(vm.state.longRunningList.lastSentAt["bot-long"] == t1)
    #expect(vm.state.lastSentAt["bot-long"] == nil)

    // Switching B -> L -> B on the same canonical row does not reattach.
    let attachedBefore = attacher.recordedAttachedIds().filter { $0 == "live-long" }.count
    vm.setVisibleList(.longRunning)
    vm.setVisibleList(.bots)
    vm.select("bot-long")
    #expect(attacher.recordedAttachedIds().filter { $0 == "live-long" }.count == attachedBefore)
}

@Test @MainActor func longRunningInBotsDwellWakesViaBotSessionPathAndAttaches() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let lister = FakeLister(sessions: [
        listRow("live-alpha", durableId: "fake-session-alpha", name: "bot-alpha", online: true),
        listRow("saved-long", durableId: "s-long", name: "bot-long", online: false),
    ])
    let botsJSON = #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-long", "sessionId": "s-long", "status": "active", "labels": ["long-running"]}
        """#
    let sender = FakeSender()
    sender.setWokenId("woken-fake")
    let attacher = FakeAttacher(snapshots: ["woken-fake": fakeSnapshot(sessionId: "woken-fake")])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(botsLongRunning: ["bot-long": "s-long"]))
    let vm = makeViewModel(dir: dir, lister: lister, botsJSON: botsJSON, attacher: attacher, sender: sender)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.select("bot-long")
    #expect(vm.isDwellingWake("bot-long"))

    // The wake opens the bot's saved transcript path, not a session file.
    #expect(await waitUntil { vm.connectionState == .attached })
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.longRunning, "bot-long"))
    let expectedPath = "/tmp/pf-fake-agent/sessions/s-long.jsonl"
    #expect(sender.recordedOpenedPaths().last == expectedPath)
    #expect(sender.recordedSends().isEmpty)
    #expect(attacher.recordedAttachedIds().last == "woken-fake")
}

@Test @MainActor func longRunningInBotsReclassifyKeepsSelectedNameAndReattachesOnce() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let lister = FakeLister(sessions: [
        listRow("live-alpha", durableId: "fake-session-alpha", name: "bot-alpha", online: true),
        listRow("live-mover", durableId: "s-mover", name: "bot-mover", online: true),
    ])
    var botsJSON = #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-mover", "sessionId": "s-mover", "status": "active", "labels": ["long-running"]}
        """#
    let sender = FakeSender()
    let attacher = FakeAttacher(snapshots: [
        "live-alpha": fakeSnapshot(sessionId: "live-alpha"),
        "live-mover": fakeSnapshot(sessionId: "live-mover"),
    ])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(botsLongRunning: ["bot-mover": "s-mover"]))
    let vm = makeViewModel(dir: dir, lister: lister, botsJSON: botsJSON, attacher: attacher, sender: sender)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.select("bot-mover")
    #expect(await waitUntil { vm.connectionState == .attached })
    vm.currentDraft = "Draft across the move"

    // L -> B reclassification: Bots keeps the selected name, the canonical listID changes,
    // and the conversation reattaches exactly once to the same live session.
    let attachesBefore = attacher.recordedAttachedIds().filter { $0 == "live-mover" }.count
    botsJSON = #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-mover", "sessionId": "s-mover", "status": "active"}
        """#
    _ = writeFleetJSON(dir, botsJSON: botsJSON)
    await vm.refreshNow()
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.bots, "bot-mover"))
    // The attach task is asynchronous; the reattach to the same live session lands within
    // the roster turn.
    #expect(await waitUntil {
        attacher.recordedAttachedIds().filter { $0 == "live-mover" }.count == attachesBefore + 1
    })
    #expect(vm.connectionState == .attached)
    #expect(vm.currentDraft == "Draft across the move")

    // B -> L: the row returns to the projection; the conversation reattaches once again.
    let attachesAfterFirst = attacher.recordedAttachedIds().filter { $0 == "live-mover" }.count
    botsJSON = #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-mover", "sessionId": "s-mover", "status": "active", "labels": ["long-running"]}
        """#
    _ = writeFleetJSON(dir, botsJSON: botsJSON)
    await vm.refreshNow()
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.longRunning, "bot-mover"))
    #expect(await waitUntil {
        attacher.recordedAttachedIds().filter { $0 == "live-mover" }.count == attachesAfterFirst + 1
    })
    #expect(vm.connectionState == .attached)
}

@Test @MainActor func longRunningInBotsRebirthWhileSelectedAttachesOnlyTheNewWorker() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    var botsJSON = #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-long", "sessionId": "s-long", "status": "active", "labels": ["long-running"]}
        """#
    let lister = FakeLister(sessions: [
        listRow("live-alpha", durableId: "fake-session-alpha", name: "bot-alpha", online: true),
        listRow("live-long", durableId: "s-long", name: "bot-long", online: true),
    ])
    let sender = FakeSender()
    let attacher = FakeAttacher(snapshots: [
        "live-alpha": fakeSnapshot(sessionId: "live-alpha"),
        "live-long": fakeSnapshot(sessionId: "live-long"),
        "live-long-2": fakeSnapshot(sessionId: "live-long-2"),
    ])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(botsLongRunning: ["bot-long": "s-long"]))
    let vm = makeViewModel(dir: dir, lister: lister, botsJSON: botsJSON, attacher: attacher, sender: sender)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.select("bot-long")
    #expect(await waitUntil { vm.connectionState == .attached })
    #expect(vm.conversation.activeSessionId == "live-long")

    // Rebirth: same name, new session. The projected row stays selected in Bots,
    // and only the new worker's live id attaches.
    botsJSON = #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-long", "sessionId": "s-long-2", "status": "active", "labels": ["long-running"], "previousSessionIds": ["s-long"]}
        """#
    lister.setSessions([
        listRow("live-alpha", durableId: "fake-session-alpha", name: "bot-alpha", online: true),
        listRow("live-long-2", durableId: "s-long-2", name: "bot-long", online: true),
        listRow("live-long", durableId: "s-long", name: "bot-long", online: false),
    ])
    _ = writeFleetJSON(dir, botsJSON: botsJSON)
    await vm.refreshNow()
    #expect(vm.selectedEntry?.listID == SidebarEntryID(.longRunning, "bot-long"))
    #expect(vm.selectedEntry?.sessionId == "s-long-2")
    #expect(store.load().botsLongRunning == ["bot-long": "s-long-2"])
    #expect(await waitUntil { vm.conversation.activeSessionId == "live-long-2" })
    let longAttaches = attacher.recordedAttachedIds().filter { $0 == "live-long" }.count
    let newAttaches = attacher.recordedAttachedIds().filter { $0 == "live-long-2" }.count
    #expect(longAttaches == 1)
    #expect(newAttaches == 1)
}
