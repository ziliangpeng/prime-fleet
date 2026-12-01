import Foundation
import Testing
@testable import FleetCore

// Unit tests and fake-Unix-socket integration tests for issues #7 and #43:
// input IME/Return/Option-Return key logic (Enter = steer, Option+Enter =
// follow-up), composer key cues, pending message mode tags, send (idle /
// busy follow-up / busy steer), pending bubble reconciliation, failure
// handling, offline wake, and per-bot drafts.
// All daemon interactions go through fakes; no real daemon is ever contacted.

private func makeTempDir(_ prefix: String = "pf-send") -> URL {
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
    timeout: TimeInterval = 5,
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
    struct SendCall: Equatable, Sendable {
        let activeSessionId: String
        let message: String
        let mode: SendMode
    }

    private let lock = NSLock()
    private var sendCalls: [SendCall] = []
    private var openCalls: [String] = []
    private var sendError: Error?
    private var openError: Error?
    private var wokenIdToReturn: String = "woken-session-1"
    private var openDelayNanos: UInt64 = 0
    private var onOpen: (@Sendable () -> Void)?

    func setSendError(_ error: Error?) {
        lock.withLock { sendError = error }
    }

    func setOpenError(_ error: Error?) {
        lock.withLock { openError = error }
    }

    func setWokenId(_ id: String) {
        lock.withLock { wokenIdToReturn = id }
    }

    func setOpenDelay(nanoseconds: UInt64, onOpen: (@Sendable () -> Void)? = nil) {
        lock.withLock {
            openDelayNanos = nanoseconds
            self.onOpen = onOpen
        }
    }

    func recordedSends() -> [SendCall] {
        lock.withLock { sendCalls }
    }

    func recordedOpens() -> [String] {
        lock.withLock { openCalls }
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        let error: Error? = lock.withLock {
            sendCalls.append(SendCall(activeSessionId: activeSessionId, message: message, mode: mode))
            return sendError
        }
        if let error { throw error }
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        let (delay, callback, error, wokenId): (UInt64, (@Sendable () -> Void)?, Error?, String) = lock.withLock {
            openCalls.append(sessionPath)
            return (openDelayNanos, onOpen, openError, wokenIdToReturn)
        }
        callback?()
        if delay > 0 {
            try? await Task.sleep(nanoseconds: delay)
        }
        if let error { throw error }
        return wokenId
    }
}

private func fakeSnapshot(
    sessionId: String,
    messages: [JSONValue] = [],
    working: Bool = false,
    sequence: UInt64 = 1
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
        lastEventGeneration: "g1",
        chunkCount: 1
    )
}

private func userMessageEventFrame(
    activeSessionId: String,
    text: String,
    sequence: UInt64
) -> DaemonEventFrame {
    DaemonEventFrame(
        type: "session_event",
        value: .object([
            "type": .string("session_event"),
            "activeSessionId": .string(activeSessionId),
            "event": .object([
                "type": .string("message_start"),
                "message": .object([
                    "role": .string("user"),
                    "content": .string(text),
                ]),
            ]),
            "meta": .object([
                "sequence": .int(Int64(sequence)),
                "cursor": .object([
                    "generation": .string("g1"),
                    "sequence": .int(Int64(sequence)),
                ]),
            ]),
        ])
    )
}

// MARK: - Composer IME / Return key logic

/// `ComposerKeyLogic.actionForReturnSelector` maps the real `doCommandBy:`
/// selector names (macOS StandardKeyBinding.dict) plus the modifier state
/// captured at `keyDown` to the composer action (#43).
@Test func composerReturnSelectorsMapKeysToModesNewlinesAndIMESafety() {
    // Return ("\r" → insertNewline:) sends as steer (#43).
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewline:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: false,
            shiftPressed: false,
            optionPressed: false
        ) == .send(.steer)
    )

    // Shift+Return still resolves to insertNewline: and inserts a newline.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewline:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: false,
            shiftPressed: true,
            optionPressed: false
        ) == .insertNewline
    )

    // Option+Return ("~\r") resolves to insertNewlineIgnoringFieldEditor:
    // and sends as follow-up (#43) — the bug fixed after review: the old
    // coordinator only handled insertNewline:, so Option+Return let AppKit
    // insert a newline instead of sending.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewlineIgnoringFieldEditor:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: false,
            shiftPressed: false,
            optionPressed: true
        ) == .send(.followUp)
    )

    // Shift+Option+Return also resolves to insertNewlineIgnoringFieldEditor:
    // and inserts a newline.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewlineIgnoringFieldEditor:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: false,
            shiftPressed: true,
            optionPressed: true
        ) == .insertNewline
    )

    // insertNewlineIgnoringFieldEditor: without Option is not a Return key
    // (Control+O, "^o"): AppKit's own open-line meaning is kept, no send.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewlineIgnoringFieldEditor:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: false,
            shiftPressed: false,
            optionPressed: false,
            controlOrCommandPressed: true
        ) == .insertNewline
    )

    // A custom binding that maps Option+Return to insertNewline: still sends
    // as follow-up.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewline:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: false,
            shiftPressed: false,
            optionPressed: true
        ) == .send(.followUp)
    )

    // Control+Return ("^\r") resolves to insertLineBreak:: AppKit inserts a
    // line break itself; no send.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertLineBreak:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: false,
            shiftPressed: false,
            optionPressed: false
        ) == .insertNewline
    )

    // Command+Return is unbound and arrives as noop:: it does nothing.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "noop:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: false,
            shiftPressed: false,
            optionPressed: false
        ) == .appkitDefault
    )

    // Selectors that are not Return commands are not our business.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "moveDown:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: false,
            shiftPressed: false,
            optionPressed: false
        ) == nil
    )

    // Live marked text: every Return command is swallowed — no send, and no
    // newline landing in (or discarding) the composition.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewline:",
            hasMarkedText: true,
            hadMarkedTextOnKeyDown: true,
            shiftPressed: false,
            optionPressed: false
        ) == .ignoreForIME
    )
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewlineIgnoringFieldEditor:",
            hasMarkedText: true,
            hadMarkedTextOnKeyDown: true,
            shiftPressed: false,
            optionPressed: true
        ) == .ignoreForIME
    )
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertLineBreak:",
            hasMarkedText: true,
            hadMarkedTextOnKeyDown: true,
            shiftPressed: false,
            optionPressed: false
        ) == .ignoreForIME
    )

    // Marked text at keyDown that the IME committed before doCommandBy: the
    // leftover Return sends nothing and inserts no newline.
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewline:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: true,
            shiftPressed: false,
            optionPressed: false
        ) == .ignoreForIME
    )
    #expect(
        ComposerKeyLogic.actionForReturnSelector(
            selectorName: "insertNewlineIgnoringFieldEditor:",
            hasMarkedText: false,
            hadMarkedTextOnKeyDown: true,
            shiftPressed: false,
            optionPressed: true
        ) == .ignoreForIME
    )
}

@Test func composerHintNamesBothModesAndExplainsThemWhileBusy() {
    #expect(ComposerHint.hint(isBusy: false) == "↩ steer · ⌥↩ follow-up")
    #expect(
        ComposerHint.hint(isBusy: true)
            == "Busy — ↩ steer (next step) · ⌥↩ follow-up (after it finishes)"
    )
}

@Test func sendModeLabelsAreTheShortTagWords() {
    #expect(SendMode.steer.label == "steer")
    #expect(SendMode.followUp.label == "follow-up")
}

// MARK: - Per-bot drafts

@Test @MainActor func draftsStayPerBotAcrossSelections() async throws {
    let dir = makeTempDir("pf-mode-drafts")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"}
    """#)
    let storeURL = dir.appendingPathComponent("state.json")
    let lister = FakeLister(sessions: [
        DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: "fake-session-alpha", activity: "idle", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "live-beta", sessionId: "fake-session-beta", activity: "idle", hasLiveWorker: true),
    ])
    let attacher = FakeAttacher(snapshots: [
        "live-alpha": fakeSnapshot(sessionId: "live-alpha"),
        "live-beta": fakeSnapshot(sessionId: "live-beta"),
    ])

    let vm1 = FleetViewModel(
        store: StateStore(url: storeURL),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        sender: FakeSender()
    )
    await vm1.refreshNow()

    // Per-bot drafts are kept when switching bots.
    vm1.select("bot-alpha")
    vm1.currentDraft = "Draft for alpha"
    vm1.select("bot-beta")
    #expect(vm1.currentDraft == "")
    vm1.currentDraft = "Draft for beta"
    vm1.select("bot-alpha")
    #expect(vm1.currentDraft == "Draft for alpha")
    vm1.select("bot-beta")
    #expect(vm1.currentDraft == "Draft for beta")

    // Sending the same draft under each mode sends exactly what was asked
    // (#43); there is no persisted mode left to leak from one send to the next.
    let sender = FakeSender()
    let vm2 = FleetViewModel(
        store: StateStore(url: storeURL),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        sender: sender
    )
    await vm2.refreshNow()
    vm2.select("bot-alpha")
    vm2.currentDraft = "Steady as she goes"
    await vm2.sendMessage(mode: .steer)
    vm2.currentDraft = "Whenever you are done"
    await vm2.sendMessage(mode: .followUp)
    #expect(sender.recordedSends() == [
        FakeSender.SendCall(activeSessionId: "live-alpha", message: "Steady as she goes", mode: .steer),
        FakeSender.SendCall(activeSessionId: "live-alpha", message: "Whenever you are done", mode: .followUp),
    ])
}

// MARK: - Online send, pending bubble reconciliation, Recent reorder, failure rollback

@Test @MainActor func onlineSendReconcilesPendingBubbleUpdatesRecentOrderAndHandlesFailure() async throws {
    let dir = makeTempDir("pf-online-send")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"}
    """#)
    let storeURL = dir.appendingPathComponent("state.json")
    let lister = FakeLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
                hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-02T00:00:00Z")
        ),
        DaemonSessionInfo(
            activeSessionId: "live-beta",
            sessionId: "fake-session-beta",
            activity: "working",
                hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-01T00:00:00Z")
        ),
    ])
    let attacher = FakeAttacher(snapshots: [
        "live-alpha": fakeSnapshot(sessionId: "live-alpha"),
        "live-beta": fakeSnapshot(
            sessionId: "live-beta",
            messages: [
                .object(["role": .string("user"), "content": .string("Initial prompt")]),
                .object(["role": .string("user"), "content": .string("Ping")]),
            ],
            working: true,
            sequence: 2
        ),
    ])
    let sender = FakeSender()
    let sendTime = isoDate("2026-01-05T12:00:00Z")

    let vm = FleetViewModel(
        store: StateStore(url: storeURL),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        sender: sender,
        now: { sendTime }
    )
    await vm.refreshNow()

    // Initially bot-alpha is above bot-beta by lastActivityAt.
    #expect(vm.recentEntries.map(\.key) == ["bot-alpha", "bot-beta"])

    // Select busy bot-beta, wait for attach.
    vm.select("bot-beta")
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)

    // Whitespace-only draft is ignored.
    vm.currentDraft = "   \n  "
    await vm.sendMessage()
    #expect(sender.recordedSends().isEmpty)

    // Send "Ping" (same text as an older message!) as a follow-up.
    vm.currentDraft = "Ping"
    await vm.sendMessage(mode: .followUp)

    #expect(sender.recordedSends() == [
        FakeSender.SendCall(activeSessionId: "live-beta", message: "Ping", mode: .followUp),
    ])
    #expect(vm.currentDraft == "")
    #expect(vm.currentSendError == nil)
    // bot-beta jumped to top of Recent and persisted lastSentAt.
    #expect(vm.recentEntries.map(\.key) == ["bot-beta", "bot-alpha"])
    #expect(vm.state.lastSentAt["bot-beta"] == sendTime)
    #expect(StateStore(url: storeURL).load().lastSentAt["bot-beta"] == sendTime)

    // Pending bubble MUST still be present because the existing "Ping" was counted in baseline!
    // Its mode tag names the mode this message was sent with (#43).
    #expect(vm.currentPendingMessages.count == 1)
    #expect(vm.currentPendingMessages.first?.text == "Ping")
    #expect(vm.currentPendingMessages.first?.mode == .followUp)
    #expect(vm.currentPendingMessages.first?.mode.label == "follow-up")

    // Send a steer while still busy.
    vm.currentDraft = "Stop and answer"
    await vm.sendMessage(mode: .steer)
    #expect(sender.recordedSends().last == FakeSender.SendCall(
        activeSessionId: "live-beta",
        message: "Stop and answer",
        mode: .steer
    ))
    #expect(vm.currentPendingMessages.count == 2)
    #expect(vm.currentPendingMessages.last?.mode == .steer)
    #expect(vm.currentPendingMessages.last?.mode.label == "steer")

    // Once the daemon emits the live user message events, each pending bubble clears cleanly.
    let handle = try #require(attacher.latestHandle(for: "live-beta"))
    handle.push(userMessageEventFrame(activeSessionId: "live-beta", text: "Stop and answer", sequence: 3))
    let steerCleared = await waitUntil { vm.currentPendingMessages.count == 1 }
    #expect(steerCleared)
    #expect(vm.currentPendingMessages.first?.text == "Ping")

    handle.push(userMessageEventFrame(activeSessionId: "live-beta", text: "Ping", sequence: 4))
    let allCleared = await waitUntil { vm.currentPendingMessages.isEmpty }
    #expect(allCleared)

    // On failure: draft stays in input, error line is shown, pending bubble removed, lastSentAt unchanged.
    sender.setSendError(DaemonClient.ClientError.daemonRefusal("prompt", "quota exceeded"))
    vm.select("bot-alpha")
    let alphaAttached = await waitUntil { vm.connectionState == .attached }
    #expect(alphaAttached)
    vm.currentDraft = "Will fail"
    await vm.sendMessage()

    #expect(vm.currentDraft == "Will fail")
    #expect(vm.currentSendError?.contains("quota exceeded") == true)
    #expect(vm.currentPendingMessages.isEmpty)
    #expect(vm.state.lastSentAt["bot-alpha"] == nil)
    #expect(vm.recentEntries.map(\.key) == ["bot-beta", "bot-alpha"])
}

@Test @MainActor func pendingBubbleOfARowYouSwitchedAwayFromClearsOnRosterFinish() async throws {
    // #62: without a live attachment there are no transcript events to
    // reconcile against, so the roster's row state stands in: once the row
    // finished its turn (no longer working, activity past the send), the
    // pending bubble clears without reselecting the row.
    let dir = makeTempDir("pf-detached-pending")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"}
        """#)
    let sendTime = isoDate("2026-01-05T12:00:00Z")
    let lister = FakeLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-02T00:00:00Z")
        ),
        DaemonSessionInfo(
            activeSessionId: "live-beta",
            sessionId: "fake-session-beta",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-01T00:00:00Z")
        ),
    ])
    let attacher = FakeAttacher(snapshots: [
        "live-alpha": fakeSnapshot(sessionId: "live-alpha"),
        "live-beta": fakeSnapshot(sessionId: "live-beta"),
    ])
    let sender = FakeSender()

    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        sender: sender,
        now: { sendTime }
    )
    await vm.refreshNow()

    vm.select("bot-beta")
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)

    vm.currentDraft = "Work on this"
    await vm.sendMessage()
    #expect(vm.pendingMessages(for: "bot-beta").count == 1)

    // Switch away: no transcript events for bot-beta arrive anymore.
    vm.select("bot-alpha")
    #expect(vm.pendingMessages(for: "bot-beta").count == 1)

    // The row is working: the turn is not finished, the bubble stays.
    lister.setSessions([
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-02T00:00:00Z")
        ),
        DaemonSessionInfo(
            activeSessionId: "live-beta",
            sessionId: "fake-session-beta",
            activity: "working",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-05T12:00:05Z")
        ),
    ])
    await vm.refreshNow()
    #expect(vm.pendingMessages(for: "bot-beta").count == 1)

    // The turn finished (idle, activity past the send): the bubble clears
    // without reselecting bot-beta.
    lister.setSessions([
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-02T00:00:00Z")
        ),
        DaemonSessionInfo(
            activeSessionId: "live-beta",
            sessionId: "fake-session-beta",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-05T12:01:00Z")
        ),
    ])
    await vm.refreshNow()
    #expect(vm.pendingMessages(for: "bot-beta").isEmpty)
    #expect(vm.selectedKey == "bot-alpha")
}

// MARK: - Offline wake flow and failure

@Test @MainActor func offlineWakeOpensSavedSessionAttachesSendsAndMovesToTopOfRecent() async throws {
    let dir = makeTempDir("pf-wake")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
    """#)
    let lister = FakeLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
                hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-02T00:00:00Z")
        ),
    ])
    let attacher = FakeAttacher(snapshots: [
        "live-alpha": fakeSnapshot(sessionId: "live-alpha"),
        "woken-gamma-9": fakeSnapshot(
            sessionId: "woken-gamma-9",
            messages: [
                .object(["role": .string("user"), "content": .string("Old prompt")]),
                .object([
                    "role": .string("assistant"),
                    "content": .array([.object(["type": .string("text"), "text": .string("Old reply")])]),
                ]),
            ],
            sequence: 2
        ),
    ])
    let sender = FakeSender()
    sender.setWokenId("woken-gamma-9")
    let wakeTime = isoDate("2026-01-05T15:00:00Z")

    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        sender: sender,
        sessionPath: { AgentPaths.transcriptURL(sessionId: $0, agentDirectory: dir).path },
        now: { wakeTime }
    )
    await vm.refreshNow()

    #expect(vm.recentEntries.map(\.key) == ["bot-alpha", "bot-gamma"])
    vm.select("bot-gamma")
    #expect(vm.connectionState == .offline)

    // Simulate a brief wake delay so we can observe isWaking == true.
    sender.setOpenDelay(nanoseconds: 120_000_000)
    vm.currentDraft = "Wake up!"
    let sendTask = Task { await vm.sendMessage(mode: .followUp) }

    let sawWaking = await waitUntil(timeout: 2) { vm.isWaking("bot-gamma") }
    #expect(sawWaking)

    // Update fake lister so the post-wake refresh sees bot-gamma online.
    lister.setSessions([
        DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: "fake-session-alpha", activity: "idle", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "woken-gamma-9", sessionId: "fake-session-gamma", activity: "working", hasLiveWorker: true),
    ])

    await sendTask.value

    let expectedPath = AgentPaths.transcriptURL(sessionId: "fake-session-gamma", agentDirectory: dir).path
    #expect(sender.recordedOpens() == [expectedPath])
    #expect(sender.recordedSends() == [
        FakeSender.SendCall(activeSessionId: "woken-gamma-9", message: "Wake up!", mode: .followUp),
    ])
    #expect(!vm.isWaking("bot-gamma"))
    #expect(vm.connectionState == .attached)
    // Saved history loaded on wake.
    #expect(vm.conversation.items.count == 2)
    // Moved to top of Recent.
    #expect(vm.recentEntries.map(\.key) == ["bot-gamma", "bot-alpha"])
    #expect(vm.state.lastSentAt["bot-gamma"] == wakeTime)
    #expect(vm.currentDraft == "")
}

@Test @MainActor func offlineWakeFailureRestoresDraftAndShowsError() async throws {
    let dir = makeTempDir("pf-wake-fail")
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
    """#)
    let sender = FakeSender()
    sender.setOpenError(DaemonClient.ClientError.daemonRefusal("create", "session file missing"))

    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: FakeLister()),
        attacher: FakeAttacher(),
        sender: sender
    )
    await vm.refreshNow()

    vm.currentDraft = "Try waking"
    await vm.sendMessage()

    #expect(!vm.isWaking("bot-gamma"))
    #expect(vm.currentDraft == "Try waking")
    #expect(vm.currentSendError?.contains("session file missing") == true)
    #expect(vm.currentPendingMessages.isEmpty)
    #expect(vm.state.lastSentAt["bot-gamma"] == nil)
    #expect(vm.connectionState == .offline)
}

// MARK: - End-to-end integration over fake Unix socket (DemoDaemonServer)

@Test @MainActor func endToEndSendFollowUpSteerAndOfflineWakeOverFakeSocket() async throws {
    let dir = makeTempDir("pf-e2e-send")
    let env = try DemoEnvironment(
        agentDirectory: dir,
        resetFleetFile: true,
        enablePeriodicDemoEvents: false
    )
    defer { env.stop() }

    let vm = env.makeViewModel(foregroundInterval: 60, backgroundInterval: 60)
    await vm.refreshNow()

    // 1. Online idle send to bot-alpha (follow-up).
    vm.select("bot-alpha")
    let alphaAttached = await waitUntil { vm.connectionState == .attached }
    #expect(alphaAttached)

    vm.currentDraft = "Hello idle alpha"
    await vm.sendMessage(mode: .followUp)

    let alphaArrived = await waitUntil {
        vm.conversation.items.contains { item in
            if case let .user(u) = item { return u.text == "Hello idle alpha" }
            return false
        } && vm.pendingMessages(for: "bot-alpha").isEmpty
    }
    #expect(alphaArrived)
    #expect(env.server.recordedSends().last == DemoDaemonServer.RecordedSend(
        command: "prompt",
        activeSessionId: "fake-session-alpha",
        message: "Hello idle alpha",
        streamingBehavior: "followUp",
        queueIfBusy: true
    ))

    // 2. Online busy bot-beta: follow-up and steer.
    vm.select("bot-beta")
    let betaAttached = await waitUntil { vm.connectionState == .attached }
    #expect(betaAttached)

    vm.currentDraft = "Queue after turn"
    await vm.sendMessage(mode: .followUp)

    vm.currentDraft = "Steer now"
    await vm.sendMessage(mode: .steer)

    let betaArrived = await waitUntil {
        let userTexts = vm.conversation.items.compactMap { item -> String? in
            if case let .user(u) = item { return u.text }
            return nil
        }
        return userTexts.contains("Queue after turn")
            && userTexts.contains("Steer now")
            && vm.pendingMessages(for: "bot-beta").isEmpty
    }
    #expect(betaArrived)
    let sends = env.server.recordedSends()
    #expect(sends.contains(DemoDaemonServer.RecordedSend(
        command: "prompt",
        activeSessionId: "fake-session-beta",
        message: "Queue after turn",
        streamingBehavior: "followUp",
        queueIfBusy: true
    )))
    #expect(sends.contains(DemoDaemonServer.RecordedSend(
        command: "prompt",
        activeSessionId: "fake-session-beta",
        message: "Steer now",
        streamingBehavior: "steer",
        queueIfBusy: true
    )))

    // 3. Offline bot-gamma wakes via create(sessionPath:), attaches, receives message, moves to top of Recent.
    vm.select("bot-gamma")
    #expect(vm.connectionState == .offline)

    vm.currentDraft = "Wake gamma over socket"
    await vm.sendMessage(mode: .followUp)

    let gammaArrived = await waitUntil {
        vm.connectionState == .attached
            && vm.conversation.items.contains { item in
                if case let .user(u) = item { return u.text == "Wake gamma over socket" }
                return false
            }
            && vm.pendingMessages(for: "bot-gamma").isEmpty
    }
    #expect(gammaArrived)
    #expect(env.server.recordedCreates().count == 1)
    #expect(env.server.recordedCreates().first?.hasSuffix("fake-session-gamma.jsonl") == true)
    #expect(vm.recentEntries.first?.key == "bot-gamma")

    // 4. Daemon refusal keeps draft in input and surfaces error line.
    env.server.setSendFailure("simulated refusal")
    vm.currentDraft = "Should stay in input"
    await vm.sendMessage()
    #expect(vm.currentDraft == "Should stay in input")
    #expect(vm.currentSendError?.contains("simulated refusal") == true)
    #expect(vm.pendingMessages(for: "bot-gamma").isEmpty)

    vm.stop()
}

@Test func demoEnvironmentThrowsWhenRootCannotBeCreated() {
    let impossibleRoot = URL(fileURLWithPath: "/dev/null/prime-fleet-demo-impossible", isDirectory: true)
    #expect(throws: (any Error).self) {
        _ = try DemoEnvironment(agentDirectory: impossibleRoot, enablePeriodicDemoEvents: false)
    }
}
