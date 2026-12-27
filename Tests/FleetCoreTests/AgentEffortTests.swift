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
    let vm = fixture.viewModel()
    defer { vm.stop() }
    #expect(await vm.createSession(cwd: "/tmp", modelSpec: nil))
    #expect(vm.selectedAgentEffort == .interactive)
    #expect(fixture.store.load().agentEffortBySession == ["session-alpha": .interactive])
    #expect(await fixture.daemon.thinkingWrites == [.init(id: "live-alpha", level: "off")])
    #expect(await fixture.daemon.modelWrites == 0)
}

@Test @MainActor func newSessionDoesNotReplaceAnExistingUnverifiedPreference() async throws {
    let fixture = try EffortFixture(levels: ["off", "medium", "high"])
    defer { fixture.cleanUp() }
    try fixture.store.save(AppState(agentEffortBySession: ["session-alpha": .deep]))
    let vm = fixture.viewModel()
    defer { vm.stop() }
    #expect(await vm.createSession(cwd: "/tmp", modelSpec: nil))
    #expect(vm.selectedAgentEffort == .deep)
    #expect(fixture.store.load().agentEffortOrigins.isEmpty)
    #expect(await fixture.daemon.thinkingWrites.isEmpty)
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

@Test(arguments: [nil, .interactive, .balanced, .deep] as [AgentEffort?])
@MainActor func fleetCreatedSessionPromotesOnlyAutomaticEffortOnConversion(choice: AgentEffort?) async throws {
    let fixture = try EffortFixture(levels: ["off", "medium", "high"])
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    #expect(await vm.createSession(cwd: "/tmp", modelSpec: nil))
    if let choice { await vm.setAgentEffort(choice) }

    try fixture.convertSessionToBot()
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.select("bot-alpha")
    let selected = choice ?? .balanced
    #expect(vm.selectedEntry?.sessionId == "session-alpha")
    #expect(vm.selectedAgentEffort == selected)
    let before = await fixture.daemon.actions
    vm.setDraft("Fake first prompt", for: "bot-alpha")
    await vm.sendMessage()
    await vm.refreshNow()
    await vm.sendQuickReply("Fake second prompt")
    let sync = choice == nil ? ["thinking live-alpha medium"] : []
    #expect(await fixture.daemon.actions == before + sync + [
        "prompt live-alpha [agent-effort: \(selected.rawValue)]\nFake first prompt",
        "prompt live-alpha [agent-effort: \(selected.rawValue)]\nFake second prompt",
    ])
    #expect(await fixture.daemon.modelWrites == 0)
    #expect(fixture.store.load().agentEffortBySession == ["session-alpha": selected])
    #expect(fixture.store.load().pendingBalancedSessionIDs.isEmpty)
}

@Test @MainActor func failureCanDeliverUnseenConversionRowsExactlyOnce() async throws {
    let fixture = try EffortFixture(levels: ["off", "medium", "high"])
    defer { fixture.cleanUp() }
    let service = fixture.rosterService()
    let vm = fixture.viewModel(rosterService: service)
    defer { vm.stop() }
    await vm.refreshNow()
    let stalePlain = await service.refresh()
    try fixture.convertSessionToBot()
    let success = await service.refresh()
    try #require(success.failure == nil && success.bots.count == 1)

    // Deliver the newer failure before the already-fetched success reaches the VM.
    await fixture.daemon.setRosterFailure(true)
    let failure = await vm.refreshNow()
    try #require(failure.failure != nil && failure.bots == success.bots)
    #expect(failure.rawSessions == success.rawSessions)
    #expect(vm.rosterFailure == failure.failure)
    #expect(vm.entryCount(for: .sessions) == 0)
    #expect(fixture.store.load().pendingBalancedSessionIDs == ["session-alpha"])
    vm.setVisibleList(.bots)
    await vm.sendQuickReply("Fake first prompt")
    #expect(fixture.store.load().pendingBalancedSessionIDs.isEmpty)

    vm.applyRosterSnapshot(stalePlain)
    vm.applyRosterSnapshot(success)
    #expect(vm.rosterFailure == failure.failure)
    let repeatedFailure = await vm.refreshNow()
    #expect(vm.rosterFailure == repeatedFailure.failure)
    #expect(vm.entryCount(for: .sessions) == 0)
    #expect(vm.selectedKey == "bot-alpha")
    #expect(fixture.store.load().pendingBalancedSessionIDs.isEmpty)
    await vm.sendQuickReply("Fake second prompt")
    #expect(await fixture.daemon.actions == [
        "thinking live-alpha medium",
        "prompt live-alpha [agent-effort: balanced]\nFake first prompt",
        "prompt live-alpha [agent-effort: balanced]\nFake second prompt",
    ])
}

@Test(arguments: [true, false])
@MainActor func externallyCreatedSessionPromotesDefaultAcrossRestart(sent: Bool) async throws {
    let fixture = try EffortFixture(levels: ["off", "medium", "high"])
    defer { fixture.cleanUp() }
    let original = fixture.viewModel()
    await original.refreshNow()
    original.setVisibleList(.sessions)
    original.select("session-alpha")
    #expect(fixture.store.load().agentEffortBySession.isEmpty)
    if sent {
        await original.sendQuickReply("Fake plain prompt")
        #expect(await fixture.daemon.prompts == ["[agent-effort: interactive]\nFake plain prompt"])
        #expect(fixture.store.load().agentEffortOrigins == ["session-alpha": .interactiveDefault])
    }
    try fixture.convertSessionToBot()
    await original.refreshNow()
    #expect(fixture.store.load().pendingBalancedSessionIDs == ["session-alpha"])
    original.stop()

    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.select("bot-alpha")
    #expect(vm.selectedAgentEffort == .balanced)
    let before = await fixture.daemon.actions
    await vm.sendQuickReply("Fake bot prompt")
    #expect(await fixture.daemon.actions == before + [
        "thinking live-alpha medium", "prompt live-alpha [agent-effort: balanced]\nFake bot prompt",
    ])
    #expect(fixture.store.load().pendingBalancedSessionIDs.isEmpty)
}

@Test @MainActor func conversionDoesNotPromoteAmbiguousInteractiveFromAnOldFile() async throws {
    let fixture = try EffortFixture(levels: ["off", "medium", "high"])
    defer { fixture.cleanUp() }
    let legacy = #"{"version":2,"agentEffortBySession":{"session-alpha":"interactive"}}"#
    try Data(legacy.utf8).write(to: fixture.store.url)
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    await vm.sendQuickReply("Fake plain prompt")
    try fixture.convertSessionToBot()
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.select("bot-alpha")
    #expect(vm.selectedAgentEffort == .interactive)
    await vm.sendQuickReply("Fake bot prompt")
    #expect(await fixture.daemon.prompts.last == "[agent-effort: interactive]\nFake bot prompt")
    #expect(await fixture.daemon.thinkingWrites.isEmpty)
}

private enum LegacyAliasConversion: CaseIterable {
    case unique, storedDestination, duplicateWorker, duplicateDurableID, aliasIsDurable, reborn
}

@Test(arguments: LegacyAliasConversion.allCases)
@MainActor private func firstBotRosterRecoversOnlyAProvenLegacyAlias(scenario: LegacyAliasConversion) async throws {
    let fixture = try EffortFixture(levels: ["off", "medium", "high"])
    defer { fixture.cleanUp() }
    var tiers: [String: AgentEffort] = ["live-alpha": .interactive]
    if scenario == .storedDestination { tiers["session-alpha"] = .deep }
    try fixture.store.save(AppState(agentEffortBySession: tiers))
    switch scenario {
    case .duplicateWorker:
        await fixture.daemon.setExtraRosterRows([
            DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: "session-other", hasLiveWorker: true),
        ])
    case .duplicateDurableID:
        await fixture.daemon.setExtraRosterRows([
            DaemonSessionInfo(activeSessionId: "live-other", sessionId: "session-alpha", hasLiveWorker: true),
        ])
    case .aliasIsDurable:
        await fixture.daemon.setExtraRosterRows([
            DaemonSessionInfo(activeSessionId: "live-old", sessionId: "live-alpha", hasLiveWorker: false),
        ])
    default: break
    }
    try fixture.convertSessionToBot(wasReborn: scenario == .reborn)
    let service = fixture.rosterService()
    let vm = fixture.viewModel(rosterService: service)
    defer { vm.stop() }
    if scenario == .reborn {
        let success = await service.refresh()
        try #require(success.rebornBotNames == ["bot-alpha"])
        await fixture.daemon.setRosterFailure(true)
    }
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.select("bot-alpha")
    let expected = scenario == .unique ? .interactive : (tiers["session-alpha"] ?? .balanced)
    #expect(vm.selectedAgentEffort == expected)
    let stored = fixture.store.load()
    #expect(stored.agentEffortBySession == (scenario == .unique ? ["session-alpha": .interactive] : tiers))
    #expect(stored.agentEffortOrigins.isEmpty)
    #expect(stored.pendingBalancedSessionIDs.isEmpty)
    await vm.sendQuickReply("Fake bot prompt")
    #expect(await fixture.daemon.thinkingWrites.isEmpty)
}

@Test(arguments: [nil, .interactive, .deep] as [AgentEffort?])
@MainActor func provisionalSessionCanFirstAppearInRosterAsBot(choice: AgentEffort?) async throws {
    let fixture = try EffortFixture(levels: ["off", "medium", "high"], rosterListsSession: false,
                                    createReportsDurableID: false)
    defer { fixture.cleanUp() }
    let original = fixture.viewModel()
    #expect(await original.createSession(cwd: "/tmp", modelSpec: nil))
    if let choice { await original.setAgentEffort(choice) }
    original.stop()
    let vm = fixture.viewModel()
    defer { vm.stop() }
    try fixture.convertSessionToBot()
    await fixture.daemon.showSessionInRoster()
    await vm.refreshNow()
    #expect(vm.entryCount(for: .sessions) == 0)
    vm.setVisibleList(.bots)
    vm.select("bot-alpha")
    #expect(vm.selectedAgentEffort == (choice ?? .balanced))
    #expect(fixture.store.load().agentEffortBySession == ["session-alpha": choice ?? .balanced])
    #expect(fixture.store.load().pendingBalancedSessionIDs == (choice == nil ? ["session-alpha"] : []))
}

@Test @MainActor func freshBotAndRebirthDoNotSyncPriorSessionEffort() async throws {
    let fixture = try EffortFixture(levels: ["off", "medium", "high"])
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    vm.setVisibleList(.sessions)
    await vm.sendQuickReply("Fake plain prompt")
    try fixture.convertSessionToBot()
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.select("bot-alpha")
    #expect(fixture.store.load().pendingBalancedSessionIDs == ["session-alpha"])

    try fixture.convertSessionToBot(durableID: "session-beta")
    await fixture.daemon.replaceSession()
    await vm.refreshNow()
    #expect(vm.selectedAgentEffort == .balanced)
    await vm.sendQuickReply("Fake reborn prompt")
    #expect(await fixture.daemon.actions.last == "prompt live-beta [agent-effort: balanced]\nFake reborn prompt")
    #expect(await fixture.daemon.thinkingWrites.isEmpty)
    #expect(fixture.store.load().agentEffortBySession == ["session-alpha": .balanced])
}

@Test @MainActor func convertedOfflineBotRetainsPendingUntilItsWokenModelOffersLevels() async throws {
    let fixture = try EffortFixture(levels: nil, modelReasoning: true)
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    try fixture.convertSessionToBot()
    await fixture.daemon.setOffline()
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.select("bot-alpha")
    #expect(vm.selectedEntry?.isOnline == false)
    await vm.sendQuickReply("Fake without levels")
    #expect(await fixture.daemon.actions == ["wake", "prompt live-resumed [agent-effort: balanced]\nFake without levels"])
    #expect(fixture.store.load().pendingBalancedSessionIDs == ["session-alpha"])
    await fixture.daemon.setCatalogLevels(["off", "low", "high"])
    await vm.refreshNow()
    await vm.sendQuickReply("Fake with levels")
    #expect(await fixture.daemon.actions.suffix(2) == [
        "thinking live-resumed low", "prompt live-resumed [agent-effort: balanced]\nFake with levels",
    ])
    #expect(fixture.store.load().pendingBalancedSessionIDs.isEmpty)
}

@Test @MainActor func refusedConversionWriteKeepsDraftAndRetriesBeforeDispatch() async throws {
    let fixture = try EffortFixture(levels: ["off", "medium", "high"], refuseThinkingWrite: true)
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    try fixture.convertSessionToBot()
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.select("bot-alpha")
    vm.setDraft("Fake unsent prompt", for: "bot-alpha")
    await vm.sendMessage()
    #expect(vm.draft(for: "bot-alpha") == "Fake unsent prompt")
    #expect(vm.currentPendingMessages.isEmpty)
    #expect(await fixture.daemon.prompts.isEmpty)
    #expect(fixture.store.load().pendingBalancedSessionIDs == ["session-alpha"])
    await fixture.daemon.allowThinkingWrite()
    await vm.sendMessage()
    #expect(await fixture.daemon.actions == [
        "thinking live-alpha medium", "thinking live-alpha medium", "prompt live-alpha [agent-effort: balanced]\nFake unsent prompt",
    ])
    #expect(fixture.store.load().pendingBalancedSessionIDs.isEmpty)
}

@Test(arguments: [AgentEffort.balanced, .deep])
@MainActor func explicitEffortWinsAgainstAnIssuedConversionWrite(choice: AgentEffort) async throws {
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    let fixture = try EffortFixture(levels: ["off", "medium", "high"])
    defer { fixture.cleanUp() }
    await fixture.daemon.gateNextWrite(gate.stream)
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    try fixture.convertSessionToBot()
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.select("bot-alpha")
    vm.setDraft("Fake prompt", for: "bot-alpha")
    let sending = Task { await vm.sendMessage() }
    try #require(await effortWaitUntil { await fixture.daemon.thinkingWrites.count == 1 })
    await vm.sendQuickReply("Fake duplicate")
    let choosing = Task { await vm.setAgentEffort(choice) }
    try #require(await effortWaitUntil { fixture.store.load().pendingBalancedSessionIDs.isEmpty })
    #expect(await fixture.daemon.actions.isEmpty)
    gate.continuation.finish()
    await sending.value
    await choosing.value
    let expectedLevel = choice == .deep ? "high" : "medium"
    #expect(await fixture.daemon.actions == ["thinking live-alpha medium", "thinking live-alpha \(expectedLevel)"])
    #expect(fixture.store.load().agentEffortBySession == ["session-alpha": choice])
    #expect(vm.draft(for: "bot-alpha") == "Fake prompt")
    await vm.sendMessage()
    #expect(await fixture.daemon.actions.last == "prompt live-alpha [agent-effort: \(choice.rawValue)]\nFake prompt")
}

@Test @MainActor func manualThinkingWinsAgainstAnIssuedConversionWrite() async throws {
    let fixture = try EffortFixture(levels: ["off", "medium", "high"])
    defer { fixture.cleanUp() }
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    await fixture.daemon.gateNextWrite(gate.stream)
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    try fixture.convertSessionToBot()
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    try #require(await effortWaitUntil { vm.connectionState == .attached })
    vm.setDraft("Fake prompt", for: "bot-alpha")
    let sending = Task { await vm.sendMessage() }
    try #require(await effortWaitUntil { await fixture.daemon.thinkingWrites.count == 1 })
    let choosing = Task { await vm.setThinkingLevel(to: .high) }
    try #require(await effortWaitUntil { fixture.store.load().pendingBalancedSessionIDs.isEmpty })
    gate.continuation.finish()
    await sending.value
    await choosing.value
    #expect(await fixture.daemon.actions == ["thinking live-alpha medium", "thinking live-alpha high"])
    #expect(vm.selectedAgentEffort == .balanced)
    #expect(vm.draft(for: "bot-alpha") == "Fake prompt")
    await vm.sendMessage()
    #expect(await fixture.daemon.actions.suffix(2) == [
        "thinking live-alpha high", "prompt live-alpha [agent-effort: balanced]\nFake prompt",
    ])
}

@Test @MainActor func replacingTheBotDuringConversionWriteDoesNotSendToEitherWorker() async throws {
    let fixture = try EffortFixture(levels: ["off", "medium", "high"])
    defer { fixture.cleanUp() }
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    await fixture.daemon.gateNextWrite(gate.stream)
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    try fixture.convertSessionToBot()
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.setDraft("Fake prompt for old worker", for: "bot-alpha")
    let sending = Task { await vm.sendMessage() }
    try #require(await effortWaitUntil { await fixture.daemon.thinkingWrites.count == 1 })
    try fixture.convertSessionToBot(durableID: "session-beta")
    await fixture.daemon.replaceSession()
    await vm.refreshNow()
    vm.setDraft("Fake new draft", for: "bot-alpha")
    gate.continuation.finish()
    await sending.value
    #expect(await fixture.daemon.prompts.isEmpty)
    #expect(fixture.store.load().pendingBalancedSessionIDs.isEmpty)
    #expect(vm.draft(for: "bot-alpha") == "Fake new draft")
    #expect(vm.currentPendingMessages.isEmpty)
}

@Test(arguments: [nil, "provider-alpha", "provider-gamma"] as [String?])
@MainActor func conversionRequiresUnambiguousCatalogModel(provider: String?) async throws {
    let attachGate = AsyncStream<Void>.makeStream()
    defer { attachGate.continuation.finish() }
    let fixture = try EffortFixture(levels: ["off", "medium", "high"], attachGate: attachGate.stream,
                                    duplicateCatalogModel: true, modelProvider: provider)
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    try fixture.convertSessionToBot()
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    await vm.sendQuickReply("Fake prompt")
    let hasExactMatch = provider == "provider-alpha"
    let writes = hasExactMatch ? [EffortDaemon.ThinkingWrite(id: "live-alpha", level: "low")] : []
    #expect(await fixture.daemon.thinkingWrites == writes)
    #expect(await fixture.daemon.prompts == ["[agent-effort: balanced]\nFake prompt"])
    #expect(fixture.store.load().pendingBalancedSessionIDs == (hasExactMatch ? [] : ["session-alpha"]))
}

@Test(arguments: [false, true])
@MainActor func convertedBotRechecksModelAfterCatalogLookup(switchRefreshFails: Bool) async throws {
    let attachGate = AsyncStream<Void>.makeStream()
    defer { attachGate.continuation.finish() }
    let catalogGate = AsyncStream<Void>.makeStream()
    defer { catalogGate.continuation.finish() }
    let fixture = try EffortFixture(levels: ["off", "medium", "high"], attachGate: attachGate.stream)
    defer { fixture.cleanUp() }
    await fixture.daemon.gateNextCatalogLookup(catalogGate.stream)
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    try fixture.convertSessionToBot()
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.setDraft("Fake prompt", for: "bot-alpha")
    let sending = Task { await vm.sendMessage() }
    try #require(await effortWaitUntil { await fixture.daemon.catalogRequests == 1 })
    if switchRefreshFails { await fixture.daemon.setRosterFailure(true) }
    await vm.switchModel(to: AvailableModel(provider: "fake-provider", id: "other-fake-model"))
    #expect((vm.rosterFailure != nil) == switchRefreshFails)
    catalogGate.continuation.finish()
    await sending.value
    #expect(await fixture.daemon.prompts.isEmpty)
    #expect(await fixture.daemon.thinkingWrites.isEmpty)
    #expect(fixture.store.load().pendingBalancedSessionIDs == ["session-alpha"])
    #expect(vm.draft(for: "bot-alpha") == "Fake prompt")
    if switchRefreshFails {
        await vm.sendMessage()
        #expect(await fixture.daemon.catalogRequests == 1)
        #expect(await fixture.daemon.prompts.isEmpty)
        #expect(await fixture.daemon.thinkingWrites.isEmpty)
        #expect(vm.draft(for: "bot-alpha") == "Fake prompt")
        await fixture.daemon.setRosterFailure(false)
        await vm.refreshNow()
    }
    await vm.sendMessage()
    #expect(await fixture.daemon.actions.suffix(2) == [
        "thinking live-alpha medium", "prompt live-alpha [agent-effort: balanced]\nFake prompt",
    ])
}

@Test @MainActor func delayedRosterCannotReplaceConfirmedModelBeforeConversionRetry() async throws {
    let attachGate = AsyncStream<Void>.makeStream()
    defer { attachGate.continuation.finish() }
    let rosterGate = AsyncStream<Void>.makeStream()
    defer { rosterGate.continuation.finish() }
    let fixture = try EffortFixture(levels: ["off", "medium"], attachGate: attachGate.stream)
    defer { fixture.cleanUp() }
    let vm = fixture.viewModel()
    defer { vm.stop() }
    await vm.refreshNow()
    try fixture.convertSessionToBot()
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.setDraft("Fake prompt", for: "bot-alpha")
    let catalogGate = AsyncStream<Void>.makeStream()
    defer { catalogGate.continuation.finish() }
    await fixture.daemon.gateNextCatalogLookup(catalogGate.stream)
    let sending = Task { await vm.sendMessage() }
    try #require(await effortWaitUntil { await fixture.daemon.catalogRequests == 1 })
    await fixture.daemon.gateNextRoster(rosterGate.stream)
    let delayed = Task { await vm.refreshNow() }
    try #require(await effortWaitUntil { await fixture.daemon.hasCapturedRoster })

    await fixture.daemon.setCatalogLevels(["off", "low"])
    await fixture.daemon.setExtraCatalogModels([
        AvailableModel(provider: "fake-provider", id: "fake-model", availableThinkingLevels: ["off", "medium"]),
    ])
    await vm.switchModel(to: AvailableModel(provider: "fake-provider", id: "other-fake-model"))
    #expect(vm.selectedEntry?.status?.modelId == "other-fake-model")
    rosterGate.continuation.finish()
    #expect(await delayed.value.rawSessions.first?.status?.modelId == "fake-model")
    #expect(vm.selectedEntry?.status?.modelId == "other-fake-model")
    catalogGate.continuation.finish()
    await sending.value
    #expect(await fixture.daemon.actions.isEmpty)
    #expect(vm.draft(for: "bot-alpha") == "Fake prompt")

    await fixture.daemon.setRosterFailure(true)
    await vm.refreshNow()
    #expect(vm.selectedEntry?.status?.modelId == "other-fake-model")
    await fixture.daemon.setRosterFailure(false)
    await vm.sendMessage()
    #expect(await fixture.daemon.actions.suffix(2) == [
        "thinking live-alpha low", "prompt live-alpha [agent-effort: balanced]\nFake prompt",
    ])

    // A genuinely newer list can report another model, even the original one.
    _ = try await fixture.daemon.setModel(activeSessionId: "live-alpha", provider: "fake-provider", modelId: "fake-model")
    await vm.refreshNow()
    #expect(vm.selectedEntry?.status?.modelId == "fake-model")
}

@Test @MainActor func newSessionDoesNotWriteInteractiveFromBeforeModelSwitch() async throws {
    enum CatalogArrival {
        case request(String)
        case creationFinished
        case timedOut
    }

    let catalogGate = AsyncStream<Void>.makeStream()
    let catalogArrival = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let fixture = try EffortFixture(levels: ["off", "medium"], initialThinkingLevel: "medium")
    defer { fixture.cleanUp() }
    await fixture.daemon.setAttachLevels(nil)
    await fixture.daemon.gateNextCatalogLookup(catalogGate.stream, onArrival: catalogArrival.continuation)
    let vm = fixture.viewModel()
    defer { vm.stop() }
    async let creating = { @MainActor in
        defer { catalogArrival.continuation.finish() }
        return await vm.createSession(cwd: "/tmp", modelSpec: nil)
    }()
    // Open the fake gate before the implicit join if a requirement throws.
    defer { catalogGate.continuation.finish() }

    let arrival = await withTaskGroup(of: CatalogArrival.self) { group in
        group.addTask {
            var requests = catalogArrival.stream.makeAsyncIterator()
            if let activeID = await requests.next() { return .request(activeID) }
            return .creationFinished
        }
        // Only a hang guard. The daemon's event (not elapsed time) orders the switch.
        group.addTask {
            try? await Task.sleep(for: .seconds(30))
            return .timedOut
        }
        let first = await group.next() ?? .timedOut
        group.cancelAll()
        return first
    }
    switch arrival {
    case .request(let activeID):
        try #require(activeID == "live-alpha")
    case .creationFinished:
        Issue.record("Session creation finished without a catalog request")
        return
    case .timedOut:
        Issue.record("Timed out waiting for the new session's catalog request")
        return
    }

    await fixture.daemon.setCatalogLevels(["low", "medium"])
    await vm.switchModel(to: AvailableModel(provider: "fake-provider", id: "other-fake-model"))
    try #require(vm.selectedEntry?.status?.modelId == "other-fake-model")
    catalogGate.continuation.finish()
    let created = await creating
    #expect(created)
    #expect(vm.selectedAgentEffort == .interactive)
    let writes = await fixture.daemon.thinkingWrites
    #expect(writes.isEmpty)
}

@Test @MainActor func convertedBotWritesThinkingBeforePromptOnTheWire() async throws {
    let fixture = try EffortFixture(levels: ["off", "medium", "high"])
    defer { fixture.cleanUp() }
    // Use the production wire adapters with separate one-shot test sockets.
    let thinkingServer = try FakeDaemonServer()
    defer { thinkingServer.stop() }
    let promptServer = try FakeDaemonServer()
    defer { promptServer.stop() }
    let sender = DaemonSessionSender(socketPath: promptServer.socketPath)
    let controller = EffortWireController(controller: DaemonStatusController(socketPath: thinkingServer.socketPath))
    let vm = FleetViewModel(
        store: fixture.store,
        rosterService: RosterService(fleetFile: FleetFile(url: fixture.dir.appendingPathComponent("fleet.json")),
                                     lister: fixture.daemon),
        attacher: fixture.daemon, sender: EffortWireSender(sender: sender, thinkingServer: thinkingServer),
        creator: fixture.daemon, statusController: controller
    )
    defer { vm.stop() }
    await vm.refreshNow()
    try fixture.convertSessionToBot()
    await vm.refreshNow()
    vm.setVisibleList(.bots)
    vm.select("bot-alpha")
    try #require(await effortWaitUntil { vm.connectionState == .attached })
    await vm.sendQuickReply("Fake wire prompt")
    let thinking = thinkingServer.commands().compactMap { $0["command"] }
    let sends = promptServer.commands().compactMap { $0["command"] }
    #expect(thinking.contains { $0["type"] == .string("set_thinking_level") && $0["activeSessionId"] == .string("live-alpha")
                                  && $0["level"] == .string("medium") })
    #expect(!thinking.contains { $0["type"] == .string("set_model") })
    #expect(sends.contains { $0["type"] == .string("prompt") && $0["activeSessionId"] == .string("live-alpha")
                               && $0["message"] == .string("[agent-effort: balanced]\nFake wire prompt") })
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

    func rosterService() -> RosterService {
        RosterService(fleetFile: FleetFile(url: dir.appendingPathComponent("fleet.json")), lister: daemon)
    }

    @MainActor func viewModel(rosterService: RosterService? = nil) -> FleetViewModel {
        FleetViewModel(
            store: store,
            rosterService: rosterService ?? self.rosterService(),
            attacher: daemon, sender: daemon, creator: daemon, statusController: daemon
        )
    }

    func convertSessionToBot(durableID: String = "session-alpha", wasReborn: Bool = false) throws {
        let history = wasReborn ? #"["session-old"]"# : "[]"
        let fleetJSON = #"{"version":1,"bots":[{"name":"bot-alpha","sessionId":"\#(durableID)","status":"active","previousSessionIds":\#(history)}]}"#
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
    private var refuseThinkingWrite: Bool
    private var writeGate: AsyncStream<Void>?
    private var catalogGate: (response: AsyncStream<Void>, onArrival: AsyncStream<String>.Continuation?)?
    private var rosterGate: AsyncStream<Void>?
    private(set) var hasCapturedRoster = false
    private(set) var catalogRequests = 0
    private var currentModelID = "fake-model"
    private var durableID = "session-alpha"
    private var liveID = "live-alpha"
    private var online = true
    private var catalogLevels: [String]?
    private var extraCatalogModels: [AvailableModel] = []
    private(set) var actions: [String] = []
    let modelReasoning: Bool?
    private let attachGate: AsyncStream<Void>?
    private let duplicateCatalogModel: Bool
    private var modelProvider: String?
    private var rosterFailure = false
    private var extraRosterRows: [DaemonSessionInfo] = []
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
        self.catalogLevels = levels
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
    func setOffline() { online = false }
    func setCatalogLevels(_ levels: [String]) { catalogLevels = levels }
    func setExtraCatalogModels(_ models: [AvailableModel]) { extraCatalogModels = models }
    func allowThinkingWrite() { refuseThinkingWrite = false }
    func gateNextWrite(_ gate: AsyncStream<Void>) { writeGate = gate }
    func gateNextCatalogLookup(_ gate: AsyncStream<Void>, onArrival: AsyncStream<String>.Continuation? = nil) {
        catalogGate = (gate, onArrival)
    }
    func gateNextRoster(_ gate: AsyncStream<Void>) { rosterGate = gate }
    func setRosterFailure(_ fail: Bool) { rosterFailure = fail }
    func setExtraRosterRows(_ rows: [DaemonSessionInfo]) { extraRosterRows = rows }
    func replaceSession() {
        durableID = "session-beta"
        liveID = "live-beta"
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        if rosterFailure { throw CancellationError() }
        guard rosterListsSession else { return [] }
        let status = catalogLevels != nil || modelReasoning != nil
            ? SessionStatus(modelId: currentModelID, modelProvider: modelProvider,
                            modelReasoning: modelReasoning, thinkingLevel: level)
            : nil
        let rows = [DaemonSessionInfo(activeSessionId: liveID, sessionId: durableID,
                                      hasLiveWorker: online, status: status)] + extraRosterRows
        if let gate = rosterGate {
            rosterGate = nil
            hasCapturedRoster = true
            for await _ in gate {}
        }
        return rows
    }

    func setAttachLevels(_ levels: [String]?) { attachLevels = levels }

    func attach(activeSessionId: String, resumeCursor: ResumeCursor?,
                onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
                onDisconnect: @escaping @Sendable () -> Void) async throws -> AttachResult {
        if let attachGate { for await _ in attachGate {} }
        self.onEvent = onEvent
        var state: [String: JSONValue] = ["thinkingLevel": .string(level)]
        if attachLevels != nil || modelReasoning != nil {
            state["model"] = .object(["id": .string(currentModelID), "provider": .string(modelProvider ?? "fake-provider")])
        }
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
        catalogRequests += 1
        let modelID = currentModelID
        let levels = catalogLevels
        let extraModels = extraCatalogModels
        if let gate = catalogGate {
            catalogGate = nil
            gate.onArrival?.yield(activeSessionId)
            for await _ in gate.response {}
        }
        if duplicateCatalogModel {
            return [
                AvailableModel(provider: "provider-alpha", id: "fake-model", reasoning: modelReasoning,
                               availableThinkingLevels: ["off", "low", "high"]),
                AvailableModel(provider: "provider-beta", id: "fake-model", reasoning: modelReasoning,
                               availableThinkingLevels: ["off", "minimal"]),
            ]
        }
        return [AvailableModel(provider: "fake-provider", id: modelID, reasoning: modelReasoning,
                               availableThinkingLevels: levels)] + extraModels
    }

    func setThinkingLevel(activeSessionId: String, level: String) async throws {
        thinkingWrites.append(ThinkingWrite(id: activeSessionId, level: level))
        if let gate = writeGate {
            writeGate = nil
            for await _ in gate {}
        }
        actions.append("thinking \(activeSessionId) \(level)")
        if refuseThinkingWrite {
            throw DaemonClient.ClientError.daemonRefusal("set_thinking_level", "Fake refusal")
        }
        self.level = level
    }

    func setModel(activeSessionId: String, provider: String, modelId: String) async throws -> AvailableModel {
        modelWrites += 1
        currentModelID = modelId
        modelProvider = provider
        return AvailableModel(provider: provider, id: modelId, availableThinkingLevels: catalogLevels)
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        actions.append("prompt \(activeSessionId) \(message)")
        prompts.append(message)
    }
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

    func openSavedSession(sessionPath: String) async throws -> String {
        liveID = "live-resumed"
        online = true
        actions.append("wake")
        return liveID
    }
    func heartbeats(activeSessionId: String) async throws -> [HeartbeatJob] { [] }
    func subagents(activeSessionId: String) async throws -> [SubagentChild] { [] }
    func contextStats(activeSessionId: String) async throws -> ContextStats? { nil }
}

private struct EffortWireController: SessionStatusController {
    let controller: DaemonStatusController

    func setThinkingLevel(activeSessionId: String, level: String) async throws {
        try await controller.setThinkingLevel(activeSessionId: activeSessionId, level: level)
    }

    func availableModels(activeSessionId: String) async throws -> [AvailableModel] { [] }
    func setModel(activeSessionId: String, provider: String, modelId: String) async throws -> AvailableModel {
        try await controller.setModel(activeSessionId: activeSessionId, provider: provider, modelId: modelId)
    }
    func heartbeats(activeSessionId: String) async throws -> [HeartbeatJob] { [] }
    func subagents(activeSessionId: String) async throws -> [SubagentChild] { [] }
    func contextStats(activeSessionId: String) async throws -> ContextStats? { nil }
}

private struct EffortWireSender: SessionSender {
    let sender: DaemonSessionSender
    let thinkingServer: FakeDaemonServer

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        #expect(thinkingServer.commands().contains { $0["command"]?["type"] == .string("set_thinking_level") })
        try await sender.send(activeSessionId: activeSessionId, message: message, mode: mode)
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        try await sender.openSavedSession(sessionPath: sessionPath)
    }
}

private struct EffortHandle: AttachedSessionHandle {
    func startDeliveringEvents() {}
    func detach() async {}
}
