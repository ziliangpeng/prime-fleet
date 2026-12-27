import Foundation
import Testing
@testable import FleetCore

// Unit tests for multi-clip voice mode (requirements/system/voice.md,
// requirements/ui/voice.md): default single-clip auto-send preserved,
// continuous multi-clip recording into unsent clips, explicit single-prompt
// batch Send joined in recording order with blank lines, mark-sent only on
// daemon acceptance, duplicate-send guard, draft preservation on errors,
// session scoping / cross-session & rebirth isolation, retry staying unsent,
// persistence across reloads, and mid-recording Multi switching deciding the
// clip's disposition at Stop with BTW precedence preserved.

private func makeMultiClipTempDir(_ prefix: String = "pf-multiclip") -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeMultiClipFleetJSON(_ dir: URL, botsJSON: String) -> FleetFile {
    let url = dir.appendingPathComponent("fleet/fleet.json")
    try! FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    let payload = "{\"version\": 1, \"bots\": [\(botsJSON)]}"
    try! Data(payload.utf8).write(to: url)
    return FleetFile(url: url)
}

private func makeTestClock(_ start: Date = Date(timeIntervalSince1970: 1_772_355_600)) -> MultiClipFakeClock {
    MultiClipFakeClock(start)
}

private final class MultiClipFakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ date: Date) { current = date }

    func now() -> Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

@MainActor
private final class QueuedVoiceTranscriber: VoiceTranscribing {
    var results: [Result<String, Error>] = []
    var onCall: ((Int) async -> Void)?
    private(set) var callCount = 0

    func transcribe(audioURL: URL, config: VoiceInputConfig) async throws -> String {
        let index = callCount
        callCount += 1
        await onCall?(index)
        guard index < results.count else { return "Clip \(index + 1)" }
        return try results[index].get()
    }
}

private final class GatedVoiceSender: SessionSender, @unchecked Sendable {
    struct SendCall: Equatable, Sendable {
        let activeSessionId: String
        let message: String
        let mode: SendMode
    }

    private let lock = NSLock()
    private var callsStorage: [SendCall] = []
    private var sideQuestionStreams: [String: AsyncThrowingStream<SideQuestionTurn, Error>.Continuation] = [:]
    private var sideQuestionStartsStorage: [String] = []
    var sendError: Error?
    var beforeSend: (@Sendable () async -> Void)?
    var beforeOpenSavedSession: (@Sendable () async -> Void)?
    var openSavedSessionID = "woken-live-id"

    var calls: [SendCall] { lock.withLock { callsStorage } }
    var sideQuestionStarts: [String] { lock.withLock { sideQuestionStartsStorage } }

    func openSavedSession(sessionPath: String) async throws -> String {
        await beforeOpenSavedSession?()
        return openSavedSessionID
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        await beforeSend?()
        let error = lock.withLock { () -> Error? in
            callsStorage.append(SendCall(activeSessionId: activeSessionId, message: message, mode: mode))
            return sendError
        }
        if let error { throw error }
    }

    func startSideQuestion(
        activeSessionId: String,
        sideQuestionId: String,
        question: String,
        previousTurns: [SideQuestionPreviousTurn]
    ) async throws -> AsyncThrowingStream<SideQuestionTurn, Error> {
        let (stream, continuation) = AsyncThrowingStream<SideQuestionTurn, Error>.makeStream()
        lock.withLock {
            sideQuestionStartsStorage.append(question)
            sideQuestionStreams[sideQuestionId] = continuation
        }
        continuation.yield(
            SideQuestionTurn(id: sideQuestionId, question: question, answer: "", status: .running)
        )
        return stream
    }

    func abortSideQuestion(activeSessionId: String, sideQuestionId: String) async throws {
        let cont = lock.withLock { sideQuestionStreams.removeValue(forKey: sideQuestionId) }
        cont?.finish()
    }

    func finishSideQuestions() {
        let continuations = lock.withLock { () -> [AsyncThrowingStream<SideQuestionTurn, Error>.Continuation] in
            let all = Array(sideQuestionStreams.values)
            sideQuestionStreams.removeAll()
            return all
        }
        for cont in continuations { cont.finish() }
    }
}

private struct ProvisionalMultiClipCreator: SessionCreator {
    let activeSessionId: String

    func createSession(config: NewSessionConfig) async throws -> CreatedSession {
        CreatedSession(activeSessionId: activeSessionId, sessionId: nil, sessionFile: nil)
    }
}

private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var enteredContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var hasEntered = false
    private var isReleased = false

    func wait() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let resumeImmediately: Bool = lock.withLock {
                hasEntered = true
                if let waiter = enteredContinuation {
                    enteredContinuation = nil
                    waiter.resume()
                }
                if isReleased { return true }
                releaseContinuation = cont
                return false
            }
            if resumeImmediately { cont.resume() }
        }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let alreadyEntered: Bool = lock.withLock {
                if hasEntered { return true }
                enteredContinuation = cont
                return false
            }
            if alreadyEntered { cont.resume() }
        }
    }

    func release() {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            isReleased = true
            let c = releaseContinuation
            releaseContinuation = nil
            return c
        }
        cont?.resume()
    }
}

private func waitUntilMain(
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

@MainActor
private func makeMultiClipFixture(
    dir: URL? = nil,
    bots: [(name: String, sessionId: String, activeId: String)] = [
        ("bot-alpha", "session-alpha", "live-alpha"),
        ("bot-beta", "session-beta", "live-beta"),
    ],
    extraSessions: [DaemonSessionInfo] = [],
    clock: MultiClipFakeClock = makeTestClock(),
    maxClips: Int? = nil,
    transcriber: QueuedVoiceTranscriber = QueuedVoiceTranscriber(),
    sender: GatedVoiceSender = GatedVoiceSender(),
    creator: any SessionCreator = DaemonSessionCreator()
) async -> (
    vm: FleetViewModel,
    recorder: FakeVoiceRecorder,
    transcriber: QueuedVoiceTranscriber,
    sender: GatedVoiceSender,
    lister: FakeVoiceLister,
    store: VoiceClipStore,
    dir: URL
) {
    let tempDir = dir ?? makeMultiClipTempDir()
    let botsJSON = bots.map { bot in
        """
        {"name": "\(bot.name)", "status": "active", "sessionId": "\(bot.sessionId)", "transcript": "/tmp/\(bot.sessionId).jsonl"}
        """
    }.joined(separator: ",")
    let fleetFile = writeMultiClipFleetJSON(tempDir, botsJSON: botsJSON)
    let stateStore = StateStore(url: tempDir.appendingPathComponent("state.json"))
    var state = AppState()
    state.voiceInput = VoiceInputConfig(
        endpointURL: "https://example.invalid/v1/audio/transcriptions",
        model: "whisper-fake"
    )
    state.voiceClipsMaxCount = maxClips
    try! stateStore.save(state)

    let sessions = bots.map { bot in
        DaemonSessionInfo(
            activeSessionId: bot.activeId,
            sessionId: bot.sessionId,
            name: bot.name,
            hasLiveWorker: true,
            sessionFile: "/tmp/\(bot.sessionId).jsonl"
        )
    } + extraSessions
    let lister = FakeVoiceLister(sessions: sessions)
    let recorder = FakeVoiceRecorder()

    let vm = FleetViewModel(
        store: stateStore,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: EmptyTranscriptAttacher(),
        sender: sender,
        voiceRecorder: recorder,
        voiceTranscriber: transcriber,
        creator: creator,
        now: { clock.now() }
    )
    await vm.refreshNow()
    _ = await waitUntilMain { vm.connectionState == .attached }
    return (vm, recorder, transcriber, sender, lister, vm.voiceClipStore, tempDir)
}

@Test @MainActor func defaultSingleClipModeAutoSendsAndMarksSent() async {
    let clock = makeTestClock()
    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [.success("Hello single clip")]
    transcriber.onCall = { _ in clock.advance(1.2) }

    let f = await makeMultiClipFixture(clock: clock, transcriber: transcriber)
    await MainActor.run {
        #expect(f.vm.isMultiClipVoiceMode == false)
        let alpha = f.vm.selectedEntry!
        f.vm.startVoiceRecording(for: alpha)
    }
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()

    #expect(f.sender.calls.count == 1)
    #expect(f.sender.calls[0].activeSessionId == "live-alpha")
    #expect(f.sender.calls[0].message.hasSuffix("Hello single clip"))
    #expect(f.sender.calls[0].mode == .steer)
    await MainActor.run {
        let clips = f.vm.voiceClipsByKey["bot-alpha"] ?? []
        #expect(clips.count == 1)
        #expect(clips[0].deliveryState == .sent)
        #expect(f.vm.unsentVoiceClips(for: "bot-alpha").isEmpty)
    }
}

@Test(arguments: [false, true])
@MainActor func acceptedSingleVoiceClipWithFailedIndexWriteCannotRetryUntilPersisted(selectOtherSession: Bool) async throws {
    let gate = AsyncGate()
    let transcriber = QueuedVoiceTranscriber()
    transcriber.onCall = { call in
        if call == 0 { await gate.wait() }
    }
    let f = await makeMultiClipFixture(transcriber: transcriber)
    let files = FileManager.default
    let path = f.store.clipsDirectory.path
    defer {
        gate.release()
        f.vm.stop()
        try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        try? files.removeItem(at: f.dir)
    }
    let key = "bot-alpha"
    let alpha = try #require(f.vm.selectedEntry)
    let warning = VoiceInputError.acceptedBatchNotSaved.errorDescription
    #expect(!f.vm.isMultiClipVoiceMode)
    f.vm.startVoiceRecording(for: alpha)
    await f.vm.stopAndSendVoiceRecording()
    await gate.waitUntilEntered()
    let clip = try #require(f.store.clips(forKey: key, sessionId: alpha.sessionId).first)

    // Deny index writes once the recording exists, but let delivery succeed.
    try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
    if selectOtherSession { f.vm.select("bot-beta") }
    gate.release()
    await f.vm.awaitPendingVoiceTranscriptions()

    #expect(f.sender.calls.count == 1)
    #expect(f.sender.calls.first?.activeSessionId == "live-alpha")
    try #require(f.store.clips(forKey: key, sessionId: alpha.sessionId).map(\.deliveryState) == [.autoSend])
    #expect(f.vm.voiceClipsByKey[key]?.first?.deliveryState == .sent)
    #expect(f.vm.voiceClipsByKey[key]?.first?.canRetryTranscription == false)
    #expect(f.vm.voiceInputError == (selectOtherSession ? nil : warning))

    f.vm.select("bot-beta")
    #expect(f.vm.voiceInputError == nil)
    f.vm.select(key)
    let reselected = try #require(f.vm.voiceClipsByKey[key]?.first)
    #expect(reselected.id == clip.id)
    #expect(reselected.deliveryState == .sent)
    #expect(!reselected.canRetryTranscription)
    #expect(f.vm.voiceInputError == warning)
    f.vm.retryVoiceClip(clip.id)
    await f.vm.awaitPendingVoiceTranscriptions()
    #expect(f.sender.calls.count == 1)
    #expect(transcriber.callCount == 1)

    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
    f.vm.select("bot-beta")
    f.vm.select(key)
    #expect(f.store.clips(forKey: key, sessionId: alpha.sessionId).map(\.deliveryState) == [.sent])
    #expect(f.vm.voiceInputError == nil)
    #expect(f.sender.calls.count == 1)
    #expect(transcriber.callCount == 1)

    // The next app launch is safe once the accepted status is on disk.
    f.vm.stop()
    let restarted = await makeMultiClipFixture(dir: f.dir)
    defer { restarted.vm.stop() }
    let restored = try #require(restarted.vm.voiceClipsByKey[key]?.first)
    #expect(restored.id == clip.id)
    #expect(restored.deliveryState == .sent)
    #expect(!restored.canRetryTranscription)
    #expect(restarted.vm.voiceInputError == nil)
    restarted.vm.retryVoiceClip(clip.id)
    await restarted.vm.awaitPendingVoiceTranscriptions()
    #expect(restarted.sender.calls.isEmpty)
    #expect(restarted.transcriber.callCount == 0)
}

@Test @MainActor func laterSingleVoiceClipAcceptancePersistsEarlierClipWithoutReselection() async throws {
    let gate = AsyncGate()
    let transcriber = QueuedVoiceTranscriber()
    transcriber.onCall = { call in
        if call == 0 { await gate.wait() }
    }
    let clock = makeTestClock()
    let f = await makeMultiClipFixture(clock: clock, transcriber: transcriber)
    let files = FileManager.default
    let path = f.store.clipsDirectory.path
    defer {
        gate.release()
        f.vm.stop()
        try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        try? files.removeItem(at: f.dir)
    }
    let alpha = try #require(f.vm.selectedEntry)
    f.vm.startVoiceRecording(for: alpha)
    await f.vm.stopAndSendVoiceRecording()
    await gate.waitUntilEntered()
    try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
    gate.release()
    await f.vm.awaitPendingVoiceTranscriptions()

    let first = try #require(f.store.clips(forKey: alpha.key, sessionId: alpha.sessionId).first)
    try #require(first.deliveryState == .autoSend)
    #expect(f.vm.voiceInputError == VoiceInputError.acceptedBatchNotSaved.errorDescription)
    #expect(f.sender.calls.count == 1)

    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
    clock.advance(1)
    f.vm.startVoiceRecording(for: alpha)
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()

    let persisted = f.store.clips(forKey: alpha.key, sessionId: alpha.sessionId)
    #expect(persisted.first?.id == first.id)
    #expect(persisted.map(\.deliveryState) == [.sent, .sent])
    #expect(f.vm.voiceInputError == nil)
    #expect(f.sender.calls.map(\.message) == ["Clip 1", "Clip 2"])
    #expect(transcriber.callCount == 2)
}

@Test @MainActor func acceptedSingleVoiceClipWithEvictedEntryDoesNotWarnOrRecreateIt() async throws {
    let clock = makeTestClock()
    let f = await makeMultiClipFixture(clock: clock, maxClips: 1)
    defer {
        f.vm.stop()
        try? FileManager.default.removeItem(at: f.dir)
    }
    let alpha = try #require(f.vm.selectedEntry)
    let clipsDirectory = f.store.clipsDirectory
    let wavData = f.recorder.wavData
    f.sender.beforeSend = {
        // A separate store writer prunes the original clip before acceptance.
        let store = VoiceClipStore(clipsDirectory: clipsDirectory, maxClips: 1)
        do {
            try store.save(wavData: wavData, targetKey: "bot-beta", sessionId: "session-beta",
                timestamp: clock.now().addingTimeInterval(1))
        } catch {
            Issue.record("Could not evict the test clip: \(error)")
        }
    }
    f.vm.startVoiceRecording(for: alpha)
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()

    #expect(f.sender.calls.count == 1)
    #expect(f.transcriber.callCount == 1)
    #expect(f.vm.voiceInputError == nil)
    #expect(f.store.clips(forKey: alpha.key, sessionId: alpha.sessionId).isEmpty)
    #expect(f.store.clips(forKey: "bot-beta", sessionId: "session-beta").count == 1)
    f.vm.select("bot-beta")
    f.vm.select(alpha.key)
    #expect(f.vm.voiceClipsByKey[alpha.key]?.isEmpty == true)
    #expect(f.vm.voiceInputError == nil)
}

@Test @MainActor func multiClipModeRecordsSeparatelyShowsUnsentAndSendsOneJoinedPrompt() async {
    let clock = makeTestClock()
    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [
        .success("First thought."),
        .success("Second thought."),
        .success("Third thought."),
    ]
    transcriber.onCall = { _ in clock.advance(0.5) }

    let f = await makeMultiClipFixture(clock: clock, transcriber: transcriber)
    await MainActor.run {
        f.vm.toggleMultiClipVoiceMode()
        #expect(f.vm.isMultiClipVoiceMode == true)
    }

    // Record three separate clips continuously.
    for _ in 0..<3 {
        let alpha = await MainActor.run { f.vm.selectedEntry! }
        await MainActor.run { f.vm.startVoiceRecording(for: alpha) }
        clock.advance(2.0)
        await f.vm.stopAndSendVoiceRecording()
        await MainActor.run {
            #expect(f.vm.voiceInputState == .idle)
        }
    }
    await f.vm.awaitPendingVoiceTranscriptions()

    // Nothing auto-sent yet; all 3 clips exist separately as unsent with transcripts.
    #expect(f.sender.calls.isEmpty)
    await MainActor.run {
        let clips = f.vm.unsentVoiceClips(for: "bot-alpha")
        #expect(clips.count == 3)
        #expect(clips.map(\.transcript) == ["First thought.", "Second thought.", "Third thought."])
        #expect(clips.allSatisfy { $0.deliveryState == .unsent && $0.isReadyToSend })
        #expect(f.vm.canSendUnsentVoiceClips(for: "bot-alpha") == true)

        let conversationClips = f.vm.conversationItems.compactMap { item -> VoiceClipItem? in
            if case let .voiceClip(clip) = item { return clip }
            return nil
        }
        #expect(conversationClips.count == 3)
    }

    // Explicit Send joins in recording order with blank lines and issues exactly one prompt.
    await f.vm.sendUnsentVoiceClips()

    #expect(f.sender.calls.count == 1)
    #expect(f.sender.calls[0].activeSessionId == "live-alpha")
    #expect(f.sender.calls[0].mode == .steer)
    let stripped = f.sender.calls[0].message
    #expect(stripped == "First thought.\n\nSecond thought.\n\nThird thought.")

    // Each clip remains separately visible in UI, now marked sent both in memory and on disk.
    await MainActor.run {
        #expect(f.vm.unsentVoiceClips(for: "bot-alpha").isEmpty)
        #expect(f.vm.canSendUnsentVoiceClips(for: "bot-alpha") == false)
        let allClips = f.vm.voiceClipsByKey["bot-alpha"] ?? []
        #expect(allClips.count == 3)
        #expect(allClips.allSatisfy { $0.deliveryState == .sent })
    }
    let reloaded = f.store.clips(forKey: "bot-alpha", sessionId: "session-alpha")
    #expect(reloaded.count == 3)
    #expect(reloaded.allSatisfy { $0.deliveryState == .sent })
}

@Test @MainActor func acceptedVoiceBatchWithMissingClipPersistsRemainingClipWithoutResend() async throws {
    let sender = GatedVoiceSender()
    let clock = makeTestClock()
    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [.success("First thought."), .success("Second thought.")]
    let f = await makeMultiClipFixture(clock: clock, transcriber: transcriber, sender: sender)
    defer {
        f.vm.stop()
        try? FileManager.default.removeItem(at: f.dir)
    }
    let key = "bot-alpha"
    let alpha = try #require(f.vm.selectedEntry)
    f.vm.setMultiClipVoiceMode(true)
    f.vm.startVoiceRecording(for: alpha)
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()
    let remaining = try #require(f.vm.readyUnsentVoiceClips(for: key).first)
    let indexURL = f.store.clipsDirectory.appendingPathComponent("index.json")
    let indexWithoutSecondClip = try Data(contentsOf: indexURL)

    clock.advance(1)
    f.vm.startVoiceRecording(for: alpha)
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()
    try #require(f.vm.readyUnsentVoiceClips(for: key).count == 2)

    // Remove only the second index entry after the batch is assembled but before acceptance.
    sender.beforeSend = {
        do {
            try indexWithoutSecondClip.write(to: indexURL, options: .atomic)
        } catch {
            Issue.record("Could not replace the test index: \(error)")
        }
    }
    await f.vm.sendUnsentVoiceClips()

    let prompts = sender.calls.map(\.message)
    #expect(prompts == ["First thought.\n\nSecond thought."])
    let reloaded = VoiceClipStore(clipsDirectory: f.store.clipsDirectory).clips(forKey: key, sessionId: alpha.sessionId)
    #expect(reloaded.map(\.id) == [remaining.id])
    #expect(reloaded.map(\.deliveryState) == [.sent])
    #expect(f.vm.voiceInputError == nil)

    f.vm.select("bot-beta")
    f.vm.select(key)
    #expect(f.vm.unsentVoiceClips(for: key).isEmpty)
    #expect(f.vm.voiceInputError == nil)
    await f.vm.sendUnsentVoiceClips()
    #expect(sender.calls.count == 1)
}

@Test @MainActor func acceptedVoiceBatchWithMissingIndexRetriesOnlyPersistenceWhenIndexReturns() async throws {
    let sender = GatedVoiceSender()
    let f = await makeMultiClipFixture(sender: sender)
    defer {
        f.vm.stop()
        try? FileManager.default.removeItem(at: f.dir)
    }
    let key = "bot-alpha"
    f.vm.setMultiClipVoiceMode(true)
    f.vm.startVoiceRecording(for: try #require(f.vm.selectedEntry))
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()
    try #require(f.vm.canSendUnsentVoiceClips(for: key))

    let indexURL = f.store.clipsDirectory.appendingPathComponent("index.json")
    let backupURL = f.dir.appendingPathComponent("test-index-backup.json")
    sender.beforeSend = {
        do {
            try FileManager.default.moveItem(at: indexURL, to: backupURL)
        } catch {
            Issue.record("Could not move the test index: \(error)")
        }
    }
    await f.vm.sendUnsentVoiceClips()
    #expect(sender.calls.count == 1)
    #expect(f.vm.voiceInputError == VoiceInputError.acceptedBatchNotSaved.errorDescription)
    #expect(f.vm.unsentVoiceClips(for: key).isEmpty)

    try FileManager.default.moveItem(at: backupURL, to: indexURL)
    try #require(f.store.clips(forKey: key).map(\.deliveryState) == [.unsent])
    f.vm.select("bot-beta")
    f.vm.select(key)
    #expect(f.store.clips(forKey: key).map(\.deliveryState) == [.sent])
    #expect(f.vm.voiceInputError == nil)
    #expect(f.vm.unsentVoiceClips(for: key).isEmpty)
    await f.vm.sendUnsentVoiceClips()
    #expect(sender.calls.count == 1)
}

@Test @MainActor func acceptedVoiceBatchWithFailedIndexWriteCannotResendAfterReload() async throws {
    let f = await makeMultiClipFixture()
    let files = FileManager.default
    let path = f.store.clipsDirectory.path
    defer {
        f.vm.stop()
        try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        try? files.removeItem(at: f.dir)
    }
    f.vm.setMultiClipVoiceMode(true)
    f.vm.startVoiceRecording(for: try #require(f.vm.selectedEntry))
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()
    try #require(f.vm.canSendUnsentVoiceClips(for: "bot-alpha"))

    // Index remains readable but an atomic replacement fails, even though
    // the fake daemon accepts the prompt normally.
    try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
    await f.vm.sendUnsentVoiceClips()
    #expect(f.sender.calls.count == 1)
    try #require(f.store.clips(forKey: "bot-alpha").map(\.deliveryState) == [.unsent])
    #expect(f.vm.voiceInputError != nil)
    #expect(f.vm.unsentVoiceClips(for: "bot-alpha").isEmpty)

    f.vm.select("bot-beta")
    #expect(f.vm.voiceInputError == nil)
    f.vm.select("bot-alpha")
    #expect(f.vm.voiceClipsByKey["bot-alpha"]?.map(\.deliveryState) == [.sent])
    #expect(f.vm.voiceInputError != nil)
    #expect(!f.vm.canSendUnsentVoiceClips(for: "bot-alpha"))
    await f.vm.sendUnsentVoiceClips()
    await f.vm.submitComposer()
    #expect(f.sender.calls.count == 1)

    // Reselecting after storage recovers commits the already-accepted IDs,
    // without sending anything to the daemon again.
    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
    f.vm.select("bot-beta")
    f.vm.select("bot-alpha")
    #expect(f.store.clips(forKey: "bot-alpha").map(\.deliveryState) == [.sent])
    #expect(f.vm.voiceInputError == nil)
    #expect(f.sender.calls.count == 1)
}

@Test @MainActor func failedVoiceTranscriptSaveKeepsRecordingRetryableAfterReselection() async throws {
    let gate = AsyncGate()
    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [.success("Not saved"), .success("Saved on retry")]
    transcriber.onCall = { call in
        if call == 0 { await gate.wait() }
    }
    let f = await makeMultiClipFixture(transcriber: transcriber)
    let files = FileManager.default
    let path = f.store.clipsDirectory.path
    defer {
        gate.release()
        f.vm.stop()
        try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        try? files.removeItem(at: f.dir)
    }

    f.vm.setMultiClipVoiceMode(true)
    f.vm.startVoiceRecording(for: try #require(f.vm.selectedEntry))
    await f.vm.stopAndSendVoiceRecording()
    await gate.waitUntilEntered()
    let clip = try #require(f.store.clips(forKey: "bot-alpha").first)
    #expect(files.fileExists(atPath: clip.audioURL.path))

    // After persisting the WAV and initial draft, deny index writes just
    // before the fake transcription returns a non-empty transcript.
    try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
    gate.release()
    await f.vm.awaitPendingVoiceTranscriptions()

    let saveError = VoiceInputError.transcriptNotSaved.errorDescription
    let failed = try #require(f.vm.unsentVoiceClips(for: "bot-alpha").first)
    #expect(failed.id == clip.id)
    #expect(failed.transcript == nil)
    #expect(failed.transcriptionError == saveError)
    #expect(f.vm.voiceInputError == saveError)
    #expect(failed.canRetryTranscription)
    #expect(!f.vm.canSendUnsentVoiceClips(for: "bot-alpha"))
    #expect(f.store.clips(forKey: "bot-alpha").first?.transcript == nil)
    #expect(files.fileExists(atPath: clip.audioURL.path))
    await f.vm.sendUnsentVoiceClips()
    #expect(f.sender.calls.isEmpty)

    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
    f.vm.select("bot-beta")
    #expect(f.vm.voiceInputError == nil)
    f.vm.select("bot-alpha")
    let reloaded = try #require(f.vm.unsentVoiceClips(for: "bot-alpha").first)
    #expect(reloaded.transcriptionError == saveError)
    #expect(f.vm.voiceInputError == saveError)
    #expect(reloaded.canRetryTranscription && !reloaded.isReadyToSend)

    f.vm.retryVoiceClip(clip.id)
    await f.vm.awaitPendingVoiceTranscriptions()
    #expect(transcriber.callCount == 2)
    #expect(f.vm.voiceInputError == nil)
    #expect(f.vm.readyUnsentVoiceClips(for: "bot-alpha").map(\.id) == [clip.id])
    #expect(f.store.clips(forKey: "bot-alpha").first?.transcript == "Saved on retry")
    #expect(f.sender.calls.isEmpty)
    f.vm.select("bot-beta")
    f.vm.select("bot-alpha")
    #expect(f.vm.readyUnsentVoiceClips(for: "bot-alpha").map(\.transcript) == ["Saved on retry"])
    #expect(f.vm.voiceInputError == nil)
}

@Test @MainActor func voiceHistoryCapPreservesUnsentBatchAndRemovesEvictedCachedClips() async throws {
    let clock = makeTestClock()
    let f = await makeMultiClipFixture(clock: clock, maxClips: 1)
    defer {
        f.vm.stop()
        try? FileManager.default.removeItem(at: f.dir)
    }

    f.vm.select("bot-beta")
    f.vm.startVoiceRecording(for: try #require(f.vm.selectedEntry))
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()
    let history = try #require(f.vm.voiceClipsByKey["bot-beta"]?.first)
    #expect(history.deliveryState == .sent)

    f.vm.select("bot-alpha")
    f.vm.setMultiClipVoiceMode(true)
    for _ in 0..<2 {
        clock.advance(2)
        f.vm.startVoiceRecording(for: try #require(f.vm.selectedEntry))
        await f.vm.stopAndSendVoiceRecording()
    }
    await f.vm.awaitPendingVoiceTranscriptions()
    let drafts = f.vm.unsentVoiceClips(for: "bot-alpha")
    #expect(drafts.map(\.transcript) == ["Clip 2", "Clip 3"])
    #expect(f.store.clips(forKey: "bot-alpha").map(\.id) == drafts.map(\.id))
    #expect(drafts.allSatisfy { FileManager.default.fileExists(atPath: $0.audioURL.path) })
    #expect(f.store.clips(forKey: "bot-beta").map(\.id) == [history.id])

    f.vm.select("bot-beta")
    f.vm.select("bot-alpha")
    #expect(f.vm.unsentVoiceClips(for: "bot-alpha").map(\.id) == drafts.map(\.id))
    await f.vm.sendUnsentVoiceClips()
    #expect(f.sender.calls.count == 2)  // Initial auto-send, then one batch.
    #expect(f.sender.calls.last?.message == "Clip 2\n\nClip 3")

    // The accepted clips become eligible on the next save. The cap applies
    // globally, so an evicted clip must also disappear from an unselected cache.
    clock.advance(2)
    f.vm.startVoiceRecording(for: try #require(f.vm.selectedEntry))
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()
    #expect(f.vm.voiceClipsByKey["bot-beta"]?.isEmpty == true)
    #expect(f.store.clips(forKey: "bot-beta").isEmpty)
    #expect(!FileManager.default.fileExists(atPath: history.audioURL.path))
    #expect(f.vm.voiceClipsByKey["bot-alpha"]?.map(\.id) == f.store.clips(forKey: "bot-alpha").map(\.id))
    #expect(f.vm.voiceClipsByKey["bot-alpha"]?.map(\.deliveryState) == [.sent, .unsent])
}

@Test @MainActor func multiClipToggleMidRecordingControlsDispositionAtStop() async {
    let clock = makeTestClock()
    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [
        .success("Switched to multi mid-recording."),
        .success("Switched off mid-recording."),
        .success("BTW question"),
    ]
    transcriber.onCall = { _ in clock.advance(1.0) }

    let f = await makeMultiClipFixture(clock: clock, transcriber: transcriber)

    // Clip 1: start with Multi off, switch it on mid-recording — the clip in
    // flight becomes an unsent draft instead of auto-sending at Stop.
    await MainActor.run {
        let alpha = f.vm.selectedEntry!
        f.vm.startVoiceRecording(for: alpha)
        #expect(f.vm.isRecordingSideQuestion == false)
        f.vm.toggleMultiClipVoiceMode()
        #expect(f.vm.isMultiClipVoiceMode == true)
    }
    clock.advance(2.0)
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()
    #expect(f.sender.calls.isEmpty)
    await MainActor.run {
        let clips = f.vm.unsentVoiceClips(for: "bot-alpha")
        #expect(clips.count == 1)
        #expect(clips[0].deliveryState == .unsent)
        #expect(clips[0].transcript == "Switched to multi mid-recording.")
    }

    // Clip 2: start with Multi on, switch it off mid-recording — the clip
    // auto-sends at Stop while the earlier unsent draft stays untouched.
    await MainActor.run {
        let alpha = f.vm.selectedEntry!
        f.vm.startVoiceRecording(for: alpha)
        f.vm.toggleMultiClipVoiceMode()
        #expect(f.vm.isMultiClipVoiceMode == false)
    }
    clock.advance(2.0)
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()
    #expect(f.sender.calls.count == 1)
    #expect(f.sender.calls[0].activeSessionId == "live-alpha")
    #expect(f.sender.calls[0].mode == .steer)
    #expect(f.sender.calls[0].message.hasSuffix("Switched off mid-recording."))
    await MainActor.run {
        #expect(f.vm.unsentVoiceClips(for: "bot-alpha").count == 1)
        let allClips = f.vm.voiceClipsByKey["bot-alpha"] ?? []
        #expect(allClips.count == 2)
        #expect(allClips[1].deliveryState == .sent)
    }

    // BTW precedence is preserved: routing to BTW at Stop ignores the Multi
    // toggle — no main clip is created and no main prompt is issued.
    await MainActor.run {
        let alpha = f.vm.selectedEntry!
        f.vm.toggleMultiClipVoiceMode()
        f.vm.startVoiceRecording(for: alpha)
        f.vm.toggleSideQuestionMode()
        #expect(f.vm.isRecordingSideQuestion == true)
    }
    clock.advance(2.0)
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()
    #expect(f.sender.calls.count == 1)
    await MainActor.run {
        #expect((f.vm.voiceClipsByKey["bot-alpha"] ?? []).count == 2)
        #expect(f.vm.unsentVoiceClips(for: "bot-alpha").count == 1)
        #expect(f.vm.sideQuestions.turns.last?.question == "BTW question")
    }
    let stored = f.store.clips(forKey: "bot-alpha", sessionId: "session-alpha")
    #expect(stored.count == 2)
}

@Test(arguments: [false, true]) @MainActor
func stoppingBTWRecordingAfterChangingRowsKeepsOriginalSideThread(multi: Bool) async {
    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [.success("A question for the original side thread.")]
    let fixture = await makeMultiClipFixture(transcriber: transcriber)
    defer {
        fixture.sender.finishSideQuestions()
        fixture.vm.stop()
        try? FileManager.default.removeItem(at: fixture.dir)
    }

    fixture.vm.select("bot-alpha")
    guard let alpha = fixture.vm.selectedEntry else {
        Issue.record("Missing first test row")
        return
    }
    fixture.vm.setMultiClipVoiceMode(multi)
    fixture.vm.toggleSideQuestionMode()
    fixture.vm.startVoiceRecording(for: alpha)
    fixture.vm.select("bot-beta")
    #expect(fixture.vm.selectedEntry?.key == "bot-beta")
    #expect(fixture.vm.isRecordingSideQuestion)

    fixture.vm.beginStopVoiceRecording()
    await fixture.vm.awaitPendingVoiceTranscriptions()
    #expect(fixture.sender.calls.isEmpty)
    #expect(fixture.sender.sideQuestionStarts == ["A question for the original side thread."])
    #expect(fixture.vm.sideQuestions.turns.isEmpty)
    #expect(fixture.store.clips(forKey: "bot-alpha", sessionId: "session-alpha").isEmpty)
    fixture.vm.select("bot-alpha")
    #expect(fixture.vm.sideQuestions.turns.map(\.question) == ["A question for the original side thread."])
}

@Test @MainActor func multiClipSendBlockedWhileTranscribing() async {
    let gate = AsyncGate()
    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [.success("Still transcribing")]
    transcriber.onCall = { _ in await gate.wait() }

    let f = await makeMultiClipFixture(transcriber: transcriber)
    await MainActor.run {
        f.vm.setMultiClipVoiceMode(true)
        f.vm.startVoiceRecording(for: f.vm.selectedEntry!)
    }
    await f.vm.stopAndSendVoiceRecording()
    await gate.waitUntilEntered()

    await MainActor.run {
        #expect(f.vm.hasTranscribingUnsentVoiceClips(for: "bot-alpha") == true)
        #expect(f.vm.canSendUnsentVoiceClips(for: "bot-alpha") == false)
    }
    await f.vm.sendUnsentVoiceClips()
    #expect(f.sender.calls.isEmpty)

    gate.release()
    await f.vm.awaitPendingVoiceTranscriptions()

    await MainActor.run {
        #expect(f.vm.canSendUnsentVoiceClips(for: "bot-alpha") == true)
    }
    await f.vm.sendUnsentVoiceClips()
    #expect(f.sender.calls.count == 1)
}

@Test @MainActor func multiClipDuplicateSendGuardAndSentOnlyOnDaemonAcceptance() async {
    let sendGate = AsyncGate()
    let sender = GatedVoiceSender()
    sender.beforeSend = { await sendGate.wait() }

    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [.success("Clip one"), .success("Clip two")]

    let f = await makeMultiClipFixture(transcriber: transcriber, sender: sender)
    await MainActor.run { f.vm.setMultiClipVoiceMode(true) }

    for _ in 0..<2 {
        let alpha = await MainActor.run { f.vm.selectedEntry! }
        await MainActor.run { f.vm.startVoiceRecording(for: alpha) }
        await f.vm.stopAndSendVoiceRecording()
    }
    await f.vm.awaitPendingVoiceTranscriptions()

    let firstSend = Task { await f.vm.sendUnsentVoiceClips() }
    await sendGate.waitUntilEntered()

    // While daemon has not accepted yet, clips must STILL be unsent and duplicate sends ignored.
    await MainActor.run {
        #expect(f.vm.isSendingUnsentVoiceClips(for: "bot-alpha") == true)
        #expect(f.vm.canSendUnsentVoiceClips(for: "bot-alpha") == false)
        #expect(f.vm.unsentVoiceClips(for: "bot-alpha").count == 2)
    }
    await f.vm.sendUnsentVoiceClips()
    #expect(sender.calls.isEmpty)

    // Daemon accepts -> clips become sent, exactly one prompt issued.
    sendGate.release()
    await firstSend.value

    #expect(sender.calls.count == 1)
    await MainActor.run {
        #expect(f.vm.unsentVoiceClips(for: "bot-alpha").isEmpty)
        #expect((f.vm.voiceClipsByKey["bot-alpha"] ?? []).allSatisfy { $0.deliveryState == .sent })
    }
}

@Test @MainActor func multiClipSendErrorPreservesUnsentClipsAndTypedDraft() async {
    enum FakeSendError: Error { case daemonUnavailable }
    let sender = GatedVoiceSender()
    sender.sendError = FakeSendError.daemonUnavailable

    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [.success("Alpha part"), .success("Beta part")]

    let f = await makeMultiClipFixture(transcriber: transcriber, sender: sender)
    await MainActor.run {
        f.vm.setMultiClipVoiceMode(true)
        f.vm.setDraft("keep my typed draft", for: "bot-alpha")
    }
    for _ in 0..<2 {
        let alpha = await MainActor.run { f.vm.selectedEntry! }
        await MainActor.run { f.vm.startVoiceRecording(for: alpha) }
        await f.vm.stopAndSendVoiceRecording()
    }
    await f.vm.awaitPendingVoiceTranscriptions()

    await f.vm.sendUnsentVoiceClips()

    #expect(sender.calls.count == 1)
    await MainActor.run {
        let unsent = f.vm.unsentVoiceClips(for: "bot-alpha")
        #expect(unsent.count == 2)
        #expect(unsent.map(\.transcript) == ["Alpha part", "Beta part"])
        #expect(f.vm.draft(for: "bot-alpha") == "keep my typed draft")
        #expect(f.vm.sendError(for: "bot-alpha") != nil)
    }

    // Retry after daemon recovers: succeeds and marks clips sent, still preserving typed draft.
    sender.sendError = nil
    await f.vm.sendUnsentVoiceClips()

    #expect(sender.calls.count == 2)
    await MainActor.run {
        #expect(f.vm.unsentVoiceClips(for: "bot-alpha").isEmpty)
        #expect(f.vm.draft(for: "bot-alpha") == "keep my typed draft")
    }
}

@Test @MainActor func multiClipDraftsAreSessionScopedAndPreventCrossSessionAndRebirthSends() async {
    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [
        .success("Alpha clip 1"),
        .success("Beta clip 1"),
    ]
    let f = await makeMultiClipFixture(transcriber: transcriber)
    await MainActor.run { f.vm.setMultiClipVoiceMode(true) }

    // Record unsent clip in bot-alpha.
    await MainActor.run { f.vm.startVoiceRecording(for: f.vm.selectedEntry!) }
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()

    // Switch to bot-beta and record its own unsent clip.
    await MainActor.run { f.vm.select("bot-beta") }
    _ = await waitUntilMain { f.vm.connectionState == .attached }
    await MainActor.run {
        #expect(f.vm.unsentVoiceClips(for: "bot-beta").isEmpty)
        f.vm.startVoiceRecording(for: f.vm.selectedEntry!)
    }
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()

    // Sending on bot-beta sends ONLY bot-beta's clip and leaves bot-alpha's clip unsent.
    await f.vm.sendUnsentVoiceClips()
    #expect(f.sender.calls.count == 1)
    #expect(f.sender.calls[0].activeSessionId == "live-beta")
    #expect(f.sender.calls[0].message == "Beta clip 1")

    // Switch back to bot-alpha: its unsent clip is still intact.
    await MainActor.run { f.vm.select("bot-alpha") }
    _ = await waitUntilMain { f.vm.connectionState == .attached }
    await MainActor.run {
        let alphaUnsent = f.vm.unsentVoiceClips(for: "bot-alpha")
        #expect(alphaUnsent.count == 1)
        #expect(alphaUnsent[0].transcript == "Alpha clip 1")
    }

    // Rebirth bot-alpha to a new durable session ID: old session's unsent clip must NOT leak or send.
    let rebornJSON = """
    {"name": "bot-alpha", "status": "active", "sessionId": "session-alpha-reborn", "transcript": "/tmp/session-alpha-reborn.jsonl"},
    {"name": "bot-beta", "status": "active", "sessionId": "session-beta", "transcript": "/tmp/session-beta.jsonl"}
    """
    _ = writeMultiClipFleetJSON(f.dir, botsJSON: rebornJSON)
    f.lister.setSessions([
        DaemonSessionInfo(
            activeSessionId: "live-alpha-reborn",
            sessionId: "session-alpha-reborn",
            name: "bot-alpha",
            hasLiveWorker: true,
            sessionFile: "/tmp/session-alpha-reborn.jsonl"
        ),
        DaemonSessionInfo(
            activeSessionId: "live-beta",
            sessionId: "session-beta",
            name: "bot-beta",
            hasLiveWorker: true,
            sessionFile: "/tmp/session-beta.jsonl"
        ),
    ])
    await f.vm.refreshNow()

    await MainActor.run {
        #expect(f.vm.unsentVoiceClips(for: "bot-alpha").isEmpty)
        #expect(f.vm.canSendUnsentVoiceClips(for: "bot-alpha") == false)
    }
    await f.vm.sendUnsentVoiceClips()
    #expect(f.sender.calls.count == 1)
}

@Test @MainActor func multiClipRetryStaysUnsentWithoutAutoSending() async {
    enum FakeSTTError: Error { case transient }
    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [
        .failure(FakeSTTError.transient),
        .success("Recovered transcript"),
    ]
    let f = await makeMultiClipFixture(transcriber: transcriber)
    await MainActor.run {
        f.vm.setMultiClipVoiceMode(true)
        f.vm.startVoiceRecording(for: f.vm.selectedEntry!)
    }
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()

    let failedClipID = await MainActor.run { () -> String in
        let clips = f.vm.unsentVoiceClips(for: "bot-alpha")
        #expect(clips.count == 1)
        #expect(clips[0].canRetryTranscription == true)
        #expect(clips[0].transcript == nil)
        return clips[0].id
    }

    await MainActor.run { f.vm.retryVoiceClip(failedClipID) }
    await f.vm.awaitPendingVoiceTranscriptions()

    // Retry transcribed the clip but did NOT auto-send it.
    #expect(f.sender.calls.isEmpty)
    await MainActor.run {
        let clips = f.vm.unsentVoiceClips(for: "bot-alpha")
        #expect(clips.count == 1)
        #expect(clips[0].transcript == "Recovered transcript")
        #expect(clips[0].deliveryState == .unsent)
        #expect(clips[0].canRetryTranscription == false)
        #expect(f.vm.canSendUnsentVoiceClips(for: "bot-alpha") == true)
    }

    await f.vm.sendUnsentVoiceClips()
    #expect(f.sender.calls.count == 1)
    #expect(f.sender.calls[0].message == "Recovered transcript")
}

@Test @MainActor func multiClipUnsentDraftsPersistAcrossReload() async {
    let dir = makeMultiClipTempDir()
    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [.success("Persisted clip")]

    let f1 = await makeMultiClipFixture(dir: dir, transcriber: transcriber)
    await MainActor.run {
        f1.vm.setMultiClipVoiceMode(true)
        f1.vm.startVoiceRecording(for: f1.vm.selectedEntry!)
    }
    await f1.vm.stopAndSendVoiceRecording()
    await f1.vm.awaitPendingVoiceTranscriptions()

    // Fresh ViewModel backed by the same directory (simulating app restart).
    let sender2 = GatedVoiceSender()
    let f2 = await makeMultiClipFixture(dir: dir, sender: sender2)
    await MainActor.run {
        let unsent = f2.vm.unsentVoiceClips(for: "bot-alpha")
        #expect(unsent.count == 1)
        #expect(unsent[0].transcript == "Persisted clip")
        #expect(unsent[0].deliveryState == .unsent)
        #expect(f2.vm.canSendUnsentVoiceClips(for: "bot-alpha") == true)
    }

    await f2.vm.sendUnsentVoiceClips()
    #expect(sender2.calls.count == 1)
    #expect(sender2.calls[0].message == "Persisted clip")
}

@Test @MainActor func composerSubmitDoesNotSendUnsentVoiceClipsWhenNonEmptyBtwDraftIsBlocked() async {
    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [.success("Keep me unsent")]
    let sender = GatedVoiceSender()
    defer { sender.finishSideQuestions() }

    let f = await makeMultiClipFixture(transcriber: transcriber, sender: sender)
    defer {
        f.vm.stop()
        try? FileManager.default.removeItem(at: f.dir)
    }

    // Record one ready unsent voice clip in main mode.
    f.vm.setMultiClipVoiceMode(true)
    f.vm.startVoiceRecording(for: f.vm.selectedEntry!)
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()
    #expect(f.vm.canSendUnsentVoiceClips(for: "bot-alpha"))

    // Empty and whitespace-only drafts in main composer route to unsent voice clips.
    #expect(f.vm.composerSubmitAction(for: "bot-alpha") == .sendUnsentVoiceClips)
    f.vm.setDraft("   \n  ", for: "bot-alpha")
    #expect(f.vm.composerSubmitAction(for: "bot-alpha") == .sendUnsentVoiceClips)
    f.vm.setDraft("", for: "bot-alpha")

    // Inline BTW mode with empty draft never falls back to main unsent voice clips.
    f.vm.setSideQuestionLayoutMode(.inline)
    f.vm.toggleSideQuestionMode()
    #expect(f.vm.isInlineSideQuestionComposerActive)
    #expect(f.vm.composerSubmitAction(for: "bot-alpha") == .none)
    await f.vm.submitComposer(for: "bot-alpha", mode: .steer)
    #expect(sender.calls.isEmpty)
    #expect(f.vm.unsentVoiceClips(for: "bot-alpha").count == 1)

    // Start a running side question, then switch back to main composer (non-inline BTW).
    f.vm.setDraft("First side question?", for: "bot-alpha")
    #expect(f.vm.composerSubmitAction(for: "bot-alpha") == .sendDraft)
    await f.vm.submitComposer(for: "bot-alpha", mode: .steer)
    #expect(f.vm.sideQuestions.isRunning)
    #expect(sender.sideQuestionStarts == ["First side question?"])

    // Exit inline BTW mode (same state as panel BTW or main composer while a BTW runs).
    f.vm.exitSideQuestionMode()
    #expect(!f.vm.isInlineSideQuestionComposerActive)

    // Typing a non-empty `/btw <question>` while a side question is already running
    // blocks `canSendDraft`, and MUST NOT fall back to sending main unsent clips
    // (button disabled, tooltip stays default, Return / Option+Return / Send click all no-op).
    f.vm.setDraft("/btw Second blocked question?", for: "bot-alpha")
    #expect(!f.vm.canSendDraft(for: "bot-alpha"))
    #expect(f.vm.canSendUnsentVoiceClips(for: "bot-alpha"))
    #expect(f.vm.composerSubmitAction(for: "bot-alpha") == .none)

    await f.vm.submitComposer(for: "bot-alpha", mode: .steer)
    await f.vm.submitComposer(for: "bot-alpha", mode: .followUp)
    #expect(sender.calls.isEmpty)
    #expect(f.vm.draft(for: "bot-alpha") == "/btw Second blocked question?")
    #expect(f.vm.unsentVoiceClips(for: "bot-alpha").map(\.deliveryState) == [.unsent])

    // A non-empty regular draft sends only the text draft, leaving the unsent clip alone.
    f.vm.setDraft("Regular typed draft", for: "bot-alpha")
    #expect(f.vm.composerSubmitAction(for: "bot-alpha") == .sendDraft)
    await f.vm.submitComposer(for: "bot-alpha", mode: .steer)
    #expect(sender.calls.count == 1)
    #expect(sender.calls[0].message == "Regular typed draft")
    #expect(f.vm.unsentVoiceClips(for: "bot-alpha").map(\.deliveryState) == [.unsent])

    // Clearing the draft re-enables the empty-draft unsent-clips fallback.
    #expect(f.vm.draft(for: "bot-alpha").isEmpty)
    #expect(f.vm.composerSubmitAction(for: "bot-alpha") == .sendUnsentVoiceClips)
    await f.vm.submitComposer(for: "bot-alpha", mode: .steer)
    #expect(sender.calls.count == 2)
    #expect(sender.calls[1].message == "Keep me unsent")
    #expect(f.vm.unsentVoiceClips(for: "bot-alpha").isEmpty)
}

@Test @MainActor func provisionalSessionRekeyDuringInFlightMultiClipBatchSendKeepsGuardAndMarksSent() async throws {
    let liveID = "fake-provisional-live"
    let durableID = "fake-confirmed-session"
    let sendGate = AsyncGate()
    let sender = GatedVoiceSender()
    sender.beforeSend = { await sendGate.wait() }
    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [.success("Provisional batch clip")]

    let f = await makeMultiClipFixture(
        transcriber: transcriber,
        sender: sender,
        creator: ProvisionalMultiClipCreator(activeSessionId: liveID)
    )
    defer {
        sendGate.release()
        f.vm.stop()
        try? FileManager.default.removeItem(at: f.dir)
    }

    #expect(await f.vm.createSession(cwd: f.dir.path, modelSpec: nil))
    #expect(f.vm.selectedEntry?.sessionId == liveID)

    f.vm.setMultiClipVoiceMode(true)
    f.vm.startVoiceRecording(for: try #require(f.vm.selectedEntry))
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()
    #expect(f.vm.canSendUnsentVoiceClips(for: liveID))

    // Start explicit batch send and pause inside daemon `send`.
    let batchTask = Task { await f.vm.sendUnsentVoiceClips(for: liveID) }
    await sendGate.waitUntilEntered()
    #expect(f.vm.isSendingUnsentVoiceClips(for: liveID))

    // Confirm the provisional session under its durable ID mid-flight.
    f.lister.setSessions([
        DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: "session-alpha", name: "bot-alpha", hasLiveWorker: true, sessionFile: "/tmp/session-alpha.jsonl"),
        DaemonSessionInfo(activeSessionId: "live-beta", sessionId: "session-beta", name: "bot-beta", hasLiveWorker: true, sessionFile: "/tmp/session-beta.jsonl"),
        DaemonSessionInfo(activeSessionId: liveID, sessionId: durableID, hasLiveWorker: true, sessionFile: "/tmp/confirmed.jsonl"),
    ])
    await f.vm.refreshNow()
    #expect(f.vm.selectedKey == durableID)

    // In-flight batch-send guard migrated to the confirmed durable ID.
    #expect(f.vm.isSendingUnsentVoiceClips(for: durableID))
    #expect(!f.vm.canSendUnsentVoiceClips(for: durableID))
    await f.vm.sendUnsentVoiceClips(for: durableID)

    // Finish the in-flight daemon send.
    sendGate.release()
    await batchTask.value

    #expect(sender.calls.count == 1)
    #expect(sender.calls[0].activeSessionId == liveID)
    #expect(sender.calls[0].message == "Provisional batch clip")
    #expect(!f.vm.isSendingUnsentVoiceClips(for: durableID))
    #expect(f.vm.unsentVoiceClips(for: durableID).isEmpty)

    let stored = f.store.clips(forKey: durableID, sessionId: durableID)
    #expect(stored.count == 1)
    #expect(stored[0].deliveryState == .sent)
}

@Test @MainActor func multiClipOutOfOrderTranscriptionAndSameSecondReloadPreserveRecordingOrder() async {
    let dir = makeMultiClipTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    // Same timestamp for both clips; Clip 1's STT is held so Clip 2 finishes first.
    let clock = makeTestClock()
    let clip1Gate = AsyncGate()
    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [.success("First clip"), .success("Second clip")]
    transcriber.onCall = { index in
        if index == 0 { await clip1Gate.wait() }
    }

    let f1 = await makeMultiClipFixture(dir: dir, clock: clock, transcriber: transcriber)
    defer {
        clip1Gate.release()
        f1.vm.stop()
    }

    f1.vm.setMultiClipVoiceMode(true)
    f1.vm.startVoiceRecording(for: f1.vm.selectedEntry!)
    await f1.vm.stopAndSendVoiceRecording()
    await clip1Gate.waitUntilEntered()

    // Record Clip 2 at the exact same second and let it complete before Clip 1.
    f1.vm.startVoiceRecording(for: f1.vm.selectedEntry!)
    await f1.vm.stopAndSendVoiceRecording()
    let clip2Finished = await waitUntilMain {
        let clips = f1.vm.unsentVoiceClips(for: "bot-alpha")
        return clips.count == 2 && clips[0].isTranscribing && clips[1].transcript == "Second clip"
    }
    #expect(clip2Finished)
    #expect(!f1.vm.canSendUnsentVoiceClips(for: "bot-alpha"))

    clip1Gate.release()
    await f1.vm.awaitPendingVoiceTranscriptions()

    // Reload from the millisecond-fractional `index.json` (issue #446) into a fresh ViewModel.
    let sender2 = GatedVoiceSender()
    let f2 = await makeMultiClipFixture(dir: dir, clock: clock, sender: sender2)
    defer { f2.vm.stop() }

    #expect(f2.vm.unsentVoiceClips(for: "bot-alpha").map(\.transcript) == ["First clip", "Second clip"])
    await f2.vm.sendUnsentVoiceClips()
    #expect(sender2.calls.count == 1)
    #expect(sender2.calls[0].message == "First clip\n\nSecond clip")
}

@Test @MainActor func rebirthDuringOfflineMultiClipBatchWakePreservesUnsentClipsWithoutErrorLeak() async throws {
    let dir = makeMultiClipTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    // Seed an unsent clip for `bot-alpha` (`session-alpha`) while the bot is offline.
    let clipStore = VoiceClipStore(baseDirectory: dir)
    let wav = Data(repeating: 0, count: 64)
    let saved = try clipStore.save(
        wavData: wav,
        targetKey: "bot-alpha",
        sessionId: "session-alpha",
        timestamp: makeTestClock().now(),
        deliveryState: .unsent
    )
    clipStore.updateUnsentTranscript(clipID: saved.id, transcript: "Offline unsent clip", duration: 0.8)

    let fleetFile = writeMultiClipFleetJSON(
        dir,
        botsJSON: """
        {"name": "bot-alpha", "status": "active", "sessionId": "session-alpha", "transcript": "/tmp/session-alpha.jsonl"}
        """
    )
    let stateStore = StateStore(url: dir.appendingPathComponent("state.json"))
    var state = AppState()
    state.voiceInput = VoiceInputConfig(
        endpointURL: "https://example.invalid/v1/audio/transcriptions",
        model: "whisper-fake"
    )
    try stateStore.save(state)

    // Start with `bot-alpha` offline (no live daemon session).
    let lister = FakeVoiceLister(sessions: [])
    let wakeGate = AsyncGate()
    let sender = GatedVoiceSender()
    sender.beforeOpenSavedSession = { await wakeGate.wait() }

    let vm = FleetViewModel(
        store: stateStore,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: EmptyTranscriptAttacher(),
        sender: sender,
        voiceRecorder: FakeVoiceRecorder(),
        voiceTranscriber: QueuedVoiceTranscriber(),
        voiceClipStore: clipStore
    )
    defer {
        wakeGate.release()
        vm.stop()
    }
    await vm.refreshNow()
    #expect(vm.selectedEntry?.isOnline == false)
    #expect(vm.canSendUnsentVoiceClips(for: "bot-alpha"))

    // Start explicit batch send (triggers offline wake) and pause inside `openSavedSession`.
    let sendTask = Task { await vm.sendUnsentVoiceClips(for: "bot-alpha") }
    await wakeGate.waitUntilEntered()

    // Rebirth `bot-alpha` to `session-alpha-v2` before wake finishes.
    _ = writeMultiClipFleetJSON(
        dir,
        botsJSON: """
        {"name": "bot-alpha", "status": "active", "sessionId": "session-alpha-v2", "transcript": "/tmp/session-alpha-v2.jsonl"}
        """
    )
    lister.setSessions([
        DaemonSessionInfo(
            activeSessionId: "live-alpha-v2",
            sessionId: "session-alpha-v2",
            name: "bot-alpha",
            hasLiveWorker: true,
            sessionFile: "/tmp/session-alpha-v2.jsonl"
        )
    ])
    await vm.refreshNow()

    wakeGate.release()
    await sendTask.value

    // Nothing was sent to the reborn bot, no error leaked onto it, and the original clip stayed unsent.
    #expect(sender.calls.isEmpty)
    #expect(vm.sendError(for: "bot-alpha") == nil)
    #expect(vm.voiceInputError == nil)
    let stored = clipStore.clips(forKey: "bot-alpha", sessionId: "session-alpha")
    #expect(stored.count == 1)
    #expect(stored[0].deliveryState == .unsent)
    #expect(stored[0].transcript == "Offline unsent clip")
}

@Test @MainActor func mixedReadyAndFailedUnsentClipsBlockSendWhileRetryingAndSendAfterMultiOff() async {
    enum FakeSTTError: Error { case transient }
    let retryGate = AsyncGate()
    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [
        .success("Clip one"),
        .failure(FakeSTTError.transient),
        .success("Clip two"),
    ]
    transcriber.onCall = { index in
        if index == 2 { await retryGate.wait() }
    }

    let clock = makeTestClock()
    let f = await makeMultiClipFixture(clock: clock, transcriber: transcriber)
    defer {
        retryGate.release()
        f.vm.stop()
        try? FileManager.default.removeItem(at: f.dir)
    }

    f.vm.setMultiClipVoiceMode(true)
    f.vm.startVoiceRecording(for: f.vm.selectedEntry!)
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()

    clock.advance(5)
    f.vm.startVoiceRecording(for: f.vm.selectedEntry!)
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()

    let clips = f.vm.unsentVoiceClips(for: "bot-alpha")
    #expect(clips.count == 2)
    #expect(clips[0].isReadyToSend)
    #expect(clips[1].canRetryTranscription)
    #expect(f.vm.canSendUnsentVoiceClips(for: "bot-alpha"))

    // Starting Retry on the failed clip synchronously blocks batch Send and composer fallback.
    f.vm.retryVoiceClip(clips[1].id)
    #expect(!f.vm.canSendUnsentVoiceClips(for: "bot-alpha"))
    #expect(f.vm.composerSubmitAction(for: "bot-alpha") == .none)
    await retryGate.waitUntilEntered()
    await f.vm.sendUnsentVoiceClips(for: "bot-alpha")
    #expect(f.sender.calls.isEmpty)

    retryGate.release()
    await f.vm.awaitPendingVoiceTranscriptions()

    // Toggling Multi off does not strand or auto-send existing unsent clips.
    f.vm.setMultiClipVoiceMode(false)
    #expect(!f.vm.isMultiClipVoiceMode)
    #expect(f.sender.calls.isEmpty)
    #expect(f.vm.canSendUnsentVoiceClips(for: "bot-alpha"))

    await f.vm.sendUnsentVoiceClips(for: "bot-alpha")
    #expect(f.sender.calls.count == 1)
    #expect(f.sender.calls[0].message == "Clip one\n\nClip two")
}

@Test @MainActor func subagentChildViewBlocksMultiClipSendAndComposerSubmit() async {
    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [.success("Parent unsent clip")]
    let childSession = DaemonSessionInfo(
        activeSessionId: "sub-live-1",
        sessionId: "sub-session-1",
        name: "worker-1",
        hasLiveWorker: true,
        rlmDepth: 1,
        sessionFile: "/tmp/sub-session-1.jsonl",
        parentSessionPath: "/tmp/session-alpha.jsonl",
        rlmChildId: "sub-1"
    )

    let f = await makeMultiClipFixture(extraSessions: [childSession], transcriber: transcriber)
    defer {
        f.vm.stop()
        try? FileManager.default.removeItem(at: f.dir)
    }

    f.vm.setMultiClipVoiceMode(true)
    f.vm.startVoiceRecording(for: f.vm.selectedEntry!)
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()
    #expect(f.vm.canSendUnsentVoiceClips(for: "bot-alpha"))
    #expect(f.vm.composerSubmitAction(for: "bot-alpha") == .sendUnsentVoiceClips)

    // Viewing a subagent child puts the pane into read-only mode.
    f.vm.selectSubagentNode("sub-live-1")
    #expect(f.vm.isViewingSubagentChild)
    #expect(!f.vm.canSendUnsentVoiceClips(for: "bot-alpha"))
    #expect(f.vm.composerSubmitAction(for: "bot-alpha") == .none)

    await f.vm.sendUnsentVoiceClips(for: "bot-alpha")
    await f.vm.submitComposer(for: "bot-alpha", mode: .steer)
    #expect(f.sender.calls.isEmpty)
    #expect(f.vm.unsentVoiceClips(for: "bot-alpha").map(\.deliveryState) == [.unsent])
}

@Test @MainActor func multiClipCanSendFromSessionProjectedInBotsWithoutDuplicatingAcrossTabs() async throws {
    let sendGate = AsyncGate()
    let sender = GatedVoiceSender()
    sender.beforeSend = { await sendGate.wait() }
    let session = DaemonSessionInfo(
        activeSessionId: "live-notes",
        sessionId: "session-notes",
        name: "notes",
        hasLiveWorker: true,
        sessionFile: "/tmp/session-notes.jsonl"
    )
    let f = await makeMultiClipFixture(extraSessions: [session], sender: sender)
    defer {
        sendGate.release()
        f.vm.stop()
        try? FileManager.default.removeItem(at: f.dir)
    }
    let key = "session-notes"
    f.vm.setVisibleList(.sessions)
    let entry = try #require(f.vm.visibleEntries.first { $0.key == key })
    f.vm.setShownInBots(true, for: entry)
    f.vm.setVisibleList(.bots)
    f.vm.select(key)
    let projected = try #require(f.vm.selectedEntry)
    #expect(projected.listID == entry.listID)

    f.vm.setMultiClipVoiceMode(true)
    f.vm.startVoiceRecording(for: projected)
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()
    try #require(f.vm.composerSubmitAction(for: key) == .sendUnsentVoiceClips)

    let send = Task { await f.vm.submitComposer(for: key) }
    await sendGate.waitUntilEntered()
    #expect(f.vm.isSendingUnsentVoiceClips(for: key))
    f.vm.setVisibleList(.sessions)
    f.vm.select(key)
    #expect(f.vm.isSendingUnsentVoiceClips(for: key))
    #expect(!f.vm.canSendUnsentVoiceClips(for: key))
    await f.vm.sendUnsentVoiceClips(for: key)
    sendGate.release()
    await send.value

    #expect(sender.calls.count == 1)
    #expect(sender.calls.first?.activeSessionId == "live-notes")
    #expect(f.store.clips(forKey: key, sessionId: "session-notes").map(\.deliveryState) == [.sent])
}

@Test(arguments: [false, true])
@MainActor func discardVoiceClipPersistsAndStaysOutOfBothSendPathsUntilUndone(useComposer: Bool) async throws {
    let dir = makeMultiClipTempDir()
    let clock = makeTestClock()
    defer { try? FileManager.default.removeItem(at: dir) }

    let f = await makeMultiClipFixture(dir: dir, clock: clock)
    defer { f.vm.stop() }
    let entry = try #require(f.vm.selectedEntry)
    f.vm.setMultiClipVoiceMode(true)
    f.vm.startVoiceRecording(for: entry)
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()
    let clip = try #require(f.vm.unsentVoiceClips(for: entry.key).first)
    let wav = try Data(contentsOf: clip.audioURL)

    f.vm.select("bot-beta")
    #expect(!f.vm.canDiscardVoiceClip(clip.id))
    f.vm.discardVoiceClip(clip.id)
    f.vm.select(entry.key)
    #expect(f.vm.canDiscardVoiceClip(clip.id))
    f.vm.discardVoiceClip(clip.id)
    #expect(f.vm.unsentVoiceClips(for: entry.key).isEmpty)
    #expect(f.vm.composerSubmitAction(for: entry.key) == .none)
    await f.vm.submitComposer()
    await f.vm.sendUnsentVoiceClips()
    #expect(f.sender.calls.isEmpty)
    f.vm.stop()

    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [.success("Second clip")]
    let reopened = await makeMultiClipFixture(dir: dir, clock: clock, transcriber: transcriber)
    defer { reopened.vm.stop() }
    let discarded = try #require(reopened.vm.voiceClipsByKey[entry.key]?.first)
    #expect(discarded.id == clip.id)
    #expect(discarded.deliveryState == .discarded)
    #expect(discarded.transcript == clip.transcript)
    #expect(discarded.transcriptionDuration == clip.transcriptionDuration)
    #expect(reopened.vm.conversationItems.contains(.voiceClip(discarded)))
    #expect(try Data(contentsOf: discarded.audioURL) == wav)
    #expect(reopened.vm.unsentVoiceClips(for: entry.key).isEmpty)
    #expect(!discarded.canRetryTranscription)
    reopened.vm.retryVoiceClip(clip.id)
    await reopened.vm.awaitPendingVoiceTranscriptions()
    #expect(reopened.transcriber.callCount == 0)

    clock.advance(1)
    reopened.vm.setMultiClipVoiceMode(true)
    reopened.vm.startVoiceRecording(for: try #require(reopened.vm.selectedEntry))
    await reopened.vm.stopAndSendVoiceRecording()
    await reopened.vm.awaitPendingVoiceTranscriptions()
    let other = try #require(reopened.vm.unsentVoiceClips(for: entry.key).first)
    if useComposer {
        #expect(reopened.vm.composerSubmitAction(for: entry.key) == .sendUnsentVoiceClips)
        await reopened.vm.submitComposer()
    } else {
        reopened.vm.setDraft("Keep this draft", for: entry.key)
        await reopened.vm.sendUnsentVoiceClips()
        #expect(reopened.vm.draft(for: entry.key) == "Keep this draft")
    }
    #expect(reopened.sender.calls.map(\.message) == ["Second clip"])
    #expect(other.transcript == "Second clip")
    #expect(reopened.store.clips(forKey: entry.key).map(\.deliveryState) == [.discarded, .sent])

    reopened.vm.restoreDiscardedVoiceClip(clip.id)
    #expect(reopened.vm.readyUnsentVoiceClips(for: entry.key).map(\.id) == [clip.id])
    #expect(reopened.store.clips(forKey: entry.key).map(\.deliveryState) == [.unsent, .sent])
    #expect(reopened.sender.calls.count == 1)
}

@Test @MainActor func discardVoiceClipBlocksActiveWorkAndWorksForFailedClips() async throws {
    enum FakeTranscriptError: Error { case failed }
    let transcriptGate = AsyncGate()
    let sendGate = AsyncGate()
    let sender = GatedVoiceSender()
    sender.beforeSend = { await sendGate.wait() }
    let transcriber = QueuedVoiceTranscriber()
    transcriber.results = [.success("Ready clip"), .failure(FakeTranscriptError.failed)]
    transcriber.onCall = { index in
        if index == 0 { await transcriptGate.wait() }
    }
    let clock = makeTestClock()
    let f = await makeMultiClipFixture(clock: clock, transcriber: transcriber, sender: sender)
    defer {
        transcriptGate.release()
        sendGate.release()
        f.vm.stop()
        try? FileManager.default.removeItem(at: f.dir)
    }
    let entry = try #require(f.vm.selectedEntry)
    f.vm.setMultiClipVoiceMode(true)
    f.vm.startVoiceRecording(for: entry)
    await f.vm.stopAndSendVoiceRecording()
    await transcriptGate.waitUntilEntered()
    let readyID = try #require(f.vm.unsentVoiceClips(for: entry.key).first?.id)
    #expect(!f.vm.canDiscardVoiceClip(readyID))
    f.vm.discardVoiceClip(readyID)
    #expect(f.store.clips(forKey: entry.key).first?.deliveryState == .unsent)
    transcriptGate.release()
    await f.vm.awaitPendingVoiceTranscriptions()

    clock.advance(1)
    f.vm.startVoiceRecording(for: entry)
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()
    let failedClip = f.vm.unsentVoiceClips(for: entry.key).first(where: \.canRetryTranscription)
    let failed = try #require(failedClip)
    let sendTask = Task { await f.vm.sendUnsentVoiceClips() }
    await sendGate.waitUntilEntered()
    #expect(!f.vm.canDiscardVoiceClip(readyID))
    f.vm.discardVoiceClip(readyID)
    #expect(f.vm.canDiscardVoiceClip(failed.id))
    f.vm.discardVoiceClip(failed.id)
    #expect(f.vm.unsentVoiceClips(for: entry.key).map(\.id) == [readyID])
    sendGate.release()
    await sendTask.value
    #expect(f.store.clips(forKey: entry.key).map(\.deliveryState) == [.sent, .discarded])
    #expect(f.sender.calls.map(\.message) == ["Ready clip"])

    f.vm.restoreDiscardedVoiceClip(failed.id)
    let restored = try #require(f.vm.unsentVoiceClips(for: entry.key).first)
    #expect(restored.id == failed.id && restored.canRetryTranscription)
    #expect(restored.transcriptionError == failed.transcriptionError)
    #expect(f.sender.calls.count == 1)
}

@Test @MainActor func discardVoiceClipLeavesPendingStateUnchangedWhenIndexWriteFails() async throws {
    let f = await makeMultiClipFixture()
    let files = FileManager.default
    let path = f.store.clipsDirectory.path
    defer {
        f.vm.stop()
        try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        try? files.removeItem(at: f.dir)
    }
    let entry = try #require(f.vm.selectedEntry)
    f.vm.setMultiClipVoiceMode(true)
    f.vm.startVoiceRecording(for: entry)
    await f.vm.stopAndSendVoiceRecording()
    await f.vm.awaitPendingVoiceTranscriptions()
    let clip = try #require(f.vm.unsentVoiceClips(for: entry.key).first)

    try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
    f.vm.discardVoiceClip(clip.id)
    #expect(f.vm.voiceInputError == VoiceInputError.discardStatusNotSaved.errorDescription)
    #expect(f.vm.unsentVoiceClips(for: entry.key) == [clip])
    #expect(f.store.clips(forKey: entry.key).first?.deliveryState == .unsent)

    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
    f.vm.discardVoiceClip(clip.id)
    #expect(f.vm.voiceInputError == nil)
    #expect(f.store.clips(forKey: entry.key).first?.deliveryState == .discarded)

    try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
    f.vm.restoreDiscardedVoiceClip(clip.id)
    #expect(f.vm.voiceInputError == VoiceInputError.discardStatusNotSaved.errorDescription)
    #expect(f.vm.unsentVoiceClips(for: entry.key).isEmpty)
    #expect(f.store.clips(forKey: entry.key).first?.deliveryState == .discarded)
    #expect(f.sender.calls.isEmpty)
}
