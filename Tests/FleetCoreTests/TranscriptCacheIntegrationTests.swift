import Foundation
import Testing
@testable import FleetCore

private let alpha = SidebarEntry(kind: .bots, key: "bot-alpha", sessionId: "fake-alpha",
                                 activeSessionId: "fake-live-alpha", isOnline: true)
private let beta = SidebarEntry(kind: .bots, key: "bot-beta", sessionId: "fake-beta",
                                activeSessionId: "fake-live-beta", isOnline: true)

// Use the same 0.10.2 wire shape as the full proof tests, but run it through
// the real proof evaluator and deterministic in-memory attach completion.
func cacheTestRootSnapshot(_ row: SidebarEntry, _ texts: [String], sequence: Int = 5,
                           proven: Bool = true, stateModel: String? = "fake-model",
                           summaryModel: String? = "fake-model") -> DaemonSnapshot {
    let live = row.activeSessionId!
    let cursor: JSONValue = .object(["generation": .string("g1"), "sequence": .int(Int64(sequence))])
    var identity: [String: JSONValue] = ["activeSessionId": .string(live), "sessionId": .string(row.sessionId)]
    let summary = identity.merging([
        "workerInstanceId": .string("fake-worker"), "workerState": .string("ready"),
        "rlmDepth": .int(proven ? 0 : 1), "runtimeKind": .string("top-level")
    ]) { _, new in new }.merging(summaryModel.map { ["model": cacheTestModel($0)] } ?? [:]) { _, new in new }
    if let stateModel { identity["model"] = cacheTestModel(stateModel) }
    let header: JSONValue = .object([
        "activeSessionId": .string(live), "state": .object(identity), "summary": .object(summary),
        "lastEventCursor": cursor, "lastEventSequence": .int(Int64(sequence)),
    ])
    let messages: [JSONValue] = texts.map { .object(["role": .string("user"), "content": .string($0)]) }
    func frame(_ type: String, _ fields: [String: JSONValue]) -> DaemonEventFrame {
        DaemonEventFrame(type: type, value: .object(fields.merging([
            "type": .string(type), "activeSessionId": .string(live), "snapshotId": .string("fake-stream"),
        ]) { _, new in new }))
    }
    var snapshot = DaemonSnapshot(activeSessionId: live, sessionFile: "/tmp/fake.jsonl", snapshot: header,
                                  messages: messages, lastEventSequence: UInt64(sequence),
                                  lastEventGeneration: "g1", chunkCount: 1)
    snapshot.proof = FullSnapshotProof.evaluate(.init(
        requestedSessionId: live, sentResumeCursor: nil, sentCapabilities: defaultAttachCapabilities,
        durableSessionId: row.sessionId, explicitSuccessfulAttach: true,
        attachData: .object([
            "activeSessionId": .string(live), "snapshot": header,
            "snapshotStream": .object(["id": .string("fake-stream"), "messageCount": .int(Int64(messages.count))]),
            "lastEventCursor": cursor, "lastEventSequence": .int(Int64(sequence)),
        ]),
        frames: [
            frame("session_snapshot_begin", ["purpose": .string("attach"), "snapshot": header,
                                             "messageCount": .int(Int64(messages.count))]),
            frame("session_snapshot_chunk", ["index": .int(0), "messages": .array(messages)]),
            frame("session_snapshot_end", ["chunkCount": .int(1), "lastEventCursor": cursor,
                                           "lastEventSequence": .int(Int64(sequence))]),
        ]
    ))
    return snapshot
}

func cacheTestModel(_ name: String) -> JSONValue {
    .object(["provider": .string("fake-provider"), "id": .string(name)])
}

private struct CacheListen: SessionLister {
    func listSessions() async throws -> [DaemonSessionInfo] { [] }
}

private final class CacheHandle: AttachedSessionHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var counters = (start: 0, detach: 0)
    var starts: Int { lock.withLock { counters.start } }
    var detaches: Int { lock.withLock { counters.detach } }
    func startDeliveringEvents() { lock.withLock { counters.start += 1 } }
    func detach() async { lock.withLock { counters.detach += 1 } }
}

private actor CacheAttacher: SessionAttacher {
    var snapshots: [String: DaemonSnapshot] = [:]
    var results: [String: CacheHandle] = [:]
    var fails = false

    func set(_ snapshot: DaemonSnapshot) { snapshots[snapshot.activeSessionId] = snapshot }
    func setFailure(_ fail: Bool) { fails = fail }
    func handle(_ row: SidebarEntry) -> CacheHandle? { results[row.activeSessionId!] }

    func attach(activeSessionId: String, resumeCursor: ResumeCursor?,
                onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
                onDisconnect: @escaping @Sendable () -> Void) async throws -> AttachResult {
        guard !fails, let snapshot = snapshots[activeSessionId] else {
            throw DaemonClient.ClientError.connectionClosed
        }
        let handle = CacheHandle()
        results[activeSessionId] = handle
        return AttachResult(snapshot: snapshot, handle: handle)
    }
}

@MainActor private struct CacheRig {
    let vm: FleetViewModel
    let attacher = CacheAttacher()
    let cache: TranscriptCache
    let directory: URL

    init(enabled: Bool = true) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cache = TranscriptCache(enabled: enabled, maxEntryTextBytes: 24)
        let fleetURL = directory.appendingPathComponent("fleet.json")
        try Data(#"{"version":1,"bots":[{"name":"bot-alpha","sessionId":"fake-alpha","status":"active"}]}"#.utf8).write(to: fleetURL)
        vm = FleetViewModel(store: StateStore(url: directory.appendingPathComponent("state.json")),
                            rosterService: RosterService(fleetFile: FleetFile(url: fleetURL), lister: CacheListen()),
                            attacher: attacher, fleetStore: FleetStore(url: fleetURL), killer: nil, transcriptCache: cache)
    }

    func roster(_ rows: [SidebarEntry], failure: RosterFailure? = nil) {
        vm.applyRosterSnapshot(.init(bots: rows, renames: [], fetchedAt: Date(), failure: failure))
    }

    func start() async {
        await attacher.set(cacheTestRootSnapshot(alpha, ["old text"]))
        await attacher.set(cacheTestRootSnapshot(beta, ["beta text"]))
        roster([alpha, beta])
        vm.select(alpha.key)
        await vm.attachTask?.value
    }

    func leave() async {
        vm.select(beta.key)
        await vm.attachTask?.value
    }

    func clean() {
        vm.stop()
        try? FileManager.default.removeItem(at: directory)
    }
}

@Suite @MainActor struct TranscriptCacheIntegrationTests {
    @Test(arguments: [["old text"], ["old text", "new"], ["changed"]])
    func secondVisitAndReplacement(_ new: [String]) async throws {
        let rig = try CacheRig()
        defer { rig.clean() }
        await rig.start()
        #expect(rig.cache.entry(durableSessionId: alpha.sessionId) != nil)
        await rig.leave()
        await rig.attacher.set(cacheTestRootSnapshot(alpha, new, sequence: 6))
        rig.vm.select(alpha.key)
        #expect(rig.vm.transcriptSource == .saved)
        #expect(rig.vm.connectionState == .attaching)
        let revision = rig.vm.conversation.itemsRevision
        await rig.vm.attachTask?.value
        #expect(rig.vm.transcriptSource == .live)
        #expect(rig.vm.conversation.itemsRevision == revision + (new == ["old text"] ? 0 : 1))
    }

    @Test(arguments: [true, false])
    func emptyRefreshForgetsEarlierHistory(_ enabled: Bool) async throws {
        let rig = try CacheRig(enabled: enabled)
        defer { rig.clean() }
        await rig.start()
        await rig.leave()
        await rig.attacher.set(cacheTestRootSnapshot(alpha, [], sequence: 6))
        rig.vm.select(alpha.key)
        #expect(rig.vm.transcriptSource == (enabled ? .saved : .none))
        await rig.vm.attachTask?.value
        #expect(rig.vm.conversation.items.isEmpty)
        #expect(rig.cache.entry(durableSessionId: alpha.sessionId) == nil)
        await rig.leave()
        rig.vm.select(alpha.key)
        #expect(rig.vm.transcriptSource == .none)
        #expect(rig.vm.conversation.items.isEmpty)
    }

    @Test(arguments: [true, false])
    func rejectedRefreshDoesNotStartAndManualRetryClearsSavedView(_ proven: Bool) async throws {
        let rig = try CacheRig()
        defer { rig.clean() }
        await rig.start()
        await rig.leave()
        await rig.attacher.set(cacheTestRootSnapshot(alpha, ["old response"], sequence: proven ? 4 : 6, proven: proven))
        rig.vm.select(alpha.key)
        #expect(rig.vm.transcriptSource == .saved)
        await rig.vm.attachTask?.value
        let rejected = try #require(await rig.attacher.handle(alpha))
        #expect(rejected.starts == 0)
        #expect(rejected.detaches == 1)
        #expect(rig.vm.transcriptSource == .saved)
        #expect(rig.vm.savedTranscriptRefreshError != nil)
        #expect(rig.vm.selectedContinueAction == nil)
        #expect(rig.cache.entry(durableSessionId: alpha.sessionId) == nil)
        rig.vm.retryAttach()
        #expect(rig.vm.transcriptSource == .none)
        await rig.vm.attachTask?.value
        #expect(rig.vm.transcriptSource == .live)
        #expect(rejected.detaches == 1)
    }

    @Test func failedRefreshAndRosterKeepCopyButSuccessfulRemovalDoesNot() async throws {
        let rig = try CacheRig()
        defer { rig.clean() }
        await rig.start()
        await rig.leave()
        await rig.attacher.setFailure(true)
        rig.vm.select(alpha.key)
        await rig.vm.attachTask?.value
        #expect(rig.vm.transcriptSource == .saved)
        #expect(rig.vm.savedTranscriptRefreshError != nil)
        rig.roster([beta], failure: .daemonUnreachable("fake drop"))
        #expect(rig.cache.entry(durableSessionId: alpha.sessionId) != nil)
        rig.roster([beta])
        #expect(rig.cache.entry(durableSessionId: alpha.sessionId) == nil)
    }

    @Test func localRetireAndArchiveRemoveRememberedCopies() async throws {
        let rig = try CacheRig()
        defer { rig.clean() }
        await rig.start()
        rig.vm.requestRetireBot(alpha.key)
        let retire = try #require(rig.vm.beginRetireBot(rig.vm.pendingRetireBot))
        await retire.value
        #expect(rig.cache.entry(durableSessionId: alpha.sessionId) == nil)

        let session = beta.withKind(.sessions)
        rig.vm.applyRosterSnapshot(.init(bots: [], sessions: [session], renames: [], fetchedAt: Date()))
        _ = rig.vm.select(key: session.key, in: .sessions)
        await rig.vm.attachTask?.value
        #expect(rig.cache.entry(durableSessionId: session.sessionId) != nil)
        await rig.vm.archiveSession(session.key)
        #expect(rig.cache.entry(durableSessionId: session.sessionId) == nil)
    }

    @Test func overBudgetRefreshAndSameNameRebirthCannotReviveCopy() async throws {
        let rig = try CacheRig()
        defer { rig.clean() }
        await rig.start()
        await rig.leave()
        await rig.attacher.set(cacheTestRootSnapshot(alpha, [String(repeating: "x", count: 25)], sequence: 6))
        rig.vm.select(alpha.key)
        await rig.vm.attachTask?.value
        #expect(rig.cache.entry(durableSessionId: alpha.sessionId) == nil)
        await rig.attacher.set(cacheTestRootSnapshot(alpha, ["old text"], sequence: 7))
        rig.vm.retryAttach()
        await rig.vm.attachTask?.value
        #expect(rig.cache.entry(durableSessionId: alpha.sessionId) != nil)
        let successor = SidebarEntry(kind: .bots, key: alpha.key, sessionId: "fake-successor",
                                     activeSessionId: "fake-live-successor", isOnline: true)
        rig.roster([successor, beta])
        #expect(rig.vm.transcriptSource == .none)
        #expect(rig.vm.conversation.items.isEmpty)
        #expect(rig.cache.entry(durableSessionId: alpha.sessionId) == nil)
    }
}
