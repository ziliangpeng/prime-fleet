import Foundation
import Testing
@testable import FleetCore

private let id = "fake-guarded-durable"
private let live = "fake-guarded-live"
private let model = "fake-model"
private let row = SidebarEntry(kind: .bots, key: "bot-alpha", sessionId: id, activeSessionId: live,
                               isOnline: true, status: SessionStatus(modelId: model, modelProvider: "fake-provider"))
private let offlineRow = SidebarEntry(kind: .bots, key: row.key, sessionId: id)
private let other = SidebarEntry(kind: .bots, key: "bot-beta", sessionId: "fake-other")
private let clockDate = Date(timeIntervalSince1970: 1_700_000_000)

private enum ListFault: String, CaseIterable, Sendable {
    case noRow, twoRows, worker, child, differentModel, implicitResponse, errorInfo
}

private final class GuardedDaemon: FakeSocketDaemon, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [JSONValue] = []
    private let fault: ListFault?
    private let acknowledge: Bool
    private let holdList: Bool
    let listEntered = TestSignal()
    let releaseList = DispatchSemaphore(value: 0)
    let sawPrompt = TestSignal()

    init(fault: ListFault?, acknowledge: Bool, holdList: Bool) throws {
        self.fault = fault
        self.acknowledge = acknowledge
        self.holdList = holdList
        try super.init(pathPrefix: "pf-guarded")
    }

    var prompts: [JSONValue] { lock.withLock { recorded } }

    override func handle(line: String, fd: Int32) {
        guard let envelope = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
              let request = envelope["id"], let command = envelope["command"],
              let kind = command["type"]?.stringValue else { return }
        var response: [String: JSONValue] = ["id": request, "command": .string(kind), "success": .bool(true)]
        if fault != .implicitResponse { response["type"] = .string("response") }
        switch kind {
        case "list":
            listEntered.signal()
            if holdList { releaseList.wait() }
            var root: [String: JSONValue] = [
                "activeSessionId": .string(live), "sessionId": .string(id), "rlmDepth": .int(0),
                "runtimeKind": .string("top-level"), "workerState": .string("ready"),
                "workerInstanceId": .string(fault == .worker ? "fake-wrong-worker" : "fake-worker"),
                "model": cacheTestModel(fault == .differentModel ? "fake-wrong-model" : model),
            ]
            if fault == .child { root["rlmChildId"] = .string("fake-child") }
            if fault == .errorInfo { response["errorInfo"] = .object(["code": .string("fake-error")]) }
            let rows: [JSONValue] = fault == .noRow ? [] : (fault == .twoRows ? [.object(root), .object(root)] : [.object(root)])
            response["data"] = .object(["sessions": .array(rows)])
        case "prompt":
            lock.withLock { recorded.append(command) }
            sawPrompt.signal()
            if !acknowledge { _ = shutdown(fd, SHUT_RDWR); return }
        default: break
        }
        if let data = try? JSONEncoder().encode(JSONValue.object(response)) {
            writeAll(fd, String(decoding: data, as: UTF8.self) + "\n")
        }
    }
}

private final class GuardedHandle: AttachedSessionHandle, @unchecked Sendable {
    let gate: EventGate
    private let permitsHandoff: Bool

    init(liveID: String, generation: String?, prior: [String], held: [DaemonEventFrame], permitsHandoff: Bool,
         onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
         onDisconnect: @escaping @Sendable () -> Void) {
        self.permitsHandoff = permitsHandoff
        gate = EventGate(activeSessionId: liveID, onEvent: onEvent, onDisconnect: onDisconnect)
        held.forEach(gate.receiveEvent)
        gate.setEventGenerations(current: generation, prior: prior)
    }

    func startDeliveringEvents() { gate.start() }
    func detach() async { gate.cancel() }
    @MainActor func handoffIfNotRevoked(_ submit: () -> Bool) -> Bool {
        permitsHandoff && gate.handoffIfNotRevoked(submit)
    }
}

private actor GuardedAttacher: SessionAttacher {
    private var attachResult: DaemonSnapshot
    private var block: TestSignal?
    private var entered: TestSignal?
    private var heldFrames: [DaemonEventFrame] = []
    private var fails = false
    private let permitsHandoff: Bool
    private(set) var handle: GuardedHandle?

    init(permitsHandoff: Bool) {
        self.permitsHandoff = permitsHandoff
        attachResult = cacheTestRootSnapshot(row, ["original history"])
    }

    func hold(_ snapshot: DaemonSnapshot, frames: [DaemonEventFrame] = [], fail: Bool = false) -> (TestSignal, TestSignal) {
        let started = TestSignal()
        let resume = TestSignal()
        attachResult = snapshot
        block = resume
        entered = started
        heldFrames = frames
        fails = fail
        return (started, resume)
    }

    func attach(activeSessionId: String, resumeCursor: ResumeCursor?,
                onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
                onDisconnect: @escaping @Sendable () -> Void) async throws -> AttachResult {
        try await attach(activeSessionId: activeSessionId, resumeCursor: resumeCursor, trace: nil,
                         durableSessionId: id, priorEventGenerations: [], onEvent: onEvent, onDisconnect: onDisconnect)
    }

    func attach(activeSessionId: String, resumeCursor: ResumeCursor?, trace: AttachTrace?, durableSessionId: String?,
                priorEventGenerations: [String], onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
                onDisconnect: @escaping @Sendable () -> Void) async throws -> AttachResult {
        let snapshot = attachResult
        let shouldFail = fails
        fails = false
        let handle = GuardedHandle(liveID: activeSessionId, generation: snapshot.lastEventGeneration,
                                   prior: priorEventGenerations, held: heldFrames, permitsHandoff: permitsHandoff,
                                   onEvent: onEvent, onDisconnect: onDisconnect)
        self.handle = handle
        heldFrames = []
        let blocked = block
        block = nil
        entered?.signal()
        entered = nil
        await blocked?.wait()
        if shouldFail { throw DaemonClient.ClientError.connectionClosed }
        return AttachResult(snapshot: snapshot, handle: handle)
    }
}

private struct GuardedTestSender: GuardedSessionSender {
    let transport: DaemonSessionSender
    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        try await transport.send(activeSessionId: activeSessionId, message: message, mode: mode)
    }
    func openSavedSession(sessionPath: String) async throws -> String { live }
    func sendGuarded(activeSessionId: String, message: String, mode: SendMode,
                     admit: GuardedPromptAdmission) async -> RebirthDeliveryOutcome {
        await transport.sendGuarded(activeSessionId: activeSessionId, message: message, mode: mode, admit: admit)
    }
}

private struct GuardedLister: SessionLister {
    func listSessions() async throws -> [DaemonSessionInfo] { throw DaemonClient.ClientError.connectionClosed }
}

private final class GuardedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 0
    let timerEntered = TestSignal()
    let releaseDeadline = TestSignal()
    func advance() { lock.withLock { time += 10 }; releaseDeadline.signal() }
    func now() -> TimeInterval { lock.withLock { time } }
    func sleep(_ seconds: TimeInterval) async {
        if seconds >= 9 { timerEntered.signal(); await releaseDeadline.wait() }
    }
}

@MainActor private struct GuardedRig {
    let daemon: GuardedDaemon
    let attacher: GuardedAttacher
    let vm: FleetViewModel
    let directory: URL
    let clock = GuardedClock()
    let transcriber = FakeVoiceTranscriber()

    init(fault: ListFault? = nil, permit: Bool = true, acknowledge: Bool = true, holdList: Bool = false) throws {
        daemon = try GuardedDaemon(fault: fault, acknowledge: acknowledge, holdList: holdList)
        attacher = GuardedAttacher(permitsHandoff: permit)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let testClock = clock
        let stateStore = StateStore(url: directory.appendingPathComponent("state.json"))
        var state = AppState()
        state.voiceInput = VoiceInputConfig(endpointURL: "https://example.invalid/v1/audio/transcriptions", model: "fake")
        try stateStore.save(state)
        vm = FleetViewModel(store: stateStore,
                            rosterService: RosterService(fleetFile: FleetFile(url: directory.appendingPathComponent("fleet.json")),
                                                         lister: GuardedLister()),
                            attacher: attacher,
                            sender: GuardedTestSender(transport: .init(socketPath: daemon.socketPath)),
                            voiceRecorder: FakeVoiceRecorder(), voiceTranscriber: transcriber, killer: nil,
                            reconnectDelay: 60, now: { clockDate }, sleep: { await testClock.sleep($0) },
                            transcriptCache: TranscriptCache())
        vm.sendAdmissionClock = testClock.now
    }

    func start() async {
        vm.applyRosterSnapshot(.init(bots: [row, other], renames: [], fetchedAt: clockDate))
        vm.select(row.key)
        await vm.attachTask?.value
        vm.select(other.key)
    }

    func revisit(_ snapshot: DaemonSnapshot? = nil, held: [DaemonEventFrame] = [], fail: Bool = false) async -> TestSignal {
        let (entered, release) = await attacher.hold(snapshot ?? cacheTestRootSnapshot(row, ["original history"], sequence: 6),
                                                     frames: held, fail: fail)
        vm.select(row.key)
        await entered.wait()
        #expect(vm.transcriptSource == .saved)
        return release
    }

    func recordClip(_ text: String, multi: Bool = true) async throws -> VoiceClipItem {
        transcriber.result = .success(text)
        vm.setMultiClipVoiceMode(multi)
        vm.startVoiceRecording(for: row)
        vm.beginStopVoiceRecording()
        await vm.awaitPendingVoiceTranscriptions()
        return try #require(vm.voiceClipsByKey[row.key]?.last)
    }

    func stop() {
        clock.releaseDeadline.signal()
        daemon.releaseList.signal()
        vm.stop()
        daemon.stop()
        try? FileManager.default.removeItem(at: directory)
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct GuardedSendIntegrationTests {
    @Test func capturesDraftBeforeRefreshAndSubmitsExactlyOnce() async throws {
        let rig = try GuardedRig()
        defer { rig.stop() }
        await rig.start()
        let release = await rig.revisit()
        rig.vm.setDraft("first wire text", for: row.key)
        let task = try #require(rig.vm.beginSendAction(for: row.key))
        #expect(rig.vm.draft(for: row.key).isEmpty)
        #expect(rig.vm.pendingMessages(for: row.key).first?.isPreparing == true)
        rig.vm.setDraft("new draft", for: row.key)
        rig.vm.setMultiClipVoiceMode(true)
        #expect(rig.vm.beginSendAction(for: row.key) == nil)
        release.signal()
        await task.value
        #expect(rig.daemon.prompts.map { $0["message"] } == [.string("first wire text")])
        #expect(rig.vm.draft(for: row.key) == "new draft")
        #expect(rig.vm.pendingMessages(for: row.key).first?.isPreparing == false)
    }

    @Test(arguments: ListFault.allCases) fileprivate func refusesMalformedFinalList(_ fault: ListFault) async throws {
        let rig = try GuardedRig(fault: fault)
        defer { rig.stop() }
        await rig.start()
        let release = await rig.revisit()
        rig.vm.setDraft("keep my draft", for: row.key)
        let task = try #require(rig.vm.beginSendAction(for: row.key))
        release.signal()
        await task.value
        #expect(rig.daemon.prompts.isEmpty)
        #expect(rig.vm.pendingMessages(for: row.key).isEmpty)
        #expect(!rig.vm.isSending(row.key))
        #expect(rig.vm.draft(for: row.key) == "keep my draft")
        #expect(rig.vm.sendError(for: row.key)?.hasPrefix("Not sent:") == true)
    }

    @Test func changesRootThenReturnsBeforeDeliveryWithoutSending() async throws {
        let rig = try GuardedRig()
        defer { rig.stop() }
        await rig.start()
        let release = await rig.revisit()
        rig.vm.setDraft("stay on original row", for: row.key)
        let task = try #require(rig.vm.beginSendAction(for: row.key))
        rig.vm.select(other.key)
        rig.vm.select(row.key)
        release.signal()
        await task.value
        #expect(rig.daemon.prompts.isEmpty)
        #expect(rig.vm.draft(for: row.key) == "stay on original row")
        #expect(rig.vm.draft(for: other.key).isEmpty)
    }

    @Test func localThinkingPickRefusesEvenWhenFinalListWouldStillMatch() async throws {
        let rig = try GuardedRig(holdList: true)
        defer { rig.stop() }
        await rig.start()
        let release = await rig.revisit()
        rig.vm.setDraft("unchanged", for: row.key)
        let task = try #require(rig.vm.beginQuickReply("OK", for: row.key))
        release.signal()
        await rig.daemon.listEntered.wait()
        _ = rig.vm.beginThinkingChange(to: .low)
        await task.value
        #expect(rig.daemon.prompts.isEmpty)
        #expect(rig.vm.draft(for: row.key) == "unchanged")
        #expect(rig.vm.sendError(for: row.key)?.contains("model changed") == true)
    }

    @Test func permissionExpiresWhileListIsBlocked() async throws {
        let rig = try GuardedRig(holdList: true)
        defer { rig.stop() }
        await rig.start()
        let release = await rig.revisit()
        let task = try #require(rig.vm.beginQuickReply("OK", for: row.key))
        release.signal()
        await rig.clock.timerEntered.wait()
        await rig.daemon.listEntered.wait()
        rig.clock.advance()
        await task.value
        #expect(!rig.vm.isSending(row.key))
        #expect(rig.vm.pendingMessages(for: row.key).isEmpty)
        #expect(rig.daemon.prompts.isEmpty)
        rig.daemon.releaseList.signal()
        #expect(rig.vm.sendError(for: row.key)?.hasPrefix("Not sent:") == true)
    }

    @Test(arguments: [true, false]) func separatesHandoffRefusalFromUncertainDelivery(_ permit: Bool) async throws {
        let rig = try GuardedRig(permit: permit, acknowledge: false)
        defer { rig.stop() }
        await rig.start()
        let release = await rig.revisit()
        let task = try #require(rig.vm.beginQuickReply("OK", for: row.key))
        release.signal()
        await task.value
        #expect(rig.daemon.prompts.count == (permit ? 1 : 0))
        #expect(rig.vm.pendingMessages(for: row.key).isEmpty)
        #expect(rig.vm.sendError(for: row.key)?.hasPrefix("Not sent:") == !permit)
    }

    @Test(arguments: ["available", "missing", "mismatch"])
    func offlineSendBindsOnlyAnAgreedModelFromItsOpenedRoot(_ condition: String) async throws {
        let rig = try GuardedRig()
        defer { rig.stop() }
        await rig.start()
        rig.vm.applyRosterSnapshot(.init(bots: [offlineRow, other], renames: [], fetchedAt: clockDate))
        let snapshot = cacheTestRootSnapshot(row, ["original history"], sequence: 6,
                                             stateModel: condition == "missing" ? nil : model,
                                             summaryModel: condition == "mismatch" ? "fake-model-b" : model)
        let (entered, release) = await rig.attacher.hold(snapshot)
        rig.vm.select(offlineRow.key)
        #expect(rig.vm.transcriptSource == .saved)
        let task = try #require(rig.vm.beginQuickReply("OK", for: row.key))
        await entered.wait()
        release.signal()
        await task.value
        #expect(rig.daemon.prompts.count == (condition == "available" ? 1 : 0))
    }

    @Test func aRevocationReceivedWhileFinalListWaitsPreventsTheWirePrompt() async throws {
        let rig = try GuardedRig(holdList: true)
        defer { rig.stop() }
        await rig.start()
        let release = await rig.revisit()
        let task = try #require(rig.vm.beginQuickReply("OK", for: row.key))
        release.signal()
        await rig.daemon.listEntered.wait()
        let handle = try #require(await rig.attacher.handle)
        handle.gate.receiveEvent(.init(type: "session_replaced", value: .object(["activeSessionId": .string(live)])))
        rig.daemon.releaseList.signal()
        await task.value
        #expect(rig.daemon.prompts.isEmpty)
        #expect(rig.vm.pendingMessages(for: row.key).isEmpty)
    }

    @Test func refreshAndRetryWithoutAPressNeverSend() async throws {
        let rig = try GuardedRig()
        defer { rig.stop() }
        await rig.start()
        let release = await rig.revisit()
        release.signal()
        await rig.vm.attachTask?.value
        rig.vm.retryAttach()
        await rig.vm.attachTask?.value
        #expect(rig.daemon.prompts.isEmpty)
    }

    @Test(arguments: [true, false]) func discardedCapturedClipRefusesButNewClipDoesNotAlterBatch(_ discard: Bool) async throws {
        let rig = try GuardedRig()
        defer { rig.stop() }
        await rig.start()
        let release = await rig.revisit()
        let clip = try await rig.recordClip("captured clip")
        let task = try #require(rig.vm.beginUnsentVoiceClipsSend(for: row.key))
        if discard {
            rig.vm.discardVoiceClip(clip.id)
            #expect(rig.vm.voiceClipsByKey[row.key]?.first?.deliveryState == .discarded)
        } else {
            _ = try await rig.recordClip("new clip")
        }
        release.signal()
        await task.value
        #expect(rig.daemon.prompts.map { $0["message"] } == (discard ? [] : [.string("captured clip")]))
    }

    @Test func autoSendVoiceRetainsTheGuardThroughTranscriptionAndRootChange() async throws {
        let rig = try GuardedRig()
        defer { rig.stop() }
        await rig.start()
        let release = await rig.revisit()
        let began = TestSignal()
        let finish = TestSignal()
        rig.transcriber.result = .success("do not retarget")
        rig.transcriber.onCall = { began.signal(); await finish.wait() }
        rig.vm.startVoiceRecording(for: row)
        rig.vm.beginStopVoiceRecording()
        await began.wait()
        release.signal()
        await rig.vm.attachTask?.value
        rig.vm.select(other.key)
        finish.signal()
        await rig.vm.awaitPendingVoiceTranscriptions()
        #expect(rig.daemon.prompts.isEmpty)
        let clip = try #require(rig.vm.voiceClipsByKey[row.key]?.last)
        #expect(clip.canRetryTranscription)
        #expect(clip.transcriptionError?.contains("Not sent:") == true)
    }

    @Test(arguments: [false, true]) func badAttachRefusesAndFreshPressCanSend(_ rejected: Bool) async throws {
        let rig = try GuardedRig()
        defer { rig.stop() }
        await rig.start()
        let broken = cacheTestRootSnapshot(row, ["original history"], sequence: 6, proven: !rejected)
        let release = await rig.revisit(broken, fail: !rejected)
        let task = try #require(rig.vm.beginQuickReply("OK", for: row.key))
        await rig.clock.timerEntered.wait()
        release.signal()
        await task.value
        #expect(rig.daemon.prompts.isEmpty)
        let good = cacheTestRootSnapshot(row, ["original history"], sequence: 7)
        let (entered, release2) = await rig.attacher.hold(good)
        rig.vm.retryAttach()
        await entered.wait()
        release2.signal()
        await rig.vm.attachTask?.value
        #expect(rig.daemon.prompts.isEmpty)
        await rig.vm.beginQuickReply("OK", for: row.key)?.value
        #expect(rig.daemon.prompts.count == 1)
    }
}
