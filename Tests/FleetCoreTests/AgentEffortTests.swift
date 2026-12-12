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
    #expect(mapping([.xhigh, .max]) == [.xhigh, .xhigh, .max])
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
    #expect(vm.agentEffort(for: bot) == .balanced)
    #expect(vm.agentEffort(for: session) == .interactive)
    await vm.setAgentEffort(.deep, for: bot)
    #expect(await fixture.daemon.thinkingWrites.isEmpty)
    #expect(vm.agentEffort(for: session) == .deep)
    #expect(vm.agentEffort(for: unrelated) == .interactive)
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
    #expect(fixture.store.load().agentEffortBySession == ["session-alpha": .balanced])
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
    #expect(vm.currentPendingMessages.map(\.agentEffort) == [.balanced, nil, .deep])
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

@Test @MainActor func agentEffortSkipsOnlineSessionWithoutCapabilityMetadata() async throws {
    let fixture = try EffortFixture()
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    vm.select("session-alpha")
    #expect(vm.selectedEntry?.isOnline == true)
    #expect(vm.selectedEntry?.status == nil)
    #expect(vm.connectionState == .attaching)
    await vm.setAgentEffort(.deep)
    #expect(vm.selectedAgentEffort == .deep)
    #expect(await fixture.daemon.thinkingWrites.isEmpty)
}

@Test(arguments: [true, false], [true, false])
@MainActor func agentEffortSyncsOnceWhenAttachingSessionReportsSupportedLevels(
    reportsLevels: Bool, hasPartialStatus: Bool
) async throws {
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    let fixture = try EffortFixture(modelReasoning: hasPartialStatus ? true : nil, attachGate: gate.stream)
    defer { fixture.cleanUp() }
    await fixture.daemon.setAttachLevels(reportsLevels ? ["low", "high"] : nil)
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    vm.select("session-alpha")
    #expect(vm.selectedEntry?.isOnline == true)
    if hasPartialStatus {
        #expect(vm.selectedEntry?.status?.modelReasoning == true)
    } else {
        #expect(vm.selectedEntry?.status == nil)
    }
    #expect(vm.connectionState == .attaching)

    await vm.setAgentEffort(.deep)
    #expect(vm.selectedAgentEffort == .deep)
    #expect(await fixture.daemon.thinkingWrites.isEmpty)
    gate.continuation.finish()
    try #require(await effortWaitUntil { vm.connectionState == .attached })
    if reportsLevels {
        try #require(await effortWaitUntil { await !fixture.daemon.thinkingWrites.isEmpty })
        #expect(await fixture.daemon.thinkingWrites == [.init(id: "live-alpha", level: "high")])
    } else {
        #expect(await fixture.daemon.thinkingWrites.isEmpty)
    }
}

@Test @MainActor func agentEffortDefersAmbiguousBareModelIdUntilAttachResolvesLevels() async throws {
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    let fixture = try EffortFixture(levels: ["off", "low", "high"], modelReasoning: true,
                                    attachGate: gate.stream, duplicateCatalogModel: true)
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    vm.select("session-alpha")
    #expect(vm.selectedEntry?.status?.modelId == "fake-model")
    #expect(vm.selectedEntry?.status?.modelProvider == nil)
    #expect(vm.connectionState == .attaching)

    await vm.setAgentEffort(.deep)
    #expect(vm.selectedAgentEffort == .deep)
    // The bare id matches two catalog providers, so no provider is picked and
    // no premature write happens while the attach snapshot is still pending.
    #expect(await fixture.daemon.thinkingWrites.isEmpty)

    gate.continuation.finish()
    try #require(await effortWaitUntil { vm.connectionState == .attached })
    try #require(await effortWaitUntil { await !fixture.daemon.thinkingWrites.isEmpty })
    #expect(await fixture.daemon.thinkingWrites == [.init(id: "live-alpha", level: "high")])
    #expect(await fixture.daemon.modelWrites == 0)
}

@Test @MainActor func agentEffortUsesExactProviderMatchFromPartialStatus() async throws {
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    let fixture = try EffortFixture(modelReasoning: true, attachGate: gate.stream,
                                    duplicateCatalogModel: true, modelProvider: "provider-alpha")
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    vm.select("session-alpha")
    #expect(vm.selectedEntry?.status?.modelId == "fake-model")
    #expect(vm.selectedEntry?.status?.modelProvider == "provider-alpha")
    #expect(vm.connectionState == .attaching)

    // The exact provider + id pair resolves provider-alpha's levels from the
    // catalog even before the attach snapshot arrives.
    await vm.setAgentEffort(.deep)
    #expect(await fixture.daemon.thinkingWrites == [.init(id: "live-alpha", level: "high")])
    #expect(await fixture.daemon.modelWrites == 0)
    gate.continuation.finish()
    try #require(await effortWaitUntil { vm.connectionState == .attached })
    #expect(await fixture.daemon.thinkingWrites == [.init(id: "live-alpha", level: "high")])
}

@Test @MainActor func agentEffortDefersProviderMismatchEvenWithASingleCatalogEntry() async throws {
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    let fixture = try EffortFixture(levels: ["off", "low", "high"], modelReasoning: true,
                                    attachGate: gate.stream, modelProvider: "provider-gamma")
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    vm.select("session-alpha")
    #expect(vm.selectedEntry?.status?.modelId == "fake-model")
    #expect(vm.selectedEntry?.status?.modelProvider == "provider-gamma")
    #expect(vm.connectionState == .attaching)

    await vm.setAgentEffort(.deep)
    #expect(vm.selectedAgentEffort == .deep)
    // The roster names provider-gamma but the catalog serves the id only under
    // fake-provider, so even a sole id match is not accepted: no premature
    // write happens while the attach snapshot is still pending.
    #expect(await fixture.daemon.thinkingWrites.isEmpty)

    gate.continuation.finish()
    try #require(await effortWaitUntil { vm.connectionState == .attached })
    try #require(await effortWaitUntil { await !fixture.daemon.thinkingWrites.isEmpty })
    #expect(await fixture.daemon.thinkingWrites == [.init(id: "live-alpha", level: "high")])
    #expect(await fixture.daemon.modelWrites == 0)
}

@Test @MainActor func agentEffortRequiresExplicitLevelsEvenForAReasoningModel() async throws {
    let fixture = try EffortFixture(modelReasoning: true)
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    vm.select("session-alpha")
    try #require(await effortWaitUntil { vm.connectionState == .attached })
    #expect(vm.selectedEntry?.isOnline == true)
    #expect(vm.selectedEntry?.status?.modelReasoning == true)
    #expect(vm.supportedThinkingLevels == ThinkingLevel.allCases)

    await vm.setAgentEffort(.balanced)
    await vm.setAgentEffort(.deep)
    #expect(vm.selectedAgentEffort == .deep)
    #expect(await fixture.daemon.thinkingWrites.isEmpty)
}

@Test @MainActor func agentEffortReconcilesIdenticalBodiesDeliveredOutOfSendOrder() async throws {
    let fixture = try EffortFixture(levels: ["off", "medium", "high"])
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    vm.select("session-alpha")
    try #require(await effortWaitUntil { vm.connectionState == .attached })
    await vm.sendQuickReply("Same", mode: .followUp)
    let followUp = try #require(vm.currentPendingMessages.first)
    await vm.setAgentEffort(.deep)
    await vm.sendQuickReply("Same", mode: .steer)
    #expect(vm.currentPendingMessages.map(\.agentEffort) == [.interactive, .deep])

    await fixture.daemon.echoPrompt(at: 1, sequence: 1)
    try #require(await effortWaitUntil { vm.conversation.lastEventSequence == 1 })
    #expect(vm.currentPendingMessages == [followUp])
    let first = try #require(vm.conversation.items.first)
    guard case let .startPrompt(user) = first else {
        Issue.record("Expected a delivered user prompt")
        return
    }
    #expect(user.text == "Same" && user.agentEffort == .deep)

    await fixture.daemon.echoPrompt(at: 0, sequence: 2)
    try #require(await effortWaitUntil { vm.conversation.lastEventSequence == 2 })
    #expect(vm.currentPendingMessages.isEmpty)
}

@MainActor private func effortWaitUntil(_ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while !(await condition()), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

@Test(arguments: [true, false])
@MainActor func newSessionStartsInteractiveEvenIfRosterLags(rosterListsSession: Bool) async throws {
    let fixture = try EffortFixture(levels: ["off", "low", "medium", "high"], rosterListsSession: rosterListsSession,
                                    initialThinkingLevel: "medium")
    defer { fixture.cleanUp() }
    try fixture.store.save(AppState(agentEffortBySession: ["session-alpha": .deep]))
    let vm = fixture.viewModel()
    defer { vm.stop() }
    #expect(await vm.createSession(cwd: "/tmp", modelSpec: nil))
    #expect(vm.selectedAgentEffort == .interactive)
    #expect(fixture.store.load().agentEffortBySession == ["session-alpha": .interactive])
    #expect(await fixture.daemon.thinkingWrites == [.init(id: "live-alpha", level: "off")])
    #expect(await fixture.daemon.modelWrites == 0)
}

@Test(arguments: [false, true])
@MainActor func provisionalSessionMovesItsEffortToTheDurableID(pickDeep: Bool) async throws {
    let fixture = try EffortFixture(levels: ["off", "medium", "high"], rosterListsSession: false,
                                    createReportsDurableID: false, initialThinkingLevel: "medium")
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    #expect(await vm.createSession(cwd: "/tmp", modelSpec: nil))
    #expect(vm.selectedKey == "live-alpha")
    #expect(fixture.store.load().agentEffortBySession == ["live-alpha": .interactive])
    #expect(await fixture.daemon.thinkingWrites == [.init(id: "live-alpha", level: "off")])
    if pickDeep { await vm.setAgentEffort(.deep) }

    await fixture.daemon.showSessionInRoster()
    await vm.refreshNow()
    let expected: AgentEffort = pickDeep ? .deep : .interactive
    #expect(vm.selectedKey == "session-alpha")
    #expect(vm.selectedAgentEffort == expected)
    #expect(fixture.store.load().agentEffortBySession == ["session-alpha": expected])
}

@Test(arguments: [false, true])
@MainActor func fleetCreatedSessionKeepsItsEffortOnConversion(pickDeep: Bool) async throws {
    let fixture = try EffortFixture()
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    #expect(await vm.createSession(cwd: "/tmp", modelSpec: nil))
    if pickDeep { await vm.setAgentEffort(.deep) }

    try fixture.convertSessionToBot()
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.select("bot-alpha")
    #expect(vm.selectedEntry?.sessionId == "session-alpha")
    #expect(vm.selectedAgentEffort == (pickDeep ? .deep : .interactive))
}

@Test @MainActor func externallyCreatedSessionKeepsItsEffortOnConversionAfterSend() async throws {
    let fixture = try EffortFixture()
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    vm.select("session-alpha")
    #expect(fixture.store.load().agentEffortBySession.isEmpty)
    await vm.sendQuickReply("Fake prompt")
    #expect(await fixture.daemon.prompts == ["[agent-effort: interactive]\nFake prompt"])
    #expect(fixture.store.load().agentEffortBySession == ["session-alpha": .interactive])

    try fixture.convertSessionToBot()
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.select("bot-alpha")
    #expect(vm.selectedEntry?.sessionId == "session-alpha")
    #expect(vm.selectedAgentEffort == .interactive)
}

@Test @MainActor func newSessionSucceedsWhenInteractiveSyncIsRefused() async throws {
    let fixture = try EffortFixture(levels: ["off", "medium"], refuseThinkingWrite: true,
                                    initialThinkingLevel: "medium")
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    #expect(await vm.createSession(cwd: "/tmp", modelSpec: nil))
    #expect(vm.selectedAgentEffort == .interactive)
    #expect(vm.createSessionError == nil)
    #expect(vm.statusActionError?.contains("Fake refusal") == true)
}

private struct EffortFixture {
    let dir: URL
    let store: StateStore
    let daemon: EffortDaemon

    init(levels: [String]? = nil, rosterListsSession: Bool = true, refuseThinkingWrite: Bool = false,
         modelReasoning: Bool? = nil, attachGate: AsyncStream<Void>? = nil,
         createReportsDurableID: Bool = true, initialThinkingLevel: String = "off",
         duplicateCatalogModel: Bool = false, modelProvider: String? = nil) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("fake-effort-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = StateStore(url: dir.appendingPathComponent("state.json"))
        daemon = EffortDaemon(levels: levels, rosterListsSession: rosterListsSession,
                              refuseThinkingWrite: refuseThinkingWrite, modelReasoning: modelReasoning,
                              attachGate: attachGate, createReportsDurableID: createReportsDurableID,
                              initialThinkingLevel: initialThinkingLevel,
                              duplicateCatalogModel: duplicateCatalogModel, modelProvider: modelProvider)
    }

    @MainActor func viewModel() -> FleetViewModel {
        FleetViewModel(
            store: store,
            rosterService: RosterService(fleetFile: FleetFile(url: dir.appendingPathComponent("fleet.json")), lister: daemon),
            attacher: daemon, sender: daemon, creator: daemon, statusController: daemon
        )
    }

    func convertSessionToBot() throws {
        let fleetJSON = #"{"version":1,"bots":[{"name":"bot-alpha","sessionId":"session-alpha","status":"active"}]}"#
        try Data(fleetJSON.utf8).write(to: dir.appendingPathComponent("fleet.json"))
    }

    func cleanUp() { try? FileManager.default.removeItem(at: dir) }
}

private actor EffortDaemon: SessionLister, SessionAttacher, SessionSender, SessionCreator, SessionStatusController {
    struct ThinkingWrite: Equatable {
        let id: String
        let level: String
    }

    let levels: [String]?
    private var rosterListsSession: Bool
    private let createReportsDurableID: Bool
    let refuseThinkingWrite: Bool
    let modelReasoning: Bool?
    private let attachGate: AsyncStream<Void>?
    private let duplicateCatalogModel: Bool
    private let modelProvider: String?
    private var attachLevels: [String]?
    private(set) var thinkingWrites: [ThinkingWrite] = []
    private(set) var modelWrites = 0
    private(set) var prompts: [String] = []
    private var level: String
    private var onEvent: (@Sendable (DaemonEventFrame) -> Void)?

    init(levels: [String]?, rosterListsSession: Bool, refuseThinkingWrite: Bool, modelReasoning: Bool?,
         attachGate: AsyncStream<Void>?, createReportsDurableID: Bool, initialThinkingLevel: String,
         duplicateCatalogModel: Bool, modelProvider: String?) {
        self.levels = levels
        self.attachLevels = levels
        self.attachGate = attachGate
        self.rosterListsSession = rosterListsSession
        self.refuseThinkingWrite = refuseThinkingWrite
        self.modelReasoning = modelReasoning
        self.createReportsDurableID = createReportsDurableID
        self.level = initialThinkingLevel
        self.duplicateCatalogModel = duplicateCatalogModel
        self.modelProvider = modelProvider
    }

    func showSessionInRoster() { rosterListsSession = true }

    func listSessions() async throws -> [DaemonSessionInfo] {
        guard rosterListsSession else { return [] }
        let status = levels != nil || modelReasoning != nil
            ? SessionStatus(modelId: "fake-model", modelProvider: modelProvider,
                            modelReasoning: modelReasoning, thinkingLevel: level)
            : nil
        return [DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: "session-alpha",
                                  hasLiveWorker: true, status: status)]
    }

    func setAttachLevels(_ levels: [String]?) { attachLevels = levels }

    func attach(activeSessionId: String, resumeCursor: ResumeCursor?,
                onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
                onDisconnect: @escaping @Sendable () -> Void) async throws -> AttachResult {
        if let attachGate { for await _ in attachGate {} }
        self.onEvent = onEvent
        var state: [String: JSONValue] = ["thinkingLevel": .string(level)]
        if let attachLevels { state["availableThinkingLevels"] = .array(attachLevels.map(JSONValue.string)) }
        let snapshot = DaemonSnapshot(
            activeSessionId: activeSessionId, sessionFile: nil, snapshot: .object(["state": .object(state)]),
            messages: [], lastEventSequence: nil, lastEventGeneration: nil, chunkCount: 1
        )
        return AttachResult(snapshot: snapshot, handle: EffortHandle())
    }

    func createSession(config: NewSessionConfig) async throws -> CreatedSession {
        CreatedSession(activeSessionId: "live-alpha", sessionId: createReportsDurableID ? "session-alpha" : nil)
    }

    func availableModels(activeSessionId: String) async throws -> [AvailableModel] {
        // Two providers serving the same bare id (#218): only an exact
        // provider match or a unique id can tell their levels apart.
        if duplicateCatalogModel {
            return [
                AvailableModel(provider: "provider-alpha", id: "fake-model", reasoning: modelReasoning,
                               availableThinkingLevels: ["off", "low", "high"]),
                AvailableModel(provider: "provider-beta", id: "fake-model", reasoning: modelReasoning,
                               availableThinkingLevels: ["off", "minimal"]),
            ]
        }
        return [AvailableModel(provider: "fake-provider", id: "fake-model", reasoning: modelReasoning,
                               availableThinkingLevels: levels)]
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
    func echoPrompt(at index: Int, sequence: Int64) {
        onEvent?(DaemonEventFrame(type: "session_event", value: .object([
            "activeSessionId": .string("live-alpha"),
            "event": .object([
                "type": .string("message_start"),
                "message": .object(["role": .string("user"), "content": .string(prompts[index])]),
            ]),
            "meta": .object(["sequence": .int(sequence)]),
        ])))
    }

    func openSavedSession(sessionPath: String) async throws -> String { "live-alpha" }
    func heartbeats(activeSessionId: String) async throws -> [HeartbeatJob] { [] }
    func subagents(activeSessionId: String) async throws -> [SubagentChild] { [] }
    func contextStats(activeSessionId: String) async throws -> ContextStats? { nil }
}

private struct EffortHandle: AttachedSessionHandle {
    func startDeliveringEvents() {}
    func detach() async {}
}
