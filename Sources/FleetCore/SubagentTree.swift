/// The subagent tree panel's model (issue #50, requirements/system/subagents.md):
/// trees built from daemon roster rows only, node status on two axes
/// (outcome and worker), the folded row layout the panel renders, and the
/// red-dot attention rule. No session files are read, so the tree works
/// while the root and its children are offline.
///
/// Linking follows the daemon's roster vocabulary (docs/daemon-protocol.md):
/// a child row's `parentSessionPath` names the parent row's `sessionFile`,
/// and a spawn-consistent child sits exactly one `rlmDepth` below its
/// parent. Rows whose parent path matches no roster row (the parent was
/// deleted, or the rows come from different daemons) are orphans and stay
/// out of every tree.
import Foundation

/// The outcome axis of one tree node (issue #50). The worker axis is
/// `SubagentNode.workerLoaded`.
public enum SubagentOutcome: Equatable, Sendable {
    /// A live worker is running a turn or a shell command.
    case running
    /// A live worker is parked between turns.
    case idle
    /// The worker is gone and nothing says it failed: a finished subagent.
    case done
    /// The daemon reported the task cancelled (`taskState` "cancelled").
    case cancelled
    /// The daemon reported a failure (`taskState` "error" or
    /// `statusLabel` "failed"): always visible, drawn red.
    case error

    fileprivate var isQuiet: Bool { self != .running && self != .error }

    public var statusTitle: String {
        switch self {
        case .running: return "Running"
        case .idle: return "Idle"
        case .done: return "Done"
        case .cancelled: return "Cancelled"
        case .error: return "Failed"
        }
    }

    public var statusAccessibilityLabel: String {
        switch self {
        case .running: return "Running"
        case .idle: return "Idle, loaded and currently not working"
        case .done: return "Done, worker gone with no failure or cancellation reported"
        case .cancelled: return "Cancelled"
        case .error: return "Failed"
        }
    }

    public var statusDescription: String {
        switch self {
        case .running:
            return "Running — live worker currently executing a turn, tool, or shell command."
        case .idle:
            return "Idle — loaded and currently not working (not finished)."
        case .done:
            return "Done — worker is gone with no failure or cancellation reported; not proof of task success."
        case .cancelled:
            return "Cancelled — task was stopped before finishing."
        case .error:
            return "Failed — daemon reported an error or failure."
        }
    }
}

/// Which endpoints a subagent duration measures (issue #244, requirements/system/subagents.md).
public enum SubagentDurationKind: Equatable, Sendable {
    /// Live worker (running or idle): `now - createdAt`, ticks every second.
    case liveElapsedSinceCreation
    /// Terminal worker (done, cancelled, or failed): static `lastActivityAt - createdAt`.
    case terminalCreationToLastActivity
}

/// Resolved duration display for a subagent tree row or child header (issue #244, requirements/system/subagents.md).
public struct SubagentDurationDisplay: Equatable, Sendable {
    public let seconds: TimeInterval
    public let kind: SubagentDurationKind

    public init(seconds: TimeInterval, kind: SubagentDurationKind) {
        self.seconds = max(0, seconds)
        self.kind = kind
    }

    public var isLive: Bool { kind == .liveElapsedSinceCreation }

    public var text: String { SubagentDurationFormat.format(seconds) }

    public var helpText: String {
        switch kind {
        case .liveElapsedSinceCreation:
            return "Elapsed since session creation (not work time)."
        case .terminalCreationToLastActivity:
            return "Approximate time from creation to last activity (not completion time or work duration)."
        }
    }

    public var accessibilityLabel: String {
        switch kind {
        case .liveElapsedSinceCreation:
            return "Elapsed since session creation, not work time"
        case .terminalCreationToLastActivity:
            return "Approximate time from creation to last activity, not completion time or work duration"
        }
    }
}

/// One node of a root session's subagent tree (issue #50): the root itself
/// at `depth` 0, its children at 1, grandchildren at 2, and so on.
///
/// Issue #51 adds the child-view fields: the task prompt text and the
/// child id, both from the roster row only (no session files are read), so
/// the summary page of an unloaded child works while everything is offline.
public struct SubagentNode: Equatable, Identifiable, Sendable {
    /// The daemon row's key (`activeSessionId`, falling back to
    /// `sessionId`); stable within one roster snapshot.
    public let id: String
    /// The row's display name: `sessionName`, the first characters of the
    /// first message when unnamed, else the id.
    public let name: String
    /// 0 for the root, 1 for a child, 2 for a grandchild (structural depth
    /// from the parent-path linkage).
    public let depth: Int
    /// The outcome axis (see `SubagentOutcome`).
    public let outcome: SubagentOutcome
    /// Whether the row has a live worker that can serve its transcript.
    public let workerLoaded: Bool
    /// The short model name from the row's status fields, if any.
    public let modelName: String?
    /// The supported thinking level reported by this row, if any.
    public let thinkingLevel: ThinkingLevel?
    public let workingDirectory: String?
    /// The subagent task prompt: the roster row's `firstMessage` (issue #51;
    /// the spawn task as the daemon reports it). `nil` on rows without one.
    public let taskText: String?
    /// The child id within its parent (`rlmChildId`); unique per parent,
    /// never a daemon-wide key. Answer previews are keyed by the parent's
    /// durable session id plus this child id (issue #323).
    public let rlmChildId: String?
    /// A final-answer preview straight from the roster row, when a daemon
    /// reports one (`answerPreview` / `lastAssistantTextPreview`). The
    /// installed daemon does not send these on `list` rows, so this is
    /// usually `nil` and the preview comes from the notice data instead.
    public let answerPreview: String?
    /// Spawn time (`created`); the stable tree order.
    public let createdAt: Date?
    /// Last activity; used as the approximate static endpoint for terminal
    /// nodes when both dates exist. Live nodes always measure `now - createdAt`.
    public let lastActivityAt: Date?
    /// Children in spawn order.
    public let childNodes: [SubagentNode]

    public init(
        id: String,
        name: String,
        depth: Int,
        outcome: SubagentOutcome,
        workerLoaded: Bool,
        modelName: String? = nil,
        thinkingLevel: ThinkingLevel? = nil,
        workingDirectory: String? = nil,
        taskText: String? = nil,
        rlmChildId: String? = nil,
        answerPreview: String? = nil,
        createdAt: Date? = nil,
        lastActivityAt: Date? = nil,
        childNodes: [SubagentNode] = []
    ) {
        self.id = id
        self.name = name
        self.depth = depth
        self.outcome = outcome
        self.workerLoaded = workerLoaded
        self.modelName = modelName
        self.thinkingLevel = thinkingLevel
        self.workingDirectory = workingDirectory
        self.taskText = taskText
        self.rlmChildId = rlmChildId
        self.answerPreview = answerPreview
        self.createdAt = createdAt
        self.lastActivityAt = lastActivityAt
        self.childNodes = childNodes
    }

    /// The path from this node down to the node with `id`, root first,
    /// including both ends; `nil` when `id` is not in this subtree
    /// (issue #51: the breadcrumb).
    public func path(to id: String) -> [SubagentNode]? {
        if self.id == id { return [self] }
        for child in childNodes {
            if let childPath = child.path(to: id) {
                return [self] + childPath
            }
        }
        return nil
    }

    /// Whether this node's duration ticks live (`now - createdAt`).
    public var hasLiveDuration: Bool {
        workerLoaded && (outcome == .running || outcome == .idle) && createdAt != nil
    }

    /// The node's duration display at `now` (issues #50, #244):
    /// - Live non-terminal workers (running or idle): `now - createdAt`,
    ///   clamped at zero; ignores stale `lastActivityAt`.
    /// - Terminal workers: static `lastActivityAt - createdAt` only when both
    ///   dates exist, clamped at zero; never falls back to `now`.
    /// - Missing required dates: `nil`.
    public func durationDisplay(at now: Date) -> SubagentDurationDisplay? {
        guard let createdAt else { return nil }
        if workerLoaded && (outcome == .running || outcome == .idle) {
            return SubagentDurationDisplay(
                seconds: max(0, now.timeIntervalSince(createdAt)),
                kind: .liveElapsedSinceCreation
            )
        }
        guard let lastActivityAt else { return nil }
        return SubagentDurationDisplay(
            seconds: max(0, lastActivityAt.timeIntervalSince(createdAt)),
            kind: .terminalCreationToLastActivity
        )
    }

    /// The node's duration in seconds at `now` (issues #50, #244).
    public func duration(at now: Date) -> TimeInterval? {
        durationDisplay(at: now)?.seconds
    }

    /// Whether this node has any descendant below it.
    public var hasDescendants: Bool { !childNodes.isEmpty }

    /// All nodes below this one, depth-first, in tree order.
    public var descendants: [SubagentNode] {
        childNodes.flatMap { [$0] + $0.descendants }
    }

    /// The live descendants of this node, excluding the node itself.
    public var liveDescendants: [SubagentNode] {
        descendants.filter { $0.outcome == .running || $0.outcome == .idle }
    }

    /// The actively running descendants, excluding the node itself.
    public var runningDescendants: [SubagentNode] {
        descendants.filter { $0.outcome == .running }
    }

    /// The idle descendants, excluding the node itself.
    public var idleDescendants: [SubagentNode] {
        descendants.filter { $0.outcome == .idle }
    }

    /// The finished (done or cancelled) descendants, excluding the node
    /// itself.
    public var finishedDescendants: [SubagentNode] {
        descendants.filter { $0.outcome == .done || $0.outcome == .cancelled }
    }

    /// The error descendants, excluding the node itself; always visible and
    /// red in the panel (issue #50).
    public var errorDescendants: [SubagentNode] {
        descendants.filter { $0.outcome == .error }
    }

    /// When the latest failure among the error descendants happened (their
    /// last activity). Informational only: the red dot itself is keyed by
    /// failure identity, not timestamps (issue #473).
    public var latestFailureAt: Date? {
        errorDescendants.compactMap(\.lastActivityAt).max()
    }
}

/// Every root's tree in one roster snapshot (issue #50), built in a single
/// pass over the daemon rows; a sidebar row finds its tree by any of its
/// session identities.
public struct SubagentForest: Sendable {
    /// Trees keyed by every identity their root row answers to: its
    /// `activeSessionId`, `sessionId` and `sessionFile`.
    public let trees: [String: SubagentNode]

    public init(trees: [String: SubagentNode] = [:]) {
        self.trees = trees
    }

    public static let empty = SubagentForest()

    /// The identity a root can be looked up by (issue #50): a sidebar row
    /// carries its durable id, its live id while online, and its saved
    /// session file path.
    public struct RootIdentity: Equatable, Sendable {
        public let activeSessionId: String?
        public let sessionId: String?
        public let sessionFile: String?

        public init(activeSessionId: String?, sessionId: String?, sessionFile: String?) {
            self.activeSessionId = activeSessionId
            self.sessionId = sessionId
            self.sessionFile = sessionFile
        }

        /// The identity of a sidebar row.
        public init(entry: SidebarEntry) {
            self.init(
                activeSessionId: entry.activeSessionId,
                sessionId: entry.sessionId,
                sessionFile: entry.savedSessionPath
            )
        }

        var lookupKeys: [String] {
            [activeSessionId, sessionId, sessionFile].compactMap { $0 }
        }
    }

    /// The tree of the root matching `identity`, or `nil` when the roster
    /// has no such root row.
    public func tree(matching identity: RootIdentity) -> SubagentNode? {
        for key in identity.lookupKeys {
            if let tree = trees[key] { return tree }
        }
        return nil
    }

    /// Build every root's tree from the daemon rows (issue #50). Children
    /// link to the row whose `sessionFile` their `parentSessionPath` names,
    /// exactly one `rlmDepth` below it; rows that link to nothing are
    /// orphans and are dropped. Children keep stable spawn order (`created`,
    /// then id).
    public static func build(rows: [DaemonSessionInfo]) -> SubagentForest {
        // Subagent candidates by parent file: only rows one level below
        // their parent count (a same-depth binding is a fork, a sibling).
        var childrenByParentFile: [String: [DaemonSessionInfo]] = [:]
        for row in rows where row.rlmDepth > 0 {
            guard let parentPath = row.parentSessionPath, !parentPath.isEmpty else { continue }
            childrenByParentFile[parentPath, default: []].append(row)
        }

        var trees: [String: SubagentNode] = [:]
        for root in rows where root.rlmDepth == 0 {
            let node = node(
                for: root,
                depth: 0,
                childrenByParentFile: childrenByParentFile,
                visited: []
            )
            for key in [root.activeSessionId, root.sessionId, root.sessionFile].compactMap({ $0 }) {
                if trees[key] == nil {
                    trees[key] = node
                }
            }
        }
        return SubagentForest(trees: trees)
    }

    /// One node plus its subtree; `visited` breaks pathological cycles.
    private static func node(
        for row: DaemonSessionInfo,
        depth: Int,
        childrenByParentFile: [String: [DaemonSessionInfo]],
        visited: Set<String>
    ) -> SubagentNode {
        let childRows = (row.sessionFile.flatMap { childrenByParentFile[$0] } ?? [])
            .filter { $0.rlmDepth == depth + 1 && !visited.contains($0.activeSessionId) }
            .sorted(by: spawnOrder)
        var nextVisited = visited
        nextVisited.insert(row.activeSessionId)
        let children = childRows.map { child in
            node(
                for: child,
                depth: depth + 1,
                childrenByParentFile: childrenByParentFile,
                visited: nextVisited
            )
        }
        return SubagentNode(
            id: row.activeSessionId,
            name: row.name
                ?? row.firstMessage.flatMap(SessionDisplayName.from(firstMessage:))
                ?? row.activeSessionId,
            depth: depth,
            outcome: outcome(of: row),
            workerLoaded: row.hasLiveWorker,
            modelName: row.status?.modelName,
            thinkingLevel: row.status?.thinkingLevel.flatMap(ThinkingLevel.init(rawValue:)),
            workingDirectory: row.workingDirectory,
            taskText: row.firstMessage,
            rlmChildId: row.rlmChildId,
            answerPreview: row.answerPreview,
            createdAt: row.createdAt,
            lastActivityAt: row.lastActivityAt,
            childNodes: children
        )
    }

    /// The stable spawn order: `created`, oldest first, ties by row id.
    private static func spawnOrder(_ a: DaemonSessionInfo, _ b: DaemonSessionInfo) -> Bool {
        switch (a.createdAt, b.createdAt) {
        case let (x?, y?):
            return x != y ? x < y : a.activeSessionId < b.activeSessionId
        case (nil, _?):
            return false
        case (_?, nil):
            return true
        default:
            return a.activeSessionId < b.activeSessionId
        }
    }

    /// The outcome axis of one row (issue #50): the daemon's failure marks
    /// win, then liveness and activity decide, and a subagent without a
    /// worker has finished.
    public static func outcome(of row: DaemonSessionInfo) -> SubagentOutcome {
        if row.taskState == "error" || row.statusLabel == "failed" {
            return .error
        }
        if row.taskState == "cancelled" {
            return .cancelled
        }
        if row.hasLiveWorker {
            let busy = row.activity == "working"
                || (row.status?.isRunningTools ?? false)
                || (row.status?.isStreaming ?? false)
                || (row.status?.isBashRunning ?? false)
            return busy ? .running : .idle
        }
        return .done
    }
}

/// The panel's visible rows: a tree node or one parent's inline disclosure header
/// controlling its direct quiet (idle/finished) children.
public enum SubagentTreeRow: Equatable, Identifiable, Sendable {
    case node(SubagentNode, depth: Int)
    case quietFold(
        parentID: String,
        parentName: String,
        depth: Int,
        idleCount: Int,
        finishedCount: Int,
        isExpanded: Bool
    )

    public var id: String {
        switch self {
        case let .node(node, _): return "node:\(node.id)"
        case let .quietFold(parentID, _, _, _, _, _): return "fold:\(parentID)"
        }
    }

    /// Visual indentation depth in the tree panel (rows revealed under an
    /// expanded disclosure header sit one level deeper than the header).
    public var depth: Int {
        switch self {
        case let .node(_, depth): return depth
        case let .quietFold(_, _, depth, _, _, _): return depth
        }
    }

    public var node: SubagentNode? {
        if case let .node(node, _) = self { return node }
        return nil
    }

    /// Stable inline disclosure label (no `+` prefix, unchanged on expand/collapse).
    public var foldLabel: String? {
        guard case let .quietFold(_, _, _, idleCount, finishedCount, _) = self else { return nil }
        if idleCount == 0 { return "\(finishedCount) finished" }
        if finishedCount == 0 { return "\(idleCount) idle" }
        return "\(idleCount) idle · \(finishedCount) finished"
    }

    /// Stable VoiceOver button label for a disclosure header.
    public var foldAccessibilityLabel: String? {
        guard case let .quietFold(_, parentName, _, _, _, _) = self,
            let label = foldLabel
        else { return nil }
        return "\(label), direct subagents of \(parentName)"
    }

    /// VoiceOver expanded/collapsed value for a disclosure header.
    public var foldAccessibilityValue: String? {
        guard case let .quietFold(_, _, _, _, _, isExpanded) = self else { return nil }
        return isExpanded ? "Expanded" : "Collapsed"
    }

    /// Contextual help tooltip explaining what the disclosure controls.
    public var foldHelp: String? {
        guard case let .quietFold(_, parentName, _, idleCount, finishedCount, _) = self else { return nil }
        if idleCount > 0 && finishedCount > 0 {
            return "Direct idle (loaded, currently not working) and finished (done or cancelled) subagents of \(parentName)."
        }
        if idleCount > 0 {
            return "Direct idle subagents of \(parentName) (loaded, currently not working)."
        }
        return "Direct finished subagents of \(parentName) (done or cancelled; worker gone, no failure reported)."
    }
}

public enum SubagentTreeLayout {
    /// Above this many quiet descendants the panel offers a filter.
    public static let filterThreshold = 20

    public static func showsFilter(in tree: SubagentNode) -> Bool {
        tree.descendants.lazy.filter { $0.outcome.isQuiet }.count > filterThreshold
    }

    /// The filter query applied to `tree`: empty whenever the panel hides the
    /// filter field so a stale query cannot hide quiet rows with no clear control.
    public static func activeFilter(_ filter: String, in tree: SubagentNode) -> String {
        showsFilter(in: tree) ? filter : ""
    }

    /// Running, failed and selected nodes stay visible along with their
    /// ancestors. A filter reveals matching quiet nodes and their ancestors.
    public static func rows(
        tree: SubagentNode,
        expandedFolds: Set<String>,
        selectedNodeID: String?,
        filter: String = ""
    ) -> [SubagentTreeRow] {
        let needle = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        var required: Set<String> = []
        var matches: Set<String> = []
        func collectVisibility(_ node: SubagentNode) {
            for child in node.childNodes { collectVisibility(child) }
            if !node.outcome.isQuiet || node.id == selectedNodeID
                || node.childNodes.contains(where: { required.contains($0.id) }) {
                required.insert(node.id)
            }
            if !needle.isEmpty && (node.name.localizedCaseInsensitiveContains(needle)
                || node.childNodes.contains(where: { matches.contains($0.id) })) {
                matches.insert(node.id)
            }
        }
        collectVisibility(tree)

        var rows: [SubagentTreeRow] = []
        func appendSubtree(_ node: SubagentNode, indentOffset: Int) {
            let rowDepth = node.depth + indentOffset
            rows.append(.node(node, depth: rowDepth))
            let visible = node.childNodes.filter { required.contains($0.id) }
            let quiet = node.childNodes.filter { !required.contains($0.id) }
            for child in visible where child.outcome == .running { appendSubtree(child, indentOffset: indentOffset) }
            for child in visible where child.outcome == .error { appendSubtree(child, indentOffset: indentOffset) }
            for child in visible where child.outcome.isQuiet { appendSubtree(child, indentOffset: indentOffset) }

            guard !quiet.isEmpty else { return }
            if needle.isEmpty {
                let isExpanded = expandedFolds.contains(node.id)
                let idleCount = quiet.filter { $0.outcome == .idle }.count
                rows.append(.quietFold(
                    parentID: node.id,
                    parentName: node.name,
                    depth: rowDepth + 1,
                    idleCount: idleCount,
                    finishedCount: quiet.count - idleCount,
                    isExpanded: isExpanded
                ))
                if isExpanded {
                    for child in quiet.sorted(by: quietOrder) {
                        appendSubtree(child, indentOffset: indentOffset + 1)
                    }
                }
            } else {
                for child in quiet.sorted(by: quietOrder) where matches.contains(child.id) {
                    appendSubtree(child, indentOffset: indentOffset)
                }
            }
        }
        appendSubtree(tree, indentOffset: 0)
        return rows
    }

    /// Idle before finished, newest first within each group.
    private static func quietOrder(_ lhs: SubagentNode, _ rhs: SubagentNode) -> Bool {
        let lhsIdle = lhs.outcome == .idle
        let rhsIdle = rhs.outcome == .idle
        if lhsIdle != rhsIdle { return lhsIdle }
        if let x = lhs.createdAt, let y = rhs.createdAt, x != y { return x > y }
        if (lhs.createdAt == nil) != (rhs.createdAt == nil) { return lhs.createdAt != nil }
        return lhs.id < rhs.id
    }
}

/// Pure keyboard cursor navigation over `SubagentTreeRow` (requirements/ui/inspector/subagent-tree.md).
/// Up/Down move a visible cursor without immediately switching the main pane;
/// Return activates the focused row (selecting a node or toggling a fold).
public enum SubagentTreeNavigation {
    public enum Activation: Equatable, Sendable {
        case selectNode(String)
        case toggleFold(String)
    }

    /// Resolves the active cursor row id within `rows`: keeps `currentRowID`
    /// when still visible, otherwise falls back to the selected node's row,
    /// otherwise the first row.
    public static func resolvedCursor(
        currentRowID: String?,
        selectedNodeID: String?,
        in rows: [SubagentTreeRow]
    ) -> String? {
        if let currentRowID, rows.contains(where: { $0.id == currentRowID }) {
            return currentRowID
        }
        if let selectedNodeID {
            let selectedRowID = "node:\(selectedNodeID)"
            if rows.contains(where: { $0.id == selectedRowID }) {
                return selectedRowID
            }
        }
        return rows.first?.id
    }

    /// Moves the cursor by `delta` (`-1` for Up, `+1` for Down), clamping at
    /// the ends of `rows`. Returns `nil` only when `rows` is empty.
    public static func move(
        from currentRowID: String?,
        delta: Int,
        selectedNodeID: String?,
        in rows: [SubagentTreeRow]
    ) -> String? {
        guard !rows.isEmpty else { return nil }
        guard let anchor = resolvedCursor(
            currentRowID: currentRowID,
            selectedNodeID: selectedNodeID,
            in: rows
        ),
            let index = rows.firstIndex(where: { $0.id == anchor })
        else { return rows.first?.id }
        let nextIndex = min(max(index + delta, 0), rows.count - 1)
        return rows[nextIndex].id
    }

    /// Resolves the Return action for the focused cursor row.
    public static func activate(
        currentRowID: String?,
        selectedNodeID: String?,
        in rows: [SubagentTreeRow]
    ) -> Activation? {
        guard let targetID = resolvedCursor(
            currentRowID: currentRowID,
            selectedNodeID: selectedNodeID,
            in: rows
        ),
            let row = rows.first(where: { $0.id == targetID })
        else { return nil }
        switch row {
        case let .node(node, _):
            return .selectNode(node.id)
        case let .quietFold(parentID, _, _, _, _, _):
            return .toggleFold(parentID)
        }
    }
}

/// The red-dot rule (issues #50, #473): a failed descendant needs attention
/// until the user has seen it. The seen state is keyed by failure identity,
/// not timestamps — a failed row's id is the failure-event identity, and a
/// roster refresh that only bumps an unloaded row's timestamps never re-arms
/// a cleared dot. A seen descendant that is observed running again leaves
/// the seen set, so a later failure of the same session re-arms the dot
/// (reconciled by the roster refresh, not by this check).
public enum SubagentAttention {
    /// True when `tree` has an error descendant whose id is not in
    /// `seenFailedChildIDs`: the panel was never opened for the root, or was
    /// opened before this failure appeared.
    public static func needsAttention(tree: SubagentNode?, seenFailedChildIDs: Set<String>) -> Bool {
        guard let tree else { return false }
        return tree.errorDescendants.contains { !seenFailedChildIDs.contains($0.id) }
    }
}

/// The status line's ⑂ count, tooltip names, and unopened-failure tint.
public struct SubagentLineInfo: Equatable, Sendable {
    /// Descendants that are actively running, for the accent tint.
    public let runningCount: Int
    public let runningNames: [String]
    /// Live descendants between turns, for the tooltip.
    public let idleNames: [String]
    /// A failed descendant the user has not seen yet (red tint).
    public let hasUnopenedFailure: Bool

    public var idleCount: Int { idleNames.count }

    public var countLabel: String {
        if runningCount > 0 { return "\(runningCount)" }
        if idleCount > 0 { return "\(idleCount) idle" }
        return "0"
    }

    public init(runningCount: Int, runningNames: [String], idleNames: [String], hasUnopenedFailure: Bool) {
        self.runningCount = runningCount
        self.runningNames = runningNames
        self.idleNames = idleNames
        self.hasUnopenedFailure = hasUnopenedFailure
    }

    /// The readout of one root's tree (issue #50). `seenFailedChildIDs` is
    /// the root's seen set (issue #473); an empty set means the panel was
    /// never opened for the root.
    public init(tree: SubagentNode, seenFailedChildIDs: Set<String>) {
        let live = tree.liveDescendants
        let running = live.filter { $0.outcome == .running }
        self.init(
            runningCount: running.count,
            runningNames: running.map(\.name),
            idleNames: live.filter { $0.outcome == .idle }.map(\.name),
            hasUnopenedFailure: SubagentAttention.needsAttention(tree: tree, seenFailedChildIDs: seenFailedChildIDs)
        )
    }
}
