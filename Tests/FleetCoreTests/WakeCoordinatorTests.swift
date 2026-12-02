import Foundation
import Testing
@testable import FleetCore

// Focused unit tests for issue #82's WakeCoordinator: the wake lifecycle
// (a second wake while one is in flight is ignored, errors are set on
// failure and cleared on retry), the post-wake online overlay with its
// grace period, and rekey. The daemon call is the injected closure (a
// fake); no real daemon is ever contacted.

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

    // A dismiss also clears it.
    coordinator.recordFailure(id, message: "still failing")
    coordinator.clearWakeError(for: id)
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

    // A rebirth (same key, new session id) drops the woken state (P2).
    let reborn = offlineEntry(sessionId: "fake-session-gamma-2")
    let rows = coordinator.applyingOverlay(list: .bots, previous: [entry.key: entry], next: [entry.key: reborn])
    #expect(rows[entry.key]?.isOnline == false)
    #expect(rows[entry.key]?.activeSessionId == nil)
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
