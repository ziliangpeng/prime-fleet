import Foundation
import Testing
@testable import FleetCore

@Test(arguments: AgentEffort.allCases)
func agentEffortCodableRoundTrip(effort: AgentEffort) throws {
    let data = try JSONEncoder().encode(effort)
    #expect(try JSONDecoder().decode(String.self, from: data) == effort.rawValue)
    #expect(try JSONDecoder().decode(AgentEffort.self, from: data) == effort)
}

@Test func agentEffortStateDecodesOldFilesAndRoundTripsPreferences() throws {
    let old = try JSONDecoder().decode(AppState.self, from: Data(#"{"version":2}"#.utf8))
    #expect(old.agentEffortBySession.isEmpty)
    let state = AppState(agentEffortBySession: ["session-alpha": .deep, "session-beta": .interactive])
    let roundTrip = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(state))
    #expect(roundTrip == state)
}

@Test func agentEffortMapsOnlyToSupportedThinkingLevels() {
    func mapping(_ levels: [ThinkingLevel]) -> [ThinkingLevel?] {
        AgentEffort.allCases.map { $0.mappedThinkingLevel(supportedLevels: levels) }
    }
    #expect(mapping([]) == [nil, nil, nil])
    #expect(mapping([.off]) == [nil, nil, nil])
    #expect(mapping([.high]) == [nil, nil, nil])
    #expect(mapping([.off, .low, .high]) == [.off, .low, .high])
    #expect(mapping([.off, .minimal, .low, .medium, .high]) == [.off, .medium, .high])
    #expect(mapping([.low, .medium, .high, .xhigh]) == [.low, .medium, .high])
    #expect(mapping([.minimal, .low]) == [.minimal, .low, .low])
    #expect(mapping([.medium, .xhigh]) == [.medium, .medium, .xhigh])
    #expect(mapping([.xhigh, .max]) == [.xhigh, nil, .max])
}

@Test func agentEffortTagUsesOnlyOneExactLeadingLine() {
    let text = "First line\nSecond line"
    let wire = "[agent-effort: interactive]\n\(text)"
    #expect(AgentEffortTag.prepend(.interactive, to: text) == wire)
    #expect(AgentEffortTag.prepend(.deep, to: wire) == wire)
    #expect(AgentEffortTag.prepend(.deep, to: "/skill:fake help") == "/skill:fake help")
    let stripped = AgentEffortTag.strip(from: wire)
    #expect(stripped.effort == .interactive && stripped.text == text)
    let nested = AgentEffortTag.strip(from: "[agent-effort: deep]\r\n[agent-effort: balanced]\n\(text)")
    #expect(nested.effort == .deep && nested.text == "[agent-effort: balanced]\n\(text)")
    for untouched in ["[agent-effort: unknown]\n\(text)", " [agent-effort: deep]\n\(text)",
                      "\n\(wire)", "[agent-effort: deep]", "[agent-effort: deep]\r\(text)"] {
        let result = AgentEffortTag.strip(from: untouched)
        #expect(result.effort == nil && result.text == untouched)
    }
}

@Test func transcriptProjectsOneEffortTagAndKeepsUnknownTags() throws {
    let messages = [
        "[agent-effort: deep]\r\nFirst line\nSecond line",
        "[agent-effort: interactive]\n  Next prompt",
        "[agent-effort: unknown]\nLast prompt",
    ].map { JSONValue.object(["role": .string("user"), "content": .string($0)]) }
    var conversation = ConversationModel()
    conversation.load(snapshot: DaemonSnapshot(
        activeSessionId: "live-alpha", sessionFile: nil, snapshot: .object([:]), messages: messages,
        lastEventSequence: nil, lastEventGeneration: nil, chunkCount: 1
    ))
    let users = conversation.items.compactMap { item -> UserMessageItem? in
        switch item {
        case let .startPrompt(user), let .user(user): user
        default: nil
        }
    }
    #expect(users.map(\.text) == ["First line\nSecond line", "  Next prompt", messages[2]["content"]?.stringValue])
    #expect(users.map(\.agentEffort) == [.deep, .interactive, nil])
}

@Test(arguments: [false, true])
func effortIsIndependentOfRuntimeStatus(isOnline: Bool) {
    let status = SessionStatus()
    let items = StatusLineFormat.items(status, agentEffort: .balanced, isOnline: isOnline)
    #expect(items.contains(.effort(.balanced)))
    #expect(StatusLineItem.effort(.balanced).text == "⚖️ Balanced")
}

@Test @MainActor func agentEffortSharesStableSessionKeyAndSurvivesRestart() async throws {
    let fixture = try EffortFixture()
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    let bot = SidebarEntry(kind: .bots, key: "bot-alpha", sessionId: "session-alpha")
    let session = SidebarEntry(kind: .sessions, key: "session-alpha")
    let unrelated = SidebarEntry(kind: .sessions, key: "session-beta")
    #expect(vm.selectedAgentEffort == .balanced)
    await vm.setAgentEffort(.deep, for: bot)
    #expect(await fixture.daemon.thinkingWrites.isEmpty)
    #expect(vm.agentEffort(for: session) == .deep)
    #expect(vm.agentEffort(for: unrelated) == .balanced)
    #expect(fixture.viewModel().agentEffort(for: bot) == .deep)
    #expect(fixture.store.load().agentEffortBySession == ["session-alpha": .deep])
}

@Test @MainActor func agentEffortSyncDoesNotChangeModelOrOverwriteManualLevelOnSend() async throws {
    let fixture = try EffortFixture(levels: ["off", "low", "high"])
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    vm.select("session-alpha")
    await vm.setAgentEffort(.balanced)
    #expect(await fixture.daemon.thinkingWrites == [.init(id: "live-alpha", level: "low")])
    await vm.setThinkingLevel(to: .high)

    vm.setDraft("Fake typed prompt", for: "session-alpha")
    await vm.sendMessage()
    vm.setDraft("/skill:fake", for: "session-alpha")
    await vm.sendMessage()
    vm.setDraft("[agent-effort: deep]\nFake pretagged prompt", for: "session-alpha")
    await vm.sendMessage()
    #expect(await fixture.daemon.prompts == ["[agent-effort: balanced]\nFake typed prompt", "/skill:fake",
                                             "[agent-effort: deep]\nFake pretagged prompt"])
    #expect(vm.currentPendingMessages.map(\.text) == ["Fake typed prompt", "/skill:fake", "Fake pretagged prompt"])
    #expect(await fixture.daemon.thinkingWrites.map(\.level) == ["low", "high"])
    #expect(await fixture.daemon.modelWrites == 0)
}

@Test @MainActor func agentEffortSkipsFixedThinkingLevel() async throws {
    let fixture = try EffortFixture(levels: ["high"])
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    vm.select("session-alpha")
    await vm.setAgentEffort(.interactive)
    #expect(vm.selectedAgentEffort == .interactive)
    #expect(await fixture.daemon.thinkingWrites.isEmpty)
    #expect(await fixture.daemon.modelWrites == 0)
}

@Test(arguments: [true, false])
@MainActor func newSessionRestoresBalancedEvenIfRosterLags(rosterListsSession: Bool) async throws {
    let fixture = try EffortFixture(levels: ["off", "low", "medium", "high"], rosterListsSession: rosterListsSession)
    defer { fixture.cleanUp() }
    try fixture.store.save(AppState(agentEffortBySession: ["session-alpha": .deep]))
    let vm = fixture.viewModel()
    defer { vm.stop() }
    #expect(await vm.createSession(cwd: "/tmp", modelSpec: nil))
    #expect(vm.selectedAgentEffort == .balanced)
    #expect(fixture.store.load().agentEffortBySession["session-alpha"] == .balanced)
    #expect(await fixture.daemon.thinkingWrites == [.init(id: "live-alpha", level: "medium")])
    #expect(await fixture.daemon.modelWrites == 0)
}

@Test @MainActor func newSessionSucceedsWhenBalancedSyncIsRefused() async throws {
    let fixture = try EffortFixture(levels: ["off", "medium"], refuseThinkingWrite: true)
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    #expect(await vm.createSession(cwd: "/tmp", modelSpec: nil))
    #expect(vm.selectedAgentEffort == .balanced)
    #expect(vm.createSessionError == nil)
    #expect(vm.statusActionError?.contains("Fake refusal") == true)
}

private struct EffortFixture {
    let dir: URL
    let store: StateStore
    let daemon: EffortDaemon

    init(levels: [String] = [], rosterListsSession: Bool = true, refuseThinkingWrite: Bool = false) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("fake-effort-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = StateStore(url: dir.appendingPathComponent("state.json"))
        daemon = EffortDaemon(levels: levels, rosterListsSession: rosterListsSession,
                              refuseThinkingWrite: refuseThinkingWrite)
    }

    @MainActor func viewModel() -> FleetViewModel {
        FleetViewModel(
            store: store,
            rosterService: RosterService(fleetFile: FleetFile(url: dir.appendingPathComponent("fleet.json")), lister: daemon),
            attacher: daemon, sender: daemon, creator: daemon, statusController: daemon
        )
    }

    func cleanUp() { try? FileManager.default.removeItem(at: dir) }
}

private actor EffortDaemon: SessionLister, SessionAttacher, SessionSender, SessionCreator, SessionStatusController {
    struct ThinkingWrite: Equatable {
        let id: String
        let level: String
    }

    let levels: [String]
    let rosterListsSession: Bool
    let refuseThinkingWrite: Bool
    private(set) var thinkingWrites: [ThinkingWrite] = []
    private(set) var modelWrites = 0
    private(set) var prompts: [String] = []
    private var level = "off"

    init(levels: [String], rosterListsSession: Bool, refuseThinkingWrite: Bool) {
        self.levels = levels
        self.rosterListsSession = rosterListsSession
        self.refuseThinkingWrite = refuseThinkingWrite
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        guard rosterListsSession else { return [] }
        return [DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: "session-alpha",
                                  hasLiveWorker: true, status: SessionStatus(modelId: "fake-model", thinkingLevel: level))]
    }

    func attach(activeSessionId: String, resumeCursor: ResumeCursor?,
                onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
                onDisconnect: @escaping @Sendable () -> Void) async throws -> AttachResult {
        let snapshot = DaemonSnapshot(
            activeSessionId: activeSessionId, sessionFile: nil,
            snapshot: .object(["state": .object(["thinkingLevel": .string(level),
                                                "availableThinkingLevels": .array(levels.map(JSONValue.string))])]),
            messages: [], lastEventSequence: nil, lastEventGeneration: nil, chunkCount: 1
        )
        return AttachResult(snapshot: snapshot, handle: EffortHandle())
    }

    func createSession(config: NewSessionConfig) async throws -> CreatedSession {
        CreatedSession(activeSessionId: "live-alpha", sessionId: "session-alpha")
    }

    func availableModels(activeSessionId: String) async throws -> [AvailableModel] {
        [AvailableModel(provider: "fake-provider", id: "fake-model", availableThinkingLevels: levels)]
    }

    func setThinkingLevel(activeSessionId: String, level: String) async throws {
        thinkingWrites.append(ThinkingWrite(id: activeSessionId, level: level))
        if refuseThinkingWrite {
            throw DaemonClient.ClientError.daemonRefusal("set_thinking_level", "Fake refusal")
        }
        self.level = level
    }

    func setModel(activeSessionId: String, provider: String, modelId: String) async throws -> AvailableModel {
        modelWrites += 1
        return AvailableModel(provider: provider, id: modelId)
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws { prompts.append(message) }
    func openSavedSession(sessionPath: String) async throws -> String { "live-alpha" }
    func heartbeats(activeSessionId: String) async throws -> [HeartbeatJob] { [] }
    func subagents(activeSessionId: String) async throws -> [SubagentChild] { [] }
    func contextStats(activeSessionId: String) async throws -> ContextStats? { nil }
}

private struct EffortHandle: AttachedSessionHandle {
    func startDeliveringEvents() {}
    func detach() async {}
}
