/// The roster (issue #3): active `fleet.json` entries merged with the daemon's
/// session list, plus the periodic refresh driver (requirements P2, P4; A2, A4).
import Foundation

/// One bot as the sidebar knows it: identity from `fleet.json`, liveness from
/// the daemon. A bot's identity is its name; a rebirth (same name, new
/// `sessionId`) keeps its row (P2).
public struct Bot: Equatable, Sendable {
    public let name: String
    /// The durable session id from `fleet.json`; changes on rebirth.
    public let sessionId: String
    /// The daemon's live session id while online; what `attach` needs.
    public let activeSessionId: String?
    /// True when the daemon lists a live session for this bot (A4). A
    /// passivated session is simply absent from the list, so `lifecycle` is
    /// not consulted.
    public let isOnline: Bool
    /// True while the bot is running a turn (`activity == "working"`).
    public let isWorking: Bool
    public let lastActivityAt: Date?

    public init(
        name: String,
        sessionId: String,
        activeSessionId: String? = nil,
        isOnline: Bool,
        isWorking: Bool = false,
        lastActivityAt: Date? = nil
    ) {
        self.name = name
        self.sessionId = sessionId
        self.activeSessionId = activeSessionId
        self.isOnline = isOnline
        self.isWorking = isWorking
        self.lastActivityAt = lastActivityAt
    }

    /// The per-bot facts the sidebar ordering needs (issue #5's model).
    public var sidebarBot: SidebarBot {
        SidebarBot(name: name, lastActivityAt: lastActivityAt)
    }
}

/// One session of the daemon's `list` roster, same data as
/// `prime-agent list --json` (A4). Only the fields the roster merge needs.
public struct DaemonSessionInfo: Equatable, Sendable {
    public let activeSessionId: String
    /// The durable session id; absent from some list shapes.
    public let sessionId: String?
    public let name: String?
    public let activity: String?
    public let lifecycle: String?
    public let attachedClients: Int
    public let lastActivityAt: Date?

    public init(
        activeSessionId: String,
        sessionId: String? = nil,
        name: String? = nil,
        activity: String? = nil,
        lifecycle: String? = nil,
        attachedClients: Int = 0,
        lastActivityAt: Date? = nil
    ) {
        self.activeSessionId = activeSessionId
        self.sessionId = sessionId
        self.name = name
        self.activity = activity
        self.lifecycle = lifecycle
        self.attachedClients = attachedClients
        self.lastActivityAt = lastActivityAt
    }

    /// Parse one `list` entry; nil for entries without any session id.
    public init?(value: JSONValue) {
        let active = value["activeSessionId"]?.stringValue
        let durable = value["sessionId"]?.stringValue
        guard let id = active ?? durable, !id.isEmpty else { return nil }
        self.init(
            activeSessionId: id,
            sessionId: durable,
            name: value["sessionName"]?.stringValue,
            activity: value["activity"]?.stringValue,
            lifecycle: value["lifecycle"]?.stringValue,
            attachedClients: value["attachedClients"]?.intValue.map(Int.init) ?? 0,
            lastActivityAt: value["lastActivityAt"]?.stringValue.flatMap(RosterDates.parse)
        )
    }
}

/// ISO-8601 timestamps as the daemon writes them, with or without
/// fractional seconds.
enum RosterDates {
    /// ISO8601DateFormatter is not Sendable, so formatters are created per
    /// call; parsing happens a handful of times per refresh, not in hot loops.
    static func parse(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }
        return ISO8601DateFormatter().date(from: string)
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
        let path = try socketPath ?? DaemonDiscovery.socketPath(cliPath: cliPath)
        let client = DaemonClient(socketPath: path, clientId: "prime-fleet-roster")
        try client.connect(timeout: DaemonClient.handshakeTimeout)
        defer { client.disconnect() }
        return try await client.listSessions(timeout: listTimeout)
            .compactMap(DaemonSessionInfo.init(value:))
    }
}

/// Pure merge (A4): active fleet entries × daemon session list → bots.
/// `offlineLastActivity` supplies the last-activity time for offline bots
/// (their transcript file's modification time in production).
public func mergeRoster(
    entries: [FleetEntry],
    sessions: [DaemonSessionInfo],
    offlineLastActivity: (String) -> Date? = { _ in nil }
) -> (bots: [Bot], renames: [Rename]) {
    // Index every session under both of its ids so a bot's `fleet.json`
    // session id finds it whichever shape the lister reported.
    var bySessionId: [String: DaemonSessionInfo] = [:]
    for session in sessions {
        if bySessionId[session.activeSessionId] == nil {
            bySessionId[session.activeSessionId] = session
        }
        if let durable = session.sessionId, bySessionId[durable] == nil {
            bySessionId[durable] = session
        }
    }

    let bots = entries.filter(\.isActive).map { entry -> Bot in
        let session = bySessionId[entry.sessionId]
        let online = session != nil
        return Bot(
            name: entry.name,
            sessionId: entry.sessionId,
            activeSessionId: online ? session?.activeSessionId : nil,
            isOnline: online,
            isWorking: online && session?.activity == "working",
            lastActivityAt: online
                ? session?.lastActivityAt
                : offlineLastActivity(entry.sessionId)
        )
    }
    let renames = entries.flatMap { entry in
        entry.previousNames.map { Rename(from: $0, to: entry.name) }
    }
    return (bots, renames)
}

/// What one refresh produced, and what went wrong if anything did.
public struct RosterSnapshot: Equatable, Sendable {
    public let bots: [Bot]
    /// Renames the current roster implies (A6); the caller migrates its
    /// state records with `AppState.applyRenames`.
    public let renames: [Rename]
    public let fetchedAt: Date
    public let failure: RosterFailure?

    public init(bots: [Bot], renames: [Rename], fetchedAt: Date, failure: RosterFailure? = nil) {
        self.bots = bots
        self.renames = renames
        self.fetchedAt = fetchedAt
        self.failure = failure
    }
}

public enum RosterFailure: Equatable, Sendable, CustomStringConvertible {
    case fleetFileUnreadable(String)
    case daemonUnreachable(String)

    public var description: String {
        switch self {
        case let .fleetFileUnreadable(reason):
            return "fleet.json is unreadable: \(reason)"
        case let .daemonUnreachable(reason):
            return "daemon unreachable: \(reason)"
        }
    }
}

/// Merges `fleet.json` with the daemon session list on demand. On any error
/// the last good bots and renames are kept and the failure is reported (A4),
/// so the sidebar never goes blank because the daemon hiccuped.
public final class RosterService: @unchecked Sendable {
    public let fleetFile: FleetFile
    public let lister: any SessionLister
    /// Last-activity time for offline bots, keyed by session id
    /// (transcript-file mtime in production).
    public let offlineLastActivity: @Sendable (String) -> Date?

    private let lock = NSLock()
    private var lastGoodBots: [Bot] = []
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
        let entries: [FleetEntry]
        do {
            entries = try fleetFile.load()
        } catch {
            return keepLastGood(.fleetFileUnreadable(String(describing: error)))
        }
        let sessions: [DaemonSessionInfo]
        do {
            sessions = try await lister.listSessions()
        } catch {
            return keepLastGood(.daemonUnreachable(String(describing: error)))
        }
        let merged = mergeRoster(entries: entries, sessions: sessions, offlineLastActivity: offlineLastActivity)
        lock.withLock {
            lastGoodBots = merged.bots
            lastGoodRenames = merged.renames
        }
        return RosterSnapshot(bots: merged.bots, renames: merged.renames, fetchedAt: Date())
    }

    private func keepLastGood(_ failure: RosterFailure) -> RosterSnapshot {
        let (bots, renames) = lock.withLock { (lastGoodBots, lastGoodRenames) }
        return RosterSnapshot(bots: bots, renames: renames, fetchedAt: Date(), failure: failure)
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

    /// Start the loop; idempotent. The first refresh runs immediately.
    public func start() {
        let alreadyRunning = lock.withLock { loopTask != nil }
        guard !alreadyRunning else { return }
        let task = Task { [weak self] in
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
        lock.withLock {
            if loopTask == nil {
                loopTask = task
            } else {
                task.cancel()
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
