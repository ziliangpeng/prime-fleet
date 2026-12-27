import Foundation
import Testing
@testable import FleetCore

// Focused unit tests for the WakeCoordinator (issues #82, #83, #97): the
// wake lifecycle (a second wake while one is in flight is ignored, errors
// are set on failure and cleared on retry), the post-wake online overlay with
// its grace period and rebirth drop, rekey, and the 1 s selection dwell
// with its live countdown (issues #97, #265) and its cancel rules. The
// daemon call is the injected closure (a fake) and the dwell sleeps through
// an injected gate or clock-advancing fake on an injected clock, so no test
// waits in real time; no real daemon is ever contacted.

private func offlineEntry(
    key: String = "bot-gamma",
    list: SidebarListKind = .bots,
    sessionId: String = "fake-session-gamma",
    savedSessionPath: String? = nil
) -> SidebarEntry {
    SidebarEntry(
        kind: list,
        key: key,
        sessionId: sessionId,
        isOnline: false,
        savedSessionPath: savedSessionPath
    )
}

/// Fake `openSavedSession` (the coordinator's injected daemon call): records
/// the paths it was asked to open and returns a fixed result.
private final class FakeOpener: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []
    private var result: Result<String, Error>

    init(result: Result<String, Error> = .success("woken-session-1")) {
        self.result = result
    }

    func recordedPaths() -> [String] {
        lock.withLock { paths }
    }

    func open(sessionPath: String) async throws -> String {
        let result: Result<String, Error> = lock.withLock {
            paths.append(sessionPath)
            return self.result
        }
        return try result.get()
    }
}

private final class MutableClock: @unchecked Sendable {
    var date = Date(timeIntervalSince1970: 1_700_000_000)
}

/// Fake `sleep` (the coordinator's injected dwell timer, #83): records the
/// requested duration and suspends until the test opens the gate, so dwell
/// tests never wait in real time. Cancelling the task (a cancelled dwell)
/// throws out of the poll loop.
private final class GateSleep: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false
    private var durations: [TimeInterval] = []

    func sleep(seconds: TimeInterval) async throws {
        lock.withLock { durations.append(seconds) }
        while !lock.withLock({ open }) {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    func openGate() {
        lock.withLock { open = true }
    }

    func recordedDurations() -> [TimeInterval] {
        lock.withLock { durations }
    }
}

/// Fake `sleep` + `now` pair for the countdown tests (issue #97): a sleep
/// call advances the shared clock by the requested tick and then suspends
/// until the test releases it (`releaseOneTick`), one tick at a time — so
/// the test observes each countdown step deterministically, with no
/// real-time wait. Cancelling the dwell task throws out of the suspension.
private final class TickSleepClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_700_000_000)
    private var durations: [TimeInterval] = []
    private var waiting: Set<Int> = []
    private var released: Set<Int> = []
    /// Releases banked while no tick is suspended: the next tick to arrive
    /// consumes one instead of suspending (a burst of releases must not be
    /// lost while the dwell task waits for its next main-actor hop).
    private var credits = 0

    func now() -> Date {
        lock.withLock { date }
    }

    func sleep(seconds: TimeInterval) async throws {
        let ticket = lock.withLock { () -> Int in
            durations.append(seconds)
            date = date.addingTimeInterval(seconds)
            let ticket = durations.count
            waiting.insert(ticket)
            return ticket
        }
        // A cancelled dwell task throws out of the poll loop; its ticket
        // leaves the waiting set either way, so a release never goes to a
        // dead tick.
        defer { lock.withLock { _ = waiting.remove(ticket) } }
        while true {
            let ready = lock.withLock { () -> Bool in
                if released.contains(ticket) { return true }
                if credits > 0 {
                    credits -= 1
                    return true
                }
                return false
            }
            if ready { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    /// Let one tick pass: wake the oldest suspended tick, or bank the
    /// release for the next tick to arrive.
    func releaseOneTick() {
        lock.withLock {
            if let first = waiting.min() {
                released.insert(first)
                waiting.remove(first)
            } else {
                credits += 1
            }
        }
    }

    /// How many tick sleeps are currently suspended (tests wait for a
    /// cancelled dwell's tick to clean up before releasing the next).
    func suspendedTickCount() -> Int {
        lock.withLock { waiting.count }
    }

    func recordedDurations() -> [TimeInterval] {
        lock.withLock { durations }
    }
}

/// Waits a short real-time span for a main-actor condition (the dwell task
/// needs a main-actor hop after the gate opens); nothing here waits out a
/// dwell duration.
private func waitBriefly(
    timeout: TimeInterval = 2,
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() {
            return true
        }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return await condition()
}

// MARK: - Wake lifecycle

@Test @MainActor func secondWakeWhileOneIsInFlightIsIgnored() {
    let coordinator = WakeCoordinator(
        openSavedSession: { _ in "woken-session-1" },
        sessionPath: { sessionId in "/tmp/agent/sessions/\(sessionId).jsonl" }
    )
    let id = SidebarEntryID(.bots, "bot-gamma")

    #expect(coordinator.beginWake(id))
    #expect(coordinator.isWaking(id))
    // A second wake while one is in flight is ignored.
    #expect(!coordinator.beginWake(id))

    coordinator.endWake(id)
    #expect(!coordinator.isWaking(id))
    #expect(coordinator.beginWake(id))
}

@Test @MainActor func markWakingKeepsAWakeErrorForTheSendPath() {
    // The send path marks the row waking without clearing its wake error —
    // its failures are reported as send errors instead.
    let coordinator = WakeCoordinator(
        openSavedSession: { _ in "woken-session-1" },
        sessionPath: { _ in "/tmp/saved.jsonl" }
    )
    let id = SidebarEntryID(.sessions, "fake-session-saved")
    coordinator.recordFailure(id, message: "boom")

    coordinator.markWaking(id)
    #expect(coordinator.isWaking(id))
    #expect(coordinator.wakeError(for: id) == "boom")

    coordinator.endWake(id)
    #expect(coordinator.wakeError(for: id) == "boom")
}

@Test @MainActor func wakeFailureSetsAnErrorAndARetryClearsIt() async {
    let opener = FakeOpener(result: .failure(DaemonClient.ClientError.daemonRefusal("create", "no such file")))
    let coordinator = WakeCoordinator(
        openSavedSession: { try await opener.open(sessionPath: $0) },
        sessionPath: { sessionId in "/tmp/agent/sessions/\(sessionId).jsonl" }
    )
    let id = SidebarEntryID(.bots, "bot-gamma")

    coordinator.beginWake(id)
    await #expect(throws: (any Error).self) {
        _ = try await coordinator.wake(entry: offlineEntry())
    }
    coordinator.endWake(id)
    coordinator.recordFailure(id, message: "no such file")
    #expect(coordinator.wakeError(for: id) == "no such file")

    // Retrying clears the error before the new attempt.
    #expect(coordinator.beginWake(id))
    #expect(coordinator.wakeError(for: id) == nil)
}

@Test @MainActor func wakeOpensTheEntrySavedSessionPathOrDerivedTranscriptPath() async throws {
    let opener = FakeOpener()
    let coordinator = WakeCoordinator(
        openSavedSession: { try await opener.open(sessionPath: $0) },
        sessionPath: { sessionId in "/tmp/agent/sessions/\(sessionId).jsonl" }
    )

    // A session row wakes through the daemon list row's sessionFile.
    let wokenFromDaemonRow = try await coordinator.wake(
        entry: offlineEntry(
            key: "fake-session-saved",
            list: .sessions,
            savedSessionPath: "/tmp/fake-sessions/fake-session-saved.jsonl"
        )
    )
    #expect(wokenFromDaemonRow == "woken-session-1")

    // A bot row derives the path from its transcript path.
    _ = try await coordinator.wake(entry: offlineEntry())
    #expect(opener.recordedPaths() == [
        "/tmp/fake-sessions/fake-session-saved.jsonl",
        "/tmp/agent/sessions/fake-session-gamma.jsonl",
    ])
}

// MARK: - Wake failure and roster observations

@Test @MainActor func sameSessionOfflineRefreshKeepsTheWakeFailureUntilOnline() {
    let coordinator = WakeCoordinator(openSavedSession: { _ in "live-gamma" }, sessionPath: { _ in "/tmp/fake.jsonl" })
    let entry = offlineEntry()
    let rows = [entry.key: entry]
    coordinator.recordFailure(entry.listID, message: "refused")

    _ = coordinator.applyingOverlay(list: .bots, previous: rows, next: rows)
    #expect(coordinator.wakeError(for: entry.listID) == "refused")

    let online = entry.withLiveState(
        activeSessionId: "live-gamma", isOnline: true, isWorking: false, lastActivityAt: nil
    )
    _ = coordinator.applyingOverlay(list: .bots, previous: rows, next: [entry.key: online])
    #expect(coordinator.wakeError(for: entry.listID) == nil)
}

@Test @MainActor func wakeFailureExpiresOnVerifiedSameKeyReplacementOnly() {
    let coordinator = WakeCoordinator(openSavedSession: { _ in "live-gamma" }, sessionPath: { _ in "/tmp/fake.jsonl" })
    let entry = offlineEntry()
    let other = offlineEntry(key: "bot-delta", sessionId: "fake-session-delta")
    let sameKeyOtherList = SidebarEntryID(.longRunning, entry.key)
    coordinator.recordFailure(entry.listID, message: "old session refusal")
    coordinator.recordFailure(other.listID, message: "other row refusal")
    coordinator.recordFailure(sameKeyOtherList, message: "other list refusal")

    // An absent row does not establish whether it has been replaced.
    _ = coordinator.applyingOverlay(list: .bots, previous: [entry.key: entry], next: [:])
    _ = coordinator.applyingOverlay(list: .bots, previous: [:], next: [entry.key: entry])
    #expect(coordinator.wakeError(for: entry.listID) == "old session refusal")

    let replacement = offlineEntry(sessionId: "fake-session-gamma-2")
    _ = coordinator.applyingOverlay(
        list: .bots, previous: [entry.key: entry, other.key: other], next: [entry.key: replacement, other.key: other]
    )
    #expect(coordinator.wakeError(for: entry.listID) == nil)
    #expect(coordinator.wakeError(for: other.listID) == "other row refusal")
    #expect(coordinator.wakeError(for: sameKeyOtherList) == "other list refusal")
}

@Test @MainActor func lateWakeFailureExpiresWhenLastRosterRowWasOnline() {
    let coordinator = WakeCoordinator(openSavedSession: { _ in "live-gamma" }, sessionPath: { _ in "/tmp/fake.jsonl" })
    let entry = offlineEntry()
    let online = entry.withLiveState(
        activeSessionId: "live-gamma", isOnline: true, isWorking: false, lastActivityAt: nil
    )
    #expect(coordinator.beginWake(entry.listID))
    let observedOnline = coordinator.applyingOverlay(
        list: .bots, previous: [entry.key: entry], next: [entry.key: online]
    )
    coordinator.recordFailure(entry.listID, message: "late refusal")
    coordinator.endWake(entry.listID)
    _ = coordinator.applyingOverlay(list: .bots, previous: observedOnline, next: [entry.key: entry])
    #expect(coordinator.wakeError(for: entry.listID) == nil)
}

// MARK: - Post-wake overlay

@Test @MainActor func overlayBridgesRosterLagAndExpiresAfterTheGracePeriod() async throws {
    let clock = MutableClock()
    let coordinator = WakeCoordinator(
        openSavedSession: { _ in "woken-session-1" },
        sessionPath: { _ in "/tmp/saved.jsonl" },
        now: { clock.date }
    )
    let id = SidebarEntryID(.bots, "bot-gamma")
    let entry = offlineEntry()

    _ = try await coordinator.wake(entry: entry)

    // The roster still lists the row offline: the overlay bridges it.
    var rows = coordinator.applyingOverlay(list: .bots, previous: [:], next: [entry.key: entry])
    #expect(rows[entry.key]?.isOnline == true)
    #expect(rows[entry.key]?.activeSessionId == "woken-session-1")

    // Still inside the grace period (one second short of it).
    clock.date = clock.date.addingTimeInterval(WakeCoordinator.overlayGrace - 1)
    rows = coordinator.applyingOverlay(list: .bots, previous: [:], next: [entry.key: entry])
    #expect(rows[entry.key]?.isOnline == true)

    // Past the grace period the row admits the roster's verdict: offline.
    clock.date = clock.date.addingTimeInterval(1)
    rows = coordinator.applyingOverlay(list: .bots, previous: [:], next: [entry.key: entry])
    #expect(rows[entry.key]?.isOnline == false)

    // The overlay does not come back once expired.
    rows = coordinator.applyingOverlay(list: .bots, previous: [:], next: [entry.key: entry])
    #expect(rows[entry.key]?.isOnline == false)
}

@Test @MainActor func overlayDropsOnceTheRosterConfirmsTheRowOnline() async throws {
    let coordinator = WakeCoordinator(
        openSavedSession: { _ in "woken-session-1" },
        sessionPath: { _ in "/tmp/saved.jsonl" }
    )
    let entry = offlineEntry()
    _ = try await coordinator.wake(entry: entry)

    // A refresh that lists the row online ends the overlay for good, even
    // if a later lagging refresh lists it offline again.
    let online = entry.withLiveState(
        activeSessionId: "woken-session-1",
        isOnline: true,
        isWorking: false,
        lastActivityAt: nil
    )
    var rows = coordinator.applyingOverlay(list: .bots, previous: [:], next: [entry.key: online])
    #expect(rows[entry.key]?.isOnline == true)

    rows = coordinator.applyingOverlay(list: .bots, previous: [entry.key: online], next: [entry.key: entry])
    #expect(rows[entry.key]?.isOnline == false)
}

@Test @MainActor func rebirthDropsTheOverlayOfTheOldSession() async throws {
    let clock = MutableClock()
    let coordinator = WakeCoordinator(
        openSavedSession: { _ in "woken-session-1" },
        sessionPath: { _ in "/tmp/saved.jsonl" },
        now: { clock.date }
    )
    let id = SidebarEntryID(.bots, "bot-gamma")
    let entry = offlineEntry()
    _ = try await coordinator.wake(entry: entry)

    // A rebirth (same key, new session id) drops the woken state (requirements/system/identity.md).
    let reborn = offlineEntry(sessionId: "fake-session-gamma-2")
    let rows = coordinator.applyingOverlay(list: .bots, previous: [entry.key: entry], next: [entry.key: reborn])
    #expect(rows[entry.key]?.isOnline == false)
    #expect(rows[entry.key]?.activeSessionId == nil)
}

@Test @MainActor func rebirthBetweenSnapshotsDropsAnOverlayMatchingTheNewSession() async throws {
    // Pins the rebirth check in `applyingOverlay` (found missing by the
    // #84 review): the snapshot pair, not the woken record, detects the
    // rebirth. A wake performed on the reborn session (the roster still
    // showed the old session id at the previous snapshot, and the wake used
    // the reborn entry) must still drop: woken state never survives a
    // session-id change between snapshots.
    let clock = MutableClock()
    let coordinator = WakeCoordinator(
        openSavedSession: { _ in "woken-session-1" },
        sessionPath: { _ in "/tmp/saved.jsonl" },
        now: { clock.date }
    )
    let old = offlineEntry(sessionId: "fake-session-gamma")
    let reborn = offlineEntry(sessionId: "fake-session-gamma-2")

    // The wake recorded the reborn session id, which matches the fresh row.
    _ = try await coordinator.wake(entry: reborn)

    let rows = coordinator.applyingOverlay(
        list: .bots,
        previous: [old.key: old],
        next: [reborn.key: reborn]
    )
    #expect(rows[reborn.key]?.isOnline == false)
    #expect(rows[reborn.key]?.activeSessionId == nil)
}

// MARK: - Rekey

@Test @MainActor func rekeyMovesWakeStateToTheNewKey() async throws {
    let clock = MutableClock()
    let coordinator = WakeCoordinator(
        openSavedSession: { _ in "woken-session-1" },
        sessionPath: { _ in "/tmp/saved.jsonl" },
        now: { clock.date }
    )
    let old = SidebarEntryID(.bots, "bot-gamma")
    let new = SidebarEntryID(.bots, "bot-gamma-2")

    coordinator.beginWake(old)
    coordinator.recordFailure(old, message: "boom")
    coordinator.endWake(old)
    let entry = offlineEntry()
    _ = try await coordinator.wake(entry: entry)

    coordinator.rekey(from: old, to: new)

    #expect(coordinator.wakeError(for: old) == nil)
    #expect(!coordinator.isWaking(old))
    #expect(coordinator.wakeError(for: new) == "boom")

    // The overlay followed the new key, not the old one.
    var rows = coordinator.applyingOverlay(list: .bots, previous: [:], next: [entry.key: entry])
    #expect(rows[entry.key]?.isOnline == false)

    let renamed = offlineEntry(key: "bot-gamma-2")
    rows = coordinator.applyingOverlay(list: .bots, previous: [:], next: [renamed.key: renamed])
    #expect(rows[renamed.key]?.isOnline == true)
}


// MARK: - Selection dwell (issue #83)

@Test @MainActor func dwellFiresOnceAfterTheFullDuration() async throws {
    let clock = MutableClock()
    let gate = GateSleep()
    let coordinator = WakeCoordinator(
        openSavedSession: { _ in "woken-session-1" },
        sessionPath: { _ in "/tmp/saved.jsonl" },
        now: { clock.date },
        sleep: { try await gate.sleep(seconds: $0) }
    )
    var elapsed: [SidebarEntryID] = []
    coordinator.onDwellElapsed = { entry in elapsed.append(entry.listID) }
    let entry = offlineEntry()

    coordinator.select(entry: entry)
    #expect(coordinator.isDwelling(entry.listID))

    // The full dwell duration elapses (the injected clock), then the sleep
    // returns: the row is woken at once, exactly once.
    clock.date = clock.date.addingTimeInterval(WakeCoordinator.dwellDuration)
    gate.openGate()
    let fired = await waitBriefly { !elapsed.isEmpty && !coordinator.isDwelling(entry.listID) }
    #expect(fired)
    #expect(elapsed == [entry.listID])
    // The dwell sleeps one tick at a time (issue #97); with the whole
    // duration already on the clock, the first tick returns into an
    // elapsed dwell and fires at once.
    #expect(gate.recordedDurations() == [WakeCoordinator.dwellTick])
    #expect(!coordinator.isDwelling(entry.listID))
    #expect(coordinator.dwellRemainingSeconds(for: entry.listID) == nil)
}

@Test @MainActor func dwellShowsItsCountdownThenWakes() async throws {
    // Issue #97: the shown seconds count down as the dwell's 1 s ticks pass
    // on the injected clock, then the wake fires. With the 1 s dwell (#265)
    // the countdown holds its single remaining second for one tick.
    let time = TickSleepClock()
    let coordinator = WakeCoordinator(
        openSavedSession: { _ in "woken-session-1" },
        sessionPath: { _ in "/tmp/saved.jsonl" },
        now: { time.now() },
        sleep: { try await time.sleep(seconds: $0) }
    )
    var elapsed: [SidebarEntryID] = []
    coordinator.onDwellElapsed = { entry in elapsed.append(entry.listID) }
    let entry = offlineEntry()

    coordinator.select(entry: entry)
    let started = await waitBriefly { time.recordedDurations() == [WakeCoordinator.dwellTick] }
    #expect(started)
    #expect(coordinator.isDwelling(entry.listID))
    #expect(coordinator.dwellRemainingSeconds(for: entry.listID) == Int(WakeCoordinator.dwellDuration))

    // The dwell's single tick elapses it: the row wakes once and the
    // countdown is gone (the wake's own state takes over).
    time.releaseOneTick()
    let fired = await waitBriefly { !elapsed.isEmpty && !coordinator.isDwelling(entry.listID) }
    #expect(fired)
    #expect(elapsed == [entry.listID])
    #expect(time.recordedDurations() == [WakeCoordinator.dwellTick])
    #expect(coordinator.dwellRemainingSeconds(for: entry.listID) == nil)
}

@Test @MainActor func switchingRowsMidCountdownCancelsAndNeverWakes() async throws {
    // Issue #97: leaving the row mid-countdown (here while its first tick
    // is still suspended, with the whole dwell still to go) drops its
    // countdown at once, and the row never wakes even after the full
    // duration passes elsewhere.
    let time = TickSleepClock()
    let coordinator = WakeCoordinator(
        openSavedSession: { _ in "woken-session-1" },
        sessionPath: { _ in "/tmp/saved.jsonl" },
        now: { time.now() },
        sleep: { try await time.sleep(seconds: $0) }
    )
    var elapsed: [SidebarEntryID] = []
    coordinator.onDwellElapsed = { entry in elapsed.append(entry.listID) }
    let gamma = offlineEntry()
    let delta = offlineEntry(key: "bot-delta")

    coordinator.select(entry: gamma)
    let started = await waitBriefly { time.recordedDurations() == [WakeCoordinator.dwellTick] }
    #expect(started)

    // The user switches rows mid-countdown, before gamma's tick returns.
    coordinator.select(entry: delta)

    // The switch cancels the first countdown; only the new row counts.
    #expect(!coordinator.isDwelling(gamma.listID))
    #expect(coordinator.dwellRemainingSeconds(for: gamma.listID) == nil)
    #expect(coordinator.isDwelling(delta.listID))
    #expect(coordinator.dwellRemainingSeconds(for: delta.listID) == Int(WakeCoordinator.dwellDuration))

    // The new row's dwell runs out and wakes it; the old row never fires.
    // (Wait for the cancelled dwell's suspended tick to clean up and the
    // new dwell's first tick to suspend, so the released tick lands on
    // the new dwell.)
    let deltaTicking = await waitBriefly {
        time.recordedDurations().count == 2 && time.suspendedTickCount() == 1
    }
    #expect(deltaTicking)
    time.releaseOneTick()
    let deltaWoke = await waitBriefly { elapsed.contains(delta.listID) }
    #expect(deltaWoke)
    #expect(!elapsed.contains(gamma.listID))
}

@Test @MainActor func dwellSleepReturningEarlyWakesNothing() async throws {
    let clock = MutableClock()
    let gate = GateSleep()
    let coordinator = WakeCoordinator(
        openSavedSession: { _ in "woken-session-1" },
        sessionPath: { _ in "/tmp/saved.jsonl" },
        now: { clock.date },
        sleep: { try await gate.sleep(seconds: $0) }
    )
    var elapsed: [SidebarEntryID] = []
    coordinator.onDwellElapsed = { entry in elapsed.append(entry.listID) }
    let entry = offlineEntry()

    coordinator.select(entry: entry)
    // Only half the dwell's injected-clock time passes before the sleep
    // returns: the dwell dies instead of firing.
    clock.date = clock.date.addingTimeInterval(WakeCoordinator.dwellDuration / 2)
    gate.openGate()
    let settled = await waitBriefly { !coordinator.isDwelling(entry.listID) }
    #expect(settled)
    #expect(elapsed.isEmpty)
}

@Test @MainActor func selectingAnotherRowOnlineRowOrNothingCancelsTheDwell() async throws {
    let clock = MutableClock()
    let gate = GateSleep()
    let coordinator = WakeCoordinator(
        openSavedSession: { _ in "woken-session-1" },
        sessionPath: { _ in "/tmp/saved.jsonl" },
        now: { clock.date },
        sleep: { try await gate.sleep(seconds: $0) }
    )
    var elapsed: [SidebarEntryID] = []
    coordinator.onDwellElapsed = { entry in elapsed.append(entry.listID) }

    let gamma = offlineEntry()
    coordinator.select(entry: gamma)
    #expect(coordinator.isDwelling(gamma.listID))

    // Another offline row replaces the dwell (a fresh timer).
    let delta = offlineEntry(key: "bot-delta")
    coordinator.select(entry: delta)
    #expect(!coordinator.isDwelling(gamma.listID))
    #expect(coordinator.isDwelling(delta.listID))
    let secondTimerStarted = await waitBriefly { gate.recordedDurations().count == 2 }
    #expect(secondTimerStarted)

    // An online row and a nil selection cancel outright.
    coordinator.select(entry: offlineEntry(key: "bot-alpha", sessionId: "fake-session-alpha").withLiveState(
        activeSessionId: "live-alpha",
        isOnline: true,
        isWorking: false,
        lastActivityAt: nil
    ))
    #expect(!coordinator.isDwelling(delta.listID))
    coordinator.select(entry: gamma)
    coordinator.select(entry: nil)
    #expect(!coordinator.isDwelling(gamma.listID))

    // Nothing fires long after the full duration would have passed.
    clock.date = clock.date.addingTimeInterval(60)
    gate.openGate()
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(elapsed.isEmpty)
}

@Test @MainActor func rosterRefreshKeepsAStillOfflineDwellAndCancelsAnOnlineRow() async throws {
    let clock = MutableClock()
    let gate = GateSleep()
    let coordinator = WakeCoordinator(
        openSavedSession: { _ in "woken-session-1" },
        sessionPath: { _ in "/tmp/saved.jsonl" },
        now: { clock.date },
        sleep: { try await gate.sleep(seconds: $0) }
    )
    var elapsed: [SidebarEntryID] = []
    coordinator.onDwellElapsed = { entry in elapsed.append(entry.listID) }
    let entry = offlineEntry()

    coordinator.select(entry: entry)
    // A refresh that still lists the row offline keeps the dwell counting
    // (the timer is not restarted).
    coordinator.rosterRefreshed(selectedEntry: entry)
    #expect(coordinator.isDwelling(entry.listID))
    let stillOneTimer = await waitBriefly { gate.recordedDurations().count == 1 }
    #expect(stillOneTimer)

    // A refresh that lists the row online cancels it.
    let online = entry.withLiveState(
        activeSessionId: "live-gamma",
        isOnline: true,
        isWorking: false,
        lastActivityAt: nil
    )
    coordinator.rosterRefreshed(selectedEntry: online)
    #expect(!coordinator.isDwelling(entry.listID))

    // A refresh that lost the row (selection repaired to another row)
    // cancels it too.
    coordinator.select(entry: entry)
    coordinator.rosterRefreshed(selectedEntry: offlineEntry(key: "bot-delta"))
    #expect(!coordinator.isDwelling(entry.listID))

    clock.date = clock.date.addingTimeInterval(60)
    gate.openGate()
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(elapsed.isEmpty)
}

@Test @MainActor func aWakeStartedWhileDwellingCancelsTheDwell() async throws {
    let clock = MutableClock()
    let gate = GateSleep()
    let coordinator = WakeCoordinator(
        openSavedSession: { _ in "woken-session-1" },
        sessionPath: { _ in "/tmp/saved.jsonl" },
        now: { clock.date },
        sleep: { try await gate.sleep(seconds: $0) }
    )
    var elapsed: [SidebarEntryID] = []
    coordinator.onDwellElapsed = { entry in elapsed.append(entry.listID) }
    let entry = offlineEntry()

    // A wake at once (Retry) cancels the row's dwell.
    coordinator.select(entry: entry)
    #expect(coordinator.beginWake(entry.listID))
    #expect(!coordinator.isDwelling(entry.listID))
    coordinator.endWake(entry.listID)

    // The send path's markWaking cancels it too.
    coordinator.select(entry: entry)
    coordinator.markWaking(entry.listID)
    #expect(!coordinator.isDwelling(entry.listID))
    coordinator.endWake(entry.listID)

    // A dwell of another row survives a wake of a different row.
    coordinator.select(entry: entry)
    coordinator.beginWake(SidebarEntryID(.bots, "bot-delta"))
    #expect(coordinator.isDwelling(entry.listID))
    coordinator.endWake(SidebarEntryID(.bots, "bot-delta"))
    coordinator.cancelDwell()

    clock.date = clock.date.addingTimeInterval(60)
    gate.openGate()
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(elapsed.isEmpty)
}

@Test @MainActor func aDwellNeverStartsForARowWithAWakeInFlight() async throws {
    let clock = MutableClock()
    let gate = GateSleep()
    let coordinator = WakeCoordinator(
        openSavedSession: { _ in "woken-session-1" },
        sessionPath: { _ in "/tmp/saved.jsonl" },
        now: { clock.date },
        sleep: { try await gate.sleep(seconds: $0) }
    )
    let entry = offlineEntry()

    coordinator.beginWake(entry.listID)
    coordinator.select(entry: entry)
    #expect(!coordinator.isDwelling(entry.listID))
    #expect(gate.recordedDurations().isEmpty)
    coordinator.endWake(entry.listID)
}
