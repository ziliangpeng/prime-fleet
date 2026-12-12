/// The roster (issue #3, extended by #24): active `fleet.json` entries and
/// non-bot root sessions, both merged from the daemon's session list, plus
/// the periodic refresh driver (requirements P2, P4; A2, A4).
import Foundation

/// One session of the daemon's `list` roster, same data as
/// `prime-agent list --all --json` (A4, #24). Only the fields the roster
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
    /// subagent rows, `nil` on root rows (issue #50).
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
    }
}

/// ISO-8601 timestamps as the daemon writes them, with or without
/// fractional seconds. Shared with `StateStore` (state.json dates).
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
/// fakes and never talk to a real daemon (A7).
public protocol SessionLister: Sendable {
    func listSessions() async throws -> [DaemonSessionInfo]
}

/// The production lister: discover the daemon socket, connect, `list`,
/// disconnect — one short-lived connection per refresh, exactly like a
/// terminal client running `prime-agent list --json`.
public struct DaemonSessionLister: SessionLister {
    /// The `prime-agent` executable used for socket discovery
    /// (`$PRIME_FLEET_CLI` overrides; tests use a fake).
    public let cliPath: String
    /// Skip discovery and use this socket path directly (tests).
    public let socketPath: String?
    public let listTimeout: TimeInterval

    public init(
        cliPath: String = DaemonDiscovery.cliPath,
        socketPath: String? = nil,
        listTimeout: TimeInterval = 5
    ) {
        self.cliPath = cliPath
        self.socketPath = socketPath
        self.listTimeout = listTimeout
    }

    public func listSessions() async throws -> [DaemonSessionInfo] {
        // Issue #71: discovery runs `prime-agent status --json` and blocks in
        // `waitUntilExit()`, and the client handshake blocks its thread; both
        // ran on the Swift cooperative pool, stalling other async work every
        // refresh. They run on the global dispatch queue instead — the same
        // pattern the attacher, sender, creator and status controller use.
        let cliPath = self.cliPath
        let explicitSocketPath = self.socketPath
        let listTimeout = self.listTimeout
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
                        timeout: listTimeout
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
        return try await client.listSessions(all: true, timeout: listTimeout)
            .compactMap(DaemonSessionInfo.init(value:))
    }
}

/// Pure merge (A4): active fleet entries × daemon session list → bot rows.
/// A bot is online when the daemon reports a live worker for its session (the
/// list includes saved sessions too). `offlineLastActivity` supplies the
/// last-activity time for offline bots (their transcript file's modification
/// time in production) when the daemon row carries none.
public func mergeRoster(
    entries: [FleetEntry],
    sessions: [DaemonSessionInfo],
    offlineLastActivity: (String) -> Date? = { _ in nil }
) -> (bots: [SidebarEntry], renames: [Rename]) {
    // Index every session under both of its ids so a bot's `fleet.json`
    // session id finds it whichever shape the lister reported. When two rows
    // share an id, a live worker wins over a saved (passivated) one, so a bot
    // never shows offline just because the daemon also listed its saved row
    // first.
    var bySessionId: [String: DaemonSessionInfo] = [:]
    func index(_ session: DaemonSessionInfo, under key: String) {
        if let existing = bySessionId[key] {
            if session.hasLiveWorker && !existing.hasLiveWorker {
                bySessionId[key] = session
            }
        } else {
            bySessionId[key] = session
        }
    }
    for session in sessions {
        index(session, under: session.activeSessionId)
        if let durable = session.sessionId {
            index(session, under: durable)
        }
    }

    let bots = entries.filter(\.isActive).map { entry -> SidebarEntry in
        let session = bySessionId[entry.sessionId]
        let online = session?.hasLiveWorker == true
        return SidebarEntry(
            kind: .bots,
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
        guard !excludingBotSessionIds.contains(key),
            !excludingBotSessionIds.contains(session.activeSessionId)
        else { continue }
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

/// What one refresh produced, and what went wrong if anything did.
public struct RosterSnapshot: Equatable, Sendable {
    public let bots: [SidebarEntry]
    /// Non-bot root sessions for the Sessions sidebar list (#24).
    public let sessions: [SidebarEntry]
    /// Retired `fleet.json` entries, in file order: the sidebar's Retired
    /// footer and the Reinstate action (issue #99).
    public let retiredBots: [FleetEntry]
    /// Active fleet entries with previous durable IDs in `fleet.json`.
    let rebornBotNames: Set<String>
    /// The daemon's raw `list` rows, subagents included: the source of the
    /// subagent tree panel (issue #50). Empty on the failure fallbacks.
    public let rawSessions: [DaemonSessionInfo]
    /// Renames the current roster implies (A6); the caller migrates its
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
/// rows and renames are kept and the failure is reported (A4), so the sidebar
/// never goes blank because the daemon hiccuped.
public final class RosterService: @unchecked Sendable {
    public let fleetFile: FleetFile
    public let lister: any SessionLister
    /// Last-activity time for offline bots, keyed by session id
    /// (transcript-file mtime in production).
    public let offlineLastActivity: @Sendable (String) -> Date?

    private let lock = NSLock()
    private var requestOrder: UInt64 = 0
    private var lastGoodOrder: UInt64 = 0
    private var lastGoodBots: [SidebarEntry] = []
    private var lastGoodSessions: [SidebarEntry] = []
    private var lastGoodRawSessions: [DaemonSessionInfo] = []
    private var lastGoodRetiredBots: [FleetEntry] = []
    private var lastGoodRenames: [Rename] = []

    public init(
        fleetFile: FleetFile,
        lister: any SessionLister,
        offlineLastActivity: @escaping @Sendable (String) -> Date? = { _ in nil }
    ) {
        self.fleetFile = fleetFile
        self.lister = lister
        self.offlineLastActivity = offlineLastActivity
    }

    public func refresh() async -> RosterSnapshot {
        let order = lock.withLock {
            requestOrder += 1
            return requestOrder
        }
        let entries: [FleetEntry]
        do {
            entries = try fleetFile.load()
        } catch {
            return keepLastGood(.fleetFileUnreadable(String(describing: error)), order: order)
        }
        let sessions: [DaemonSessionInfo]
        do {
            sessions = try await lister.listSessions()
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
        lock.withLock {
            guard order > lastGoodOrder else { return }
            lastGoodOrder = order
            lastGoodBots = merged.bots
            lastGoodSessions = sessionEntries
            lastGoodRawSessions = sessions
            lastGoodRetiredBots = retiredBots
            lastGoodRenames = merged.renames
        }
        var snapshot = RosterSnapshot(
            bots: merged.bots,
            sessions: sessionEntries,
            rawSessions: sessions,
            retiredBots: retiredBots,
            renames: merged.renames,
            fetchedAt: Date(),
            rebornBotNames: Set(entries.lazy.filter { $0.isActive && !$0.previousSessionIds.isEmpty }.map(\.name))
        )
        snapshot.requestOrder = order
        snapshot.rowOrder = order
        return snapshot
    }

    private func keepLastGood(_ failure: RosterFailure, order: UInt64) -> RosterSnapshot {
        let (bots, sessions, rawSessions, retiredBots, renames, rowOrder) = lock.withLock {
            (lastGoodBots, lastGoodSessions, lastGoodRawSessions, lastGoodRetiredBots, lastGoodRenames, lastGoodOrder)
        }
        var snapshot = RosterSnapshot(
            bots: bots,
            sessions: sessions,
            rawSessions: rawSessions,
            retiredBots: retiredBots,
            renames: renames,
            fetchedAt: Date(),
            failure: failure
        )
        snapshot.requestOrder = order
        snapshot.rowOrder = rowOrder
        return snapshot
    }
}

/// The periodic roster refresh driver (P2): refresh, deliver, wait, repeat.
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
