import Foundation
import Testing
@testable import FleetCore

// Unit tests for the selection dwell (issues #83, #265): staying on a
// selected offline row for 1 s wakes it through the same single wake path a
// send uses, and every way of leaving the row (another row, an online row, a
// list switch, a roster refresh that brings it online) cancels the wake.
// Issue #97 adds the live countdown the conversation area renders while
// dwelling.
// The dwell sleeps through an injected gate on an injected clock (no
// real-time waits) and the daemon is a fake (in-memory sender and attacher);
// no real daemon is ever contacted.

private func makeTempDir(_ prefix: String = "pf-dwell-wake") -> URL {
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
    // Stall guard, not a timing budget (#500): the twin of SessionsListTests'
    // helper — hosted scheduling starvation expires short dwell-attach waits
    // (dwell sighting #3 on run of #496). 55 s absorbs that tier.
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

// MARK: - Fakes

private final class MutableClock: @unchecked Sendable {
    var date = Date(timeIntervalSince1970: 1_700_000_000)
}

/// The injected dwell sleep: records durations and suspends until the test
/// opens the gate. The injected clock decides whether the dwell elapsed.
private final class GateSleep: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false
    private var durations: [TimeInterval] = []

    func sleep(seconds: TimeInterval) async throws {
        lock.withLock { durations.append(seconds) }
        while !lock.withLock({ open }) {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    func openGate() {
        lock.withLock { open = true }
    }
}

/// Fake `sleep` + `now` pair for the countdown test (issue #97): a sleep
/// call advances the shared clock by the requested tick and then suspends
/// until the test releases it (`releaseOneTick`), one tick at a time — so
/// the test observes each countdown step deterministically, with no
/// real-time wait. Cancelling the dwell task throws out of the suspension.
private final class TickSleepClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_700_000_000)
    private var durations: [TimeInterval] = []
    private var waiting: Set<Int> = []
    private var released: Set<Int> = []
    /// Releases banked while no tick is suspended: the next tick to arrive
    /// consumes one instead of suspending (a burst of releases must not be
    /// lost while the dwell task waits for its next main-actor hop).
    private var credits = 0

    func now() -> Date {
        lock.withLock { date }
    }

    func sleep(seconds: TimeInterval) async throws {
        let ticket = lock.withLock { () -> Int in
            durations.append(seconds)
            date = date.addingTimeInterval(seconds)
            let ticket = durations.count
            waiting.insert(ticket)
            return ticket
        }
        // A cancelled dwell task throws out of the poll loop; its ticket
        // leaves the waiting set either way, so a release never goes to a
        // dead tick.
        defer { lock.withLock { _ = waiting.remove(ticket) } }
        while true {
            let ready = lock.withLock { () -> Bool in
                if released.contains(ticket) { return true }
                if credits > 0 {
                    credits -= 1
                    return true
                }
                return false
            }
            if ready { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    /// Let one tick pass: wake the oldest suspended tick, or bank the
    /// release for the next tick to arrive.
    func releaseOneTick() {
        lock.withLock {
            if let first = waiting.min() {
                released.insert(first)
                waiting.remove(first)
            } else {
                credits += 1
            }
        }
    }

    /// How many tick sleeps are currently suspended (tests wait for a
    /// cancelled dwell's tick to clean up before releasing the next).
    func suspendedTickCount() -> Int {
        lock.withLock { waiting.count }
    }

    func recordedDurations() -> [TimeInterval] {
        lock.withLock { durations }
    }
}

private final class CountingLister: SessionLister, @unchecked Sendable {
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
    func startDeliveringEvents() {}
    func detach() async {}
}

private final class FakeAttacher: SessionAttacher, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [String: DaemonSnapshot]
    private var attachedIds: [String] = []

    init(snapshots: [String: DaemonSnapshot] = [:]) {
        self.snapshots = snapshots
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
        return AttachResult(snapshot: snapshot, handle: FakeHandle())
    }
}

private final class FakeSender: SessionSender, @unchecked Sendable {
    private let lock = NSLock()
    private var opens: [String] = []
    private var sends: [String] = []
    private var sendTargets: [String] = []
    private var sideQuestions: [String] = []
    private var sideQuestionTargets: [String] = []
    private var openError: Error?
    private let openGate: GateSleep?

    init(openGate: GateSleep? = nil) {
        self.openGate = openGate
    }

    func setOpenError(_ error: Error?) {
        lock.withLock { openError = error }
    }

    func recordedOpens() -> [String] {
        lock.withLock { opens }
    }

    func recordedSends() -> [String] {
        lock.withLock { sends }
    }

    func recordedSendTargets() -> [String] {
        lock.withLock { sendTargets }
    }

    func recordedSideQuestions() -> [String] {
        lock.withLock { sideQuestions }
    }

    func recordedSideQuestionTargets() -> [String] {
        lock.withLock { sideQuestionTargets }
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        lock.withLock {
            sends.append(message)
            sendTargets.append(activeSessionId)
        }
    }

    func startSideQuestion(activeSessionId: String, sideQuestionId: String, question: String,
                           previousTurns: [SideQuestionPreviousTurn]) async throws -> AsyncThrowingStream<SideQuestionTurn, Error> {
        lock.withLock {
            sideQuestions.append(question)
            sideQuestionTargets.append(activeSessionId)
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(.init(id: sideQuestionId, question: question, answer: "Fake answer.", status: .complete))
            continuation.finish()
        }
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        let error: Error? = lock.withLock {
            opens.append(sessionPath)
            return openError
        }
        if let error { throw error }
        try await openGate?.sleep(seconds: 0)
        return "woken-session-1"
    }
}

private func fakeSnapshot(sessionId: String, messages: [JSONValue] = []) -> DaemonSnapshot {
    DaemonSnapshot(
        activeSessionId: sessionId,
        sessionFile: "/tmp/\(sessionId).jsonl",
        snapshot: .object([
            "state": .object([
                "status": .string("idle"),
            ]),
        ]),
        messages: messages,
        lastEventSequence: 1,
        lastEventGeneration: "g1",
        chunkCount: 1
    )
}

// MARK: - Test app

@MainActor
private func makeApp(
    dir: URL,
    botsJSON: String,
    sessions: [DaemonSessionInfo],
    sender: FakeSender,
    now: @escaping @Sendable () -> Date,
    sleep: @escaping @Sendable (TimeInterval) async throws -> Void
) -> FleetViewModel {
    FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(
            fleetFile: writeFleetJSON(dir, botsJSON: botsJSON),
            lister: CountingLister(sessions: sessions)
        ),
        attacher: FakeAttacher(snapshots: [
            "woken-session-1": fakeSnapshot(
                sessionId: "woken-session-1",
                messages: [
                    .object(["role": .string("user"), "content": .string("Old prompt")]),
                    .object([
                        "role": .string("assistant"),
                        "content": .array([.object(["type": .string("text"), "text": .string("Old reply")])]),
                    ]),
                ]
            ),
        ]),
        sender: sender,
        sessionPath: { AgentPaths.transcriptURL(sessionId: $0, agentDirectory: dir).path },
        now: now,
        sleep: sleep
    )
}

@MainActor
private func makeApp(
    dir: URL,
    botsJSON: String,
    sessions: [DaemonSessionInfo],
    sender: FakeSender,
    clock: MutableClock,
    gate: GateSleep
) -> FleetViewModel {
    makeApp(
        dir: dir,
        botsJSON: botsJSON,
        sessions: sessions,
        sender: sender,
        now: { clock.date },
        sleep: { try await gate.sleep(seconds: $0) }
    )
}

private func offlineBot(name: String, sessionId: String) -> DaemonSessionInfo {
    DaemonSessionInfo(
        activeSessionId: sessionId,
        sessionId: sessionId,
        name: name,
        activity: "idle",
        hasLiveWorker: false
    )
}

private func onlineBot(name: String, sessionId: String) -> DaemonSessionInfo {
    DaemonSessionInfo(
        activeSessionId: "live-\(sessionId)",
        sessionId: sessionId,
        name: name,
        activity: "idle",
        hasLiveWorker: true
    )
}

// MARK: - The dwell

@Test @MainActor func stayingOnAnOfflineRowForOneSecondWakesItOnce() async throws {
    let dir = makeTempDir()
    let sender = FakeSender()
    let clock = MutableClock()
    let gate = GateSleep()
    let vm = makeApp(
        dir: dir,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
            {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
            """#,
        sessions: [onlineBot(name: "bot-alpha", sessionId: "fake-session-alpha")],
        sender: sender,
        clock: clock,
        gate: gate
    )
    await vm.refreshNow()

    vm.select("bot-gamma")
    #expect(vm.connectionState == .offline)
    #expect(vm.isDwellingWake("bot-gamma"))
    #expect(sender.recordedOpens().isEmpty)

    // The dwell's full duration on the injected clock, then the timer
    // returns: the row wakes once.
    clock.date = clock.date.addingTimeInterval(WakeCoordinator.dwellDuration)
    gate.openGate()
    let woke = await waitUntil { sender.recordedOpens().count == 1 }
    #expect(woke)

    // One open of the bot's transcript path, no message, and the selected
    // row attached to the woken session with its saved history (as after a
    // send-wake).
    let expectedPath = AgentPaths.transcriptURL(sessionId: "fake-session-gamma", agentDirectory: dir).path
    #expect(sender.recordedOpens() == [expectedPath])
    #expect(sender.recordedSends().isEmpty)
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)
    #expect(vm.conversation.items.count == 2)
    #expect(vm.selectedKey == "bot-gamma")
    #expect(!vm.isWaking("bot-gamma"))
    #expect(!vm.isDwellingWake("bot-gamma"))
    #expect(vm.wakeError(for: "bot-gamma") == nil)
}

@Test @MainActor func botLinkToOfflineBotWaitsForTheNormalDwellAndNeverSends() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sender = FakeSender()
    let clock = MutableClock()
    let gate = GateSleep()
    let vm = makeApp(
        dir: dir,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
            {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active", "labels": ["cron"]}
            """#,
        sessions: [onlineBot(name: "bot-alpha", sessionId: "fake-session-alpha")],
        sender: sender, clock: clock, gate: gate
    )
    defer { vm.stop() }
    let fleetURL = dir.appendingPathComponent("fleet/fleet.json")
    let fleetBefore = try Data(contentsOf: fleetURL)
    await vm.refreshNow()
    #expect(vm.openBotLink(named: "bot-gamma"))
    #expect(vm.visibleList == .cron)
    #expect(vm.selectedKey == "bot-gamma")
    #expect(vm.connectionState == .offline)
    #expect(vm.isDwellingWake("bot-gamma"))
    #expect(sender.recordedOpens().isEmpty)

    clock.date = clock.date.addingTimeInterval(WakeCoordinator.dwellDuration)
    gate.openGate()
    try #require(await waitUntil { vm.connectionState == .attached })
    let expectedPath = AgentPaths.transcriptURL(sessionId: "fake-session-gamma", agentDirectory: dir).path
    #expect(sender.recordedOpens() == [expectedPath])
    #expect(sender.recordedSends().isEmpty)
    #expect(try Data(contentsOf: fleetURL) == fleetBefore)
}

@Test @MainActor func theDwellCountsDownThroughTheViewModel() async throws {
    // Issue #97: the view model exposes the live countdown the conversation
    // area renders; it is gone once the wake starts. With the 1 s dwell
    // (#265) the countdown holds its single remaining second for one tick.
    let dir = makeTempDir()
    let sender = FakeSender()
    let time = TickSleepClock()
    let vm = makeApp(
        dir: dir,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
            {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
            """#,
        sessions: [onlineBot(name: "bot-alpha", sessionId: "fake-session-alpha")],
        sender: sender,
        now: { time.now() },
        sleep: { try await time.sleep(seconds: $0) }
    )
    await vm.refreshNow()

    vm.select("bot-gamma")
    let started = await waitUntil {
        time.recordedDurations() == [WakeCoordinator.dwellTick]
    }
    #expect(started)
    #expect(vm.isDwellingWake("bot-gamma"))
    #expect(vm.dwellRemainingSeconds(for: "bot-gamma") == Int(WakeCoordinator.dwellDuration))
    #expect(vm.dwellRemainingSeconds(for: "bot-alpha") == nil)

    // The dwell's single tick elapses it: the wake starts and the countdown
    // is gone.
    time.releaseOneTick()
    let woke = await waitUntil {
        sender.recordedOpens().count == 1 && !vm.isDwellingWake("bot-gamma")
    }
    #expect(woke)
    #expect(vm.dwellRemainingSeconds(for: "bot-gamma") == nil)
}

@Test @MainActor func switchingRowsBeforeTheDwellElapsesWakesNothing() async throws {
    let dir = makeTempDir()
    let sender = FakeSender()
    let clock = MutableClock()
    let gate = GateSleep()
    let vm = makeApp(
        dir: dir,
        botsJSON: #"""
            {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"},
            {"name": "bot-delta", "sessionId": "fake-session-delta", "status": "active"}
            """#,
        sessions: [
            offlineBot(name: "bot-gamma", sessionId: "fake-session-gamma"),
            offlineBot(name: "bot-delta", sessionId: "fake-session-delta"),
        ],
        sender: sender,
        clock: clock,
        gate: gate
    )
    await vm.refreshNow()

    // Stay on bot-gamma for half the dwell, then leave: its dwell dies.
    vm.select("bot-gamma")
    clock.date = clock.date.addingTimeInterval(WakeCoordinator.dwellDuration / 2)
    vm.select("bot-delta")
    #expect(!vm.isDwellingWake("bot-gamma"))
    #expect(vm.isDwellingWake("bot-delta"))

    // bot-delta has been selected for less than the dwell: nothing wakes.
    clock.date = clock.date.addingTimeInterval(WakeCoordinator.dwellDuration / 2)
    gate.openGate()
    let settled = await waitUntil { !vm.isDwellingWake("bot-delta") }
    #expect(settled)
    #expect(sender.recordedOpens().isEmpty)
    #expect(vm.connectionState == .offline)
}

@Test @MainActor func rapidSwitchingAcrossManyOfflineRowsWakesNothing() async throws {
    let dir = makeTempDir()
    let sender = FakeSender()
    let clock = MutableClock()
    let gate = GateSleep()
    let bots = (1...6).map { i in
        #"{"name": "bot-off\#(i)", "sessionId": "fake-session-off\#(i)", "status": "active"}"#
    }.joined(separator: ",\n            ")
    let vm = makeApp(
        dir: dir,
        botsJSON: bots,
        sessions: (1...6).map { i in
            offlineBot(name: "bot-off\(i)", sessionId: "fake-session-off\(i)")
        },
        sender: sender,
        clock: clock,
        gate: gate
    )
    await vm.refreshNow()

    // Arrow-key style: every row is left again well before the dwell
    // elapses.
    for i in 1...6 {
        vm.select("bot-off\(i)")
        clock.date = clock.date.addingTimeInterval(0.4)
    }
    #expect(vm.isDwellingWake("bot-off6"))
    gate.openGate()
    let settled = await waitUntil { !vm.isDwellingWake("bot-off6") }
    #expect(settled)
    #expect(sender.recordedOpens().isEmpty)
}

@Test @MainActor func selectingAnOnlineRowNeverStartsADwell() async throws {
    let dir = makeTempDir()
    let sender = FakeSender()
    let clock = MutableClock()
    let gate = GateSleep()
    let vm = makeApp(
        dir: dir,
        botsJSON: #"{"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"}"#,
        sessions: [onlineBot(name: "bot-alpha", sessionId: "fake-session-alpha")],
        sender: sender,
        clock: clock,
        gate: gate
    )
    await vm.refreshNow()

    vm.select("bot-alpha")
    #expect(!vm.isDwellingWake("bot-alpha"))

    clock.date = clock.date.addingTimeInterval(60)
    gate.openGate()
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(sender.recordedOpens().isEmpty)
}

@Test @MainActor func switchingTheSidebarListCancelsTheDwellAndTheNewSelectionDwells() async throws {
    let dir = makeTempDir()
    let sender = FakeSender()
    let clock = MutableClock()
    let gate = GateSleep()
    let vm = makeApp(
        dir: dir,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
            {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
            """#,
        sessions: [
            onlineBot(name: "bot-alpha", sessionId: "fake-session-alpha"),
            offlineBot(name: "bot-gamma", sessionId: "fake-session-gamma"),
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
        ],
        sender: sender,
        clock: clock,
        gate: gate
    )
    await vm.refreshNow()

    // Dwelling on an offline bot, then switching lists: the bot's dwell
    // dies (the row is no longer shown), and the Sessions selection — an
    // online row — starts nothing.
    vm.select("bot-alpha")
    vm.select("bot-gamma")
    #expect(vm.isDwellingWake("bot-gamma"))
    vm.setVisibleList(.sessions)
    #expect(!vm.isDwellingWake("bot-gamma"))
    #expect(vm.selectedKey == "fake-session-research")
    #expect(!vm.isDwellingWake("fake-session-research"))

    clock.date = clock.date.addingTimeInterval(60)
    gate.openGate()
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(sender.recordedOpens().isEmpty)

    // Selecting the offline session row in the newly visible list dwells.
    vm.select("fake-session-saved")
    #expect(vm.isDwellingWake("fake-session-saved"))
    clock.date = clock.date.addingTimeInterval(WakeCoordinator.dwellDuration)
    gate.openGate()
    let woke = await waitUntil { sender.recordedOpens().count == 1 }
    #expect(woke)
    #expect(sender.recordedOpens() == ["/tmp/fake-sessions/fake-session-saved.jsonl"])
}

private enum ProjectedSessionTabSwitch: CaseIterable {
    case sidebar, quickSearch
}

@Test(arguments: ProjectedSessionTabSwitch.allCases)
@MainActor private func switchingTabsRestartsTheSameSessionDwellWithoutInterruptingItsWake(
    _ route: ProjectedSessionTabSwitch
) async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let id = "fake-session-notes"
    let path = "/tmp/fake-sessions/fake-session-notes.jsonl"
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try store.save(AppState(
        selected: id,
        sessionsList: SidebarListState(selected: id),
        botsSessions: [id]
    ))
    let time = TickSleepClock()
    let openGate = GateSleep()
    defer { openGate.openGate() }
    let sender = FakeSender(openGate: openGate)
    let vm = makeApp(
        dir: dir,
        botsJSON: "",
        sessions: [DaemonSessionInfo(
            activeSessionId: id,
            sessionId: id,
            name: "fake-notes",
            activity: "idle",
            hasLiveWorker: false,
            sessionFile: path
        )],
        sender: sender,
        now: { time.now() },
        sleep: { try await time.sleep(seconds: $0) }
    )
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    let row = try #require(vm.selectedEntry)
    #expect(row.listID == SidebarEntryID(.sessions, id))
    try #require(await waitUntil { time.suspendedTickCount() == 1 })

    func switchToBots() {
        switch route {
        case .sidebar:
            vm.setVisibleList(.bots)
        case .quickSearch:
            let tab = vm.quickSearchTab(for: row)
            #expect(tab == .bots)
            #expect(vm.selectSearchResult(row, in: tab))
        }
    }

    switchToBots()
    #expect(vm.visibleList == .bots)
    #expect(vm.selectedEntry?.listID == row.listID)
    #expect(vm.isDwellingWake(id))
    try #require(await waitUntil {
        time.recordedDurations() == [WakeCoordinator.dwellTick, WakeCoordinator.dwellTick]
            && time.suspendedTickCount() == 1
    })
    #expect(sender.recordedOpens().isEmpty)

    time.releaseOneTick()
    try #require(await waitUntil { sender.recordedOpens() == [path] })
    vm.setVisibleList(.sessions)
    switchToBots()
    #expect(vm.selectedEntry?.listID == row.listID)
    #expect(vm.isWaking(id))
    #expect(!vm.isDwellingWake(id))

    openGate.openGate()
    #expect(await waitUntil { vm.connectionState == .attached && !vm.isWaking(id) })
    #expect(sender.recordedOpens() == [path])
    #expect(sender.recordedSends().isEmpty)
}

@Test @MainActor func aRowComingOnlineCancelsItsDwell() async throws {
    let dir = makeTempDir()
    let sender = FakeSender()
    let clock = MutableClock()
    let gate = GateSleep()
    let lister = CountingLister(sessions: [
        onlineBot(name: "bot-alpha", sessionId: "fake-session-alpha"),
        offlineBot(name: "bot-gamma", sessionId: "fake-session-gamma"),
    ])
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(
            fleetFile: writeFleetJSON(dir, botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
            {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
            """#),
            lister: lister
        ),
        attacher: FakeAttacher(),
        sender: sender,
        sessionPath: { AgentPaths.transcriptURL(sessionId: $0, agentDirectory: dir).path },
        now: { clock.date },
        sleep: { try await gate.sleep(seconds: $0) }
    )
    await vm.refreshNow()

    vm.select("bot-alpha")
    vm.select("bot-gamma")
    #expect(vm.isDwellingWake("bot-gamma"))

    // The roster refresh reports the row online: the dwell ends, and the
    // timer is not restarted by later refreshes.
    lister.setSessions([
        onlineBot(name: "bot-alpha", sessionId: "fake-session-alpha"),
        onlineBot(name: "bot-gamma", sessionId: "fake-session-gamma"),
    ])
    await vm.refreshNow()
    #expect(!vm.isDwellingWake("bot-gamma"))

    clock.date = clock.date.addingTimeInterval(60)
    gate.openGate()
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(sender.recordedOpens().isEmpty)
}

@Test @MainActor func aSendWakeInFlightPreventsASecondWakeFromTheDwell() async throws {
    let dir = makeTempDir()
    let sender = FakeSender()
    let clock = MutableClock()
    let gate = GateSleep()
    let vm = makeApp(
        dir: dir,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
            {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
            """#,
        sessions: [
            onlineBot(name: "bot-alpha", sessionId: "fake-session-alpha"),
            offlineBot(name: "bot-gamma", sessionId: "fake-session-gamma"),
        ],
        sender: sender,
        clock: clock,
        gate: gate
    )
    await vm.refreshNow()

    // The row is dwelling, then the user sends before the dwell elapses:
    // the send wakes the row at once and the dwell dies with it, so the
    // dwell firing later opens no second wake.
    vm.select("bot-alpha")
    vm.select("bot-gamma")
    #expect(vm.isDwellingWake("bot-gamma"))
    vm.currentDraft = "Hello there"
    await vm.sendMessage()

    #expect(sender.recordedOpens().count == 1)
    #expect(sender.recordedSends() == ["Hello there"])
    #expect(!vm.isDwellingWake("bot-gamma"))

    clock.date = clock.date.addingTimeInterval(60)
    gate.openGate()
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(sender.recordedOpens().count == 1)
}

@Test @MainActor func aWakeRacedByARosterAttachReusesThatAttach() async throws {
    let dir = makeTempDir()
    let clock = MutableClock()
    let dwellGate = GateSleep()
    let openGate = GateSleep()
    let sender = FakeSender(openGate: openGate)
    let lister = CountingLister(sessions: [
        onlineBot(name: "bot-alpha", sessionId: "fake-session-alpha"),
    ])
    let attacher = FakeAttacher(snapshots: [
        "woken-session-1": fakeSnapshot(
            sessionId: "woken-session-1",
            messages: [.object(["role": .string("user"), "content": .string("Old prompt")])]
        ),
    ])
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(
            fleetFile: writeFleetJSON(
                dir,
                botsJSON: #"""
                    {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
                    {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
                    """#
            ),
            lister: lister
        ),
        attacher: attacher,
        sender: sender,
        sessionPath: { AgentPaths.transcriptURL(sessionId: $0, agentDirectory: dir).path },
        now: { clock.date },
        sleep: { try await dwellGate.sleep(seconds: $0) }
    )
    defer { vm.stop() }
    await vm.refreshNow()

    // The dwell fires and the wake's open is in flight (held). Meanwhile a
    // roster refresh sees the daemon already opened the row under the live id
    // the wake will return: the roster attach wins the race.
    vm.select("bot-gamma")
    #expect(vm.isDwellingWake("bot-gamma"))
    clock.date = clock.date.addingTimeInterval(WakeCoordinator.dwellDuration)
    dwellGate.openGate()
    let openArrived = await waitUntil { sender.recordedOpens().count == 1 }
    #expect(openArrived)

    lister.setSessions([
        onlineBot(name: "bot-alpha", sessionId: "fake-session-alpha"),
        DaemonSessionInfo(
            activeSessionId: "woken-session-1",
            sessionId: "fake-session-gamma",
            name: "bot-gamma",
            activity: "idle",
            hasLiveWorker: true
        ),
    ])
    await vm.refreshNow()
    let rosterAttached = await waitUntil { vm.connectionState == .attached }
    #expect(rosterAttached)
    #expect(attacher.recordedAttachedIds().filter { $0 == "woken-session-1" } == ["woken-session-1"])

    // The wake's open returns the same live id: wake reuses that attach
    // instead of starting a second one (#331). (The initial auto-selected
    // bot-alpha row also attached once, before bot-gamma was selected.)
    openGate.openGate()
    try? await Task.sleep(nanoseconds: 150_000_000)
    #expect(attacher.recordedAttachedIds().filter { $0 == "woken-session-1" } == ["woken-session-1"])
    #expect(vm.connectionState == .attached)
}

// MARK: - Roster rekeys during a wake

@MainActor
private struct WakeRekeyFixture {
    let dir = makeTempDir("pf-wake-rekey")
    let lister: CountingLister
    let time = TickSleepClock()
    let openGate = GateSleep()
    let recorder = FakeVoiceRecorder()
    let transcriber = FakeVoiceTranscriber()
    let attacher = FakeAttacher(snapshots: ["woken-session-1": fakeSnapshot(sessionId: "woken-session-1")])
    let sender: FakeSender
    let vm: FleetViewModel

    init(sessions: [DaemonSessionInfo], list: SidebarListKind = .bots) throws {
        lister = CountingLister(sessions: sessions)
        sender = FakeSender(openGate: openGate)
        let fleetFile = writeFleetJSON(dir, botsJSON: list == .bots ? #"""
            {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
            {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"}
            """# : "")
        let store = StateStore(url: dir.appendingPathComponent("state.json"))
        try store.save(AppState(
            selected: "bot-alpha",
            sidebarList: list,
            voiceInput: VoiceInputConfig(endpointURL: "https://api.example.com/v1/audio/transcriptions", model: "whisper-1")
        ))
        let time = self.time
        vm = FleetViewModel(
            store: store,
            rosterService: RosterService(fleetFile: fleetFile, lister: lister),
            attacher: attacher,
            sender: sender,
            voiceRecorder: recorder,
            voiceTranscriber: transcriber,
            sessionPath: { [dir] in AgentPaths.transcriptURL(sessionId: $0, agentDirectory: dir).path },
            now: { time.now() },
            sleep: { try await time.sleep(seconds: $0) }
        )
    }

    func renameBot() async {
        _ = writeFleetJSON(dir, botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
            {"name": "bot-gamma", "previousNames": ["bot-beta"], "sessionId": "fake-session-beta", "status": "active"}
            """#)
        await vm.refreshNow()
    }

    func stop() {
        openGate.openGate()
        vm.cancelVoiceRecording()
        vm.select(nil)
        vm.stop()
        try? FileManager.default.removeItem(at: dir)
    }
}

private enum RenameWakeTrigger: CaseIterable {
    case dwell, retry, mic
}

@Test(arguments: RenameWakeTrigger.allCases)
@MainActor private func botRenameClearsInFlightWakeUnderNewKey(_ trigger: RenameWakeTrigger) async throws {
    let fixture = try WakeRekeyFixture(sessions: [])
    defer { fixture.stop() }
    let vm = fixture.vm
    let old = "bot-beta"
    let new = "bot-gamma"
    let path = AgentPaths.transcriptURL(sessionId: "fake-session-beta", agentDirectory: fixture.dir).path
    await vm.refreshNow()
    vm.select(old)
    vm.currentDraft = "Hello after the rename."

    var retry: Task<Void, Never>?
    var expectedOpens = [path]
    switch trigger {
    case .dwell:
        try #require(vm.isDwellingWake(old))
        fixture.time.releaseOneTick()
    case .retry:
        fixture.sender.setOpenError(DaemonClient.ClientError.daemonRefusal("create", "fake wake failure"))
        await vm.wake(old)
        try #require(vm.wakeError(for: old) != nil)
        fixture.sender.setOpenError(nil)
        expectedOpens.append(path)
        retry = Task { await vm.wake(old) }
    case .mic:
        await vm.toggleVoiceRecording()
        try #require(fixture.recorder.startCount == 1)
    }
    try #require(await waitUntil { fixture.sender.recordedOpens() == expectedOpens })
    try #require(vm.isWaking(old))

    await fixture.renameBot()
    #expect(vm.selectedKey == new)
    #expect(!vm.isWaking(old))
    #expect(vm.isWaking(new))
    #expect(!vm.canSendCurrentDraft)
    #expect(!vm.canSendQuickReply(for: new))
    if trigger == .mic { vm.cancelVoiceRecording() }

    fixture.openGate.openGate()
    await retry?.value
    #expect(await waitUntil { !vm.isWaking(new) })
    #expect(!vm.isWaking(old))
    #expect(vm.wakeError(for: new) == nil)
    #expect(vm.canSendCurrentDraft)
    #expect(vm.canSendQuickReply(for: new))
    #expect(vm.canToggleVoiceRecording)

    // The renamed row can start a fresh dwell while the daemon list still lags.
    vm.select("bot-alpha")
    #expect(vm.select(key: new, in: .bots))
    #expect(vm.selectedKey == new)
    #expect(vm.isDwellingWake(new))

    fixture.lister.setSessions([
        DaemonSessionInfo(activeSessionId: "woken-session-1", sessionId: "fake-session-beta", hasLiveWorker: true),
    ])
    await vm.refreshNow()
    #expect(await waitUntil { vm.connectionState == .attached })
    #expect(vm.conversation.activeSessionId == "woken-session-1")
    #expect(fixture.sender.recordedOpens() == expectedOpens)
    #expect(fixture.sender.recordedSends().isEmpty)
}

@Test(arguments: [false, true])
@MainActor private func voiceTranscriptionFollowsBotRenameWhileWakeOpens(sideQuestion: Bool) async throws {
    let fixture = try WakeRekeyFixture(sessions: [])
    let stt = GateSleep()
    defer {
        stt.openGate()
        fixture.stop()
    }
    let vm = fixture.vm
    let old = "bot-beta"
    let new = "bot-gamma"
    let sessionID = "fake-session-beta"
    let liveID = "woken-session-1"
    let text = "Hello from a fake bot."
    let path = AgentPaths.transcriptURL(sessionId: sessionID, agentDirectory: fixture.dir).path
    fixture.transcriber.result = .success(text)
    var sttReleased = false
    fixture.transcriber.onCall = {
        try? await stt.sleep(seconds: 0)
        sttReleased = true
    }
    await vm.refreshNow()
    vm.select(old)
    try #require(vm.selectedEntry?.isOnline == false)
    if sideQuestion { vm.toggleSideQuestionMode() }
    await vm.toggleVoiceRecording()
    try #require(await waitUntil { fixture.sender.recordedOpens() == [path] })
    await vm.toggleVoiceRecording()
    try #require(await waitUntil { fixture.transcriber.calls.count == 1 })
    let recordedAudio = try #require(fixture.recorder.recordedFiles.last)

    await fixture.renameBot()
    try #require(vm.selectedKey == new)
    try #require(vm.isWaking(new) && !vm.isWaking(old))
    if !sideQuestion { try #require(vm.voiceClipsByKey[new]?.first?.isTranscribing == true) }
    stt.openGate()
    try #require(await waitUntil { sttReleased })

    // The original open is still held. A stale lookup completes early
    // instead of waiting, either failing the clip or deleting the BTW WAV.
    let endedEarly = await waitUntil(timeout: 0.15) {
        if sideQuestion { return !FileManager.default.fileExists(atPath: recordedAudio.path) }
        return vm.voiceClipsByKey[new]?.first?.isTranscribing == false
    }
    #expect(!endedEarly)
    #expect(fixture.sender.recordedOpens() == [path])
    #expect(fixture.attacher.recordedAttachedIds().isEmpty)
    #expect(fixture.sender.recordedSends().isEmpty)
    #expect(fixture.sender.recordedSideQuestions().isEmpty)

    // The daemon list can report the worker before the pending open reply.
    // The roster attaches it under the new name; the clip still waits.
    fixture.lister.setSessions([
        DaemonSessionInfo(activeSessionId: liveID, sessionId: sessionID, hasLiveWorker: true),
    ])
    await vm.refreshNow()
    try #require(await waitUntil { vm.connectionState == .attached })
    #expect(vm.isWaking(new))
    #expect(fixture.sender.recordedSends().isEmpty)
    #expect(fixture.sender.recordedSideQuestions().isEmpty)
    fixture.openGate.openGate()
    await vm.awaitPendingVoiceTranscriptions()

    #expect(vm.selectedKey == new)
    #expect(!vm.isWaking(new))
    #expect(fixture.sender.recordedOpens() == [path])
    #expect(fixture.attacher.recordedAttachedIds() == [liveID])
    #expect(vm.voiceInputError == nil)
    if sideQuestion {
        #expect(fixture.sender.recordedSends().isEmpty)
        #expect(fixture.sender.recordedSideQuestions() == [text])
        #expect(fixture.sender.recordedSideQuestionTargets() == [liveID])
        #expect(await waitUntil { vm.sideQuestions.turns.last?.status == .complete })
        #expect(vm.sideQuestions.turns.map(\.question) == [text])
        #expect(!FileManager.default.fileExists(atPath: recordedAudio.path))
        #expect(vm.voiceClipsByKey[new]?.isEmpty == true)
    } else {
        #expect(fixture.sender.recordedSideQuestions().isEmpty)
        #expect(fixture.sender.recordedSends() == [text])
        #expect(fixture.sender.recordedSendTargets() == [liveID])
        #expect(vm.state.listState(.bots).lastSentAt[new] != nil)
        #expect(vm.state.listState(.bots).lastSentAt[old] == nil)
        let clip = try #require(vm.voiceClipStore.clips(forKey: new, sessionId: sessionID).first)
        #expect(clip.deliveryState == .sent)
        #expect(clip.transcriptionError == nil)
        #expect(FileManager.default.fileExists(atPath: clip.audioURL.path))
    }
}

@Test(arguments: [false, true])
@MainActor private func botRenameWithoutInFlightWakeDoesNotStartOne(pendingDwell: Bool) async throws {
    let fixture = try WakeRekeyFixture(sessions: [])
    defer { fixture.stop() }
    let vm = fixture.vm
    let old = "bot-beta"
    let new = "bot-gamma"
    await vm.refreshNow()
    if pendingDwell {
        vm.select(old)
        try #require(await waitUntil { fixture.time.suspendedTickCount() == 1 })
    }
    try #require(vm.isDwellingWake(old) == pendingDwell)

    await fixture.renameBot()

    #expect(!vm.isWaking(old))
    #expect(!vm.isWaking(new))
    #expect(!vm.isDwellingWake(old))
    #expect(!vm.isDwellingWake(new))
    #expect(await waitUntil { fixture.time.suspendedTickCount() == 0 })
    #expect(fixture.sender.recordedOpens().isEmpty)
    #expect(vm.canSendQuickReply(for: new))
}

@Test @MainActor func sessionsDurableRekeyClearsInFlightWakeUnderNewKey() async throws {
    let old = "woken-session-1"
    let new = "fake-session-notes"
    let path = "/tmp/fake-sessions/fake-session-notes.jsonl"
    let fixture = try WakeRekeyFixture(
        sessions: [DaemonSessionInfo(activeSessionId: old, sessionFile: path)],
        list: .sessions
    )
    defer { fixture.stop() }
    let vm = fixture.vm
    await vm.refreshNow()
    try #require(vm.selectedKey == old)
    try #require(vm.selectedEntry?.isOnline == false)
    vm.currentDraft = "Hello after durable confirmation."

    let wake = Task { await vm.wake(old) }
    try #require(await waitUntil { fixture.sender.recordedOpens() == [path] })
    try #require(vm.isWaking(old))

    // List sees the live worker before the open reply, then confirms its durable ID.
    fixture.lister.setSessions([
        DaemonSessionInfo(activeSessionId: old, hasLiveWorker: true, sessionFile: path),
    ])
    await vm.refreshNow()
    try #require(vm.selectedEntry?.activeSessionId == old)
    try #require(vm.selectedEntry?.durableSessionId == nil)
    try #require(vm.isWaking(old))
    fixture.lister.setSessions([
        DaemonSessionInfo(activeSessionId: old, sessionId: new, hasLiveWorker: true, sessionFile: path),
    ])
    await vm.refreshNow()
    #expect(vm.selectedKey == new)
    #expect(!vm.isWaking(old))
    #expect(vm.isWaking(new))
    #expect(!vm.canSendCurrentDraft)

    fixture.openGate.openGate()
    await wake.value
    #expect(!vm.isWaking(new))
    #expect(vm.wakeError(for: new) == nil)
    #expect(vm.canSendCurrentDraft)
    #expect(vm.canSendQuickReply(for: new))
    #expect(vm.select(key: new, in: .sessions))
    #expect(await waitUntil { vm.connectionState == .attached })
    #expect(vm.conversation.activeSessionId == old)
    #expect(fixture.sender.recordedOpens() == [path])
}

// MARK: - Failure, Retry, reselect

@Test @MainActor func aFailedDwellWakeShowsItsErrorAndRetryWakesAtOnce() async throws {
    let dir = makeTempDir()
    let sender = FakeSender()
    sender.setOpenError(DaemonClient.ClientError.daemonRefusal("create", "session file missing"))
    let clock = MutableClock()
    let gate = GateSleep()
    let vm = makeApp(
        dir: dir,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
            {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
            """#,
        sessions: [
            onlineBot(name: "bot-alpha", sessionId: "fake-session-alpha"),
            offlineBot(name: "bot-gamma", sessionId: "fake-session-gamma"),
        ],
        sender: sender,
        clock: clock,
        gate: gate
    )
    await vm.refreshNow()

    vm.select("bot-alpha")
    vm.select("bot-gamma")
    clock.date = clock.date.addingTimeInterval(WakeCoordinator.dwellDuration)
    gate.openGate()
    let failed = await waitUntil { vm.wakeError(for: "bot-gamma") != nil }
    #expect(failed)

    // The failure does not auto-retry: one open so far, no dwell running.
    #expect(sender.recordedOpens().count == 1)
    #expect(!vm.isDwellingWake("bot-gamma"))
    #expect(!vm.isWaking("bot-gamma"))
    #expect(vm.wakeError(for: "bot-gamma")?.contains("session file missing") == true)
    #expect(vm.recentEntries.first { $0.key == "bot-gamma" }?.isOnline == false)

    // Retry wakes at once (no dwell) and clears the error.
    sender.setOpenError(nil)
    await vm.wake("bot-gamma")
    #expect(sender.recordedOpens().count == 2)
    #expect(vm.wakeError(for: "bot-gamma") == nil)
    let online = await waitUntil {
        vm.recentEntries.first { $0.key == "bot-gamma" }?.isOnline == true
    }
    #expect(online)
}

@Test @MainActor func reselectingARowAfterAFailedDwellWakeDwellsAgain() async throws {
    let dir = makeTempDir()
    let sender = FakeSender()
    sender.setOpenError(DaemonClient.ClientError.daemonRefusal("create", "session file missing"))
    let clock = MutableClock()
    let gate = GateSleep()
    let vm = makeApp(
        dir: dir,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
            {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
            """#,
        sessions: [
            onlineBot(name: "bot-alpha", sessionId: "fake-session-alpha"),
            offlineBot(name: "bot-gamma", sessionId: "fake-session-gamma"),
        ],
        sender: sender,
        clock: clock,
        gate: gate
    )
    await vm.refreshNow()

    // First dwell wakes and fails.
    vm.select("bot-gamma")
    clock.date = clock.date.addingTimeInterval(WakeCoordinator.dwellDuration)
    gate.openGate()
    let failed = await waitUntil { vm.wakeError(for: "bot-gamma") != nil }
    #expect(failed)

    // A roster refresh while the row stays selected must not restart the
    // dwell (no auto-retry).
    await vm.refreshNow()
    #expect(!vm.isDwellingWake("bot-gamma"))
    #expect(sender.recordedOpens().count == 1)

    // Reselecting the row (away and back) starts a fresh dwell, which wakes
    // cleanly once the daemon accepts it.
    vm.select("bot-alpha")
    vm.select("bot-gamma")
    #expect(vm.isDwellingWake("bot-gamma"))
    sender.setOpenError(nil)
    clock.date = clock.date.addingTimeInterval(WakeCoordinator.dwellDuration)
    gate.openGate()
    let woke = await waitUntil { sender.recordedOpens().count == 2 }
    #expect(woke)
    #expect(vm.wakeError(for: "bot-gamma") == nil)
}
