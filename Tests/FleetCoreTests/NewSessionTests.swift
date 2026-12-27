import Foundation
import Testing
@testable import FleetCore

// Issue #27: creating a new root Prime Agent session through the daemon — the
// "+" button in the Sessions sidebar. Covers the config parse/wire shape, the
// DaemonSessionCreator command over a fake Unix-socket daemon (no
// sessionPath, config carries cwd/provider/model), the view-model flow
// (refresh, select, attach, focus request, double-create guard, error path),
// and an end-to-end run over the demo daemon. No real daemon is ever
// contacted.
//
// Issue #36: the create response's ids drive selection and attachment even
// while the roster lags — a provisional Sessions row stands in until the
// roster lists the real one, with no duplicate rows and no second create.

private func makeTempDir(_ prefix: String = "pf-new-session") -> URL {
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

private func waitUntil(
    timeout: TimeInterval = 5,
    _ condition: @MainActor () async -> Bool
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

    func setSnapshot(_ snapshot: DaemonSnapshot, for activeSessionId: String) {
        lock.withLock { snapshots[activeSessionId] = snapshot }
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
        return AttachResult(snapshot: snapshot, handle: FakeHandle(onEvent: onEvent))
    }
}

private final class FakeSender: SessionSender, @unchecked Sendable {
    func send(activeSessionId: String, message: String, mode: SendMode) async throws {}

    func openSavedSession(sessionPath: String) async throws -> String {
        "woken-fake"
    }
}

private actor HeldSender: SessionSender {
    private let gate = AsyncStream<Void>.makeStream()
    private(set) var destination: String?
    let fails: Bool

    init(fails: Bool) {
        self.fails = fails
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        destination = activeSessionId
        for await _ in gate.stream {}
        if fails { throw DaemonClient.ClientError.daemonRefusal("prompt", "fake send error") }
    }

    func openSavedSession(sessionPath: String) async throws -> String { "woken-fake" }

    nonisolated func release() { gate.continuation.finish() }
}

private final class FakeCreator: SessionCreator, @unchecked Sendable {
    struct Call: Equatable, Sendable {
        let cwd: String
        let provider: String?
        let model: String?
    }

    private let lock = NSLock()
    private var calls: [Call] = []
    private var counter = 0
    private var failure: Error?
    private var delayNanos: UInt64 = 0
    private var onCreated: (@Sendable (CreatedSession) -> Void)?
    private var omitSessionId = false
    private var sessionFile: String?

    func setFailure(_ error: Error?) {
        lock.withLock { failure = error }
    }

    /// Simulate a create response without a durable session id, so the
    /// provisional row must be keyed by the live id (#36).
    func setOmitSessionId(_ value: Bool) {
        lock.withLock { omitSessionId = value }
    }

    /// The session file the create response reports (some daemons omit it,
    /// #62).
    func setSessionFile(_ path: String?) {
        lock.withLock { sessionFile = path }
    }

    func setDelay(nanoseconds: UInt64, onCreated: (@Sendable (CreatedSession) -> Void)? = nil) {
        lock.withLock {
            delayNanos = nanoseconds
            self.onCreated = onCreated
        }
    }

    func recordedCalls() -> [Call] {
        lock.withLock { calls }
    }

    func createSession(config: NewSessionConfig) async throws -> CreatedSession {
        let (failure, delay, hook, number, noDurableId, file): (Error?, UInt64, (@Sendable (CreatedSession) -> Void)?, Int, Bool, String?) = lock.withLock {
            calls.append(Call(cwd: config.cwd, provider: config.provider, model: config.model))
            counter += 1
            return (self.failure, delayNanos, onCreated, counter, omitSessionId, sessionFile)
        }
        let created = CreatedSession(
            activeSessionId: "new-live-\(number)",
            sessionId: noDurableId ? nil : "fake-session-new-\(number)",
            sessionFile: file
        )
        hook?(created)
        if delay > 0 {
            try? await Task.sleep(nanoseconds: delay)
        }
        if let failure { throw failure }
        return created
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

private func listRow(
    _ id: String,
    durableId: String? = nil,
    lifecycle: String = "live",
    online: Bool = true,
    lastActivityAt: Date = Date()
) -> DaemonSessionInfo {
    DaemonSessionInfo(
        activeSessionId: id,
        sessionId: durableId ?? id,
        activity: "idle",
        lifecycle: lifecycle,
        hasLiveWorker: online,
        lastActivityAt: lastActivityAt,
        rlmDepth: 0,
        sessionFile: "/tmp/pf-fake-sessions/\(durableId ?? id).jsonl"
    )
}

// MARK: - NewSessionConfig parse and wire shape

@Test func newSessionConfigParsesCwdAndModelSpec() throws {
    // Model spec splits into provider/model; cwd is trimmed.
    let config = try NewSessionConfig(cwd: "  /tmp/some-work  ", modelSpec: " acme/model-x ")
    #expect(config.cwd == "/tmp/some-work")
    #expect(config.provider == "acme")
    #expect(config.model == "model-x")

    // The daemon create `config` object: cwd, interactive execution mode,
    // provider/model only when given.
    #expect(config.wireValue == .object([
        "cwd": .string("/tmp/some-work"),
        "executionMode": .string("interactive"),
        "provider": .string("acme"),
        "model": .string("model-x"),
    ]))

    // Empty model means the daemon/CLI default.
    let defaultModel = try NewSessionConfig(cwd: "/tmp/work", modelSpec: "  ")
    #expect(defaultModel.provider == nil)
    #expect(defaultModel.model == nil)
    #expect(defaultModel.wireValue == .object([
        "cwd": .string("/tmp/work"),
        "executionMode": .string("interactive"),
    ]))

    // A model id containing slashes keeps everything after the first slash.
    let slashed = try NewSessionConfig(cwd: "/tmp/work", modelSpec: "acme/anthropic.claude-opus-5-5")
    #expect(slashed.provider == "acme")
    #expect(slashed.model == "anthropic.claude-opus-5-5")

    // Malformed inputs are rejected before the daemon is contacted.
    #expect(throws: NewSessionConfigError.missingWorkingDirectory) {
        _ = try NewSessionConfig(cwd: "   ", modelSpec: nil)
    }
    #expect(throws: NewSessionConfigError.invalidModelSpec("model-x")) {
        _ = try NewSessionConfig(cwd: "/tmp/work", modelSpec: "model-x")
    }
    #expect(throws: NewSessionConfigError.invalidModelSpec("acme/")) {
        _ = try NewSessionConfig(cwd: "/tmp/work", modelSpec: "acme/")
    }
}

@Test func createCommandOmitsSessionPathAndCarriesConfig() throws {
    let config = try NewSessionConfig(cwd: "/tmp/work", modelSpec: "acme/model-x")
    let command = DaemonCommand.create(sessionPath: nil, config: config.wireValue)
    #expect(command.type == "create")
    let json = command.json
    #expect(json["sessionPath"] == nil)
    #expect(json["config"] == config.wireValue)
}

@Test func createdSessionParsesDaemonResponseData() {
    let created = CreatedSession(data: .object([
        "activeSessionId": .string("live-1"),
        "sessionId": .string("durable-1"),
        "sessionFile": .string("/tmp/pf-fake-sessions/durable-1.jsonl"),
    ]))
    #expect(created?.activeSessionId == "live-1")
    #expect(created?.sessionId == "durable-1")
    #expect(created?.sessionFile == "/tmp/pf-fake-sessions/durable-1.jsonl")

    // Legacy/alternate id field, no extras.
    #expect(CreatedSession(data: .object(["id": .string("live-2")]))?.activeSessionId == "live-2")
    // No id at all is a protocol error the creator reports.
    #expect(CreatedSession(data: .object([:])) == nil)
}

// MARK: - DaemonSessionCreator over the fake Unix-socket daemon

@Test func daemonSessionCreatorSendsCreateWithoutSessionPath() async throws {
    let server = try DemoDaemonServer(enablePeriodicDemoEvents: false)
    defer { server.stop() }

    let creator = DaemonSessionCreator(socketPath: server.socketPath)
    let config = try NewSessionConfig(cwd: "/tmp/pf-demo-work", modelSpec: "acme/model-x")
    let created = try await creator.createSession(config: config)

    #expect(created.activeSessionId == "new-session-1")
    #expect(created.sessionId == "fake-session-new-1")

    // The daemon saw a create with no sessionPath and the chosen cwd/model.
    #expect(server.recordedNewSessionConfigs() == [config.wireValue])
    // A new session is not a wake: no sessionPath was recorded.
    #expect(server.recordedCreates().isEmpty)

    // The new session appears in the daemon's list as an online root session.
    let lister = DaemonSessionLister(socketPath: server.socketPath)
    let rows = try await lister.listSessions()
    let row = rows.first { $0.activeSessionId == "new-session-1" }
    #expect(row?.sessionId == "fake-session-new-1")
    #expect(row?.hasLiveWorker == true)
    #expect(row?.lifecycle == "draft")

    // A second create starts another session.
    let second = try await creator.createSession(config: config)
    #expect(second.activeSessionId == "new-session-2")
    #expect(second.sessionId == "fake-session-new-2")

    // A daemon refusal propagates as an error, nothing is created.
    server.setCreateFailure("simulated create refusal")
    do {
        _ = try await creator.createSession(config: config)
        Issue.record("expected create to fail")
    } catch let DaemonClient.ClientError.daemonRefusal(command, reason) {
        #expect(command == "create")
        #expect(reason == "simulated create refusal")
    }
    #expect(server.recordedNewSessionConfigs().count == 3)
}

// MARK: - FleetViewModel create flow (in-memory fakes)

@MainActor
private func makeViewModel(
    dir: URL,
    lister: FakeLister,
    attacher: FakeAttacher,
    creator: FakeCreator,
    sender: any SessionSender = FakeSender()
) -> FleetViewModel {
    FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(
            fleetFile: writeFleetJSON(dir, botsJSON: #"""
                {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"}
                """#),
            lister: lister
        ),
        attacher: attacher,
        sender: sender,
        creator: creator
    )
}

@Test @MainActor func createSessionSelectsAndAttachesTheNewSession() async throws {
    let dir = makeTempDir()
    let existingSession = listRow("research-live", durableId: "fake-session-research")
    let lister = FakeLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true
        ),
        existingSession,
    ])
    let attacher = FakeAttacher(snapshots: ["new-live-1": fakeSnapshot(sessionId: "new-live-1")])
    let creator = FakeCreator()

    // When the daemon accepts the create, the roster starts listing the new
    // session (as the real daemon does immediately).
    creator.setDelay(nanoseconds: 0) { created in
        lister.setSessions([
            DaemonSessionInfo(
                activeSessionId: "live-alpha",
                sessionId: "fake-session-alpha",
                activity: "idle",
                hasLiveWorker: true
            ),
            existingSession,
            listRow(created.activeSessionId, durableId: created.sessionId, lifecycle: "draft"),
        ])
    }

    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, creator: creator)
    await vm.refreshNow()
    #expect(vm.visibleList == .bots)

    let ok = await vm.createSession(cwd: "/tmp/pf-demo-work", modelSpec: "acme/model-x")
    #expect(ok)

    // The creator got the chosen cwd and model.
    #expect(creator.recordedCalls() == [
        FakeCreator.Call(cwd: "/tmp/pf-demo-work", provider: "acme", model: "model-x"),
    ])

    // The app switched to Sessions, selected the new session and attached.
    #expect(vm.visibleList == .sessions)
    #expect(vm.selectedKey == "fake-session-new-1")
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)
    #expect(attacher.recordedAttachedIds().contains("new-live-1"))
    #expect(vm.selectedEntry?.isOnline == true)

    // The input bar is asked to take focus.
    #expect(vm.inputFocusRequestID == 1)

    // Nothing lingers: not creating, no error.
    #expect(!vm.isCreatingSession)
    #expect(vm.createSessionError == nil)

    // The sheet state is clean for the next create.
    let again = await vm.createSession(cwd: "/tmp/pf-demo-work", modelSpec: nil)
    #expect(again)
    #expect(vm.selectedKey == "fake-session-new-2")
    #expect(creator.recordedCalls().count == 2)
}

@Test @MainActor func createSessionFromBotsListSwitchesToSessionsAndFocuses() async throws {
    let dir = makeTempDir()
    let existingSession = listRow("research-live", durableId: "fake-session-research")
    let lister = FakeLister(sessions: [existingSession])
    let attacher = FakeAttacher(snapshots: ["new-live-1": fakeSnapshot(sessionId: "new-live-1")])
    let creator = FakeCreator()
    creator.setDelay(nanoseconds: 0) { created in
        lister.setSessions([
            existingSession,
            listRow(created.activeSessionId, durableId: created.sessionId, lifecycle: "draft"),
        ])
    }

    // The "+" button is always in the sidebar header (#103): the
    // options-sheet create also starts from the Bots list.
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, creator: creator)
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    #expect(vm.visibleList == .bots)
    #expect(vm.inputFocusRequestID == 0)

    let ok = await vm.createSession(cwd: "/tmp/pf-demo-work", modelSpec: "acme/model-x")
    #expect(ok)

    // Same flow as a create started on Sessions: switch to Sessions, select
    // the new session, attach it, focus the input bar, no leftover state.
    #expect(vm.visibleList == .sessions)
    #expect(vm.selectedKey == "fake-session-new-1")
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)
    #expect(attacher.recordedAttachedIds().contains("new-live-1"))
    #expect(vm.inputFocusRequestID == 1)
    #expect(!vm.isCreatingSession)
    #expect(vm.createSessionError == nil)
}

@Test @MainActor func reissuePendingInputFocusIsANoOpWithNothingPending() {
    let dir = makeTempDir()
    let lister = FakeLister(sessions: [])
    let attacher = FakeAttacher()
    let creator = FakeCreator()
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, creator: creator)

    vm.reissuePendingInputFocus()
    #expect(vm.inputFocusRequestID == 0)

    vm.requestInputFocus()
    #expect(vm.consumeInputFocusRequest(1))
    #expect(vm.pendingInputFocusRequestID == nil)
    vm.reissuePendingInputFocus()
    #expect(vm.inputFocusRequestID == 1)
}

@Test @MainActor func reissuedPendingFocusTokenIsConsumableExactlyOnce() async throws {
    let dir = makeTempDir()
    let lister = FakeLister(sessions: [])
    let attacher = FakeAttacher(snapshots: ["new-live-1": fakeSnapshot(sessionId: "new-live-1")])
    let creator = FakeCreator()
    creator.setDelay(nanoseconds: 0) { created in
        lister.setSessions([
            listRow(created.activeSessionId, durableId: created.sessionId, lifecycle: "draft"),
        ])
    }

    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, creator: creator)
    await vm.refreshNow()

    let ok = await vm.createSession(cwd: "/tmp/pf-demo-work", modelSpec: "acme/model-x")
    #expect(ok)
    #expect(vm.inputFocusRequestID == 1)
    #expect(vm.pendingInputFocusRequestID == 1)

    vm.reissuePendingInputFocus()
    #expect(vm.inputFocusRequestID == 2)
    #expect(vm.pendingInputFocusRequestID == 2)
    #expect(vm.consumeInputFocusRequest(2) == true)
    #expect(vm.consumeInputFocusRequest(2) == false)
    #expect(vm.pendingInputFocusRequestID == nil)

    vm.reissuePendingInputFocus()
    #expect(vm.inputFocusRequestID == 2)
}

@Test @MainActor func createSessionIgnoresDoubleSubmitAndCreatesOnce() async throws {
    let dir = makeTempDir()
    let lister = FakeLister(sessions: [])
    let attacher = FakeAttacher(snapshots: ["new-live-1": fakeSnapshot(sessionId: "new-live-1")])
    let creator = FakeCreator()
    creator.setDelay(nanoseconds: 150_000_000) { created in
        lister.setSessions([
            listRow(created.activeSessionId, durableId: created.sessionId, lifecycle: "draft"),
        ])
    }

    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, creator: creator)
    await vm.refreshNow()

    // A slow first create; a second submit while it is in flight is ignored.
    let first = Task { await vm.createSession(cwd: "/tmp/pf-demo-work", modelSpec: nil) }
    let sawCreating = await waitUntil { vm.isCreatingSession }
    #expect(sawCreating)
    let second = await vm.createSession(cwd: "/tmp/pf-demo-work", modelSpec: nil)
    #expect(second == false)

    #expect(await first.value == true)
    #expect(creator.recordedCalls().count == 1)
    #expect(!vm.isCreatingSession)
    #expect(vm.createSessionError == nil)
}

// MARK: - New Session shortcut key logic (issue #49, #62)

@Test func newSessionKeyLogicMatchesExactModifiersOnly() {
    let n = NewSessionKeyLogic.nKeyCode

    // Cmd+N quick-creates; Cmd+Shift+N opens the sheet.
    #expect(NewSessionKeyLogic.action(
        charactersIgnoringModifiers: "n",
        commandPressed: true, shiftPressed: false, optionPressed: false,
        controlPressed: false, isRepeat: false
    ) == .quickCreate)
    #expect(NewSessionKeyLogic.action(
        charactersIgnoringModifiers: "N",
        commandPressed: true, shiftPressed: true, optionPressed: false,
        controlPressed: false, isRepeat: false
    ) == .presentOptions)
    // Any extra modifier is not a New Session shortcut: left to AppKit.
    #expect(NewSessionKeyLogic.action(
        charactersIgnoringModifiers: "n",
        commandPressed: true, shiftPressed: false, optionPressed: true,
        controlPressed: false, isRepeat: false
    ) == .none)
    #expect(NewSessionKeyLogic.action(
        charactersIgnoringModifiers: "n",
        commandPressed: true, shiftPressed: false, optionPressed: false,
        controlPressed: true, isRepeat: false
    ) == .none)
    #expect(NewSessionKeyLogic.action(
        charactersIgnoringModifiers: "n",
        commandPressed: true, shiftPressed: true, optionPressed: true,
        controlPressed: false, isRepeat: false
    ) == .none)

    // No modifiers, Shift only, or another key: not ours.
    #expect(NewSessionKeyLogic.action(
        charactersIgnoringModifiers: "n",
        commandPressed: false, shiftPressed: false, optionPressed: false,
        controlPressed: false, isRepeat: false
    ) == .none)
    #expect(NewSessionKeyLogic.action(
        charactersIgnoringModifiers: "n",
        commandPressed: false, shiftPressed: true, optionPressed: false,
        controlPressed: false, isRepeat: false
    ) == .none)
    #expect(NewSessionKeyLogic.action(
        charactersIgnoringModifiers: "m",
        commandPressed: true, shiftPressed: false, optionPressed: false,
        controlPressed: false, isRepeat: false
    ) == .none)

    // Key repeats never trigger a second create.
    #expect(NewSessionKeyLogic.action(
        charactersIgnoringModifiers: "n",
        commandPressed: true, shiftPressed: false, optionPressed: false,
        controlPressed: false, isRepeat: true
    ) == .none)

    // The monitor is the single owner of the N+Command keys: EVERY such
    // event is swallowed (repeats included), because AppKit's menu
    // key-equivalent matching ignores Option and would fire the Cmd+N menu
    // item for them. Matching is by characters (the logical key), so it also
    // works on non-QWERTY layouts where the N key sits on another physical
    // key code (#62).
    #expect(NewSessionKeyLogic.shouldSwallow(
        keyCode: n, commandPressed: true, charactersIgnoringModifiers: "n"
    ))
    #expect(NewSessionKeyLogic.shouldSwallow(
        keyCode: 40, commandPressed: true, charactersIgnoringModifiers: "n"
    ))
    #expect(!NewSessionKeyLogic.shouldSwallow(
        keyCode: n, commandPressed: false, charactersIgnoringModifiers: "n"
    ))
    #expect(!NewSessionKeyLogic.shouldSwallow(
        keyCode: 46, commandPressed: true, charactersIgnoringModifiers: "m"
    ))
    // Non-QWERTY layouts: the physical key 45 types another letter — Cmd plus
    // that key is not ours and must pass through untouched (#62).
    #expect(!NewSessionKeyLogic.shouldSwallow(
        keyCode: n, commandPressed: true, charactersIgnoringModifiers: "k"
    ))
    // Without characters (rare) the ANSI code is the conservative fallback.
    #expect(NewSessionKeyLogic.shouldSwallow(
        keyCode: n, commandPressed: true, charactersIgnoringModifiers: nil
    ))
    #expect(!NewSessionKeyLogic.shouldSwallow(
        keyCode: 46, commandPressed: true, charactersIgnoringModifiers: nil
    ))
}

@Test func newSessionKeyLogicSwallowsEveryCommandNCombination() {
    // All five modifier combinations on the N key with Command held are
    // claimed by the monitor, whatever `action` decides for them.
    // `charactersIgnoringModifiers` ignores Option/Control, so the logical N
    // reports "n" in every combination (#62).
    let n = NewSessionKeyLogic.nKeyCode
    let combos: [(
        shift: Bool, option: Bool, control: Bool, characters: String,
        action: NewSessionKeyAction, swallow: Bool
    )] = [
        // Cmd: quick create, swallowed and handled.
        (false, false, false, "n", .quickCreate, true),
        // Cmd+Shift: options sheet, swallowed and handled (Shift uppercases).
        (true, false, false, "N", .presentOptions, true),
        // Cmd+Option / Cmd+Ctrl / Cmd+Shift+Option: not shortcuts, but still
        // swallowed so the lenient menu matching cannot fire the Cmd+N item.
        (false, true, false, "n", .none, true),
        (false, false, true, "n", .none, true),
        (true, true, false, "N", .none, true),
    ]
    for combo in combos {
        let action = NewSessionKeyLogic.action(
            charactersIgnoringModifiers: combo.characters,
            commandPressed: true, shiftPressed: combo.shift,
            optionPressed: combo.option, controlPressed: combo.control,
            isRepeat: false
        )
        #expect(action == combo.action)
        #expect(
            NewSessionKeyLogic.shouldSwallow(
                keyCode: n,
                commandPressed: true,
                charactersIgnoringModifiers: combo.characters
            ) == combo.swallow
        )
    }

    // A key repeat of Cmd+N is swallowed too (single owner) but triggers
    // nothing — holding the shortcut never creates a second session.
    #expect(NewSessionKeyLogic.shouldSwallow(
        keyCode: n, commandPressed: true, charactersIgnoringModifiers: "n"
    ))
    #expect(NewSessionKeyLogic.action(
        charactersIgnoringModifiers: "n",
        commandPressed: true, shiftPressed: false, optionPressed: false,
        controlPressed: false, isRepeat: true
    ) == .none)
}

// MARK: - Quick create: "+" / Cmd+N without the sheet (issue #49)

@Test @MainActor func quickCreateUsesHomeCwdAndDefaultModel() async throws {
    let dir = makeTempDir()
    let existingSession = listRow("research-live", durableId: "fake-session-research")
    let lister = FakeLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true
        ),
        existingSession,
    ])
    let attacher = FakeAttacher(snapshots: ["new-live-1": fakeSnapshot(sessionId: "new-live-1")])
    let creator = FakeCreator()
    creator.setDelay(nanoseconds: 0) { created in
        lister.setSessions([
            DaemonSessionInfo(
                activeSessionId: "live-alpha",
                sessionId: "fake-session-alpha",
                activity: "idle",
                hasLiveWorker: true
            ),
            existingSession,
            listRow(created.activeSessionId, durableId: created.sessionId, lifecycle: "draft"),
        ])
    }

    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, creator: creator)
    await vm.refreshNow()
    // The quick path also works from the Bots list: it switches to Sessions.
    vm.setVisibleList(.bots)

    let ok = await vm.quickCreateSession()
    #expect(ok == .created)

    // One create with the home cwd and no model (daemon/CLI default).
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    #expect(creator.recordedCalls() == [FakeCreator.Call(cwd: home, provider: nil, model: nil)])

    // Selected, attached, focused — same flow as a sheet create.
    #expect(vm.visibleList == .sessions)
    #expect(vm.selectedKey == "fake-session-new-1")
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)
    #expect(attacher.recordedAttachedIds().contains("new-live-1"))
    #expect(vm.inputFocusRequestID == 1)
    #expect(!vm.isCreatingSession)
    #expect(vm.createSessionError == nil)
}

@Test @MainActor func quickCreateIgnoresSecondTriggerWhileCreating() async throws {
    let dir = makeTempDir()
    let lister = FakeLister(sessions: [])
    let attacher = FakeAttacher(snapshots: ["new-live-1": fakeSnapshot(sessionId: "new-live-1")])
    let creator = FakeCreator()
    creator.setDelay(nanoseconds: 150_000_000) { created in
        lister.setSessions([
            listRow(created.activeSessionId, durableId: created.sessionId, lifecycle: "draft"),
        ])
    }

    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, creator: creator)
    await vm.refreshNow()

    // A second trigger while the first create is in flight is ignored: one
    // create, no error, the UI keeps its first selection. The outcome is
    // `inFlight`, not `failed` — only a refusal may pop the options sheet.
    let first = Task { await vm.quickCreateSession() }
    let sawCreating = await waitUntil { vm.isCreatingSession }
    #expect(sawCreating)
    let second = await vm.quickCreateSession()
    #expect(second == .inFlight)
    #expect(second != .failed)

    #expect(await first.value == .created)
    #expect(creator.recordedCalls().count == 1)
    #expect(vm.selectedKey == "fake-session-new-1")
    #expect(!vm.isCreatingSession)
    #expect(vm.createSessionError == nil)
}

@Test @MainActor func quickCreateFailureSurfacesErrorForTheSheet() async throws {
    let dir = makeTempDir()
    let lister = FakeLister(sessions: [
        listRow("research-live", durableId: "fake-session-research"),
    ])
    let attacher = FakeAttacher()
    let creator = FakeCreator()
    creator.setFailure(DaemonClient.ClientError.daemonRefusal("create", "daemon busy"))

    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, creator: creator)
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    vm.select("fake-session-research")

    // A failed quick create reports the error (the UI opens the sheet with
    // it) and changes nothing: no selection jump, no attach, no focus request.
    let ok = await vm.quickCreateSession()
    #expect(ok == .failed)
    #expect(vm.createSessionError?.contains("daemon busy") == true)
    #expect(!vm.isCreatingSession)
    #expect(vm.visibleList == .sessions)
    #expect(vm.selectedKey == "fake-session-research")
    #expect(vm.inputFocusRequestID == 0)

    // And a later quick create succeeds from the same state.
    creator.setFailure(nil)
    creator.setDelay(nanoseconds: 0) { created in
        lister.setSessions([
            listRow("research-live", durableId: "fake-session-research"),
            listRow(created.activeSessionId, durableId: created.sessionId, lifecycle: "draft"),
        ])
    }
    let again = await vm.quickCreateSession()
    #expect(again == .created)
    // The refused attempt already consumed the fake's first id, so the
    // successful retry is the second create.
    #expect(vm.selectedKey == "fake-session-new-2")
    #expect(vm.createSessionError == nil)
}

// MARK: - Roster lag after create (issue #36)

@Test @MainActor func createSessionWithLaggingRosterUsesProvisionalRowAndMergesOnce() async throws {
    let dir = makeTempDir()
    let existingSession = listRow("research-live", durableId: "fake-session-research")
    let baseSessions = [
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true
        ),
        existingSession,
    ]
    // The roster lags: the daemon accepted the create, but its `list` omits
    // the new session for a while (the fake lister is never updated by the
    // create itself).
    let lister = FakeLister(sessions: baseSessions)
    let attacher = FakeAttacher(snapshots: ["new-live-1": fakeSnapshot(sessionId: "new-live-1")])
    let creator = FakeCreator()

    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, creator: creator)
    await vm.refreshNow()
    vm.setVisibleList(.sessions)

    let ok = await vm.createSession(cwd: "/tmp/pf-demo-work", modelSpec: nil)
    #expect(ok)

    // Exactly one create; the sheet closes (no error, not creating anymore).
    #expect(creator.recordedCalls().count == 1)
    #expect(vm.createSessionError == nil)
    #expect(!vm.isCreatingSession)

    // Selected and attached through the provisional row, driven by the ids
    // from the create response rather than the roster.
    #expect(vm.selectedKey == "fake-session-new-1")
    // The view model cancels the previously selected row's attach, but the
    // cancelled call can still record after the new session's attach (the
    // two calls race on the concurrent executor; the stale result is
    // discarded by attach generation). So wait for the new session's attach
    // and assert on it, not on the recording order.
    let attached = await waitUntil {
        vm.connectionState == .attached && attacher.recordedAttachedIds().contains("new-live-1")
    }
    #expect(attached)
    // Exactly one attach for the new session (earlier ids are the rows the
    // test selected before creating).
    #expect(attacher.recordedAttachedIds().filter { $0.hasPrefix("new-live-") } == ["new-live-1"])
    let row = vm.recentEntries.first { $0.key == "fake-session-new-1" }
    #expect(row != nil)
    #expect(row?.isOnline == true)
    #expect(row?.activeSessionId == "new-live-1")
    #expect(vm.inputFocusRequestID == 1)

    // Further refreshes still omit the session: the provisional row survives
    // (one row, still selected, still attached) instead of disappearing.
    await vm.refreshNow()
    #expect(vm.recentEntries.map(\.key).filter { $0 == "fake-session-new-1" }.count == 1)
    #expect(vm.selectedKey == "fake-session-new-1")
    #expect(vm.connectionState == .attached)

    // Once the roster lists the real session it merges in place: exactly one
    // row, the real row's data, same selection, still attached.
    lister.setSessions(baseSessions + [
        listRow("new-live-1", durableId: "fake-session-new-1", lifecycle: "draft"),
    ])
    await vm.refreshNow()
    #expect(vm.recentEntries.map(\.key).filter { $0 == "fake-session-new-1" }.count == 1)
    #expect(vm.selectedKey == "fake-session-new-1")
    #expect(vm.selectedEntry?.activeSessionId == "new-live-1")
    // The real row carries the daemon-listed session file; the provisional
    // row had none.
    #expect(vm.selectedEntry?.savedSessionPath != nil)
    #expect(vm.connectionState == .attached)
    // The merge re-attached nothing: still the one attach of the new session.
    #expect(attacher.recordedAttachedIds().filter { $0.hasPrefix("new-live-") } == ["new-live-1"])
}

@Test @MainActor func createSessionWithoutSessionIdMigratesToRealRowKey() async throws {
    let dir = makeTempDir()
    let lister = FakeLister(sessions: [])
    let attacher = FakeAttacher(snapshots: ["new-live-1": fakeSnapshot(sessionId: "new-live-1")])
    let creator = FakeCreator()
    // A create response with no durable session id: the provisional row is
    // keyed by the live id.
    creator.setOmitSessionId(true)

    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, creator: creator)
    await vm.refreshNow()

    let ok = await vm.createSession(cwd: "/tmp/pf-demo-work", modelSpec: nil)
    #expect(ok)
    #expect(vm.selectedKey == "new-live-1")
    #expect(vm.selectedEntry?.durableSessionId == nil)
    #expect(TurnLatencyTracer.SendMetadata.from(entry: try #require(vm.selectedEntry)).sessionId == nil)
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)
    #expect(attacher.recordedAttachedIds() == ["new-live-1"])
    #expect(vm.recentEntries.map(\.key) == ["new-live-1"])

    // The roster finally lists the session under its durable id.
    lister.setSessions([listRow("new-live-1", durableId: "fake-session-new-1", lifecycle: "draft")])
    await vm.refreshNow()

    // One row keyed by the durable id — no duplicate — and the selection
    // migrated to it; the session re-attaches through the same live id.
    #expect(vm.recentEntries.map(\.key) == ["fake-session-new-1"])
    #expect(vm.selectedKey == "fake-session-new-1")
    #expect(vm.selectedEntry?.durableSessionId == "fake-session-new-1")
    #expect(TurnLatencyTracer.SendMetadata.from(entry: try #require(vm.selectedEntry)).sessionId == "fake-session-new-1")
    let attachedAgain = await waitUntil { vm.connectionState == .attached }
    #expect(attachedAgain)
    #expect(attacher.recordedAttachedIds() == ["new-live-1", "new-live-1"])
    #expect(attacher.recordedAttachedIds().filter { $0 != "new-live-1" }.isEmpty)

    // And a second create still works from the clean state.
    let again = await vm.createSession(cwd: "/tmp/pf-demo-work", modelSpec: nil)
    #expect(again)
    #expect(creator.recordedCalls().count == 2)
}

private enum FirstRosterListing: CaseIterable {
    case durable
    case liveOnlyAfterCreate
    case liveOnlyAtCreate
}

@Test(arguments: [false, true], FirstRosterListing.allCases)
@MainActor private func sendFinishesOnConfirmedSessionAfterProvisionalRekey(
    fails: Bool, firstListing: FirstRosterListing
) async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let liveID = "new-live-1"
    let durableID = "fake-session-new-1"
    let text = "Send to the new session."
    let liveOnly = DaemonSessionInfo(
        activeSessionId: liveID, sessionId: nil, name: "Live-only roster row", hasLiveWorker: true
    )
    let lister = FakeLister(sessions: firstListing == .liveOnlyAtCreate ? [liveOnly] : [])
    let attacher = FakeAttacher(snapshots: [liveID: fakeSnapshot(sessionId: liveID)])
    let creator = FakeCreator()
    creator.setOmitSessionId(true)
    let sender = HeldSender(fails: fails)
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, creator: creator, sender: sender)
    defer {
        sender.release()
        vm.stop()
    }

    try #require(await vm.createSession(cwd: "/tmp/pf-demo-work", modelSpec: nil))
    try #require(await waitUntil { vm.connectionState == .attached })
    vm.currentDraft = "  \(text)  "
    let send = Task { await vm.sendMessage() }
    try #require(await waitUntil { await sender.destination != nil })
    #expect(vm.isSending(liveID))
    let pending = try #require(vm.pendingMessages(for: liveID).first)

    if firstListing != .durable {
        // The daemon lists the online row without a durable ID before it
        // publishes that ID. At create time this can bypass the overlay entirely.
        lister.setSessions([liveOnly])
        await vm.refreshNow()
        #expect(vm.recentEntries.map(\.key) == [liveID])
        #expect(vm.selectedEntry?.displayName == "Live-only roster row")
        #expect(vm.selectedEntry?.durableSessionId == nil)
        #expect(vm.isSending(liveID))
        #expect(vm.pendingMessages(for: liveID).map(\.id) == [pending.id])
    }

    func showEcho(on key: String) async throws {
        attacher.setSnapshot(fakeSnapshot(sessionId: liveID, messages: [
            .object(["role": .string("user"), "content": .string("\(text)")]),
        ]), for: liveID)
        vm.retryAttach()
        try #require(await waitUntil { vm.pendingMessages(for: key).isEmpty })
        #expect(vm.isSending(key))
    }

    // Exercise an echo both before and after migration. The in-flight
    // guard cannot depend on the already-reconciled bubble.
    let echoBeforeRekey = !fails && firstListing == .liveOnlyAtCreate
    if echoBeforeRekey { try await showEcho(on: liveID) }

    // Do not let newer roster activity reconcile the migrated bubble.
    lister.setSessions([
        listRow(liveID, durableId: durableID, lastActivityAt: pending.sentAt),
    ])
    await vm.refreshNow()
    #expect(vm.recentEntries.map(\.key) == [durableID])
    #expect(vm.selectedKey == durableID)
    #expect(vm.selectedEntry?.durableSessionId == durableID)
    #expect(!vm.isSending(liveID))
    #expect(vm.isSending(durableID))
    #expect(vm.pendingMessages(for: durableID).map(\.id) == (echoBeforeRekey ? [] : [pending.id]))

    if !fails && !echoBeforeRekey { try await showEcho(on: durableID) }

    sender.release()
    await send.value
    #expect(await sender.destination == liveID)
    #expect(!vm.isSending(durableID))
    #expect(vm.pendingMessages(for: liveID).isEmpty)
    #expect(vm.pendingMessages(for: durableID).isEmpty)
    #expect(vm.draft(for: liveID).isEmpty)
    #expect(vm.sendError(for: liveID) == nil)
    #expect(vm.state.sessionsList.lastSentAt[liveID] == nil)
    if fails {
        #expect(vm.currentDraft == "  \(text)  ")
        #expect(vm.currentSendError?.contains("fake send error") == true)
        #expect(vm.state.sessionsList.lastSentAt[durableID] == nil)
    } else {
        #expect(vm.currentDraft.isEmpty)
        #expect(vm.currentSendError == nil)
        #expect(vm.state.sessionsList.lastSentAt[durableID] != nil)
    }
}

@Test(arguments: [false, true])
@MainActor func inFlightSendDoesNotUpdateRebornBot(fails: Bool) async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let bot = "bot-alpha"
    let oldID = "fake-session-alpha"
    let newID = "fake-session-alpha-next"
    let lister = FakeLister(sessions: [listRow(oldID)])
    let attacher = FakeAttacher(snapshots: [
        oldID: fakeSnapshot(sessionId: oldID),
        newID: fakeSnapshot(sessionId: newID),
    ])
    let sender = HeldSender(fails: fails)
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, creator: FakeCreator(), sender: sender)
    defer {
        sender.release()
        vm.stop()
    }

    await vm.refreshNow()
    try #require(vm.selectedKey == bot)
    vm.currentDraft = "Send to the original bot."
    let send = Task { await vm.sendMessage() }
    try #require(await waitUntil { await sender.destination == oldID })
    #expect(vm.currentPendingMessages.count == 1)

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha-next", "status": "active",
         "previousSessionIds": ["fake-session-alpha"]}
        """#)
    lister.setSessions([listRow(newID)])
    await vm.refreshNow()
    #expect(vm.selectedEntry?.sessionId == newID)
    #expect(vm.currentPendingMessages.isEmpty)

    sender.release()
    await send.value
    #expect(!vm.isSending(bot))
    #expect(vm.currentDraft.isEmpty)
    #expect(vm.currentSendError == nil)
    #expect(vm.currentPendingMessages.isEmpty)
    #expect(vm.state.lastSentAt[bot] == nil)
}

/// An injectable clock for `FleetViewModel(now:)` in the #62 tests below.
private final class MutableClock: @unchecked Sendable {
    var date = Date(timeIntervalSince1970: 1_769_990_400)
}

@Test @MainActor func createWithoutSessionIdMergesOfflineFirstListingBySessionFile() async throws {
    let dir = makeTempDir()
    let existingSession = listRow("research-live", durableId: "fake-session-research")
    let baseSessions = [
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true
        ),
        existingSession,
    ]
    let lister = FakeLister(sessions: baseSessions)
    let attacher = FakeAttacher(snapshots: ["new-live-1": fakeSnapshot(sessionId: "new-live-1")])
    let creator = FakeCreator()
    // No durable session id, but the create response carries the session
    // file: the provisional row is keyed by the live id (#36).
    creator.setOmitSessionId(true)
    creator.setSessionFile("/tmp/pf-fake-sessions/new-1.jsonl")

    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, creator: creator)
    await vm.refreshNow()
    vm.setVisibleList(.sessions)

    let ok = await vm.createSession(cwd: "/tmp/pf-demo-work", modelSpec: nil)
    #expect(ok)
    #expect(vm.selectedKey == "new-live-1")

    // The roster's first listing of the new session is OFFLINE (a draft with
    // no live worker), so neither the key nor the live id can match it — the
    // session file does (#62).
    lister.setSessions(baseSessions + [
        DaemonSessionInfo(
            activeSessionId: "new-live-1",
            sessionId: "fake-session-new-1",
            lifecycle: "draft",
            hasLiveWorker: false,
            sessionFile: "/tmp/pf-fake-sessions/new-1.jsonl"
        ),
    ])
    await vm.refreshNow()

    // Exactly one row for the new session, keyed by the durable id; no
    // duplicate provisional row, and the selection migrated.
    let keys = vm.recentEntries.map(\.key)
    #expect(keys.filter { $0 == "fake-session-new-1" }.count == 1)
    #expect(!keys.contains("new-live-1"))
    #expect(keys.contains("fake-session-research"))
    #expect(vm.selectedKey == "fake-session-new-1")
    #expect(vm.selectedEntry?.savedSessionPath == "/tmp/pf-fake-sessions/new-1.jsonl")
}

@Test @MainActor func provisionalRowThatNeverAppearsExpiresAfterTheLifetime() async throws {
    let dir = makeTempDir()
    let existingSession = listRow("research-live", durableId: "fake-session-research")
    let baseSessions = [
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true
        ),
        existingSession,
    ]
    // The roster never lists the new session (lagging forever).
    let lister = FakeLister(sessions: baseSessions)
    let attacher = FakeAttacher(snapshots: ["new-live-1": fakeSnapshot(sessionId: "new-live-1")])
    let creator = FakeCreator()
    let clock = MutableClock()

    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(
            fleetFile: writeFleetJSON(dir, botsJSON: #"""
                {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"}
                """#),
            lister: lister
        ),
        attacher: attacher,
        sender: FakeSender(),
        creator: creator,
        now: { clock.date }
    )
    await vm.refreshNow()
    vm.setVisibleList(.sessions)

    let ok = await vm.createSession(cwd: "/tmp/pf-demo-work", modelSpec: nil)
    #expect(ok)
    #expect(vm.recentEntries.map(\.key).contains("fake-session-new-1"))
    #expect(vm.selectedKey == "fake-session-new-1")

    // Well past the old 5 s bridge: the provisional row still stands in.
    clock.date = clock.date.addingTimeInterval(10)
    await vm.refreshNow()
    #expect(vm.recentEntries.map(\.key).contains("fake-session-new-1"))
    #expect(vm.selectedKey == "fake-session-new-1")

    // Past the provisional lifetime the phantom row is dropped and the
    // selection falls back to a real row (#62).
    clock.date = clock.date.addingTimeInterval(31)
    await vm.refreshNow()
    #expect(!vm.recentEntries.map(\.key).contains("fake-session-new-1"))
    #expect(vm.selectedKey == "fake-session-research")
}

@Test @MainActor func provisionalRowRetiresWhenSessionIsFirstListedAsABot() async throws {
    let dir = makeTempDir()
    let lister = FakeLister(sessions: [])
    let attacher = FakeAttacher(snapshots: ["new-live-1": fakeSnapshot(sessionId: "new-live-1")])
    let creator = FakeCreator()

    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, creator: creator)
    await vm.refreshNow()
    try #require(await vm.createSession(cwd: "/tmp/pf-demo-work", modelSpec: nil))
    // The roster lags: a provisional Sessions row stands in (#36).
    try #require(vm.recentEntries.map(\.key) == ["fake-session-new-1"])

    // The plain session becomes a bot: fleet.json gains its entry and the
    // roster lists the session, so it appears only as a bot row.
    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-session-new-1", "status": "active"}
        """#)
    lister.setSessions([listRow("new-live-1", durableId: "fake-session-new-1", lifecycle: "draft")])
    await vm.refreshNow()

    // The provisional Sessions row retired instead of being resurrected by
    // the provisional merge; the session lives only as a bot (#413).
    #expect(vm.recentEntries.isEmpty)
    #expect(vm.activeBots.map(\.key).contains("bot-beta"))
    #expect(vm.activeBots.first { $0.key == "bot-beta" }?.activeSessionId == "new-live-1")
}

@Test @MainActor func createSessionFailureShowsErrorAndChangesNothing() async throws {
    let dir = makeTempDir()
    let lister = FakeLister(sessions: [
        listRow("research-live", durableId: "fake-session-research"),
    ])
    let attacher = FakeAttacher()
    let creator = FakeCreator()
    creator.setFailure(DaemonClient.ClientError.daemonRefusal("create", "cwd does not exist"))

    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, creator: creator)
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    vm.select("fake-session-research")

    let ok = await vm.createSession(cwd: "/tmp/does-not-exist", modelSpec: nil)
    #expect(ok == false)
    #expect(vm.createSessionError?.contains("cwd does not exist") == true)
    #expect(!vm.isCreatingSession)
    // Selection and list did not change; nothing new was attached.
    #expect(vm.visibleList == .sessions)
    #expect(vm.selectedKey == "fake-session-research")
    #expect(!attacher.recordedAttachedIds().contains { $0.hasPrefix("new-live-") })
    #expect(vm.inputFocusRequestID == 0)

    // A malformed model spec fails the same way, before the daemon is asked
    // again (only the first, refused create reached the creator).
    creator.setFailure(nil)
    let badModel = await vm.createSession(cwd: "/tmp/work", modelSpec: "just-a-model")
    #expect(badModel == false)
    #expect(vm.createSessionError?.contains("provider/id") == true)
    #expect(creator.recordedCalls().count == 1)
}

// MARK: - End-to-end over the demo daemon (fake Unix socket)

@Test @MainActor func endToEndCreateNewSessionOverFakeSocket() async throws {
    let dir = makeTempDir("pf-e2e-new-session")
    let env = try DemoEnvironment(
        agentDirectory: dir,
        resetFleetFile: true,
        enablePeriodicDemoEvents: false
    )
    defer { env.stop() }

    let vm = env.makeViewModel(foregroundInterval: 60, backgroundInterval: 60)
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    let sessionsBefore = vm.recentEntries.map(\.key)

    let ok = await vm.createSession(cwd: "/tmp/pf-demo-work", modelSpec: "acme/model-x")
    #expect(ok)

    // The daemon saw one create, without a sessionPath, with the chosen cwd/model.
    let config = try NewSessionConfig(cwd: "/tmp/pf-demo-work", modelSpec: "acme/model-x")
    #expect(env.server.recordedNewSessionConfigs() == [config.wireValue])
    #expect(env.server.recordedCreates().isEmpty)

    // The new session is selected, attached (empty transcript, fresh session) and focused.
    #expect(vm.visibleList == .sessions)
    #expect(vm.selectedKey == "fake-session-new-1")
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)
    #expect(vm.conversation.items.isEmpty)
    #expect(vm.inputFocusRequestID == 1)

    // It appears in the Sessions list; existing rows are untouched.
    let keys = vm.recentEntries.map(\.key)
    #expect(keys.contains("fake-session-new-1"))
    #expect(sessionsBefore.allSatisfy { keys.contains($0) })

    // Not a bot: the roster (fleet.json) knows nothing about it.
    let fleetJSON = try String(
        contentsOf: dir.appendingPathComponent("fleet/fleet.json"), encoding: .utf8
    )
    #expect(!fleetJSON.contains("fake-session-new-1"))

    vm.stop()
}
