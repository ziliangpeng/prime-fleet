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
    timeout: TimeInterval = 5,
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
    #expect(sent[0].message == "[agent-effort: interactive]\nHello session")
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
    #expect(sent[0].message == "[agent-effort: interactive]\nWake the draft")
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
