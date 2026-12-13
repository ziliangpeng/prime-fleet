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
    var sendError: Error?
    var beforeSend: (@Sendable () async -> Void)?

    var calls: [SendCall] { lock.withLock { callsStorage } }

    func openSavedSession(sessionPath: String) async throws -> String {
        "woken-live-id"
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        await beforeSend?()
        let error = lock.withLock { () -> Error? in
            callsStorage.append(SendCall(activeSessionId: activeSessionId, message: message, mode: mode))
            return sendError
        }
        if let error { throw error }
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
    clock: MultiClipFakeClock = makeTestClock(),
    transcriber: QueuedVoiceTranscriber = QueuedVoiceTranscriber(),
    sender: GatedVoiceSender = GatedVoiceSender()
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
    try! stateStore.save(state)

    let sessions = bots.map { bot in
        DaemonSessionInfo(
            activeSessionId: bot.activeId,
            sessionId: bot.sessionId,
            name: bot.name,
            hasLiveWorker: true,
            sessionFile: "/tmp/\(bot.sessionId).jsonl"
        )
    }
    let lister = FakeVoiceLister(sessions: sessions)
    let recorder = FakeVoiceRecorder()
    let clipStore = VoiceClipStore(baseDirectory: tempDir)

    let vm = FleetViewModel(
        store: stateStore,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: EmptyTranscriptAttacher(),
        sender: sender,
        voiceRecorder: recorder,
        voiceTranscriber: transcriber,
        voiceClipStore: clipStore,
        now: { clock.now() }
    )
    await vm.refreshNow()
    _ = await waitUntilMain { vm.connectionState == .attached }
    return (vm, recorder, transcriber, sender, lister, clipStore, tempDir)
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
    let stripped = AgentEffortTag.strip(from: f.sender.calls[0].message).text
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
    #expect(AgentEffortTag.strip(from: f.sender.calls[0].message).text == "Beta clip 1")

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
    #expect(AgentEffortTag.strip(from: f.sender.calls[0].message).text == "Recovered transcript")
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
    #expect(AgentEffortTag.strip(from: sender2.calls[0].message).text == "Persisted clip")
}
