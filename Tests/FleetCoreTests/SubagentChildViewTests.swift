import Foundation
import Testing
@testable import FleetCore

// The subagent child view (issue #51, requirements/ui/conversation/subagent-view.md): the main
// pane follows the tree selection — attach to a loaded child only while it
// is viewed, detach on leaving, read-only send guard, the summary page for
// unloaded/finished children (roster rows + terminal-notice data, fm-031),
// deletion fallback to the parent, Cmd+[, and the red-dot clearing.
// All daemon interactions go through fakes; no real daemon is ever contacted.

private func makeTempDir(_ prefix: String = "pf-child") -> URL {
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

private func date(_ offset: TimeInterval, from base: Date = Date(timeIntervalSince1970: 1_700_000_000)) -> Date {
    base.addingTimeInterval(offset)
}

private func waitUntil(
    // Stall guard, not a timing budget (#501): scheduling starvation
    // expires short-bounded waiters together — the deliberate load-50 run of
    // #500's full suite failed the child-replacement attach wait here while
    // the same tree passed standalone. 55 s absorbs that tier (matches the
    // #500/#507 hardened helpers).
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

private final class FakeChildLister: SessionLister, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [DaemonSessionInfo]

    init(sessions: [DaemonSessionInfo]) {
        self.sessions = sessions
    }

    func setSessions(_ sessions: [DaemonSessionInfo]) {
        lock.withLock { self.sessions = sessions }
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        lock.withLock { sessions }
    }
}

private final class FakeChildHandle: AttachedSessionHandle, @unchecked Sendable {
    private let lock = NSLock()
    private let onEvent: @Sendable (DaemonEventFrame) -> Void
    private let onDisconnect: @Sendable () -> Void
    private var started = false
    private var detached = false
    private var detachCount = 0
    private var detachFinished = false
    private var detachGate: AsyncStream<Void>?
    private var detachStartGate: AsyncStream<Void>?

    init(onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
         onDisconnect: @escaping @Sendable () -> Void = {}) {
        self.onEvent = onEvent
        self.onDisconnect = onDisconnect
    }

    func startDeliveringEvents() {
        lock.withLock { started = true }
    }

    func holdDetachStart() -> AsyncStream<Void>.Continuation {
        let (stream, release) = AsyncStream<Void>.makeStream()
        lock.withLock { detachStartGate = stream }
        return release
    }

    func holdDetach() -> AsyncStream<Void>.Continuation {
        let (stream, release) = AsyncStream<Void>.makeStream()
        lock.withLock { detachGate = stream }
        return release
    }

    func detach() async {
        if let startGate = lock.withLock({ detachStartGate }) {
            for await _ in startGate {}
        }
        let gate = lock.withLock {
            detached = true
            detachCount += 1
            return detachGate
        }
        if let gate {
            for await _ in gate {}
        }
        lock.withLock { detachFinished = true }
    }

    func hasFinishedDetaching() -> Bool {
        lock.withLock { detachFinished }
    }

    /// Records the synchronous quit-path detach (#170) instead of running the
    /// protocol's default (which would schedule the async `detach()` and wait).
    private(set) var blockingDetachCount = 0

    func detachBlocking(timeout: TimeInterval) {
        lock.withLock {
            detached = true
            detachCount += 1
            blockingDetachCount += 1
        }
    }

    func isDetached() -> Bool {
        lock.withLock { detached }
    }

    func detaches() -> Int {
        lock.withLock { detachCount }
    }

    func hasStartedDelivering() -> Bool {
        lock.withLock { started }
    }

    private func isDelivering() -> Bool {
        lock.withLock { started && !detached }
    }

    // A callback may already be in flight when detach takes the handle.
    func triggerDisconnect(evenIfDetached: Bool = false) {
        if evenIfDetached || isDelivering() { onDisconnect() }
    }

    func blockingDetaches() -> Int {
        lock.withLock { blockingDetachCount }
    }

    func push(_ frame: DaemonEventFrame, evenIfDetached: Bool = false) {
        if evenIfDetached || isDelivering() { onEvent(frame) }
    }
}

private final class FakeChildAttacher: SessionAttacher, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshots: [String: DaemonSnapshot]
    private var failure: Error?
    private var nextFailure: Error?
    private var handles: [String: FakeChildHandle] = [:]
    private var attachCalls: [(id: String, startedAt: ContinuousClock.Instant)] = []
    private var cursors: [ResumeCursor?] = []
    private var holdsNextAttach = false
    private var heldAttachRelease: (@Sendable () -> Void)?

    init(snapshots: [String: DaemonSnapshot] = [:]) {
        self.snapshots = snapshots
    }

    func setSnapshot(_ snapshot: DaemonSnapshot, for activeSessionId: String) {
        lock.withLock { snapshots[activeSessionId] = snapshot }
    }

    func setFailure(_ failure: Error?) {
        lock.withLock { self.failure = failure }
    }

    /// The one-shot failure runs before any held attach result.
    func failNextAttach(_ error: Error) {
        lock.withLock { nextFailure = error }
    }

    func latestHandle(for activeSessionId: String) -> FakeChildHandle? {
        lock.withLock { handles[activeSessionId] }
    }

    func recordedAttachedIds() -> [String] {
        lock.withLock { attachCalls.map(\.id) }
    }

    func recordedAttachTimes(for id: String) -> [ContinuousClock.Instant] {
        lock.withLock { attachCalls.filter { $0.id == id }.map(\.startedAt) }
    }

    func recordedCursors() -> [ResumeCursor?] {
        lock.withLock { cursors }
    }

    /// Hold the next attach's result until `releaseHeldAttach()` (#344: the
    /// attaching-state negative control needs an attach stuck in flight).
    func holdNextAttach() {
        lock.withLock { holdsNextAttach = true }
    }

    func hasHeldAttach() -> Bool {
        lock.withLock { heldAttachRelease != nil }
    }

    func releaseHeldAttach() {
        let release = lock.withLock {
            holdsNextAttach = false
            let release = heldAttachRelease
            heldAttachRelease = nil
            return release
        }
        release?()
    }

    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        let (snapshot, failure): (DaemonSnapshot?, Error?) = await withCheckedContinuation { continuation in
            let release: (() -> Void)? = lock.withLock {
                attachCalls.append((activeSessionId, .now))
                cursors.append(resumeCursor)
                if let nextFailure {
                    self.nextFailure = nil
                    return { continuation.resume(returning: (nil, nextFailure)) }
                }
                let snapshot = snapshots[activeSessionId]
                let failure = self.failure
                guard holdsNextAttach else {
                    return { continuation.resume(returning: (snapshot, failure)) }
                }
                holdsNextAttach = false
                heldAttachRelease = { continuation.resume(returning: (snapshot, failure)) }
                return nil
            }
            release?()
        }
        if let failure { throw failure }
        guard let snapshot else {
            throw DaemonClient.ClientError.daemonRefusal("attach", "no such session")
        }
        let handle = FakeChildHandle(onEvent: onEvent, onDisconnect: onDisconnect)
        lock.withLock { handles[activeSessionId] = handle }
        return AttachResult(snapshot: snapshot, handle: handle)
    }
}

private final class FakeChildSender: SessionSender, @unchecked Sendable {
    private let lock = NSLock()
    private var sendCalls: [(activeSessionId: String, message: String)] = []

    func recordedSends() -> [(activeSessionId: String, message: String)] {
        lock.withLock { sendCalls }
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        lock.withLock { sendCalls.append((activeSessionId, message)) }
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        "woken-fake"
    }
}

/// A status controller that only answers `get_session_stats`.
private struct FakeChildStatusController: SessionStatusController {
    let statsBySession: [String: ContextStats]
    var heartbeatJobsBySession: [String: [HeartbeatJob]] = [:]
    var failingHeartbeatSessionIds: Set<String> = []
    private let heartbeatCalls = AsyncStream<String>.makeStream()
    var requestedHeartbeatIds: AsyncStream<String> { heartbeatCalls.stream }

    func availableModels(activeSessionId: String) async throws -> [AvailableModel] { [] }
    func setModel(activeSessionId: String, provider: String, modelId: String) async throws -> AvailableModel {
        AvailableModel(provider: provider, id: modelId)
    }
    func setThinkingLevel(activeSessionId: String, level: String) async throws {}
    func heartbeats(activeSessionId: String) async throws -> [HeartbeatJob] {
        heartbeatCalls.continuation.yield(activeSessionId)
        if failingHeartbeatSessionIds.contains(activeSessionId) {
            throw HeartbeatFetchFailed()
        }
        return heartbeatJobsBySession[activeSessionId] ?? []
    }
    func subagents(activeSessionId: String) async throws -> [SubagentChild] { [] }
    func contextStats(activeSessionId: String) async throws -> ContextStats? {
        statsBySession[activeSessionId]
    }
}

private struct HeartbeatFetchFailed: Error {}

// MARK: - Fixture rows

private func rootRow(
    id: String = "root-1", sessionId: String? = nil, online: Bool = true
) -> DaemonSessionInfo {
    let durableID = sessionId ?? id
    return DaemonSessionInfo(
        activeSessionId: id,
        sessionId: durableID,
        name: "bot-alpha",
        activity: "idle",
        hasLiveWorker: online,
        lastActivityAt: date(0),
        rlmDepth: 0,
        sessionFile: "/tmp/pf-child/\(durableID).jsonl"
    )
}

private func childRow(
    id: String,
    sessionId: String? = nil,
    sessionFile: String? = nil,
    parentFile: String,
    depth: Int,
    online: Bool,
    firstMessage: String? = nil,
    taskState: String? = nil,
    thinkingLevel: String? = nil,
    rlmChildId: String? = nil
) -> DaemonSessionInfo {
    DaemonSessionInfo(
        activeSessionId: id,
        sessionId: sessionId ?? id,
        name: "\(id)-worker",
        activity: "idle",
        hasLiveWorker: online,
        lastActivityAt: date(50),
        rlmDepth: depth,
        firstMessage: firstMessage,
        sessionFile: sessionFile ?? "/tmp/pf-child/\(id).jsonl",
        parentSessionPath: parentFile,
        rlmChildId: rlmChildId ?? id,
        createdAt: date(10),
        taskState: taskState,
        status: SessionStatus(modelName: "demo-glm-5.3", thinkingLevel: thinkingLevel)
    )
}

/// The default fake tree: root with a loaded child (sub-1), a loaded
/// grandchild (sub-1-1), a finished child (sub-2) and a failed one (sub-err).
private func defaultRows() -> [DaemonSessionInfo] {
    [
        rootRow(),
        childRow(
            id: "sub-1",
            parentFile: "/tmp/pf-child/root-1.jsonl",
            depth: 1,
            online: true,
            firstMessage: "Fake task for sub-1."
        ),
        childRow(
            id: "sub-1-1",
            parentFile: "/tmp/pf-child/sub-1.jsonl",
            depth: 2,
            online: true,
            firstMessage: "Fake task for the grandchild."
        ),
        childRow(
            id: "sub-2",
            parentFile: "/tmp/pf-child/root-1.jsonl",
            depth: 1,
            online: false,
            firstMessage: "Fake task for sub-2.",
            taskState: "completed"
        ),
        childRow(
            id: "sub-err",
            parentFile: "/tmp/pf-child/root-1.jsonl",
            depth: 1,
            online: false,
            firstMessage: "Fake task that failed.",
            taskState: "error"
        ),
    ]
}

private func fakeSnapshot(
    sessionId: String,
    messages: [JSONValue] = [],
    working: Bool = false,
    generation: String? = "g1",
    sequence: UInt64? = 1
) -> DaemonSnapshot {
    DaemonSnapshot(
        activeSessionId: sessionId,
        sessionFile: "/tmp/pf-child/\(sessionId).jsonl",
        snapshot: .object([
            "state": .object([
                "status": .string(working ? "working" : "idle"),
                "isStreaming": .bool(working),
            ]),
        ]),
        messages: messages,
        lastEventSequence: sequence,
        lastEventGeneration: generation,
        chunkCount: 1
    )
}

private func assistantMessage(_ text: String) -> JSONValue {
    .object([
        "role": .string("assistant"),
        "content": .array([
            .object([
                "type": .string("text"),
                "text": .string(text),
            ]),
        ]),
        "timestamp": .string("2026-01-01T00:00:00Z"),
    ])
}

private func terminalNoticeMessage(childId: String, preview: String) -> JSONValue {
    .object([
        "role": .string("custom"),
        "customType": .string("rlm_child_terminal_notice"),
        "display": .bool(true),
        "content": .string("[child-exited: completed child:\(childId)]"),
        "details": .object([
            "kind": .string("completed"),
            "childId": .string(childId),
            "sessionName": .string("\(childId)-worker"),
            "lastAssistantTextPreview": .string(preview),
        ]),
        "timestamp": .string("2026-01-01T00:00:00Z"),
    ])
}

private func sessionEventFrame(
    sessionId: String?,
    sequence: Int,
    generation: String? = "g1",
    event: JSONValue
) -> DaemonEventFrame {
    var meta: [String: JSONValue] = ["sequence": .int(Int64(sequence))]
    if let generation {
        meta["cursor"] = .object([
            "generation": .string(generation),
            "sequence": .int(Int64(sequence)),
        ])
    }
    var value: [String: JSONValue] = ["event": event, "meta": .object(meta)]
    if let sessionId { value["activeSessionId"] = .string(sessionId) }
    return DaemonEventFrame(type: "session_event", value: .object(value))
}

private func childMessageEnd(_ text: String) -> JSONValue {
    .object(["type": .string("message_end"), "message": assistantMessage(text)])
}

private func childAssistantTexts(_ model: ConversationModel) -> [String] {
    model.items.compactMap { item in
        if case let .assistant(message) = item { return message.text }
        return nil
    }
}

@MainActor
private func makeViewModel(
    dir: URL,
    lister: FakeChildLister,
    attacher: FakeChildAttacher,
    sender: FakeChildSender = FakeChildSender(),
    statusController: (any SessionStatusController)? = nil,
    reconnectDelay: TimeInterval = 1.0,
    now: @escaping @Sendable () -> Date = { Date() },
    sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
) -> FleetViewModel {
    FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(
            fleetFile: writeFleetJSON(
                dir,
                botsJSON: #"""
                    {"name": "bot-alpha", "sessionId": "root-1", "status": "active"}
                    """#
            ),
            lister: lister
        ),
        attacher: attacher,
        sender: sender,
        creator: DaemonSessionCreator(socketPath: "/tmp/pf-child-no-daemon.sock"),
        statusController: statusController,
        reconnectDelay: reconnectDelay,
        now: now,
        sleep: sleep
    )
}

/// A mutable clock for the error-state backoff tests (#344), mirroring the
/// root's #331 suite: `now` is injected into the view model, ticks advance it.
private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_700_000_000)

    func advance(_ seconds: TimeInterval) {
        lock.withLock { date = date.addingTimeInterval(seconds) }
    }

    var now: Date {
        lock.withLock { date }
    }
}

// MARK: - Attach on select / detach on leave

@Test @MainActor func selectingAChildAttachesOnlyWhileItIsViewed() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1", messages: [assistantMessage("Child hello.")]),
        "sub-1-1": fakeSnapshot(sessionId: "sub-1-1"),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })

    // Selecting the loaded child attaches to it (issue #51); the root keeps
    // its own attachment (notices and unread keep flowing).
    vm.selectSubagentNode("sub-1")
    #expect(vm.isViewingSubagentChild)
    #expect(vm.viewedSubagentChild?.id == "sub-1")
    #expect(await waitUntil { vm.childConnectionState == .attached })
    #expect(attacher.recordedAttachedIds().last == "sub-1")
    #expect(await waitUntil { vm.childConversation.items.isEmpty == false })
    #expect(attacher.latestHandle(for: "root-1")?.isDetached() == false)

    // Leaving the child view (back to the root) detaches the child only.
    vm.selectSubagentNode(nil)
    #expect(!vm.isViewingSubagentChild)
    #expect(await waitUntil { attacher.latestHandle(for: "sub-1")?.isDetached() == true })
    #expect(vm.childConnectionState == .none)
    #expect(attacher.latestHandle(for: "root-1")?.isDetached() == false)

    // An unloaded child never attaches: the summary page takes over (fm-031).
    let attachedCountBefore = attacher.recordedAttachedIds().count
    vm.selectSubagentNode("sub-2")
    #expect(vm.isViewingSubagentChild)
    #expect(vm.childConnectionState == .none)
    #expect(attacher.recordedAttachedIds().count == attachedCountBefore)
    vm.stop()
}

@Test @MainActor func botLinkFromViewedChildReturnsToSameRootWithoutReattaching() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
    ])
    let sender = FakeChildSender()
    let vm = makeViewModel(dir: dir, lister: FakeChildLister(sessions: defaultRows()), attacher: attacher, sender: sender)
    defer { vm.stop() }
    let fleetURL = dir.appendingPathComponent("fleet/fleet.json")
    let fleetBefore = try Data(contentsOf: fleetURL)
    await vm.refreshNow()
    try #require(await waitUntil { vm.connectionState == .attached })
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })
    let stateURL = dir.appendingPathComponent("state.json")
    let stateBefore = try Data(contentsOf: stateURL)
    let attachedBefore = attacher.recordedAttachedIds()

    #expect(vm.openBotLink(named: "bot-alpha"))
    #expect(!vm.isViewingSubagentChild)
    #expect(vm.selectedKey == "bot-alpha")
    try #require(await waitUntil { attacher.latestHandle(for: "sub-1")?.isDetached() == true })
    #expect(vm.connectionState == .attached)
    #expect(vm.childConnectionState == .none)
    #expect(attacher.latestHandle(for: "root-1")?.isDetached() == false)

    #expect(!vm.openBotLink(named: "bot-missing"))
    #expect(vm.botLinkNotice != nil)
    #expect(vm.openBotLink(named: "bot-alpha"))
    #expect(vm.botLinkNotice == nil)
    #expect(attacher.recordedAttachedIds() == attachedBefore)
    #expect(sender.recordedSends().isEmpty)
    #expect(try Data(contentsOf: stateURL) == stateBefore)
    #expect(try Data(contentsOf: fleetURL) == fleetBefore)
}

@Test @MainActor func botLinkBusyChildHistoryLinksWhileLiveTextWaitsForEndAndCloseClearsTranscript() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let lister = FakeChildLister(sessions: defaultRows())
    let history = "History mentions @bot-alpha."
    let live = "Live reply mentions @bot-alpha."
    let partial = "An unfinished note about @bot-alpha."
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1", messages: [assistantMessage(history)], working: true),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })
    #expect(vm.childConversation.isWorking)
    func childMentions() -> [[String]] {
        vm.childConversation.items.compactMap { item in
            guard case let .assistant(message) = item else { return nil }
            return MarkdownMentionIndex.build(blocks: message.blocks, roster: vm.botLinkRoster,
                                              linkable: message.isFinal && !message.isElided,
                                              sourceGuards: message.botLinkGuards).mentions.map(\.name)
        }
    }
    #expect(childMentions() == [["bot-alpha"]])

    let handle = try #require(attacher.latestHandle(for: "sub-1"))
    func frame(type: String, text: String, sequence: Int) -> DaemonEventFrame {
        sessionEventFrame(sessionId: "sub-1", sequence: sequence,
                          event: .object(["type": .string(type), "message": assistantMessage(text)]))
    }
    handle.push(frame(type: "message_update", text: live, sequence: 2))
    try #require(await waitUntil { childMentions().count == 2 })
    #expect(childMentions() == [["bot-alpha"], []])
    handle.push(frame(type: "message_end", text: live, sequence: 3))
    try #require(await waitUntil { childMentions() == [["bot-alpha"], ["bot-alpha"]] })

    handle.push(frame(type: "message_update", text: partial, sequence: 4))
    try #require(await waitUntil { childMentions().count == 3 })
    #expect(childMentions() == [["bot-alpha"], ["bot-alpha"], []])
    let rows = defaultRows().filter { $0.activeSessionId != "sub-1" } + [
        childRow(id: "sub-1", parentFile: "/tmp/pf-child/root-1.jsonl", depth: 1, online: false, taskState: "completed"),
    ]
    lister.setSessions(rows)
    handle.push(DaemonEventFrame(type: "session_closed", value: .object(["activeSessionId": .string("sub-1")])))
    try #require(await waitUntil { vm.childConversation.items.isEmpty && vm.viewedSubagentChild?.workerLoaded == false })
    let node = try #require(vm.viewedSubagentChild)
    #expect(vm.subagentAnswerPreview(for: node) == live)
    #expect(vm.childConnectionState == .none)
}

@Test @MainActor func switchingSidebarRootsDetachesTheViewedChild() async throws {
    let dir = makeTempDir()
    let rows = defaultRows() + [
        DaemonSessionInfo(
            activeSessionId: "root-2",
            sessionId: "root-2",
            name: "bot-beta",
            activity: "idle",
            hasLiveWorker: true,
            rlmDepth: 0,
            sessionFile: "/tmp/pf-child/root-2.jsonl"
        ),
    ]
    let lister = FakeChildLister(sessions: rows)
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
        "root-2": fakeSnapshot(sessionId: "root-2"),
    ])
    let fleetFile = writeFleetJSON(
        dir,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "root-1", "status": "active"},
            {"name": "bot-beta", "sessionId": "root-2", "status": "active"}
            """#
    )
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    vm.selectSubagentNode("sub-1")
    #expect(await waitUntil { vm.childConnectionState == .attached })

    // Selecting another root resets the tree selection (issue #50) and
    // detaches the child (issue #51).
    vm.select("bot-beta")
    #expect(!vm.isViewingSubagentChild)
    #expect(await waitUntil { attacher.latestHandle(for: "sub-1")?.isDetached() == true })
    #expect(vm.childConnectionState == .none)
    vm.stop()
}

@Test @MainActor func stopBlockingDetachesRootAndChildHandlesSynchronously() async throws {
    // The quit path (#170): `stopBlocking` must detach the viewed child and
    // the root handle synchronously (bounded `detachBlocking`), not through a
    // scheduled `Task` that never runs before the process exits.
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })
    vm.selectSubagentNode("sub-1")
    #expect(await waitUntil { vm.childConnectionState == .attached })

    vm.stopBlocking(detachTimeout: 0.5)

    // Synchronous by return: both handles went through the blocking detach
    // path exactly once, and no async teardown task is left to race.
    #expect(attacher.latestHandle(for: "sub-1")?.blockingDetaches() == 1)
    #expect(attacher.latestHandle(for: "sub-1")?.isDetached() == true)
    #expect(attacher.latestHandle(for: "root-1")?.blockingDetaches() == 1)
    #expect(attacher.latestHandle(for: "root-1")?.isDetached() == true)
    #expect(vm.childConnectionState == .none)

    // A second call is a safe no-op (no double detach).
    vm.stopBlocking(detachTimeout: 0.5)
    #expect(attacher.latestHandle(for: "root-1")?.blockingDetaches() == 1)
}

@Test @MainActor func stopBlockingWaitsForInFlightChildReplacementDetach() async throws {
    let dir = makeTempDir()
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
    ])
    let vm = makeViewModel(dir: dir, lister: FakeChildLister(sessions: defaultRows()), attacher: attacher, reconnectDelay: 0)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    let rootHandle = try #require(attacher.latestHandle(for: "root-1"))
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })
    let childHandle = try #require(attacher.latestHandle(for: "sub-1"))
    let releaseDetach = childHandle.holdDetach()
    defer { releaseDetach.finish() }
    childHandle.push(sessionEventFrame(
        sessionId: "sub-1", sequence: 1, generation: "g2", event: childMessageEnd("Fake foreign worker frame.")
    ))
    try #require(await waitUntil { childHandle.detaches() == 1 })
    try #require(vm.childConnectionState == .reconnecting("Reconnecting to daemon…"))

    // The detach cannot finish while held. Quit must wait for its budget,
    // then return even though the transport has not finished. A second call
    // to detachBlocking on the same handle would not wait for that flush.
    let clock = ContinuousClock()
    let started = clock.now
    vm.stopBlocking(detachTimeout: 0.1)
    #expect(started.duration(to: clock.now) >= .milliseconds(90))
    #expect(rootHandle.blockingDetaches() == 1)
    #expect(childHandle.detaches() == 1)
    #expect(childHandle.blockingDetaches() == 0)
    #expect(!childHandle.hasFinishedDetaching())
    #expect(vm.childConnectionState == .none)
    #expect(attacher.recordedAttachedIds() == ["root-1", "sub-1"])

    releaseDetach.finish()
    try #require(await waitUntil { childHandle.hasFinishedDetaching() })
    #expect(childHandle.detaches() == 1)
    #expect(vm.childConnectionState == .none)
    #expect(attacher.recordedAttachedIds() == ["root-1", "sub-1"])
}

@Test @MainActor func stopBlockingWaitsForAChildReplacementDetachThatHasNotStarted() async throws {
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
    ])
    let vm = makeViewModel(dir: makeTempDir(), lister: FakeChildLister(sessions: defaultRows()), attacher: attacher)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    let root = try #require(attacher.latestHandle(for: "root-1"))
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })
    let child = try #require(attacher.latestHandle(for: "sub-1"))
    let release = child.holdDetachStart()
    defer { release.finish() }
    child.push(sessionEventFrame(
        sessionId: "sub-1", sequence: 1, generation: "g2", event: childMessageEnd("Fake foreign worker frame.")
    ))
    try #require(await waitUntil { vm.childConnectionState == .reconnecting("Reconnecting to daemon…") })
    try #require(child.detaches() == 0)

    let start = ContinuousClock.now
    vm.stopBlocking(detachTimeout: 0.1)
    #expect(start.duration(to: .now) >= .milliseconds(90))
    #expect(child.detaches() == 0)
    #expect(child.blockingDetaches() == 0)
    #expect(root.blockingDetaches() == 1)
    #expect(vm.childConnectionState == .none)

    release.finish()
    try #require(await waitUntil { child.hasFinishedDetaching() })
    #expect(child.detaches() == 1)
    #expect(attacher.recordedAttachedIds() == ["root-1", "sub-1"])
}

@Test @MainActor func stopBlockingReturnsOnceTheChildReplacementDetachCompletes() async throws {
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
    ])
    let vm = makeViewModel(dir: makeTempDir(), lister: FakeChildLister(sessions: defaultRows()), attacher: attacher)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })
    let child = try #require(attacher.latestHandle(for: "sub-1"))
    let release = child.holdDetach()
    defer { release.finish() }
    child.push(sessionEventFrame(
        sessionId: "sub-1", sequence: 1, generation: "g2", event: childMessageEnd("Fake foreign worker frame.")
    ))
    try #require(await waitUntil { child.detaches() == 1 })

    release.finish()
    let start = ContinuousClock.now
    vm.stopBlocking(detachTimeout: 30)
    #expect(child.hasFinishedDetaching())
    #expect(start.duration(to: .now) < .seconds(15))
    #expect(child.blockingDetaches() == 0)
}

@Test @MainActor func stopBlockingDetachesTheActiveChildAndWaitsForAPendingReplacementDetach() async throws {
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
        "sub-1-1": fakeSnapshot(sessionId: "sub-1-1"),
    ])
    let vm = makeViewModel(dir: makeTempDir(), lister: FakeChildLister(sessions: defaultRows()), attacher: attacher)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    let root = try #require(attacher.latestHandle(for: "root-1"))
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })
    let child = try #require(attacher.latestHandle(for: "sub-1"))
    let release = child.holdDetach()
    defer { release.finish() }
    child.push(sessionEventFrame(
        sessionId: "sub-1", sequence: 1, generation: "g2", event: childMessageEnd("Fake foreign worker frame.")
    ))
    try #require(await waitUntil { child.detaches() == 1 })
    vm.selectSubagentNode("sub-1-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })
    let grandchild = try #require(attacher.latestHandle(for: "sub-1-1"))

    let start = ContinuousClock.now
    vm.stopBlocking(detachTimeout: 0.1)
    #expect(grandchild.blockingDetaches() == 1)
    #expect(start.duration(to: .now) >= .milliseconds(90))
    #expect(child.detaches() == 1)
    #expect(child.blockingDetaches() == 0)
    #expect(!child.hasFinishedDetaching())
    #expect(root.blockingDetaches() == 1)

    release.finish()
    try #require(await waitUntil { child.hasFinishedDetaching() })
    #expect(attacher.recordedAttachedIds() == ["root-1", "sub-1", "sub-1-1"])
}

// MARK: - Read-only guard

@Test @MainActor func childViewIsReadOnlyAndNeverSends() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
    ])
    let sender = FakeChildSender()
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, sender: sender)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })

    vm.setDraft("hello from the user", for: "bot-alpha")
    #expect(vm.canSendCurrentDraft)

    vm.selectSubagentNode("sub-1")
    #expect(await waitUntil { vm.childConnectionState == .attached })
    // The composer is read-only while a child is viewed (issue #51) — even a
    // caller that bypasses the UI cannot send.
    #expect(!vm.canSendCurrentDraft)
    await vm.sendMessage(mode: .steer)
    #expect(sender.recordedSends().isEmpty)
    #expect(vm.pendingMessages(for: "bot-alpha").isEmpty)

    // Back at the root, sending works again.
    vm.selectSubagentNode(nil)
    #expect(vm.canSendCurrentDraft)
    await vm.sendMessage(mode: .steer)
    #expect(sender.recordedSends().count == 1)
    vm.stop()
}

// MARK: - Summary page data (roster row + terminal notice)

@Test @MainActor func finishedChildSummaryUsesTaskAndNoticeAnswerPreview() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    // The root's history carries the terminal notice of the finished child.
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(
            sessionId: "root-1",
            messages: [terminalNoticeMessage(childId: "sub-2", preview: "Fake audit done, all mock data.")]
        ),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })

    // The notice was harvested from the root's attach snapshot (issue #51).
    vm.selectSubagentNode("sub-2")
    let node = vm.viewedSubagentChild
    #expect(node?.taskText == "Fake task for sub-2.")
    #expect(node?.outcome == .done)
    #expect(node?.workerLoaded == false)
    #expect(vm.subagentAnswerPreview(for: node!) == "Fake audit done, all mock data.")
    #expect(vm.childConnectionState == .none)
    vm.stop()
}

@Test @MainActor func liveTerminalNoticeUpdatesTheAnswerPreview() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })
    let rootHandle = attacher.latestHandle(for: "root-1")

    // The daemon tells the parent a child terminated while we watch: the
    // notice's preview becomes the child's summary answer (issue #51).
    rootHandle?.push(
        sessionEventFrame(
            sessionId: "root-1",
            sequence: 7,
            event: .object([
                "type": .string("message_end"),
                "message": terminalNoticeMessage(
                    childId: "sub-2",
                    preview: "Finished live with a fake answer."
                ),
            ])
        )
    )
    vm.selectSubagentNode("sub-2")
    let node = vm.viewedSubagentChild
    // The event is delivered on the main actor; give the run loop a beat.
    #expect(
        await waitUntil({ vm.subagentAnswerPreview(for: node!) == "Finished live with a fake answer." })
    )
    vm.stop()
}

@Test @MainActor func childFinishingWhileViewedKeepsItsAnswerPreview() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(
            sessionId: "sub-1",
            messages: [assistantMessage("The child's final fake answer.")]
        ),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    vm.selectSubagentNode("sub-1")
    #expect(await waitUntil { vm.childConnectionState == .attached })

    // The worker goes away (passivated / finished): the roster refresh moves
    // the view to the summary page, and the last assistant text the child
    // produced is kept as its answer preview (issue #51).
    var rows = defaultRows()
    rows.removeAll { $0.activeSessionId == "sub-1" }
    rows.append(
        childRow(
            id: "sub-1",
            parentFile: "/tmp/pf-child/root-1.jsonl",
            depth: 1,
            online: false,
            firstMessage: "Fake task for sub-1.",
            taskState: "completed"
        )
    )
    lister.setSessions(rows)
    await vm.refreshNow()

    #expect(vm.viewedSubagentChild?.id == "sub-1")
    #expect(vm.viewedSubagentChild?.workerLoaded == false)
    #expect(await waitUntil {
        attacher.latestHandle(for: "sub-1")?.isDetached() == true
    })
    #expect(vm.childConnectionState == .none)
    #expect(
        vm.subagentAnswerPreview(for: vm.viewedSubagentChild!) == "The child's final fake answer."
    )
    vm.stop()
}

// Two parents can report the same child id: previews stay scoped to the
// verified parent (issue #323) — within one tree (nested children), while a
// grandchild is viewed, and across two roots.

@Test @MainActor func sameChildIDUnderTwoParentsInOneTreeKeepsPreviewsSeparate() async throws {
    let dir = makeTempDir()
    let rows = [
        rootRow(),
        childRow(
            id: "sub-1",
            parentFile: "/tmp/pf-child/root-1.jsonl",
            depth: 1,
            online: true,
            firstMessage: "Fake task for sub-1."
        ),
        childRow(
            id: "dup-at-root",
            parentFile: "/tmp/pf-child/root-1.jsonl",
            depth: 1,
            online: false,
            taskState: "completed",
            rlmChildId: "dup"
        ),
        childRow(
            id: "dup-under-sub-1",
            parentFile: "/tmp/pf-child/sub-1.jsonl",
            depth: 2,
            online: false,
            taskState: "completed",
            rlmChildId: "dup"
        ),
    ]
    let lister = FakeChildLister(sessions: rows)
    // The root's history carries a terminal notice for its own child "dup".
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(
            sessionId: "root-1",
            messages: [terminalNoticeMessage(childId: "dup", preview: "Root's dup finished with fake data.")]
        ),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })

    // The root's direct child "dup" gets the root's captured notice…
    vm.selectSubagentNode("dup-at-root")
    let rootDup = try #require(vm.viewedSubagentChild)
    #expect(vm.subagentAnswerPreview(for: rootDup) == "Root's dup finished with fake data.")

    // …while sub-1's grandchild "dup" gets no captured preview at all.
    vm.selectSubagentNode("dup-under-sub-1")
    let grandDup = try #require(vm.viewedSubagentChild)
    #expect(grandDup.rlmChildId == "dup")
    #expect(vm.subagentAnswerPreview(for: grandDup) == nil)
    vm.stop()
}

@Test @MainActor func grandchildFinishingWhileViewedKeysItsPreviewByItsOwnParent() async throws {
    let dir = makeTempDir()
    let rows = [
        rootRow(),
        childRow(
            id: "sub-1",
            parentFile: "/tmp/pf-child/root-1.jsonl",
            depth: 1,
            online: true,
            firstMessage: "Fake task for sub-1."
        ),
        childRow(
            id: "dup-at-root",
            parentFile: "/tmp/pf-child/root-1.jsonl",
            depth: 1,
            online: false,
            taskState: "completed",
            rlmChildId: "dup"
        ),
        childRow(
            id: "dup-under-sub-1",
            parentFile: "/tmp/pf-child/sub-1.jsonl",
            depth: 2,
            online: true,
            firstMessage: "Fake task for the grandchild.",
            rlmChildId: "dup"
        ),
    ]
    let lister = FakeChildLister(sessions: rows)
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(
            sessionId: "root-1",
            messages: [terminalNoticeMessage(childId: "dup", preview: "Root's dup finished with fake data.")]
        ),
        "dup-under-sub-1": fakeSnapshot(
            sessionId: "dup-under-sub-1",
            messages: [assistantMessage("Grandchild's own fake answer.")]
        ),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    vm.selectSubagentNode("dup-under-sub-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })

    // The roster refresh reports the grandchild finished (worker unloaded):
    // the view falls back to the summary page, and the transcript capture is
    // keyed under the grandchild's own parent (sub-1), not the root.
    let offlineRows = [
        rootRow(),
        childRow(
            id: "sub-1",
            parentFile: "/tmp/pf-child/root-1.jsonl",
            depth: 1,
            online: true,
            firstMessage: "Fake task for sub-1."
        ),
        childRow(
            id: "dup-at-root",
            parentFile: "/tmp/pf-child/root-1.jsonl",
            depth: 1,
            online: false,
            taskState: "completed",
            rlmChildId: "dup"
        ),
        childRow(
            id: "dup-under-sub-1",
            parentFile: "/tmp/pf-child/sub-1.jsonl",
            depth: 2,
            online: false,
            taskState: "completed",
            rlmChildId: "dup"
        ),
    ]
    lister.setSessions(offlineRows)
    await vm.refreshNow()

    let grandchild = try #require(vm.viewedSubagentChild)
    #expect(grandchild.id == "dup-under-sub-1")
    #expect(grandchild.workerLoaded == false)
    #expect(vm.childConnectionState == .none)
    #expect(vm.subagentAnswerPreview(for: grandchild) == "Grandchild's own fake answer.")

    // The root's own child "dup" still shows the root's captured notice.
    vm.selectSubagentNode("dup-at-root")
    let rootDup = try #require(vm.viewedSubagentChild)
    #expect(vm.subagentAnswerPreview(for: rootDup) == "Root's dup finished with fake data.")
    vm.stop()
}

@Test @MainActor func sameChildIDAcrossTwoRootsKeepsPreviewsSeparate() async throws {
    let dir = makeTempDir()
    let rows = [
        rootRow(),
        DaemonSessionInfo(
            activeSessionId: "root-2",
            sessionId: "root-2",
            name: "bot-beta",
            activity: "idle",
            hasLiveWorker: true,
            rlmDepth: 0,
            sessionFile: "/tmp/pf-child/root-2.jsonl"
        ),
        childRow(
            id: "dup-alpha",
            parentFile: "/tmp/pf-child/root-1.jsonl",
            depth: 1,
            online: false,
            taskState: "completed",
            rlmChildId: "dup"
        ),
        childRow(
            id: "dup-beta",
            parentFile: "/tmp/pf-child/root-2.jsonl",
            depth: 1,
            online: false,
            taskState: "completed",
            rlmChildId: "dup"
        ),
    ]
    let lister = FakeChildLister(sessions: rows)
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(
            sessionId: "root-1",
            messages: [terminalNoticeMessage(childId: "dup", preview: "Alpha root's fake answer.")]
        ),
        "root-2": fakeSnapshot(sessionId: "root-2"),
    ])
    let fleetFile = writeFleetJSON(
        dir,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "root-1", "status": "active"},
            {"name": "bot-beta", "sessionId": "root-2", "status": "active"}
            """#
    )
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    vm.selectSubagentNode("dup-alpha")
    let alphaDup = try #require(vm.viewedSubagentChild)
    #expect(vm.subagentAnswerPreview(for: alphaDup) == "Alpha root's fake answer.")

    // The cache is never cleared on selection switch: bot-beta's child with
    // the same child id still gets no captured preview.
    vm.select("bot-beta")
    try #require(await waitUntil { vm.connectionState == .attached })
    vm.selectSubagentNode("dup-beta")
    let betaDup = try #require(vm.viewedSubagentChild)
    #expect(vm.subagentAnswerPreview(for: betaDup) == nil)
    vm.stop()
}

/// Rows for the parent-unload preview tests (issue #323): a live parent and
/// grandchild whose row keys are live ids, plus unloaded variants keyed by
/// the durable id — all linked through stable session file paths.
private func liveParentRow() -> DaemonSessionInfo {
    childRow(
        id: "sub-1-live",
        sessionId: "sub-1-durable",
        sessionFile: "/tmp/pf-child/sub-1.jsonl",
        parentFile: "/tmp/pf-child/root-1.jsonl",
        depth: 1,
        online: true,
        firstMessage: "Fake task for sub-1."
    )
}

/// The live grandchild under the live parent; same `rlmChildId` as the
/// root's finished child, so only the parent key tells them apart.
private func liveGrandchildRow(id: String = "g-live") -> DaemonSessionInfo {
    childRow(
        id: id,
        sessionId: "g-durable",
        sessionFile: "/tmp/pf-child/g.jsonl",
        parentFile: "/tmp/pf-child/sub-1.jsonl",
        depth: 2,
        online: true,
        firstMessage: "Fake task for the grandchild.",
        rlmChildId: "dup"
    )
}

/// The root's own finished child with the same child id as the grandchild.
private func rootDupRow() -> DaemonSessionInfo {
    childRow(
        id: "dup-at-root",
        parentFile: "/tmp/pf-child/root-1.jsonl",
        depth: 1,
        online: false,
        taskState: "completed",
        rlmChildId: "dup"
    )
}

/// The grandchild after its worker unloaded: the row key is now the durable
/// id, and the session file stays the same so the tree links stay intact.
private func offlineGrandchildRow() -> DaemonSessionInfo {
    childRow(
        id: "g-durable",
        sessionId: "g-durable",
        sessionFile: "/tmp/pf-child/g.jsonl",
        parentFile: "/tmp/pf-child/sub-1.jsonl",
        depth: 2,
        online: false,
        taskState: "completed",
        rlmChildId: "dup"
    )
}

/// The parent after its worker unloaded: its row key flips from the live id
/// to the durable id too.
private func offlineParentRow() -> DaemonSessionInfo {
    childRow(
        id: "sub-1-durable",
        sessionId: "sub-1-durable",
        sessionFile: "/tmp/pf-child/sub-1.jsonl",
        parentFile: "/tmp/pf-child/root-1.jsonl",
        depth: 1,
        online: false,
        taskState: "completed"
    )
}

// MARK: - Parent unload keeps the preview (issue #323)

@Test @MainActor func grandchildPreviewSurvivesItsParentUnloading() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: [
        rootRow(), liveParentRow(), liveGrandchildRow(), rootDupRow(),
    ])
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(
            sessionId: "root-1",
            messages: [terminalNoticeMessage(childId: "dup", preview: "Root's dup finished with fake data.")]
        ),
        "g-live": fakeSnapshot(
            sessionId: "g-live",
            messages: [assistantMessage("Grandchild's own fake answer.")]
        ),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    vm.selectSubagentNode("g-live")
    try #require(await waitUntil { vm.childConnectionState == .attached })

    // The grandchild unloads first (its row key becomes its durable id)
    // while the parent stays live: the capture is keyed by the parent's
    // durable id, so the summary page still finds it.
    lister.setSessions([rootRow(), liveParentRow(), offlineGrandchildRow(), rootDupRow()])
    await vm.refreshNow()
    #expect(vm.childViewNotice == nil)
    let grandchild = try #require(vm.viewedSubagentChild)
    #expect(grandchild.id == "g-durable")
    #expect(!grandchild.workerLoaded)
    #expect(vm.childConnectionState == .none)
    #expect(await waitUntil { attacher.latestHandle(for: "g-live")?.isDetached() == true })
    #expect(vm.subagentAnswerPreview(for: grandchild) == "Grandchild's own fake answer.")

    // The parent unloads next (its row key flips from live to durable as
    // well): the lookup still resolves the same durable parent id.
    lister.setSessions([rootRow(), offlineParentRow(), offlineGrandchildRow(), rootDupRow()])
    await vm.refreshNow()
    #expect(vm.childViewNotice == nil)
    let reloadedGrandchild = try #require(vm.viewedSubagentChild)
    #expect(reloadedGrandchild.id == "g-durable")
    #expect(vm.subagentAnswerPreview(for: reloadedGrandchild) == "Grandchild's own fake answer.")

    // The root's own "dup" keeps its root-keyed notice: the grandchild's
    // capture did not leak onto it, and the root's did not overwrite the
    // grandchild's.
    vm.selectSubagentNode("dup-at-root")
    let rootDup = try #require(vm.viewedSubagentChild)
    #expect(vm.subagentAnswerPreview(for: rootDup) == "Root's dup finished with fake data.")
    vm.stop()
}

@Test @MainActor func grandchildAndParentUnloadingInOneRefreshKeepsPreview() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: [
        rootRow(), liveParentRow(), liveGrandchildRow(), rootDupRow(),
    ])
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(
            sessionId: "root-1",
            messages: [terminalNoticeMessage(childId: "dup", preview: "Root's dup finished with fake data.")]
        ),
        "g-live": fakeSnapshot(
            sessionId: "g-live",
            messages: [assistantMessage("Grandchild's own fake answer.")]
        ),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    vm.selectSubagentNode("g-live")
    try #require(await waitUntil { vm.childConnectionState == .attached })

    // Both the grandchild and its parent unload in one refresh: the capture
    // was keyed by the parent's durable id at attach time, so it survives
    // both row keys flipping at once.
    lister.setSessions([rootRow(), offlineParentRow(), offlineGrandchildRow(), rootDupRow()])
    await vm.refreshNow()
    #expect(vm.childViewNotice == nil)
    let grandchild = try #require(vm.viewedSubagentChild)
    #expect(vm.viewedSubagentPath.map(\.id) == ["root-1", "sub-1-durable", "g-durable"])
    #expect(!grandchild.workerLoaded)
    #expect(vm.childConnectionState == .none)
    #expect(vm.subagentAnswerPreview(for: grandchild) == "Grandchild's own fake answer.")

    // The root's own child keeps its root-keyed notice.
    vm.selectSubagentNode("dup-at-root")
    let rootDup = try #require(vm.viewedSubagentChild)
    #expect(vm.subagentAnswerPreview(for: rootDup) == "Root's dup finished with fake data.")
    vm.stop()
}

// MARK: - Reload keeps the selected child

private enum ChildReloadPath: CaseIterable {
    case fromSummary, throughSummary, betweenRefreshes
}

@Test(arguments: ChildReloadPath.allCases)
@MainActor private func childReloadKeepsTheSameSelection(path: ChildReloadPath) async throws {
    let offlineRows = [rootRow(), offlineParentRow(), offlineGrandchildRow(), rootDupRow()]
    let liveRows = [rootRow(), liveParentRow(), liveGrandchildRow(), rootDupRow()]
    let startsOffline = path == .fromSummary
    let lister = FakeChildLister(sessions: startsOffline ? offlineRows : liveRows)
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "g-live": fakeSnapshot(sessionId: "g-live"),
        "g-reloaded": fakeSnapshot(sessionId: "g-reloaded"),
    ])
    let vm = makeViewModel(dir: makeTempDir(), lister: lister, attacher: attacher)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    vm.selectSubagentNode(startsOffline ? "g-durable" : "g-live")
    if !startsOffline {
        try #require(await waitUntil { vm.childConnectionState == .attached })
    }
    if path == .throughSummary {
        lister.setSessions(offlineRows)
        await vm.refreshNow()
    }
    if path != .betweenRefreshes {
        #expect(vm.viewedSubagentChild?.id == "g-durable")
        #expect(vm.viewedSubagentChild?.workerLoaded == false)
        #expect(vm.childConnectionState == .none)
        #expect(vm.childViewNotice == nil)
    }

    lister.setSessions([rootRow(), liveParentRow(), liveGrandchildRow(id: "g-reloaded"), rootDupRow()])
    await vm.refreshNow()
    #expect(vm.viewedSubagentPath.map(\.id) == ["root-1", "sub-1-live", "g-reloaded"])
    #expect(vm.viewedSubagentChild?.workerLoaded == true)
    #expect(vm.childViewNotice == nil)
    #expect(await waitUntil { vm.childConnectionState == .attached })
    #expect(attacher.recordedAttachedIds().contains("g-reloaded"))
}

// MARK: - Deletion fallback and stable selection

@Test @MainActor func rosterRefreshUpdatesAndRemovesThinkingLevelWithoutReattaching() async throws {
    func rows(level: String?) -> [DaemonSessionInfo] {
        [rootRow(), childRow(
            id: "sub-1", parentFile: "/tmp/pf-child/root-1.jsonl", depth: 1, online: true,
            thinkingLevel: level
        )]
    }

    let lister = FakeChildLister(sessions: rows(level: "low"))
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
    ])
    let vm = makeViewModel(dir: makeTempDir(), lister: lister, attacher: attacher)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })
    #expect(vm.selectedSubagentNode?.thinkingLevel == .low)
    let originalAttachments = attacher.recordedAttachedIds()

    lister.setSessions(rows(level: "max"))
    await vm.refreshNow()
    #expect(vm.selectedSubagentNode?.id == "sub-1")
    #expect(vm.selectedSubagentNode?.thinkingLevel == .max)

    lister.setSessions(rows(level: nil))
    await vm.refreshNow()
    #expect(vm.selectedSubagentNode?.id == "sub-1")
    #expect(vm.selectedSubagentNode?.thinkingLevel == nil)
    #expect(vm.childConnectionState == .attached)
    #expect(attacher.recordedAttachedIds() == originalAttachments)
}

@Test @MainActor func deletedViewedChildFallsBackToItsParentWithANotice() async throws {
    let dir = makeTempDir()
    let initialRows = defaultRows() + [rootRow(id: "root-2")]
    let lister = FakeChildLister(sessions: initialRows)
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "root-2": fakeSnapshot(sessionId: "root-2"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
        "sub-1-1": fakeSnapshot(sessionId: "sub-1-1"),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    vm.selectSubagentNode("sub-1-1")
    #expect(await waitUntil { vm.childConnectionState == .attached })

    // The grandchild's row disappears: the view falls back to its parent
    // (sub-1) and shows a notice (issue #51).
    var rows = initialRows
    rows.removeAll { $0.activeSessionId == "sub-1-1" }
    lister.setSessions(rows)
    await vm.refreshNow()

    #expect(vm.selectedSubagentNode?.id == "sub-1")
    #expect(vm.isViewingSubagentChild)
    let notice = "sub-1-1-worker is no longer listed — showing its parent."
    #expect(vm.childViewNotice == notice)
    vm.selectSubagentNode("sub-1")
    #expect(vm.childViewNotice == notice)

    vm.goToParentSubagentNode()
    #expect(!vm.isViewingSubagentChild)
    #expect(vm.childViewNotice == nil)
    vm.selectSubagentNode("sub-1")
    #expect(vm.childViewNotice == nil)

    // If the grandchild and its parent disappear together, the notice names the root destination.
    lister.setSessions(initialRows)
    await vm.refreshNow()
    vm.selectSubagentNode("sub-1-1")
    try #require(vm.viewedSubagentChild?.id == "sub-1-1")
    rows.removeAll { $0.activeSessionId == "sub-1" }
    lister.setSessions(rows)
    await vm.refreshNow()
    #expect(!vm.isViewingSubagentChild)
    #expect(vm.selectedSubagentNode?.id == "root-1")
    #expect(vm.childViewNotice == "sub-1-1-worker is no longer listed — showing the root.")

    try #require(vm.select(key: "root-2", in: .sessions))
    #expect(vm.selectedSubagentNode?.id == "root-2")
    #expect(vm.childViewNotice == nil)
    vm.stop()
}

@Test @MainActor func newChildrenNeverMoveTheTreeSelection() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    vm.selectSubagentNode("sub-1")
    #expect(await waitUntil { vm.childConnectionState == .attached })

    // A brand-new sibling appears: the selection stays where it was
    // (issue #51).
    var rows = defaultRows()
    rows.append(
        childRow(
            id: "sub-new",
            parentFile: "/tmp/pf-child/root-1.jsonl",
            depth: 1,
            online: true,
            firstMessage: "A brand-new fake task."
        )
    )
    lister.setSessions(rows)
    await vm.refreshNow()

    #expect(vm.selectedSubagentNode?.id == "sub-1")
    #expect(vm.viewedSubagentPath.map(\.id) == ["root-1", "sub-1"])
    vm.stop()
}

@Test @MainActor func selectingRootRowStaysOnRootWhenItsWorkerUnloads() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: [rootRow(id: "root-live", sessionId: "root-1"), liveParentRow()])
    let attacher = FakeChildAttacher(snapshots: [
        "root-live": fakeSnapshot(sessionId: "root-live"),
        "sub-1-live": fakeSnapshot(sessionId: "sub-1-live"),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    vm.selectSubagentNode("sub-1-live")
    try #require(vm.isViewingSubagentChild)

    vm.selectSubagentNode("root-live")
    #expect(vm.selectedSubagentNodeID == nil)
    #expect(vm.viewedSubagentPath.map(\.id) == ["root-live"])

    lister.setSessions([rootRow(online: false), offlineParentRow()])
    await vm.refreshNow()
    #expect(vm.selectedSubagentNodeID == nil)
    #expect(vm.viewedSubagentPath.map(\.id) == ["root-1"])
    #expect(!vm.isViewingSubagentChild)
    #expect(vm.childViewNotice == nil)
}

// MARK: - Cmd+[ (go to parent)

@Test @MainActor func goToParentWalksTheBreadcrumbUpwards() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
        "sub-1-1": fakeSnapshot(sessionId: "sub-1-1"),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")

    // At the root Cmd+[ does nothing.
    #expect(!vm.canGoToParentSubagentNode)
    vm.goToParentSubagentNode()
    #expect(vm.selectedSubagentNode?.id == "root-1")

    // Grandchild -> child -> root, one level per press (issue #51).
    vm.selectSubagentNode("sub-1-1")
    #expect(vm.viewedSubagentPath.map(\.id) == ["root-1", "sub-1", "sub-1-1"])
    #expect(vm.canGoToParentSubagentNode)
    vm.goToParentSubagentNode()
    #expect(vm.selectedSubagentNode?.id == "sub-1")
    vm.goToParentSubagentNode()
    #expect(vm.selectedSubagentNodeID == nil)
    #expect(vm.selectedSubagentNode?.id == "root-1")
    #expect(!vm.isViewingSubagentChild)
    vm.stop()
}

// MARK: - Failed child: red dot

@Test @MainActor func panelSeenStateFollowsTheConfirmedSessionsKey() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let liveID = "root-live"
    let durableID = "root-durable"
    let rootFile = "/tmp/pf-child/root-durable.jsonl"
    func root(sessionId: String?) -> DaemonSessionInfo {
        DaemonSessionInfo(activeSessionId: liveID, sessionId: sessionId, hasLiveWorker: true, sessionFile: rootFile)
    }
    let failedChild = childRow(id: "sub-err", parentFile: rootFile, depth: 1, online: false, taskState: "error")
    let lister = FakeChildLister(sessions: [root(sessionId: nil), failedChild])
    let attacher = FakeChildAttacher(snapshots: [liveID: fakeSnapshot(sessionId: liveID)])
    try store.save(AppState(sidebarList: .sessions))
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    defer { vm.stop() }
    await vm.refreshNow()
    try #require(vm.selectedKey == liveID)
    try #require(vm.hasUnopenedSubagentFailure(liveID))
    vm.markSubagentPanelOpened()
    #expect(store.load().subagentSeenFailedChildren[liveID] == ["sub-err"])
    #expect(!vm.hasUnopenedSubagentFailure(liveID))

    // The same worker remains live while the roster confirms its durable Sessions key.
    lister.setSessions([root(sessionId: durableID), failedChild])
    await vm.refreshNow()
    try #require(vm.selectedKey == durableID)
    try #require(vm.selectedSubagentTree?.errorDescendants.count == 1)
    #expect(!vm.hasUnopenedSubagentFailure(durableID))
    #expect(vm.selectedSubagentLineInfo?.hasUnopenedFailure == false)
    #expect(store.load().subagentSeenFailedChildren[durableID] == ["sub-err"])
}

@Test @MainActor func openingAFailedChildClearsTheRedDot() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")

    // The failed descendant is unseen: red dot on the row.
    #expect(vm.hasUnopenedSubagentFailure("bot-alpha"))
    #expect(vm.selectedSubagentLineInfo?.hasUnopenedFailure == true)

    // Opening the failed child clears it and persists the seen ids
    // (issue #51), like opening the panel does.
    vm.selectSubagentNode("sub-err")
    #expect(vm.viewedSubagentChild?.outcome == .error)
    #expect(vm.hasUnopenedSubagentFailure("bot-alpha") == false)
    #expect(vm.selectedSubagentLineInfo?.hasUnopenedFailure == false)
    let saved = StateStore(url: dir.appendingPathComponent("state.json")).load()
    #expect(saved.subagentSeenFailedChildren["bot-alpha"] == ["sub-err"])
    vm.stop()
}

@Test @MainActor func unloadedFailedChildTimestampBumpKeepsTheClearedDot() async throws {
    // The #473 regression: a seen failed child unloads, and a later roster
    // refresh bumps its fallback modified timestamp far past every earlier
    // comparison point. Seen state is keyed by failure identity, not
    // timestamps, so the cleared dot stays cleared; a new failure with an
    // unseen id still re-arms it.
    let dir = makeTempDir()
    let rootFile = "/tmp/pf-child/root-1.jsonl"
    func failedChildRow(id: String, activityAt: Date?) -> DaemonSessionInfo {
        DaemonSessionInfo(
            activeSessionId: id, sessionId: id, name: "\(id)-worker",
            activity: "idle", hasLiveWorker: false, lastActivityAt: activityAt,
            rlmDepth: 1, sessionFile: "/tmp/pf-child/\(id).jsonl",
            parentSessionPath: rootFile, rlmChildId: id, createdAt: date(10),
            taskState: "error"
        )
    }
    let lister = FakeChildLister(sessions: [rootRow(), failedChildRow(id: "sub-err", activityAt: date(50))])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: FakeChildAttacher())
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(vm.hasUnopenedSubagentFailure("bot-alpha"))
    vm.markSubagentPanelOpened()
    try #require(!vm.hasUnopenedSubagentFailure("bot-alpha"))

    // The child unloads; the next refresh reports the same failure row with
    // its fallback modified timestamp bumped far into the future.
    lister.setSessions([
        rootRow(online: false),
        failedChildRow(id: "sub-err", activityAt: date(999_999)),
    ])
    await vm.refreshNow()
    try #require(vm.selectedSubagentTree?.errorDescendants.first?.lastActivityAt == date(999_999))
    #expect(!vm.hasUnopenedSubagentFailure("bot-alpha"))
    #expect(vm.selectedSubagentLineInfo?.hasUnopenedFailure == false)

    // A new failure with an unseen id re-arms the dot.
    lister.setSessions([
        rootRow(online: false),
        failedChildRow(id: "sub-err", activityAt: date(999_999)),
        failedChildRow(id: "sub-err-2", activityAt: date(1_000_000)),
    ])
    await vm.refreshNow()
    #expect(vm.hasUnopenedSubagentFailure("bot-alpha"))
    #expect(vm.selectedSubagentLineInfo?.hasUnopenedFailure == true)
}

@Test @MainActor func seenFailureStaysSeenWhenTheRowReloadsUnderANewLiveID() async throws {
    // #473 with #443: a failed child's live id changes when its worker
    // unloads and reloads. The seen set records both the live and the
    // durable id, and a new live id for an already-seen durable session is
    // unioned in on first sight, so the failure stays seen.
    let dir = makeTempDir()
    let rootFile = "/tmp/pf-child/root-1.jsonl"
    func failedChildRow(activeID: String) -> DaemonSessionInfo {
        DaemonSessionInfo(
            activeSessionId: activeID, sessionId: "sub-durable", name: "sub-worker",
            activity: "idle", hasLiveWorker: true, lastActivityAt: date(50),
            rlmDepth: 1, sessionFile: "/tmp/pf-child/sub-durable.jsonl",
            parentSessionPath: rootFile, rlmChildId: "sub-err", createdAt: date(10),
            taskState: "error"
        )
    }
    let lister = FakeChildLister(sessions: [rootRow(), failedChildRow(activeID: "sub-live-1")])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let vm = makeViewModel(dir: dir, lister: lister, attacher: FakeChildAttacher())
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(vm.hasUnopenedSubagentFailure("bot-alpha"))
    vm.markSubagentPanelOpened()
    try #require(!vm.hasUnopenedSubagentFailure("bot-alpha"))
    // Both the live id and the durable id were recorded as seen.
    #expect(store.load().subagentSeenFailedChildren["bot-alpha"] == ["sub-live-1", "sub-durable"])

    // The worker reloads under a new live id (same durable session).
    lister.setSessions([rootRow(), failedChildRow(activeID: "sub-live-2")])
    await vm.refreshNow()
    #expect(!vm.hasUnopenedSubagentFailure("bot-alpha"))
    #expect(vm.selectedSubagentLineInfo?.hasUnopenedFailure == false)
    // The new live id joined the persisted set on first sight.
    #expect(store.load().subagentSeenFailedChildren["bot-alpha"]
        == ["sub-live-1", "sub-live-2", "sub-durable"])
}

@Test @MainActor func seenFailureRearmsWhenTheSameSessionRunsAgain() async throws {
    // N1 hardening: a live worker can be flagged failed and later run
    // again, so an id in the seen set is not a settled failure. While the
    // descendant is observed running, its ids leave the seen set, and a
    // re-failure of the same session re-arms the dot.
    let dir = makeTempDir()
    let rootFile = "/tmp/pf-child/root-1.jsonl"
    func childRow(running: Bool) -> DaemonSessionInfo {
        DaemonSessionInfo(
            activeSessionId: "sub-err", sessionId: "sub-err", name: "sub-err-worker",
            activity: running ? "working" : "idle",
            hasLiveWorker: running,
            lastActivityAt: date(50),
            rlmDepth: 1, sessionFile: "/tmp/pf-child/sub-err.jsonl",
            parentSessionPath: rootFile, rlmChildId: "sub-err", createdAt: date(10),
            taskState: running ? nil : "error"
        )
    }
    let lister = FakeChildLister(sessions: [rootRow(), childRow(running: false)])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let vm = makeViewModel(dir: dir, lister: lister, attacher: FakeChildAttacher())
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(vm.hasUnopenedSubagentFailure("bot-alpha"))
    vm.markSubagentPanelOpened()
    try #require(!vm.hasUnopenedSubagentFailure("bot-alpha"))
    try #require(store.load().subagentSeenFailedChildren["bot-alpha"] == ["sub-err"])

    // The same session runs again: its id leaves the seen set.
    lister.setSessions([rootRow(), childRow(running: true)])
    await vm.refreshNow()
    try #require(vm.selectedSubagentTree?.errorDescendants.isEmpty == true)
    #expect(store.load().subagentSeenFailedChildren["bot-alpha"]?.isEmpty == true)

    // It fails again under the same id: the dot re-arms.
    lister.setSessions([rootRow(), childRow(running: false)])
    await vm.refreshNow()
    #expect(vm.hasUnopenedSubagentFailure("bot-alpha"))
    #expect(vm.selectedSubagentLineInfo?.hasUnopenedFailure == true)
}

@Test @MainActor func durableIDBackfillKeepsAFailureSeenAcrossLiveIDChanges() async throws {
    // N2 hardening: the durable id can be missing when the failure is first
    // seen and appear on a later roster row; the seen set backfills it, so a
    // later live-id change of the same session stays seen.
    let dir = makeTempDir()
    let rootFile = "/tmp/pf-child/root-1.jsonl"
    func failedChildRow(activeID: String, durableID: String?) -> DaemonSessionInfo {
        DaemonSessionInfo(
            activeSessionId: activeID, sessionId: durableID, name: "sub-worker",
            activity: "idle", hasLiveWorker: true, lastActivityAt: date(50),
            rlmDepth: 1, sessionFile: "/tmp/pf-child/sub-durable.jsonl",
            parentSessionPath: rootFile, rlmChildId: "sub-err", createdAt: date(10),
            taskState: "error"
        )
    }
    let lister = FakeChildLister(sessions: [rootRow(), failedChildRow(activeID: "sub-live-1", durableID: nil)])
    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let vm = makeViewModel(dir: dir, lister: lister, attacher: FakeChildAttacher())
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(vm.hasUnopenedSubagentFailure("bot-alpha"))
    vm.markSubagentPanelOpened()
    try #require(store.load().subagentSeenFailedChildren["bot-alpha"] == ["sub-live-1"])

    // The roster later reports the durable id for the same live row: the
    // set backfills it.
    lister.setSessions([rootRow(), failedChildRow(activeID: "sub-live-1", durableID: "sub-durable")])
    await vm.refreshNow()
    #expect(!vm.hasUnopenedSubagentFailure("bot-alpha"))
    #expect(store.load().subagentSeenFailedChildren["bot-alpha"] == ["sub-live-1", "sub-durable"])

    // The worker reloads under a new live id: still seen.
    lister.setSessions([rootRow(), failedChildRow(activeID: "sub-live-2", durableID: "sub-durable")])
    await vm.refreshNow()
    #expect(!vm.hasUnopenedSubagentFailure("bot-alpha"))
    #expect(store.load().subagentSeenFailedChildren["bot-alpha"]
        == ["sub-live-1", "sub-live-2", "sub-durable"])
}

// MARK: - Child transcript and ctx

@Test @MainActor func childLiveEventsFeedTheChildConversationOnly() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })
    let rootItemsBefore = vm.conversation.items.count
    vm.selectSubagentNode("sub-1")
    #expect(await waitUntil { vm.childConnectionState == .attached })
    let childHandle = attacher.latestHandle(for: "sub-1")

    // A live event on the child lands in the child conversation, not the
    // root's (issue #51).
    childHandle?.push(
        sessionEventFrame(
            sessionId: "sub-1",
            sequence: 4,
            event: .object([
                "type": .string("message_end"),
                "message": assistantMessage("Live fake child reply."),
            ])
        )
    )
    #expect(await waitUntil {
        vm.childConversation.items.contains { item in
            if case let .assistant(assistant) = item {
                return assistant.text == "Live fake child reply."
            }
            return false
        }
    })
    #expect(vm.conversation.items.count == rootItemsBefore)
    vm.stop()
}

// MARK: - Child reconnect keeps its cursor (#331)

private final class ReplacementSleepGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waits: [TimeInterval] = []
    private var cancellations = 0
    private var pending: AsyncStream<Void>.Continuation?

    var durations: [TimeInterval] { lock.withLock { waits } }
    var cancelledCount: Int { lock.withLock { cancellations } }

    func sleep(_ duration: TimeInterval) async throws {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        lock.withLock {
            waits.append(duration)
            pending = continuation
        }
        try await withTaskCancellationHandler {
            for await _ in stream {}
            try Task.checkCancellation()
        } onCancel: {
            self.lock.withLock { self.cancellations += 1 }
            continuation.finish()
        }
    }

    func release() {
        let continuation = lock.withLock {
            defer { pending = nil }
            return pending
        }
        continuation?.finish()
    }
}

@Test(arguments: [false, true]) @MainActor
func persistentGenerationMismatchSpacesReplacementAttaches(child: Bool) async throws {
    let liveID = child ? "sub-1" : "root-1"
    let text = "Fake snapshot retained during pacing."
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1", messages: [assistantMessage(text)]),
        "sub-1": fakeSnapshot(sessionId: "sub-1", messages: [assistantMessage(text)]),
    ])
    let clock = MutableClock()
    let gate = ReplacementSleepGate()
    let vm = makeViewModel(
        dir: makeTempDir(), lister: FakeChildLister(sessions: defaultRows()), attacher: attacher,
        reconnectDelay: 1, now: { clock.now }, sleep: gate.sleep
    )
    defer { vm.stop(); gate.release() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    if child { vm.selectSubagentNode("sub-1") }

    func connectionState() -> ConversationConnectionState { child ? vm.childConnectionState : vm.connectionState }
    func attachCount() -> Int { attacher.recordedAttachedIds().filter { $0 == liveID }.count }
    try #require(await waitUntil { connectionState() == .attached })
    let mismatch = sessionEventFrame(
        sessionId: liveID, sequence: 2, generation: "g2", event: childMessageEnd("Fake foreign worker frame.")
    )
    let first = try #require(attacher.latestHandle(for: liveID))
    first.push(mismatch)
    try #require(await waitUntil { attachCount() == 2 && connectionState() == .attached })
    #expect(gate.durations.isEmpty)

    let expected: [TimeInterval] = [1, 2, 4]
    for (index, delay) in expected.enumerated() {
        let before = attachCount()
        let previous = try #require(attacher.latestHandle(for: liveID))
        previous.push(mismatch)
        try #require(await waitUntil { gate.durations.count == index + 1 })
        #expect(gate.durations == Array(expected.prefix(index + 1)))
        #expect(attachCount() == before)
        #expect(previous.detaches() == 1)
        #expect(connectionState() == .reconnecting("Reconnecting to daemon…"))
        #expect(childAssistantTexts(child ? vm.childConversation : vm.conversation) == [text])

        clock.advance(delay)
        gate.release()
        try #require(await waitUntil { attachCount() == before + 1 && connectionState() == .attached })
    }

    clock.advance(60)
    let last = try #require(attacher.latestHandle(for: liveID))
    last.push(mismatch)
    try #require(await waitUntil { attachCount() == 6 && connectionState() == .attached })
    #expect(gate.durations == expected)
}

@Test @MainActor func aLateDropDoesNotShortenTheReplacementWait() async throws {
    let attacher = FakeChildAttacher(snapshots: ["root-1": fakeSnapshot(sessionId: "root-1")])
    let clock = MutableClock()
    let gate = ReplacementSleepGate()
    let vm = makeViewModel(
        dir: makeTempDir(), lister: FakeChildLister(sessions: defaultRows()), attacher: attacher,
        reconnectDelay: 1, now: { clock.now }, sleep: gate.sleep
    )
    defer { vm.stop(); gate.release() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    let mismatch = sessionEventFrame(
        sessionId: "root-1", sequence: 2, generation: "g2", event: childMessageEnd("Fake foreign worker frame.")
    )
    let first = try #require(attacher.latestHandle(for: "root-1"))
    first.push(mismatch)
    try #require(await waitUntil { attacher.recordedAttachedIds().count == 2 && vm.connectionState == .attached })
    let second = try #require(attacher.latestHandle(for: "root-1"))
    second.push(mismatch)
    try #require(await waitUntil { gate.durations == [1] })
    #expect(second.detaches() == 1)
    second.triggerDisconnect(evenIfDetached: true)
    await Task { @MainActor in }.value
    #expect(gate.cancelledCount == 0)
    #expect(attacher.recordedAttachedIds().count == 2)

    clock.advance(1)
    gate.release()
    try #require(await waitUntil { attacher.recordedAttachedIds().count == 3 && vm.connectionState == .attached })
    #expect(gate.cancelledCount == 0)
}

@Test @MainActor func childWorkerReplacementRejectsOldFramesAndResumesFromNewSnapshot() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1", messages: [assistantMessage("Fake old snapshot.")], working: true),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, reconnectDelay: 0)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    let rootHandle = try #require(attacher.latestHandle(for: "root-1"))
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })
    let oldHandle = try #require(attacher.latestHandle(for: "sub-1"))
    let oldItems = vm.childConversation.items
    let oldCursor = ResumeCursor(activeSessionId: "sub-1", generation: "g1", sequence: 1)
    try #require(childAssistantTexts(vm.childConversation) == ["Fake old snapshot."])
    try #require(vm.childConversation.resumeCursor == oldCursor)
    try #require(vm.childConversation.isWorking)

    attacher.setSnapshot(fakeSnapshot(
        sessionId: "sub-1", messages: [assistantMessage("Fake new snapshot.")], generation: "g2", sequence: 8
    ), for: "sub-1")
    let releaseDetach = oldHandle.holdDetach()
    attacher.holdNextAttach()
    defer {
        releaseDetach.finish()
        attacher.releaseHeldAttach()
    }
    let unknown = sessionEventFrame(
        sessionId: "sub-1", sequence: 1, generation: "g2", event: childMessageEnd("Fake foreign worker marker.")
    )
    oldHandle.push(unknown)
    oldHandle.push(unknown)
    oldHandle.push(sessionEventFrame(
        sessionId: "sub-1", sequence: 90, event: childMessageEnd("Fake queued old frame.")
    ))
    try #require(await waitUntil {
        oldHandle.detaches() > 0 || childAssistantTexts(vm.childConversation).contains("Fake foreign worker marker.")
    })
    #expect(!childAssistantTexts(vm.childConversation).contains("Fake foreign worker marker."))
    try #require(oldHandle.detaches() == 1, "An unknown generation must start exactly one full reconnect.")
    #expect(vm.childConnectionState == .reconnecting("Reconnecting to daemon…"))
    #expect(vm.childConversation.items == oldItems)
    #expect(vm.childConversation.resumeCursor == oldCursor)
    #expect(vm.childConversation.isWorking)
    #expect(attacher.recordedAttachedIds() == ["root-1", "sub-1"])

    oldHandle.push(DaemonEventFrame(type: "session_closed", value: .object([
        "activeSessionId": .string("sub-1"),
    ])), evenIfDetached: true)
    oldHandle.triggerDisconnect(evenIfDetached: true)
    releaseDetach.finish()
    try #require(await waitUntil { attacher.hasHeldAttach() })
    #expect(attacher.recordedAttachedIds() == ["root-1", "sub-1", "sub-1"])
    #expect(attacher.recordedCursors() == [nil, nil, nil])
    #expect(vm.selectedKey == "bot-alpha")
    #expect(vm.selectedSubagentNodeID == "sub-1")
    #expect(!rootHandle.isDetached())
    #expect(vm.childConnectionState == .reconnecting("Reconnecting to daemon…"))
    #expect(vm.childConversation.items == oldItems)
    #expect(vm.childConversation.resumeCursor == oldCursor)
    #expect(vm.childConversation.isWorking)

    attacher.releaseHeldAttach()
    try #require(await waitUntil { vm.childConnectionState == .attached })
    let newHandle = try #require(attacher.latestHandle(for: "sub-1"))
    try #require(newHandle !== oldHandle)
    #expect(childAssistantTexts(vm.childConversation) == ["Fake new snapshot."])
    #expect(vm.childConversation.resumeCursor == ResumeCursor(activeSessionId: "sub-1", generation: "g2", sequence: 8))
    #expect(!vm.childConversation.isWorking)

    // Negative inputs are followed by a non-collapsible event on the same
    // handle. It advances the cursor without masking a stale agent_start.
    newHandle.push(sessionEventFrame(sessionId: "sub-1", sequence: 100, event: childMessageEnd("Fake stale reply.")))
    newHandle.push(sessionEventFrame(sessionId: "sub-1", sequence: 101, event: .object([
        "type": .string("tool_execution_start"), "toolCallId": .string("fake-tool-1"), "toolName": .string("fake_tool"),
    ])))
    newHandle.push(sessionEventFrame(sessionId: "sub-1", sequence: 102, event: .object([
        "type": .string("agent_start"),
    ])))
    newHandle.push(sessionEventFrame(
        sessionId: "fake-other-id", sequence: 103, generation: "g3", event: childMessageEnd("Fake other session.")
    ))
    newHandle.push(sessionEventFrame(
        sessionId: nil, sequence: 104, generation: "g3", event: childMessageEnd("Fake missing session.")
    ))
    newHandle.push(sessionEventFrame(
        sessionId: "sub-1", sequence: 8, generation: "g2", event: childMessageEnd("Fake duplicate watermark.")
    ))
    newHandle.push(sessionEventFrame(
        sessionId: "sub-1", sequence: 11, generation: "g2", event: childMessageEnd("Fake new live reply.")
    ))
    let newCursor = ResumeCursor(activeSessionId: "sub-1", generation: "g2", sequence: 11)
    try #require(await waitUntil { vm.childConversation.resumeCursor == newCursor })
    #expect(childAssistantTexts(vm.childConversation) == ["Fake new snapshot.", "Fake new live reply."])
    #expect(vm.childConversation.items.count == 2)
    #expect(!vm.childConversation.isWorking)
    #expect(attacher.recordedAttachedIds() == ["root-1", "sub-1", "sub-1"])

    let newItems = vm.childConversation.items
    attacher.setSnapshot(fakeSnapshot(sessionId: "sub-1", generation: "g2", sequence: 14), for: "sub-1")
    newHandle.triggerDisconnect()
    try #require(await waitUntil {
        attacher.recordedAttachedIds().count == 4 && vm.childConnectionState == .attached
    })
    #expect(attacher.recordedCursors() == [nil, nil, nil, newCursor])
    #expect(vm.childConversation.items == newItems)
    #expect(vm.childConversation.resumeCursor == newCursor)

    let resumedHandle = try #require(attacher.latestHandle(for: "sub-1"))
    resumedHandle.push(sessionEventFrame(
        sessionId: "sub-1", sequence: 12, generation: "g2", event: childMessageEnd("Fake resumed reply.")
    ))
    try #require(await waitUntil { vm.childConversation.resumeCursor?.sequence == 12 })
    #expect(childAssistantTexts(vm.childConversation) == ["Fake new snapshot.", "Fake new live reply.", "Fake resumed reply."])
    #expect(attacher.recordedAttachedIds() == ["root-1", "sub-1", "sub-1", "sub-1"])
    #expect(oldHandle.detaches() == 1)
    #expect(!rootHandle.isDetached())
    #expect(vm.connectionState == .attached)
    #expect(vm.selectedKey == "bot-alpha")
    #expect(vm.selectedSubagentNodeID == "sub-1")
}

@Test @MainActor func droppedChildReconnectsWithItsCursorAndAppliesTheNextEventOnce() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1", messages: [assistantMessage("Child hello.")]),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, reconnectDelay: 0)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })
    try #require(await waitUntil { !vm.childConversation.items.isEmpty })

    // A live event advances the child's own cursor.
    let firstHandle = try #require(attacher.latestHandle(for: "sub-1"))
    firstHandle.push(
        sessionEventFrame(
            sessionId: "sub-1",
            sequence: 2,
            event: .object([
                "type": .string("message_end"),
                "message": assistantMessage("Child live reply."),
            ])
        )
    )
    try #require(await waitUntil { vm.childConversation.resumeCursor?.sequence == 2 })
    #expect(vm.childConversation.resumeCursor?.generation == "g1")
    let childItemsAfterLive = vm.childConversation.items

    // The drop replays nothing: the child reconnects with ITS cursor and
    // keeps its items on the empty replay.
    attacher.setSnapshot(
        DaemonSnapshot(
            activeSessionId: "sub-1",
            sessionFile: "/tmp/pf-child/sub-1.jsonl",
            snapshot: .object([:]),
            messages: [],
            lastEventSequence: 2,
            lastEventGeneration: "g1",
            chunkCount: 1
        ),
        for: "sub-1"
    )
    firstHandle.triggerDisconnect()
    // Root attach + child attach + child reconnect = three recorded attaches.
    try #require(await waitUntil {
        attacher.recordedCursors().count == 3 && vm.childConnectionState == .attached
    })
    let reconnectCursor = attacher.recordedCursors().last ?? nil
    #expect(reconnectCursor?.sequence == 2)
    #expect(reconnectCursor?.generation == "g1")
    #expect(vm.childConversation.items == childItemsAfterLive)

    // The next event on the reconnected child applies once, in order.
    let replayHandle = try #require(attacher.latestHandle(for: "sub-1"))
    replayHandle.push(
        sessionEventFrame(
            sessionId: "sub-1",
            sequence: 3,
            event: .object([
                "type": .string("message_end"),
                "message": assistantMessage("Child after reconnect."),
            ])
        )
    )
    let applied = await waitUntil {
        let count = vm.childConversation.items.filter { item in
            if case let .assistant(a) = item { return a.text == "Child after reconnect." }
            return false
        }.count
        return count == 1
    }
    #expect(applied)
    #expect(attacher.latestHandle(for: "root-1")?.isDetached() == false)
}

@Test(arguments: [false, true]) @MainActor
func childWorkerReplacementInstallsAnEmptyFullSnapshot(failFirstAttach: Bool) async throws {
    let dir = makeTempDir()
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1", messages: [assistantMessage("Fake pending reply.")], working: true),
    ])
    let vm = makeViewModel(dir: dir, lister: FakeChildLister(sessions: defaultRows()), attacher: attacher, reconnectDelay: 0)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })
    let oldHandle = try #require(attacher.latestHandle(for: "sub-1"))
    let oldItems = vm.childConversation.items
    let oldCursor = vm.childConversation.resumeCursor
    try #require(!oldItems.isEmpty && oldCursor != nil && vm.childConversation.isWorking)

    attacher.setSnapshot(fakeSnapshot(sessionId: "sub-1", generation: "g2", sequence: 4), for: "sub-1")
    if failFirstAttach {
        attacher.failNextAttach(DaemonClient.ClientError.daemonRefusal("attach", "fake one-shot failure"))
    }
    attacher.holdNextAttach()
    defer { attacher.releaseHeldAttach() }
    let foreign = sessionEventFrame(
        sessionId: "sub-1", sequence: 1, generation: "g2", event: childMessageEnd("Fake foreign reply.")
    )
    oldHandle.push(foreign)
    oldHandle.push(foreign)
    try #require(await waitUntil { attacher.hasHeldAttach() })
    let expectedRequests = ["root-1"] + Array(repeating: "sub-1", count: failFirstAttach ? 3 : 2)
    #expect(attacher.recordedAttachedIds() == expectedRequests)
    #expect(attacher.recordedCursors().allSatisfy { $0 == nil })
    #expect(oldHandle.detaches() == 1)
    #expect(vm.childConversation.items == oldItems)
    #expect(vm.childConversation.resumeCursor == oldCursor)
    #expect(vm.childConversation.isWorking)
    if case .reconnecting = vm.childConnectionState {} else {
        Issue.record("The old transcript should stay in the reconnecting state until the full result arrives.")
    }

    attacher.releaseHeldAttach()
    try #require(await waitUntil { vm.childConnectionState == .attached })
    #expect(vm.childConversation.items.isEmpty)
    #expect(vm.childConversation.resumeCursor == ResumeCursor(activeSessionId: "sub-1", generation: "g2", sequence: 4))
    #expect(!vm.childConversation.isWorking)
    #expect(attacher.recordedAttachedIds() == expectedRequests)
}

@Test @MainActor func childGenerationlessReplayClearsAdmissionHistoryAndPreservesLegacyFrames() async throws {
    let dir = makeTempDir()
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1", messages: [assistantMessage("Fake child snapshot.")]),
    ])
    let vm = makeViewModel(dir: dir, lister: FakeChildLister(sessions: defaultRows()), attacher: attacher, reconnectDelay: 0)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })
    let oldHandle = try #require(attacher.latestHandle(for: "sub-1"))
    oldHandle.push(sessionEventFrame(
        sessionId: "sub-1", sequence: 6, generation: nil, event: childMessageEnd("Fake legacy frame.")
    ))
    let sentCursor = ResumeCursor(activeSessionId: "sub-1", generation: "g1", sequence: 6)
    try #require(await waitUntil { vm.childConversation.resumeCursor == sentCursor })
    #expect(childAssistantTexts(vm.childConversation) == ["Fake child snapshot.", "Fake legacy frame."])
    #expect(attacher.recordedAttachedIds() == ["root-1", "sub-1"])

    let oldItems = vm.childConversation.items
    attacher.setSnapshot(fakeSnapshot(sessionId: "sub-1", generation: nil, sequence: 9), for: "sub-1")
    oldHandle.push(DaemonEventFrame(type: "daemon_closing", value: .object([:])))
    try #require(await waitUntil {
        attacher.recordedAttachedIds().count == 3 && vm.childConnectionState == .attached
    })
    #expect(attacher.recordedCursors() == [nil, nil, sentCursor])
    #expect(vm.childConversation.items == oldItems)
    #expect(vm.childConversation.resumeCursor == sentCursor)

    let resumedHandle = try #require(attacher.latestHandle(for: "sub-1"))
    resumedHandle.push(sessionEventFrame(
        sessionId: "sub-1", sequence: 1, generation: "g2", event: childMessageEnd("Fake tagged frame.")
    ))
    try #require(await waitUntil {
        childAssistantTexts(vm.childConversation).last == "Fake tagged frame."
    })
    #expect(vm.childConversation.resumeCursor == ResumeCursor(activeSessionId: "sub-1", generation: "g2", sequence: 1))
    #expect(childAssistantTexts(vm.childConversation) == ["Fake child snapshot.", "Fake legacy frame.", "Fake tagged frame."])
    #expect(attacher.recordedAttachedIds() == ["root-1", "sub-1", "sub-1"])
}

@Test(arguments: ["g1", nil] as [String?]) @MainActor
func childResumeWithDifferentKnownSnapshotGenerationLoadsTheSnapshot(previousGeneration: String?) async throws {
    let dir = makeTempDir()
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(
            sessionId: "sub-1", messages: [assistantMessage("Fake old snapshot.")], working: true,
            generation: previousGeneration, sequence: 6
        ),
    ])
    let vm = makeViewModel(dir: dir, lister: FakeChildLister(sessions: defaultRows()), attacher: attacher, reconnectDelay: 0)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })
    let oldHandle = try #require(attacher.latestHandle(for: "sub-1"))
    let sentCursor = try #require(vm.childConversation.resumeCursor)
    #expect(sentCursor.generation == previousGeneration)
    try #require(!vm.childConversation.items.isEmpty && vm.childConversation.isWorking)

    attacher.setSnapshot(fakeSnapshot(sessionId: "sub-1", generation: "g2", sequence: 2), for: "sub-1")
    oldHandle.triggerDisconnect()
    try #require(await waitUntil {
        attacher.recordedAttachedIds().count == 3 && vm.childConnectionState == .attached
    })
    #expect(attacher.recordedCursors() == [nil, nil, sentCursor])
    #expect(vm.childConversation.items.isEmpty)
    #expect(!vm.childConversation.isWorking)
    #expect(vm.childConversation.resumeCursor == ResumeCursor(activeSessionId: "sub-1", generation: "g2", sequence: 2))
}

@Test @MainActor func childWorkerReplacementDropsLateResultAndScopesHistoryToViewedTarget() async throws {
    let dir = makeTempDir()
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
        "sub-1-1": fakeSnapshot(
            sessionId: "sub-1-1", messages: [assistantMessage("Fake grandchild snapshot.")], generation: "g3"
        ),
    ])
    let vm = makeViewModel(dir: dir, lister: FakeChildLister(sessions: defaultRows()), attacher: attacher, reconnectDelay: 0)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })
    let oldHandle = try #require(attacher.latestHandle(for: "sub-1"))
    attacher.setSnapshot(fakeSnapshot(
        sessionId: "sub-1", messages: [assistantMessage("Fake child replacement snapshot.")], generation: "g2"
    ), for: "sub-1")
    attacher.holdNextAttach()
    defer { attacher.releaseHeldAttach() }
    oldHandle.push(sessionEventFrame(
        sessionId: "sub-1", sequence: 1, generation: "g2", event: childMessageEnd("Fake child replacement frame.")
    ))
    try #require(await waitUntil { attacher.hasHeldAttach() })
    #expect(oldHandle.detaches() == 1)

    vm.selectSubagentNode("sub-1-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })
    let grandchildItems = vm.childConversation.items
    let grandchildCursor = ResumeCursor(activeSessionId: "sub-1-1", generation: "g3", sequence: 1)
    #expect(vm.childConversation.resumeCursor == grandchildCursor)
    attacher.releaseHeldAttach()
    try #require(await waitUntil {
        guard let resultHandle = attacher.latestHandle(for: "sub-1"), resultHandle !== oldHandle else { return false }
        return resultHandle.detaches() > 0
    })
    let staleHandle = try #require(attacher.latestHandle(for: "sub-1"))
    #expect(!staleHandle.hasStartedDelivering())
    #expect(vm.selectedSubagentNodeID == "sub-1-1")
    #expect(vm.childConnectionState == .attached)
    #expect(vm.childConversation.items == grandchildItems)
    #expect(vm.childConversation.resumeCursor == grandchildCursor)
    #expect(attacher.recordedAttachedIds() == ["root-1", "sub-1", "sub-1", "sub-1-1"])

    let grandchildHandle = try #require(attacher.latestHandle(for: "sub-1-1"))
    attacher.setSnapshot(fakeSnapshot(sessionId: "sub-1-1", generation: "g4"), for: "sub-1-1")
    // g1 was committed only by the first child's attachment. For the
    // grandchild it is unknown, not a known older generation.
    grandchildHandle.push(sessionEventFrame(
        sessionId: "sub-1-1", sequence: 5, event: childMessageEnd("Fake grandchild replacement frame.")
    ))
    try #require(await waitUntil { vm.childConversation.lastEventGeneration == "g4" })
    #expect(grandchildHandle.detaches() == 1)

    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { vm.childConversation.lastEventGeneration == "g2" })
    let viewedAgain = try #require(attacher.latestHandle(for: "sub-1"))
    attacher.setSnapshot(fakeSnapshot(sessionId: "sub-1", generation: "g5"), for: "sub-1")
    viewedAgain.push(sessionEventFrame(
        sessionId: "sub-1", sequence: 6, event: childMessageEnd("Fake old generation on a fresh view.")
    ))
    try #require(await waitUntil { vm.childConversation.lastEventGeneration == "g5" })
    #expect(vm.selectedSubagentNodeID == "sub-1")
    #expect(vm.childConversation.items.isEmpty)
    #expect(staleHandle.detaches() == 1)
    #expect(attacher.recordedAttachedIds() == ["root-1", "sub-1", "sub-1", "sub-1-1", "sub-1-1", "sub-1", "sub-1"])
    #expect(attacher.recordedCursors().allSatisfy { $0 == nil })
}

// MARK: - Root and child live-attachment recovery

private enum LiveAttachment: String, CaseIterable {
    case root, child

    var id: String { self == .root ? "root-1" : "sub-1" }

    @MainActor func state(in vm: FleetViewModel) -> ConversationConnectionState {
        self == .root ? vm.connectionState : vm.childConnectionState
    }

    @MainActor func conversation(in vm: FleetViewModel) -> ConversationModel {
        self == .root ? vm.conversation : vm.childConversation
    }
}

@MainActor
private func attachForLiveRecoveryTest(
    _ attachment: LiveAttachment, dir: URL, reconnectDelay: TimeInterval
) async throws -> (FleetViewModel, FakeChildAttacher, FakeChildHandle) {
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, reconnectDelay: reconnectDelay)
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    if attachment == .child {
        vm.selectSubagentNode("sub-1")
        try #require(await waitUntil { vm.childConnectionState == .attached })
    }
    let handle = try #require(attacher.latestHandle(for: attachment.id))
    return (vm, attacher, handle)
}

@Test(arguments: LiveAttachment.allCases) @MainActor
private func daemonClosingAndSocketCloseScheduleOneReconnect(_ attachment: LiveAttachment) async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (vm, attacher, handle) = try await attachForLiveRecoveryTest(attachment, dir: dir, reconnectDelay: 0.05)
    defer { vm.stop() }

    // If duplicates count, this burst pushes the delay to the 30 s cap,
    // well past waitUntil's deadline. One drop should use the 50 ms base.
    let closing = DaemonEventFrame(type: "daemon_closing", value: .object([:]))
    for _ in 0..<12 { handle.push(closing) }
    handle.triggerDisconnect()

    try #require(await waitUntil {
        attacher.recordedAttachTimes(for: attachment.id).count > 1 && attachment.state(in: vm) == .attached
    })
    #expect(attacher.recordedAttachTimes(for: attachment.id).count == 2)
}

@Test(arguments: LiveAttachment.allCases) @MainActor
private func failedLiveReconnectsBackOffAndEventuallyRecover(_ attachment: LiveAttachment) async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let baseMs = 50
    let (vm, attacher, handle) = try await attachForLiveRecoveryTest(
        attachment, dir: dir, reconnectDelay: Double(baseMs) / 1_000)
    defer { vm.stop() }
    struct AttachFailed: Error {}

    attacher.setFailure(AttachFailed())
    let droppedAt = ContinuousClock.now
    handle.triggerDisconnect()
    try #require(await waitUntil { attacher.recordedAttachTimes(for: attachment.id).count >= 4 })
    attacher.setFailure(nil)
    try #require(await waitUntil { attachment.state(in: vm) == .attached })

    // Check lower bounds only: actor or executor load may extend any delay.
    let retries = Array(attacher.recordedAttachTimes(for: attachment.id).dropFirst())
    try #require(retries.count >= 4) // At least three failures, then a success.
    let previous = [droppedAt] + retries
    for attempt in 0..<3 {
        #expect(previous[attempt].duration(to: retries[attempt]) >= .milliseconds(baseMs * (1 << attempt)))
    }
}

@Test(arguments: LiveAttachment.allCases, ["other-live-id", nil] as [String?]) @MainActor
private func sessionClosedWithWrongOrMissingIDLeavesAttachmentIntact(
    _ attachment: LiveAttachment, closingID: String?
) async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (vm, attacher, handle) = try await attachForLiveRecoveryTest(attachment, dir: dir, reconnectDelay: 1)
    defer { vm.stop() }
    let payload: [String: JSONValue] = closingID.map { ["activeSessionId": .string($0)] } ?? [:]
    handle.push(DaemonEventFrame(type: "session_closed", value: .object(payload)))

    // FIFO delivery: rendering this message on the original handle proves
    // the preceding close was processed without tearing down the attachment.
    let text = "The original attachment still receives messages."
    handle.push(sessionEventFrame(sessionId: attachment.id, sequence: 2, event: .object([
        "type": .string("message_end"), "message": assistantMessage(text),
    ])))
    try #require(await waitUntil {
        attachment.conversation(in: vm).items.contains { item in
            if case let .assistant(message) = item { return message.text == text }
            return false
        }
    })
    #expect(attachment.state(in: vm) == .attached)
    #expect(attacher.latestHandle(for: attachment.id) === handle)
    #expect(!handle.isDetached())
    #expect(attacher.recordedAttachTimes(for: attachment.id).count == 1)
}

@Test @MainActor func childContextStatsFollowTheViewedChild() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
    ])
    let statusController = FakeChildStatusController(statsBySession: [
        "sub-1": ContextStats(contextTokens: 61_000, contextWindow: 300_000)
    ])
    let vm = makeViewModel(
        dir: dir,
        lister: lister,
        attacher: attacher,
        statusController: statusController
    )
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(vm.childContextStats == nil)

    // Attaching to the child fetches its ctx readout (issue #51).
    vm.selectSubagentNode("sub-1")
    #expect(await waitUntil { vm.childContextStats != nil })
    #expect(vm.childContextStats?.percent == 20)

    // Leaving the child view clears it.
    vm.selectSubagentNode(nil)
    #expect(await waitUntil { vm.childContextStats == nil })
    vm.stop()
}

@Test @MainActor func answerPreviewIsCapturedWhenTheViewedChildIsDeleted() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(
            sessionId: "sub-1",
            messages: [assistantMessage("Final answer from the fake worker.")]
        ),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    vm.selectSubagentNode("sub-1")
    #expect(await waitUntil { vm.childConnectionState == .attached })

    // The child's row disappears while it is viewed: the answer preview is
    // captured by the rlmChildId from the attach target, not from the
    // (already gone) tree node (issue #61).
    var rows = defaultRows()
    rows.removeAll { $0.activeSessionId == "sub-1" }
    lister.setSessions(rows)
    await vm.refreshNow()
    #expect(!vm.isViewingSubagentChild)

    // When the child is listed again (finished, worker unloaded), its summary
    // page shows the captured preview.
    rows = defaultRows().filter { $0.activeSessionId != "sub-1" }
    rows.append(
        childRow(
            id: "sub-1",
            parentFile: "/tmp/pf-child/root-1.jsonl",
            depth: 1,
            online: false,
            firstMessage: "Fake task for sub-1.",
            taskState: "completed"
        )
    )
    lister.setSessions(rows)
    await vm.refreshNow()
    vm.selectSubagentNode("sub-1")
    guard let child = vm.viewedSubagentChild else {
        Issue.record("expected the re-listed child to be viewable")
        vm.stop()
        return
    }
    #expect(!child.workerLoaded)
    #expect(vm.subagentAnswerPreview(for: child)?.contains("Final answer from the fake worker.") == true)
    vm.stop()
}

// MARK: - Connection status and Retry after a failed attach (#344)

@Test @MainActor func childConnectionPresentationMapsStatesToForms() {
    // Attached / idle states show the transcript alone, empty or not.
    #expect(ChildConnectionPresentation.presenting(state: .none, itemsEmpty: true) == .transcript)
    #expect(ChildConnectionPresentation.presenting(state: .none, itemsEmpty: false) == .transcript)
    #expect(ChildConnectionPresentation.presenting(state: .offline, itemsEmpty: true) == .transcript)
    #expect(ChildConnectionPresentation.presenting(state: .attached, itemsEmpty: false) == .transcript)
    // Attaching shows the centered spinner regardless of items.
    #expect(ChildConnectionPresentation.presenting(state: .attaching, itemsEmpty: true) == .attaching)
    #expect(ChildConnectionPresentation.presenting(state: .attaching, itemsEmpty: false) == .attaching)
    // Reconnecting always shows the banner over the kept transcript.
    #expect(
        ChildConnectionPresentation.presenting(state: .reconnecting("Reconnecting to daemon…"), itemsEmpty: true)
            == .reconnectingBanner("Reconnecting to daemon…"))
    #expect(
        ChildConnectionPresentation.presenting(state: .reconnecting("Reconnecting to daemon…"), itemsEmpty: false)
            == .reconnectingBanner("Reconnecting to daemon…"))
    // A failed attach picks the standalone error state only when the
    // transcript is empty (the normal case); items keep the banner form.
    #expect(
        ChildConnectionPresentation.presenting(state: .error("boom"), itemsEmpty: true)
            == .errorEmpty("boom"))
    #expect(
        ChildConnectionPresentation.presenting(state: .error("boom"), itemsEmpty: false)
            == .errorBanner("boom"))
}

@Test @MainActor func failedFirstChildAttachShowsTheErrorStateAndRetryAttachesAgain() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    // No snapshot for sub-1: its first attach fails (#344's normal case —
    // nothing loaded yet).
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })

    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil {
        if case .error = vm.childConnectionState { return true }
        return false
    })
    // The failure surfaces with its reason, and the empty transcript maps
    // to the standalone error form (Retry enabled).
    guard case let .error(reason) = vm.childConnectionState else {
        Issue.record("expected .error after the failed first attach")
        return
    }
    #expect(!reason.isEmpty)
    #expect(vm.childConversation.items.isEmpty)
    #expect(
        ChildConnectionPresentation.presenting(
            state: vm.childConnectionState,
            itemsEmpty: vm.childConversation.items.isEmpty
        ) == .errorEmpty(reason)
    )
    let failedAt = attacher.recordedAttachedIds().filter { $0 == "sub-1" }.count
    #expect(failedAt == 1)

    // The Retry action re-attaches: attaching first, then attached with the
    // transcript rendered — and the root attachment is undisturbed.
    attacher.setSnapshot(
        fakeSnapshot(sessionId: "sub-1", messages: [assistantMessage("Child hello.")]),
        for: "sub-1"
    )
    vm.retryChildAttach()
    #expect(vm.childConnectionState == .attaching)
    try #require(await waitUntil { vm.childConnectionState == .attached })
    #expect(attacher.recordedAttachedIds().filter { $0 == "sub-1" }.count == failedAt + 1)
    #expect(await waitUntil { !vm.childConversation.items.isEmpty })
    #expect(vm.connectionState == .attached)
    #expect(attacher.latestHandle(for: "root-1")?.isDetached() == false)
}

@Test @MainActor func droppedChildShowsTheReconnectingBannerAndKeepsItsItems() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1", messages: [assistantMessage("Child hello.")]),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })
    try #require(await waitUntil { !vm.childConversation.items.isEmpty })
    let itemsBeforeDrop = vm.childConversation.items

    // A live-stream drop reconnects (#61): the reconnecting banner form
    // shows above the kept transcript (#344).
    let handle = try #require(attacher.latestHandle(for: "sub-1"))
    handle.triggerDisconnect()
    try #require(await waitUntil {
        if case .reconnecting = vm.childConnectionState { return true }
        return false
    })
    guard case let .reconnecting(reason) = vm.childConnectionState else {
        Issue.record("expected .reconnecting after the drop")
        return
    }
    #expect(!reason.isEmpty)
    #expect(
        ChildConnectionPresentation.presenting(
            state: vm.childConnectionState,
            itemsEmpty: vm.childConversation.items.isEmpty
        ) == .reconnectingBanner(reason)
    )
    #expect(vm.childConversation.items == itemsBeforeDrop)

    // The scheduled reconnect brings the child back.
    try #require(await waitUntil { vm.childConnectionState == .attached })
}

@Test @MainActor func retryChildAttachIsANoOpOutsideTheErrorState() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1", messages: [assistantMessage("Child hello.")]),
    ])
    // A long reconnect delay keeps the reconnecting state stable: no
    // scheduled re-attach fires mid-test.
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, reconnectDelay: 3600)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })

    func childAttachCount() -> Int {
        attacher.recordedAttachedIds().filter { $0 == "sub-1" }.count
    }

    // .attached: no-op — no new attach, the state stays.
    var count = childAttachCount()
    vm.retryChildAttach()
    #expect(vm.childConnectionState == .attached)
    #expect(childAttachCount() == count)

    // .reconnecting: no-op while the reconnect is pending.
    let handle = try #require(attacher.latestHandle(for: "sub-1"))
    handle.triggerDisconnect()
    try #require(await waitUntil {
        if case .reconnecting = vm.childConnectionState { return true }
        return false
    })
    count = childAttachCount()
    vm.retryChildAttach()
    #expect(childAttachCount() == count)

    // .none (unloaded child, the summary page path): no attach at all.
    vm.selectSubagentNode("sub-2")
    try #require(await waitUntil { vm.childConnectionState == .none })
    let totalBefore = attacher.recordedAttachedIds().count
    vm.retryChildAttach()
    #expect(attacher.recordedAttachedIds().count == totalBefore)

    // .attaching: no-op while an attach is stuck in flight.
    attacher.holdNextAttach()
    defer { attacher.releaseHeldAttach() }
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { attacher.hasHeldAttach() && vm.childConnectionState == .attaching })
    count = childAttachCount()
    vm.retryChildAttach()
    #expect(childAttachCount() == count)
    attacher.releaseHeldAttach()
    try #require(await waitUntil { vm.childConnectionState == .attached })

    // Throughout, the root attachment is undisturbed.
    #expect(vm.connectionState == .attached)
    #expect(attacher.latestHandle(for: "root-1")?.isDetached() == false)
}

@Test @MainActor func childAttachErrorBacksOffAcrossRosterTicksButManualRetryIsImmediate() async throws {
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    let clock = MutableClock()
    struct AttachFailed: Error {}
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1", messages: [assistantMessage("Child hello.")]),
    ])
    // Base 10 s: one failure backs off 20 s and the backoff caps at 30 s
    // (ReconnectBackoff.maxDelay), so a 25 s tick discriminates a reset
    // counter (20 s window, retries) from an accumulated one (capped 30 s
    // window, still blocked).
    let vm = makeViewModel(
        dir: dir,
        lister: lister,
        attacher: attacher,
        reconnectDelay: 10,
        now: { clock.now }
    )
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })

    func childAttachCount() -> Int {
        attacher.recordedAttachedIds().filter { $0 == "sub-1" }.count
    }

    // The child's first attach fails: the child lands in .error.
    attacher.setFailure(AttachFailed())
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil {
        if case .error = vm.childConnectionState { return true }
        return false
    })
    var count = childAttachCount()
    #expect(count == 1)

    // A roster tick inside the backoff window (20 s for one failure) does
    // not retry: no new attach and no synchronous .attaching transition.
    clock.advance(5)
    await vm.refreshNow()
    try #require(await waitUntil { vm.rosterFailure == nil })
    #expect(childAttachCount() == count)
    guard case .error = vm.childConnectionState else {
        Issue.record("expected the failed child attach to stay in .error")
        return
    }

    // A manual Retry attaches at once and succeeds; the counter resets.
    // The synchronous .attaching check proves "at once" (golden rule
    // requirements/ui/conversation/subagent-view.md): the 55 s stall guard
    // on the wait below can no longer catch a Retry that waits out the
    // backoff before attaching.
    attacher.setFailure(nil)
    vm.retryChildAttach()
    #expect(vm.childConnectionState == .attaching)
    try #require(await waitUntil { vm.childConnectionState == .attached })
    count = childAttachCount()
    #expect(count == 2)

    // Failing again (re-entering the child view) and waiting 25 s: with the
    // counter reset the window is 20 s, so the roster tick DOES retry — an
    // accumulated counter (40 s) would still block it.
    attacher.setFailure(AttachFailed())
    vm.selectSubagentNode(nil)
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil {
        if case .error = vm.childConnectionState { return true }
        return false
    })
    count = childAttachCount()
    #expect(count == 3)
    clock.advance(25)
    attacher.setFailure(nil)
    await vm.refreshNow()
    try #require(await waitUntil { vm.childConnectionState == .attached })
    #expect(childAttachCount() == count + 1)

    // The root attachment is undisturbed throughout.
    #expect(vm.connectionState == .attached)
    #expect(attacher.latestHandle(for: "root-1")?.isDetached() == false)
}

@Test @MainActor func changingFailedChildTargetResetsAttachBackoff() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let lister = FakeChildLister(sessions: defaultRows())
    let clock = MutableClock()
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1-1": fakeSnapshot(sessionId: "sub-1-1"),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, reconnectDelay: 10, now: { clock.now })
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })

    struct AttachFailed: Error {}
    attacher.setFailure(AttachFailed())
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil {
        if case .error = vm.childConnectionState { return true }
        return false
    })
    #expect(attacher.recordedAttachedIds() == ["root-1", "sub-1"])

    vm.selectSubagentNode("sub-1-1")
    #expect(vm.childConnectionState == .attaching)
    try #require(await waitUntil {
        if case .error = vm.childConnectionState { return true }
        return false
    })
    #expect(attacher.recordedAttachedIds() == ["root-1", "sub-1", "sub-1-1"])

    // There was no intervening success. With a reset the new target waits
    // 20 s; if it inherits the old failure it waits the capped 30 s.
    clock.advance(25)
    attacher.setFailure(nil)
    await vm.refreshNow()
    try #require(await waitUntil { vm.childConnectionState == .attached })
    #expect(attacher.recordedAttachedIds() == ["root-1", "sub-1", "sub-1-1", "sub-1-1"])
}

@Test @MainActor func consecutiveFailingChildAttachRetriesGrowTheBackoffWindow() async throws {
    // Pins the counter semantics across consecutive roster retries (#344):
    // the failure counter survives the same-target teardown that precedes
    // every retry, so two consecutive failures grow the window to the
    // ReconnectBackoff cap (30 s). A teardown reset would keep it at 20 s
    // and this test fails.
    let dir = makeTempDir()
    let lister = FakeChildLister(sessions: defaultRows())
    let clock = MutableClock()
    struct AttachFailed: Error {}
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1", messages: [assistantMessage("Child hello.")]),
    ])
    let vm = makeViewModel(
        dir: dir,
        lister: lister,
        attacher: attacher,
        reconnectDelay: 10,
        now: { clock.now }
    )
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .attached })

    func childAttachCount() -> Int {
        attacher.recordedAttachedIds().filter { $0 == "sub-1" }.count
    }

    // Failure 1: the child's first attach fails while staying selected (no
    // target change anywhere in this test).
    attacher.setFailure(AttachFailed())
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil {
        if case .error = vm.childConnectionState { return true }
        return false
    })
    #expect(childAttachCount() == 1)

    // Past the one-failure window (20 s) the roster tick retries and fails
    // again: two consecutive failures, window grown to the cap (30 s).
    clock.advance(25)
    await vm.refreshNow()
    try #require(await waitUntil { childAttachCount() == 2 })
    try #require(await waitUntil {
        if case .error = vm.childConnectionState { return true }
        return false
    })

    // 25 s after the second failure: an accumulated counter (capped 30 s
    // window) still blocks the roster tick; a reset counter (20 s window)
    // would not. Blocked means no new attach AND no .attaching transition.
    clock.advance(25)
    await vm.refreshNow()
    try #require(await waitUntil { vm.rosterFailure == nil })
    #expect(childAttachCount() == 2)
    guard case .error = vm.childConnectionState else {
        Issue.record("expected the failed child attach to stay in .error")
        return
    }

    // Past the grown window (capped 30 s) the roster tick retries again.
    clock.advance(20)
    await vm.refreshNow()
    try #require(await waitUntil { childAttachCount() == 3 })
    try #require(await waitUntil {
        if case .error = vm.childConnectionState { return true }
        return false
    })

    // A manual Retry still attaches at once, and the root is undisturbed.
    attacher.setFailure(nil)
    vm.retryChildAttach()
    #expect(vm.childConnectionState == .attaching) // still immediate
    try #require(await waitUntil { vm.childConnectionState == .attached })
    #expect(childAttachCount() == 4)
    #expect(vm.connectionState == .attached)
    #expect(attacher.latestHandle(for: "root-1")?.isDetached() == false)
}

// MARK: - Child heartbeats (issue #421)

/// A one-shot gate for `heartbeats` calls: each call parks on a
/// continuation the test resumes, so a fetch can be left in flight across a
/// view switch (landing guard, issue #421). The test never awaits the
/// stream directly — it polls the parked list through the bounded
/// `waitUntil`, so a lost request fails the test instead of hanging the
/// runner (the suite once wedged an hour on an unbounded stream await).
private final class GatedHeartbeatController: SessionStatusController, @unchecked Sendable {
    struct Pending {
        let sessionID: String
        let reply: CheckedContinuation<[HeartbeatJob], Error>
    }

    private let lock = NSLock()
    private var parked: [Pending] = []

    var parkedRequests: [Pending] {
        lock.lock()
        defer { lock.unlock() }
        return parked
    }

    /// Resume every parked request whose session id matches, removing them
    /// so no continuation can be resumed twice. Returns how many were
    /// released.
    @discardableResult
    func resume(sessionID: String, jobs: [HeartbeatJob]) -> Int {
        lock.lock()
        let matching = parked.filter { $0.sessionID == sessionID }
        parked.removeAll { $0.sessionID == sessionID }
        lock.unlock()
        for pending in matching {
            pending.reply.resume(returning: jobs)
        }
        return matching.count
    }

    func resumeAll(_ jobs: [HeartbeatJob]) {
        lock.lock()
        let all = parked
        parked = []
        lock.unlock()
        for pending in all {
            pending.reply.resume(returning: jobs)
        }
    }

    func heartbeats(activeSessionId: String) async throws -> [HeartbeatJob] {
        try await withCheckedThrowingContinuation { reply in
            lock.lock()
            parked.append(Pending(sessionID: activeSessionId, reply: reply))
            lock.unlock()
        }
    }

    func availableModels(activeSessionId: String) async throws -> [AvailableModel] { [] }
    func setModel(activeSessionId: String, provider: String, modelId: String) async throws -> AvailableModel {
        AvailableModel(provider: provider, id: modelId)
    }
    func setThinkingLevel(activeSessionId: String, level: String) async throws {}
    func subagents(activeSessionId: String) async throws -> [SubagentChild] { [] }
    func contextStats(activeSessionId: String) async throws -> ContextStats? { nil }
}

@Test @MainActor func childHeartbeatFetchSurvivesSlowResponsesAcrossViewSwitches() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
    ])
    let status = GatedHeartbeatController()
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, statusController: status)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })

    // The root's own proactive fetch parks first (issue #111); release it
    // so the next parked request is the child view's (issue #421).
    status.resume(sessionID: "root-1", jobs: [])

    // The fetch for sub-1 stays in flight while the view moves to sub-2.
    vm.selectSubagentNode("sub-1")
    guard await waitUntil({ status.parkedRequests.contains { $0.sessionID == "sub-1" } }) else {
        Issue.record("expected a heartbeat fetch for sub-1")
        status.resumeAll([])
        vm.stop()
        return
    }
    vm.selectSubagentNode("sub-2")
    guard await waitUntil({ status.parkedRequests.contains { $0.sessionID == "sub-2" } }) else {
        Issue.record("expected a heartbeat fetch for sub-2")
        status.resumeAll([])
        vm.stop()
        return
    }

    // The stale sub-1 response never lands on the sub-2 view; the sub-2
    // response does.
    status.resume(sessionID: "sub-1", jobs: [HeartbeatJob(label: "stale", scheduleExpression: "*/5 * * * *")])
    #expect(await waitUntil { vm.childHeartbeatJobs.isEmpty })
    status.resume(sessionID: "sub-2", jobs: [HeartbeatJob(label: "fresh", scheduleExpression: "*/5 * * * *")])
    #expect(await waitUntil { vm.childHeartbeatJobs.count == 1 })
    #expect(vm.childHeartbeatJobs.first?.label == "fresh")

    // And back to the root: the item clears even without a fresh response.
    vm.selectSubagentNode(nil)
    #expect(await waitUntil { vm.childHeartbeatJobs.isEmpty })
    // Release whatever is still parked so no continuation leaks.
    status.resumeAll([])
    vm.stop()
}

@Test @MainActor func childHeartbeatFetchStaysEmptyOnFailure() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
    ])
    var status = FakeChildStatusController(statsBySession: [:])
    status.failingHeartbeatSessionIds = ["sub-1"]
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, statusController: status)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })
    vm.selectSubagentNode("sub-1")
    // A failed query leaves the ⏱ item hidden rather than erroring the
    // child view.
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(vm.childHeartbeatJobs.isEmpty)
    vm.stop()
}


// MARK: - heartbeats_changed forwards to the viewed child (issue #464)

@Test @MainActor func heartbeatsChangedBroadcastRefreshesTheViewedChildsHeartbeatReadout() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
    ])
    let status = GatedHeartbeatController()
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, statusController: status)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })
    // The root's own proactive fetch parks first (issue #111); release it so
    // the parked requests below are the child view's.
    status.resume(sessionID: "root-1", jobs: [])

    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { status.parkedRequests.contains { $0.sessionID == "sub-1" } })
    status.resume(sessionID: "sub-1", jobs: [HeartbeatJob(label: "old", scheduleExpression: "*/5 * * * *")])
    try #require(await waitUntil { vm.childHeartbeatJobs.map(\.label) == ["old"] })
    let rootHandle = try #require(attacher.latestHandle(for: "root-1"))

    // A bare heartbeats_changed broadcast — the daemon's shape, no session
    // id — refetches the viewed child's readout while the child view stays
    // open (issue #464), and the response lands on the same child.
    rootHandle.push(DaemonEventFrame(
        type: "heartbeats_changed",
        value: .object(["type": .string("heartbeats_changed")])
    ))
    try #require(await waitUntil { status.parkedRequests.contains { $0.sessionID == "sub-1" } })
    status.resume(sessionID: "sub-1", jobs: [HeartbeatJob(label: "fresh", scheduleExpression: "*/5 * * * *")])
    try #require(await waitUntil { vm.childHeartbeatJobs.map(\.label) == ["fresh"] })

    // A frame that names another session does not refetch the viewed child.
    // (The root's own refetch still runs: the selected entry is online.)
    rootHandle.push(DaemonEventFrame(
        type: "heartbeats_changed",
        value: .object([
            "type": .string("heartbeats_changed"),
            "activeSessionId": .string("sub-1-1"),
        ])
    ))
    try #require(await waitUntil { status.parkedRequests.contains { $0.sessionID == "root-1" } })
    status.resume(sessionID: "root-1", jobs: [])
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(!status.parkedRequests.contains { $0.sessionID == "sub-1" })
    #expect(vm.childHeartbeatJobs.map(\.label) == ["fresh"])

    // A frame that names the viewed child's session does refetch it.
    rootHandle.push(DaemonEventFrame(
        type: "heartbeats_changed",
        value: .object([
            "type": .string("heartbeats_changed"),
            "activeSessionId": .string("sub-1"),
        ])
    ))
    try #require(await waitUntil { status.parkedRequests.contains { $0.sessionID == "sub-1" } })
    status.resume(sessionID: "sub-1", jobs: [HeartbeatJob(label: "named", scheduleExpression: "*/5 * * * *")])
    try #require(await waitUntil { vm.childHeartbeatJobs.map(\.label) == ["named"] })

    // With no child viewed, the same broadcast fetches nothing for a child
    // and the readout stays cleared.
    vm.selectSubagentNode(nil)
    #expect(await waitUntil { vm.childHeartbeatJobs.isEmpty })
    rootHandle.push(DaemonEventFrame(
        type: "heartbeats_changed",
        value: .object(["type": .string("heartbeats_changed")])
    ))
    try #require(await waitUntil { status.parkedRequests.contains { $0.sessionID == "root-1" } })
    status.resume(sessionID: "root-1", jobs: [])
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(!status.parkedRequests.contains { $0.sessionID == "sub-1" })
    #expect(vm.childHeartbeatJobs.isEmpty)
    status.resumeAll([])
}

@Test @MainActor func heartbeatsChangedOnTheChildAttachmentRefreshesTheReadoutWithAnOfflineRoot() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    // The root is offline (no root attachment): the child view alone stays
    // live, so the child's own attachment is the only place a
    // `heartbeats_changed` broadcast can arrive (issue #464).
    let rows = [
        rootRow(online: false),
        childRow(
            id: "sub-1",
            parentFile: "/tmp/pf-child/root-1.jsonl",
            depth: 1,
            online: true,
            firstMessage: "Fake task for sub-1."
        ),
    ]
    let lister = FakeChildLister(sessions: rows)
    let attacher = FakeChildAttacher(snapshots: [
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
    ])
    let status = GatedHeartbeatController()
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher, statusController: status)
    defer { vm.stop() }
    await vm.refreshNow()
    vm.select("bot-alpha")
    try #require(await waitUntil { vm.connectionState == .offline })
    vm.selectSubagentNode("sub-1")
    try #require(await waitUntil { vm.childConnectionState == .attached })
    try #require(await waitUntil { status.parkedRequests.contains { $0.sessionID == "sub-1" } })
    status.resume(sessionID: "sub-1", jobs: [HeartbeatJob(label: "old", scheduleExpression: "*/5 * * * *")])
    try #require(await waitUntil { vm.childHeartbeatJobs.map(\.label) == ["old"] })
    let childHandle = try #require(attacher.latestHandle(for: "sub-1"))

    // A bare heartbeats_changed broadcast on the child's handle refetches
    // the viewed child's readout even though the root is offline.
    childHandle.push(DaemonEventFrame(
        type: "heartbeats_changed",
        value: .object(["type": .string("heartbeats_changed")])
    ))
    try #require(await waitUntil { status.parkedRequests.contains { $0.sessionID == "sub-1" } })
    status.resume(sessionID: "sub-1", jobs: [HeartbeatJob(label: "fresh", scheduleExpression: "*/5 * * * *")])
    try #require(await waitUntil { vm.childHeartbeatJobs.map(\.label) == ["fresh"] })

    status.resumeAll([])
}

// MARK: - Shared flush task survives child teardown (#460)

private func streamingDeltaEvent(_ text: String) -> JSONValue {
    .object([
        "type": .string("message_update"),
        "message": .object([
            "role": .string("assistant"),
            "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
        ]),
    ])
}

@Test @MainActor func childTeardownKeepsTheRootStreamingFlushAlive() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
        "sub-1": fakeSnapshot(sessionId: "sub-1"),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })
    vm.selectSubagentNode("sub-1")
    #expect(await waitUntil { vm.childConnectionState == .attached })

    // The root streams while the child is viewed: the first delta renders
    // right away, the second lands inside the render interval and is left
    // to the shared flush task (issue #71).
    guard let rootHandle = attacher.latestHandle(for: "root-1") else {
        Issue.record("expected an attached root handle")
        vm.stop()
        return
    }
    rootHandle.push(sessionEventFrame(sessionId: "root-1", sequence: 2, event: streamingDeltaEvent("root delta one")))
    #expect(await waitUntil { vm.conversation.items.contains { if case let .assistant(item) = $0 { return item.text.contains("root delta one") } else { return false } } })
    // The second delta rides the render throttle when it lands inside the
    // interval — under parallel suite load it can also miss it and render
    // at once, so the test must not depend on which happens.
    rootHandle.push(sessionEventFrame(sessionId: "root-1", sequence: 3, event: streamingDeltaEvent("root delta two")))

    // Leaving the child view tears the child attachment down — the shared
    // flush task keeps owning itself (no cancel, #460), so the root's
    // newest partial lands either way.
    vm.selectSubagentNode(nil)
    #expect(await waitUntil { vm.childConnectionState == .none })
    #expect(await waitUntil { vm.conversation.items.contains { if case let .assistant(item) = $0 { return item.text.contains("root delta two") } else { return false } } })
    #expect(await waitUntil { vm.conversation.isStreamingRebuildPending == false })
    vm.stop()
}


// MARK: - Root teardown leaves the scheduled flush intact (#487)

@Test @MainActor func rootTeardownKeepsTheScheduledFlushOnItsOwnSchedule() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })
    guard let rootHandle = attacher.latestHandle(for: "root-1") else {
        Issue.record("expected an attached root handle")
        vm.stop()
        return
    }

    // The root streams: the first delta renders right away, the second is
    // left to the scheduled flush (issue #71). Under parallel suite load the
    // second delta may coalesce into the first's flush and render at once,
    // so the strict schedule pin below only applies when it is actually
    // throttled.
    rootHandle.push(sessionEventFrame(sessionId: "root-1", sequence: 2, event: streamingDeltaEvent("root delta one")))
    #expect(await waitUntil { vm.conversation.items.contains { if case let .assistant(item) = $0 { return item.text.contains("root delta one") } else { return false } } })
    rootHandle.push(sessionEventFrame(sessionId: "root-1", sequence: 3, event: streamingDeltaEvent("root delta two")))
    #expect(await waitUntil { vm.conversation.isStreamingRebuildPending || vm.conversation.items.contains { if case let .assistant(item) = $0 { return item.text.contains("root delta two") } else { return false } } })
    let throttled = vm.conversation.isStreamingRebuildPending

    // stop() tears the root attachment down but keeps the conversation: the
    // scheduled flush must stay on its own schedule — not be cancelled into
    // firing early, and not be dropped (#487).
    vm.stop()
    if throttled {
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(vm.conversation.items.contains { if case let .assistant(item) = $0 { return item.text.contains("root delta two") } else { return false } } == false)
    }
    #expect(await waitUntil { vm.conversation.items.contains { if case let .assistant(item) = $0 { return item.text.contains("root delta two") } else { return false } } })
    #expect(vm.conversation.isStreamingRebuildPending == false)
}

@Test @MainActor func entrySwitchDuringRootStreamingDoesNotFlushIntoTheNewConversation() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let lister = FakeChildLister(sessions: defaultRows())
    let attacher = FakeChildAttacher(snapshots: [
        "root-1": fakeSnapshot(sessionId: "root-1"),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })
    guard let rootHandle = attacher.latestHandle(for: "root-1") else {
        Issue.record("expected an attached root handle")
        vm.stop()
        return
    }

    // A throttled rebuild may be pending when the entry switches (the
    // conversation is reset); under parallel load the delta can also have
    // rendered already (the coalesced case, where nothing is pending at the
    // reset and the reset-cleanliness assertions below run vacuously) —
    // either way, the late flush must find nothing to flush in the fresh
    // conversation: no stale rows (#487).
    rootHandle.push(sessionEventFrame(sessionId: "root-1", sequence: 2, event: streamingDeltaEvent("root delta one")))
    #expect(await waitUntil { vm.conversation.items.contains { if case let .assistant(item) = $0 { return item.text.contains("root delta one") } else { return false } } })
    rootHandle.push(sessionEventFrame(sessionId: "root-1", sequence: 3, event: streamingDeltaEvent("root delta two")))
    #expect(await waitUntil { vm.conversation.isStreamingRebuildPending || vm.conversation.items.contains { if case let .assistant(item) = $0 { return item.text.contains("root delta two") } else { return false } } })

    // Deselecting tears the attachment down with a conversation reset.
    vm.select(nil)
    #expect(await waitUntil { vm.conversation.items.isEmpty })
    try await Task.sleep(nanoseconds: 250_000_000)
    #expect(vm.conversation.items.contains { if case let .assistant(item) = $0 { return item.text.contains("root delta two") } else { return false } } == false)
    #expect(vm.conversation.isStreamingRebuildPending == false)
    vm.stop()
}
