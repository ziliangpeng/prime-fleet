import Foundation
import Testing
@testable import FleetCore

// Issue #99: Retire Bot / Reinstate and Archive Session / Undo / Restore.
// All daemon interaction goes through fakes; `fleet.json` and `state.json`
// live in temp directories. The real fleet file and daemon are never touched.

private func makeTempDir(_ prefix: String = "pf-99") -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeFleetJSON(_ dir: URL, payload: String) -> FleetFile {
    let url = dir.appendingPathComponent("fleet/fleet.json")
    try! FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try! Data(payload.utf8).write(to: url)
    return FleetFile(url: url)
}

private let demoFleetJSON = #"""
{
  "version": 1,
  "fleetLayerField": "keep me",
  "bots": [
    {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active", "soulFile": "alpha-soul"},
    {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"},
    {"name": "bot-old", "sessionId": "fake-session-old", "status": "retired", "retired": "2026-01-01T00:00:00Z"}
  ]
}
"""#

private func isoDate(_ raw: String) -> Date {
    ISO8601DateFormatter().date(from: raw)!
}

private func waitUntil(
    timeout: TimeInterval = 5,
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    return await condition()
}

final class LifecycleSessionLister: RawSessionLister, @unchecked Sendable {
    private let lock = NSLock()
    private var raw: [JSONValue]
    private var nextListFailure = false

    init(sessions: [DaemonSessionInfo]) {
        raw = sessions.map(Self.wireRow)
    }

    func setSessions(_ sessions: [DaemonSessionInfo]) {
        lock.withLock { raw = sessions.map(Self.wireRow) }
    }

    func failNextList() {
        lock.withLock { nextListFailure = true }
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        try await listSessionRows().rows
    }

    func listSessionRows() async throws -> (rows: [DaemonSessionInfo], raw: [JSONValue]?) {
        try lock.withLock {
            if nextListFailure {
                nextListFailure = false
                throw DaemonClient.ClientError.requestTimeout("list")
            }
            return (raw.compactMap(DaemonSessionInfo.init(value:)), raw)
        }
    }

    private static func wireRow(_ session: DaemonSessionInfo) -> JSONValue {
        var row: [String: JSONValue] = [
            "activeSessionId": .string(session.activeSessionId),
            "sessionId": .string(session.sessionId),
            "sessionName": .string(session.name),
            "activity": .string(session.activity),
            "rlmDepth": .int(Int64(session.rlmDepth)),
            "lifecycle": .string("live"),
            "lastActivityAt": .string(session.lastActivityAt.map { ISO8601DateFormatter().string(from: $0) }),
        ]
        if session.hasLiveWorker { row["workerState"] = .string("ready") }
        return .object(row)
    }
}

private final class FakeSessionKiller: SessionKiller, @unchecked Sendable {
    private let lock = NSLock()
    private var killed: [String] = []
    private var failure: Error?

    func kill(activeSessionId: String) async throws {
        try lock.withLock {
            killed.append(activeSessionId)
            if let failure { throw failure }
        }
    }

    func kills() -> [String] {
        lock.withLock { killed }
    }

    func setFailure(_ failure: Error?) {
        lock.withLock { self.failure = failure }
    }
}

@MainActor
private final class HeldRetireKiller: SessionKiller {
    private(set) var kills: [String] = []
    private var pendingKill: CheckedContinuation<Void, Never>?

    func kill(activeSessionId: String) async throws {
        kills.append(activeSessionId)
        if kills.count == 1 {
            await withCheckedContinuation { pendingKill = $0 }
        }
    }

    func release() {
        pendingKill?.resume()
        pendingKill = nil
    }
}

@MainActor
private func makeViewModel(
    fleetFile: FleetFile,
    lister: any SessionLister,
    killer: any SessionKiller,
    stateURL: URL,
    undoBannerDuration: TimeInterval = 5
) -> FleetViewModel {
    FleetViewModel(
        store: StateStore(url: stateURL),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: NoopSessionAttacher(),
        fleetStore: FleetStore(url: fleetFile.url),
        killer: killer,
        undoBannerDuration: undoBannerDuration
    )
}

/// An attacher that never succeeds; the lifecycle actions do not need one.
private struct NoopSessionAttacher: SessionAttacher {
    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        throw DaemonClient.ClientError.daemonRefusal("attach", "no such session")
    }
}

// MARK: - Raw worker identity

@Suite struct RetireWorkerTargetTests {
    @Test(arguments: ["live", "draft"])
    func verifiedWorkerDoesNotRequireMessagesOrAllOthersToBeReady(lifecycle: String) {
        let target: JSONValue = .object([
            "activeSessionId": .string("fake-live"),
            "sessionId": .string("fake-durable"),
            "workerState": .string("ready"), "lifecycle": .string(lifecycle), "rlmDepth": .int(0),
        ])
        func recovering(_ id: String) -> JSONValue {
            .object(["id": .string(id), "sessionId": .string(""), "lifecycle": .string("recovering")])
        }

        #expect(RetireWorkerTarget.resolve(sessionId: "fake-durable", rows: [target]) == .live("fake-live"))
        #expect(RetireWorkerTarget.resolve(sessionId: "fake-durable", rows: [recovering("fake-unrelated"), target])
            == .live("fake-live"))
        for id in ["fake-live", "fake-durable"] {
            #expect(RetireWorkerTarget.resolve(sessionId: "fake-durable", rows: [target, recovering(id)])
                == .unverified)
        }
    }

    @Test(arguments: ["missingDepth", "noDurableID", "child", "unknownWorkerState", "startingWorker", "duplicateLiveID"])
    func malformedOrAmbiguousTargetIsNeverATarget(defect: String) {
        var row: [String: JSONValue] = [
            "activeSessionId": .string("fake-live"),
            "sessionId": .string("fake-durable"),
            "workerState": .string("ready"), "lifecycle": .string("live"), "rlmDepth": .int(0),
        ]
        var others: [JSONValue] = []
        switch defect {
        case "missingDepth": row.removeValue(forKey: "rlmDepth")
        case "noDurableID":
            row.removeValue(forKey: "sessionId")
            row["activeSessionId"] = .string("fake-durable")
        case "child": row["parentSessionId"] = .string("fake-parent")
        case "unknownWorkerState": row["workerState"] = .null
        case "startingWorker": row["workerState"] = .string("starting")
        case "duplicateLiveID":
            var conflictingRow = row
            conflictingRow["sessionId"] = .string("fake-other-durable")
            others = [.object(conflictingRow)]
        default: Issue.record("Unexpected test case")
        }
        #expect(RetireWorkerTarget.resolve(sessionId: "fake-durable", rows: [.object(row)] + others) == .unverified)
    }
}

@Test(arguments: [false, true])
@MainActor func retireThroughFakeSocketOnlyKillsTheVerifiedWorker(collision: Bool) async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let fleetFile = writeFleetJSON(dir, payload: demoFleetJSON)
    var sessions = [DemoSession(activeSessionId: "fake-alpha-live", sessionId: "fake-session-alpha")]
    if collision {
        sessions.append(DemoSession(activeSessionId: "fake-session-alpha", sessionId: "fake-other-durable"))
    }
    let daemon = try DemoDaemonServer(sessions: sessions)
    defer { daemon.stop() }
    let vm = makeViewModel(
        fleetFile: fleetFile, lister: DaemonSessionLister(socketPath: daemon.socketPath),
        killer: DaemonSessionKiller(socketPath: daemon.socketPath),
        stateURL: dir.appendingPathComponent("state.json")
    )
    defer { vm.stop() }
    await vm.refreshNow()
    vm.requestRetireBot("bot-alpha")
    let bot = try #require(vm.pendingRetireBot)
    await vm.confirmRetireBot(bot)

    #expect(daemon.recordedKills() == (collision ? [] : ["fake-alpha-live"]))
    #expect(vm.retiredBots.contains { $0.name == "bot-alpha" })
    #expect((vm.lifecycleError != nil) == collision)
}

// MARK: - FleetStore

@Suite struct FleetStoreTests {
    private enum FailedWriteStep: String, CaseIterable, Sendable {
        case stage, verification, swap
    }

    @Test(arguments: FailedWriteStep.allCases)
    private func writeFailureLeavesTheOriginalRosterReadable(at step: FailedWriteStep) throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rosterURL = writeFleetJSON(dir, payload: demoFleetJSON).url
        let original = try Data(contentsOf: rosterURL)
        let earlierBackup = Data("fake earlier backup".utf8)
        let backup = rosterURL.appendingPathExtension("prev")
        try earlierBackup.write(to: backup)
        var steps = FleetStore.WriteSteps()
        let write = steps.stage
        steps.stage = { data, staged in
            // Check before any write: moving the roster away and restoring it in catch is not atomic.
            let stillLive = try? Data(contentsOf: rosterURL)
            #expect(stillLive == original)
            switch step {
            case .stage:
                try Data(data.prefix(4)).write(to: staged)
                throw CocoaError(.fileWriteOutOfSpace)
            case .verification:
                try Data(data.prefix(4)).write(to: staged)
            case .swap:
                try write(data, staged)
            }
        }
        let replace = steps.replace
        steps.replace = { staged, live in
            #expect(step == .swap)
            let stillLive = try? Data(contentsOf: live)
            #expect(stillLive == original)
            let snapshot = try? Data(contentsOf: backup)
            #expect(snapshot == original)
            let replacement = try? FleetFile(url: staged).load()
            #expect(replacement?.first { $0.name == "bot-alpha" }?.status == "retired")
            // Force the actual rename to fail without touching the live path.
            try FileManager.default.removeItem(at: staged)
            try replace(staged, live)
        }
        let store = FleetStore(url: rosterURL, writeSteps: steps)

        do {
            try store.retireBot(named: "bot-alpha", sessionId: "fake-session-alpha", at: isoDate("2026-02-03T04:05:06Z"))
            Issue.record("Expected a write failure")
        } catch FleetStoreError.writeFailed {
            // The failure reaches the lifecycle caller.
        }

        let saved = try Data(contentsOf: rosterURL)
        #expect(saved == original)
        let savedBackup = try Data(contentsOf: backup)
        #expect(savedBackup == (step == .swap ? original : earlierBackup))
        let contents = try FileManager.default.contentsOfDirectory(atPath: rosterURL.deletingLastPathComponent().path)
        #expect(Set(contents) == ["fleet.json", "fleet.json.prev"])
    }

    @Test func retireWritesStatusTimestampAndBackupAtomically() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleetFile = writeFleetJSON(dir, payload: demoFleetJSON)
        let store = FleetStore(url: fleetFile.url)
        let original = try Data(contentsOf: fleetFile.url)
        try Data("fake earlier backup".utf8).write(to: store.backupURL)

        try store.retireBot(named: "bot-alpha", sessionId: "fake-session-alpha", at: isoDate("2026-02-03T04:05:06Z"))

        let entries = try fleetFile.load()
        let alpha = entries.first { $0.name == "bot-alpha" }
        #expect(alpha?.status == "retired")
        #expect(alpha?.retiredAt == isoDate("2026-02-03T04:05:06Z"))

        // Unknown keys survive at both levels.
        let data = try Data(contentsOf: fleetFile.url)
        let root = try JSONDecoder().decode(JSONValue.self, from: data)
        #expect(root["fleetLayerField"]?.stringValue == "keep me")
        #expect(root["bots"]?[0]?["soulFile"]?.stringValue == "alpha-soul")
        #expect(root["bots"]?[0]?["name"]?.stringValue == "bot-alpha")

        // The .prev backup holds the pre-retire file; no .tmp is left behind.
        let backup = try Data(contentsOf: fleetFile.url.appendingPathExtension("prev"))
        #expect(backup == original)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("fleet").path)
            .filter { $0.hasSuffix(".tmp") }
        #expect(leftovers.isEmpty)
    }

    @Test func reinstateSetsActiveAndClearsRetired() throws {
        let dir = makeTempDir()
        let fleetFile = writeFleetJSON(dir, payload: demoFleetJSON)
        let store = FleetStore(url: fleetFile.url)

        try store.reinstateBot(named: "bot-old")

        let entries = try fleetFile.load()
        let old = entries.first { $0.name == "bot-old" }
        #expect(old?.status == "active")
        #expect(old?.retiredAt == nil)
        let root = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: fleetFile.url))
        #expect(root["bots"]?[2]?["retired"] == nil)
    }

    @Test func errorsOnMissingBotAndMissingFile() throws {
        let dir = makeTempDir()
        let fleetFile = writeFleetJSON(dir, payload: demoFleetJSON)
        let store = FleetStore(url: fleetFile.url)

        #expect(throws: FleetStoreError.botNotFound("bot-nope")) {
            try store.retireBot(named: "bot-nope", sessionId: "fake-session-nope")
        }

        let empty = FleetStore(url: dir.appendingPathComponent("fleet/none.json"))
        #expect(throws: FleetStoreError.self) {
            try empty.reinstateBot(named: "bot-alpha")
        }
    }

    @Test func retiringAnAlreadyRetiredBotDoesNotChangeItsTimestamp() throws {
        let dir = makeTempDir()
        let fleetFile = writeFleetJSON(dir, payload: demoFleetJSON)
        let store = FleetStore(url: fleetFile.url)
        let date = isoDate("2026-02-03T04:05:06Z")
        try store.retireBot(named: "bot-beta", sessionId: "fake-session-beta", at: date)
        #expect(throws: FleetStoreError.botChanged("bot-beta")) {
            try store.retireBot(named: "bot-beta", sessionId: "fake-session-beta")
        }
        let entries = try fleetFile.load()
        #expect(entries.first { $0.name == "bot-beta" }?.retiredAt == date)
    }
}

// MARK: - View model: retire / reinstate

@Suite @MainActor struct RetireArchiveTests {
    private func onlineSessions() -> [DaemonSessionInfo] {
        [
            DaemonSessionInfo(
                activeSessionId: "live-alpha", sessionId: "fake-session-alpha",
                activity: "idle", hasLiveWorker: true,
                lastActivityAt: isoDate("2026-01-02T00:00:00Z")
            ),
            DaemonSessionInfo(
                activeSessionId: "fake-session-beta", sessionId: "fake-session-beta",
                activity: "idle", hasLiveWorker: false,
                lastActivityAt: isoDate("2026-01-01T00:00:00Z")
            ),
            DaemonSessionInfo(
                activeSessionId: "fake-session-gamma", sessionId: "fake-session-gamma",
                name: "research-notes", activity: "idle", hasLiveWorker: true,
                lastActivityAt: isoDate("2026-01-03T00:00:00Z")
            ),
            DaemonSessionInfo(
                activeSessionId: "fake-session-saved", sessionId: "fake-session-saved",
                name: "notes-review", activity: "idle", hasLiveWorker: false,
                lastActivityAt: isoDate("2026-01-04T00:00:00Z")
            ),
        ]
    }

    @Test func retiringAnOnlineBotKillsWorkerUpdatesFleetJSONAndHidesRow() async throws {
        let dir = makeTempDir()
        let fleetFile = writeFleetJSON(dir, payload: demoFleetJSON)
        let lister = LifecycleSessionLister(sessions: onlineSessions())
        let killer = FakeSessionKiller()
        let vm = makeViewModel(
            fleetFile: fleetFile, lister: lister, killer: killer,
            stateURL: dir.appendingPathComponent("state.json")
        )
        await vm.refreshNow()
        vm.setVisibleList(.bots)
        #expect(vm.visibleEntries.contains { $0.key == "bot-alpha" })
        vm.select("bot-alpha")

        // The confirmation flow: request, capture, then confirm — the dialog
        // button captures the entry synchronously (#87 pattern).
        vm.requestRetireBot("bot-alpha")
        #expect(vm.pendingRetireBot?.key == "bot-alpha")
        await vm.confirmRetireBot(vm.pendingRetireBot)

        #expect(killer.kills() == ["live-alpha"])
        #expect(vm.lifecycleError == nil)
        #expect(!vm.visibleEntries.contains { $0.key == "bot-alpha" })
        // The selected row moved to another active bot.
        #expect(vm.selectedKey != "bot-alpha")
        // The Retired footer carries both the pre-retired and the new one.
        #expect(Set(vm.retiredBots.map(\.name)) == ["bot-alpha", "bot-old"])

        let entries = try fleetFile.load()
        let alpha = entries.first { $0.name == "bot-alpha" }
        #expect(alpha?.status == "retired")
        #expect(alpha?.retiredAt != nil)
        // The .prev backup was written.
        #expect(FileManager.default.fileExists(atPath: fleetFile.url.appendingPathExtension("prev").path))
    }

    @Test(arguments: [false, true])
    func retireWithCollidingIDsDoesNotTargetEitherWorker(reverseList: Bool) async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleetFile = writeFleetJSON(dir, payload: demoFleetJSON)
        let other = DaemonSessionInfo(
            activeSessionId: "fake-session-alpha", sessionId: "fake-other-durable",
            activity: "working", hasLiveWorker: true
        )
        let rows = [other, onlineSessions()[0]]
        let lister = LifecycleSessionLister(sessions: reverseList ? Array(rows.reversed()) : rows)
        let killer = FakeSessionKiller()
        let vm = makeViewModel(
            fleetFile: fleetFile, lister: lister, killer: killer,
            stateURL: dir.appendingPathComponent("state.json")
        )
        defer { vm.stop() }
        await vm.refreshNow()
        vm.setVisibleList(.sessions)
        #expect(vm.visibleEntries.contains { $0.key == "fake-other-durable" && $0.isWorking })
        vm.setVisibleList(.bots)
        vm.requestRetireBot("bot-alpha")
        let pending = try #require(vm.pendingRetireBot)
        #expect(pending.activeSessionId == "live-alpha")
        #expect(!pending.isWorking)
        await vm.confirmRetireBot(pending)

        #expect(killer.kills().isEmpty)
        #expect(vm.retiredBots.contains { $0.name == "bot-alpha" })
        #expect(vm.lifecycleError != nil)
    }

    @Test func retiringAnOfflineBotSkipsTheKill() async throws {
        let dir = makeTempDir()
        let fleetFile = writeFleetJSON(dir, payload: demoFleetJSON)
        let lister = LifecycleSessionLister(sessions: onlineSessions())
        let killer = FakeSessionKiller()
        let vm = makeViewModel(
            fleetFile: fleetFile, lister: lister, killer: killer,
            stateURL: dir.appendingPathComponent("state.json")
        )
        await vm.refreshNow()
        vm.setVisibleList(.bots)

        vm.requestRetireBot("bot-beta")
        await vm.confirmRetireBot(vm.pendingRetireBot)

        #expect(killer.kills().isEmpty)
        #expect(!vm.visibleEntries.contains { $0.key == "bot-beta" })
        #expect(vm.lifecycleError == nil)
    }

    @Test(arguments: [false, true])
    func retireUsesFreshListInsteadOfTheConfirmedRow(listUnavailable: Bool) async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleetFile = writeFleetJSON(dir, payload: demoFleetJSON)
        let lister = LifecycleSessionLister(sessions: onlineSessions())
        let killer = FakeSessionKiller()
        let vm = makeViewModel(
            fleetFile: fleetFile, lister: lister, killer: killer,
            stateURL: dir.appendingPathComponent("state.json")
        )
        defer { vm.stop() }
        await vm.refreshNow()
        vm.requestRetireBot("bot-alpha")
        let pending = try #require(vm.pendingRetireBot)
        #expect(pending.activeSessionId == "live-alpha")

        // The confirmation still shows the old worker. In a fresh list its
        // live ID names another root, and the bot has a new live ID.
        lister.setSessions([
            .init(activeSessionId: "live-alpha", sessionId: "fake-other-durable", hasLiveWorker: true),
            .init(activeSessionId: "live-alpha-new", sessionId: "fake-session-alpha", hasLiveWorker: true),
        ])
        if listUnavailable { lister.failNextList() }
        await vm.confirmRetireBot(pending)

        #expect(killer.kills() == (listUnavailable ? [] : ["live-alpha-new"]))
        #expect(vm.retiredBots.contains { $0.name == "bot-alpha" })
        #expect((vm.lifecycleError != nil) == listUnavailable)
    }

    @Test func aClaimedRetireCannotKillAReplacementEvenWithAnUnrefreshedSidebar() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleetFile = writeFleetJSON(dir, payload: demoFleetJSON)
        let lister = LifecycleSessionLister(sessions: onlineSessions())
        let killer = FakeSessionKiller()
        let vm = makeViewModel(
            fleetFile: fleetFile, lister: lister, killer: killer,
            stateURL: dir.appendingPathComponent("state.json")
        )
        defer { vm.stop() }
        await vm.refreshNow()
        vm.requestRetireBot("bot-alpha")
        let task = try #require(vm.beginRetireBot(vm.pendingRetireBot))
        #expect(vm.retiringBotSessionIDs == ["fake-session-alpha"])
        #expect(vm.pendingRetireBot == nil)

        // Replace the on-disk identity before the claimed task can enter kill.
        // The sidebar still displays the original projection.
        _ = writeFleetJSON(dir, payload: demoFleetJSON.replacingOccurrences(
            of: "fake-session-alpha", with: "fake-session-replacement"
        ))
        await task.value

        #expect(killer.kills().isEmpty)
        #expect(vm.retiringBotSessionIDs.isEmpty)
        #expect(try fleetFile.load().first { $0.name == "bot-alpha" }?.isActive == true)
        #expect(!FileManager.default.fileExists(atPath: FleetStore(url: fleetFile.url).backupURL.path))
    }

    @Test func aRetireHeldInKillDoesNotRetireTheReplacementOrClaimTheOriginalTwice() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleetFile = writeFleetJSON(dir, payload: demoFleetJSON)
        let lister = LifecycleSessionLister(sessions: onlineSessions())
        let killer = HeldRetireKiller()
        let vm = makeViewModel(
            fleetFile: fleetFile, lister: lister, killer: killer,
            stateURL: dir.appendingPathComponent("state.json")
        )
        defer { vm.stop() }
        await vm.refreshNow()
        vm.requestRetireBot("bot-alpha")
        let original = try #require(vm.pendingRetireBot)
        let task = try #require(vm.beginRetireBot(original))
        defer { killer.release() }
        try #require(await waitUntil { killer.kills == ["live-alpha"] })

        #expect(vm.retiringBotSessionIDs == ["fake-session-alpha"])
        vm.requestRetireBot("bot-alpha")
        #expect(vm.pendingRetireBot == nil)
        #expect(vm.beginRetireBot(original) == nil)
        _ = writeFleetJSON(dir, payload: demoFleetJSON.replacingOccurrences(
            of: "fake-session-alpha", with: "fake-session-replacement"
        ))
        lister.setSessions([.init(activeSessionId: "live-replacement", sessionId: "fake-session-replacement",
                                  hasLiveWorker: true)])
        await vm.refreshNow()
        vm.requestRetireBot("bot-alpha")
        #expect(vm.pendingRetireBot?.sessionId == "fake-session-replacement")
        vm.cancelRetireBot()
        killer.release()
        await task.value

        #expect(killer.kills == ["live-alpha"])
        #expect(vm.retiringBotSessionIDs.isEmpty)
        let replacement = try #require(fleetFile.load().first { $0.name == "bot-alpha" })
        #expect(replacement.sessionId == "fake-session-replacement")
        #expect(replacement.isActive)
        #expect(replacement.retiredAt == nil)
        #expect(!FileManager.default.fileExists(atPath: FleetStore(url: fleetFile.url).backupURL.path))
    }

    @Test(arguments: [false, true])
    func aFailedKillDoesNotBlockTheRetire(workerAlreadyStopped: Bool) async throws {
        let dir = makeTempDir()
        let fleetFile = writeFleetJSON(dir, payload: demoFleetJSON)
        let lister = LifecycleSessionLister(sessions: onlineSessions())
        let killer = FakeSessionKiller()
        killer.setFailure(workerAlreadyStopped
            ? DaemonClient.ClientError.daemonRefusal("kill", "Unknown active session: live-alpha")
            : DaemonClient.ClientError.requestTimeout("kill"))
        let vm = makeViewModel(
            fleetFile: fleetFile, lister: lister, killer: killer,
            stateURL: dir.appendingPathComponent("state.json")
        )
        await vm.refreshNow()
        vm.setVisibleList(.bots)

        vm.requestRetireBot("bot-alpha")
        await vm.confirmRetireBot(vm.pendingRetireBot)

        #expect(killer.kills() == ["live-alpha"])
        #expect(!vm.visibleEntries.contains { $0.key == "bot-alpha" })
        #expect((vm.lifecycleError == nil) == workerAlreadyStopped)
    }

    @Test func verifiedRetireClearsOnlyItsOwnStopWarning() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleetFile = writeFleetJSON(dir, payload: demoFleetJSON)
        let lister = LifecycleSessionLister(sessions: onlineSessions())
        let killer = FakeSessionKiller()
        killer.setFailure(DaemonClient.ClientError.requestTimeout("kill"))
        let vm = makeViewModel(
            fleetFile: fleetFile, lister: lister, killer: killer,
            stateURL: dir.appendingPathComponent("state.json")
        )
        defer { vm.stop() }
        await vm.refreshNow()
        vm.requestRetireBot("bot-alpha")
        await vm.confirmRetireBot(vm.pendingRetireBot)
        let warning = try #require(vm.lifecycleError)

        vm.requestRetireBot("bot-beta")
        await vm.confirmRetireBot(vm.pendingRetireBot)
        #expect(vm.retiredBots.contains { $0.name == "bot-beta" })
        #expect(vm.lifecycleError == warning)

        // A verified retry of the same bot may clear its own warning.
        await vm.reinstateBot("bot-alpha")
        killer.setFailure(nil)
        vm.requestRetireBot("bot-alpha")
        await vm.confirmRetireBot(vm.pendingRetireBot)
        #expect(killer.kills() == ["live-alpha", "live-alpha"])
        #expect(vm.lifecycleError == nil)
    }

    @Test func reinstatingABotBringsTheRowBack() async throws {
        let dir = makeTempDir()
        let fleetFile = writeFleetJSON(dir, payload: demoFleetJSON)
        let lister = LifecycleSessionLister(sessions: onlineSessions())
        let killer = FakeSessionKiller()
        let vm = makeViewModel(
            fleetFile: fleetFile, lister: lister, killer: killer,
            stateURL: dir.appendingPathComponent("state.json")
        )
        await vm.refreshNow()
        vm.setVisibleList(.bots)
        vm.requestRetireBot("bot-alpha")
        await vm.confirmRetireBot(vm.pendingRetireBot)
        #expect(!vm.visibleEntries.contains { $0.key == "bot-alpha" })

        await vm.reinstateBot("bot-alpha")

        #expect(vm.visibleEntries.contains { $0.key == "bot-alpha" })
        #expect(vm.retiredBots.map(\.name) == ["bot-old"])
        let alpha = try fleetFile.load().first { $0.name == "bot-alpha" }
        #expect(alpha?.status == "active")
        #expect(alpha?.retiredAt == nil)
    }

    @Test func confirmingWithNilAfterDismissalRetiresNothing() async throws {
        // The dialog's dismissal cancels `pendingRetireBot` before the
        // confirm task runs (#87 pattern): a nil confirm must retire nothing.
        let dir = makeTempDir()
        let fleetFile = writeFleetJSON(dir, payload: demoFleetJSON)
        let lister = LifecycleSessionLister(sessions: onlineSessions())
        let killer = FakeSessionKiller()
        let vm = makeViewModel(
            fleetFile: fleetFile, lister: lister, killer: killer,
            stateURL: dir.appendingPathComponent("state.json")
        )
        await vm.refreshNow()
        vm.setVisibleList(.bots)

        vm.requestRetireBot("bot-alpha")
        vm.cancelRetireBot()  // what the dialog dismissal's binding runs
        await vm.confirmRetireBot(nil)

        #expect(vm.visibleEntries.contains { $0.key == "bot-alpha" })
        #expect(killer.kills().isEmpty)
        let alpha = try fleetFile.load().first { $0.name == "bot-alpha" }
        #expect(alpha?.status == "active")
    }

    @Test func cancelRetireChangesNothing() async throws {
        let dir = makeTempDir()
        let fleetFile = writeFleetJSON(dir, payload: demoFleetJSON)
        let lister = LifecycleSessionLister(sessions: onlineSessions())
        let killer = FakeSessionKiller()
        let vm = makeViewModel(
            fleetFile: fleetFile, lister: lister, killer: killer,
            stateURL: dir.appendingPathComponent("state.json")
        )
        await vm.refreshNow()
        vm.setVisibleList(.bots)

        vm.requestRetireBot("bot-alpha")
        vm.cancelRetireBot()
        #expect(vm.pendingRetireBot == nil)
        #expect(vm.visibleEntries.contains { $0.key == "bot-alpha" })
        #expect(killer.kills().isEmpty)
        let alpha = try fleetFile.load().first { $0.name == "bot-alpha" }
        #expect(alpha?.status == "active")
    }
}

// MARK: - View model: archive / undo / restore

@Suite @MainActor struct ArchiveSessionTests {
    private func sessions() -> [DaemonSessionInfo] {
        [
            DaemonSessionInfo(
                activeSessionId: "fake-session-alpha", sessionId: "fake-session-alpha",
                activity: "idle", hasLiveWorker: true,
                lastActivityAt: isoDate("2026-01-02T00:00:00Z")
            ),
            DaemonSessionInfo(
                activeSessionId: "fake-session-research", sessionId: "fake-session-research",
                name: "research-notes", activity: "idle", hasLiveWorker: true,
                lastActivityAt: isoDate("2026-01-03T00:00:00Z")
            ),
            DaemonSessionInfo(
                activeSessionId: "fake-session-saved", sessionId: "fake-session-saved",
                name: "notes-review", activity: "idle", hasLiveWorker: false,
                lastActivityAt: isoDate("2026-01-04T00:00:00Z")
            ),
        ]
    }

    private func makeArchiveViewModel(
        dir: URL, killer: FakeSessionKiller, lister: LifecycleSessionLister,
        undoBannerDuration: TimeInterval = 5
    ) -> FleetViewModel {
        makeViewModel(
            fleetFile: writeFleetJSON(dir, payload: demoFleetJSON),
            lister: lister, killer: killer,
            stateURL: dir.appendingPathComponent("state.json"),
            undoBannerDuration: undoBannerDuration
        )
    }

    @Test func archivingAnOnlineSessionKillsWorkerHidesRowAndShowsUndo() async throws {
        let dir = makeTempDir()
        let killer = FakeSessionKiller()
        let lister = LifecycleSessionLister(sessions: sessions())
        let vm = makeArchiveViewModel(dir: dir, killer: killer, lister: lister)
        await vm.refreshNow()
        vm.setVisibleList(.sessions)
        #expect(vm.visibleEntries.contains { $0.key == "fake-session-research" })

        await vm.archiveSession("fake-session-research")

        #expect(killer.kills() == ["fake-session-research"])
        #expect(!vm.visibleEntries.contains { $0.key == "fake-session-research" })
        #expect(vm.archivedSessions.map(\.key) == ["fake-session-research"])
        #expect(vm.archivedSessions.first?.displayName == "research-notes")
        #expect(vm.undoBanner?.key == "fake-session-research")

        // The key persists in state.json.
        let reloaded = StateStore(url: dir.appendingPathComponent("state.json")).load()
        #expect(reloaded.archivedSessionKeys == ["fake-session-research"])

        // Undo within the window restores it.
        vm.undoArchiveSession()
        let restored = await waitUntil { vm.visibleEntries.contains { $0.key == "fake-session-research" } }
        #expect(restored)
        #expect(vm.undoBanner == nil)
        let after = StateStore(url: dir.appendingPathComponent("state.json")).load()
        #expect(after.archivedSessionKeys.isEmpty)
    }

    @Test func archivingAnOfflineSessionSkipsTheKill() async throws {
        let dir = makeTempDir()
        let killer = FakeSessionKiller()
        let lister = LifecycleSessionLister(sessions: sessions())
        let vm = makeArchiveViewModel(dir: dir, killer: killer, lister: lister)
        await vm.refreshNow()
        vm.setVisibleList(.sessions)

        await vm.archiveSession("fake-session-saved")

        #expect(killer.kills().isEmpty)
        #expect(vm.archivedSessions.map(\.key) == ["fake-session-saved"])
    }

    @Test func theUndoBannerDismissesItselfAfterItsWindow() async throws {
        let dir = makeTempDir()
        let killer = FakeSessionKiller()
        let lister = LifecycleSessionLister(sessions: sessions())
        let vm = makeArchiveViewModel(
            dir: dir, killer: killer, lister: lister, undoBannerDuration: 0.05
        )
        await vm.refreshNow()
        vm.setVisibleList(.sessions)
        await vm.archiveSession("fake-session-research")
        #expect(vm.undoBanner != nil)

        let dismissed = await waitUntil(timeout: 3) { vm.undoBanner == nil }
        #expect(dismissed)
        // The banner vanishing does not un-archive anything.
        #expect(!vm.visibleEntries.contains { $0.key == "fake-session-research" })
    }

    @Test func restoreFromTheFooterBringsTheSessionBack() async throws {
        let dir = makeTempDir()
        let killer = FakeSessionKiller()
        let lister = LifecycleSessionLister(sessions: sessions())
        let vm = makeArchiveViewModel(dir: dir, killer: killer, lister: lister)
        await vm.refreshNow()
        vm.setVisibleList(.sessions)
        await vm.archiveSession("fake-session-research")
        await vm.archiveSession("fake-session-saved")
        #expect(vm.archivedSessions.map(\.key) == ["fake-session-saved", "fake-session-research"])

        // The banner of the second archive is still up; restoring from the
        // footer clears it too.
        vm.restoreArchivedSession("fake-session-research")
        let restored = await waitUntil { vm.visibleEntries.contains { $0.key == "fake-session-research" } }
        #expect(restored)
        #expect(vm.archivedSessions.map(\.key) == ["fake-session-saved"])
        #expect(vm.undoBanner == nil)
    }

    @Test func anArchivedSessionSurvivesRosterRefreshesAndARestart() async throws {
        let dir = makeTempDir()
        let killer = FakeSessionKiller()
        let lister = LifecycleSessionLister(sessions: sessions())
        let stateURL = dir.appendingPathComponent("state.json")
        let vm = makeArchiveViewModel(dir: dir, killer: killer, lister: lister)
        await vm.refreshNow()
        vm.setVisibleList(.sessions)
        await vm.archiveSession("fake-session-research")
        await vm.refreshNow()
        await vm.refreshNow()
        #expect(!vm.visibleEntries.contains { $0.key == "fake-session-research" })
        #expect(vm.archivedSessions.map(\.key) == ["fake-session-research"])

        // A fresh view model reading the same state.json hides it too.
        let vm2 = makeViewModel(
            fleetFile: FleetFile(url: dir.appendingPathComponent("fleet/fleet.json")),
            lister: lister, killer: killer, stateURL: stateURL
        )
        await vm2.refreshNow()
        vm2.setVisibleList(.sessions)
        #expect(!vm2.visibleEntries.contains { $0.key == "fake-session-research" })
    }

    @Test func anArchivedKeyWithoutARosterRowStillRestores() async throws {
        let dir = makeTempDir()
        let killer = FakeSessionKiller()
        let lister = LifecycleSessionLister(sessions: sessions())
        let vm = makeArchiveViewModel(dir: dir, killer: killer, lister: lister)
        await vm.refreshNow()
        vm.setVisibleList(.sessions)
        await vm.archiveSession("fake-session-research")
        // The daemon stops listing the session entirely.
        lister.setSessions(sessions().filter { $0.sessionId != "fake-session-research" })
        await vm.refreshNow()

        #expect(vm.archivedSessions.map(\.key) == ["fake-session-research"])
        // The fallback row names the key and Restore still works.
        #expect(vm.archivedSessions.first?.displayName == "research-notes")
        vm.restoreArchivedSession("fake-session-research")
        let restored = await waitUntil {
            vm.state.archivedSessionKeys.isEmpty && vm.undoBanner == nil
        }
        #expect(restored)
    }

    @Test func retiringASelectedSessionRowMovesTheSelection() async throws {
        // Archiving the selected session must not leave a dangling selection.
        let dir = makeTempDir()
        let killer = FakeSessionKiller()
        let lister = LifecycleSessionLister(sessions: sessions())
        let vm = makeArchiveViewModel(dir: dir, killer: killer, lister: lister)
        await vm.refreshNow()
        vm.setVisibleList(.sessions)
        vm.select("fake-session-research")
        #expect(vm.selectedKey == "fake-session-research")

        await vm.archiveSession("fake-session-research")

        #expect(vm.selectedKey == nil || vm.selectedKey != "fake-session-research")
        #expect(vm.visibleEntries.allSatisfy { $0.key != "fake-session-research" })
    }
}
