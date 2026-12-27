import Foundation
import Testing
@testable import FleetCore

// Unit tests for issue #115 (voice input): `VoiceInputConfig` coding inside
// `AppState` (round-trip, backward compatibility, omission when unset), the
// `OpenAIVoiceTranscriber` multipart builder / response parser / Bearer
// token resolution, and the `FleetViewModel` voice state machine with fake
// recorder + transcriber (config missing, record → stop → transcribe →
// auto-send, cancel, empty transcript, transcription failure, double start).
// No real microphone, network or daemon is ever touched.

private func makeTempDir(_ prefix: String = "pf-voice") -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeFleetJSON(_ dir: URL, botsJSON: String) -> FleetFile {
    let url = dir.appendingPathComponent("fleet/fleet.json")
    try! FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    let payload = "{\"version\": 1, \"bots\": [\(botsJSON)]}"
    try! Data(payload.utf8).write(to: url)
    return FleetFile(url: url)
}

private func isoDate(_ raw: String) -> Date {
    ISO8601DateFormatter().date(from: raw)!
}

// MARK: - Fakes

@MainActor
final class FakeVoiceRecorder: VoiceRecording {
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var cancelCount = 0
    var startError: Error?
    var stopError: Error?
    private(set) var recordedFiles: [URL] = []
    /// The WAV bytes a started recording produces (issue #127): one second
    /// of 16-bit PCM at 16 kHz, so saved clips carry a real duration and
    /// waveform.
    var wavData: Data = makeWavData(samples: Array(repeating: Int16(12_000), count: 16_000))

    func startRecording() throws -> URL {
        startCount += 1
        if let startError { throw startError }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pf-voice-fake-\(UUID().uuidString).wav")
        try wavData.write(to: url)
        recordedFiles.append(url)
        return url
    }

    func stopRecording() throws -> URL {
        stopCount += 1
        if let stopError { throw stopError }
        return recordedFiles.last!
    }

    func cancelRecording() {
        cancelCount += 1
    }
}

@MainActor
final class FakeVoiceTranscriber: VoiceTranscribing {
    struct Call: Equatable, Sendable {
        let audioPath: String
        let model: String
        let prompt: String?
    }

    private(set) var calls: [Call] = []
    var result: Result<String, Error> = .success("")
    /// Invoked inside each `transcribe` call (issue #127): lets a test move
    /// an injected clock forward while the "request" is in flight, so the
    /// measured transcription duration is exact.
    var onCall: (() async -> Void)?

    func transcribe(audioURL: URL, config: VoiceInputConfig) async throws -> String {
        calls.append(Call(audioPath: audioURL.path, model: config.model, prompt: config.prompt))
        await onCall?()
        return try result.get()
    }
}

/// A mutable wall clock for the view model's `now` injection (issue #127):
/// the measured transcription duration comes from `now()` deltas, so tests
/// advance this clock inside the fake transcriber instead of sleeping.
private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ date: Date) {
        current = date
    }

    func now() -> Date {
        lock.withLock { current }
    }

    func advance(_ seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

final class FakeVoiceLister: SessionLister, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [DaemonSessionInfo]

    init(sessions: [DaemonSessionInfo] = []) {
        self.sessions = sessions
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        lock.withLock { sessions }
    }

    func setSessions(_ sessions: [DaemonSessionInfo]) {
        lock.withLock { self.sessions = sessions }
    }

    func removeSession(activeSessionId: String) {
        lock.withLock { sessions.removeAll { $0.activeSessionId == activeSessionId } }
    }
}

/// The voice tests that do not assert clip visibility never attach; any
/// attach attempt there is a bug in the flow.
private final class UnusedAttacher: SessionAttacher, @unchecked Sendable {
    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        throw DaemonClient.ClientError.daemonRefusal("attach", "unexpected in voice tests")
    }
}

/// Attacher for the voice tests that assert clip visibility (issues #127,
/// #157): every attach succeeds at once with a genuinely empty transcript,
/// so the selected row settles into `.attached` and the merged projection is
/// observable without racing the initial-load gate.
final class EmptyTranscriptAttacher: SessionAttacher, @unchecked Sendable {
    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        AttachResult(
            snapshot: DaemonSnapshot(
                activeSessionId: activeSessionId,
                sessionFile: "/tmp/\(activeSessionId).jsonl",
                snapshot: .object([:]),
                messages: [],
                lastEventSequence: 1,
                lastEventGeneration: "g1",
                chunkCount: 0
            ),
            handle: NoopVoiceHandle()
        )
    }
}

private struct RebirthTranscriptAttacher: SessionAttacher {
    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        let start = activeSessionId == "live-alpha-new" ? "2026-03-01T10:00:00Z" : "2026-03-01T09:00:00Z"
        return AttachResult(
            snapshot: DaemonSnapshot(
                activeSessionId: activeSessionId,
                sessionFile: "/tmp/\(activeSessionId).jsonl",
                snapshot: .object([:]),
                messages: [.object([
                    "role": .string("user"),
                    "content": .string("Fake start prompt"),
                    "timestamp": .string(start),
                ])],
                lastEventSequence: 1,
                lastEventGeneration: "g1",
                chunkCount: 1
            ),
            handle: NoopVoiceHandle()
        )
    }
}

private struct NoopVoiceHandle: AttachedSessionHandle {
    func startDeliveringEvents() {}
    func detach() async {}
}

/// Polls a main-actor condition until it holds or the timeout passes; used
/// to wait for the selected row's attach to settle (issue #157).
private func waitUntil(
    timeout: TimeInterval = 5,
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() {
            return true
        }
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    return await condition()
}

private final class FakeVoiceSender: SessionSender, @unchecked Sendable {
    struct SendCall: Equatable, Sendable {
        let activeSessionId: String
        let message: String
        let mode: SendMode
    }

    private let lock = NSLock()
    private var sendCalls: [SendCall] = []
    private var openedPaths: [String] = []
    private var sendError: VoiceInputError?
    private let wokenSessionID: String?
    private let beforeSendReturns: (@Sendable () async throws -> Void)?
    private let onOpen: (@Sendable () async -> Void)?

    init(
        wokenSessionID: String? = nil,
        onOpen: (@Sendable () async -> Void)? = nil,
        beforeSendReturns: (@Sendable () async throws -> Void)? = nil
    ) {
        self.wokenSessionID = wokenSessionID
        self.beforeSendReturns = beforeSendReturns
        self.onOpen = onOpen
    }

    func failSends(with error: VoiceInputError?) {
        lock.withLock { sendError = error }
    }

    func recordedOpens() -> [String] {
        lock.withLock { openedPaths }
    }

    func recordedSends() -> [SendCall] {
        lock.withLock { sendCalls }
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        try lock.withLock {
            if let sendError { throw sendError }
            sendCalls.append(SendCall(activeSessionId: activeSessionId, message: message, mode: mode))
        }
        try await beforeSendReturns?()
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        lock.withLock { openedPaths.append(sessionPath) }
        await onOpen?()
        guard let wokenSessionID else {
            throw DaemonClient.ClientError.daemonRefusal("open", "unexpected in voice tests")
        }
        return wokenSessionID
    }
}

private struct ProvisionalVoiceSessionCreator: SessionCreator {
    func createSession(config: NewSessionConfig) async throws -> CreatedSession {
        CreatedSession(activeSessionId: "fake-provisional-live", sessionId: nil, sessionFile: nil)
    }
}

/// Builds a view model whose default roster has two online bots and, when
/// `withVoiceInput` is true, a state file with a `voiceInput` config.
@MainActor
func makeVoiceViewModel(
    dir: URL,
    recorder: FakeVoiceRecorder,
    transcriber: FakeVoiceTranscriber,
    sender: any SessionSender,
    withVoiceInput: Bool,
    voiceClipStore: VoiceClipStore? = nil,
    onCorruptIndex: @escaping @Sendable (VoiceClipStore.CorruptIndexRecovery) -> Void = { _ in },
    now: (@Sendable () -> Date)? = nil,
    attacher: (any SessionAttacher)? = nil,
    lister: FakeVoiceLister? = nil,
    creator: any SessionCreator = DaemonSessionCreator(),
    sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
        try await Task.sleep(for: .seconds(seconds))
    }
) async -> FleetViewModel {
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"},
        {"name": "bot-long", "sessionId": "fake-session-long", "status": "active", "labels": ["long-running"]},
        {"name": "bot-cron", "sessionId": "fake-session-cron", "status": "active", "labels": ["cron"]}
    """#)
    let storeURL = dir.appendingPathComponent("state.json")
    if withVoiceInput {
        let stateJSON = #"""
        {
          "version": 2,
          "voiceInput": {
            "endpointURL": "https://api.example.com/v1/audio/transcriptions",
            "model": "whisper-1"
          }
        }
        """#
        try! Data(stateJSON.utf8).write(to: storeURL)
    }
    let lister = lister ?? FakeVoiceLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha",
            sessionId: "fake-session-alpha",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-02T00:00:00Z")
        ),
        DaemonSessionInfo(
            activeSessionId: "live-beta",
            sessionId: "fake-session-beta",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-01T00:00:00Z")
        ),
    ])
    let vm = FleetViewModel(
        store: StateStore(url: storeURL),
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: attacher ?? UnusedAttacher(),
        sender: sender,
        voiceRecorder: recorder,
        voiceTranscriber: transcriber,
        voiceClipStore: voiceClipStore,
        onCorruptIndex: onCorruptIndex,
        creator: creator,
        sessionPath: { dir.appendingPathComponent("\($0).jsonl").path },
        now: now ?? { Date() },
        sleep: sleep
    )
    await vm.refreshNow()
    return vm
}

// MARK: - VoiceInputConfig coding

@Test func voiceInputConfigRoundTripsThroughAppState() throws {
    var state = AppState()
    state.voiceInput = VoiceInputConfig(
        endpointURL: "https://api.example.com/v1/audio/transcriptions",
        model: "whisper-1",
        apiKeyCommand: "/usr/bin/security find-generic-password -w",
        apiKeyEnvVar: "EXAMPLE_TRANSCRIBE_KEY",
        prompt: "Meeting notes"
    )
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601

    let decoded = try decoder.decode(AppState.self, from: try encoder.encode(state))
    #expect(decoded.voiceInput == state.voiceInput)

    // A nil config stays nil through a round-trip and is not written at all.
    var without = AppState()
    without.voiceInput = nil
    let plainJSON = String(
        decoding: try JSONEncoder().encode(without),
        as: UTF8.self
    )
    #expect(try decoder.decode(AppState.self, from: Data(plainJSON.utf8)).voiceInput == nil)
    #expect(!plainJSON.contains("voiceInput"))
}

@Test func appStateWithoutVoiceInputDecodesBackwardCompatibly() throws {
    // A state file from before issue #115 has no voiceInput key at all.
    let legacy = Data(#"{"version": 2, "sidebarList": "sessions"}"#.utf8)
    let state = try JSONDecoder().decode(AppState.self, from: legacy)
    #expect(state.voiceInput == nil)
    #expect(state.sidebarList == .sessions)
}

// MARK: - Multipart body & response parsing

@Test func multipartBodyCarriesModelPromptAndWavFile() throws {
    let audio = Data([0x52, 0x49, 0x46, 0x46, 0x00, 0x01])  // "RIFF…"
    let body = OpenAIVoiceTranscriber.buildMultipartBody(
        boundary: "test-boundary",
        model: "whisper-1",
        audioData: audio,
        fileName: "clip.wav",
        prompt: "Say it clearly"
    )
    let text = String(decoding: body, as: UTF8.self)
    #expect(
        text.contains("--test-boundary\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nwhisper-1\r\n")
    )
    #expect(text.contains("name=\"prompt\"\r\n\r\nSay it clearly\r\n"))
    #expect(
        text.contains("name=\"file\"; filename=\"clip.wav\"\r\nContent-Type: audio/wav\r\n\r\n")
    )
    #expect(text.hasSuffix("\r\n--test-boundary--\r\n"))
    // The raw audio bytes are embedded verbatim between the header and the
    // closing boundary.
    #expect(body.range(of: audio) != nil)
}

@Test func multipartBodyOmitsAnEmptyPrompt() throws {
    let body = OpenAIVoiceTranscriber.buildMultipartBody(
        boundary: "b",
        model: "whisper-1",
        audioData: Data([0x00]),
        fileName: "clip.wav",
        prompt: nil
    )
    let text = String(decoding: body, as: UTF8.self)
    #expect(!text.contains("\"prompt\""))
}

@Test func parseResponseReadsTheTextField() throws {
    #expect(try OpenAIVoiceTranscriber.parseResponse(Data(#"{"text": "Hello there"}"#.utf8)) == "Hello there")
    // A reply without text decodes as an empty transcript (the view model
    // turns that into the empty-transcription error).
    #expect(try OpenAIVoiceTranscriber.parseResponse(Data(#"{}"#.utf8)) == "")
    #expect(throws: VoiceInputError.self) {
        try OpenAIVoiceTranscriber.parseResponse(Data("not json".utf8))
    }
}

// MARK: - Bearer token resolution

@Test func bearerTokenPrefersCommandStdoutTrimmed() async throws {
    // A command with whitespace runs via /bin/sh -c.
    let config = VoiceInputConfig(
        endpointURL: "https://api.example.com/v1/audio/transcriptions",
        model: "whisper-1",
        apiKeyCommand: "/bin/echo   fake-token-123  "
    )
    #expect(try await OpenAIVoiceTranscriber.resolveBearerToken(config) == "fake-token-123")
}

@Test func bearerTokenRunsASpacelessCommandDirectly() async throws {
    let dir = makeTempDir()
    let script = dir.appendingPathComponent("printtoken").path
    try "#!/bin/sh\necho direct-token\n".write(toFile: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
    let config = VoiceInputConfig(
        endpointURL: "https://api.example.com/v1/audio/transcriptions",
        model: "whisper-1",
        apiKeyCommand: script
    )
    #expect(try await OpenAIVoiceTranscriber.resolveBearerToken(config) == "direct-token")
}

@Test func bearerTokenFromEnvVarAndFailingCommandThrows() async throws {
    setenv("PF_FAKE_VOICE_KEY", "env-token", 1)
    defer { unsetenv("PF_FAKE_VOICE_KEY") }
    let base = VoiceInputConfig(
        endpointURL: "https://api.example.com/v1/audio/transcriptions",
        model: "whisper-1"
    )
    #expect(try await OpenAIVoiceTranscriber.resolveBearerToken(
        VoiceInputConfig(
            endpointURL: base.endpointURL,
            model: base.model,
            apiKeyEnvVar: "PF_FAKE_VOICE_KEY"
        )
    ) == "env-token")
    // A command wins over the environment variable.
    #expect(try await OpenAIVoiceTranscriber.resolveBearerToken(
        VoiceInputConfig(
            endpointURL: base.endpointURL,
            model: base.model,
            apiKeyCommand: "/bin/echo command-token",
            apiKeyEnvVar: "PF_FAKE_VOICE_KEY"
        )
    ) == "command-token")
    // A failing command surfaces an error instead of a token.
    do {
        _ = try await OpenAIVoiceTranscriber.resolveBearerToken(
            VoiceInputConfig(
                endpointURL: base.endpointURL,
                model: base.model,
                apiKeyCommand: "/usr/bin/false"
            )
        )
        Issue.record("expected the failing command to throw")
    } catch let error as VoiceInputError {
        #expect(error.errorDescription?.contains("exited with status") == true)
    }
    // Neither configured: no auth header.
    #expect(try await OpenAIVoiceTranscriber.resolveBearerToken(base) == nil)
}

// Issue #320: the token command runs off the main actor through
// ChildProcessRunner — pipes drained concurrently, completion bounded.

/// A fake helper script (temp dir, 0o755) printing only fake tokens.
private func makeTokenHelper(_ name: String, _ body: String) throws -> String {
    let dir = makeTempDir()
    let script = dir.appendingPathComponent(name).path
    try "#!/bin/sh\n\(body)\n".write(toFile: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
    return script
}

private func tokenHelperConfig(_ command: String) -> VoiceInputConfig {
    VoiceInputConfig(
        endpointURL: "https://api.example.com/v1/audio/transcriptions",
        model: "whisper-1",
        apiKeyCommand: command
    )
}

@Test func slowHelperKeepsTheCallingActorResponsive() async throws {
    let script = try makeTokenHelper("slowtoken", "sleep 1.5\necho slow-token")
    // The production caller is the main-actor transcribe, but the mechanism
    // is actor-generic: a nonisolated async callee hops off the calling
    // actor, so the actor stays available while the helper blocks for
    // 1.5 s. The probe targets a private actor standing in for that caller:
    // unlike the shared main actor, nothing else in the parallel test run
    // queues on it, so a worst hop ≥ 1.5 s can only mean the token
    // resolution held the actor — the original bug. (Probing MainActor
    // directly is unreliable on hosted runners: unrelated @MainActor tests
    // queue ahead there; CI measured a 3.12 s hop with this same code.)
    actor Caller {
        func resolve(_ config: VoiceInputConfig) async throws -> String? {
            try await OpenAIVoiceTranscriber.resolveBearerToken(config)
        }
        func noop() {}
    }
    let caller = Caller()
    let resolve = Task { try await caller.resolve(tokenHelperConfig(script)) }
    // The probe yields its thread between hops and stops at a wall-clock
    // bound: a zero-yield spin between two jobs can monopolize the small
    // cooperative pools of hosted runners and livelock the whole parallel
    // suite (observed as a full CI hang). Sleeping between hops keeps the
    // measurement meaningful (~100 samples over the helper's sleep) while
    // leaving the pool free.
    let probe = Task { () -> TimeInterval in
        var worst: TimeInterval = 0
        let stopAt = Date().addingTimeInterval(30)
        while !Task.isCancelled, Date() < stopAt {
            let start = Date()
            await caller.noop()
            worst = max(worst, Date().timeIntervalSince(start))
            try? await Task.sleep(for: .milliseconds(10))
        }
        return worst
    }
    defer { probe.cancel() }
    let token = try await resolve.value
    probe.cancel()
    let worstHop = await probe.value
    #expect(token == "slow-token")
    #expect(worstHop < 1.0)
}

@Test func helperWithLargeStdoutCompletes() async throws {
    // 256 KB exceeds the OS pipe capacity: the runner must drain stdout
    // while the child still runs, or the child never exits.
    let script = try makeTokenHelper("bigstdout", "head -c 262144 /dev/zero | tr '\\0' 'a'")
    let token = try await OpenAIVoiceTranscriber.resolveBearerToken(tokenHelperConfig(script))
    #expect(token == String(repeating: "a", count: 262_144))
}

@Test func helperWithLargeStderrCompletes() async throws {
    // Same for stderr: 256 KB on stderr must not deadlock the run; the
    // short stdout token still comes back.
    let script = try makeTokenHelper(
        "bigstderr",
        "head -c 262144 /dev/zero | tr '\\0' 'e' >&2\necho short-token"
    )
    let token = try await OpenAIVoiceTranscriber.resolveBearerToken(tokenHelperConfig(script))
    #expect(token == "short-token")
}

@Test func helperExceedingInjectedDeadlineTimesOutQuickly() async throws {
    // The production bound is 10 s; injecting 400 ms exercises the real
    // spawn → drain → deadline → signal → error path without 10 s of wall
    // clock. SIGTERM escalates to SIGKILL after 1 s, so the call must
    // return well within a few seconds.
    let script = try makeTokenHelper("sleeper", "sleep 60")
    let start = Date()
    do {
        _ = try await OpenAIVoiceTranscriber.resolveBearerToken(
            tokenHelperConfig(script),
            commandLimit: .milliseconds(400)
        )
        Issue.record("expected the slow helper to time out")
    } catch let error as VoiceInputError {
        #expect(error.errorDescription?.contains("timed out") == true)
    }
    #expect(Date().timeIntervalSince(start) < 5)
}

// MARK: - ViewModel state machine

@Test @MainActor func unconfiguredVoiceInputSurfacesActionableErrorAndStaysIdle() async {
    let dir = makeTempDir("pf-voice-unconfigured")
    let recorder = FakeVoiceRecorder()
    let transcriber = FakeVoiceTranscriber()
    let sender = FakeVoiceSender()
    let vm = await makeVoiceViewModel(
        dir: dir,
        recorder: recorder,
        transcriber: transcriber,
        sender: sender,
        withVoiceInput: false
    )
    let entry = vm.visibleEntries[0]

    vm.startVoiceRecording(for: entry)
    #expect(vm.voiceInputState == .idle)
    #expect(recorder.startCount == 0)
    #expect(vm.voiceInputError != nil)
    #expect(vm.voiceInputError?.contains("voiceInput") == true)

    vm.clearVoiceInputError()
    #expect(vm.voiceInputError == nil)
}

@Test @MainActor func recordingTranscribesAndAutoSendsToTheRecordedRow() async throws {
    let dir = makeTempDir("pf-voice-send")
    let recorder = FakeVoiceRecorder()
    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .success("  Hello from voice.  \n")
    let sender = FakeVoiceSender()
    let vm = await makeVoiceViewModel(
        dir: dir,
        recorder: recorder,
        transcriber: transcriber,
        sender: sender,
        withVoiceInput: true,
        attacher: EmptyTranscriptAttacher()
    )
    // The row must be attached (its empty transcript loaded) before the
    // clip-visibility assertions: while the initial load is still in flight
    // the clips are held back (issue #157).
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)
    let alpha = vm.visibleEntries.first { $0.key == "bot-alpha" }!

    // An unsent draft exists before the recording; it must survive the
    // auto-send untouched (issue #115).
    vm.setDraft("Unsent draft text", for: "bot-alpha")
    vm.startVoiceRecording(for: alpha)
    #expect(recorder.startCount == 1)
    guard case let .recording(targetKey, startedAt) = vm.voiceInputState else {
        Issue.record("expected .recording, got \(vm.voiceInputState)")
        return
    }
    #expect(targetKey == "bot-alpha")
    #expect(Date().timeIntervalSince(startedAt) < 60)

    // The user switches rows while speaking; the transcript still goes to
    // the row the mic was pressed on.
    vm.setDraft("Beta draft", for: "bot-beta")

    await vm.stopAndSendVoiceRecording()
    // The clip is visible at once and the input bar is idle again, before
    // the background transcription has delivered anything (issue #127).
    #expect(vm.voiceInputState == .idle)
    #expect(recorder.stopCount == 1)
    #expect(vm.voiceInputError == nil)
    let immediateClips = vm.conversationItems.filter {
        if case .voiceClip = $0 { return true }
        return false
    }
    #expect(immediateClips.count == 1)
    if case let .voiceClip(clip) = immediateClips.first {
        #expect(clip.transcriptionDuration == nil)
        // The saved clip carries the recorded WAV's real duration and the
        // store's waveform bars.
        #expect(abs(clip.duration - 1.0) < 0.001)
        #expect(clip.waveform.count == VoiceClipStore.waveformBarCount)
    }

    await vm.awaitPendingVoiceTranscriptions()
    #expect(vm.voiceInputState == .idle)
    #expect(transcriber.calls.count == 1)
    #expect(transcriber.calls[0].model == "whisper-1")
    #expect(transcriber.calls[0].prompt == nil)
    // The background transcription reads the clip saved in the store, not
    // the recorder's temporary file (issue #127).
    #expect(transcriber.calls[0].audioPath.contains("voice-clips"))
    #expect(sender.recordedSends() == [
        FakeVoiceSender.SendCall(
            activeSessionId: "live-alpha",
            message: "[agent-effort: balanced]\nHello from voice.",
            mode: .steer
        )
    ])
    // Both drafts survive; the transcript did not clobber either composer.
    #expect(vm.draft(for: "bot-alpha") == "Unsent draft text")
    #expect(vm.draft(for: "bot-beta") == "Beta draft")
    #expect(vm.voiceInputError == nil)
    // The send recorded the row's lastSentAt like a typed send would.
    #expect(vm.state.lastSentAt["bot-alpha"] != nil)
    // The temporary WAV was deleted; the stored clip file survives it.
    #expect(recorder.recordedFiles.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    if case let .voiceClip(clip) = immediateClips.first {
        #expect(FileManager.default.fileExists(atPath: clip.audioURL.path))
    }
}

@Test @MainActor func cancelDiscardsAudioWithoutTranscribingOrSending() async {
    let dir = makeTempDir("pf-voice-cancel")
    let recorder = FakeVoiceRecorder()
    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .success("Should never be sent")
    let sender = FakeVoiceSender()
    let vm = await makeVoiceViewModel(
        dir: dir,
        recorder: recorder,
        transcriber: transcriber,
        sender: sender,
        withVoiceInput: true
    )
    vm.startVoiceRecording(for: vm.visibleEntries[0])
    #expect(vm.voiceInputState != .idle)

    vm.cancelVoiceRecording()
    #expect(vm.voiceInputState == .idle)
    #expect(recorder.cancelCount == 1)
    #expect(transcriber.calls.isEmpty)
    #expect(sender.recordedSends().isEmpty)
    #expect(vm.voiceInputError == nil)
    #expect(recorder.recordedFiles.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
}

@Test @MainActor func emptyTranscriptionSurfacesErrorAndSendsNothing() async {
    let dir = makeTempDir("pf-voice-empty")
    let recorder = FakeVoiceRecorder()
    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .success("   \n  ")
    let sender = FakeVoiceSender()
    let vm = await makeVoiceViewModel(
        dir: dir,
        recorder: recorder,
        transcriber: transcriber,
        sender: sender,
        withVoiceInput: true,
        attacher: EmptyTranscriptAttacher()
    )
    // The row's (empty) transcript must be loaded first: clips are held
    // back while the initial load is still in flight (issue #157).
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)
    vm.startVoiceRecording(for: vm.visibleEntries[0])

    await vm.stopAndSendVoiceRecording()
    await vm.awaitPendingVoiceTranscriptions()
    #expect(vm.voiceInputState == .idle)
    #expect(transcriber.calls.count == 1)
    #expect(sender.recordedSends().isEmpty)
    #expect(vm.voiceInputError != nil)
    // Empty text is not a successful transcription: the clip stays retryable.
    let clips = vm.conversationItems.filter {
        if case .voiceClip = $0 { return true }
        return false
    }
    #expect(clips.count == 1)
    if case let .voiceClip(clip) = clips.first {
        #expect(clip.transcriptionDuration == nil)
        #expect(clip.transcriptionError == VoiceInputError.emptyTranscription.errorDescription)
        #expect(clip.canRetryTranscription)
        #expect(FileManager.default.fileExists(atPath: clip.audioURL.path))
    }
    #expect(recorder.recordedFiles.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
}

@Test @MainActor func transcriptionFailureSurfacesErrorRecoversToIdleAndSendsNothing() async {
    let dir = makeTempDir("pf-voice-failure")
    let recorder = FakeVoiceRecorder()
    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .failure(VoiceInputError.transcriptionFailed("HTTP 500"))
    let sender = FakeVoiceSender()
    let vm = await makeVoiceViewModel(
        dir: dir,
        recorder: recorder,
        transcriber: transcriber,
        sender: sender,
        withVoiceInput: true,
        attacher: EmptyTranscriptAttacher()
    )
    // The row's (empty) transcript must be loaded first: clips are held
    // back while the initial load is still in flight (issue #157).
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)
    vm.startVoiceRecording(for: vm.visibleEntries[0])

    await vm.stopAndSendVoiceRecording()
    // The clip is already visible and playable although the transcription
    // is still failing in the background (issue #127).
    #expect(vm.voiceInputState == .idle)
    await vm.awaitPendingVoiceTranscriptions()
    #expect(transcriber.calls.count == 1)
    #expect(sender.recordedSends().isEmpty)
    #expect(vm.voiceInputError == "Transcription failed: HTTP 500")
    // The playable clip stays; a failed transcription records no duration.
    let failedClips = vm.conversationItems.filter {
        if case .voiceClip = $0 { return true }
        return false
    }
    #expect(failedClips.count == 1)
    if case let .voiceClip(clip) = failedClips.first {
        #expect(clip.transcriptionDuration == nil)
        #expect(FileManager.default.fileExists(atPath: clip.audioURL.path))
    }

    // The state machine recovers cleanly: a new recording can start.
    transcriber.result = .success("Second try works")
    vm.startVoiceRecording(for: vm.visibleEntries[0])
    #expect(vm.voiceInputState != .idle)
    #expect(vm.voiceInputError == nil)
    await vm.stopAndSendVoiceRecording()
    await vm.awaitPendingVoiceTranscriptions()
    #expect(sender.recordedSends().map(\.message) == ["[agent-effort: balanced]\nSecond try works"])
    #expect(vm.voiceInputState == .idle)
    #expect(recorder.recordedFiles.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
}

@Test @MainActor func secondStartWhileActiveIsRefusedAndStartFailureSurfacesError() async {
    let dir = makeTempDir("pf-voice-guard")
    let recorder = FakeVoiceRecorder()
    let transcriber = FakeVoiceTranscriber()
    let sender = FakeVoiceSender()
    let vm = await makeVoiceViewModel(
        dir: dir,
        recorder: recorder,
        transcriber: transcriber,
        sender: sender,
        withVoiceInput: true
    )
    let entry = vm.visibleEntries[0]

    // A second start while recording is refused.
    vm.startVoiceRecording(for: entry)
    vm.startVoiceRecording(for: vm.visibleEntries[1])
    #expect(recorder.startCount == 1)
    #expect(vm.voiceInputState.targetKey == entry.key)
    #expect(vm.voiceInputError == VoiceInputError.alreadyActive.errorDescription)
    vm.cancelVoiceRecording()
    #expect(vm.voiceInputState == .idle)

    // A refused recorder surfaces the failure and stays idle.
    recorder.startError = VoiceInputError.recordingFailed("mic denied")
    vm.startVoiceRecording(for: entry)
    #expect(vm.voiceInputState == .idle)
    #expect(vm.voiceInputError == "Recording failed: mic denied")

    // A stop failure (no recording in flight) also surfaces an error.
    recorder.startError = nil
    vm.startVoiceRecording(for: entry)
    recorder.stopError = VoiceInputError.recordingFailed("stop glitch")
    await vm.stopAndSendVoiceRecording()
    #expect(vm.voiceInputState == .idle)
    #expect(vm.voiceInputError == "Recording failed: stop glitch")
    #expect(transcriber.calls.isEmpty)
    #expect(sender.recordedSends().isEmpty)
}

// MARK: - Voice recording toggle (issue #192)

@Test @MainActor func voiceToggleStartsAndSendsToTheOriginalSelection() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let recorder = FakeVoiceRecorder()
    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .success("Hello from voice.")
    let sender = FakeVoiceSender()
    let vm = await makeVoiceViewModel(
        dir: dir, recorder: recorder, transcriber: transcriber, sender: sender,
        withVoiceInput: true
    )
    defer { vm.stop() }
    vm.select("bot-beta")

    #expect(vm.canToggleVoiceRecording)
    await vm.toggleVoiceRecording()
    #expect(vm.voiceInputState.targetKey == "bot-beta")
    #expect(recorder.startCount == 1)

    vm.select(nil)
    #expect(vm.selectedEntry == nil)
    #expect(vm.canToggleVoiceRecording)
    await vm.toggleVoiceRecording()
    await vm.awaitPendingVoiceTranscriptions()
    #expect(vm.voiceInputState == .idle)
    #expect(!vm.canToggleVoiceRecording)
    #expect(recorder.stopCount == 1)
    #expect(transcriber.calls.count == 1)
    #expect(sender.recordedSends() == [
        .init(activeSessionId: "live-beta", message: "[agent-effort: balanced]\nHello from voice.", mode: .steer)
    ])

    await vm.toggleVoiceRecording()
    #expect(vm.voiceInputState == .idle)
    #expect(recorder.startCount == 1)
}

@Test @MainActor func voiceToggleDoesNotStartInSubagentChildView() async {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let recorder = FakeVoiceRecorder()
    let rootPath = dir.appendingPathComponent("fake-session-alpha.jsonl").path
    let lister = FakeVoiceLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha", sessionId: "fake-session-alpha",
            hasLiveWorker: true, rlmDepth: 0, sessionFile: rootPath
        ),
        DaemonSessionInfo(
            activeSessionId: "fake-child", rlmDepth: 1,
            sessionFile: dir.appendingPathComponent("fake-child.jsonl").path,
            parentSessionPath: rootPath, rlmChildId: "fake-child"
        ),
    ])
    let vm = await makeVoiceViewModel(
        dir: dir, recorder: recorder, transcriber: FakeVoiceTranscriber(), sender: FakeVoiceSender(),
        withVoiceInput: true, lister: lister
    )
    defer { vm.stop() }
    vm.select("bot-alpha")
    #expect(vm.canToggleVoiceRecording)

    vm.selectSubagentNode("fake-child")
    #expect(vm.isViewingSubagentChild)
    #expect(!vm.canToggleVoiceRecording)
    await vm.toggleVoiceRecording()
    #expect(vm.voiceInputState == .idle)
    #expect(recorder.startCount == 0)
}

@Test @MainActor func voiceToggleDoesNotStartWhileSending() async {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sendGate = AsyncStream<Void>.makeStream()
    defer { sendGate.continuation.finish() }
    let sender = FakeVoiceSender(beforeSendReturns: {
        for await _ in sendGate.stream {}
    })
    let recorder = FakeVoiceRecorder()
    let vm = await makeVoiceViewModel(
        dir: dir, recorder: recorder, transcriber: FakeVoiceTranscriber(), sender: sender,
        withVoiceInput: true
    )
    defer { vm.stop() }
    vm.select("bot-alpha")
    #expect(vm.canToggleVoiceRecording)

    let send = Task { await vm.sendQuickReply("Hello from a fake bot.") }
    #expect(await waitUntil { vm.isSending("bot-alpha") })
    #expect(!vm.canToggleVoiceRecording)
    await vm.toggleVoiceRecording()
    #expect(vm.voiceInputState == .idle)
    #expect(recorder.startCount == 0)
    sendGate.continuation.finish()
    await send.value
    #expect(vm.canToggleVoiceRecording)
}

// MARK: - Wake on recording (issue #189)

@Test(arguments: SidebarListKind.allCases)
@MainActor func recordingWakesOfflineRowWhileDwellIsStillPending(list: SidebarListKind) async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let sender = FakeVoiceSender(wokenSessionID: "woken-offline")
    let key: String
    let sessionFileName: String
    switch list {
    case .bots:
        key = "bot-alpha"
        sessionFileName = "fake-session-alpha.jsonl"
    case .sessions:
        key = "fake-saved-session"
        sessionFileName = "fake-saved-session.jsonl"
    case .longRunning:
        key = "bot-long"
        sessionFileName = "fake-session-long.jsonl"
    case .cron:
        key = "bot-cron"
        sessionFileName = "fake-session-cron.jsonl"
    }
    let savedPath = dir.appendingPathComponent(sessionFileName).path
    let lister = FakeVoiceLister(sessions: [
        DaemonSessionInfo(activeSessionId: "fake-saved-session", sessionFile: savedPath),
    ])
    let dwellGate = AsyncStream<Void>.makeStream()
    defer { dwellGate.continuation.finish() }
    let vm = await makeVoiceViewModel(
        dir: dir, recorder: FakeVoiceRecorder(), transcriber: FakeVoiceTranscriber(), sender: sender,
        withVoiceInput: true, attacher: EmptyTranscriptAttacher(), lister: lister,
        sleep: { _ in for await _ in dwellGate.stream {} }
    )
    vm.setVisibleList(list)
    vm.select(nil)
    vm.select(key)
    let entry = try #require(vm.selectedEntry)
    #expect(!entry.isOnline)
    #expect(vm.dwellRemainingSeconds(for: key) == Int(WakeCoordinator.dwellDuration))
    #expect(sender.recordedOpens().isEmpty)

    vm.startVoiceRecording(for: entry)
    defer { vm.cancelVoiceRecording() }
    #expect(vm.dwellRemainingSeconds(for: key) == nil)
    #expect(vm.isWaking(key))

    let woke = await waitUntil { !vm.isWaking(key) && vm.selectedEntry?.isOnline == true }
    #expect(woke)
    #expect(vm.voiceInputState.targetKey == key)
    #expect(sender.recordedOpens() == [savedPath])
    #expect(sender.recordedSends().isEmpty)
}

@Test @MainActor func shortRecordingWaitsForItsWakeBeforeDelivering() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let openGate = AsyncStream<Void>.makeStream()
    defer { openGate.continuation.finish() }
    let sender = FakeVoiceSender(wokenSessionID: "woken-alpha", onOpen: {
        for await _ in openGate.stream {}
    })
    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .success("Send after wake.")
    let recorder = FakeVoiceRecorder()
    let vm = await makeVoiceViewModel(
        dir: dir, recorder: recorder, transcriber: transcriber, sender: sender,
        withVoiceInput: true, attacher: EmptyTranscriptAttacher(), lister: FakeVoiceLister()
    )
    defer { vm.stop() }
    vm.select("bot-alpha")
    let alpha = try #require(vm.selectedEntry)
    #expect(!alpha.isOnline)

    #expect(vm.canToggleVoiceRecording)
    await vm.toggleVoiceRecording()
    #expect(vm.voiceInputState.targetKey == alpha.key)
    #expect(vm.isWaking(alpha.key))
    #expect(vm.canToggleVoiceRecording)
    await vm.toggleVoiceRecording()
    #expect(recorder.stopCount == 1)
    #expect(vm.voiceInputState == .idle)
    #expect(!vm.canToggleVoiceRecording)
    await vm.toggleVoiceRecording()
    #expect(recorder.startCount == 1)
    let transcribedDuringWake = await waitUntil {
        sender.recordedOpens().count == 1 && transcriber.calls.count == 1
    }
    #expect(transcribedDuringWake)
    #expect(vm.isWaking(alpha.key))
    #expect(sender.recordedSends().isEmpty)
    #expect(vm.voiceInputError == nil)
    #expect(vm.voiceClipsByKey[alpha.key]?.first?.isTranscribing == true)

    openGate.continuation.finish()
    await vm.awaitPendingVoiceTranscriptions()
    #expect(sender.recordedOpens().count == 1)
    #expect(sender.recordedSends() == [
        .init(activeSessionId: "woken-alpha", message: "[agent-effort: balanced]\nSend after wake.", mode: .steer)
    ])
    #expect(vm.voiceInputError == nil)
    let clip = try #require(vm.voiceClipsByKey[alpha.key]?.first)
    #expect(!clip.isTranscribing)
    #expect(clip.transcriptionError == nil)
}

@Test @MainActor func recordingOnlineOrFailingToStartOfflineDoesNotWake() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let recorder = FakeVoiceRecorder()
    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .success("Already online.")
    let sender = FakeVoiceSender(wokenSessionID: "unexpected-wake")
    let lister = FakeVoiceLister(sessions: [
        DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: "fake-session-alpha", hasLiveWorker: true),
    ])
    let vm = await makeVoiceViewModel(
        dir: dir, recorder: recorder, transcriber: transcriber, sender: sender,
        withVoiceInput: true, lister: lister
    )
    let online = try #require(vm.visibleEntries.first { $0.key == "bot-alpha" })
    let offline = try #require(vm.visibleEntries.first { $0.key == "bot-beta" })
    #expect(online.isOnline)
    #expect(!offline.isOnline)

    recorder.startError = VoiceInputError.recordingFailed("mic denied")
    vm.startVoiceRecording(for: offline)
    #expect(vm.voiceInputState == .idle)
    #expect(vm.voiceInputError == "Recording failed: mic denied")
    #expect(!vm.isWaking(offline.key))

    recorder.startError = nil
    vm.startVoiceRecording(for: online)
    #expect(!vm.isWaking(online.key))
    await vm.stopAndSendVoiceRecording()
    await vm.awaitPendingVoiceTranscriptions()
    #expect(sender.recordedOpens().isEmpty)
    #expect(sender.recordedSends() == [
        .init(activeSessionId: "live-alpha", message: "[agent-effort: balanced]\nAlready online.", mode: .steer)
    ])
}

// MARK: - Voice clip flow (issue #127)

private func voiceClips(in items: [ConversationItem]) -> [VoiceClipItem] {
    items.compactMap {
        if case let .voiceClip(clip) = $0 { return clip }
        return nil
    }
}

@Test @MainActor func stopShowsClipImmediatelyThenBackgroundTranscriptionRecordsExactDuration() async throws {
    let dir = makeTempDir("pf-voice-clipflow")
    let recorder = FakeVoiceRecorder()
    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .success("Hello from a fake bot.")
    let sender = FakeVoiceSender()
    // The fake transcriber moves the injected clock forward by exactly 1.4 s
    // while "the request" is in flight, so the measured transcription
    // duration is exact — no sleeping (issue #127).
    let clock = FakeClock(isoDate("2026-02-01T12:00:00Z"))
    transcriber.onCall = { clock.advance(1.4) }
    let vm = await makeVoiceViewModel(
        dir: dir,
        recorder: recorder,
        transcriber: transcriber,
        sender: sender,
        withVoiceInput: true,
        now: { clock.now() },
        attacher: EmptyTranscriptAttacher()
    )
    // The row's (empty) transcript must be loaded first: clips are held
    // back while the initial load is in flight (issue #157).
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)
    let alpha = vm.visibleEntries.first { $0.key == "bot-alpha" }!
    vm.startVoiceRecording(for: alpha)

    await vm.stopAndSendVoiceRecording()
    // Immediate state (issue #127): idle input bar, playable clip visible,
    // no error, nothing transcribed or sent yet.
    #expect(vm.voiceInputState == .idle)
    #expect(vm.voiceInputError == nil)
    #expect(transcriber.calls.isEmpty)
    #expect(sender.recordedSends().isEmpty)
    let immediate = voiceClips(in: vm.conversationItems)
    #expect(immediate.count == 1)
    #expect(immediate[0].transcriptionDuration == nil)
    #expect(immediate[0].isTranscribing)
    #expect(!immediate[0].canRetryTranscription)

    await vm.awaitPendingVoiceTranscriptions()
    // Post-transcription state: the clip carries the exact elapsed duration
    // and the transcript was delivered as a user message.
    let finished = voiceClips(in: vm.conversationItems)
    #expect(finished.count == 1)
    #expect(!finished[0].isTranscribing)
    #expect(!finished[0].canRetryTranscription)
    // `Date` arithmetic at epoch magnitude rounds to ~1e-7, so the exact
    // 1.4 s the fake clock advanced is compared with a tight tolerance.
    #expect(abs((finished[0].transcriptionDuration ?? -1) - 1.4) < 0.001)
    #expect(sender.recordedSends().map(\.message) == ["[agent-effort: balanced]\nHello from a fake bot."])
    #expect(vm.voiceInputError == nil)

    // The duration is persisted in the store, so it survives a reload.
    let reloaded = VoiceClipStore(baseDirectory: dir).clips(forKey: "bot-alpha")
    #expect(reloaded.count == 1)
    #expect(abs((reloaded[0].transcriptionDuration ?? -1) - 1.4) < 0.001)
    #expect(reloaded[0].id == finished[0].id)
}

@Test @MainActor func voiceClipsReloadFromTheStoreOnSelectionAndRestart() async throws {
    let dir = makeTempDir("pf-voice-reload")
    let recorder = FakeVoiceRecorder()
    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .success("Restart survivor")
    let sender = FakeVoiceSender()
    let clock = FakeClock(isoDate("2026-02-01T12:00:00Z"))
    transcriber.onCall = { clock.advance(0.8) }

    let first = await makeVoiceViewModel(
        dir: dir,
        recorder: recorder,
        transcriber: transcriber,
        sender: sender,
        withVoiceInput: true,
        now: { clock.now() },
        attacher: EmptyTranscriptAttacher()
    )
    let firstAttached = await waitUntil { first.connectionState == .attached }
    #expect(firstAttached)
    let alpha = first.visibleEntries.first { $0.key == "bot-alpha" }!
    first.startVoiceRecording(for: alpha)
    await first.stopAndSendVoiceRecording()
    await first.awaitPendingVoiceTranscriptions()
    #expect(voiceClips(in: first.conversationItems).count == 1)

    // A second view model over the same state directory (an app restart)
    // reloads the selected row's clips from the store (issue #127) — once
    // its initial transcript load settles; until then the clips are held
    // back so they never flash ahead of the transcript (issue #157).
    let second = await makeVoiceViewModel(
        dir: dir,
        recorder: recorder,
        transcriber: transcriber,
        sender: sender,
        withVoiceInput: true,
        attacher: EmptyTranscriptAttacher()
    )
    let secondAttached = await waitUntil { second.connectionState == .attached }
    #expect(secondAttached)
    let reloaded = voiceClips(in: second.conversationItems)
    #expect(reloaded.count == 1)
    #expect(abs((reloaded[0].transcriptionDuration ?? -1) - 0.8) < 0.001)
    #expect(FileManager.default.fileExists(atPath: reloaded[0].audioURL.path))

    // Switching rows hides the clip; switching back shows it again once the
    // row's transcript has loaded again.
    second.select("bot-beta")
    #expect(second.connectionState == .attaching)
    #expect(voiceClips(in: second.conversationItems).isEmpty)
    let betaAttached = await waitUntil { second.connectionState == .attached }
    #expect(betaAttached)
    #expect(voiceClips(in: second.conversationItems).isEmpty)
    second.select("bot-alpha")
    #expect(second.connectionState == .attaching)
    #expect(voiceClips(in: second.conversationItems).isEmpty)
    let alphaAttached = await waitUntil { second.connectionState == .attached }
    #expect(alphaAttached)
    #expect(voiceClips(in: second.conversationItems).count == 1)
}

@Test @MainActor func clipRecordedForAnUnselectedRowAppearsOnlyThere() async throws {
    let dir = makeTempDir("pf-voice-otherview")
    let recorder = FakeVoiceRecorder()
    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .success("Sent to the recorded row")
    let sender = FakeVoiceSender()
    let vm = await makeVoiceViewModel(
        dir: dir,
        recorder: recorder,
        transcriber: transcriber,
        sender: sender,
        withVoiceInput: true,
        attacher: EmptyTranscriptAttacher()
    )
    let attached = await waitUntil { vm.connectionState == .attached }
    #expect(attached)
    let alpha = vm.visibleEntries.first { $0.key == "bot-alpha" }!
    let beta = vm.visibleEntries.first { $0.key == "bot-beta" }!

    // The mic was pressed on alpha; the user reads beta while speaking.
    vm.startVoiceRecording(for: alpha)
    vm.select(beta.key)
    await vm.stopAndSendVoiceRecording()
    await vm.awaitPendingVoiceTranscriptions()

    // The clip (and the transcript) belong to alpha, not to the viewed row.
    let betaAttached = await waitUntil { vm.connectionState == .attached }
    #expect(betaAttached)
    #expect(voiceClips(in: vm.conversationItems).isEmpty)
    #expect(sender.recordedSends().map(\.message) == ["[agent-effort: balanced]\nSent to the recorded row"])
    #expect(sender.recordedSends().first?.activeSessionId == "live-alpha")
    vm.select(alpha.key)
    // Held back while alpha's transcript reloads (issue #157)…
    #expect(vm.connectionState == .attaching)
    #expect(voiceClips(in: vm.conversationItems).isEmpty)
    let alphaAttached = await waitUntil { vm.connectionState == .attached }
    #expect(alphaAttached)
    // …then visible again on the row it was recorded for.
    #expect(voiceClips(in: vm.conversationItems).count == 1)
}


// MARK: - Voice clip retry (issue #179)

@Test @MainActor func failedClipCanBeRetriedAfterRestartAndIgnoresClicksInFlight() async throws {
    let dir = makeTempDir("pf-voice-retry")
    defer { try? FileManager.default.removeItem(at: dir) }
    let recorder = FakeVoiceRecorder()
    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .failure(VoiceInputError.transcriptionFailed("HTTP 503"))
    let sender = FakeVoiceSender()
    let first = await makeVoiceViewModel(
        dir: dir, recorder: recorder, transcriber: transcriber, sender: sender,
        withVoiceInput: true, attacher: EmptyTranscriptAttacher()
    )
    let key = "bot-alpha"
    let target = try #require(first.selectedEntry)
    #expect(target.key == key)
    first.startVoiceRecording(for: target)
    await first.stopAndSendVoiceRecording()
    await first.awaitPendingVoiceTranscriptions()

    let failed = try #require(first.voiceClipsByKey[key]?.first)
    #expect(failed.transcriptionError == VoiceInputError.transcriptionFailed("HTTP 503").errorDescription)
    #expect(failed.canRetryTranscription)
    #expect(failed.transcriptionDuration == nil)
    #expect(first.voiceInputError == failed.transcriptionError)
    #expect(sender.recordedSends().isEmpty)
    #expect(FileManager.default.fileExists(atPath: failed.audioURL.path))
    #expect(first.voiceClipStore.clips(forKey: key).first?.transcriptionError == failed.transcriptionError)

    let restarted = await makeVoiceViewModel(
        dir: dir, recorder: recorder, transcriber: transcriber, sender: sender,
        withVoiceInput: true, attacher: EmptyTranscriptAttacher()
    )
    #expect(restarted.voiceClipsByKey[key]?.first?.transcriptionError == failed.transcriptionError)
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    transcriber.onCall = { for await _ in gate.stream {} }
    transcriber.result = .success("  Recovered transcript. ")

    restarted.retryVoiceClip(failed.id)
    let running = try #require(restarted.voiceClipsByKey[key]?.first)
    #expect(running.isTranscribing)
    #expect(!running.canRetryTranscription)
    #expect(running.transcriptionError == nil)
    let started = await waitUntil { transcriber.calls.count == 2 }
    #expect(started)

    // Reloading the row from disk while the request is suspended must not
    // reset the in-flight flag or permit a second delivery of this clip.
    restarted.select("bot-beta")
    restarted.select(key)
    #expect(restarted.voiceClipsByKey[key]?.first?.isTranscribing == true)
    restarted.retryVoiceClip(failed.id)
    #expect(restarted.voiceTranscriptionTasks.count == 1)
    gate.continuation.finish()
    await restarted.awaitPendingVoiceTranscriptions()

    let done = try #require(restarted.voiceClipsByKey[key]?.first)
    #expect(!done.isTranscribing)
    #expect(!done.canRetryTranscription)
    #expect(done.transcriptionError == nil)
    #expect(done.transcriptionDuration != nil)
    #expect(restarted.voiceInputError == nil)
    #expect(restarted.voiceClipStore.clips(forKey: key).first?.transcriptionError == nil)
    #expect(transcriber.calls.map(\.audioPath) == [failed.audioURL.path, failed.audioURL.path])
    #expect(sender.recordedSends() == [.init(activeSessionId: "live-alpha", message: "[agent-effort: balanced]\nRecovered transcript.", mode: .steer)])
    #expect(recorder.startCount == 1)
}

@Test @MainActor func missingVoiceClipAudioRecordsErrorWithoutLaunchingRetry() async throws {
    let dir = makeTempDir("pf-voice-missing")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VoiceClipStore(baseDirectory: dir)
    let key = "bot-alpha"
    let clip = try store.save(wavData: makeWavData(samples: [12_000]), targetKey: key, timestamp: Date())
    let transcriber = FakeVoiceTranscriber()
    let vm = await makeVoiceViewModel(
        dir: dir, recorder: FakeVoiceRecorder(), transcriber: transcriber, sender: FakeVoiceSender(),
        withVoiceInput: true, voiceClipStore: store, attacher: EmptyTranscriptAttacher()
    )
    try FileManager.default.removeItem(at: clip.audioURL)
    vm.retryVoiceClip(clip.id)

    let missing = try #require(vm.voiceClipsByKey[key]?.first)
    #expect(missing.transcriptionError == "Audio file is no longer available")
    #expect(!missing.isTranscribing)
    #expect(vm.voiceInputError == missing.transcriptionError)
    #expect(store.clips(forKey: key).first?.transcriptionError == missing.transcriptionError)
    #expect(vm.voiceTranscriptionTasks.isEmpty)
    #expect(transcriber.calls.isEmpty)
}

@Test @MainActor func rebirthRescopesTheSelectedBotsClipsAndTheirDelivery() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let key = "bot-alpha"
    let oldID = "fake-session-alpha"
    let newID = "fake-session-alpha-new"
    let lister = FakeVoiceLister(sessions: [
        DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: oldID, hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "live-alpha-new", sessionId: newID, hasLiveWorker: true),
    ])
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .success("Fake voice transcript.")
    transcriber.onCall = { for await _ in gate.stream {} }
    let sender = FakeVoiceSender()
    let clock = FakeClock(isoDate("2026-03-01T09:10:00Z"))
    let clips = VoiceClipStore(baseDirectory: dir)
    let legacy = try clips.save(
        wavData: makeWavData(samples: [1_000]), targetKey: key, timestamp: clock.now()
    )
    let vm = await makeVoiceViewModel(
        dir: dir, recorder: FakeVoiceRecorder(), transcriber: transcriber, sender: sender,
        withVoiceInput: true, voiceClipStore: clips, now: { clock.now() },
        attacher: RebirthTranscriptAttacher(), lister: lister
    )
    defer { vm.stop() }
    vm.select(key)
    #expect(await waitUntil { vm.connectionState == .attached })
    #expect(vm.conversationItems.contains { $0.id == legacy.id })
    vm.startVoiceRecording(for: try #require(vm.selectedEntry))
    await vm.stopAndSendVoiceRecording()
    let old = try #require(clips.clips(forKey: oldID, sessionId: oldID).first)
    #expect(await waitUntil { transcriber.calls.count == 1 })
    #expect(voiceClips(in: vm.conversationItems).first { $0.id == old.id }?.isTranscribing == true)

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha-new", "status": "active"}
    """#)
    await vm.refreshNow()
    #expect(vm.selectedKey == key)
    #expect(vm.selectedEntry?.sessionId == newID)
    #expect(!vm.conversationItems.contains { $0.id == old.id })
    #expect(await waitUntil { vm.connectionState == .attached })
    #expect(voiceClips(in: vm.conversationItems).isEmpty)

    // Completing the old in-flight transcription cannot send to the reborn bot.
    gate.continuation.finish()
    await vm.awaitPendingVoiceTranscriptions()
    #expect(sender.recordedSends().isEmpty)
    #expect(FileManager.default.fileExists(atPath: old.audioURL.path))
    #expect(FileManager.default.fileExists(atPath: legacy.audioURL.path))

    clock.advance(3_600)
    vm.startVoiceRecording(for: try #require(vm.selectedEntry))
    await vm.stopAndSendVoiceRecording()
    await vm.awaitPendingVoiceTranscriptions()
    let current = try #require(clips.clips(forKey: newID, sessionId: newID).first)
    #expect(current.sessionId == newID)
    #expect(voiceClips(in: vm.conversationItems).map(\.id) == [current.id])
    #expect(sender.recordedSends() == [
        .init(activeSessionId: "live-alpha-new", message: "[agent-effort: balanced]\nFake voice transcript.", mode: .steer)
    ])

    vm.setVisibleList(.sessions)
    vm.select(oldID)
    #expect(await waitUntil { vm.connectionState == .attached })
    #expect(voiceClips(in: vm.conversationItems).map(\.id) == [old.id])
}

@Test @MainActor func legacyRetryStaysWithItsSessionAndCannotOverwriteTheNewSessionsError() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let key = "bot-alpha"
    let lister = FakeVoiceLister(sessions: [
        DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: "fake-session-alpha", hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "live-alpha-new", sessionId: "fake-session-alpha-new", hasLiveWorker: true),
    ])
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    let transcriber = FakeVoiceTranscriber()
    let failure = VoiceInputError.transcriptionFailed("Fake retry failure")
    transcriber.result = .failure(failure)
    transcriber.onCall = { for await _ in gate.stream {} }
    let clips = VoiceClipStore(baseDirectory: dir)
    let legacy = try clips.save(
        wavData: makeWavData(samples: [1_000]), targetKey: key, timestamp: isoDate("2026-03-01T09:10:00Z")
    )
    let recorder = FakeVoiceRecorder()
    let vm = await makeVoiceViewModel(
        dir: dir, recorder: recorder, transcriber: transcriber, sender: FakeVoiceSender(),
        withVoiceInput: true, voiceClipStore: clips, attacher: RebirthTranscriptAttacher(), lister: lister
    )
    defer { vm.stop() }
    #expect(await waitUntil { vm.connectionState == .attached })
    #expect(voiceClips(in: vm.conversationItems).map(\.id) == [legacy.id])
    vm.retryVoiceClip(legacy.id)
    #expect(await waitUntil { transcriber.calls.count == 1 })
    #expect(voiceClips(in: vm.conversationItems).first?.isTranscribing == true)

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha-new", "status": "active"}
    """#)
    await vm.refreshNow()
    #expect(vm.selectedKey == key)
    #expect(vm.selectedEntry?.sessionId == "fake-session-alpha-new")
    #expect(await waitUntil { vm.connectionState == .attached })
    #expect(voiceClips(in: vm.conversationItems).isEmpty)
    #expect(vm.voiceInputError == nil)

    let newError = VoiceInputError.recordingFailed("Fake mic error")
    recorder.startError = newError
    vm.startVoiceRecording(for: try #require(vm.selectedEntry))
    #expect(vm.voiceInputError == newError.errorDescription)
    gate.continuation.finish()
    await vm.awaitPendingVoiceTranscriptions()
    #expect(vm.voiceInputError == newError.errorDescription)
    #expect(clips.clips(forKey: key).first?.transcriptionError == failure.errorDescription)
}

@Test @MainActor func failedInFlightVoiceDeliveryDoesNotShowAnErrorOnTheRebornBot() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let oldID = "fake-session-alpha"
    let newID = "fake-session-alpha-new"
    let lister = FakeVoiceLister(sessions: [
        DaemonSessionInfo(activeSessionId: "live-alpha", sessionId: oldID, hasLiveWorker: true),
        DaemonSessionInfo(activeSessionId: "live-alpha-new", sessionId: newID, hasLiveWorker: true),
    ])
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    let sender = FakeVoiceSender(beforeSendReturns: {
        for await _ in gate.stream {}
        throw VoiceInputError.sendBusy
    })
    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .success("Fake voice transcript.")
    let vm = await makeVoiceViewModel(
        dir: dir, recorder: FakeVoiceRecorder(), transcriber: transcriber, sender: sender,
        withVoiceInput: true, attacher: RebirthTranscriptAttacher(), lister: lister
    )
    defer { vm.stop() }
    vm.startVoiceRecording(for: try #require(vm.selectedEntry))
    await vm.stopAndSendVoiceRecording()
    #expect(await waitUntil { sender.recordedSends().first?.activeSessionId == "live-alpha" })

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha-new", "status": "active"}
    """#)
    await vm.refreshNow()
    #expect(vm.selectedEntry?.sessionId == newID)
    gate.continuation.finish()
    await vm.awaitPendingVoiceTranscriptions()

    #expect(vm.currentSendError == nil)
    #expect(vm.voiceInputError == nil)
    let oldClip = try #require(vm.voiceClipStore.clips(forKey: oldID, sessionId: oldID).first)
    #expect(oldClip.transcriptionError?.hasPrefix("Could not deliver transcript:") == true)
}

@Test @MainActor func lateWakeDoesNotReplaceTheRebornBotsLiveSession() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let key = "bot-alpha"
    let lister = FakeVoiceLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha-new", sessionId: "fake-session-alpha-new", hasLiveWorker: true
        ),
    ])
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    let sender = FakeVoiceSender(wokenSessionID: "live-alpha-old", onOpen: {
        for await _ in gate.stream {}
    })
    let vm = await makeVoiceViewModel(
        dir: dir, recorder: FakeVoiceRecorder(), transcriber: FakeVoiceTranscriber(), sender: sender,
        withVoiceInput: true, attacher: RebirthTranscriptAttacher(), lister: lister
    )
    defer { vm.stop() }
    vm.select(key)
    #expect(vm.selectedEntry?.isOnline == false)
    let wake = Task { await vm.wake(key) }
    #expect(await waitUntil { sender.recordedOpens().count == 1 })

    _ = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha-new", "status": "active"}
    """#)
    await vm.refreshNow()
    #expect(await waitUntil { vm.conversation.activeSessionId == "live-alpha-new" })
    gate.continuation.finish()
    await wake.value

    #expect(vm.selectedEntry?.activeSessionId == "live-alpha-new")
    #expect(vm.conversation.activeSessionId == "live-alpha-new")
    #expect(vm.wakeError(for: key) == nil)
    await vm.sendQuickReply("Fake reply after rebirth.")
    #expect(sender.recordedSends() == [
        .init(activeSessionId: "live-alpha-new", message: "[agent-effort: balanced]\nFake reply after rebirth.", mode: .steer)
    ])
}

@Test @MainActor func provisionalSessionRekeyKeepsTheClipAndItsInFlightTranscription() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let liveID = "fake-provisional-live"
    let durableID = "fake-confirmed-session"
    let lister = FakeVoiceLister()
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    let sender = FakeVoiceSender()
    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .success("Fake voice transcript.")
    transcriber.onCall = { for await _ in gate.stream {} }
    let vm = await makeVoiceViewModel(
        dir: dir, recorder: FakeVoiceRecorder(), transcriber: transcriber, sender: sender,
        withVoiceInput: true, attacher: EmptyTranscriptAttacher(), lister: lister,
        creator: ProvisionalVoiceSessionCreator()
    )
    defer { vm.stop() }
    #expect(await vm.createSession(cwd: dir.path, modelSpec: nil))
    #expect(vm.selectedEntry?.sessionId == liveID)
    vm.startVoiceRecording(for: try #require(vm.selectedEntry))
    await vm.stopAndSendVoiceRecording()
    #expect(await waitUntil { transcriber.calls.count == 1 })
    let clip = try #require(vm.voiceClipStore.clips(forKey: liveID, sessionId: liveID).first)

    lister.setSessions([DaemonSessionInfo(activeSessionId: liveID, sessionId: durableID, hasLiveWorker: true)])
    await vm.refreshNow()
    #expect(vm.selectedKey == durableID)
    #expect(await waitUntil { vm.connectionState == .attached })
    let visible = voiceClips(in: vm.conversationItems)
    #expect(visible.map(\.id) == [clip.id])
    #expect(visible.first?.sessionId == durableID)
    #expect(visible.first?.isTranscribing == true)

    gate.continuation.finish()
    await vm.awaitPendingVoiceTranscriptions()
    #expect(sender.recordedSends() == [.init(activeSessionId: liveID, message: "[agent-effort: interactive]\nFake voice transcript.", mode: .steer)])
    let stored = try #require(vm.voiceClipStore.clips(forKey: durableID, sessionId: durableID).first)
    #expect(stored.id == clip.id)
    #expect(stored.transcriptionDuration != nil)
    #expect(stored.transcriptionError == nil)
    #expect(vm.voiceClipStore.clips(forKey: liveID).isEmpty)
    #expect(voiceClips(in: vm.conversationItems).first?.isTranscribing == false)
}

@Test @MainActor func provisionalSessionRekeyPreservesSideQuestionThreadAndVoiceDelivery() async throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let liveID = "fake-provisional-live"
    let durableID = "fake-confirmed-session"
    let lister = FakeVoiceLister()
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    let sender = FakeVoiceSender()
    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .success("Side question across rekey.")
    transcriber.onCall = { for await _ in gate.stream {} }
    let vm = await makeVoiceViewModel(
        dir: dir, recorder: FakeVoiceRecorder(), transcriber: transcriber, sender: sender,
        withVoiceInput: true, attacher: EmptyTranscriptAttacher(), lister: lister,
        creator: ProvisionalVoiceSessionCreator()
    )
    defer { vm.stop() }
    #expect(await vm.createSession(cwd: dir.path, modelSpec: nil))
    #expect(vm.selectedEntry?.sessionId == liveID)

    vm.setSideQuestionPanelDraft("Keep draft across rekey")
    vm.toggleSideQuestionMode()
    vm.startVoiceRecording(for: try #require(vm.selectedEntry))
    await vm.stopAndSendVoiceRecording()
    #expect(await waitUntil { transcriber.calls.count == 1 })

    lister.setSessions([DaemonSessionInfo(activeSessionId: liveID, sessionId: durableID, hasLiveWorker: true)])
    await vm.refreshNow()
    #expect(vm.selectedKey == durableID)
    #expect(vm.sideQuestions.panelDraft == "Keep draft across rekey")

    gate.continuation.finish()
    await vm.awaitPendingVoiceTranscriptions()
    #expect(vm.voiceInputError == nil)
    #expect(sender.recordedSends().isEmpty)
    #expect(vm.sideQuestions.turns.map(\.question) == ["Side question across rekey."])
}


@Test @MainActor func failedVoiceDeliveryStaysRetryableAndRetryWakesTheNowOfflineRow() async throws {
    let dir = makeTempDir("pf-voice-delivery")
    defer { try? FileManager.default.removeItem(at: dir) }
    let key = "bot-alpha"
    let lister = FakeVoiceLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "live-alpha", sessionId: "fake-session-alpha", activity: "idle", hasLiveWorker: true
        ),
        DaemonSessionInfo(
            activeSessionId: "live-beta", sessionId: "fake-session-beta", activity: "idle", hasLiveWorker: true
        ),
    ])
    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .success("Send this transcript.")
    let sender = FakeVoiceSender(wokenSessionID: "woken-alpha")
    sender.failSends(with: .sendBusy)
    let vm = await makeVoiceViewModel(
        dir: dir, recorder: FakeVoiceRecorder(), transcriber: transcriber, sender: sender,
        withVoiceInput: true, attacher: EmptyTranscriptAttacher(), lister: lister
    )
    let alpha = try #require(vm.visibleEntries.first { $0.key == key })
    #expect(alpha.isOnline)
    vm.startVoiceRecording(for: alpha)
    await vm.stopAndSendVoiceRecording()
    await vm.awaitPendingVoiceTranscriptions()

    let failed = try #require(vm.voiceClipsByKey[key]?.first)
    #expect(failed.canRetryTranscription)
    #expect(failed.transcriptionError?.hasPrefix("Could not deliver transcript:") == true)
    #expect(vm.voiceInputError == failed.transcriptionError)
    #expect(failed.transcriptionDuration != nil)
    #expect(vm.voiceClipStore.clips(forKey: key).first?.transcriptionError == failed.transcriptionError)
    #expect(vm.voiceClipStore.clips(forKey: key).first?.transcriptionDuration == failed.transcriptionDuration)
    #expect(sender.recordedSends().isEmpty)

    // Retry must use the current row, not the live ID captured at record time.
    vm.select("bot-beta")
    lister.removeSession(activeSessionId: "live-alpha")
    await vm.refreshNow()
    #expect(vm.visibleEntries.first { $0.key == key }?.isOnline == false)
    sender.failSends(with: nil)
    vm.retryVoiceClip(failed.id, for: key)
    await vm.awaitPendingVoiceTranscriptions()

    #expect(sender.recordedOpens().count == 1)
    #expect(sender.recordedSends() == [.init(activeSessionId: "woken-alpha", message: "[agent-effort: balanced]\nSend this transcript.", mode: .steer)])
    #expect(vm.voiceClipsByKey[key]?.first?.canRetryTranscription == false)
    #expect(vm.voiceClipStore.clips(forKey: key).first?.transcriptionError == nil)
    #expect(vm.voiceInputError == nil)
}
