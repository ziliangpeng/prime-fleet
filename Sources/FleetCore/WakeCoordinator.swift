/// Wake state and logic shared by the sidebar wake button and send-on-offline
/// (issues #48, #62; refactor issue #82): which rows have a wake in flight, the
/// last wake error per row, and the post-wake online overlay that bridges
/// roster lag. `FleetViewModel` forwards to this type; the follow-up selection
/// dwell wake (#83) touches this file only.
///
/// The actual daemon call stays one function — the injected `openSavedSession`
/// closure (the production `SessionSender`) — so unit tests inject a fake and
/// no real daemon is ever contacted.
import Foundation
import Observation

@MainActor
@Observable
public final class WakeCoordinator {
    /// How long a successful wake's online overlay survives roster refreshes
    /// that still list the row offline (list lag). Long enough to bridge a
    /// few slow refresh cycles (#62); the row drops back to offline only if
    /// the roster keeps denying it for this long.
    ///
    /// Accepted tradeoff (issue #66): a wake whose worker dies immediately
    /// still shows online for up to this long.
    public static let overlayGrace: TimeInterval = 30

    /// A successful wake: the live id to attach to, and when it happened.
    private struct RecentlyWoken {
        let sessionId: String
        let activeSessionId: String
        let wokenAt: Date
    }

    /// Rows with a wake in flight: the wake button shows a spinner and a
    /// second wake is ignored.
    public private(set) var wakingEntries: Set<SidebarEntryID> = []
    /// Error of the last failed wake of a row (the wake button's dismissible
    /// error icon, issue #48).
    public private(set) var wakeErrorByEntry: [SidebarEntryID: String] = [:]
    /// Post-wake overlay per row: the woken live state until the roster
    /// confirms the row online.
    private var recentlyWoken: [SidebarEntryID: RecentlyWoken] = [:]

    private let openSavedSession: @Sendable (String) async throws -> String
    private let sessionPath: @Sendable (String) -> String
    private let now: @Sendable () -> Date

    public init(
        openSavedSession: @escaping @Sendable (String) async throws -> String,
        sessionPath: @escaping @Sendable (String) -> String,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.openSavedSession = openSavedSession
        self.sessionPath = sessionPath
        self.now = now
    }

    // MARK: - Per-row queries

    public func isWaking(_ id: SidebarEntryID) -> Bool {
        wakingEntries.contains(id)
    }

    public func wakeError(for id: SidebarEntryID) -> String? {
        wakeErrorByEntry[id]
    }

    /// Dismiss the row's wake error (issue #48).
    public func clearWakeError(for id: SidebarEntryID) {
        wakeErrorByEntry.removeValue(forKey: id)
    }

    // MARK: - Wake lifecycle

    /// Start a wake from the wake button: ignored while one is in flight, and
    /// clears the row's stale wake error so it starts clean. Returns false
    /// when the wake was ignored.
    public func beginWake(_ id: SidebarEntryID) -> Bool {
        guard !wakingEntries.contains(id) else { return false }
        wakingEntries.insert(id)
        wakeErrorByEntry.removeValue(forKey: id)
        return true
    }

    /// Mark the row waking without touching its wake error — the send path
    /// keeps any wake error and reports its own failures as send errors.
    public func markWaking(_ id: SidebarEntryID) {
        wakingEntries.insert(id)
    }

    /// End a wake, successful or not.
    public func endWake(_ id: SidebarEntryID) {
        wakingEntries.remove(id)
    }

    /// Record a failed wake's dismissible error on the row.
    public func recordFailure(_ id: SidebarEntryID, message: String) {
        wakeErrorByEntry[id] = message
    }

    /// The one wake step, shared by send-on-offline (P6) and the sidebar's
    /// wake button (#48): open the entry's saved session through the daemon
    /// (`create` with the session file — the daemon list row's
    /// `sessionFile` for sessions, the transcript path for bots) and record
    /// the live id for the roster overlay. Returns the live `activeSessionId`.
    public func wake(entry: SidebarEntry) async throws -> String {
        let path = entry.savedSessionPath ?? sessionPath(entry.sessionId)
        let wokenId = try await openSavedSession(path)
        recentlyWoken[entry.listID] = RecentlyWoken(
            sessionId: entry.sessionId,
            activeSessionId: wokenId,
            wokenAt: now()
        )
        return wokenId
    }

    // MARK: - Rekey

    /// Move a row's wake state to a new key (bot rename; a rebirth's new
    /// session id is handled by `applyingOverlay`).
    public func rekey(from old: SidebarEntryID, to new: SidebarEntryID) {
        if let wakeErr = wakeErrorByEntry.removeValue(forKey: old), wakeErrorByEntry[new] == nil {
            wakeErrorByEntry[new] = wakeErr
        }
        if wakingEntries.remove(old) != nil {
            wakingEntries.insert(new)
        }
        if let woken = recentlyWoken.removeValue(forKey: old), recentlyWoken[new] == nil {
            recentlyWoken[new] = woken
        }
    }

    // MARK: - Roster overlay

    /// Overlay a just-woken row's live state onto a fresh roster snapshot
    /// until the next refresh confirms it, and drop the overlay when a
    /// rebirth changed the session id (P2, #62).
    public func applyingOverlay(
        list: SidebarListKind,
        previous: [String: SidebarEntry],
        next: [String: SidebarEntry]
    ) -> [String: SidebarEntry] {
        var result = next
        let currentTime = now()
        for (key, entry) in result {
            let id = SidebarEntryID(list, key)
            if let old = previous[key], old.sessionId != entry.sessionId {
                recentlyWoken.removeValue(forKey: id)
            }
            if let woken = recentlyWoken[id] {
                if entry.isOnline {
                    recentlyWoken.removeValue(forKey: id)
                } else if entry.sessionId == woken.sessionId
                    && (wakingEntries.contains(id)
                        || currentTime.timeIntervalSince(woken.wokenAt) < Self.overlayGrace)
                {
                    result[key] = entry.withLiveState(
                        activeSessionId: woken.activeSessionId,
                        isOnline: true,
                        isWorking: entry.isWorking,
                        lastActivityAt: entry.lastActivityAt ?? woken.wokenAt
                    )
                } else if !wakingEntries.contains(id) {
                    recentlyWoken.removeValue(forKey: id)
                }
            }
        }
        return result
    }
}
