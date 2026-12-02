import Foundation
import Testing
@testable import FleetCore

// Unit tests for the wake-at-once path (issues #48, #83): the dwell's fire
// path and the conversation area's Retry button wake an offline row without
// sending anything. One wake implementation serves it and send-on-offline
// (P6): bots wake via their transcript path, sessions via the daemon list
// row's `sessionFile` (a daemon `create` with that path); waking does not
// change the selection, a second wake while one is in flight is ignored,
// failures show their error in the conversation area, and waking the
// selected row attaches to it as after a send-wake. The selection dwell
// itself has its own tests (DwellWakeTests). All daemon interactions go
// through fakes (in-memory or the fake Unix-socket DemoDaemonServer); no
// real daemon is ever contacted.

private func makeTempDir(_ prefix: String = "pf-wake-at-once") -> URL {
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

private final class CountingLister: SessionLister, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [DaemonSessionInfo]
    private var calls = 0

    init(sessions: [DaemonSessionInfo] = []) {
        self.sessions = sessions
    }

    func setSessions(_ sessions: [DaemonSessionInfo]) {
        lock.withLock { self.sessions = sessions }
    }

    func listCalls() -> Int {
        lock.withLock { calls }
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        lock.withLock {
            calls += 1
            return sessions
        }
    }
}

private final class FakeHandle: AttachedSessionHandle, @unchecked Sendable {
    func startDeliveringEvents() {}
    func detach() async {}
}

private final class FakeAttacher: SessionAttacher, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [String: DaemonSnapshot]

    init(snapshots: [String: DaemonSnapshot] = [:]) {
        self.snapshots = snapshots
    }

    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        let snapshot: DaemonSnapshot? = lock.withLock { snapshots[activeSessionId] }
        guard let snapshot else {
            throw DaemonClient.ClientError.daemonRefusal("attach", "no such session")
        }
        return AttachResult(snapshot: snapshot, handle: FakeHandle())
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

    func setSendError(_ error: Error?) {
        lock.withLock { sendError = error }
    }

    func setOpenError(_ error: Error?) {
        lock.withLock { openError = error }
    }

    func setWokenId(_ id: String) {
        lock.withLock { wokenIdToReturn = id }
    }

    func setOpenDelay(nanoseconds: UInt64) {
        lock.withLock { openDelayNanos = nanoseconds }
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
        let (delay, error, wokenId): (UInt64, Error?, String) = lock.withLock {
            openCalls.append(sessionPath)
            return (openDelayNanos, openError, wokenIdToReturn)
        }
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
    sequence: UInt64 = 1
) -> DaemonSnapshot {
    DaemonSnapshot(
        activeSessionId: sessionId,
        sessionFile: "/tmp/\(sessionId).jsonl",
        snapshot: .object([
            "state": .object([
                "status": .string("idle"),
            ]),
        ]),
        messages: messages,
        lastEventSequence: sequence,
        lastEventGeneration: "g1",
        chunkCount: 1
    )
}

// MARK: - Wake at once on offline rows (Bots and Sessions)

@Test @MainActor func wakingAnOfflineBotAtOnceSendsNothingAndKeepsSelection() async throws {
    let dir = makeTempDir()
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
    """#)
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true
        ),
        // Offline saved row: no live worker, but a sessionFile from the daemon list.
        DaemonSessionInfo(
            activeSessionId: "fake-session-gamma",
            sessionId: "fake-session-gamma",
            activity: "idle",
            hasLiveWorker: false,
            sessionFile: nil
        ),
    ])
    let sender = FakeSender()

    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: FakeAttacher(snapshots: ["live-alpha": fakeSnapshot(sessionId: "live-alpha")]),
        sender: sender,
        sessionPath: { AgentPaths.transcriptURL(sessionId: $0, agentDirectory: dir).path }
    )
    await vm.refreshNow()

    vm.select("bot-alpha")
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)

    await vm.wake("bot-gamma")

    // Wake only: one open of the bot's transcript path, no message sent.
    let expectedPath = AgentPaths.transcriptURL(sessionId: "fake-session-gamma", agentDirectory: dir).path
    #expect(sender.recordedOpens() == [expectedPath])
    #expect(sender.recordedSends().isEmpty)
    // Selection unchanged: still attached to bot-alpha.
    #expect(vm.selectedKey == "bot-alpha")
    #expect(vm.connectionState == .attached)
    // The woken row turned online in the overlay and is no longer waking.
    let gammaOnline = await waitUntil {
        vm.recentEntries.first { $0.key == "bot-gamma" }?.isOnline == true
    }
    #expect(gammaOnline)
    #expect(!vm.isWaking("bot-gamma"))
    #expect(vm.wakeError(for: "bot-gamma") == nil)
    // A roster refresh was triggered right after the successful wake.
    let refreshed = await waitUntil { lister.listCalls() >= 2 }
    #expect(refreshed)
}

@Test @MainActor func wakingAnOfflineSessionAtOnceUsesTheDaemonRowSessionFile() async throws {
    let dir = makeTempDir()
    // No fleet bots: the Sessions list shows every non-bot root session.
    let fleetFile = writeFleetJSON(dir, botsJSON: "")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-research",
            sessionId: "fake-session-research",
            name: "research-notes",
            activity: "idle",
            hasLiveWorker: true
        ),
        DaemonSessionInfo(
            activeSessionId: "fake-session-saved",
            sessionId: "fake-session-saved",
            name: "notes-review",
            activity: "idle",
            hasLiveWorker: false,
            sessionFile: "/tmp/fake-sessions/fake-session-saved.jsonl"
        ),
    ])
    let sender = FakeSender()

    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: FakeAttacher(snapshots: ["live-research": fakeSnapshot(sessionId: "live-research")]),
        sender: sender
    )
    await vm.refreshNow()

    vm.setVisibleList(.sessions)
    vm.select("fake-session-research")
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)

    await vm.wake("fake-session-saved")

    // Wake only: one daemon `create` with the row's sessionFile, no message.
    #expect(sender.recordedOpens() == ["/tmp/fake-sessions/fake-session-saved.jsonl"])
    #expect(sender.recordedSends().isEmpty)
    #expect(vm.selectedKey == "fake-session-research")
    #expect(vm.connectionState == .attached)
    let savedOnline = await waitUntil {
        vm.recentEntries.first { $0.key == "fake-session-saved" }?.isOnline == true
    }
    #expect(savedOnline)
}

@Test @MainActor func secondWakeWhileOneIsInFlightIsIgnored() async throws {
    let dir = makeTempDir()
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
    """#)
    let sender = FakeSender()
    sender.setOpenDelay(nanoseconds: 150_000_000)

    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: CountingLister()),
        attacher: FakeAttacher(),
        sender: sender,
        sessionPath: { AgentPaths.transcriptURL(sessionId: $0, agentDirectory: dir).path }
    )
    await vm.refreshNow()

    let first = Task { await vm.wake("bot-gamma") }
    let sawWaking = await waitUntil { vm.isWaking("bot-gamma") }
    #expect(sawWaking)
    // A second click while the first wake is in flight is ignored.
    await vm.wake("bot-gamma")
    await first.value

    #expect(sender.recordedOpens().count == 1)
    #expect(!vm.isWaking("bot-gamma"))
    #expect(vm.wakeError(for: "bot-gamma") == nil)
}

@Test @MainActor func wakeFailureShowsDismissibleErrorAndRowStaysOffline() async throws {
    let dir = makeTempDir()
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
    """#)
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true
        ),
    ])
    let sender = FakeSender()
    sender.setOpenError(DaemonClient.ClientError.daemonRefusal("create", "session file missing"))

    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: FakeAttacher(snapshots: ["live-alpha": fakeSnapshot(sessionId: "live-alpha")]),
        sender: sender,
        sessionPath: { AgentPaths.transcriptURL(sessionId: $0, agentDirectory: dir).path }
    )
    await vm.refreshNow()

    vm.select("bot-alpha")
    await vm.wake("bot-gamma")

    #expect(!vm.isWaking("bot-gamma"))
    #expect(vm.wakeError(for: "bot-gamma")?.contains("session file missing") == true)
    #expect(vm.recentEntries.first { $0.key == "bot-gamma" }?.isOnline == false)
    #expect(vm.selectedKey == "bot-alpha")
    // The error is dismissible.
    vm.clearWakeError(for: "bot-gamma")
    #expect(vm.wakeError(for: "bot-gamma") == nil)
}

@Test @MainActor func wakingTheSelectedRowAttachesAndLoadsHistoryLikeASendWake() async throws {
    let dir = makeTempDir()
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
    """#)
    let sender = FakeSender()
    sender.setWokenId("woken-gamma-7")

    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: CountingLister()),
        attacher: FakeAttacher(snapshots: [
            "woken-gamma-7": fakeSnapshot(
                sessionId: "woken-gamma-7",
                messages: [
                    .object(["role": .string("user"), "content": .string("Old prompt")]),
                    .object([
                        "role": .string("assistant"),
                        "content": .array([.object(["type": .string("text"), "text": .string("Old reply")])]),
                    ]),
                ],
                sequence: 2
            ),
        ]),
        sender: sender,
        sessionPath: { AgentPaths.transcriptURL(sessionId: $0, agentDirectory: dir).path }
    )
    await vm.refreshNow()

    vm.select("bot-gamma")
    #expect(vm.connectionState == .offline)

    await vm.wake("bot-gamma")

    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)
    // Saved history loaded, as after a send-wake.
    #expect(vm.conversation.items.count == 2)
    #expect(vm.selectedKey == "bot-gamma")
    #expect(sender.recordedSends().isEmpty)
}

@Test @MainActor func sendAfterAWakeUsesTheWokenSessionWithoutReopening() async throws {
    let dir = makeTempDir()
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
    """#)
    let sender = FakeSender()
    sender.setWokenId("woken-gamma-8")

    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: CountingLister()),
        attacher: FakeAttacher(snapshots: [
            "woken-gamma-8": fakeSnapshot(sessionId: "woken-gamma-8"),
        ]),
        sender: sender,
        sessionPath: { AgentPaths.transcriptURL(sessionId: $0, agentDirectory: dir).path }
    )
    await vm.refreshNow()

    // Wake first…
    await vm.wake("bot-gamma")
    #expect(sender.recordedOpens().count == 1)

    // …then send to the now-online row: no second wake, the send goes to the
    // woken live id — the send path uses the same wake state.
    vm.select("bot-gamma")
    vm.currentDraft = "Hello again"
    await vm.sendMessage()

    #expect(sender.recordedOpens().count == 1)
    #expect(sender.recordedSends() == [
        FakeSender.SendCall(activeSessionId: "woken-gamma-8", message: "Hello again", mode: .steer),
    ])
}

@Test @MainActor func wakeOverlayBridgesALaggingRosterBeyondTheOldFiveSecondGrace() async throws {
    // #62: the daemon accepted the wake but its `list` keeps reporting the
    // row offline (lagging). The overlay must bridge that for a while — the
    // old 5 s grace let a slow listing flip the row back offline briefly.
    let dir = makeTempDir()
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
        """#)
    // The lister always reports the bot offline.
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "fake-session-gamma",
            sessionId: "fake-session-gamma",
            activity: "idle",
            hasLiveWorker: false
        ),
    ])
    let sender = FakeSender()
    sender.setWokenId("woken-gamma-9")

    final class MutableClock: @unchecked Sendable {
        var date = Date(timeIntervalSince1970: 1_700_000_000)
    }
    let clock = MutableClock()

    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: FakeAttacher(snapshots: ["woken-gamma-9": fakeSnapshot(sessionId: "woken-gamma-9")]),
        sender: sender,
        sessionPath: { AgentPaths.transcriptURL(sessionId: $0, agentDirectory: dir).path },
        now: { clock.date }
    )
    await vm.refreshNow()

    await vm.wake("bot-gamma")
    #expect(vm.recentEntries.first { $0.key == "bot-gamma" }?.isOnline == true)

    // Ten seconds of roster lag: still online (the old grace was 5 s).
    clock.date = clock.date.addingTimeInterval(10)
    await vm.refreshNow()
    #expect(vm.recentEntries.first { $0.key == "bot-gamma" }?.isOnline == true)

    // Twenty-nine seconds: the last bridged refresh.
    clock.date = clock.date.addingTimeInterval(19)
    await vm.refreshNow()
    #expect(vm.recentEntries.first { $0.key == "bot-gamma" }?.isOnline == true)

    // Past the 30 s grace the row admits the roster's verdict: offline.
    clock.date = clock.date.addingTimeInterval(2)
    await vm.refreshNow()
    #expect(vm.recentEntries.first { $0.key == "bot-gamma" }?.isOnline == false)
}

// MARK: - End-to-end over the fake Unix socket

@Test @MainActor func wakeAtOnceOverFakeSocketWakesSavedSessionRow() async throws {
    let dir = makeTempDir("pf-wake-once-e2e")
    let env = try DemoEnvironment(
        agentDirectory: dir,
        resetFleetFile: true,
        enablePeriodicDemoEvents: false
    )
    defer { env.stop() }

    let vm = env.makeViewModel(foregroundInterval: 60, backgroundInterval: 60)
    await vm.refreshNow()
    vm.setVisibleList(.sessions)

    // The demo fixtures include an offline saved session ("notes-review").
    #expect(vm.recentEntries.contains { $0.key == "fake-session-saved-notes" && !$0.isOnline })

    await vm.wake("fake-session-saved-notes")

    // One daemon `create` with the row's sessionFile; nothing was sent.
    let creates = env.server.recordedCreates()
    #expect(creates.count == 1)
    #expect(creates.first?.hasSuffix("fake-session-saved-notes.jsonl") == true)
    #expect(env.server.recordedSends().isEmpty)
    // The row turns online on the post-wake refresh.
    let online = await waitUntil {
        (vm.pinnedEntries + vm.recentEntries)
            .first { $0.key == "fake-session-saved-notes" }?.isOnline == true
    }
    #expect(online)
    #expect(vm.wakeError(for: "fake-session-saved-notes") == nil)

    vm.stop()
}
