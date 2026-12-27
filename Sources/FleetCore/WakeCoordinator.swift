/// Wake state and logic shared by waking paths (issues #48, #62, #82, #83,
/// #97): which rows have a wake in flight, the last wake error per row, the
/// post-wake online overlay that bridges roster lag, and the 1 s selection
/// dwell that wakes an offline row the user stays on — its remaining seconds
/// count down live while the row stays selected. `FleetViewModel`
/// forwards selection changes to this type; views only render its state.
///
/// The actual daemon call stays one function — the injected `openSavedSession`
/// closure (the production `SessionSender`) — so unit tests inject a fake and
/// no real daemon is ever contacted. The dwell timer sleeps through the
/// injected `sleep` and checks the injected clock, so tests never wait in
/// real time.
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

    /// How long the user must stay on a selected offline row before it is
    /// woken (issues #83, #265). Quick scanning (mouse or arrow keys) resets
    /// the timer with every selection, so nothing wakes.
    public static let dwellDuration: TimeInterval = 1

    /// One step of the dwell countdown (issue #97): the dwell sleeps this
    /// slice at a time instead of its whole duration, so the remaining
    /// seconds update live while the user stays on the row.
    public static let dwellTick: TimeInterval = 1

    /// A successful wake: the live id to attach to, and when it happened.
    private struct RecentlyWoken {
        let sessionId: String
        let activeSessionId: String
        let wokenAt: Date
    }

    /// Rows with a wake in flight: a second wake is ignored.
    public private(set) var wakingEntries: Set<SidebarEntryID> = []
    /// Error of the last failed wake of a row, shown in the conversation
    /// area with a Retry button (issues #48, #83).
    public private(set) var wakeErrorByEntry: [SidebarEntryID: String] = [:]
    /// Post-wake overlay per row: the woken live state until the roster
    /// confirms the row online.
    private var recentlyWoken: [SidebarEntryID: RecentlyWoken] = [:]

    /// The row the user is staying on and its dwell start, or `nil` (#83).
    private struct PendingDwell {
        let id: SidebarEntryID
        let entry: SidebarEntry
        let startedAt: Date
    }
    private var pendingDwell: PendingDwell?
    private var dwellTask: Task<Void, Never>?
    /// Seconds still to go in the pending dwell's countdown (issue #97),
    /// `nil` when no dwell is pending.
    private var dwellRemainingSeconds: Int?

    private let openSavedSession: @Sendable (String) async throws -> String
    private let sessionPath: @Sendable (String) -> String
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    /// Fired when the dwell elapses and the row still qualifies: wake it at
    /// once through the same single wake path a send uses. The view model
    /// injects this after its own init.
    public var onDwellElapsed: (@MainActor (SidebarEntry) async -> Void)?

    enum DwellEvent { case started, elapsed, cancelled }
    var observeDwell: ((DwellEvent) -> Void)?

    public init(
        openSavedSession: @escaping @Sendable (String) async throws -> String,
        sessionPath: @escaping @Sendable (String) -> String,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    ) {
        self.openSavedSession = openSavedSession
        self.sessionPath = sessionPath
        self.now = now
        self.sleep = sleep
    }

    // MARK: - Per-row queries

    public func isWaking(_ id: SidebarEntryID) -> Bool {
        wakingEntries.contains(id)
    }

    public func wakeError(for id: SidebarEntryID) -> String? {
        wakeErrorByEntry[id]
    }

    // MARK: - Selection dwell (issue #83)

    /// True while the user has been staying on this offline row and its wake
    /// is still counting down (the conversation area's "Waking in N s…"
    /// note, issues #83 and #97).
    public func isDwelling(_ id: SidebarEntryID) -> Bool {
        pendingDwell?.id == id
    }

    /// The seconds still to go in this row's dwell countdown (issue #97):
    /// `dwellDuration` → … → 1 while the user stays on the row, `nil` for
    /// any other row or once the dwell fired or was cancelled (the wake's
    /// own "Waking…" state takes over).
    public func dwellRemainingSeconds(for id: SidebarEntryID) -> Int? {
        guard pendingDwell?.id == id else { return nil }
        return dwellRemainingSeconds
    }

    /// The user selected `entry` (or nothing) in the visible list: start the
    /// dwell when the row is offline and no wake is in flight, otherwise drop
    /// any pending dwell. Selecting another row, an online row, or nothing
    /// cancels; re-selecting a row with a wake error starts a fresh dwell (a
    /// new user intent), which the wake itself clears. Called on explicit
    /// selection — a click, the arrow keys, Cmd+1–9 — and on switching the
    /// visible list (the newly shown selection counts as selected).
    public func select(entry: SidebarEntry?) {
        guard let entry, !entry.isOnline, !wakingEntries.contains(entry.listID) else {
            cancelDwell()
            return
        }
        if pendingDwell?.id == entry.listID { return }
        beginDwell(for: entry)
    }

    /// A roster refresh re-reported the visible selection: cancel a pending
    /// dwell whose row came online or vanished, and keep one whose row is
    /// still offline (the timer is not restarted). Never starts a dwell — a
    /// selection restored at launch or repaired by a refresh is not a user
    /// stay, and a failed wake must not auto-retry (#83).
    public func rosterRefreshed(selectedEntry: SidebarEntry?) {
        guard let dwell = pendingDwell else { return }
        guard let entry = selectedEntry, entry.listID == dwell.id, !entry.isOnline else {
            cancelDwell()
            return
        }
    }

    /// Drop the pending dwell (it never fires afterwards).
    public func cancelDwell() {
        if pendingDwell != nil { observeDwell?(.cancelled) }
        pendingDwell = nil
        dwellTask?.cancel()
        dwellTask = nil
        dwellRemainingSeconds = nil
    }

    private func beginDwell(for entry: SidebarEntry) {
        cancelDwell()
        let startedAt = now()
        let dwellID = entry.listID
        pendingDwell = PendingDwell(id: dwellID, entry: entry, startedAt: startedAt)
        observeDwell?(.started)
        dwellRemainingSeconds = Self.remainingDwellSeconds(elapsed: 0)
        let sleep = self.sleep
        dwellTask = Task { [weak self] in
            // The dwell sleeps one tick at a time so the shown seconds count
            // down live (issue #97) instead of jumping straight to the wake.
            var slept: TimeInterval = 0
            while true {
                do {
                    try await sleep(Self.dwellTick)
                } catch {
                    return  // the dwell was cancelled
                }
                slept += Self.dwellTick
                guard let self, !Task.isCancelled,
                    let dwell = self.pendingDwell, dwell.id == dwellID,
                    !self.wakingEntries.contains(dwell.id)
                else { return }
                // The injected clock decides whether the dwell really
                // elapsed (a sleep that returns early wakes nothing); a
                // dwell that did not elapse dies instead of firing later.
                let elapsed = self.now().timeIntervalSince(dwell.startedAt)
                guard elapsed + 0.001 >= slept else {
                    self.endDwell(.cancelled)
                    return
                }
                if elapsed + 0.001 >= Self.dwellDuration {
                    self.endDwell(.elapsed)
                    await self.onDwellElapsed?(dwell.entry)
                    return
                }
                self.dwellRemainingSeconds = Self.remainingDwellSeconds(elapsed: elapsed)
            }
        }
    }

    /// Clear the pending dwell without firing it (it elapsed, died or was
    /// replaced) and reset the countdown.
    private func endDwell(_ event: DwellEvent) {
        observeDwell?(event)
        pendingDwell = nil
        dwellTask = nil
        dwellRemainingSeconds = nil
    }

    /// Whole seconds still to show for `elapsed` seconds of the dwell.
    private static func remainingDwellSeconds(elapsed: TimeInterval) -> Int {
        Int(((dwellDuration - elapsed) / dwellTick).rounded(.up))
    }

    // MARK: - Wake lifecycle

    /// Start a wake at once (a dwell that elapsed, or Retry in the
    /// conversation area): ignored while one is in flight, and clears the
    /// row's stale wake error so it starts clean. Returns false when the
    /// wake was ignored.
    public func beginWake(_ id: SidebarEntryID) -> Bool {
        guard !wakingEntries.contains(id) else { return false }
        if pendingDwell?.id == id { cancelDwell() }
        wakingEntries.insert(id)
        wakeErrorByEntry.removeValue(forKey: id)
        return true
    }

    /// Mark the row waking without touching its wake error — the send path
    /// keeps any wake error and reports its own failures as send errors.
    /// A pending dwell for the row dies with it: the send wakes the row at
    /// once, so the dwell firing later must not open a second wake (#83).
    public func markWaking(_ id: SidebarEntryID) {
        if pendingDwell?.id == id { cancelDwell() }
        wakingEntries.insert(id)
    }

    /// End a wake, successful or not.
    public func endWake(_ id: SidebarEntryID) {
        wakingEntries.remove(id)
    }

    /// Record a failed wake's error on the row (shown with Retry).
    public func recordFailure(_ id: SidebarEntryID, message: String) {
        wakeErrorByEntry[id] = message
    }

    /// The one wake step, shared by send-on-offline (requirements/system/waking.md), the dwell wake and
    /// its Retry (#83): open the entry's saved session through the daemon
    /// (`create` with the session file — the daemon list row's
    /// `sessionFile` for sessions, the transcript path for bots) and record
    /// the live id for the roster overlay. When `isCurrent()` is false the
    /// wake is no longer the row's current one, so it skips the overlay; the
    /// live id is still returned for the caller's identity checks. Returns
    /// the live `activeSessionId`.
    public func wake(entry: SidebarEntry, isCurrent: () -> Bool = { true }) async throws -> String {
        let path = entry.savedSessionPath ?? sessionPath(entry.sessionId)
        let wokenId = try await openSavedSession(path)
        if isCurrent() {
            recentlyWoken[entry.listID] = RecentlyWoken(
                sessionId: entry.sessionId,
                activeSessionId: wokenId,
                wokenAt: now()
            )
        }
        return wokenId
    }

    // MARK: - Rekey

    /// Move a row's wake state to a new key (bot rename; a rebirth's new
    /// session id is handled by `applyingOverlay`). A pending dwell of the
    /// renamed row is dropped — its captured entry is stale.
    public func rekey(from old: SidebarEntryID, to new: SidebarEntryID) {
        if pendingDwell?.id == old { cancelDwell() }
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
    /// rebirth changed the session id (requirements/system/identity.md, #62).
    public func applyingOverlay(
        list: SidebarListKind,
        previous: [String: SidebarEntry],
        next: [String: SidebarEntry]
    ) -> [String: SidebarEntry] {
        var result = next
        let currentTime = now()
        for (key, entry) in next {
            let id = SidebarEntryID(list, key)
            let old = previous[key]
            let sessionChanged = old.map { $0.sessionId != entry.sessionId } ?? false
            if sessionChanged {
                recentlyWoken.removeValue(forKey: id)
            }
            // The previous row may already be online if the failure arrived after recovery.
            if wakeErrorByEntry[id] != nil, entry.isOnline || old?.isOnline == true || sessionChanged {
                wakeErrorByEntry.removeValue(forKey: id)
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
