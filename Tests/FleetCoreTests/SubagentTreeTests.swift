import Foundation
import Testing
@testable import FleetCore

// The subagent tree panel's FleetCore model (issue #50,
// requirements/system/subagents.md): tree building from roster rows (parent-path linkage, depth 2,
// offline roots and children, orphans, spawn order), the two-axis outcome mapping, the
// folded row layout, counts, the red-dot rule and the view-model glue. All rows
// are fake; no real daemon or session file is ever touched.

private func makeTempDir(_ prefix: String = "pf-tree") -> URL {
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

/// A fake root row with the tree linkage fields.
private func rootRow(
    id: String,
    name: String? = nil,
    file: String? = nil,
    online: Bool = true,
    working: Bool = false,
    created: Date? = nil,
    lastActivity: Date? = nil,
    taskState: String? = nil,
    statusLabel: String? = nil,
    model: String? = nil
) -> DaemonSessionInfo {
    DaemonSessionInfo(
        activeSessionId: id,
        sessionId: id,
        name: name,
        activity: working ? "working" : "idle",
        hasLiveWorker: online,
        lastActivityAt: lastActivity,
        rlmDepth: 0,
        sessionFile: file ?? "/tmp/pf-tree/\(id).jsonl",
        createdAt: created,
        taskState: taskState,
        statusLabel: statusLabel,
        status: model.map { SessionStatus(modelName: $0) }
    )
}

/// A fake subagent row: `parentFile` is the parent row's `sessionFile`.
private func childRow(
    id: String,
    name: String? = nil,
    parentFile: String,
    depth: Int,
    online: Bool = true,
    working: Bool = false,
    created: Date? = nil,
    lastActivity: Date? = nil,
    taskState: String? = nil,
    statusLabel: String? = nil,
    firstMessage: String? = nil,
    model: String? = nil
) -> DaemonSessionInfo {
    DaemonSessionInfo(
        activeSessionId: id,
        sessionId: id,
        name: name,
        activity: working ? "working" : "idle",
        hasLiveWorker: online,
        lastActivityAt: lastActivity,
        rlmDepth: depth,
        firstMessage: firstMessage,
        sessionFile: "/tmp/pf-tree/\(id).jsonl",
        parentSessionPath: parentFile,
        rlmChildId: "child-\(id)",
        createdAt: created,
        taskState: taskState,
        statusLabel: statusLabel,
        status: model.map { SessionStatus(modelName: $0) }
    )
}

// MARK: - Tree building

@Test func treeBuildsDepthTwoWithOfflineRootAndChildren() {
    // Offline root and offline children: the roster still links everything
    // (issue #50: works when root and children are offline).
    let rows = [
        rootRow(id: "root-1", name: "bot-alpha", online: false, created: date(0)),
        childRow(
            id: "sub-1",
            name: "research-worker",
            parentFile: "/tmp/pf-tree/root-1.jsonl",
            depth: 1,
            online: false,
            created: date(100),
            taskState: "completed"
        ),
        childRow(
            id: "sub-1-1",
            name: "notes-worker",
            parentFile: "/tmp/pf-tree/sub-1.jsonl",
            depth: 2,
            online: false,
            created: date(200),
            taskState: "completed"
        ),
    ]
    let forest = SubagentForest.build(rows: rows)
    let tree = forest.tree(
        matching: SubagentForest.RootIdentity(activeSessionId: nil, sessionId: "root-1", sessionFile: nil)
    )
    #expect(tree != nil)
    #expect(tree?.depth == 0)
    #expect(tree?.workerLoaded == false)
    #expect(tree?.childNodes.count == 1)
    let child = tree?.childNodes.first
    #expect(child?.depth == 1)
    #expect(child?.workerLoaded == false)
    #expect(child?.outcome == .done)
    let grandchild = child?.childNodes.first
    #expect(grandchild?.depth == 2)
    #expect(grandchild?.name == "notes-worker")
    // A depth-2 row reaches the panel as a grandchild (indent deeper).
    #expect(tree?.descendants.count == 2)
}

@Test func treeLinksByParentSessionPathAndDropsOrphans() {
    let rows = [
        rootRow(id: "root-1", created: date(0)),
        // Linked child.
        childRow(id: "sub-1", parentFile: "/tmp/pf-tree/root-1.jsonl", depth: 1, created: date(10)),
        // Orphan: parent path matches no row's sessionFile.
        childRow(id: "sub-orphan", parentFile: "/tmp/pf-tree/gone-root.jsonl", depth: 1, created: date(20)),
        // Orphan: depth-0 row with a parent path (a fork-like binding, not a child).
        rootRow(id: "fork-1", created: date(30)),
        // Same-depth binding under root-1: a sibling, not a child.
        childRow(id: "sub-fork", parentFile: "/tmp/pf-tree/root-1.jsonl", depth: 1, created: date(40)),
        // Depth-inconsistent binding (2 under a depth-0 root): dropped.
        childRow(id: "sub-skip", parentFile: "/tmp/pf-tree/root-1.jsonl", depth: 2, created: date(50)),
    ]
    // sub-fork has the same depth as a real child (1) — spawn order keeps
    // both; only sub-skip (depth 2) and sub-orphan are excluded.
    let forest = SubagentForest.build(rows: rows)
    let tree = forest.tree(
        matching: SubagentForest.RootIdentity(activeSessionId: "root-1", sessionId: nil, sessionFile: nil)
    )
    let ids = tree?.childNodes.map(\.id)
    #expect(ids?.contains("sub-1") == true)
    #expect(ids?.contains("sub-fork") == true)
    // The orphans never attach anywhere.
    let allIDs = forest.trees.values.flatMap { $0.descendants.map(\.id) }
    #expect(!allIDs.contains("sub-orphan"))
    #expect(!allIDs.contains("sub-skip"))
    // The fork row is still a root of its own (empty) tree.
    #expect(
        forest.tree(
            matching: SubagentForest.RootIdentity(activeSessionId: nil, sessionId: "fork-1", sessionFile: nil)
        ) != nil
    )
}

@Test func treeChildrenKeepStableSpawnOrder() {
    let rows = [
        rootRow(id: "root-1", created: date(0)),
        childRow(id: "sub-late", parentFile: "/tmp/pf-tree/root-1.jsonl", depth: 1, created: date(300)),
        childRow(id: "sub-early", parentFile: "/tmp/pf-tree/root-1.jsonl", depth: 1, created: date(100)),
        childRow(id: "sub-mid", parentFile: "/tmp/pf-tree/root-1.jsonl", depth: 1, created: date(200)),
        // Rows without `created` sort after the dated ones, by id.
        childRow(id: "sub-undated-b", parentFile: "/tmp/pf-tree/root-1.jsonl", depth: 1, created: nil),
        childRow(id: "sub-undated-a", parentFile: "/tmp/pf-tree/root-1.jsonl", depth: 1, created: nil),
    ]
    let tree = SubagentForest.build(rows: rows).trees["root-1"]
    #expect(tree?.childNodes.map(\.id) == ["sub-early", "sub-mid", "sub-late", "sub-undated-a", "sub-undated-b"])
}

@Test func outcomeAxesFollowLivenessActivityAndFailureMarks() {
    // Running: a live worker mid-turn.
    #expect(
        SubagentForest.outcome(
            of: childRow(id: "s", parentFile: "p", depth: 1, online: true, working: true)
        ) == .running
    )
    // Running also via the runtime flags when `activity` lags.
    let streaming = DaemonSessionInfo(
        activeSessionId: "s",
        activity: "idle",
        hasLiveWorker: true,
        rlmDepth: 1,
        parentSessionPath: "p",
        status: SessionStatus(modelName: "m", isStreaming: true)
    )
    #expect(SubagentForest.outcome(of: streaming) == .running)
    // Idle: a live worker between turns.
    #expect(
        SubagentForest.outcome(
            of: childRow(id: "s", parentFile: "p", depth: 1, online: true, working: false)
        ) == .idle
    )
    // Done: no worker, nothing says it failed.
    #expect(
        SubagentForest.outcome(
            of: childRow(id: "s", parentFile: "p", depth: 1, online: false)
        ) == .done
    )
    // Error: the daemon's failure marks win, even with a worker still loaded.
    #expect(
        SubagentForest.outcome(
            of: childRow(id: "s", parentFile: "p", depth: 1, online: true, taskState: "error")
        ) == .error
    )
    #expect(
        SubagentForest.outcome(
            of: childRow(id: "s", parentFile: "p", depth: 1, statusLabel: "failed")
        ) == .error
    )
    // Cancelled.
    #expect(
        SubagentForest.outcome(
            of: childRow(id: "s", parentFile: "p", depth: 1, taskState: "cancelled")
        ) == .cancelled
    )
}

@Test func forestFindsTreesByAnyRootIdentity() {
    let rows = [
        rootRow(id: "root-1", name: "bot-alpha", created: date(0)),
        childRow(id: "sub-1", parentFile: "/tmp/pf-tree/root-1.jsonl", depth: 1),
    ]
    let forest = SubagentForest.build(rows: rows)
    // By active session id, durable session id and session file.
    for identity in [
        SubagentForest.RootIdentity(activeSessionId: "root-1", sessionId: nil, sessionFile: nil),
        SubagentForest.RootIdentity(activeSessionId: nil, sessionId: "root-1", sessionFile: nil),
        SubagentForest.RootIdentity(activeSessionId: nil, sessionId: nil, sessionFile: "/tmp/pf-tree/root-1.jsonl"),
    ] {
        #expect(forest.tree(matching: identity)?.id == "root-1")
    }
    // A sidebar row carries all three when online.
    let entry = SidebarEntry(
        kind: .bots,
        key: "bot-alpha",
        sessionId: "root-1",
        activeSessionId: "root-1",
        isOnline: true,
        savedSessionPath: "/tmp/pf-tree/root-1.jsonl"
    )
    #expect(forest.tree(matching: SubagentForest.RootIdentity(entry: entry))?.id == "root-1")
    // Unknown root: no tree.
    #expect(
        forest.tree(
            matching: SubagentForest.RootIdentity(activeSessionId: nil, sessionId: "missing", sessionFile: nil)
        ) == nil
    )
}

@Test func unnamedNodesFallBackToTheFirstMessage() {
    let rows = [
        rootRow(id: "root-1", created: date(0)),
        childRow(
            id: "sub-1",
            parentFile: "/tmp/pf-tree/root-1.jsonl",
            depth: 1,
            firstMessage: "Summarize the fake quarterly metrics report."
        ),
    ]
    let tree = SubagentForest.build(rows: rows).trees["root-1"]
    #expect(tree?.childNodes.first?.name == "Summarize the fake quarterly metrics report.")
    #expect(tree?.childNodes.first?.taskText == "Summarize the fake quarterly metrics report.")
}

@Test func bashRunningClassifiesALiveChildAsRunning() throws {
    let value: JSONValue = .object([
        "activeSessionId": .string("sub-1"),
        "rlmDepth": .int(1),
        "workerState": .string("ready"),
        "activity": .string("idle"),
        "isBashRunning": .bool(true),
    ])
    let child = try #require(DaemonSessionInfo(value: value))
    #expect(child.status?.isBashRunning == true)
    #expect(child.status?.isRunningTools == false)
    #expect(child.status?.isStreaming == false)
    #expect(SubagentForest.outcome(of: child) == .running)
}

// MARK: - Counts and the status-line readout

@Test func lineCountsIdleWorkersEvenWhenNoneAreRunning() throws {
    let parentFile = "/tmp/pf-tree/root-1.jsonl"
    let rows = [
        rootRow(id: "root-1", working: true),
        childRow(id: "sub-alpha", name: "worker-alpha", parentFile: parentFile, depth: 1),
        childRow(id: "sub-beta", name: "worker-beta", parentFile: parentFile, depth: 1),
    ]
    let tree = try #require(SubagentForest.build(rows: rows).trees["root-1"])
    let info = SubagentLineInfo(tree: tree, seenFailedChildIDs: [])
    #expect(info.idleCount == 2)
    #expect(info.runningCount == 0)
    #expect(info.runningNames.isEmpty)
    #expect(info.idleNames == ["worker-alpha", "worker-beta"])
    #expect(info.countLabel == "2 idle")
}

@Test func countsReadTheWholeSubtree() {
    let rows = [
        rootRow(id: "root-1", created: date(0)),
        childRow(id: "sub-run", name: "run-worker", parentFile: "/tmp/pf-tree/root-1.jsonl", depth: 1, online: true, working: true, created: date(10)),
        childRow(id: "sub-idle", parentFile: "/tmp/pf-tree/root-1.jsonl", depth: 1, online: true, created: date(20)),
        // A running grandchild under the idle child.
        childRow(id: "sub-nested", name: "nested-worker", parentFile: "/tmp/pf-tree/sub-idle.jsonl", depth: 2, online: true, working: true, created: date(30)),
        childRow(id: "sub-done", parentFile: "/tmp/pf-tree/root-1.jsonl", depth: 1, online: false, created: date(40), taskState: "completed"),
        childRow(id: "sub-cancel", parentFile: "/tmp/pf-tree/root-1.jsonl", depth: 1, created: date(50), taskState: "cancelled"),
        childRow(id: "sub-err", parentFile: "/tmp/pf-tree/root-1.jsonl", depth: 1, created: date(60), lastActivity: date(160), taskState: "error"),
    ]
    let tree = SubagentForest.build(rows: rows).trees["root-1"]!
    let running = tree.runningDescendants
    #expect(running.map { $0.id } == ["sub-run", "sub-nested"])
    #expect(running.map { $0.name } == ["run-worker", "nested-worker"])
    #expect(tree.liveDescendants.map(\.id) == ["sub-run", "sub-idle", "sub-nested"])
    #expect(tree.finishedDescendants.count == 2)
    #expect(tree.errorDescendants.count == 1)
    #expect(tree.latestFailureAt == date(160))
    #expect(tree.hasDescendants)

    // The status line readout (issue #50): counts, names, red tint. The dot
    // is keyed by failure identity (issue #473): the failed descendant's id.
    let unseen = SubagentLineInfo(tree: tree, seenFailedChildIDs: [])
    #expect(unseen.idleCount == 1)
    #expect(unseen.countLabel == "2")
    #expect(unseen.runningCount == 2)
    #expect(unseen.runningNames == ["run-worker", "nested-worker"])
    #expect(unseen.idleNames == ["sub-idle"])
    #expect(unseen.hasUnopenedFailure == true)
    // The failed descendant seen: no tint. A different, unseen failure: tint.
    let seen = SubagentLineInfo(tree: tree, seenFailedChildIDs: ["sub-err"])
    #expect(seen.hasUnopenedFailure == false)
    let otherFailure = SubagentLineInfo(tree: tree, seenFailedChildIDs: ["sub-other"])
    #expect(otherFailure.hasUnopenedFailure == true)
}

// MARK: - Red dot

@Test func redDotNeedsAttentionOnlyForUnseenFailures() {
    let failing = SubagentNode(
        id: "root-1", name: "bot-alpha", depth: 0,
        outcome: .idle, workerLoaded: true,
        childNodes: [
            SubagentNode(
                id: "sub-err", name: "cleanup-worker", depth: 1,
                outcome: .error, workerLoaded: false,
                lastActivityAt: date(160)
            ),
        ]
    )
    let healthy = SubagentNode(
        id: "root-2", name: "bot-beta", depth: 0,
        outcome: .idle, workerLoaded: true
    )
    // No tree at all, or no failures: no dot.
    #expect(SubagentAttention.needsAttention(tree: nil, seenFailedChildIDs: []) == false)
    #expect(SubagentAttention.needsAttention(tree: healthy, seenFailedChildIDs: []) == false)
    // Never opened (empty seen set): dot.
    #expect(SubagentAttention.needsAttention(tree: failing, seenFailedChildIDs: []) == true)
    // The failed descendant's id seen: cleared, whatever the timestamps.
    #expect(SubagentAttention.needsAttention(tree: failing, seenFailedChildIDs: ["sub-err"]) == false)
    // Only a different id seen: the dot stays (a new failure re-arms it).
    #expect(SubagentAttention.needsAttention(tree: failing, seenFailedChildIDs: ["sub-other"]) == true)
}

@Test func redDotIgnoresTimestampBumpsOnSeenFailures() {
    // The #473 regression: a seen failed child unloads and a later roster
    // refresh bumps its fallback `modified` timestamp past every earlier
    // comparison point. Identity-keyed seen state ignores timestamps, so
    // the dot stays cleared.
    let unloadedBump = SubagentNode(
        id: "sub-err", name: "cleanup-worker", depth: 1,
        outcome: .error, workerLoaded: false,
        lastActivityAt: date(999_999)
    )
    let tree = SubagentNode(
        id: "root-1", name: "bot-alpha", depth: 0,
        outcome: .idle, workerLoaded: false,
        childNodes: [unloadedBump]
    )
    #expect(tree.latestFailureAt == date(999_999))
    #expect(SubagentAttention.needsAttention(tree: tree, seenFailedChildIDs: ["sub-err"]) == false)
}

// MARK: - Layout (folding)

private func layoutNode(
    _ id: String,
    _ outcome: SubagentOutcome,
    created: TimeInterval = 0,
    depth: Int = 1,
    children: [SubagentNode] = []
) -> SubagentNode {
    SubagentNode(
        id: id, name: id, depth: depth, outcome: outcome,
        workerLoaded: outcome == .running || outcome == .idle,
        createdAt: date(created), childNodes: children
    )
}

private func layoutTree() -> SubagentNode {
    layoutNode("root", .running, depth: 0, children: [
        layoutNode("worker-error", .error),
        layoutNode("idle-old", .idle, created: 20),
        layoutNode("worker-running", .running, created: 30),
        layoutNode("finished-old", .done, created: 40),
        layoutNode("idle-new", .idle, created: 45),
        layoutNode("finished-new", .cancelled, created: 50),
    ])
}

@Test func layoutFoldsQuietChildrenWithCountsAndKeepsRunningAndFailedVisible() {
    let rows = SubagentTreeLayout.rows(tree: layoutTree(), expandedFolds: [], selectedNodeID: nil)
    #expect(rows.compactMap(\.node?.id) == ["root", "worker-running", "worker-error"])
    #expect(rows.last == .quietFold(
        parentID: "root",
        parentName: "root",
        depth: 1,
        idleCount: 2,
        finishedCount: 2,
        isExpanded: false
    ))
    #expect(rows.last?.foldLabel == "2 idle · 2 finished")
    #expect(rows.last?.foldAccessibilityLabel == "2 idle · 2 finished, direct subagents of root")
    #expect(rows.last?.foldAccessibilityValue == "Collapsed")
}

@Test func layoutExpandsIdleBeforeFinishedAndNewestFirstWithinEachGroup() {
    let expanded = SubagentTreeLayout.rows(tree: layoutTree(), expandedFolds: ["root"], selectedNodeID: nil)
    #expect(expanded.map(\.id) == [
        "node:root", "node:worker-running", "node:worker-error",
        "fold:root",
        "node:idle-new", "node:idle-old", "node:finished-new", "node:finished-old",
    ])
    let fold = expanded[3]
    #expect(fold == .quietFold(
        parentID: "root",
        parentName: "root",
        depth: 1,
        idleCount: 2,
        finishedCount: 2,
        isExpanded: true
    ))
    #expect(fold.foldLabel == "2 idle · 2 finished")
    #expect(fold.foldAccessibilityValue == "Expanded")
    // Expanded rows sit directly below the fold header, one level deeper.
    #expect(expanded[4].depth == 2)
    #expect(expanded[7].depth == 2)
}

@Test func layoutNeverFoldsAwayTheSelectedIdleRow() {
    let rows = SubagentTreeLayout.rows(tree: layoutTree(), expandedFolds: [], selectedNodeID: "idle-old", filter: "unmatched")
    #expect(rows.compactMap(\.node?.id) == ["root", "worker-running", "worker-error", "idle-old"])
    #expect(rows.allSatisfy { $0.node != nil })

    let unfiltered = SubagentTreeLayout.rows(tree: layoutTree(), expandedFolds: [], selectedNodeID: "idle-old")
    #expect(unfiltered.last?.foldLabel == "1 idle · 2 finished")
}

@Test func layoutKeepsQuietAncestorsOfRunningFailedAndSelectedNodesVisible() {
    let tree = layoutNode("root", .idle, depth: 0, children: [
        layoutNode("parent-running", .idle, children: [layoutNode("child-running", .running, depth: 2)]),
        layoutNode("parent-failed", .done, children: [layoutNode("child-failed", .error, depth: 2)]),
        layoutNode("parent-selected", .cancelled, children: [layoutNode("child-selected", .idle, depth: 2)]),
        layoutNode("parent-quiet", .idle),
    ])
    let rows = SubagentTreeLayout.rows(tree: tree, expandedFolds: [], selectedNodeID: "child-selected")
    #expect(rows.compactMap(\.node?.id) == [
        "root", "parent-running", "child-running", "parent-failed", "child-failed", "parent-selected", "child-selected",
    ])
    #expect(rows.last?.foldLabel == "1 idle")
}

@Test func layoutFilterMatchesIdleAndFinishedRowsWithoutShowingFoldControls() {
    let tree = layoutTree()
    let filtered = SubagentTreeLayout.rows(tree: tree, expandedFolds: [], selectedNodeID: nil, filter: " NEW ")
    #expect(filtered.compactMap(\.node?.id) == ["root", "worker-running", "worker-error", "idle-new", "finished-new"])
    #expect(filtered.allSatisfy { $0.node != nil })

    let nested = layoutNode("root", .idle, depth: 0, children: [
        layoutNode("parent", .done, children: [layoutNode("idle-match", .idle, depth: 2)]),
    ])
    let nestedRows = SubagentTreeLayout.rows(tree: nested, expandedFolds: [], selectedNodeID: nil, filter: "match")
    #expect(nestedRows.compactMap(\.node?.id) == ["root", "parent", "idle-match"])
}

@Test func layoutFilterThresholdCountsIdleAndFinishedDescendants() {
    let mixed = (0..<20).map { layoutNode("worker-\($0)", $0.isMultiple(of: 2) ? .idle : .done) }
    let atThreshold = layoutNode("root", .idle, depth: 0, children: mixed + [layoutNode("active", .running)])
    let aboveThreshold = layoutNode("root", .idle, depth: 0, children: mixed + [layoutNode("idle-extra", .idle)])
    #expect(!SubagentTreeLayout.showsFilter(in: atThreshold))
    #expect(SubagentTreeLayout.showsFilter(in: aboveThreshold))
    #expect(SubagentTreeLayout.activeFilter("unmatched", in: atThreshold) == "")
    #expect(SubagentTreeLayout.activeFilter("unmatched", in: aboveThreshold) == "unmatched")
    let atThresholdRows = SubagentTreeLayout.rows(
        tree: atThreshold,
        expandedFolds: [],
        selectedNodeID: nil,
        filter: SubagentTreeLayout.activeFilter("unmatched", in: atThreshold)
    )
    #expect(atThresholdRows.last == .quietFold(
        parentID: "root",
        parentName: "root",
        depth: 1,
        idleCount: 10,
        finishedCount: 10,
        isExpanded: false
    ))
}

@Test func layoutFoldsFinishedRowsUnderTheirOwnParent() {
    let tree = layoutNode("root", .idle, depth: 0, children: [
        layoutNode("parent", .running, children: [layoutNode("child-done", .done, depth: 2)]),
    ])
    let rows = SubagentTreeLayout.rows(tree: tree, expandedFolds: [], selectedNodeID: nil)
    #expect(rows.compactMap(\.node?.id) == ["root", "parent"])
    #expect(rows.last == .quietFold(
        parentID: "parent",
        parentName: "parent",
        depth: 2,
        idleCount: 0,
        finishedCount: 1,
        isExpanded: false
    ))
    #expect(rows.last?.foldLabel == "1 finished")
}

@Test func layoutIndentsNestedFoldsAndKeepsFilterModeUnindented() {
    let tree = layoutNode("root", .running, depth: 0, children: [
        layoutNode("idle-parent", .idle, created: 10, depth: 1, children: [
            layoutNode("grand-done", .done, created: 20, depth: 2),
        ]),
    ])
    let collapsed = SubagentTreeLayout.rows(tree: tree, expandedFolds: [], selectedNodeID: nil)
    #expect(collapsed.map(\.id) == ["node:root", "fold:root"])
    #expect(collapsed.map(\.depth) == [0, 1])

    let rootExpanded = SubagentTreeLayout.rows(tree: tree, expandedFolds: ["root"], selectedNodeID: nil)
    #expect(rootExpanded.map(\.id) == ["node:root", "fold:root", "node:idle-parent", "fold:idle-parent"])
    #expect(rootExpanded.map(\.depth) == [0, 1, 2, 3])
    #expect(rootExpanded[3].foldLabel == "1 finished")
    #expect(rootExpanded[3].foldAccessibilityLabel == "1 finished, direct subagents of idle-parent")
    #expect(rootExpanded[3].foldAccessibilityValue == "Collapsed")

    let bothExpanded = SubagentTreeLayout.rows(tree: tree, expandedFolds: ["root", "idle-parent"], selectedNodeID: nil)
    #expect(bothExpanded.map(\.id) == ["node:root", "fold:root", "node:idle-parent", "fold:idle-parent", "node:grand-done"])
    #expect(bothExpanded.map(\.depth) == [0, 1, 2, 3, 4])
    #expect(bothExpanded[3].foldAccessibilityValue == "Expanded")

    // Filter mode removes folds and restores normal tree depths.
    let filtered = SubagentTreeLayout.rows(tree: tree, expandedFolds: [], selectedNodeID: nil, filter: "grand")
    #expect(filtered.map(\.id) == ["node:root", "node:idle-parent", "node:grand-done"])
    #expect(filtered.map(\.depth) == [0, 1, 2])
}

// MARK: - Row decoding

@Test func daemonSessionInfoParsesTreeFields() throws {
    let json = #"""
    {
        "activeSessionId": "sub-1",
        "sessionId": "durable-1",
        "sessionName": "research-worker",
        "rlmDepth": 1,
        "parentSessionPath": "/tmp/pf-tree/root-1.jsonl",
        "rlmChildId": "child-1",
        "created": "2026-01-02T03:04:05Z",
        "taskState": "error",
        "statusLabel": "failed",
        "model": {"id": "glm-5.3", "name": "glm-5.3"},
        "thinkingLevel": "high"
    }
    """#
    let value = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    let row = DaemonSessionInfo(value: value)
    #expect(row?.parentSessionPath == "/tmp/pf-tree/root-1.jsonl")
    #expect(row?.rlmChildId == "child-1")
    #expect(row?.rlmDepth == 1)
    #expect(row?.createdAt != nil)
    #expect(row?.taskState == "error")
    #expect(row?.statusLabel == "failed")
    #expect(row?.status?.modelName == "glm-5.3")
    #expect(row?.status?.thinkingLevel == "high")

    // Older daemons: the fields are simply absent.
    let plain = DaemonSessionInfo(value: try JSONDecoder().decode(JSONValue.self, from: Data(#"{"activeSessionId": "r"}"#.utf8)))
    #expect(plain?.parentSessionPath == nil)
    #expect(plain?.rlmChildId == nil)
    #expect(plain?.createdAt == nil)
    #expect(plain?.taskState == nil)
    #expect(plain?.status == nil)
}

@Test(arguments: [nil, .string(""), .string("   "), .string("future-level"), .int(3)] as [JSONValue?])
func subagentTreeOmitsMissingAndUnsupportedThinkingLevels(level: JSONValue?) throws {
    var fields: [String: JSONValue] = ["activeSessionId": .string("fake-root")]
    fields["thinkingLevel"] = level
    let row = try #require(DaemonSessionInfo(value: .object(fields)))
    let tree = try #require(SubagentForest.build(rows: [row]).trees["fake-root"])
    #expect(tree.thinkingLevel == nil)
}

@Test func demoDaemonListRowsCarryTreeFields() async throws {
    let server = try DemoDaemonServer(
        sessions: [
            DemoSession(
                activeSessionId: "fake-root-1", sessionName: "bot-alpha",
                status: SessionStatus(modelName: "demo-root-model", thinkingLevel: "off")
            ),
            DemoSession(
                activeSessionId: "fake-sub-1",
                sessionName: "research-worker",
                rlmDepth: 1,
                status: SessionStatus(modelName: "demo-child-model", thinkingLevel: "high"),
                parentSessionPath: "/tmp/pf-demo-sessions/fake-root-1.jsonl",
                rlmChildId: "sub-1",
                createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                taskState: "error"
            ),
            DemoSession(
                activeSessionId: "fake-grand-1", sessionName: "notes-worker", rlmDepth: 2, online: false,
                status: SessionStatus(thinkingLevel: "xhigh"),
                parentSessionPath: "/tmp/pf-demo-sessions/fake-sub-1.jsonl"
            ),
        ]
    )
    defer { server.stop() }
    let lister = DaemonSessionLister(socketPath: server.socketPath)
    let rows = try await lister.listSessions()
    let sub = rows.first { $0.activeSessionId == "fake-sub-1" }
    #expect(sub?.parentSessionPath == "/tmp/pf-demo-sessions/fake-root-1.jsonl")
    #expect(sub?.rlmChildId == "sub-1")
    #expect(sub?.rlmDepth == 1)
    #expect(sub?.createdAt != nil)
    #expect(sub?.taskState == "error")

    // The fake socket rows link into a tree.
    let forest = SubagentForest.build(rows: rows)
    let root = try #require(forest.trees["fake-root-1"])
    let child = try #require(root.childNodes.first)
    let grandchild = try #require(child.childNodes.first)
    #expect(root.thinkingLevel == .off)
    #expect(child.outcome == .error)
    #expect(child.workerLoaded)
    #expect(child.modelName == "demo-child-model")
    #expect(child.thinkingLevel == .high)
    #expect(!grandchild.workerLoaded)
    #expect(grandchild.modelName == nil)
    #expect(grandchild.thinkingLevel == .xhigh)
}

@Test func demoFixturesIncludeAFakeSubagentTree() {
    let sessions = DemoFixtures.defaultSessions()
    let forest = SubagentForest.build(rows: sessions.map { info($0) })
    let alpha = forest.trees["fake-session-alpha"]
    #expect(alpha?.childNodes.count == 3)
    // Running child with a finished grandchild, a finished child and a failed one.
    #expect(alpha?.runningDescendants.count == 1)
    let research = alpha?.childNodes.first { $0.id == "fake-sub-research" }
    let notes = research?.childNodes.first
    #expect(research?.thinkingLevel == .high)
    #expect(notes?.id == "fake-sub-notes")
    #expect(notes?.durationDisplay(at: .distantFuture)?.text == "23h 59m 59s")
    #expect(alpha?.finishedDescendants.count == 2)
    #expect(alpha?.errorDescendants.count == 1)
}

@Test func demoFixturesSubagentTreeSupportsKeyboardNavigation() throws {
    let sessions = DemoFixtures.defaultSessions()
    let forest = SubagentForest.build(rows: sessions.map { info($0) })
    let alpha = try #require(forest.trees["fake-session-alpha"])

    var expandedFolds: Set<String> = []
    let collapsed = SubagentTreeLayout.rows(tree: alpha, expandedFolds: expandedFolds, selectedNodeID: nil)
    // Root -> running child -> its quiet fold -> error child -> root's quiet fold.
    let foldRow = try #require(collapsed.first(where: { $0.node == nil }))
    var cursor = SubagentTreeNavigation.resolvedCursor(
        currentRowID: nil,
        selectedNodeID: alpha.id,
        in: collapsed
    )
    #expect(cursor == "node:\(alpha.id)")

    // Walk down until we land on the first fold, then activate it.
    while cursor != foldRow.id {
        let next = SubagentTreeNavigation.move(
            from: cursor,
            delta: 1,
            selectedNodeID: alpha.id,
            in: collapsed
        )
        if next == cursor { break }
        cursor = next
    }
    #expect(cursor == foldRow.id)
    let activation = SubagentTreeNavigation.activate(
        currentRowID: cursor,
        selectedNodeID: alpha.id,
        in: collapsed
    )
    guard case let .toggleFold(parentID) = activation else {
        Issue.record("Expected toggleFold activation on demo fold row")
        return
    }
    expandedFolds.insert(parentID)

    let expanded = SubagentTreeLayout.rows(tree: alpha, expandedFolds: expandedFolds, selectedNodeID: nil)
    #expect(expanded.count > collapsed.count)
    // Moving down from the fold header lands on the newly revealed quiet child directly below it.
    let revealed = SubagentTreeNavigation.move(
        from: cursor,
        delta: 1,
        selectedNodeID: alpha.id,
        in: expanded
    )
    let selectAction = SubagentTreeNavigation.activate(
        currentRowID: revealed,
        selectedNodeID: alpha.id,
        in: expanded
    )
    if case let .selectNode(nodeID) = selectAction {
        #expect(nodeID != alpha.id)
    } else {
        Issue.record("Expected selectNode activation on revealed demo child")
    }
}

/// The `list` row a `DemoSession` serves, decoded the way production does.
private func info(_ session: DemoSession) -> DaemonSessionInfo {
    var row: [String: JSONValue] = [
        "activeSessionId": .string(session.activeSessionId),
        "sessionId": .string(session.sessionId),
        "sessionName": .string(session.sessionName),
        "lifecycle": .string(session.lifecycle),
        "activity": .string(session.activity),
        "lastActivityAt": .string(ISO8601DateFormatter().string(from: session.lastActivityAt)),
        "rlmDepth": .int(Int64(session.rlmDepth)),
        "sessionFile": .string(session.sessionFile),
    ]
    if session.online {
        row["workerState"] = .string("running")
    }
    if let parent = session.parentSessionPath {
        row["parentSessionPath"] = .string(parent)
    }
    if let childId = session.rlmChildId {
        row["rlmChildId"] = .string(childId)
    }
    if let created = session.createdAt {
        row["created"] = .string(ISO8601DateFormatter().string(from: created))
    }
    if let taskState = session.taskState {
        row["taskState"] = .string(taskState)
    }
    if let model = session.status?.modelName {
        row["model"] = .object(["id": .string(session.status?.modelId ?? model), "name": .string(model)])
    }
    if let level = session.status?.thinkingLevel {
        row["thinkingLevel"] = .string(level)
    }
    return DaemonSessionInfo(value: .object(row))!
}

// MARK: - Status line item

@Test func statusLineSubagentsItemFollowsTheTreeReadout() {
    let status = SessionStatus(modelName: "opus-5.5", thinkingLevel: "off", hasRunningSubagents: true)
    // With a tree readout: the running count, even while offline.
    let info = SubagentLineInfo(
        runningCount: 1, runningNames: ["run-worker"], idleNames: ["notes-worker"], hasUnopenedFailure: false
    )
    #expect(
        StatusLineFormat.line(status, subagents: info, isOnline: true)
            == "opus-5.5 · thinking off · ⑂ 1"
    )
    #expect(
        StatusLineFormat.line(status, subagents: info, isOnline: false)
            == "opus-5.5 · ⑂ 1"
    )
    // Zero live: the item stays, dim, when the root ever had children.
    let empty = SubagentLineInfo(runningCount: 0, runningNames: [], idleNames: [], hasUnopenedFailure: false)
    #expect(
        StatusLineFormat.line(status, subagents: empty, isOnline: true)
            == "opus-5.5 · thinking off · ⑂ 0"
    )
    // Without a readout the legacy label remains (rows without a tree).
    #expect(
        StatusLineFormat.line(status, isOnline: true)
            == "opus-5.5 · thinking off · ⑂ subagents"
    )
    // No readout and no running subagents: no item.
    let quiet = SessionStatus(modelName: "opus-5.5")
    #expect(StatusLineFormat.line(quiet, isOnline: true) == "opus-5.5")
}

// MARK: - State persistence

@Test func subagentSeenFailedChildrenPersistsInStateJSON() throws {
    let dir = makeTempDir("pf-tree-state")
    let url = dir.appendingPathComponent("state.json")
    let store = StateStore(url: url)
    var state = AppState()
    state.subagentSeenFailedChildren["bot-alpha"] = ["sub-err", "sub-other"]
    try store.save(state)

    let loaded = store.load()
    #expect(loaded.subagentSeenFailedChildren["bot-alpha"] == ["sub-err", "sub-other"])
    // Older state files without the field load with an empty map; a legacy
    // `subagentPanelOpenedAt` timestamp file (issue #50) is dropped once.
    try Data(#"{"version": 1}"#.utf8).write(to: url)
    #expect(store.load().subagentSeenFailedChildren.isEmpty)
    let legacy = #"{"version": 2, "subagentPanelOpenedAt": {"bot-alpha": 500000000}"#
    try Data((legacy + "}").utf8).write(to: url)
    #expect(store.load().subagentSeenFailedChildren.isEmpty)
}

@Test func botRenameCarriesTheSeenFailedChildren() {
    // N4: the seen set is keyed by bot name, so a roster rename moves it to
    // the new name (issue #473) — a renamed bot keeps its cleared dots.
    var state = AppState()
    state.subagentSeenFailedChildren["bot-old"] = ["sub-err"]
    state.applyRenames([Rename(from: "bot-old", to: "bot-new")])
    #expect(state.subagentSeenFailedChildren["bot-new"] == ["sub-err"])
    #expect(state.subagentSeenFailedChildren["bot-old"] == nil)
}

// MARK: - View model glue

private final class FakeTreeLister: SessionLister, @unchecked Sendable {
    let sessions: [DaemonSessionInfo]
    init(sessions: [DaemonSessionInfo]) {
        self.sessions = sessions
    }
    func listSessions() async throws -> [DaemonSessionInfo] { sessions }
}

@Test @MainActor func panelOpenClearsTheRedDotAndPersistsTheSeenIDs() async throws {
    let dir = makeTempDir("pf-vm-panel")
    let fleetFile = writeFleetJSON(
        dir,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "root-1", "status": "active"}
            """#
    )
    let rows = [
        rootRow(id: "root-1", name: "bot-alpha", online: false, created: date(0)),
        childRow(
            id: "sub-err",
            name: "cleanup-worker",
            parentFile: "/tmp/pf-tree/root-1.jsonl",
            depth: 1,
            created: date(10),
            lastActivity: date(110),
            taskState: "error"
        ),
    ]
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: FakeTreeLister(sessions: rows)),
        attacher: FakeOfflineAttacher()
    )
    await vm.refreshNow()
    vm.select("bot-alpha")

    // The failure is unseen: red dot on the row, red status-line readout.
    // The inspector starts open at launch (issue #274), but the flag alone
    // does not clear the dot.
    #expect(vm.hasUnopenedSubagentFailure("bot-alpha"))
    #expect(vm.selectedSubagentLineInfo?.hasUnopenedFailure == true)
    #expect(vm.selectedSubagentLineInfo?.runningCount == 0)
    #expect(vm.isSubagentPanelVisible == true)

    // Flipping the flag alone does not clear the dot: a window narrower than
    // the panel's minimum width never shows the panel (issue #61).
    vm.setSubagentPanelVisible(false)
    #expect(vm.isSubagentPanelVisible == false)
    vm.setSubagentPanelVisible(true)
    #expect(vm.isSubagentPanelVisible == true)
    #expect(vm.hasUnopenedSubagentFailure("bot-alpha"))
    #expect(StateStore(url: dir.appendingPathComponent("state.json")).load().subagentSeenFailedChildren["bot-alpha"] == nil)

    // The panel appearing on screen (its `onAppear`) clears the dot and
    // persists the seen ids of the root's failed descendants.
    vm.markSubagentPanelOpened()
    #expect(vm.hasUnopenedSubagentFailure("bot-alpha") == false)
    #expect(vm.selectedSubagentLineInfo?.hasUnopenedFailure == false)

    // The seen ids survived the store round-trip.
    let saved = StateStore(url: dir.appendingPathComponent("state.json")).load()
    #expect(saved.subagentSeenFailedChildren["bot-alpha"] == ["sub-err"])

    // Toggling hides the panel again without touching the red dot.
    vm.toggleSubagentPanel()
    #expect(vm.isSubagentPanelVisible == false)
    #expect(vm.hasUnopenedSubagentFailure("bot-alpha") == false)
    vm.stop()
}

@Test @MainActor func inspectorStartsOpenAtLaunchAndACloseLastsOnlyForTheRun() async throws {
    let dir = makeTempDir("pf-vm-launch-open")
    let fleetFile = writeFleetJSON(
        dir,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "root-1", "status": "active"}
            """#
    )
    let storeURL = dir.appendingPathComponent("state.json")

    // A fresh view model (app launch) starts with the inspector open
    // (issue #274), in whatever placement the window size dictates.
    let vm = FleetViewModel(
        store: StateStore(url: storeURL),
        rosterService: RosterService(fleetFile: fleetFile, lister: FakeTreeLister(sessions: [])),
        attacher: FakeOfflineAttacher()
    )
    #expect(vm.isSubagentPanelVisible == true)
    #expect(vm.rightInspectorTab == .subagents)

    // Closing hides it for the current run only.
    vm.setSubagentPanelVisible(false)
    #expect(vm.isSubagentPanelVisible == false)

    // Visibility is not persisted: a second fresh view model over the same
    // state file starts open again, and the store gained no visibility key.
    let reopened = FleetViewModel(
        store: StateStore(url: storeURL),
        rosterService: RosterService(fleetFile: fleetFile, lister: FakeTreeLister(sessions: [])),
        attacher: FakeOfflineAttacher()
    )
    #expect(reopened.isSubagentPanelVisible == true)
    vm.stop()
    reopened.stop()
}

@Test @MainActor func treeSelectionResetsWhenTheRootChanges() async throws {
    let dir = makeTempDir("pf-vm-selection")
    let fleetFile = writeFleetJSON(
        dir,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "root-1", "status": "active"},
            {"name": "bot-beta", "sessionId": "root-2", "status": "active"}
            """#
    )
    let rows = [
        rootRow(id: "root-1", name: "bot-alpha", created: date(0)),
        childRow(id: "sub-1", parentFile: "/tmp/pf-tree/root-1.jsonl", depth: 1, created: date(10)),
        rootRow(id: "root-2", name: "bot-beta", created: date(0)),
    ]
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: FakeTreeLister(sessions: rows)),
        attacher: FakeOfflineAttacher()
    )
    await vm.refreshNow()
    vm.select("bot-alpha")

    // Default selection: the root.
    #expect(vm.selectedSubagentNode?.id == "root-1")
    #expect(vm.selectedSubagentTree?.childNodes.count == 1)

    // Select the child, then switch roots: the tree selection resets.
    vm.selectSubagentNode("sub-1")
    #expect(vm.selectedSubagentNode?.id == "sub-1")
    vm.select("bot-beta")
    #expect(vm.selectedSubagentNode?.id == "root-2")
    #expect(vm.selectedSubagentTree?.hasDescendants == false)
    // A root without children: "No subagents" (nil readout for the status line).
    #expect(vm.selectedSubagentLineInfo == nil)
    vm.stop()
}

// MARK: - Keyboard cursor navigation (requirements/ui/inspector/subagent-tree.md)

@Test func subagentTreeNavigationMovesCursorAndActivatesNodesAndFolds() {
    let root = SubagentNode(
        id: "root",
        name: "bot-alpha",
        depth: 0,
        outcome: .running,
        workerLoaded: true,
        childNodes: [
            SubagentNode(id: "run-1", name: "worker-run", depth: 1, outcome: .running, workerLoaded: true),
            SubagentNode(id: "done-1", name: "worker-done", depth: 1, outcome: .done, workerLoaded: false),
        ]
    )
    let collapsedRows = SubagentTreeLayout.rows(
        tree: root,
        expandedFolds: [],
        selectedNodeID: nil
    )
    #expect(collapsedRows.map(\.id) == ["node:root", "node:run-1", "fold:root"])

    // Initial cursor resolves to the selected node (root), moves down to run-1, then fold:root, and clamps.
    let c0 = SubagentTreeNavigation.resolvedCursor(currentRowID: nil, selectedNodeID: "root", in: collapsedRows)
    #expect(c0 == "node:root")
    let c1 = SubagentTreeNavigation.move(from: c0, delta: 1, selectedNodeID: "root", in: collapsedRows)
    #expect(c1 == "node:run-1")
    #expect(SubagentTreeNavigation.activate(currentRowID: c1, selectedNodeID: "root", in: collapsedRows) == .selectNode("run-1"))

    let c2 = SubagentTreeNavigation.move(from: c1, delta: 1, selectedNodeID: "root", in: collapsedRows)
    #expect(c2 == "fold:root")
    #expect(SubagentTreeNavigation.activate(currentRowID: c2, selectedNodeID: "root", in: collapsedRows) == .toggleFold("root"))

    // Clamping at bottom and top.
    #expect(SubagentTreeNavigation.move(from: c2, delta: 1, selectedNodeID: "root", in: collapsedRows) == "fold:root")
    #expect(SubagentTreeNavigation.move(from: "node:root", delta: -1, selectedNodeID: "root", in: collapsedRows) == "node:root")

    // Expanding the fold exposes done-1 directly below the fold header; collapsing it while cursor was on done-1 falls back to selected node.
    let expandedRows = SubagentTreeLayout.rows(
        tree: root,
        expandedFolds: ["root"],
        selectedNodeID: "run-1"
    )
    #expect(expandedRows.map(\.id) == ["node:root", "node:run-1", "fold:root", "node:done-1"])
    #expect(
        SubagentTreeNavigation.resolvedCursor(currentRowID: "node:done-1", selectedNodeID: "run-1", in: collapsedRows)
            == "node:run-1"
    )
    // Switching to another root whose rows contain neither previous cursor nor selection falls back to the first row.
    #expect(
        SubagentTreeNavigation.resolvedCursor(currentRowID: "node:stale", selectedNodeID: "other-stale", in: collapsedRows)
            == "node:root"
    )
    #expect(SubagentTreeNavigation.move(from: nil, delta: 1, selectedNodeID: nil, in: []) == nil)
    #expect(SubagentTreeNavigation.activate(currentRowID: nil, selectedNodeID: nil, in: []) == nil)
}

@Test func navigationWalksNestedFoldsAndSelectedRequiredAncestorsInOrder() {
    let tree = layoutNode("root", .idle, depth: 0, children: [
        layoutNode("ancestor", .idle, created: 10, depth: 1, children: [
            layoutNode("selected-leaf", .done, created: 20, depth: 2),
            layoutNode("sibling-done", .done, created: 30, depth: 2),
        ]),
        layoutNode("quiet-branch", .idle, created: 40, depth: 1, children: [
            layoutNode("nested-done", .cancelled, created: 50, depth: 2),
        ]),
    ])
    // With selected-leaf selected, ancestor is required (visible before root's fold),
    // ancestor's fold counts only sibling-done (1 finished), and root's fold counts only quiet-branch (1 idle).
    let rows = SubagentTreeLayout.rows(
        tree: tree,
        expandedFolds: ["ancestor", "root", "quiet-branch"],
        selectedNodeID: "selected-leaf"
    )
    #expect(rows.map(\.id) == [
        "node:root",
        "node:ancestor",
        "node:selected-leaf",
        "fold:ancestor",
        "node:sibling-done",
        "fold:root",
        "node:quiet-branch",
        "fold:quiet-branch",
        "node:nested-done",
    ])
    #expect(rows[3].foldLabel == "1 finished")
    #expect(rows[5].foldLabel == "1 idle")
    #expect(rows[7].foldLabel == "1 finished")

    // Stepping down from root traverses every visible node and fold in exact order.
    var visited: [String] = []
    var cursor = SubagentTreeNavigation.resolvedCursor(currentRowID: nil, selectedNodeID: "root", in: rows)
    while let current = cursor {
        visited.append(current)
        let next = SubagentTreeNavigation.move(from: current, delta: 1, selectedNodeID: "root", in: rows)
        if next == current { break }
        cursor = next
    }
    #expect(visited == rows.map(\.id))
}

// MARK: - Status explanations and duration semantics (issue #244)

@Test func statusCopyExplainsIdleAndDoneWithoutImplyingSuccess() {
    #expect(SubagentOutcome.idle.statusAccessibilityLabel.localizedCaseInsensitiveContains("loaded"))
    #expect(SubagentOutcome.idle.statusAccessibilityLabel.localizedCaseInsensitiveContains("not working"))
    #expect(SubagentOutcome.idle.statusDescription.localizedCaseInsensitiveContains("not finished"))

    #expect(SubagentOutcome.done.statusAccessibilityLabel.localizedCaseInsensitiveContains("worker gone"))
    #expect(SubagentOutcome.done.statusDescription.localizedCaseInsensitiveContains("not proof"))

    #expect(SubagentOutcome.running.statusTitle == "Running")
    #expect(SubagentOutcome.cancelled.statusTitle == "Cancelled")
    #expect(SubagentOutcome.error.statusTitle == "Failed")
}

@Test func liveRunningIdleAndRootDurationsUseElapsedSinceCreationIgnoringStaleLastActivity() throws {
    let created = date(0)
    let staleActivity = date(30)
    let t1 = date(3_909) // 1h 05m 09s
    let t2 = date(3_910) // 1h 05m 10s

    let running = SubagentNode(
        id: "run-1", name: "run", depth: 1, outcome: .running, workerLoaded: true,
        createdAt: created, lastActivityAt: staleActivity
    )
    let idle = SubagentNode(
        id: "idle-1", name: "idle", depth: 1, outcome: .idle, workerLoaded: true,
        createdAt: created, lastActivityAt: staleActivity
    )
    let liveRoot = SubagentNode(
        id: "root-1", name: "root", depth: 0, outcome: .idle, workerLoaded: true,
        createdAt: created, lastActivityAt: staleActivity
    )

    for node in [running, idle, liveRoot] {
        #expect(node.hasLiveDuration)
        let d1 = try #require(node.durationDisplay(at: t1))
        let d2 = try #require(node.durationDisplay(at: t2))
        #expect(d1.kind == .liveElapsedSinceCreation)
        #expect(d1.isLive)
        #expect(d1.text == "1h 05m 09s")
        #expect(d2.text == "1h 05m 10s")
        #expect(node.durationDisplay(at: date(86_399))?.text == "23h 59m 59s")
        let day = try #require(node.durationDisplay(at: date(86_400)))
        #expect(day.text == "1d 0h")
        #expect(day.accessibilityLabel == d1.accessibilityLabel)
        #expect(d1.helpText.localizedCaseInsensitiveContains("creation"))
        #expect(d1.helpText.localizedCaseInsensitiveContains("not work time"))
        // Clock skew (now before createdAt) clamps at zero.
        let skewed = try #require(node.durationDisplay(at: date(-50)))
        #expect(skewed.seconds == 0)
        #expect(skewed.text == "0s")
    }
}

@Test func terminalDurationsFreezeCreationToLastActivityAndOmitMissingDates() throws {
    let created = date(100)
    let lastActivity = date(100 + 53 * 3_600 + 125)
    let later = date(72 * 3_600)

    let done = SubagentNode(
        id: "done-1", name: "done", depth: 1, outcome: .done, workerLoaded: false,
        createdAt: created, lastActivityAt: lastActivity
    )
    let cancelled = SubagentNode(
        id: "cancel-1", name: "cancelled", depth: 1, outcome: .cancelled, workerLoaded: false,
        createdAt: created, lastActivityAt: lastActivity
    )
    // Error outcome is terminal even if workerLoaded is still true.
    let failedLoaded = SubagentNode(
        id: "err-1", name: "failed", depth: 1, outcome: .error, workerLoaded: true,
        createdAt: created, lastActivityAt: lastActivity
    )

    for node in [done, cancelled, failedLoaded] {
        #expect(!node.hasLiveDuration)
        let d1 = try #require(node.durationDisplay(at: lastActivity))
        let d2 = try #require(node.durationDisplay(at: later))
        #expect(d1.kind == .terminalCreationToLastActivity)
        #expect(!d1.isLive)
        #expect(d1.text == "2d 5h")
        #expect(d2 == d1)
        #expect(d1.helpText.localizedCaseInsensitiveContains("approximate"))
        #expect(d1.helpText.localizedCaseInsensitiveContains("last activity"))
    }

    // Missing lastActivityAt on a terminal node -> nil (never falls back to now).
    let terminalNoLast = SubagentNode(
        id: "done-nolast", name: "done-nolast", depth: 1, outcome: .done, workerLoaded: false,
        createdAt: created, lastActivityAt: nil
    )
    #expect(!terminalNoLast.hasLiveDuration)
    #expect(terminalNoLast.durationDisplay(at: later) == nil)
    #expect(terminalNoLast.duration(at: later) == nil)

    // Missing createdAt on live or terminal node -> nil.
    let unknownCreatedLive = SubagentNode(
        id: "live-nocreate", name: "live-nocreate", depth: 1, outcome: .running, workerLoaded: true,
        createdAt: nil, lastActivityAt: lastActivity
    )
    let unknownCreatedDone = SubagentNode(
        id: "done-nocreate", name: "done-nocreate", depth: 1, outcome: .done, workerLoaded: false,
        createdAt: nil, lastActivityAt: lastActivity
    )
    #expect(!unknownCreatedLive.hasLiveDuration)
    #expect(unknownCreatedLive.durationDisplay(at: later) == nil)
    #expect(unknownCreatedDone.durationDisplay(at: later) == nil)

    // Clock skew (lastActivityAt before createdAt) clamps at zero.
    let skewedTerminal = SubagentNode(
        id: "done-skew", name: "done-skew", depth: 1, outcome: .done, workerLoaded: false,
        createdAt: date(200), lastActivityAt: date(150)
    )
    #expect(skewedTerminal.durationDisplay(at: later)?.text == "0s")
}

/// An attacher that never attaches (offline roots in these tests).
private struct FakeOfflineAttacher: SessionAttacher {
    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        throw DaemonClient.ClientError.daemonRefusal("attach", "offline in test")
    }
}
