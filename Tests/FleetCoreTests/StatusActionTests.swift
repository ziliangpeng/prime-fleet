import Foundation
import Testing
@testable import FleetCore

// Status-line actions (issues #38, #89): the wire shapes of the status
// commands, decoding of `get_available_models` / `cron_list` /
// `get_rlm_children` data, the thinking-level menu rules, and the view-model
// flows — writes sent immediately (issue #89), confirmation only when the
// target model's context window is smaller than the session's current
// context, roster refresh after success, inline errors on refusal. All
// daemon interactions go through fakes; no real daemon is ever contacted.

private func makeTempDir(_ prefix: String = "pf-status") -> URL {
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

private func jsonValue(_ raw: String) -> JSONValue {
    try! JSONValue.fromString(raw)
}

// MARK: - In-memory fakes

private final class CountingLister: SessionLister, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [DaemonSessionInfo]
    private var failure: Error?
    private var calls = 0

    init(sessions: [DaemonSessionInfo]) {
        self.sessions = sessions
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        let result: [DaemonSessionInfo]?
        let thrown: Error?
        (result, thrown) = lock.withLock {
            calls += 1
            if let failure { return (nil, failure) }
            return (sessions, nil)
        }
        if let thrown { throw thrown }
        return result!
    }

    func setSessions(_ sessions: [DaemonSessionInfo]) {
        lock.withLock { self.sessions = sessions }
    }

    func callCount() -> Int {
        lock.withLock { calls }
    }
}

private final class FakeStatusController: SessionStatusController, @unchecked Sendable {
    struct SetModelCall: Equatable, Sendable {
        let activeSessionId: String
        let provider: String
        let modelId: String
    }

    struct SetThinkingCall: Equatable, Sendable {
        let activeSessionId: String
        let level: String
    }

    private let lock = NSLock()
    private var models: [AvailableModel] = []
    private var jobs: [HeartbeatJob] = []
    private var jobsBySession: [String: [HeartbeatJob]] = [:]
    private var heartbeatsDelayNanosBySession: [String: UInt64] = [:]
    private var children: [SubagentChild] = []
    private var stats: ContextStats?
    private var statsBySession: [String: ContextStats] = [:]
    private var setModelFailure: String?
    private var setThinkingFailure: String?
    private var queryFailure: String?
    private var statsFailure: String?
    private var modelsDelayNanos: UInt64 = 0
    private var recordedModels: [String] = []
    private var recordedHeartbeats: [String] = []
    private var recordedSubagents: [String] = []
    private var recordedStats: [String] = []
    private(set) var setModelCalls: [SetModelCall] = []
    private(set) var setThinkingCalls: [SetThinkingCall] = []

    func configure(
        models: [AvailableModel] = [],
        jobs: [HeartbeatJob] = [],
        children: [SubagentChild] = [],
        stats: ContextStats? = nil,
        setModelFailure: String? = nil,
        setThinkingFailure: String? = nil,
        queryFailure: String? = nil,
        statsFailure: String? = nil,
        modelsDelayNanos: UInt64 = 0
    ) {
        lock.withLock {
            self.models = models
            self.jobs = jobs
            self.children = children
            self.stats = stats
            self.setModelFailure = setModelFailure
            self.setThinkingFailure = setThinkingFailure
            self.queryFailure = queryFailure
            self.statsFailure = statsFailure
            self.modelsDelayNanos = modelsDelayNanos
        }
    }

    private func refusal(_ command: String, _ message: String?) -> Error {
        DaemonClient.ClientError.daemonRefusal(command, message)
    }

    func availableModels(activeSessionId: String) async throws -> [AvailableModel] {
        let (models, failure, delay) = lock.withLock {
            recordedModels.append(activeSessionId)
            return (self.models, queryFailure, modelsDelayNanos)
        }
        if delay > 0 {
            try? await Task.sleep(nanoseconds: delay)
        }
        if let failure { throw refusal("get_available_models", failure) }
        return models
    }

    func setModel(activeSessionId: String, provider: String, modelId: String) async throws -> AvailableModel {
        let (failure, models) = lock.withLock {
            setModelCalls.append(SetModelCall(activeSessionId: activeSessionId, provider: provider, modelId: modelId))
            return (setModelFailure, self.models)
        }
        if let failure { throw refusal("set_model", failure) }
        return models.first { $0.provider == provider && $0.id == modelId }
            ?? AvailableModel(provider: provider, id: modelId)
    }

    func setThinkingLevel(activeSessionId: String, level: String) async throws {
        let failure = lock.withLock {
            setThinkingCalls.append(SetThinkingCall(activeSessionId: activeSessionId, level: level))
            return setThinkingFailure
        }
        if let failure { throw refusal("set_thinking_level", failure) }
    }

    func heartbeats(activeSessionId: String) async throws -> [HeartbeatJob] {
        let (jobs, failure, delay) = lock.withLock {
            recordedHeartbeats.append(activeSessionId)
            return (jobsBySession[activeSessionId] ?? self.jobs, queryFailure, heartbeatsDelayNanosBySession[activeSessionId] ?? 0)
        }
        if delay > 0 {
            try? await Task.sleep(nanoseconds: delay)
        }
        if let failure { throw refusal("cron_list", failure) }
        return jobs
    }

    func subagents(activeSessionId: String) async throws -> [SubagentChild] {
        let (children, failure) = lock.withLock {
            recordedSubagents.append(activeSessionId)
            return (self.children, queryFailure)
        }
        if let failure { throw refusal("get_rlm_children", failure) }
        return children
    }

    func contextStats(activeSessionId: String) async throws -> ContextStats? {
        let (stats, failure) = lock.withLock {
            recordedStats.append(activeSessionId)
            return (statsBySession[activeSessionId] ?? self.stats, statsFailure)
        }
        if let failure { throw refusal("get_session_stats", failure) }
        return stats
    }

    /// Serve context stats for one session only (default `stats` for the rest).
    func setStats(_ stats: ContextStats?, for activeSessionId: String) {
        lock.withLock { statsBySession[activeSessionId] = stats }
    }

    /// Serve heartbeat jobs for one session only (default `jobs` for the rest).
    func setJobs(_ jobs: [HeartbeatJob], for activeSessionId: String) {
        lock.withLock { jobsBySession[activeSessionId] = jobs }
    }

    /// Delay one session's `cron_list` response (slow-fetch tests).
    func setHeartbeatsDelay(_ nanos: UInt64, for activeSessionId: String) {
        lock.withLock { heartbeatsDelayNanosBySession[activeSessionId] = nanos }
    }

    func modelsFetchCount() -> Int { lock.withLock { recordedModels.count } }
    func heartbeatFetchCount() -> Int { lock.withLock { recordedHeartbeats.count } }
    func subagentFetchCount() -> Int { lock.withLock { recordedSubagents.count } }
    func statsFetchCount() -> Int { lock.withLock { recordedStats.count } }
}

private final class FakeAttachedHandle: AttachedSessionHandle, @unchecked Sendable {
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

    func sendEvent(_ frame: DaemonEventFrame) {
        let canSend = lock.withLock { started && !detached }
        if canSend { onEvent(frame) }
    }
}

private final class FakeAttacher: SessionAttacher, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [String: DaemonSnapshot]
    private var latestHandle: FakeAttachedHandle?
    private var onEvent: (@Sendable (DaemonEventFrame) -> Void)?

    init(snapshots: [String: DaemonSnapshot] = [:]) {
        self.snapshots = snapshots
    }

    func setSnapshot(_ snapshot: DaemonSnapshot, for activeSessionId: String) {
        lock.withLock { snapshots[activeSessionId] = snapshot }
    }

    func handle() -> FakeAttachedHandle? {
        lock.withLock { latestHandle }
    }

    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        let snapshot = lock.withLock {
            self.onEvent = onEvent
            return snapshots[activeSessionId]
        }
        guard let snapshot else {
            throw DaemonClient.ClientError.daemonRefusal("attach", "no such session")
        }
        let handle = FakeAttachedHandle(onEvent: onEvent)
        lock.withLock { latestHandle = handle }
        return AttachResult(snapshot: snapshot, handle: handle)
    }
}

private func snapshotWithThinkingLevels(
    sessionId: String,
    levels: [String]?
) -> DaemonSnapshot {
    var state: [String: JSONValue] = [
        "status": .string("idle"),
        "isStreaming": .bool(false),
    ]
    if let levels {
        state["availableThinkingLevels"] = .array(levels.map { .string($0) })
    }
    return DaemonSnapshot(
        activeSessionId: sessionId,
        sessionFile: "/tmp/\(sessionId).jsonl",
        snapshot: .object(["state": .object(state)]),
        messages: [],
        lastEventSequence: 1,
        lastEventGeneration: "g1",
        chunkCount: 1
    )
}

@MainActor
private func makeStatusViewModel(
    lister: SessionLister,
    attacher: SessionAttacher,
    statusController: SessionStatusController,
    storeDir: URL
) -> FleetViewModel {
    let fleetFile = writeFleetJSON(
        storeDir,
        botsJSON: #"{"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"}"#
    )
    return FleetViewModel(
        store: StateStore(url: storeDir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher,
        statusController: statusController
    )
}

// MARK: - Wire shapes

@Test func statusCommandsEncodeTheDaemonShapes() {
    let json = DaemonCommand.getAvailableModels(activeSessionId: "bot-alpha").json
    #expect(json["type"]?.stringValue == "get_available_models")
    #expect(json["activeSessionId"]?.stringValue == "bot-alpha")

    let setModel = DaemonCommand.setModel(
        activeSessionId: "bot-alpha",
        provider: "demo-provider",
        modelId: "demo-opus-5"
    ).json
    #expect(setModel["type"]?.stringValue == "set_model")
    #expect(setModel["activeSessionId"]?.stringValue == "bot-alpha")
    #expect(setModel["provider"]?.stringValue == "demo-provider")
    #expect(setModel["modelId"]?.stringValue == "demo-opus-5")

    let setThinking = DaemonCommand.setThinkingLevel(activeSessionId: "bot-alpha", level: "high").json
    #expect(setThinking["type"]?.stringValue == "set_thinking_level")
    #expect(setThinking["activeSessionId"]?.stringValue == "bot-alpha")
    #expect(setThinking["level"]?.stringValue == "high")

    let cronList = DaemonCommand.cronList(activeSessionId: "bot-alpha", includeInactive: false).json
    #expect(cronList["type"]?.stringValue == "cron_list")
    #expect(cronList["activeSessionId"]?.stringValue == "bot-alpha")
    #expect(cronList["includeInactive"]?.boolValue == false)
    // A nil includeInactive is omitted, not sent as null.
    let cronListDefault = DaemonCommand.cronList(activeSessionId: "bot-alpha", includeInactive: nil).json
    #expect(cronListDefault["includeInactive"] == nil)

    let children = DaemonCommand.getRlmChildren(activeSessionId: "bot-alpha").json
    #expect(children["type"]?.stringValue == "get_rlm_children")
    #expect(children["activeSessionId"]?.stringValue == "bot-alpha")

    let stats = DaemonCommand.getSessionStats(activeSessionId: "bot-alpha").json
    #expect(stats["type"]?.stringValue == "get_session_stats")
    #expect(stats["activeSessionId"]?.stringValue == "bot-alpha")
}

// MARK: - Decoding

@Test func availableModelsDecodeFromGetData() {
    let data = jsonValue(
        #"""
        {"models": [
            {"provider": "demo-provider", "id": "demo-opus-5", "name": "demo-opus-5.5", "reasoning": true,
             "contextWindow": 300000},
            {"provider": "demo-alt", "id": "demo-neon-4"},
            {"provider": "demo-alt", "id": "demo-flash-2", "contextWindow": 0},
            {"name": "no ids"},
            {"provider": "", "id": "x"},
            "not-an-object"
        ]}
        """#
    )
    let models = AvailableModel.models(from: data)
    #expect(models.count == 3)
    #expect(models[0].provider == "demo-provider")
    #expect(models[0].id == "demo-opus-5")
    #expect(models[0].displayName == "demo-opus-5.5")
    #expect(models[0].modelID == "demo-provider/demo-opus-5")
    #expect(models[0].contextWindow == 300_000)
    #expect(models[1].displayName == "demo-neon-4")
    // The window is optional: an omitted field stays nil.
    #expect(models[1].contextWindow == nil)
    // A non-positive window is bogus data, treated as unknown.
    #expect(models[2].contextWindow == nil)
    // Missing models array decodes as empty, not a crash.
    #expect(AvailableModel.models(from: jsonValue("{}")) == [])
}

@Test func heartbeatJobsDecodeFromCronListData() {
    let data = jsonValue(
        #"""
        {"jobs": [
            {
                "label": "demo-check",
                "schedule": {"kind": "cron", "expression": "*/5 * * * *"},
                "nextRunAt": "2026-01-02T00:00:00Z",
                "lastRunAt": "2026-01-01T23:55:00Z",
                "status": "active",
                "deliveryMode": "steer",
                "runCount": 42,
                "prompt": "Check the fake demo metrics and report only what changed."
            },
            {"label": "bare-heartbeat"}
        ]}
        """#
    )
    let jobs = HeartbeatJob.jobs(from: data)
    #expect(jobs.count == 2)
    let job = jobs[0]
    #expect(job.label == "demo-check")
    #expect(job.scheduleExpression == "*/5 * * * *")
    #expect(job.nextRunAt == isoDate("2026-01-02T00:00:00Z"))
    #expect(job.lastRunAt == isoDate("2026-01-01T23:55:00Z"))
    #expect(job.status == "active")
    #expect(job.deliveryMode == "steer")
    #expect(job.runCount == 42)
    #expect(job.prompt == "Check the fake demo metrics and report only what changed.")
    // Fields the daemon omits stay nil / zero, not a crash.
    #expect(jobs[1].label == "bare-heartbeat")
    #expect(jobs[1].scheduleExpression == nil)
    #expect(jobs[1].runCount == 0)
    #expect(HeartbeatJob.jobs(from: jsonValue("{}")) == [])
}

@Test func subagentChildrenDecodeFromGetRlmChildrenData() {
    let data = jsonValue(
        #"""
        {"children": [
            {
                "sessionName": "research-worker",
                "model": "demo-provider/demo-glm-5.3",
                "status": "running",
                "durationMs": 84000,
                "label": "Collect fake release notes for the demo."
            },
            {"activeSessionId": "child-2", "sessionName": "minimal-worker"},
            {"model": "orphan-without-identity"}
        ]}
        """#
    )
    let children = SubagentChild.children(from: data)
    #expect(children.count == 2)
    let child = children[0]
    #expect(child.sessionName == "research-worker")
    #expect(child.model == "demo-provider/demo-glm-5.3")
    #expect(child.status == "running")
    #expect(child.durationMs == 84_000)
    #expect(child.label == "Collect fake release notes for the demo.")
    // Rows without a sessionName fall back to other identifiers.
    #expect(children[1].id == "child-2")
    #expect(SubagentChild.children(from: jsonValue("{}")) == [])
}

// MARK: - Thinking-level menu rules

@Test func thinkingMenuFollowsSnapshotThenReasoningThenAll() {
    // The snapshot's supported levels win, in canonical order.
    #expect(
        ThinkingLevelMenu.supportedLevels(
            availableThinkingLevels: ["high", "off", "low"],
            modelReasoning: nil
        ) == [.off, .low, .high]
    )
    // Unknown level names in the snapshot are dropped.
    #expect(
        ThinkingLevelMenu.supportedLevels(
            availableThinkingLevels: ["off", "banana"],
            modelReasoning: true
        ) == [.off]
    )
    // Without a snapshot, reasoning:false models have no adjustable thinking.
    #expect(
        ThinkingLevelMenu.supportedLevels(availableThinkingLevels: nil, modelReasoning: false) == [.off]
    )
    // Unknown reasoning (older daemon): every level stays selectable.
    #expect(
        ThinkingLevelMenu.supportedLevels(availableThinkingLevels: nil, modelReasoning: nil)
            == ThinkingLevel.allCases
    )
    #expect(
        ThinkingLevelMenu.supportedLevels(availableThinkingLevels: [], modelReasoning: nil).isEmpty
    )
    // The canonical set matches the protocol's level names.
    #expect(
        ThinkingLevel.allCases.map(\.rawValue) == ["off", "minimal", "low", "medium", "high", "xhigh", "max"]
    )
}

@Test func thinkingMenuDerivesLevelsFromModelMetadata() throws {
    let model = try #require(AvailableModel(value: jsonValue(#"""
        {
          "provider": "demo-provider", "id": "demo-reasoner", "reasoning": true,
          "availableThinkingLevels": [],
          "thinkingLevelMap": {"off": null, "low": null, "max": "max", "xhigh": "extra", "other": "ignored"}
        }
        """#)))
    let map = try #require(model.thinkingLevelMap)
    #expect(map.keys.contains("off"))
    #expect(map["off"] == .some(nil))
    #expect(map["max"] == .some("max"))
    #expect(model.reasoning == true)
    #expect(model.availableThinkingLevels == [])
    #expect(ThinkingLevelMenu.levels(for: model) == ["minimal", "medium", "high", "xhigh", "max"])
    #expect(ThinkingLevelMenu.levels(for: AvailableModel(
        provider: "demo-provider", id: "demo-fixed-think", reasoning: false,
        availableThinkingLevels: ["high"], thinkingLevelMap: ["high": nil]
    )) == ["high"])
    #expect(ThinkingLevelMenu.levels(for: AvailableModel(
        provider: "demo-provider", id: "demo-plain", reasoning: false, thinkingLevelMap: ["max": "max"]
    )) == ["off"])
    #expect(ThinkingLevelMenu.levels(for: AvailableModel(
        provider: "demo-provider", id: "demo-reasoner", thinkingLevelMap: [:]
    )) == ["off", "minimal", "low", "medium", "high"])
    #expect(ThinkingLevelMenu.levels(for: AvailableModel(
        provider: "demo-provider", id: "demo-reasoner", reasoning: true
    )) == nil)
}

@Test func thinkingDisplayDistinguishesControllableAndAlwaysOnModels() {
    let controllable = ThinkingLevelDisplay.resolve(
        supportedLevels: [.off, .low, .high], currentLevel: "off", modelId: "demo-reasoner"
    )
    #expect(controllable.isInteractive)
    #expect(controllable.selectableLevels == [.off, .low, .high])
    #expect(controllable.valueText == "off")

    let adjustable = ThinkingLevelDisplay.resolve(
        supportedLevels: [.medium, .high], currentLevel: "high", modelId: "demo-reasoner"
    )
    #expect(adjustable.isInteractive)
    #expect(adjustable.selectableLevels == [.medium, .high])
    #expect(adjustable.valueText == "high (always on)")
    for staleLevel in ["off", "low", nil] {
        let display = ThinkingLevelDisplay.resolve(
            supportedLevels: [.medium, .high], currentLevel: staleLevel, modelId: "demo-reasoner"
        )
        #expect(display.valueText == "always on")
        #expect(display.isInteractive)
    }

    let fixed = ThinkingLevelDisplay.resolve(
        supportedLevels: [.high], currentLevel: "off", modelId: "demo-fixed-think"
    )
    #expect(!fixed.isInteractive)
    #expect(fixed.selectableLevels.isEmpty)
    #expect(fixed.valueText == "always on")
    #expect(fixed.tooltip != nil)
}

@Test(arguments: ["auto", "demo-provider/AUTO", "demo.auto", "demo-auto", "demo-provider/tier-fast", "demo-tier-fast", "demo-auto-fast"])
func routingAliasesReportThatTheBackendDecides(modelId: String) {
    let display = ThinkingLevelDisplay.resolve(supportedLevels: [.off], currentLevel: "off", modelId: modelId)
    #expect(display.valueText == "backend decides")
    #expect(display.tooltip == "Effective thinking depends on the routed backend model")
    #expect(!display.isInteractive)
    #expect(display.selectableLevels.isEmpty)
}

@Test func nonReasoningModelShowsNoneAndOffersNoThinkingCompletions() {
    let modelId = "demo-plain"
    #expect(!ThinkingLevelDisplay.isRoutingAlias(modelId: modelId))
    #expect(!ThinkingLevelDisplay.isRoutingAlias(modelId: "demo-automatic"))
    #expect(!ThinkingLevelDisplay.isRoutingAlias(modelId: nil))
    let display = ThinkingLevelDisplay.resolve(supportedLevels: [.off], currentLevel: "off", modelId: modelId)
    #expect(display.valueText == "none")
    #expect(display.tooltip == "This model does not support thinking")
    #expect(!display.isInteractive)

    var slash = SlashCommandSession()
    slash.update(text: "/thinking ", catalog: .empty, models: [], thinkingLevels: display.selectableLevels, isOnline: true)
    #expect(slash.items.isEmpty)
    let status = SessionStatus(modelId: modelId, modelReasoning: false, thinkingLevel: "off")
    #expect(StatusLineFormat.line(status, isOnline: true) == "thinking none")
    #expect(StatusLineFormat.items(status, thinkingDisplay: display, isOnline: false) == [.thinking("none")])
}

@Test func statusLineItemsMarkTheInteractiveCases() {
    let status = SessionStatus(
        modelName: "demo-opus-5.5",
        thinkingLevel: "off",
        isBashRunning: true,
        hasRunningSubagents: true,
        hasRegisteredCronJob: true,
        inputTokens: 257_000,
        cost: 0.29
    )
    let items = StatusLineFormat.items(status, isOnline: true)
    #expect(items.first == .model("demo-opus-5.5"))
    #expect(items.contains(.thinking("off")))
    #expect(items.contains(.activity("running bash")))
    #expect(items.contains(.subagents(nil)))
    #expect(items.contains(.cron("cron")))
    // The plain line is still the item texts joined.
    #expect(
        StatusLineFormat.line(status, isOnline: true) == items.map(\.text).joined(separator: " · ")
    )
    // Offline keeps the model item (read-only text in the UI) and drops the rest.
    let offline = StatusLineFormat.items(status, isOnline: false)
    #expect(offline == [.model("demo-opus-5.5")])
}

// MARK: - View-model: immediate switching, warning-only confirmation (#89)

@Test @MainActor func modelSwitchWithoutWindowViolationSendsImmediately() async throws {
    let dir = makeTempDir("pf-vm-model")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-opus-5.5", modelId: "demo-opus-5", thinkingLevel: "off")
        ),
    ])
    let status = FakeStatusController()
    status.configure(models: [
        AvailableModel(provider: "demo-provider", id: "demo-opus-5", name: "demo-opus-5.5"),
        AvailableModel(provider: "demo-alt", id: "demo-neon-4", name: "demo-neon-4"),
    ])
    let vm = makeStatusViewModel(
        lister: lister,
        attacher: FakeAttacher(snapshots: ["live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: nil)]),
        statusController: status,
        storeDir: dir
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    _ = await waitUntil { vm.connectionState == .attached }
    #expect(vm.selectedEntry?.isOnline == true)

    await vm.loadAvailableModels()
    #expect(vm.availableModels.count == 2)
    #expect(status.modelsFetchCount() == 1)

    // No context stats reported (older daemon) and no window on the model:
    // the switch is immediate, nothing is staged.
    let refreshesBefore = lister.callCount()
    await vm.switchModel(to: vm.availableModels[1])
    #expect(status.setModelCalls == [
        FakeStatusController.SetModelCall(
            activeSessionId: "live-alpha-1",
            provider: "demo-alt",
            modelId: "demo-neon-4"
        )
    ])
    // The roster refreshes right after success (no session event follows).
    #expect(lister.callCount() == refreshesBefore + 1)
    #expect(vm.pendingModelSwitch == nil)
    #expect(vm.statusActionError == nil)
    vm.stop()
}

@Test @MainActor func modelSwitchWithContextWindowViolationStagesWarningThenSendsOnConfirm() async throws {
    let dir = makeTempDir("pf-vm-model-warning")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-opus-5.5", modelId: "demo-opus-5", thinkingLevel: "off")
        ),
    ])
    let status = FakeStatusController()
    let flash = AvailableModel(provider: "demo-alt", id: "demo-flash-2", name: "demo-flash-2", contextWindow: 32_000)
    status.configure(
        models: [flash, AvailableModel(provider: "demo-alt", id: "demo-neon-4", name: "demo-neon-4")],
        stats: ContextStats(contextTokens: 90_000, contextWindow: 300_000)
    )
    let vm = makeStatusViewModel(
        lister: lister,
        attacher: FakeAttacher(snapshots: ["live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: nil)]),
        statusController: status,
        storeDir: dir
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    _ = await waitUntil { vm.connectionState == .attached && vm.contextStats != nil }

    // The target window (32k) is smaller than the current context (90k):
    // the warning is staged with both sizes, nothing is sent yet.
    await vm.switchModel(to: flash)
    #expect(vm.pendingModelSwitch?.toModel.id == "demo-flash-2")
    #expect(vm.pendingModelSwitch?.fromModelName == "demo-opus-5.5")
    #expect(vm.pendingModelSwitch?.contextTokens == 90_000)
    #expect(vm.pendingModelSwitch?.targetContextWindow == 32_000)
    #expect(status.setModelCalls.isEmpty)

    // Cancel: still nothing sent.
    vm.cancelModelSwitch()
    #expect(vm.pendingModelSwitch == nil)
    #expect(status.setModelCalls.isEmpty)

    // Stage again and confirm (the caller passes what it captured at tap
    // time): set_model goes out with the provider/id pair, then the roster
    // refreshes.
    await vm.switchModel(to: flash)
    let refreshesBefore = lister.callCount()
    await vm.confirmModelSwitch(vm.pendingModelSwitch)
    #expect(status.setModelCalls == [
        FakeStatusController.SetModelCall(
            activeSessionId: "live-alpha-1",
            provider: "demo-alt",
            modelId: "demo-flash-2"
        )
    ])
    #expect(lister.callCount() == refreshesBefore + 1)
    #expect(vm.pendingModelSwitch == nil)
    #expect(vm.statusActionError == nil)
    vm.stop()
}

@Test @MainActor func modelSwitchWithUnknownWindowOrContextSendsImmediately() async throws {
    let dir = makeTempDir("pf-vm-model-unknown")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-opus-5.5", modelId: "demo-opus-5", thinkingLevel: "off")
        ),
    ])
    let status = FakeStatusController()
    let flash = AvailableModel(provider: "demo-alt", id: "demo-flash-2", contextWindow: 32_000)
    let neon = AvailableModel(provider: "demo-alt", id: "demo-neon-4")
    status.configure(models: [flash, neon], stats: ContextStats(contextTokens: 90_000, contextWindow: 300_000))
    let vm = makeStatusViewModel(
        lister: lister,
        attacher: FakeAttacher(snapshots: ["live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: nil)]),
        statusController: status,
        storeDir: dir
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    _ = await waitUntil { vm.connectionState == .attached && vm.contextStats != nil }

    // A model without a reported window never blocks the switch, even though
    // the current context (90k) is large.
    await vm.switchModel(to: neon)
    #expect(status.setModelCalls.count == 1)
    #expect(vm.pendingModelSwitch == nil)

    // A windowed model with no context stats reported (older daemon)
    // switches immediately too.
    status.configure(stats: nil)
    await vm.loadContextStats()
    #expect(vm.contextStats == nil)
    await vm.switchModel(to: flash)
    #expect(status.setModelCalls.count == 2)
    #expect(vm.pendingModelSwitch == nil)
    #expect(vm.statusActionError == nil)
    vm.stop()
}

@Test @MainActor func thinkingChangeSendsImmediately() async throws {
    let dir = makeTempDir("pf-vm-thinking")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-opus-5.5", thinkingLevel: "off")
        ),
    ])
    let status = FakeStatusController()
    let vm = makeStatusViewModel(
        lister: lister,
        attacher: FakeAttacher(snapshots: [
            "live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: ["off", "low", "high"]),
        ]),
        statusController: status,
        storeDir: dir
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    _ = await waitUntil { vm.connectionState == .attached }

    // The menu is limited to the snapshot's levels, in canonical order.
    #expect(vm.supportedThinkingLevels == [.off, .low, .high])

    // The level change is non-destructive: it is sent immediately, no dialog.
    let refreshesBefore = lister.callCount()
    await vm.setThinkingLevel(to: .high)
    #expect(status.setThinkingCalls == [
        FakeStatusController.SetThinkingCall(activeSessionId: "live-alpha-1", level: "high")
    ])
    #expect(lister.callCount() == refreshesBefore + 1)
    #expect(vm.statusActionError == nil)
    vm.stop()
}

@Test @MainActor func thinkingMenuFallsBackToOffOnlyForNonReasoningModels() async throws {
    let dir = makeTempDir("pf-vm-thinking-off")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(
                modelName: "demo-glm-5.3",
                modelId: "demo-glm-5",
                modelReasoning: false,
                thinkingLevel: "high"
            )
        ),
    ])
    let vm = makeStatusViewModel(
        lister: lister,
        attacher: FakeAttacher(snapshots: [
            "live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: nil),
        ]),
        statusController: FakeStatusController(),
        storeDir: dir
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    _ = await waitUntil { vm.connectionState == .attached }
    // No snapshot levels and reasoning:false: the readout is not interactive.
    #expect(vm.supportedThinkingLevels == [.off])
    vm.stop()
}

@Test @MainActor func modelSwitchUsesCatalogueLevelsWhenResponseOmitsMetadata() async throws {
    let dir = makeTempDir("pf-vm-thinking-catalogue")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1", sessionId: "fake-session-alpha", activity: "idle", hasLiveWorker: true,
            status: SessionStatus(modelId: "demo-reasoner", thinkingLevel: "off")
        ),
    ])
    let attacher = FakeAttacher(snapshots: [
        "live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: ["off", "low"]),
    ])
    let vm = makeStatusViewModel(lister: lister, attacher: attacher, statusController: FakeStatusController(), storeDir: dir)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })
    let originalHandle = try #require(attacher.handle())
    #expect(vm.supportedThinkingLevels == [.off, .low])

    await vm.switchModel(to: AvailableModel(
        provider: "demo-provider", id: "demo-fixed-think", availableThinkingLevels: ["high"]
    ))
    #expect(vm.availableThinkingLevels == ["high"])
    #expect(vm.supportedThinkingLevels == [.high])
    #expect(vm.thinkingDisplay.valueText == "always on")
    #expect(attacher.handle() === originalHandle)
}

@Test @MainActor func legacyModelSwitchReattachesToRefreshThinkingLevels() async throws {
    let dir = makeTempDir("pf-vm-thinking-legacy")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1", sessionId: "fake-session-alpha", activity: "idle", hasLiveWorker: true,
            status: SessionStatus(modelId: "demo-reasoner", thinkingLevel: "off")
        ),
    ])
    let attacher = FakeAttacher(snapshots: [
        "live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: ["off", "low"]),
    ])
    let vm = makeStatusViewModel(lister: lister, attacher: attacher, statusController: FakeStatusController(), storeDir: dir)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })
    let originalHandle = try #require(attacher.handle())
    #expect(vm.availableThinkingLevels == ["off", "low"])

    attacher.setSnapshot(
        snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: ["medium", "high"]), for: "live-alpha-1"
    )
    await vm.switchModel(to: AvailableModel(provider: "demo-provider", id: "demo-legacy"))
    #expect(await waitUntil { vm.availableThinkingLevels == ["medium", "high"] })
    #expect(vm.supportedThinkingLevels == [.medium, .high])
    #expect(vm.thinkingDisplay.valueText == "always on")
    #expect(attacher.handle() !== originalHandle)
    #expect(vm.selectedEntry?.activeSessionId == "live-alpha-1")
}

@Test @MainActor func daemonRefusalShowsInlineErrorAndKeepsRoster() async throws {
    let dir = makeTempDir("pf-vm-refusal")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-opus-5.5", thinkingLevel: "off")
        ),
    ])
    let status = FakeStatusController()
    status.configure(
        models: [AvailableModel(provider: "demo-alt", id: "demo-neon-4")],
        setModelFailure: "simulated refusal",
        setThinkingFailure: "simulated thinking refusal"
    )
    let vm = makeStatusViewModel(
        lister: lister,
        attacher: FakeAttacher(snapshots: ["live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: nil)]),
        statusController: status,
        storeDir: dir
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    _ = await waitUntil { vm.connectionState == .attached }
    await vm.loadAvailableModels()

    // set_model refused (sent immediately, no window on the model): error
    // shown inline, roster not refreshed.
    let refreshesBefore = lister.callCount()
    await vm.switchModel(to: vm.availableModels[0])
    #expect(vm.statusActionError?.contains("simulated refusal") == true)
    #expect(lister.callCount() == refreshesBefore)
    vm.clearStatusActionError()
    #expect(vm.statusActionError == nil)

    // set_thinking_level refused: same.
    await vm.setThinkingLevel(to: .medium)
    #expect(vm.statusActionError?.contains("simulated thinking refusal") == true)
    vm.stop()
}

@Test @MainActor func offlineEntriesNeverQueryOrSwitch() async throws {
    let dir = makeTempDir("pf-vm-offline")
    let lister = CountingLister(sessions: [])
    let status = FakeStatusController()
    let vm = makeStatusViewModel(
        lister: lister,
        attacher: FakeAttacher(),
        statusController: status,
        storeDir: dir
    )
    await vm.refreshNow()
    // bot-alpha's worker is not live: the entry is offline.
    #expect(vm.selectedEntry?.isOnline == false)

    await vm.loadAvailableModels()
    #expect(vm.availableModels.isEmpty)
    #expect(status.modelsFetchCount() == 0)
    await vm.switchModel(to: AvailableModel(provider: "demo-alt", id: "demo-neon-4"))
    #expect(vm.pendingModelSwitch == nil)
    await vm.setThinkingLevel(to: .high)
    #expect(status.setThinkingCalls.isEmpty)
    await vm.loadHeartbeats()
    #expect(status.heartbeatFetchCount() == 0)
    vm.stop()
}

// MARK: - View-model: dialog dismissal vs. deferred confirm (issues #87, #89)

@Test @MainActor func confirmedSwitchSurvivesDialogDismissalRace() async throws {
    let dir = makeTempDir("pf-vm-dismiss-race")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-opus-5.5", modelId: "demo-opus-5", thinkingLevel: "off")
        ),
    ])
    let status = FakeStatusController()
    let flash = AvailableModel(provider: "demo-alt", id: "demo-flash-2", contextWindow: 32_000)
    status.configure(
        models: [flash, AvailableModel(provider: "demo-alt", id: "demo-neon-4")],
        stats: ContextStats(contextTokens: 90_000, contextWindow: 300_000)
    )
    let vm = makeStatusViewModel(
        lister: lister,
        attacher: FakeAttacher(snapshots: ["live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: nil)]),
        statusController: status,
        storeDir: dir
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    _ = await waitUntil { vm.connectionState == .attached && vm.contextStats != nil }

    // The exact view sequence when the warning dialog's button is tapped
    // (only a window violation stages a pending switch now): the button
    // captures the staged switch synchronously, then SwiftUI dismisses the
    // dialog — the isPresented binding's set(false) cancels the staged
    // switch — and only then does the deferred Task run.
    await vm.switchModel(to: flash)
    let captured = vm.pendingModelSwitch
    vm.cancelModelSwitch()  // what the dismissal binding does
    #expect(vm.pendingModelSwitch == nil)
    await vm.confirmModelSwitch(captured)
    #expect(status.setModelCalls.count == 1)
    #expect(vm.statusActionError == nil)
    #expect(vm.pendingModelSwitch == nil)

    // Without a captured value (nothing staged at tap time), nothing is sent.
    await vm.confirmModelSwitch(nil)
    #expect(status.setModelCalls.count == 1)
    vm.stop()
}

// MARK: - View-model: model menu identity and checkmark (issue #87)

@Test func modelIdentityIsTheProviderIDPairNotTheBareID() {
    // Two providers serve the same model id with different names: the bare
    // id is not an identity; the provider/id pair is (set_model needs both).
    let a = AvailableModel(provider: "demo-provider", id: "demo-echo-1", name: "demo-echo-one")
    let b = AvailableModel(provider: "demo-alt", id: "demo-echo-1", name: "demo-alt-echo-one")
    #expect(a != b)
    #expect(a.modelID == "demo-provider/demo-echo-1")
    #expect(b.modelID == "demo-alt/demo-echo-1")
    #expect(a.modelID != b.modelID)
    #expect(Set([a, b].map(\.modelID)).count == 2)
}

@Test @MainActor func modelCheckmarkMatchesTheRosterProviderIDPair() async throws {
    let dir = makeTempDir("pf-vm-checkmark")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(
                modelName: "demo-echo-one",
                modelId: "demo-echo-1",
                modelProvider: "demo-provider",
                thinkingLevel: "off"
            )
        ),
    ])
    let status = FakeStatusController()
    let echoAlt = AvailableModel(provider: "demo-alt", id: "demo-echo-1", name: "demo-alt-echo-one")
    let echoProvider = AvailableModel(provider: "demo-provider", id: "demo-echo-1", name: "demo-echo-one")
    status.configure(models: [echoProvider, echoAlt])
    let vm = makeStatusViewModel(
        lister: lister,
        attacher: FakeAttacher(snapshots: ["live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: nil)]),
        statusController: status,
        storeDir: dir
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    _ = await waitUntil { vm.connectionState == .attached }
    await vm.loadAvailableModels()

    // The roster row carries the provider/id pair, so the checkmark singles
    // out the current row even though another provider serves the same id.
    #expect(vm.isCurrentModel(echoProvider))
    #expect(!vm.isCurrentModel(echoAlt))
    #expect(!vm.isCurrentModel(AvailableModel(provider: "demo-alt", id: "demo-neon-4")))

    // After a switch the refreshed roster row carries the new pair (the
    // daemon sends no event; the app refreshes the roster itself), and the
    // checkmark follows it.
    lister.setSessions([
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(
                modelName: "demo-alt-echo-one",
                modelId: "demo-echo-1",
                modelProvider: "demo-alt",
                thinkingLevel: "off"
            )
        ),
    ])
    await vm.switchModel(to: echoAlt)
    #expect(vm.isCurrentModel(echoAlt))
    #expect(!vm.isCurrentModel(echoProvider))

    // An older row without a provider falls back to the bare id: both
    // providers serving that id match then.
    lister.setSessions([
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-echo-one", modelId: "demo-echo-1", thinkingLevel: "off")
        ),
    ])
    await vm.refreshNow()
    #expect(vm.isCurrentModel(echoAlt))
    #expect(vm.isCurrentModel(echoProvider))
    vm.stop()
}

// MARK: - View-model: switching rows mid-fetch

@Test @MainActor func switchingRowsDuringASlowFetchKeepsEntriesDataApart() async throws {
    let dir = makeTempDir("pf-vm-slow-fetch")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-opus-5.5", thinkingLevel: "off")
        ),
        DaemonSessionInfo(
            activeSessionId: "live-beta-1",
            sessionId: "fake-session-beta",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-glm-5.3", thinkingLevel: "low")
        ),
    ])
    let status = FakeStatusController()
    status.configure(
        models: [AvailableModel(provider: "demo-alt", id: "demo-neon-4")],
        modelsDelayNanos: 300_000_000
    )
    let fleetFile = writeFleetJSON(
        dir,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
            {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"}
            """#
    )
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: FakeAttacher(snapshots: [
            "live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: nil),
            "live-beta-1": snapshotWithThinkingLevels(sessionId: "live-beta-1", levels: nil),
        ]),
        statusController: status
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    _ = await waitUntil { vm.connectionState == .attached }

    // The heartbeat popover is open and a slow models fetch for bot-alpha is
    // in flight when the user switches to bot-beta.
    vm.setHeartbeatPopoverOpen(true)
    let fetch = Task { await vm.loadAvailableModels() }
    try? await Task.sleep(nanoseconds: 100_000_000)
    vm.select("bot-beta")
    _ = await waitUntil { vm.connectionState == .attached }
    #expect(vm.selectedEntry?.key == "bot-beta")
    // Row switches reset per-entry state, the popover flag included.
    #expect(vm.isHeartbeatPopoverOpen == false)

    // bot-alpha's models land after the switch: they must not be applied to
    // bot-beta's status line.
    _ = await fetch.value
    #expect(vm.availableModels.isEmpty)
    #expect(vm.modelsError == nil)
    vm.stop()
}

// MARK: - View-model: heartbeats in the status bar (issues #38, #111)

@Test @MainActor func heartbeatsFetchProactivelyAndFollowChangeBroadcastsLive() async throws {
    let dir = makeTempDir("pf-vm-popovers")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-opus-5.5", thinkingLevel: "off")
        ),
    ])
    let status = FakeStatusController()
    status.configure(
        jobs: [
            HeartbeatJob(
                label: "demo-check",
                scheduleExpression: "*/5 * * * *",
                status: "active",
                deliveryMode: "steer",
                runCount: 42,
                prompt: "Check the fake demo metrics and report only what changed."
            )
        ],
        children: [
            SubagentChild(
                sessionName: "research-worker",
                model: "demo-provider/demo-glm-5.3",
                status: "running",
                durationMs: 84_000,
                label: "Collect fake release notes for the demo."
            )
        ]
    )
    let attacher = FakeAttacher(snapshots: [
        "live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: nil)
    ])
    let vm = makeStatusViewModel(
        lister: lister,
        attacher: attacher,
        statusController: status,
        storeDir: dir
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    _ = await waitUntil { vm.connectionState == .attached }

    // Selecting the online row already fetched its heartbeats proactively
    // (issue #111) — the roster row above reports no registered cron job.
    _ = await waitUntil { vm.heartbeatJobs.count == 1 }
    #expect(vm.isHeartbeatPopoverOpen == false)
    #expect(vm.heartbeatJobs.first?.label == "demo-check")

    // Heartbeats popover: opening it refetches (run counts stay fresh).
    let beforeOpen = status.heartbeatFetchCount()
    vm.setHeartbeatPopoverOpen(true)
    _ = await waitUntil { status.heartbeatFetchCount() > beforeOpen }

    // A bare heartbeats_changed broadcast refetches while the popover is open.
    let fetchesBefore = status.heartbeatFetchCount()
    attacher.handle()?.sendEvent(
        DaemonEventFrame(type: "heartbeats_changed", value: jsonValue(#"{"type":"heartbeats_changed"}"#))
    )
    _ = await waitUntil { status.heartbeatFetchCount() == fetchesBefore + 1 }

    // With the popover closed, the same broadcast still refetches: the status
    // bar's ⏱ item follows live (issue #111). The daemon reports the job gone.
    vm.setHeartbeatPopoverOpen(false)
    let closedCount = status.heartbeatFetchCount()
    status.setJobs([], for: "live-alpha-1")
    attacher.handle()?.sendEvent(
        DaemonEventFrame(type: "heartbeats_changed", value: jsonValue(#"{"type":"heartbeats_changed"}"#))
    )
    _ = await waitUntil { status.heartbeatFetchCount() > closedCount }
    _ = await waitUntil { vm.heartbeatJobs.isEmpty }

    // Closing the session clears the heartbeats right away (issue #111): the
    // roster stops listing the worker, so the row goes offline for good.
    lister.setSessions([])
    attacher.handle()?.sendEvent(
        DaemonEventFrame(
            type: "session_closed",
            value: jsonValue(#"{"type":"session_closed","activeSessionId":"live-alpha-1","reason":"evicted"}"#)
        )
    )
    _ = await waitUntil { vm.connectionState == .offline }
    #expect(vm.heartbeatJobs.isEmpty)
    #expect(vm.heartbeatError == nil)

    vm.stop()
}

@Test @MainActor func switchingRowsDoesNotLeakASlowHeartbeatFetch() async throws {
    let dir = makeTempDir("pf-vm-heartbeat-leak")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-opus-5.5", thinkingLevel: "off")
        ),
        DaemonSessionInfo(
            activeSessionId: "live-beta-1",
            sessionId: "fake-session-beta",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-glm-5.3", thinkingLevel: "low")
        ),
    ])
    let status = FakeStatusController()
    status.setJobs(
        [HeartbeatJob(label: "alpha-watch", scheduleExpression: "*/5 * * * *")],
        for: "live-alpha-1"
    )
    status.setJobs(
        [HeartbeatJob(label: "beta-watch", scheduleExpression: "0 * * * *")],
        for: "live-beta-1"
    )
    status.setHeartbeatsDelay(300_000_000, for: "live-alpha-1")
    let fleetFile = writeFleetJSON(
        dir,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
            {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"}
            """#
    )
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: FakeAttacher(snapshots: [
            "live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: nil),
            "live-beta-1": snapshotWithThinkingLevels(sessionId: "live-beta-1", levels: nil),
        ]),
        statusController: status
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    _ = await waitUntil { vm.connectionState == .attached }

    // bot-alpha's slow `cron_list` (fired by the select) is in flight when
    // the user switches to bot-beta.
    _ = await waitUntil { status.heartbeatFetchCount() >= 1 }
    vm.select("bot-beta")
    _ = await waitUntil { vm.connectionState == .attached }

    // bot-beta's own fetch answers quickly; bot-alpha's late response must
    // never land on bot-beta's status line (issue #111).
    _ = await waitUntil { vm.heartbeatJobs.map(\.label) == ["beta-watch"] }
    try? await Task.sleep(nanoseconds: 500_000_000)
    #expect(vm.heartbeatJobs.map(\.label) == ["beta-watch"])
    #expect(vm.heartbeatError == nil)
    vm.stop()
}

// MARK: - End-to-end over the fake Unix socket

@Test func statusControllerSpeaksTheWireAgainstTheFakeDaemon() async throws {
    let server = try DemoDaemonServer(
        sessions: [
            DemoSession(
                activeSessionId: "fake-session-alpha",
                sessionName: "bot-alpha",
                status: SessionStatus(
                    modelName: "demo-opus-5.5",
                    modelId: "demo-opus-5",
                    modelReasoning: true,
                    thinkingLevel: "off"
                ),
                heartbeats: [
                    HeartbeatJob(
                        label: "demo-check",
                        scheduleExpression: "*/5 * * * *",
                        nextRunAt: Date().addingTimeInterval(120),
                        status: "active",
                        deliveryMode: "steer",
                        runCount: 42,
                        prompt: "Check the fake demo metrics."
                    )
                ],
                children: [
                    SubagentChild(
                        sessionName: "research-worker",
                        model: "demo-provider/demo-glm-5.3",
                        status: "running",
                        durationMs: 84_000,
                        label: "Collect fake release notes for the demo."
                    )
                ]
            ),
        ],
        enablePeriodicDemoEvents: false
    )
    defer { server.stop() }

    let controller = DaemonStatusController(socketPath: server.socketPath)

    // get_available_models: the fake catalogue decodes, window included.
    let models = try await controller.availableModels(activeSessionId: "fake-session-alpha")
    let reasoner = try #require(models.first { $0.id == "demo-reasoner" })
    #expect(ThinkingLevelMenu.levels(for: reasoner) == ["medium", "high", "max"])
    let fixed = try #require(models.first { $0.id == "demo-fixed-think" })
    #expect(fixed.availableThinkingLevels == ["high"])
    #expect(models.contains { $0.provider == "demo-provider" && $0.id == "demo-opus-5" })
    // The small-window model carries its contextWindow (the #89 warning path).
    #expect(
        models.first { $0.id == "demo-flash-2" }?.contextWindow == 32_000
    )
    // The duplicate id under two providers is served as two distinct models.
    #expect(models.filter { $0.id == "demo-echo-1" }.count == 2)
    #expect(models.filter { $0.id == "demo-echo-1" }.map(\.modelID) == [
        "demo-provider/demo-echo-1", "demo-alt/demo-echo-1",
    ])

    // set_model: the wire carries the provider/id pair, and the roster row
    // reflects the new model right after (the daemon sends no event).
    let newModel = try await controller.setModel(
        activeSessionId: "fake-session-alpha",
        provider: "demo-alt",
        modelId: "demo-neon-4"
    )
    #expect(newModel.id == "demo-neon-4")
    let recorded = server.recordedStatusCommands()["set_model"]?.first
    #expect(recorded?["activeSessionId"]?.stringValue == "fake-session-alpha")
    #expect(recorded?["provider"]?.stringValue == "demo-alt")
    #expect(recorded?["modelId"]?.stringValue == "demo-neon-4")

    let lister = DaemonSessionLister(socketPath: server.socketPath)
    let sessions = try await lister.listSessions()
    #expect(
        sessions.first { $0.activeSessionId == "fake-session-alpha" }?.status?.modelName == "demo-neon-4"
    )

    // set_thinking_level, cron_list, get_rlm_children over the same wire.
    try await controller.setThinkingLevel(activeSessionId: "fake-session-alpha", level: "high")
    let thinking = server.recordedStatusCommands()["set_thinking_level"]?.first
    #expect(thinking?["level"]?.stringValue == "high")

    let jobs = try await controller.heartbeats(activeSessionId: "fake-session-alpha")
    #expect(jobs.count == 1)
    #expect(jobs.first?.label == "demo-check")
    #expect(jobs.first?.scheduleExpression == "*/5 * * * *")
    #expect(jobs.first?.deliveryMode == "steer")
    #expect(jobs.first?.runCount == 42)
    #expect(jobs.first?.prompt == "Check the fake demo metrics.")

    let children = try await controller.subagents(activeSessionId: "fake-session-alpha")
    #expect(children.count == 1)
    #expect(children.first?.sessionName == "research-worker")
    #expect(children.first?.durationMs == 84_000)

    // A refusal surfaces as an error, not a crash.
    server.setSetModelFailure("simulated refusal")
    do {
        _ = try await controller.setModel(
            activeSessionId: "fake-session-alpha",
            provider: "demo-alt",
            modelId: "demo-neon-4"
        )
        Issue.record("set_model should have thrown")
    } catch let error as DaemonClient.ClientError {
        guard case let .daemonRefusal(command, message) = error else {
            Issue.record("unexpected error kind")
            return
        }
        #expect(command == "set_model")
        #expect(message?.contains("simulated refusal") == true)
    }
}

@Test @MainActor func endToEndModelSwitchAndHeartbeatPopoverOverFakeSocket() async throws {
    let dir = makeTempDir("pf-e2e-status")
    let env = try DemoEnvironment(
        agentDirectory: dir,
        resetFleetFile: true,
        enablePeriodicDemoEvents: false
    )
    defer { env.stop() }

    let vm = env.makeViewModel(foregroundInterval: 60, backgroundInterval: 60)
    await vm.refreshNow()

    // 1. Model menu: bot-alpha offers the fake catalogue; switching to the
    // fake Neon model refreshes the roster and the status line follows.
    vm.select("bot-alpha")
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)

    await vm.loadAvailableModels()
    #expect(vm.availableModels.contains { $0.id == "demo-neon-4" })
    #expect(vm.supportedThinkingLevels == [.off, .low, .high])

    guard let neon = vm.availableModels.first(where: { $0.id == "demo-neon-4" }) else {
        Issue.record("fake catalogue should contain the Neon model")
        return
    }
    // Neon reports no contextWindow, so the switch is immediate (issue #89):
    // no pending confirmation, set_model straight out.
    await vm.switchModel(to: neon)
    #expect(vm.pendingModelSwitch == nil)
    let switched = await waitUntil { vm.selectedEntry?.status?.modelName == "demo-neon-4" }
    #expect(switched)
    #expect(vm.statusActionError == nil)
    // The refreshed roster row carries the provider/id pair, so the menu's
    // checkmark follows the switch.
    #expect(vm.isCurrentModel(neon))

    // The set_model response carries a level map. Pass an older catalogue row
    // with conflicting levels to verify the response takes precedence.
    let reasoner = try #require(vm.availableModels.first { $0.id == "demo-reasoner" })
    await vm.switchModel(to: AvailableModel(
        provider: reasoner.provider, id: reasoner.id, availableThinkingLevels: ["off", "low"]
    ))
    #expect(vm.connectionState == .attached)
    #expect(vm.isCurrentModel(reasoner))
    #expect(vm.availableThinkingLevels == ["medium", "high", "max"])
    #expect(vm.supportedThinkingLevels == [.medium, .high, .max])
    #expect(vm.selectedEntry?.status?.thinkingLevel == "medium")
    #expect(vm.thinkingDisplay.valueText == "medium (always on)")

    let routingAlias = try #require(vm.availableModels.first { $0.id == "demo-auto" })
    await vm.switchModel(to: routingAlias)
    #expect(vm.availableThinkingLevels == ["off"])
    #expect(vm.thinkingDisplay.valueText == "backend decides")
    #expect(!vm.thinkingDisplay.isInteractive)

    // The small-window model (32k) against bot-alpha's context (90k): the
    // warning is staged with both sizes and nothing is sent until confirmed.
    guard let flash = vm.availableModels.first(where: { $0.id == "demo-flash-2" }) else {
        Issue.record("fake catalogue should contain the small-window model")
        return
    }
    let setModelBefore = env.server.recordedStatusCommands()["set_model"]?.count ?? 0
    await vm.switchModel(to: flash)
    #expect(vm.pendingModelSwitch?.toModel.id == "demo-flash-2")
    #expect(vm.pendingModelSwitch?.contextTokens == 90_000)
    #expect(vm.pendingModelSwitch?.targetContextWindow == 32_000)
    #expect((env.server.recordedStatusCommands()["set_model"]?.count ?? 0) == setModelBefore)
    await vm.confirmModelSwitch(vm.pendingModelSwitch)
    let flashed = await waitUntil { vm.selectedEntry?.status?.modelName == "demo-flash-2" }
    #expect(flashed)
    #expect(vm.pendingModelSwitch == nil)

    // 3. set_model refusal: error line appears, roster keeps the old model.
    env.server.setSetModelFailure("simulated refusal")
    await vm.switchModel(to: neon)
    #expect(vm.statusActionError?.contains("simulated refusal") == true)
    #expect(vm.selectedEntry?.status?.modelName == "demo-flash-2")
    env.server.setSetModelFailure(nil)

    // 4. Heartbeats popover for bot-beta: fetch on open, refetch when the
    // daemon broadcasts heartbeats_changed while open.
    vm.select("bot-beta")
    let betaAttached = await waitUntil { vm.connectionState == .attached }
    #expect(betaAttached)
    let cronBefore = env.server.recordedStatusCommands()["cron_list"]?.count ?? 0

    vm.setHeartbeatPopoverOpen(true)
    let fetched = await waitUntil {
        (env.server.recordedStatusCommands()["cron_list"]?.count ?? 0) > cronBefore
    }
    #expect(fetched)
    let jobsLoaded = await waitUntil { vm.heartbeatJobs.count == 2 }
    #expect(jobsLoaded)
    #expect(vm.heartbeatJobs.first?.label == "demo-check")
    #expect(vm.heartbeatJobs.first?.scheduleExpression == "*/5 * * * *")

    env.server.pushHeartbeatsChanged()
    let refetched = await waitUntil {
        (env.server.recordedStatusCommands()["cron_list"]?.count ?? 0) > cronBefore + 1
    }
    #expect(refetched)
    // The refetch keeps the list mounted (no reset while the popover is open).
    #expect(vm.heartbeatJobs.count == 2)

    vm.stop()
}

// MARK: - View-model: the context item (issue #42)

/// A `session_event` frame for the fake attacher's live handle, with a fresh
/// sequence number so the conversation model accepts it.
@MainActor private var nextFakeSequence: UInt64 = 100

@MainActor
private func sessionEventFrame(_ type: String, activeSessionId: String) -> DaemonEventFrame {
    nextFakeSequence += 1
    let raw = #"{"type":"session_event","activeSessionId":"\#(activeSessionId)","event":{"type":"\#(type)"},"meta":{"sequence":\#(nextFakeSequence),"cursor":{"generation":"g1","sequence":\#(nextFakeSequence)}}}"#
    return DaemonEventFrame(type: "session_event", value: jsonValue(raw))
}

@Test @MainActor func contextStatsFetchOnSelectAndAfterAttach() async throws {
    let dir = makeTempDir("pf-vm-ctx-select")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-opus-5.5", thinkingLevel: "off")
        ),
    ])
    let status = FakeStatusController()
    status.configure(stats: ContextStats(contextTokens: 103_000, contextWindow: 300_000))
    let vm = makeStatusViewModel(
        lister: lister,
        attacher: FakeAttacher(snapshots: ["live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: nil)]),
        statusController: status,
        storeDir: dir
    )
    await vm.refreshNow()
    // Selecting the online entry fetches its context size right away, and the
    // attach that follows refetches it after the snapshot (issue #42).
    vm.select("bot-alpha")
    _ = await waitUntil { status.statsFetchCount() >= 1 }
    _ = await waitUntil { vm.connectionState == .attached }
    _ = await waitUntil { status.statsFetchCount() >= 2 }
    #expect(vm.contextStats == ContextStats(contextTokens: 103_000, contextWindow: 300_000))
    vm.stop()
}

@Test @MainActor func contextStatsRefetchOnTurnEndAgentEndAndCompactionOnly() async throws {
    let dir = makeTempDir("pf-vm-ctx-events")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-opus-5.5", thinkingLevel: "off")
        ),
    ])
    let status = FakeStatusController()
    status.configure(stats: ContextStats(contextTokens: 90_000, contextWindow: 300_000))
    let attacher = FakeAttacher(snapshots: [
        "live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: nil)
    ])
    let vm = makeStatusViewModel(
        lister: lister,
        attacher: attacher,
        statusController: status,
        storeDir: dir
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    _ = await waitUntil { vm.connectionState == .attached }
    let afterAttach = status.statsFetchCount()

    // turn_end refetches.
    attacher.handle()?.sendEvent(sessionEventFrame("turn_end", activeSessionId: "live-alpha-1"))
    _ = await waitUntil { status.statsFetchCount() == afterAttach + 1 }

    // agent_end refetches.
    attacher.handle()?.sendEvent(sessionEventFrame("agent_end", activeSessionId: "live-alpha-1"))
    _ = await waitUntil { status.statsFetchCount() == afterAttach + 2 }

    // compaction events refetch.
    attacher.handle()?.sendEvent(sessionEventFrame("compaction_start", activeSessionId: "live-alpha-1"))
    _ = await waitUntil { status.statsFetchCount() == afterAttach + 3 }
    attacher.handle()?.sendEvent(sessionEventFrame("compaction_end", activeSessionId: "live-alpha-1"))
    _ = await waitUntil { status.statsFetchCount() == afterAttach + 4 }

    // Streaming deltas and other events do not: no polling loop.
    attacher.handle()?.sendEvent(sessionEventFrame("message_update", activeSessionId: "live-alpha-1"))
    attacher.handle()?.sendEvent(sessionEventFrame("message_end", activeSessionId: "live-alpha-1"))
    try? await Task.sleep(nanoseconds: 400_000_000)
    #expect(status.statsFetchCount() == afterAttach + 4)
    vm.stop()
}

@Test @MainActor func contextStatsRefetchMatchesCompactionEventsExactly() {
    // Turn boundaries and compaction_* events refetch (issue #42); the
    // compaction match is a prefix, not a loose substring (issue #61).
    #expect(FleetViewModel.refetchesContextStats("turn_end"))
    #expect(FleetViewModel.refetchesContextStats("agent_end"))
    #expect(FleetViewModel.refetchesContextStats("compaction_start"))
    #expect(FleetViewModel.refetchesContextStats("compaction_end"))
    #expect(!FleetViewModel.refetchesContextStats("post_compaction_merge"))
    #expect(!FleetViewModel.refetchesContextStats("message_end"))
}

@Test @MainActor func contextStatsTurnEndAndAgentEndPairFetchesOnce() async throws {
    let dir = makeTempDir("pf-vm-ctx-pair")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-opus-5.5", thinkingLevel: "off")
        ),
    ])
    let status = FakeStatusController()
    status.configure(stats: ContextStats(contextTokens: 90_000, contextWindow: 300_000))
    let attacher = FakeAttacher(snapshots: [
        "live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: nil)
    ])
    let vm = makeStatusViewModel(
        lister: lister,
        attacher: attacher,
        statusController: status,
        storeDir: dir
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    _ = await waitUntil { vm.connectionState == .attached }
    let afterAttach = status.statsFetchCount()

    // A turn boundary reports turn_end and agent_end back to back; the
    // debounced fetch serves the pair with one request (issue #61).
    attacher.handle()?.sendEvent(sessionEventFrame("turn_end", activeSessionId: "live-alpha-1"))
    attacher.handle()?.sendEvent(sessionEventFrame("agent_end", activeSessionId: "live-alpha-1"))
    _ = await waitUntil { status.statsFetchCount() == afterAttach + 1 }
    try? await Task.sleep(nanoseconds: 400_000_000)
    #expect(status.statsFetchCount() == afterAttach + 1)
    vm.stop()
}

@Test @MainActor func contextStatsHiddenForOlderDaemonsErrorsAndOffline() async throws {
    let dir = makeTempDir("pf-vm-ctx-hidden")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-opus-5.5", thinkingLevel: "off")
        ),
    ])
    let status = FakeStatusController()
    // Older daemon: the response has no contextUsage (the fake returns nil).
    status.configure(stats: nil)
    let vm = makeStatusViewModel(
        lister: lister,
        attacher: FakeAttacher(snapshots: ["live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: nil)]),
        statusController: status,
        storeDir: dir
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    _ = await waitUntil { vm.connectionState == .attached }
    _ = await waitUntil { status.statsFetchCount() >= 2 }
    #expect(vm.contextStats == nil)

    // A refusal (or transport error) also just hides the item, no error line.
    status.configure(statsFailure: "simulated stats refusal")
    await vm.loadContextStats()
    #expect(vm.contextStats == nil)
    #expect(vm.statusActionError == nil)

    // An offline entry never queries at all.
    let offlineLister = CountingLister(sessions: [])
    let offlineStatus = FakeStatusController()
    let vmOffline = makeStatusViewModel(
        lister: offlineLister,
        attacher: FakeAttacher(),
        statusController: offlineStatus,
        storeDir: makeTempDir("pf-vm-ctx-offline")
    )
    await vmOffline.refreshNow()
    #expect(vmOffline.selectedEntry?.isOnline == false)
    await vmOffline.loadContextStats()
    #expect(vmOffline.contextStats == nil)
    #expect(offlineStatus.statsFetchCount() == 0)
    vm.stop()
    vmOffline.stop()
}

@Test @MainActor func contextStatsNeverLeaksAcrossRowSwitches() async throws {
    let dir = makeTempDir("pf-vm-ctx-switch")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-opus-5.5", thinkingLevel: "off")
        ),
        DaemonSessionInfo(
            activeSessionId: "live-gamma-1",
            sessionId: "fake-session-gamma",
            activity: "idle",
            hasLiveWorker: true,
            status: nil
        ),
    ])
    let status = FakeStatusController()
    // Only bot-alpha's session reports contextUsage; bot-gamma's response
    // omits it (older daemon), so its item must stay hidden.
    status.setStats(ContextStats(contextTokens: 103_000, contextWindow: 300_000), for: "live-alpha-1")
    let fleetFile = writeFleetJSON(
        dir,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
            {"name": "bot-gamma", "sessionId": "fake-session-gamma", "status": "active"}
            """#
    )
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: FakeAttacher(snapshots: [
            "live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: nil),
            "live-gamma-1": snapshotWithThinkingLevels(sessionId: "live-gamma-1", levels: nil),
        ]),
        statusController: status
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    _ = await waitUntil { vm.connectionState == .attached && vm.contextStats != nil }

    // Switching rows resets the context state; bot-gamma's own query returns
    // no contextUsage, so bot-alpha's numbers never stay mounted on its line.
    vm.select("bot-gamma")
    #expect(vm.contextStats == nil)
    _ = await waitUntil { vm.connectionState == .attached }
    _ = await waitUntil { status.statsFetchCount() >= 4 }
    try? await Task.sleep(nanoseconds: 150_000_000)
    #expect(vm.contextStats == nil)
    vm.stop()
}

@Test @MainActor func delayedStaleContextFetchKeepsTheSelectedRowsValidContext() async throws {
    let dir = makeTempDir("pf-vm-ctx-stale-start")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-opus-5.5", thinkingLevel: "off")
        ),
        DaemonSessionInfo(
            activeSessionId: "live-beta-1",
            sessionId: "fake-session-beta",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-glm-5.3", thinkingLevel: "low")
        ),
    ])
    let status = GatedStatsController()
    let fleetFile = writeFleetJSON(
        dir,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
            {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"}
            """#
    )
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: FakeAttacher(snapshots: [
            "live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: nil),
            "live-beta-1": snapshotWithThinkingLevels(sessionId: "live-beta-1", levels: nil),
        ]),
        statusController: status
    )
    await vm.refreshNow()

    // bot-alpha selected: the selection and the attach each park a stats
    // request. A direct fetch for the CURRENT row still issues one (the
    // guard passes for the selected row) — the negative control.
    vm.select("bot-alpha")
    _ = await waitUntil { status.parkedRequests.filter { $0.kind == .stats && $0.sessionID == "live-alpha-1" }.count >= 2 }
    let alphaStats = ContextStats(contextTokens: 103_000, contextWindow: 300_000)
    let alphaEntry = try #require(vm.selectedEntry)
    let alphaListID = alphaEntry.listID
    let alphaSessionId = alphaEntry.sessionId
    let alphaLiveID = try #require(alphaEntry.activeSessionId)
    let directAlpha = Task { await vm.loadContextStats(for: alphaListID, activeSessionId: alphaLiveID, sessionId: alphaSessionId) }
    _ = await waitUntil { status.parkedRequests.filter { $0.kind == .stats && $0.sessionID == "live-alpha-1" }.count >= 3 }
    let resumedAlpha = try #require(
        status.parkedRequests.last { $0.kind == .stats && $0.sessionID == "live-alpha-1" }
    )
    status.resumeStats(resumedAlpha, stats: alphaStats)
    _ = await waitUntil { vm.connectionState == .attached && vm.contextStats == alphaStats }
    _ = await directAlpha.value

    // Switch to bot-beta: its selection fetch parks and stays in flight. The
    // delayed sync for bot-alpha lands only now (the debounced refresh of a
    // superseded row, the effort-era carrier of issue #322): before the fix
    // it started anyway, bumped the generation, and bot-beta's own valid
    // response was discarded when it landed.
    vm.select("bot-beta")
    _ = await waitUntil { vm.connectionState == .attached }
    _ = await waitUntil { status.parkedRequests.filter { $0.kind == .stats && $0.sessionID == "live-beta-1" }.count >= 2 }
    let parkedForAlpha = status.parkedRequests.filter { $0.kind == .stats && $0.sessionID == "live-alpha-1" }.count
    _ = Task { await vm.loadContextStats(for: alphaListID, activeSessionId: alphaLiveID, sessionId: alphaSessionId) }
    // Settle: with the fix the stale call returns without parking a request.
    // (The stale task is never awaited: on a regression it stays parked on
    // the gate until the cleanup pass fails it, so the test fails on the
    // count below instead of hanging.)
    try? await Task.sleep(nanoseconds: 150_000_000)
    #expect(status.parkedRequests.filter { $0.kind == .stats && $0.sessionID == "live-alpha-1" }.count == parkedForAlpha)

    // bot-beta's in-flight response lands and mounts: the stale start must
    // not have invalidated it (the removed effort test asserted nil here).
    let betaStats = ContextStats(contextTokens: 61_000, contextWindow: 200_000)
    let resumedBeta = try #require(
        status.parkedRequests.last { $0.kind == .stats && $0.sessionID == "live-beta-1" }
    )
    status.resumeStats(resumedBeta, stats: betaStats)
    _ = await waitUntil { vm.contextStats == betaStats }
    #expect(vm.contextStats == betaStats)

    // Cleanup: fail whatever is still parked and stop.
    status.resumeRemainingAsFailures()
    vm.stop()
}

@Test @MainActor func staleContextFetchForASwappedLiveIdKeepsTheNewWorkersContext() async throws {
    // Same row key and routing id, different live worker id (#322, #459):
    // the start guard must still block the old live id's delayed refresh,
    // and the new live id's own response must mount.
    let dir = makeTempDir("pf-vm-ctx-live-swap")
    let lister = CountingLister(sessions: [swapRow(activeSessionId: "live-alpha-1")])
    let status = GatedStatsController()
    let vm = makeStatusViewModel(
        lister: lister,
        attacher: FakeAttacher(snapshots: [
            "live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: nil),
            "live-alpha-2": snapshotWithThinkingLevels(sessionId: "live-alpha-2", levels: nil),
        ]),
        statusController: status,
        storeDir: dir
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    _ = await waitUntil { vm.connectionState == .attached }
    let alphaListID = try #require(vm.selectedEntry?.listID)
    // The first worker's fetch parks; resume it so the row shows numbers.
    _ = await waitUntil { !status.parkedRequests.filter { $0.kind == .stats && $0.sessionID == "live-alpha-1" }.isEmpty }
    let firstParked = try #require(
        status.parkedRequests.last { $0.kind == .stats && $0.sessionID == "live-alpha-1" }
    )
    let oldStats = ContextStats(contextTokens: 103_000, contextWindow: 300_000)
    status.resumeStats(firstParked, stats: oldStats)
    _ = await waitUntil { vm.contextStats == oldStats }

    // The roster swaps the row's live worker id (same durable session).
    lister.setSessions([swapRow(activeSessionId: "live-alpha-2")])
    await vm.refreshNow()
    _ = await waitUntil { vm.selectedEntry?.activeSessionId == "live-alpha-2" }
    // The re-attach's post-attach refetch parks for the new live id and
    // stays in flight.
    _ = await waitUntil { !status.parkedRequests.filter { $0.kind == .stats && $0.sessionID == "live-alpha-2" }.isEmpty }

    // The old live id's delayed refresh lands now: it must not start a
    // request (the guard rejects the live id even though the row key and
    // routing id still match) and must not disturb the new worker's
    // in-flight response.
    let parkedForOld = status.parkedRequests.filter { $0.kind == .stats && $0.sessionID == "live-alpha-1" }.count
    _ = Task { await vm.loadContextStats(for: alphaListID, activeSessionId: "live-alpha-1", sessionId: "fake-session-alpha") }
    try? await Task.sleep(nanoseconds: 150_000_000)
    #expect(status.parkedRequests.filter { $0.kind == .stats && $0.sessionID == "live-alpha-1" }.count == parkedForOld)

    // The new live id's response mounts.
    let newStats = ContextStats(contextTokens: 61_000, contextWindow: 200_000)
    let newParked = try #require(
        status.parkedRequests.last { $0.kind == .stats && $0.sessionID == "live-alpha-2" }
    )
    status.resumeStats(newParked, stats: newStats)
    _ = await waitUntil { vm.contextStats == newStats }

    // Cleanup: fail whatever is still parked and stop.
    status.resumeRemainingAsFailures()
    vm.stop()
}

@Test @MainActor func contextStatsClearsOnSessionClosedAndRefreshesOnModelSwitch() async throws {
    let dir = makeTempDir("pf-vm-ctx-lifecycle")
    let lister = CountingLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-1",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "demo-opus-5.5", modelId: "demo/opus", thinkingLevel: "off")
        ),
    ])
    let status = FakeStatusController()
    status.configure(
        models: [AvailableModel(provider: "demo", id: "demo/sonnet", name: "demo-sonnet")],
        stats: ContextStats(contextTokens: 100_000, contextWindow: 200_000)
    )
    let attacher = FakeAttacher(snapshots: [
        "live-alpha-1": snapshotWithThinkingLevels(sessionId: "live-alpha-1", levels: nil)
    ])
    let vm = makeStatusViewModel(
        lister: lister,
        attacher: attacher,
        statusController: status,
        storeDir: dir
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    _ = await waitUntil { vm.connectionState == .attached && vm.contextStats != nil }
    #expect(vm.contextStats == ContextStats(contextTokens: 100_000, contextWindow: 200_000))

    // Switching the model refreshes context stats (the window may change);
    // the model reports no window, so the switch goes out immediately (#89).
    status.configure(stats: ContextStats(contextTokens: 100_000, contextWindow: 1_000_000))
    await vm.switchModel(to: AvailableModel(provider: "demo", id: "demo/sonnet", name: "demo-sonnet"))
    #expect(vm.pendingModelSwitch == nil)
    #expect(vm.contextStats == ContextStats(contextTokens: 100_000, contextWindow: 1_000_000))

    // Closing the session clears stale context stats immediately.
    let closedFrame = DaemonEventFrame(
        type: "session_closed",
        value: jsonValue(#"{"type":"session_closed","activeSessionId":"live-alpha-1","reason":"evicted"}"#)
    )
    attacher.handle()?.sendEvent(closedFrame)
    _ = await waitUntil { vm.connectionState == .offline }
    #expect(vm.contextStats == nil)
    vm.stop()
}


// MARK: - Landing guards across a worker swap (#459)

/// Parks context-stats and model queries on continuations the test resumes,
/// so a payload can be made to land after the roster swapped the row's live
/// worker id. Resumes pop the parked entry, so no continuation is resumed
/// twice; every wait is the bounded `waitUntil`, so a lost request fails the
/// test instead of hanging the runner.
private final class GatedStatsController: SessionStatusController, @unchecked Sendable {
    enum Kind: Equatable {
        case stats
        case models
    }

    enum Reply {
        case stats(CheckedContinuation<ContextStats?, Error>)
        case models(CheckedContinuation<[AvailableModel], Error>)
    }

    struct Pending {
        let id: Int
        let sessionID: String
        let kind: Kind
        let reply: Reply
    }

    private let lock = NSLock()
    private var parked: [Pending] = []
    private var nextID = 0

    var parkedRequests: [Pending] {
        lock.withLock { parked }
    }

    /// Removes exactly this entry (superseded fetches for the same session
    /// stay parked for the cleanup pass, so no continuation is dropped
    /// unresumed).
    private func remove(_ pending: Pending) {
        lock.withLock {
            parked.removeAll { $0.id == pending.id }
        }
    }

    func resumeStats(_ pending: Pending, stats: ContextStats?) {
        guard case let .stats(reply) = pending.reply else { return }
        remove(pending)
        reply.resume(returning: stats)
    }

    func resumeModels(_ pending: Pending, models: [AvailableModel]) {
        guard case let .models(reply) = pending.reply else { return }
        remove(pending)
        reply.resume(returning: models)
    }

    func resumeRemainingAsFailures() {
        lock.lock()
        let all = parked
        parked = []
        lock.unlock()
        for pending in all {
            switch pending.reply {
            case let .stats(reply): reply.resume(throwing: DaemonClient.ClientError.daemonRefusal("get_session_stats", "test cleanup"))
            case let .models(reply): reply.resume(throwing: DaemonClient.ClientError.daemonRefusal("get_available_models", "test cleanup"))
            }
        }
    }

    func contextStats(activeSessionId: String) async throws -> ContextStats? {
        try await withCheckedThrowingContinuation { reply in
            lock.withLock {
                nextID += 1
                parked.append(Pending(id: nextID, sessionID: activeSessionId, kind: .stats, reply: .stats(reply)))
            }
        }
    }

    func availableModels(activeSessionId: String) async throws -> [AvailableModel] {
        try await withCheckedThrowingContinuation { reply in
            lock.withLock {
                nextID += 1
                parked.append(Pending(id: nextID, sessionID: activeSessionId, kind: .models, reply: .models(reply)))
            }
        }
    }

    func heartbeats(activeSessionId: String) async throws -> [HeartbeatJob] { [] }
    func setModel(activeSessionId: String, provider: String, modelId: String) async throws -> AvailableModel {
        AvailableModel(provider: provider, id: modelId)
    }
    func setThinkingLevel(activeSessionId: String, level: String) async throws {}
    func subagents(activeSessionId: String) async throws -> [SubagentChild] { [] }
}

/// Serves the first worker's attach normally; the replacement worker's
/// attach parks on a continuation the test fails at cleanup, so the roster
/// swap cannot race ahead with its own post-attach stats refetch (which
/// would discard the stale payload by generation, not by the live-id check
/// this test pins).
private final class SwapGatedAttacher: SessionAttacher, @unchecked Sendable {
    private let lock = NSLock()
    private var parked: CheckedContinuation<AttachResult, Error>?

    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        if activeSessionId == "live-alpha-2" {
            try await withCheckedThrowingContinuation { reply in
                lock.withLock { parked = reply }
            }
        }
        return AttachResult(
            snapshot: snapshotWithThinkingLevels(sessionId: activeSessionId, levels: nil),
            handle: FakeAttachedHandle(onEvent: onEvent)
        )
    }

    func failParkedAttach() {
        lock.lock()
        let reply = parked
        parked = nil
        lock.unlock()
        reply?.resume(throwing: DaemonClient.ClientError.daemonRefusal("attach", "test cleanup"))
    }
}

private func swapRow(activeSessionId: String) -> DaemonSessionInfo {
    DaemonSessionInfo(
        activeSessionId: activeSessionId,
        sessionId: "fake-session-alpha",
        activity: "idle",
        hasLiveWorker: true,
        status: SessionStatus(modelName: "demo-opus-5.5", thinkingLevel: "off")
    )
}

@Test @MainActor func statsAndModelPayloadsLandingAfterAWorkerSwapAreDiscarded() async throws {
    let dir = makeTempDir("pf-vm-landing")
    let lister = CountingLister(sessions: [swapRow(activeSessionId: "live-alpha-1")])
    let status = GatedStatsController()
    let attacher = SwapGatedAttacher()
    let vm = makeStatusViewModel(
        lister: lister,
        attacher: attacher,
        statusController: status,
        storeDir: dir
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    _ = await waitUntil { vm.connectionState == .attached }
    // The model catalog has no automatic fetch: opening the model menu is
    // what triggers it (QuietInstrumentComposer), so the test calls the same
    // entry point.
    Task { await vm.loadAvailableModels() }

    // The first worker's fetches park (issue #42's context fetch and the
    // model catalog fetch). The LAST parked ones matter: the row's
    // later refreshes re-fetch on the newest generation, and a payload from
    // an older generation is already discarded by the generation check — the
    // live-id check this test pins is the one that fires when the stale
    // fetch rides the newest generation.
    guard await waitUntil({ status.parkedRequests.contains { $0.kind == .stats && $0.sessionID == "live-alpha-1" }
        && status.parkedRequests.contains { $0.kind == .models && $0.sessionID == "live-alpha-1" } }) else {
        Issue.record("expected fetches for the first worker")
        status.resumeRemainingAsFailures()
        vm.stop()
        return
    }
    // Settle: the first attach's own post-snapshot fetches park last for
    // live-alpha-1; take those.
    try await Task.sleep(nanoseconds: 250_000_000)
    let staleStats = status.parkedRequests.last { $0.kind == .stats && $0.sessionID == "live-alpha-1" }
    let staleModels = status.parkedRequests.last { $0.kind == .models && $0.sessionID == "live-alpha-1" }

    // The roster swaps the row's live worker id (same durable session).
    lister.setSessions([swapRow(activeSessionId: "live-alpha-2")])
    await vm.refreshNow()
    _ = await waitUntil { vm.selectedEntry?.activeSessionId == "live-alpha-2" }

    // The stale payloads land only now — with the row's live id changed,
    // both are discarded (#459), not written into the swapped row.
    if let staleStats {
        status.resumeStats(staleStats, stats: ContextStats(contextTokens: 111_111, contextWindow: 300_000))
    }
    if let staleModels {
        status.resumeModels(staleModels, models: [AvailableModel(provider: "demo-provider", id: "demo-stale-model")])
    }
    try await Task.sleep(nanoseconds: 300_000_000)
    #expect(vm.contextStats?.contextTokens != 111_111)
    #expect(vm.availableModels.contains { $0.id == "demo-stale-model" } == false)

    // Cleanup: fail whatever is still parked — the gated replacement attach
    // and any fetches it started — and stop.
    status.resumeRemainingAsFailures()
    attacher.failParkedAttach()
    vm.stop()
}

