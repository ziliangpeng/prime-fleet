/// The roster (issue #3, extended by #24): active `fleet.json` entries and
/// non-bot root sessions, both merged from the daemon's session list, plus
/// the periodic refresh driver (requirements/system/roster.md).
import Foundation

/// One session of the daemon's `list` roster, same data as
/// `prime-agent list --all --json` (requirements/system/roster.md, #24). Only the fields the roster
/// merges need.
public struct DaemonSessionInfo: Equatable, Sendable {
    public let activeSessionId: String
    /// The durable session id; absent from some list shapes.
    public let sessionId: String?
    public let name: String?
    public let activity: String?
    public let lifecycle: String?
    public let attachedClients: Int
    public let lastActivityAt: Date?
    /// 0 for root sessions, 1+ for subagents; subagents are never listed (#24).
    public let rlmDepth: Int
    /// The session's first user message; display-name source when unnamed (#24).
    public let firstMessage: String?
    /// The saved session file path, used to wake the session offline (#24)
    /// and to link a subagent row to its parent (#50: the child's
    /// `parentSessionPath` matches the parent row's `sessionFile`).
    public let sessionFile: String?
    public let workingDirectory: String?
    /// The parent session's file path (`parentSessionPath`); present on
    /// subagent rows and on roots created by another session
    /// (`rlm.create_session`), where it records the creating session (#536);
    /// `nil` on ordinary root rows (issue #50).
    public let parentSessionPath: String?
    /// The child id within its parent (`rlmChildId`); unique per parent, so
    /// it never keys nodes daemon-wide (issue #50).
    public let rlmChildId: String?
    /// When the session was created (`created`); the subagent tree's spawn
    /// order (issue #50).
    public let createdAt: Date?
    /// The subagent task's outcome as the daemon reports it (`taskState`:
    /// "error", "completed"); `nil` when the row carries none (issue #50).
    public let taskState: String?
    /// A final-answer preview on the row, when a daemon reports one
    /// (`answerPreview` / `lastAssistantTextPreview`). The installed daemon
    /// does not send either on `list` rows; the field is optional so a
    /// future daemon keeps working (issue #51).
    public let answerPreview: String?
    /// An exceptional worker state (`statusLabel`: "failed", "queued",
    /// "recovering"); `nil` on ordinary rows (issue #50).
    public let statusLabel: String?
    /// True while the daemon reports a live worker for this session
    /// (`workerState` present). With `list all` the roster includes saved
    /// (passivated) sessions too, so presence alone no longer means online.
    public let hasLiveWorker: Bool
    // Raw proof retained separately from the ordinary online projection.
    var workerInstanceId: String?
    /// Runtime status fields of the row (model, thinking level, activity
    /// detail, subagents, cron, queued messages, usage) shown in the status
    /// line under the input bar (#32); nil when the row has none of them.
    public let status: SessionStatus?

    public init(
        activeSessionId: String,
        sessionId: String? = nil,
        name: String? = nil,
        activity: String? = nil,
        lifecycle: String? = nil,
        attachedClients: Int = 0,
        hasLiveWorker: Bool = false,
        lastActivityAt: Date? = nil,
        rlmDepth: Int = 0,
        firstMessage: String? = nil,
        sessionFile: String? = nil,
        parentSessionPath: String? = nil,
        rlmChildId: String? = nil,
        createdAt: Date? = nil,
        taskState: String? = nil,
        statusLabel: String? = nil,
        answerPreview: String? = nil,
        status: SessionStatus? = nil,
        workingDirectory: String? = nil
    ) {
        self.activeSessionId = activeSessionId
        self.sessionId = sessionId
        self.name = name
        self.activity = activity
        self.lifecycle = lifecycle
        self.attachedClients = attachedClients
        self.lastActivityAt = lastActivityAt
        self.rlmDepth = rlmDepth
        self.firstMessage = firstMessage
        self.sessionFile = sessionFile
        self.workingDirectory = workingDirectory
        self.parentSessionPath = parentSessionPath
        self.rlmChildId = rlmChildId
        self.createdAt = createdAt
        self.taskState = taskState
        self.statusLabel = statusLabel
        self.answerPreview = answerPreview
        self.hasLiveWorker = hasLiveWorker
        self.status = status
    }

    /// Parse one `list` entry; nil for entries without any session id.
    public init?(value: JSONValue) {
        let active = value["activeSessionId"]?.stringValue
        let durable = value["sessionId"]?.stringValue
        guard let id = active ?? durable, !id.isEmpty else { return nil }
        let activityAt = value["lastActivityAt"]?.stringValue.flatMap(RosterDates.parse)
        let modifiedAt = value["modified"]?.stringValue.flatMap(RosterDates.parse)
        let clients = value["attachedClients"]?.intValue ?? 0
        let depth = value["rlmDepth"]?.intValue ?? 0
        let hasWorker = value["workerState"]?.stringValue != nil
        let parentSessionPath = value["parentSessionPath"]?.stringValue
        let rlmChildId = value["rlmChildId"]?.stringValue
        let createdAt = value["created"]?.stringValue.flatMap(RosterDates.parse)
        let taskState = value["taskState"]?.stringValue
        let statusLabel = value["statusLabel"]?.stringValue
        let answerPreview = value["answerPreview"]?.stringValue
            ?? value["lastAssistantTextPreview"]?.stringValue
        let firstMessage = value["firstMessage"]?.stringValue
        let sessionFile = value["sessionFile"]?.stringValue
        self.init(
            activeSessionId: id,
            sessionId: durable,
            name: value["sessionName"]?.stringValue,
            activity: value["activity"]?.stringValue,
            lifecycle: value["lifecycle"]?.stringValue,
            attachedClients: Int(clients),
            hasLiveWorker: hasWorker,
            lastActivityAt: activityAt ?? modifiedAt,
            rlmDepth: Int(depth),
            firstMessage: firstMessage,
            sessionFile: sessionFile,
            parentSessionPath: parentSessionPath,
            rlmChildId: rlmChildId,
            createdAt: createdAt,
            taskState: taskState,
            statusLabel: statusLabel,
            answerPreview: answerPreview,
            status: SessionStatus(value: value),
            workingDirectory: value["cwd"]?.stringValue
        )
        self.workerInstanceId = value["workerInstanceId"]?.stringValue
    }
}

/// ISO-8601 timestamps as the daemon writes them, with or without
/// fractional seconds. Shared with `StateStore` (state.json dates) and
/// `VoiceClipStore` (voice-clips/index.json timestamps, issue #446).
enum RosterDates {
    /// Issue #71: a fresh formatter pair was created per timestamp — two ICU
    /// formatters per roster row per refresh — which showed up as constant
    /// background CPU on long runs. The pair is cached; access is serialized
    /// behind a lock because ISO8601DateFormatter is not Sendable and its
    /// thread safety is not documented.
    private static let lock = NSLock()
    private static let formatters: ISO8601Formatters = ISO8601Formatters()

    static func parse(_ string: String) -> Date? {
        lock.withLock {
            if let date = formatters.fractional.date(from: string) { return date }
            return formatters.plain.date(from: string)
        }
    }

    /// Formats a date with millisecond-fractional ISO 8601 (issue #446):
    /// the exact inverse of `parse`'s fractional form, so a timestamp that
    /// round-trips keeps its milliseconds. Takes the lock itself and is
    /// never called from inside `parse`'s lock.
    static func format(_ date: Date) -> String {
        lock.withLock { formatters.fractional.string(from: date) }
    }
}

/// The cached formatter pair behind `RosterDates` (issue #71).
private final class ISO8601Formatters: @unchecked Sendable {
    let fractional: ISO8601DateFormatter
    let plain: ISO8601DateFormatter

    init() {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.fractional = fractional
        self.plain = ISO8601DateFormatter()
    }
}

/// Anything that can produce the daemon's live session list, so tests inject
/// fakes and never talk to a real daemon (requirements/invariants.md).
public protocol SessionLister: Sendable {
    func listSessions() async throws -> [DaemonSessionInfo]
}

/// An optional internal extension for listers that actually have wire evidence.
/// A projected test/custom lister cannot synthesize safety proof from defaults.
protocol RawSessionLister: SessionLister {
    func listSessionRows() async throws -> (rows: [DaemonSessionInfo], raw: [JSONValue]?)
}

/// The production lister: discover the daemon socket, connect, `list`,
/// disconnect — one short-lived connection per refresh, exactly like a
/// terminal client running `prime-agent list --json`.
public struct DaemonSessionLister: RawSessionLister {
    /// The `prime-agent` executable used for socket discovery
    /// (`$PRIME_FLEET_CLI` overrides; tests use a fake).
    public let cliPath: String
    /// Skip discovery and use this socket path directly (tests).
    public let socketPath: String?
    public let listTimeout: TimeInterval
    public let metrics: DaemonRPCMetrics?

    public init(
        cliPath: String = DaemonDiscovery.cliPath,
        socketPath: String? = nil,
        listTimeout: TimeInterval = DaemonClient.requestTimeout,
        metrics: DaemonRPCMetrics? = nil
    ) {
        self.cliPath = cliPath
        self.socketPath = socketPath
        self.listTimeout = listTimeout
        self.metrics = metrics
    }

    public func listSessions() async throws -> [DaemonSessionInfo] {
        try await listSessionRows().rows
    }

    func listSessionRows() async throws -> (rows: [DaemonSessionInfo], raw: [JSONValue]?) {
        // Issue #71: discovery runs `prime-agent status --json` and blocks in
        // `waitUntilExit()`, and the client handshake blocks its thread; both
        // ran on the Swift cooperative pool, stalling other async work every
        // refresh. They run on the global dispatch queue instead — the same
        // pattern the attacher, sender, creator and status controller use.
        let cliPath = self.cliPath
        let explicitSocketPath = self.socketPath
        let listTimeout = self.listTimeout
        let metrics = self.metrics
        let client: DaemonClient = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    // Cached discovery + one stale-socket retry, shared with
                    // every other daemon caller (issue #183). The handshake
                    // gets the same budget as the list command: this is a
                    // one-shot connection per refresh, so a daemon that never
                    // greets must fail within the refresh's own timeout, not
                    // the 15 s UI handshake.
                    let client = try DaemonDiscovery.connect(
                        cliPath: cliPath,
                        explicitSocketPath: explicitSocketPath,
                        clientId: "prime-fleet-roster",
                        timeout: min(listTimeout, DaemonClient.handshakeTimeout),
                        metrics: metrics
                    )
                    continuation.resume(returning: client)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        defer { client.disconnect() }
        // `all` so saved and draft sessions are included too: the Sessions
        // sidebar list needs them (#24). Online-ness is derived per row from
        // `workerState`, not from list presence.
        let response = try await client.listResponse(timeout: listTimeout)
        let rows = response.data?["sessions"]?.arrayValue ?? []
        return (rows.compactMap(DaemonSessionInfo.init(value:)), response.strictSessionRows)
    }
}

/// Pure merge (requirements/system/roster.md): active fleet entries × daemon session list → bot rows.
/// A bot is online when the daemon reports a live worker for its session (the
/// list includes saved sessions too). `offlineLastActivity` supplies the
/// last-activity time for offline bots (their transcript file's modification
/// time in production) when the daemon row carries none.
public func mergeRoster(
    entries: [FleetEntry],
    sessions: [DaemonSessionInfo],
    offlineLastActivity: (String) -> Date? = { _ in nil }
) -> (bots: [SidebarEntry], renames: [Rename]) {
    let roots = sessions.filter { $0.rlmDepth == 0 }
    var byDurableID: [String: [DaemonSessionInfo]] = [:]
    for root in roots {
        if let id = root.sessionId { byDurableID[id, default: []].append(root) }
    }
    let legacyByLiveID = Dictionary(grouping: roots.filter { $0.sessionId == nil }, by: \.activeSessionId)
    let workersByLiveID = Dictionary(grouping: sessions.filter(\.hasLiveWorker), by: \.activeSessionId)

    let bots = entries.filter(\.isActive).map { entry -> SidebarEntry in
        // Only the legacy list shape may match a bot by live ID. An explicit
        // different durable ID identifies a different session.
        let candidates = byDurableID[entry.sessionId] ?? legacyByLiveID[entry.sessionId] ?? []
        let live = candidates.filter(\.hasLiveWorker)
        let session: DaemonSessionInfo?
        if live.count == 1, let match = live.first, workersByLiveID[match.activeSessionId]?.count == 1 {
            session = match
        } else if live.isEmpty, candidates.count == 1 {
            session = candidates.first
        } else {
            session = nil
        }
        let online = session?.hasLiveWorker == true
        return SidebarEntry(
            kind: SidebarListKind.botTab(for: entry.labels),
            key: entry.name,
            sessionId: entry.sessionId,
            activeSessionId: online ? session?.activeSessionId : nil,
            isOnline: online,
            isWorking: online && session?.activity == "working",
            lastActivityAt: online
                ? session?.lastActivityAt
                : (session?.lastActivityAt ?? offlineLastActivity(entry.sessionId)),
            status: session?.status,
            workingDirectory: session?.workingDirectory,
            labels: entry.labels
        )
    }
    let renames = entries.flatMap { entry in
        entry.previousNames.map { Rename(from: $0, to: entry.name) }
    }
    return (bots, renames)
}

/// Pure merge (issue #24): daemon session list → the Sessions sidebar list.
/// Shown: root sessions (`rlmDepth` 0) that are not archived (drafts, live and
/// saved sessions) and do not belong to an active fleet entry. Subagents are
/// never shown. Previous sessions of a reborn bot are ordinary saved sessions
/// and remain visible. Keyed by session id.
public func mergeSessions(
    sessions: [DaemonSessionInfo],
    excludingBotSessionIds: Set<String>
) -> [SidebarEntry] {
    var seenKeys = Set<String>()
    var entries: [SidebarEntry] = []
    for session in sessions {
        guard session.rlmDepth == 0 else { continue }
        guard session.lifecycle != "archived" else { continue }
        let key = session.sessionId ?? session.activeSessionId
        guard !excludingBotSessionIds.contains(key) else { continue }
        guard seenKeys.insert(key).inserted else { continue }
        let name = session.name
        let derived = (name == nil) ? SessionDisplayName.from(firstMessage: session.firstMessage) : nil
        entries.append(
            SidebarEntry(
                kind: .sessions,
                key: key,
                displayName: name ?? derived ?? key,
                isDisplayNameDerived: name == nil && derived != nil,
                sessionId: key,
                hasDurableSessionId: session.sessionId != nil,
                activeSessionId: session.hasLiveWorker ? session.activeSessionId : nil,
                isOnline: session.hasLiveWorker,
                isWorking: session.hasLiveWorker && session.activity == "working",
                lastActivityAt: session.lastActivityAt,
                savedSessionPath: session.sessionFile,
                status: session.status,
                workingDirectory: session.workingDirectory
            )
        )
    }
    return entries
}

/// Rebirth uses the raw identity, activity and queue fields, not sidebar or tree defaults.
struct RebirthEvidence: Equatable, Sendable {
    let fleetRows: [JSONValue]
    let daemonRows: [JSONValue]

    private struct BotIdentity {
        let name: String
        let sessionId: String
    }

    private var activeBots: [BotIdentity]? {
        var names: Set<String> = []
        var ids: Set<String> = []
        var active: [BotIdentity] = []
        for row in fleetRows {
            guard let name = Self.nonblank(row["name"]), let id = Self.nonblank(row["sessionId"]),
                let status = row["status"]?.stringValue, status == "active" || status == "retired",
                names.insert(name).inserted, ids.insert(id).inserted
            else { return nil }
            if status == "active" { active.append(BotIdentity(name: name, sessionId: id)) }
        }
        return active
    }

    /// A malformed roster cannot establish that a durable guard is obsolete.
    var activeDurableIDs: Set<String>? { activeBots.map { Set($0.map(\.sessionId)) } }

    /// A fresh complete raw list may prove the old worker no longer runs.
    /// Missing or ambiguous proof is not a reason to release pending work.
    func provesWorkerStopped(durableID: String?, liveID: String?, instanceID: String? = nil) -> Bool {
        guard let liveID else { return false }
        let ids = Set([durableID, liveID].compactMap { $0 })
        guard let proof = listedEvidence(collidingWith: ids) else { return false }
        let targetRows = proof.collisions
        if let successor = targetRows.first(where: \.live) {
            guard let successorLiveID = successor.activeId,
                  durableID.map({ successor.durableId == $0 }) ?? (successorLiveID == liveID),
                  let successorInstance = Self.workerInstanceID(successor.raw) else { return false }
            // Check the union of the predecessor and successor selectors. A
            // saved duplicate on either live axis is not an allowed alias.
            let selectors = ids.union([successorLiveID]).union([successor.durableId].compactMap { $0 })
            guard let combined = listedEvidence(collidingWith: selectors),
                  Self.uniqueLiveRoot(combined.collisions, durableID: successor.durableId,
                                      liveID: successorLiveID, reservedLiveIDs: [liveID, successorLiveID]) != nil
            else { return false }
            return successorLiveID != liveID || (instanceID.map { $0 != successorInstance } == true)
        }
        guard targetRows.count == 1, let saved = targetRows.first, saved.isRoot else { return false }
        return durableID.map { saved.durableId == $0 } ?? (saved.activeId == liveID)
    }

    private struct ListedEvidence {
        var collisions: [ListedSession] = []
        var childrenByPath: [String: [ListedSession]] = [:]
        var malformedChildrenByParent: Set<String> = []
    }

    private func listedEvidence(collidingWith ids: Set<String>, name: String? = nil) -> ListedEvidence? {
        var evidence = ListedEvidence()
        for value in daemonRows {
            let rawIDs = ["activeSessionId", "sessionId"].compactMap { value[$0] }
            let collision = rawIDs.contains {
                $0.stringValue.map { ids.contains($0.trimmingCharacters(in: .whitespacesAndNewlines)) } == true
            }
            guard let row = ListedSession(value) else {
                guard !collision, rawIDs.contains(where: { Self.nonblank($0) != nil }),
                      name.map({ value["sessionName"] != .string($0) }) ?? true else { return nil }
                if let parent = Self.nonblank(value["parentSessionPath"]) {
                    evidence.malformedChildrenByParent.insert(parent)
                } else if name != nil {
                    // Idle proof also needs to rule out hidden descendants.
                    let kind = value["runtimeKind"]
                    guard value["rlmDepth"] == .int(0),
                          ["parentSessionPath", "parentActiveSessionId", "parentSessionId", "rlmChildId"].allSatisfy({
                              value[$0] == nil || value[$0] == .null
                          }), kind == nil || kind == .null || kind == .string("top-level") else { return nil }
                }
                continue
            }
            if let parent = row.parent { evidence.childrenByPath[parent, default: []].append(row) }
            if collision { evidence.collisions.append(row) }
        }
        return evidence
    }

    private static func uniqueLiveRoot(
        _ candidates: [ListedSession], durableID: String?, liveID: String, reservedLiveIDs: Set<String>
    ) -> ListedSession? {
        var root: ListedSession?
        for row in candidates {
            if !row.live, row.isRoot, let durableID, row.durableId == durableID,
               row.activeId.map(reservedLiveIDs.contains) != true { continue }
            guard root == nil, row.live, row.isRoot, row.hasReadyWorker,
                  row.raw["lifecycle"] == .string("live"), row.activeId == liveID,
                  row.durableId == durableID else { return nil }
            root = row
        }
        return root
    }

    static func workerInstanceID(_ summary: JSONValue) -> String? {
        nonblank(summary["workerInstanceId"])
    }

    static func rootSummaryHasWork(_ summary: JSONValue) -> Bool? {
        guard let activity = summary["activity"]?.stringValue, activity == "idle" || activity == "working",
              let active = summary["isSessionActive"]?.boolValue,
              summary["sessionActions"]?.objectValue != nil else { return nil }
        let keys = ["isStreaming", "isRunningTools", "isBashRunning", "isCompacting",
                    "isQuotaParked", "hasRunningSubagents"]
        let flags = keys.compactMap { summary[$0]?.boolValue }
        guard flags.count == keys.count else { return nil }
        if let unfinished = summary["unfinishedActionCount"], unfinished.intValue.map({ $0 >= 0 }) != true { return nil }
        return activity == "working" || active || flags.contains(true)
            || (summary["unfinishedActionCount"]?.intValue ?? 0) > 0 || !actionsAreIdle(summary["sessionActions"])
    }

    static func knownQueuedActions(_ actions: JSONValue?) -> [String]? {
        guard let actions, case let .int(count) = actions["queuedCount"], count >= 0,
              let steering = actions["steering"]?.arrayValue, let followUps = actions["followUps"]?.arrayValue,
              Int64(steering.count + followUps.count) == count else { return nil }
        let lanes = (steering + followUps).compactMap(\.stringValue)
        return Int64(lanes.count) == count ? lanes : nil
    }

    static func actionsAreIdle(_ actions: JSONValue?) -> Bool {
        guard let actions, actions["queuedCount"] == .int(0), actions["steering"] == .array([]),
              actions["followUps"] == .array([]) else { return false }
        return ["active", "rlmChildStatus", "injectedPrompts"].allSatisfy { actions[$0] == nil }
    }

    func idleRoot(name: String, sessionId: String, activeSessionId: String) -> DaemonSessionInfo? {
        guard activeBots?.contains(where: { $0.name == name && $0.sessionId == sessionId }) == true,
            Self.nonblank(.string(activeSessionId)) != nil
        else { return nil }

        guard let evidence = listedEvidence(collidingWith: [sessionId, activeSessionId], name: name),
              let root = Self.uniqueLiveRoot(evidence.collisions, durableID: sessionId, liveID: activeSessionId,
                                            reservedLiveIDs: [activeSessionId]),
              Self.nonblank(root.raw["sessionName"]) == name,
              root.isIdle, let rootFile = root.file, Self.workerInstanceID(root.raw) != nil else { return nil }
        var pending = [(path: rootFile, depth: Int64(0))]
        var visitedFiles: Set<String> = []
        while let parent = pending.popLast() {
            guard !evidence.malformedChildrenByParent.contains(parent.path), visitedFiles.insert(parent.path).inserted
            else { return nil }
            for child in evidence.childrenByPath[parent.path] ?? [] {
                guard child.depth > parent.depth, child.depth - parent.depth == 1,
                    child.isIdle, let childFile = child.file
                else { return nil }
                pending.append((path: childFile, depth: child.depth))
            }
        }
        return DaemonSessionInfo(value: root.raw)
    }

    private static func nonblank(_ value: JSONValue?) -> String? {
        guard let text = value?.stringValue, !text.isEmpty,
            text == text.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return nil }
        return text
    }

    private struct ListedSession {
        let raw: JSONValue
        let activeId: String?
        let durableId: String?
        let file: String?
        let parent: String?
        let depth: Int64
        let live: Bool
        var isRoot: Bool { depth == 0 }

        init?(_ raw: JSONValue) {
            // Validate before projecting: missing depth and malformed fields
            // must not turn into a root or an offline alias by default.
            guard case let .int(depth) = raw["rlmDepth"], depth >= 0,
                raw["workerState"] == nil || RebirthEvidence.nonblank(raw["workerState"]) != nil,
                ["activeSessionId", "sessionId", "sessionFile", "parentSessionPath", "parentActiveSessionId",
                 "parentSessionId", "rlmChildId", "runtimeKind"].allSatisfy({ key in
                    raw[key] == nil || raw[key] == .null || RebirthEvidence.nonblank(raw[key]) != nil
                 })
            else { return nil }
            let activeId = RebirthEvidence.nonblank(raw["activeSessionId"])
            let durableId = RebirthEvidence.nonblank(raw["sessionId"])
            let parent = RebirthEvidence.nonblank(raw["parentSessionPath"])
            let childId = RebirthEvidence.nonblank(raw["rlmChildId"])
            let file = RebirthEvidence.nonblank(raw["sessionFile"])
            let runtimeKind = raw["runtimeKind"]?.stringValue
            let live = RebirthEvidence.nonblank(raw["workerState"]) != nil
            guard activeId != nil || durableId != nil else { return nil }
            if live {
                guard activeId != nil, durableId != nil, file != nil else { return nil }
            }
            if depth == 0 {
                // A root created by another session (`rlm.create_session`)
                // may carry `parentSessionPath` lineage (#536); it is not a
                // parent link. The shared root shape owns the marker checks.
                guard DaemonRootShape.isRoot(raw) else { return nil }
            } else {
                guard parent != nil, file != nil, runtimeKind == nil || runtimeKind == "subagent"
                else { return nil }
            }
            self.raw = raw
            self.activeId = activeId
            self.durableId = durableId
            self.file = file
            // A depth-0 row's `parentSessionPath` is lineage metadata, not a
            // parent link: the row never files as a child of its creator (#536).
            self.parent = depth == 0 ? nil : parent
            self.depth = depth
            self.live = live
        }

        var hasReadyWorker: Bool {
            // `running` is the legacy loaded-worker fixture spelling.
            raw["workerState"] == .string("ready") || raw["workerState"] == .string("running")
        }

        var isIdle: Bool {
            if live && !hasReadyWorker { return false }
            if live || (raw["activity"] != nil && raw["activity"] != .null) {
                guard raw["activity"] == .string("idle") else { return false }
            }
            let label = raw["statusLabel"]
            guard label == nil || label == .null || (!isRoot && !live && label == .string("failed"))
            else { return false }
            if let task = raw["taskState"], task != .null {
                guard !isRoot, ["completed", "cancelled", "error"].contains(task.stringValue ?? "")
                else { return false }
            }
            if live { return RebirthEvidence.rootSummaryHasWork(raw) == false }
            let flags = ["isStreaming", "isRunningTools", "isBashRunning", "isCompacting",
                         "isQuotaParked", "hasRunningSubagents", "isSessionActive"]
            guard flags.allSatisfy({ raw[$0] == .bool(false) || (!live && raw[$0] == nil) }) else { return false }
            guard let actions = raw["sessionActions"] else { return !live }
            return RebirthEvidence.actionsAreIdle(actions)
        }
    }
}

/// What one refresh produced, and what went wrong if anything did.
struct ContinueListSample: Equatable, Sendable {
    let rows: [JSONValue]
    let startedAt: ContinuousClock.Instant
}

public struct RosterSnapshot: Equatable, Sendable {
    public let bots: [SidebarEntry]
    /// Non-bot root sessions for the Sessions sidebar list (#24).
    public let sessions: [SidebarEntry]
    /// Retired `fleet.json` entries, in file order: the sidebar's Retired
    /// footer and the Reinstate action (issue #99).
    public let retiredBots: [FleetEntry]
    /// Active fleet entries with previous durable IDs in `fleet.json`.
    let rebornBotNames: Set<String>
    /// Roster lineage for matching an opted-in name across rename and rebirth.
    var botIdentities: [FleetEntry] = []
    /// `nil` when `staff.json` does not exist.
    var staffRoster: StaffRoster?
    /// Set when `staff.json` could not be read; `staffRoster` is then the last good one.
    /// Separate from `failure`: the bot and session rows are still fresh.
    var staffFailure: StaffFileError?
    /// The daemon's raw `list` rows, subagents included: the source of the
    /// subagent tree panel (issue #50). Retained when a failure reuses known rows.
    public let rawSessions: [DaemonSessionInfo]
    /// Safety evidence from this refresh only, never from a last-good fallback.
    var rebirthEvidence: RebirthEvidence?
    var continueSample: ContinueListSample?
    /// An idle list started before attached work was observed cannot supersede it.
    var rebirthListStartedAt: ContinuousClock.Instant?
    /// Renames the current roster implies (requirements/system/identity.md); the caller migrates its
    /// state records with `AppState.applyRenames`.
    public let renames: [Rename]
    public let fetchedAt: Date
    public let failure: RosterFailure?
    // Request order tracks refresh status; row order tracks the successful request
    // that supplied the data, including when a failure reuses it. Both are nil in fixtures.
    var requestOrder: UInt64?
    var rowOrder: UInt64?

    public init(
        bots: [SidebarEntry],
        sessions: [SidebarEntry] = [],
        rawSessions: [DaemonSessionInfo] = [],
        retiredBots: [FleetEntry] = [],
        renames: [Rename],
        fetchedAt: Date,
        failure: RosterFailure? = nil,
        rebornBotNames: Set<String> = []
    ) {
        self.bots = bots
        self.sessions = sessions
        self.rawSessions = rawSessions
        self.retiredBots = retiredBots
        self.rebornBotNames = rebornBotNames
        self.renames = renames
        self.fetchedAt = fetchedAt
        self.failure = failure
    }
}

public enum RosterFailure: Equatable, Sendable, CustomStringConvertible {
    case fleetFileUnreadable(String)
    case daemonUnreachable(String)
    /// The `prime-agent` CLI was not found (GUI PATH, #34); the reason says
    /// how to fix it (`$PRIME_FLEET_CLI`).
    case cliNotFound(String)

    public var description: String {
        switch self {
        case let .fleetFileUnreadable(reason):
            return "fleet.json is unreadable: \(reason)"
        case let .daemonUnreachable(reason):
            return "daemon unreachable: \(reason)"
        case let .cliNotFound(reason):
            // The reason already carries the full "prime-agent CLI not found
            // (…) — set PRIME_FLEET_CLI …" text; prefixing it here would say
            // it twice.
            return reason
        }
    }
}

/// Merges `fleet.json` with the daemon session list on demand, producing both
/// sidebar lists (bots and non-bot sessions, #24). On any error the last good
/// rows and renames are kept and the failure is reported (requirements/system/roster.md), so the sidebar
/// never goes blank because the daemon hiccuped.
public final class RosterService: @unchecked Sendable {
    public let fleetFile: FleetFile
    public let lister: any SessionLister
    /// Last-activity time for offline bots, keyed by session id
    /// (transcript-file mtime in production).
    public let offlineLastActivity: @Sendable (String) -> Date?

    private let lock = NSLock()
    private var requestOrder: UInt64 = 0
    private var lastGoodSnapshot: RosterSnapshot?
    private let staffFile: StaffFile

    public init(
        fleetFile: FleetFile,
        lister: any SessionLister,
        offlineLastActivity: @escaping @Sendable (String) -> Date? = { _ in nil }
    ) {
        self.fleetFile = fleetFile
        self.staffFile = StaffFile(nextTo: fleetFile)
        self.lister = lister
        self.offlineLastActivity = offlineLastActivity
    }

    /// A fresh list, not a refresh snapshot: a fallback to last good rows
    /// must never supply a target for a destructive command.
    func retireWorkerTarget(sessionId: String) async -> RetireWorkerTarget {
        guard let rawLister = lister as? any RawSessionLister,
              let response = try? await rawLister.listSessionRows(), let rows = response.raw
        else { return .unverified }
        return RetireWorkerTarget.resolve(sessionId: sessionId, rows: rows)
    }

    public func refresh() async -> RosterSnapshot {
        let order = lock.withLock {
            requestOrder += 1
            return requestOrder
        }
        let fleet: (rows: [JSONValue], entries: [FleetEntry])?
        do {
            fleet = try fleetFile.readRoster()
        } catch {
            return keepLastGood(.fleetFileUnreadable(String(describing: error)), order: order)
        }
        let entries = fleet?.entries ?? []
        let sessions: [DaemonSessionInfo]
        let daemonRows: [JSONValue]?
        let listStartedAt = ContinuousClock.now
        do {
            if let rawLister = lister as? any RawSessionLister {
                (sessions, daemonRows) = try await rawLister.listSessionRows()
            } else {
                sessions = try await lister.listSessions()
                daemonRows = nil
            }
        } catch let error as DaemonDiscovery.DiscoveryError {
            // A missing CLI is a setup problem with its own fix, not a daemon
            // hiccup; surface it as such so the sidebar can say what to do (#34).
            if case DaemonDiscovery.DiscoveryError.cliNotFound = error {
                return keepLastGood(.cliNotFound(String(describing: error)), order: order)
            }
            return keepLastGood(.daemonUnreachable(String(describing: error)), order: order)
        } catch {
            return keepLastGood(.daemonUnreachable(String(describing: error)), order: order)
        }
        let merged = mergeRoster(entries: entries, sessions: sessions, offlineLastActivity: offlineLastActivity)
        let botSessionIds = Set(entries.filter(\.isActive).map(\.sessionId))
        let sessionEntries = mergeSessions(sessions: sessions, excludingBotSessionIds: botSessionIds)
        let retiredBots = entries.filter(\.isRetired)
        var snapshot = RosterSnapshot(
            bots: merged.bots,
            sessions: sessionEntries,
            rawSessions: sessions,
            retiredBots: retiredBots,
            renames: merged.renames,
            fetchedAt: Date(),
            rebornBotNames: Set(entries.lazy.filter { $0.isActive && !$0.previousSessionIds.isEmpty }.map(\.name))
        )
        snapshot.botIdentities = entries
        if let daemonRows {
            snapshot.continueSample = ContinueListSample(rows: daemonRows, startedAt: listStartedAt)
        }
        if let fleetRows = fleet?.rows, let daemonRows {
            snapshot.rebirthEvidence = RebirthEvidence(fleetRows: fleetRows, daemonRows: daemonRows)
            snapshot.rebirthListStartedAt = listStartedAt
        }
        do {
            snapshot.staffRoster = try staffFile.load()
        } catch {
            snapshot.staffRoster = lock.withLock { lastGoodSnapshot?.staffRoster }
            snapshot.staffFailure = error as? StaffFileError
        }
        snapshot.requestOrder = order
        snapshot.rowOrder = order
        lock.withLock {
            if order > (lastGoodSnapshot?.rowOrder ?? 0) {
                lastGoodSnapshot = snapshot
            }
        }
        return snapshot
    }

    private func keepLastGood(_ failure: RosterFailure, order: UInt64) -> RosterSnapshot {
        let lastGood = lock.withLock { lastGoodSnapshot }
        var snapshot = RosterSnapshot(
            bots: lastGood?.bots ?? [],
            sessions: lastGood?.sessions ?? [],
            rawSessions: lastGood?.rawSessions ?? [],
            retiredBots: lastGood?.retiredBots ?? [],
            renames: lastGood?.renames ?? [],
            fetchedAt: Date(),
            failure: failure,
            rebornBotNames: lastGood?.rebornBotNames ?? []
        )
        snapshot.requestOrder = order
        snapshot.rowOrder = lastGood?.rowOrder
        snapshot.botIdentities = lastGood?.botIdentities ?? []
        snapshot.staffRoster = lastGood?.staffRoster
        snapshot.staffFailure = lastGood?.staffFailure
        return snapshot
    }
}

/// The periodic roster refresh driver (requirements/system/roster.md): refresh, deliver, wait, repeat.
/// The wait comes from an interval provider so the UI can slow the cycle down
/// (3 s while frontmost, 15 s otherwise) without FleetCore knowing why.
public final class RosterRefresher: @unchecked Sendable {
    public static let foregroundInterval: TimeInterval = 3
    public static let backgroundInterval: TimeInterval = 15

    private let refresh: @Sendable () async -> RosterSnapshot
    private let interval: @Sendable () -> TimeInterval
    private let onUpdate: @Sendable (RosterSnapshot) -> Void
    private let lock = NSLock()
    private var loopTask: Task<Void, Never>?

    public init(
        refresh: @escaping @Sendable () async -> RosterSnapshot,
        interval: @escaping @Sendable () -> TimeInterval = { RosterRefresher.foregroundInterval },
        onUpdate: @escaping @Sendable (RosterSnapshot) -> Void
    ) {
        self.refresh = refresh
        self.interval = interval
        self.onUpdate = onUpdate
    }

    /// Start the loop; idempotent. The first refresh runs immediately. The
    /// task is created and stored inside one lock section, so a `stop` that
    /// interleaves a `start` can never leave an untracked (uncancellable)
    /// loop task running.
    public func start() {
        lock.withLock {
            guard loopTask == nil else { return }
            loopTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    let snapshot = await self.refresh()
                    self.onUpdate(snapshot)
                    let wait = self.interval()
                    do {
                        try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    } catch {
                        return
                    }
                }
            }
        }
    }

    /// Stop the loop. The in-flight refresh, if any, still delivers.
    public func stop() {
        let task = lock.withLock { () -> Task<Void, Never>? in
            let task = loopTask
            loopTask = nil
            return task
        }
        task?.cancel()
    }

    /// One refresh outside the loop's cadence; also delivered to `onUpdate`.
    @discardableResult
    public func refreshNow() async -> RosterSnapshot {
        let snapshot = await refresh()
        onUpdate(snapshot)
        return snapshot
    }
}
