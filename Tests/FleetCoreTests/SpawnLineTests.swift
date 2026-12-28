import Foundation
import Testing
@testable import FleetCore

// The inline spawn lines of the parent conversation (issue #52, requirements/
// ui/conversation/transcript.md): a live `rlm_child_update` session event adds the line at
// the end, the `rlm_child_terminal_notice` message anchors the line of a
// finished child in the history, one line per child (`rlmChildId`), and the
// status comes from the tree model — never from the event payload. All
// daemon data is fake; no real daemon is ever contacted.

// MARK: - ConversationModel: line creation from fake events

private func json(_ raw: String) throws -> JSONValue {
    try JSONValue.fromString(raw)
}

private func makeSnapshot(
    sessionId: String = "fake-root",
    messages: [JSONValue] = []
) -> DaemonSnapshot {
    DaemonSnapshot(
        activeSessionId: sessionId,
        sessionFile: "/tmp/pf-spawn/\(sessionId).jsonl",
        snapshot: .object(["state": .object(["status": .string("idle")])]),
        messages: messages,
        lastEventSequence: 1,
        lastEventGeneration: "g1",
        chunkCount: 1
    )
}

private func sessionEventFrame(
    sessionId: String = "fake-root",
    sequence: UInt64,
    event: JSONValue
) -> DaemonEventFrame {
    DaemonEventFrame(
        type: "session_event",
        value: .object([
            "activeSessionId": .string(sessionId),
            "event": event,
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

/// A live `rlm_child_update` event (issue #52; shape from
/// docs/daemon-protocol.md, fake values).
private func childUpdateEvent(childId: String, name: String, status: String = "running") -> JSONValue {
    .object([
        "type": .string("rlm_child_update"),
        "child": .object([
            "id": .string(childId),
            "activeSessionId": .string("fake-child-live-\(childId)"),
            "sessionName": .string(name),
            "label": .string("Fake task for the spawn-line tests."),
            "status": .string(status),
            "durationMs": .int(0),
        ]),
    ])
}

/// Applies one fake live `rlm_child_update` to `model` (the frame the daemon
/// would push), returning whether the conversation changed.
@discardableResult
private func applyChildUpdate(
    _ model: inout ConversationModel,
    sequence: UInt64,
    childId: String,
    name: String
) -> Bool {
    model.apply(
        sessionEventFrame(sequence: sequence, event: childUpdateEvent(childId: childId, name: name))
    )
}

private func terminalNoticeMessage(
    childId: String,
    name: String,
    preview: String = "Fake final answer."
) -> JSONValue {
    .object([
        "role": .string("custom"),
        "customType": .string("rlm_child_terminal_notice"),
        "display": .bool(true),
        "content": .string("[child-exited: completed child:\(childId)]"),
        "details": .object([
            "kind": .string("completed"),
            "childId": .string(childId),
            "sessionName": .string(name),
            "lastAssistantTextPreview": .string(preview),
        ]),
        "timestamp": .string("2026-01-01T00:00:00Z"),
    ])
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

private func spawnLine(_ item: ConversationItem) -> SpawnLineItem? {
    if case let .spawnLine(line) = item { return line }
    return nil
}

@Test func liveChildUpdateAppendsOneLineAtTheEnd() throws {
    let snapshot = makeSnapshot(messages: [
        try json(#"{"role":"user","content":"Fake start prompt.","timestamp":"2026-01-01T00:00:00Z"}"#),
        assistantMessage("Working on it."),
    ])
    var model = ConversationModel(snapshot: snapshot)
    #expect(model.items.count == 2)

    #expect(applyChildUpdate(&model, sequence: 2, childId: "sub-1", name: "fake-worker"))
    #expect(model.items.count == 3)
    guard case let .spawnLine(line) = model.items.last ?? .error(ErrorItem(id: "", message: "")) else {
        Issue.record("expected a spawn line as the last item")
        return
    }
    #expect(line.rlmChildId == "sub-1")
    #expect(line.name == "fake-worker")
}

@Test func repeatedChildUpdatesDedupeToOneLineAndRefreshTheName() {
    var model = ConversationModel(snapshot: makeSnapshot())
    #expect(applyChildUpdate(&model, sequence: 2, childId: "sub-1", name: "old-name"))
    #expect(model.items.count == 1)

    // A re-emitted update for the same child adds no second line.
    #expect(!applyChildUpdate(&model, sequence: 3, childId: "sub-1", name: "old-name"))
    #expect(model.items.count == 1)

    // A re-emitted update with a new name refreshes the existing line.
    #expect(applyChildUpdate(&model, sequence: 4, childId: "sub-1", name: "new-name"))
    #expect(model.items.count == 1)
    #expect(spawnLine(model.items[0])?.name == "new-name")

    // A different child gets its own line.
    #expect(applyChildUpdate(&model, sequence: 5, childId: "sub-2", name: "other-worker"))
    #expect(model.items.count == 2)
    #expect(spawnLine(model.items[1])?.rlmChildId == "sub-2")
}

@Test func reEmittedUpdateForOneChildNeverRewritesAnotherChildsLine() {
    var model = ConversationModel(snapshot: makeSnapshot())
    #expect(applyChildUpdate(&model, sequence: 2, childId: "sub-1", name: "worker-one"))
    #expect(applyChildUpdate(&model, sequence: 3, childId: "sub-2", name: "worker-two"))
    #expect(model.items.count == 2)

    // A re-emitted update for the second child renames only its own line;
    // the first child keeps both its id and its name.
    #expect(applyChildUpdate(&model, sequence: 4, childId: "sub-2", name: "worker-two-renamed"))
    let lines = model.items.compactMap(spawnLine)
    #expect(lines.count == 2)
    #expect(lines[0].id == "spawn-sub-1")
    #expect(lines[0].rlmChildId == "sub-1")
    #expect(lines[0].name == "worker-one")
    #expect(lines[1].id == "spawn-sub-2")
    #expect(lines[1].rlmChildId == "sub-2")
    #expect(lines[1].name == "worker-two-renamed")
    #expect(model.items.count == 2)

    // A re-emit with an unchanged name reports no visible change.
    #expect(!applyChildUpdate(&model, sequence: 5, childId: "sub-2", name: "worker-two-renamed"))
    #expect(model.items.count == 2)
}

@Test func terminalNoticeInHistoryAnchorsTheLineInsteadOfAnActivityEntry() throws {
    let snapshot = makeSnapshot(messages: [
        try json(#"{"role":"user","content":"Fake start prompt.","timestamp":"2026-01-01T00:00:00Z"}"#),
        assistantMessage("Spawning a worker."),
        terminalNoticeMessage(childId: "sub-9", name: "finished-worker"),
        assistantMessage("The worker finished."),
    ])

    let model = ConversationModel(snapshot: snapshot)

    // The notice becomes one spawn line at its place in the history; it does
    // not additionally render as a collapsed activity entry.
    #expect(model.items.count == 4)
    guard case let .spawnLine(line) = model.items[2] else {
        Issue.record("expected the notice to anchor a spawn line at its position")
        return
    }
    #expect(line.rlmChildId == "sub-9")
    #expect(line.name == "finished-worker")
    for item in model.items {
        if case let .activityGroup(group) = item {
            for entry in group.entries {
                #expect(entry.title.contains("child-exited") == false)
            }
        }
    }
}

@Test func liveTerminalNoticeAfterLiveUpdateKeepsOneLine() {
    var model = ConversationModel(snapshot: makeSnapshot())
    #expect(applyChildUpdate(&model, sequence: 2, childId: "sub-1", name: "fake-worker"))

    // The child finishes while the parent is attached: the terminal notice
    // arrives as a live message. It dedupes into the existing line (no new
    // item). Issue #76: the notice carries the anchoring timestamp, so
    // `apply` reports a visible change (the line gains its gutter time).
    let noticeArrived = model.apply(
        sessionEventFrame(
            sequence: 3,
            event: .object([
                "type": .string("message_end"),
                "message": terminalNoticeMessage(childId: "sub-1", name: "fake-worker"),
            ])
        )
    )
    #expect(noticeArrived)
    // ... and the notice renders as no separate activity entry.
    let lines = model.items.compactMap(spawnLine)
    #expect(lines.count == 1)
    #expect(lines[0].rlmChildId == "sub-1")
}

@Test func reloadClearsSpawnLinesLikeTheRestOfTheConversation() {
    var model = ConversationModel(snapshot: makeSnapshot())
    #expect(applyChildUpdate(&model, sequence: 2, childId: "sub-1", name: "fake-worker"))
    #expect(model.items.count == 1)

    // A fresh snapshot with no notice rebuilds the history without the line
    // (running children have no history anchor — non-goal of issue #52).
    model.load(snapshot: makeSnapshot())
    #expect(model.items.isEmpty)
}

// MARK: - FleetViewModel: status from the tree model, Open selects in the tree

private func makeTempDir() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("pf-spawn-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeFleetJSON(_ dir: URL) -> FleetFile {
    let url = dir.appendingPathComponent("fleet/fleet.json")
    try! FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    let payload = #"{"version": 1, "bots": [{"name": "bot-alpha", "sessionId": "root-1", "status": "active"}]}"#
    try! Data(payload.utf8).write(to: url)
    return FleetFile(url: url)
}

private final class FakeSpawnLister: SessionLister, @unchecked Sendable {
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

private final class FakeSpawnHandle: AttachedSessionHandle, @unchecked Sendable {
    func startDeliveringEvents() {}
    func detach() async {}
}

private final class FakeSpawnAttacher: SessionAttacher, @unchecked Sendable {
    let snapshots: [String: DaemonSnapshot]

    init(snapshots: [String: DaemonSnapshot]) {
        self.snapshots = snapshots
    }

    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        guard let snapshot = snapshots[activeSessionId] else {
            throw DaemonClient.ClientError.daemonRefusal("attach", "no such session")
        }
        return AttachResult(snapshot: snapshot, handle: FakeSpawnHandle())
    }
}

private func row(
    id: String,
    name: String?,
    depth: Int,
    parentFile: String?,
    childId: String?,
    online: Bool = false,
    activity: String = "idle",
    taskState: String? = nil
) -> DaemonSessionInfo {
    DaemonSessionInfo(
        activeSessionId: id,
        sessionId: id,
        name: name,
        activity: activity,
        hasLiveWorker: online,
        lastActivityAt: Date(timeIntervalSince1970: 1_700_000_000),
        rlmDepth: depth,
        sessionFile: "/tmp/pf-spawn/\(id).jsonl",
        parentSessionPath: parentFile,
        rlmChildId: childId,
        createdAt: Date(timeIntervalSince1970: 1_700_000_050),
        taskState: taskState
    )
}

/// Root with a running child (sub-1), a finished child (sub-2) and a failed
/// one (sub-err), all fake.
private func spawnRows() -> [DaemonSessionInfo] {
    [
        row(id: "root-1", name: "bot-alpha", depth: 0, parentFile: nil, childId: nil, online: true),
        row(
            id: "sub-1-live",
            name: "running-worker",
            depth: 1,
            parentFile: "/tmp/pf-spawn/root-1.jsonl",
            childId: "sub-1",
            online: true,
            activity: "working"
        ),
        row(
            id: "sub-2-live",
            name: "finished-worker",
            depth: 1,
            parentFile: "/tmp/pf-spawn/root-1.jsonl",
            childId: "sub-2",
            taskState: "completed"
        ),
        row(
            id: "sub-err-live",
            name: "failed-worker",
            depth: 1,
            parentFile: "/tmp/pf-spawn/root-1.jsonl",
            childId: "sub-err",
            taskState: "error"
        ),
    ]
}

/// Ambiguous-tree fixtures for issue #375: two parents in one tree use the
/// same `rlmChildId`. The `row` helper gives every row the same `createdAt`,
/// so sibling order comes from the row-id tie-break in `SubagentForest
/// .spawnOrder` — the `a-`/`b-` prefixes are what set the order, and depth-2
/// rows link under the depth-1 row whose session file is their `parentFile`.

/// Fixture 1 (root-side wrongness under the old whole-tree lookup): the
/// root's `"sub-1"` child (b-live, done) is shadowed by the grandchild
/// gc-live (`"sub-1"`, running) under a-live, which the old DFS visited
/// first.
private func ambiguousRootRows() -> [DaemonSessionInfo] {
    [
        row(id: "root-1", name: "bot-alpha", depth: 0, parentFile: nil, childId: nil, online: true),
        row(
            id: "a-live",
            name: "alpha-worker",
            depth: 1,
            parentFile: "/tmp/pf-spawn/root-1.jsonl",
            childId: "sub-a",
            online: true,
            activity: "working"
        ),
        row(
            id: "b-live",
            name: "beta-worker",
            depth: 1,
            parentFile: "/tmp/pf-spawn/root-1.jsonl",
            childId: "sub-1",
            taskState: "completed"
        ),
        row(
            id: "gc-live",
            name: "grandchild-worker",
            depth: 2,
            parentFile: "/tmp/pf-spawn/a-live.jsonl",
            childId: "sub-1",
            online: true,
            activity: "working"
        ),
    ]
}

/// Fixture 2 (child-view mirror): viewing b-live, its own child gc-live
/// (`"sub-1"`, running) is shadowed by the root's child a-live (`"sub-1"`,
/// done), which the old DFS visited first.
private func mirrorRows() -> [DaemonSessionInfo] {
    [
        row(id: "root-1", name: "bot-alpha", depth: 0, parentFile: nil, childId: nil, online: true),
        row(
            id: "a-live",
            name: "alpha-worker",
            depth: 1,
            parentFile: "/tmp/pf-spawn/root-1.jsonl",
            childId: "sub-1",
            taskState: "completed"
        ),
        row(
            id: "b-live",
            name: "beta-worker",
            depth: 1,
            parentFile: "/tmp/pf-spawn/root-1.jsonl",
            childId: "sub-b",
            online: true,
            activity: "working"
        ),
        row(
            id: "gc-live",
            name: "grandchild-worker",
            depth: 2,
            parentFile: "/tmp/pf-spawn/b-live.jsonl",
            childId: "sub-1",
            online: true,
            activity: "working"
        ),
    ]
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

@MainActor
private func makeViewModel(
    dir: URL,
    lister: FakeSpawnLister,
    attacher: FakeSpawnAttacher
) -> FleetViewModel {
    FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: writeFleetJSON(dir), lister: lister),
        attacher: attacher,
        sender: DaemonSessionSender(socketPath: "/tmp/pf-spawn-no-daemon.sock"),
        creator: DaemonSessionCreator(socketPath: "/tmp/pf-spawn-no-daemon.sock"),
        statusController: nil
    )
}

@Test @MainActor func spawnLineStatusComesFromTheTreeModel() async throws {
    let dir = makeTempDir()
    let lister = FakeSpawnLister(sessions: spawnRows())
    let attacher = FakeSpawnAttacher(snapshots: [
        "root-1": makeSnapshot(
            sessionId: "root-1",
            messages: [
                .object([
                    "role": .string("user"),
                    "content": .string("Fake start prompt."),
                    "timestamp": .string("2026-01-01T00:00:00Z"),
                ]),
                terminalNoticeMessage(childId: "sub-2", name: "finished-worker"),
            ]
        )
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })

    // The history notice anchored a line for the finished child; its status
    // is the tree's outcome for sub-2 (done), even though the notice said
    // nothing about a status.
    let lines = vm.conversation.items.compactMap(spawnLine)
    #expect(lines.count == 1)
    #expect(lines[0].rlmChildId == "sub-2")
    #expect(vm.subagentOutcome(forSpawnLine: lines[0], under: vm.selectedSubagentTree) == .done)

    // The tree is the one source: when the roster says the child errored
    // instead, the line's status follows without any new event.
    var rows = spawnRows()
    rows[2] = row(
        id: "sub-2-live",
        name: "finished-worker",
        depth: 1,
        parentFile: "/tmp/pf-spawn/root-1.jsonl",
        childId: "sub-2",
        taskState: "error"
    )
    lister.setSessions(rows)
    await vm.refreshNow()
    #expect(vm.subagentOutcome(forSpawnLine: lines[0], under: vm.selectedSubagentTree) == .error)

    // A child the roster does not list has no status yet.
    let unknown = SpawnLineItem(id: "spawn-sub-x", rlmChildId: "sub-x", name: "unknown-worker")
    #expect(vm.subagentOutcome(forSpawnLine: unknown, under: vm.selectedSubagentTree) == nil)
    vm.stop()
}

@Test @MainActor func openSpawnLineSelectsTheChildInTheTreeAndLeavesThePanelAlone() async throws {
    let dir = makeTempDir()
    let lister = FakeSpawnLister(sessions: spawnRows())
    let attacher = FakeSpawnAttacher(snapshots: ["root-1": makeSnapshot(sessionId: "root-1")])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })

    // Open › on a running child's line: the same action as clicking its tree
    // row — the child view opens, the panel stays hidden. Start from a
    // manually closed inspector (it opens by default at launch, issue #274).
    vm.setSubagentPanelVisible(false)
    #expect(!vm.isSubagentPanelVisible)
    let line = SpawnLineItem(id: "spawn-sub-1", rlmChildId: "sub-1", name: "running-worker")
    vm.openSpawnLine(line, under: vm.selectedSubagentTree)
    #expect(vm.isViewingSubagentChild)
    #expect(vm.viewedSubagentChild?.id == "sub-1-live")
    #expect(vm.viewedSubagentChild?.rlmChildId == "sub-1")
    #expect(!vm.isSubagentPanelVisible)

    // With the panel open, Open › keeps it open.
    vm.setSubagentPanelVisible(true)
    let failed = SpawnLineItem(id: "spawn-sub-err", rlmChildId: "sub-err", name: "failed-worker")
    vm.openSpawnLine(failed, under: vm.selectedSubagentTree)
    #expect(vm.viewedSubagentChild?.id == "sub-err-live")
    #expect(vm.isSubagentPanelVisible)

    // A child the roster does not list is a no-op (selection unchanged).
    let before = vm.selectedSubagentNodeID
    vm.openSpawnLine(SpawnLineItem(id: "spawn-sub-x", rlmChildId: "sub-x", name: "unknown-worker"), under: vm.selectedSubagentTree)
    #expect(vm.selectedSubagentNodeID == before)
    vm.stop()
}

@Test @MainActor func spawnLineResolvesUnderItsOwnParentConversation() async throws {
    let dir = makeTempDir()
    let lister = FakeSpawnLister(sessions: ambiguousRootRows())
    let attacher = FakeSpawnAttacher(snapshots: ["root-1": makeSnapshot(sessionId: "root-1")])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })
    guard let tree = vm.selectedSubagentTree else {
        Issue.record("expected the selected root's tree")
        return
    }
    // The root's "sub-1" line resolves to the root's own child b-live
    // (done), never to the grandchild gc-live that reuses the id under
    // a-live (the old whole-tree lookup returned gc-live, running).
    let line = SpawnLineItem(id: "spawn-sub-1", rlmChildId: "sub-1", name: "beta-worker")
    #expect(vm.subagentOutcome(forSpawnLine: line, under: tree) == .done)
    guard let bLive = vm.subagentNode(forRLMChildId: "sub-1", under: tree), bLive.id == "b-live" else {
        Issue.record("expected the root's \"sub-1\" line to resolve to b-live")
        return
    }
    // Open selects the root's own child, not the grandchild.
    vm.openSpawnLine(line, under: tree)
    #expect(vm.viewedSubagentChild?.id == "b-live")
    // Sanity: a non-colliding id still resolves (a-live is "sub-a").
    #expect(vm.subagentNode(forRLMChildId: "sub-a", under: tree)?.id == "a-live")
    // An id the parent itself carries never matches: b-live is itself
    // "sub-1" and has no children, so a search that wrongly started at the
    // parent node (instead of its children) would find b-live's own id —
    // the direct-children-only search finds nothing.
    #expect(vm.subagentNode(forRLMChildId: "sub-1", under: bLive) == nil)
    // The colliding grandchild stays reachable from its own parent:
    // under a-live, "sub-1" resolves to gc-live (running).
    let aLive = vm.subagentNode(forRLMChildId: "sub-a", under: tree)
    #expect(vm.subagentNode(forRLMChildId: "sub-1", under: aLive)?.id == "gc-live")
    vm.stop()
}

@Test @MainActor func childViewSpawnLineResolvesUnderTheViewedChild() async throws {
    let dir = makeTempDir()
    let lister = FakeSpawnLister(sessions: mirrorRows())
    let attacher = FakeSpawnAttacher(snapshots: [
        "root-1": makeSnapshot(sessionId: "root-1"),
        "b-live": makeSnapshot(sessionId: "b-live"),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })
    guard let tree = vm.selectedSubagentTree else {
        Issue.record("expected the selected root's tree")
        return
    }
    // View b-live (its own id is "sub-b").
    vm.selectSubagentNode("b-live")
    guard let beta = vm.viewedSubagentChild, beta.id == "b-live" else {
        Issue.record("expected the viewed child to be b-live")
        return
    }
    // b-live's spawn line for its own child "sub-1" resolves to gc-live
    // (running), never to the root's child a-live that reuses the id
    // (the old whole-tree lookup returned a-live, done).
    let line = SpawnLineItem(id: "spawn-sub-1", rlmChildId: "sub-1", name: "grandchild-worker")
    #expect(vm.subagentOutcome(forSpawnLine: line, under: beta) == .running)
    #expect(vm.subagentNode(forRLMChildId: "sub-1", under: beta)?.id == "gc-live")
    // Open selects the grandchild, not the root's child.
    vm.openSpawnLine(line, under: beta)
    #expect(vm.viewedSubagentChild?.id == "gc-live")
    vm.stop()
}

@Test @MainActor func spawnLineWithUnknownChildOrMissingParentHasNoStatus() async throws {
    let dir = makeTempDir()
    let lister = FakeSpawnLister(sessions: ambiguousRootRows())
    let attacher = FakeSpawnAttacher(snapshots: ["root-1": makeSnapshot(sessionId: "root-1")])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })
    guard let tree = vm.selectedSubagentTree else {
        Issue.record("expected the selected root's tree")
        return
    }
    // A child the roster does not list: no status, Open is a no-op.
    let unknown = SpawnLineItem(id: "spawn-sub-x", rlmChildId: "sub-x", name: "unknown-worker")
    #expect(vm.subagentOutcome(forSpawnLine: unknown, under: tree) == nil)
    let before = vm.selectedSubagentNodeID
    vm.openSpawnLine(unknown, under: tree)
    #expect(vm.selectedSubagentNodeID == before)
    // No parent conversation (no tree selected): no status, no-op Open,
    // even for an id that does exist elsewhere.
    #expect(vm.subagentOutcome(forSpawnLine: unknown, under: nil) == nil)
    // Even an id that does exist in the tree stays unresolved without a
    // parent conversation, and Open stays a no-op.
    let real = SpawnLineItem(id: "spawn-sub-1", rlmChildId: "sub-1", name: "beta-worker")
    #expect(vm.subagentOutcome(forSpawnLine: real, under: nil) == nil)
    vm.openSpawnLine(real, under: nil)
    #expect(vm.selectedSubagentNodeID == before)
    vm.stop()
}

@Test @MainActor func openSpawnLineAfterTheRosterDropsTheChildIsANoop() async throws {
    let dir = makeTempDir()
    let lister = FakeSpawnLister(sessions: ambiguousRootRows())
    let attacher = FakeSpawnAttacher(snapshots: ["root-1": makeSnapshot(sessionId: "root-1")])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })
    guard let tree = vm.selectedSubagentTree else {
        Issue.record("expected the selected root's tree")
        return
    }
    // A roster tick drops b-live ("sub-1") from the tree while a render
    // still holds the pre-update tree node. The click that lands with that
    // stale parent must not select the dropped child (issue #375's N1
    // guard): Open is a no-op, the root conversation stays selected.
    var rows = ambiguousRootRows()
    rows.removeAll { $0.activeSessionId == "b-live" }
    lister.setSessions(rows)
    await vm.refreshNow()
    #expect(vm.subagentNode(forRLMChildId: "sub-1", under: vm.selectedSubagentTree) == nil)
    let before = vm.selectedSubagentNodeID
    let line = SpawnLineItem(id: "spawn-sub-1", rlmChildId: "sub-1", name: "beta-worker")
    vm.openSpawnLine(line, under: tree)
    #expect(vm.selectedSubagentNodeID == before)
    #expect(!vm.isViewingSubagentChild)
    vm.stop()
}

@Test @MainActor func spawnLinesResolveAgainstTheirOwnConversationEndToEnd() async throws {
    // Real-use wiring (plan N2): the fake attacher anchors a "sub-1"
    // terminal notice in BOTH the root's and the viewed child's
    // conversations; each conversation's own line resolves against its own
    // parent node end to end.
    let dir = makeTempDir()
    let lister = FakeSpawnLister(sessions: mirrorRows())
    let attacher = FakeSpawnAttacher(snapshots: [
        "root-1": makeSnapshot(
            sessionId: "root-1",
            messages: [
                .object([
                    "role": .string("user"),
                    "content": .string("Fake start prompt."),
                    "timestamp": .string("2026-01-01T00:00:00Z"),
                ]),
                terminalNoticeMessage(childId: "sub-1", name: "alpha-worker"),
            ]
        ),
        "b-live": makeSnapshot(
            sessionId: "b-live",
            messages: [
                .object([
                    "role": .string("user"),
                    "content": .string("Fake child start prompt."),
                    "timestamp": .string("2026-01-01T00:00:00Z"),
                ]),
                terminalNoticeMessage(childId: "sub-1", name: "grandchild-worker"),
            ]
        ),
    ])
    let vm = makeViewModel(dir: dir, lister: lister, attacher: attacher)
    await vm.refreshNow()
    vm.select("bot-alpha")
    #expect(await waitUntil { vm.connectionState == .attached })

    // The root conversation's anchored "sub-1" line is the root's own child
    // a-live (done) — resolved against the tree root.
    let rootLine = vm.conversation.items.compactMap(spawnLine)
    #expect(rootLine.count == 1)
    #expect(rootLine[0].rlmChildId == "sub-1")
    guard let tree = vm.selectedSubagentTree else {
        Issue.record("expected the selected root's tree")
        return
    }
    #expect(vm.subagentOutcome(forSpawnLine: rootLine[0], under: tree) == .done)
    #expect(vm.subagentNode(forRLMChildId: "sub-1", under: tree)?.id == "a-live")

    // Open the child view on b-live; its own conversation anchors its own
    // "sub-1" line, which resolves to its own child gc-live (running).
    vm.selectSubagentNode("b-live")
    #expect(await waitUntil { vm.childConnectionState == .attached })
    guard let beta = vm.viewedSubagentChild, beta.id == "b-live" else {
        Issue.record("expected the viewed child to be b-live")
        return
    }
    let childLine = vm.childConversation.items.compactMap(spawnLine)
    #expect(childLine.count == 1)
    #expect(childLine[0].rlmChildId == "sub-1")
    #expect(vm.subagentOutcome(forSpawnLine: childLine[0], under: beta) == .running)
    #expect(vm.subagentNode(forRLMChildId: "sub-1", under: beta)?.id == "gc-live")
    vm.stop()
}

// MARK: - Projection: the line never splits a live group (issue #61)

private func bashExecutionMessage(_ command: String, output: String) -> JSONValue {
    .object([
        "role": .string("bashExecution"),
        "command": .string(command),
        "output": .string(output),
        "exitCode": .int(0),
        "timestamp": .string("2026-01-01T00:00:00Z"),
    ])
}

@Test func liveSpawnLineDoesNotSplitTheOpenActivityGroup() throws {
    let snapshot = makeSnapshot(messages: [
        try json(#"{"role":"user","content":"Fake start prompt.","timestamp":"2026-01-01T00:00:00Z"}"#),
        assistantMessage("Working on it."),
        bashExecutionMessage("ls", output: "files"),
    ])
    var model = ConversationModel(snapshot: snapshot)

    // A child spawns while tool activity is still open (a second tool after
    // the spawn keeps the group alive).
    #expect(applyChildUpdate(&model, sequence: 2, childId: "sub-1", name: "fake-worker"))
    _ = model.apply(sessionEventFrame(
        sequence: 3,
        event: .object([
            "type": .string("message_end"),
            "message": bashExecutionMessage("du", output: "42"),
        ])
    ))

    // One activity group (both tool events) with the spawn line at the end,
    // not group / line / group (issue #61).
    #expect(model.items.count == 4)
    guard case let .activityGroup(group) = model.items[2] else {
        Issue.record("expected one unsplit activity group")
        return
    }
    #expect(group.toolCount == 2)
    guard case let .spawnLine(line) = model.items[3] else {
        Issue.record("expected the spawn line after the group")
        return
    }
    #expect(line.rlmChildId == "sub-1")
}

@Test func historyAnchoredNoticeKeepsItsPlaceBetweenActivities() throws {
    let snapshot = makeSnapshot(messages: [
        try json(#"{"role":"user","content":"Fake start prompt.","timestamp":"2026-01-01T00:00:00Z"}"#),
        assistantMessage("Spawning a worker."),
        bashExecutionMessage("ls", output: "files"),
        terminalNoticeMessage(childId: "sub-9", name: "finished-worker"),
        bashExecutionMessage("du", output: "42"),
        assistantMessage("The worker finished."),
    ])
    let model = ConversationModel(snapshot: snapshot)

    // A notice anchored in the history (a visible message follows it) keeps
    // its place between the activities around it.
    #expect(model.items.count == 6)
    guard case .activityGroup = model.items[2],
        case .spawnLine = model.items[3],
        case .activityGroup = model.items[4],
        case .assistant = model.items[5]
    else {
        Issue.record("expected group / spawn line / group / assistant, got \(model.items)")
        return
    }
}
