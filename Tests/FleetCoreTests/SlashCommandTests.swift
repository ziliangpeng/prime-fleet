import Foundation
import Testing
@testable import FleetCore

// The slash-command popover (issue #94): the pure parser, filter and
// two-level state machine (`SlashCommandSession`), the `get_commands`
// decoding, and the view-model skill fetch. All daemon interactions go
// through fakes; no real daemon is ever contacted.

private func jsonValue(_ raw: String) -> JSONValue {
    try! JSONValue.fromString(raw)
}

private let fakeModels: [AvailableModel] = [
    AvailableModel(provider: "demo-provider", id: "fake-opus-5", name: "fake-opus-5.5"),
    AvailableModel(provider: "demo-alt", id: "fake-neon-4", name: "fake-neon-4"),
    AvailableModel(provider: "demo-alt", id: "fake-echo-1", name: "fake-echo-one"),
]

private let fakeLevels: [ThinkingLevel] = [.off, .low, .medium, .high, .max]

private let fakeCatalog = SlashCommandCatalog(skills: [
    SkillCommand(name: "skill:demo-research", description: "Research a fake topic."),
    SkillCommand(name: "skill:demo-notes"),
])

// MARK: - Parse: `/` only as the first character of the first line

@Test func slashParseTriggersOnlyOnLeadingSlash() {
    // A bare `/` and a partial command word open the command list.
    #expect(SlashCommandParse.parse("/", isOnline: true) == .commands(query: ""))
    #expect(SlashCommandParse.parse("/mod", isOnline: true) == .commands(query: "mod"))
    // A `/` mid-sentence or on a later line never opens anything.
    #expect(SlashCommandParse.parse("hello /model", isOnline: true) == .none)
    #expect(SlashCommandParse.parse("hi\n/model", isOnline: true) == .none)
    // Text past the first line ends the command phase.
    #expect(SlashCommandParse.parse("/mod\nrest", isOnline: true) == .argument)
    // `/model ` and `/thinking ` (case-insensitive command word) open the
    // level-2 pickers while online; offline the space just ends the phase.
    #expect(SlashCommandParse.parse("/model ", isOnline: true) == .model(query: ""))
    #expect(SlashCommandParse.parse("/MODEL x", isOnline: true) == .model(query: "x"))
    #expect(SlashCommandParse.parse("/thinking hi", isOnline: true) == .thinking(query: "hi"))
    #expect(SlashCommandParse.parse("/model x", isOnline: false) == .argument)
    // Any other command word with an argument is the argument phase.
    #expect(SlashCommandParse.parse("/skill:demo-research run", isOnline: true) == .argument)
    #expect(SlashCommandParse.parse("/unknown x", isOnline: true) == .argument)
}

// MARK: - Level 1: filtering the command list

@Test func slashCommandListFiltersCaseInsensitively() {
    var session = SlashCommandSession()
    session.update(text: "/", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.mode == .commands)
    #expect(session.items.map(\.title) == ["model", "thinking", "skill:demo-research", "skill:demo-notes"])

    session.update(text: "/mod", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.items.map(\.title) == ["model"])

    session.update(text: "/MOD", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.items.map(\.title) == ["model"])

    session.update(text: "/skill:demo-r", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.items.map(\.title) == ["skill:demo-research"])

    session.update(text: "/zzz", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.items.isEmpty)
    #expect(session.isOpen)  // still open: Enter accepts nothing, never sends
}

// MARK: - Level 2: filtering models and thinking levels

@Test func slashLevelTwoFiltersModelsAndLevels() {
    var session = SlashCommandSession()
    session.update(text: "/model ", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.mode == .model)
    #expect(session.items.count == 3)

    session.update(text: "/model fake-op", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.items.map(\.title) == ["fake-opus-5.5"])
    // The secondary text is the provider/id pair the switch uses.
    #expect(session.items[0].detail == "demo-provider/fake-opus-5")

    session.update(text: "/model zzz", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.items.isEmpty)

    session.update(text: "/thinking ", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.mode == .thinking)
    #expect(session.items.map(\.title) == fakeLevels.map(\.rawValue))

    session.update(text: "/thinking me", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.items.map(\.title) == ["medium"])
}

// MARK: - Selection movement

@Test func slashSelectionMovesAndResetsOnFilterChange() {
    var session = SlashCommandSession()
    session.update(text: "/", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.selectedIndex == 0)

    session.moveSelection(1)
    #expect(session.selectedIndex == 1)
    session.moveSelection(1)
    #expect(session.selectedIndex == 2)
    // Clamped at both ends, never out of range.
    session.moveSelection(10)
    #expect(session.selectedIndex == session.items.count - 1)
    session.moveSelection(-10)
    #expect(session.selectedIndex == 0)

    // A new filter resets the selection to the first row.
    session.moveSelection(2)
    session.update(text: "/skill", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.selectedIndex == 0)
    // A click sets the selection (clamped the same way).
    session.select(1)
    #expect(session.selectedIndex == 1)
    session.select(99)
    #expect(session.selectedIndex == session.items.count - 1)
}

// MARK: - Tab completion

@Test func slashTabCompletionCompletesCommandNames() {
    var session = SlashCommandSession()
    session.update(text: "/skill:demo-r", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.tabCompletion() == "/skill:demo-research ")

    session.update(text: "/mod", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.tabCompletion() == "/model ")

    // Level 2 has no completion (the caller still consumes the key).
    session.update(text: "/model ", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.tabCompletion() == nil)

    // An empty list completes nothing.
    session.update(text: "/zzz", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.tabCompletion() == nil)
}

// MARK: - Accept (Return / row click)

@Test func slashAcceptExecutesTheSelection() {
    var session = SlashCommandSession()

    // Level 1: a builtin command enters its picker; a skill inserts the
    // prefix for the user's request.
    session.update(text: "/mod", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.accept() == .draft("/model "))
    session.update(text: "/model ", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.accept() == .switchModel(fakeModels[0]))

    session.update(text: "/thin", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.accept() == .draft("/thinking "))
    session.update(text: "/thinking hi", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    session.moveSelection(1)
    #expect(session.accept() == .setThinking(.high))

    session.update(text: "/skill:demo-r", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.accept() == .draft("/skill:demo-research "))

    // Accepting with no matching row does nothing (the composer consumes
    // the Return, so a half-typed command is never sent).
    session.update(text: "/zzz", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.accept() == .none)
}

// MARK: - Offline: online-only commands

@Test func slashOfflinePickReportsInlineError() {
    var session = SlashCommandSession()
    session.update(text: "/mod", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: false)
    // The row is still listed (with its offline note in the UI)…
    #expect(session.items.map(\.title) == ["model"])
    // …but accepting or completing it reports the inline error, never a
    // silent no-op and never a level-2 picker.
    let outcome = session.accept()
    guard case let .offline(message) = outcome else {
        Issue.record("expected an offline outcome, got \(outcome)")
        return
    }
    #expect(session.inlineError == message)
    #expect(!message.isEmpty)
    #expect(session.tabCompletion() == nil)
    #expect(session.inlineError != nil)
    // The next draft change clears the error.
    session.update(text: "/model", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: false)
    #expect(session.inlineError == nil)
}

// MARK: - Esc dismiss

@Test func slashEscapeDismissesUntilThePickerChanges() {
    var session = SlashCommandSession()
    session.update(text: "/mod", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.isOpen)
    // Esc closes the popover and keeps the text.
    #expect(session.escape() == true)
    #expect(session.mode == .closed)

    // Typing on in the same picker keeps it closed.
    session.update(text: "/mode", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.mode == .closed)
    // Backspacing to the bare `/` stays closed too.
    session.update(text: "/", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.mode == .closed)
    // Another Esc is not consumed: the composer unfocuses instead.
    #expect(session.escape() == false)

    // Leaving slash mode forgets the dismissal.
    session.update(text: "hello", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    session.update(text: "/", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.mode == .commands)

    // Moving to another picker opens it despite the earlier dismissal.
    session.update(text: "/mod", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.escape() == true)
    session.update(text: "/model ", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.mode == .model)
    session.update(text: "/model fake", catalog: fakeCatalog, models: fakeModels, thinkingLevels: fakeLevels, isOnline: true)
    #expect(session.mode == .model)
}

// MARK: - `get_commands` decoding

@Test func skillCommandsDecodeFromGetCommandsData() {
    let data = jsonValue(
        #"""
        {"commands": [
            {"name": "demo-template", "source": "prompt", "sourceInfo": "~/agent-dir/demo",
             "argumentHint": "<topic>", "description": "A fake prompt template."},
            {"name": "skill:demo-research", "source": "skill",
             "sourceInfo": "~/agent-dir/skills/demo-research",
             "description": "Research a fake topic."},
            {"name": "skill:demo-notes", "source": "skill",
             "sourceInfo": "~/agent-dir/skills/demo-notes"},
            {"name": "", "source": "skill"},
            {"source": "skill"},
            "not-an-object"
        ]}
        """#
    )
    let skills = SkillCommand.skills(from: data)
    // Prompt-template entries are skipped; only skills decode.
    #expect(skills.count == 2)
    #expect(skills[0].name == "skill:demo-research")
    #expect(skills[0].description == "Research a fake topic.")
    #expect(skills[0].displayName == "demo-research")
    // The description is optional.
    #expect(skills[1].description == nil)
    #expect(skills[1].displayName == "demo-notes")
    // Missing or empty command arrays decode as empty, never a crash.
    #expect(SkillCommand.skills(from: jsonValue("{}")) == [])
    #expect(SkillCommand.skills(from: jsonValue(#"{"commands": []}"#)) == [])
}

@Test func getCommandsEncodesTheDaemonShape() {
    let json = DaemonCommand.getCommands(activeSessionId: "bot-alpha").json
    #expect(json["type"]?.stringValue == "get_commands")
    #expect(json["activeSessionId"]?.stringValue == "bot-alpha")
}

// MARK: - View model: the skill fetch behind the popover

private final class FakeSlashStatusController: SessionStatusController, @unchecked Sendable {
    private let lock = NSLock()
    private var skills: [SkillCommand]
    private var failure: String?
    private var calls: [String] = []

    init(skills: [SkillCommand], failure: String? = nil) {
        self.skills = skills
        self.failure = failure
    }

    func availableModels(activeSessionId: String) async throws -> [AvailableModel] { [] }
    func setModel(activeSessionId: String, provider: String, modelId: String) async throws -> AvailableModel {
        AvailableModel(provider: provider, id: modelId)
    }
    func setThinkingLevel(activeSessionId: String, level: String) async throws {}
    func heartbeats(activeSessionId: String) async throws -> [HeartbeatJob] { [] }
    func subagents(activeSessionId: String) async throws -> [SubagentChild] { [] }
    func contextStats(activeSessionId: String) async throws -> ContextStats? { nil }

    func slashCommands(activeSessionId: String) async throws -> [SkillCommand] {
        let (skills, failure) = lock.withLock {
            calls.append(activeSessionId)
            return (self.skills, self.failure)
        }
        if let failure {
            throw DaemonClient.ClientError.daemonRefusal("get_commands", failure)
        }
        return skills
    }

    func callCount() -> Int { lock.withLock { calls.count } }
}

private final class StaticLister: SessionLister, @unchecked Sendable {
    private let sessions: [DaemonSessionInfo]
    init(sessions: [DaemonSessionInfo]) { self.sessions = sessions }
    func listSessions() async throws -> [DaemonSessionInfo] { sessions }
}

private final class NoopAttacher: SessionAttacher, @unchecked Sendable {
    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        AttachResult(
            snapshot: DaemonSnapshot(
                activeSessionId: activeSessionId,
                sessionFile: "/tmp/\(activeSessionId).jsonl",
                snapshot: .object([:]),
                messages: [],
                lastEventSequence: 0,
                lastEventGeneration: "g1",
                chunkCount: 1
            ),
            handle: NoopHandle()
        )
    }
    private final class NoopHandle: AttachedSessionHandle, @unchecked Sendable {
        func startDeliveringEvents() {}
        func detach() async {}
    }
}

@MainActor
private func makeSlashViewModel(
    lister: SessionLister,
    statusController: SessionStatusController,
    dir: URL
) -> FleetViewModel {
    let fleetURL = dir.appendingPathComponent("fleet/fleet.json")
    try! FileManager.default.createDirectory(
        at: fleetURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try! Data(
        #"{"version": 1, "bots": [{"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"}]}"#.utf8
    ).write(to: fleetURL)
    return FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: FleetFile(url: fleetURL), lister: lister),
        attacher: NoopAttacher(),
        statusController: statusController
    )
}

@Test @MainActor func loadSkillCommandsFetchesOncePerLiveSession() async {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pf-slash-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let controller = FakeSlashStatusController(skills: [
        SkillCommand(name: "skill:demo-research", description: "Research a fake topic."),
    ])
    let lister = StaticLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true
        ),
    ])
    let vm = makeSlashViewModel(lister: lister, statusController: controller, dir: dir)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(vm.selectedEntry?.isOnline == true)

    // The popover's open fetches once and caches per live session id.
    await vm.loadSkillCommands()
    #expect(vm.skillCommands.map(\.name) == ["skill:demo-research"])
    await vm.loadSkillCommands()
    #expect(controller.callCount() == 1)
    vm.stop()
}

@Test @MainActor func loadSkillCommandsDegradesToEmptyOnRefusal() async {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pf-slash-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    // An older daemon refusing `get_commands` (or a failed query) is not an
    // error surface: the popover just shows the builtin commands.
    let controller = FakeSlashStatusController(skills: [], failure: "Unknown command: get_commands")
    let lister = StaticLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true
        ),
    ])
    let vm = makeSlashViewModel(lister: lister, statusController: controller, dir: dir)
    await vm.refreshNow()
    vm.select("bot-alpha")
    await vm.loadSkillCommands()
    #expect(vm.skillCommands == [])
    vm.stop()
}

@Test @MainActor func loadSkillCommandsClearsWhileOffline() async {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pf-slash-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let controller = FakeSlashStatusController(skills: [
        SkillCommand(name: "skill:demo-research"),
    ])
    // A saved (offline) session: no live worker.
    let lister = StaticLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: false,
            sessionFile: "/tmp/fake-session-alpha.jsonl"
        ),
    ])
    let vm = makeSlashViewModel(lister: lister, statusController: controller, dir: dir)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(vm.selectedEntry?.isOnline == false)
    await vm.loadSkillCommands()
    #expect(vm.skillCommands == [])
    #expect(controller.callCount() == 0)
    vm.stop()
}

@Test @MainActor func requestInputFocusBumpsTheToken() {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pf-slash-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let vm = makeSlashViewModel(
        lister: StaticLister(sessions: []),
        statusController: FakeSlashStatusController(skills: []),
        dir: dir
    )
    let before = vm.inputFocusRequestID
    vm.requestInputFocus()
    #expect(vm.inputFocusRequestID == before + 1)
}

@Test @MainActor func composerRemountDoesNotReplayAConsumedFocusRequest() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pf-slash-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let vm = makeSlashViewModel(
        lister: StaticLister(sessions: []),
        statusController: FakeSlashStatusController(skills: []),
        dir: dir
    )
    #expect(vm.pendingInputFocusRequestID == nil)
    #expect(!vm.consumeInputFocusRequest(0))

    // A fresh request still focuses the first mounted editor.
    vm.requestInputFocus()
    let first = try #require(vm.pendingInputFocusRequestID)
    #expect(vm.consumeInputFocusRequest(first))

    // A replacement editor sees no pending request, and an already-queued
    // attempt cannot replay the previously consumed token either.
    #expect(vm.pendingInputFocusRequestID == nil)
    #expect(!vm.consumeInputFocusRequest(first))

    vm.requestInputFocus()
    let second = try #require(vm.pendingInputFocusRequestID)
    #expect(second != first)
    #expect(!vm.consumeInputFocusRequest(first))
    #expect(vm.consumeInputFocusRequest(second))
}
