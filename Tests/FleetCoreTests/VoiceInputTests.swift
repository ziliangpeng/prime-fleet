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
private final class FakeVoiceRecorder: VoiceRecording {
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var cancelCount = 0
    var startError: Error?
    var stopError: Error?
    private(set) var recordedFiles: [URL] = []

    func startRecording() throws -> URL {
        startCount += 1
        if let startError { throw startError }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pf-voice-fake-\(UUID().uuidString).wav")
        try Data("fake audio".utf8).write(to: url)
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
private final class FakeVoiceTranscriber: VoiceTranscribing {
    struct Call: Equatable, Sendable {
        let audioPath: String
        let model: String
        let prompt: String?
    }

    private(set) var calls: [Call] = []
    var result: Result<String, Error> = .success("")

    func transcribe(audioURL: URL, config: VoiceInputConfig) async throws -> String {
        calls.append(Call(audioPath: audioURL.path, model: config.model, prompt: config.prompt))
        return try result.get()
    }
}

private final class FakeVoiceLister: SessionLister, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [DaemonSessionInfo]

    init(sessions: [DaemonSessionInfo] = []) {
        self.sessions = sessions
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        lock.withLock { sessions }
    }
}

/// The voice tests never attach; any attach attempt is a bug in the flow.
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

private final class FakeVoiceSender: SessionSender, @unchecked Sendable {
    struct SendCall: Equatable, Sendable {
        let activeSessionId: String
        let message: String
        let mode: SendMode
    }

    private let lock = NSLock()
    private var sendCalls: [SendCall] = []

    func recordedSends() -> [SendCall] {
        lock.withLock { sendCalls }
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        lock.withLock {
            sendCalls.append(SendCall(activeSessionId: activeSessionId, message: message, mode: mode))
        }
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        throw DaemonClient.ClientError.daemonRefusal("open", "unexpected in voice tests")
    }
}

/// Builds a view model whose roster has two online bots (`bot-alpha` on
/// `live-alpha`, `bot-beta` on `live-beta`) and, when `withVoiceInput` is
/// true, a state file with a `voiceInput` config (issue #115).
@MainActor
private func makeVoiceViewModel(
    dir: URL,
    recorder: FakeVoiceRecorder,
    transcriber: FakeVoiceTranscriber,
    sender: FakeVoiceSender,
    withVoiceInput: Bool
) async -> FleetViewModel {
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "fake-session-beta", "status": "active"}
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
    let lister = FakeVoiceLister(sessions: [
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
        attacher: UnusedAttacher(),
        sender: sender,
        voiceRecorder: recorder,
        voiceTranscriber: transcriber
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

@Test func bearerTokenPrefersCommandStdoutTrimmed() throws {
    // A command with whitespace runs via /bin/sh -c.
    let config = VoiceInputConfig(
        endpointURL: "https://api.example.com/v1/audio/transcriptions",
        model: "whisper-1",
        apiKeyCommand: "/bin/echo   fake-token-123  "
    )
    #expect(try OpenAIVoiceTranscriber.resolveBearerToken(config) == "fake-token-123")
}

@Test func bearerTokenRunsASpacelessCommandDirectly() throws {
    let dir = makeTempDir()
    let script = dir.appendingPathComponent("printtoken").path
    try "#!/bin/sh\necho direct-token\n".write(toFile: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
    let config = VoiceInputConfig(
        endpointURL: "https://api.example.com/v1/audio/transcriptions",
        model: "whisper-1",
        apiKeyCommand: script
    )
    #expect(try OpenAIVoiceTranscriber.resolveBearerToken(config) == "direct-token")
}

@Test func bearerTokenFromEnvVarAndFailingCommandThrows() throws {
    setenv("PF_FAKE_VOICE_KEY", "env-token", 1)
    defer { unsetenv("PF_FAKE_VOICE_KEY") }
    let base = VoiceInputConfig(
        endpointURL: "https://api.example.com/v1/audio/transcriptions",
        model: "whisper-1"
    )
    #expect(try OpenAIVoiceTranscriber.resolveBearerToken(
        VoiceInputConfig(
            endpointURL: base.endpointURL,
            model: base.model,
            apiKeyEnvVar: "PF_FAKE_VOICE_KEY"
        )
    ) == "env-token")
    // A command wins over the environment variable.
    #expect(try OpenAIVoiceTranscriber.resolveBearerToken(
        VoiceInputConfig(
            endpointURL: base.endpointURL,
            model: base.model,
            apiKeyCommand: "/bin/echo command-token",
            apiKeyEnvVar: "PF_FAKE_VOICE_KEY"
        )
    ) == "command-token")
    // A failing command surfaces an error instead of a token.
    #expect(throws: VoiceInputError.self) {
        try OpenAIVoiceTranscriber.resolveBearerToken(
            VoiceInputConfig(
                endpointURL: base.endpointURL,
                model: base.model,
                apiKeyCommand: "/bin/false"
            )
        )
    }
    // Neither configured: no auth header.
    #expect(try OpenAIVoiceTranscriber.resolveBearerToken(base) == nil)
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
        withVoiceInput: true
    )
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
    #expect(vm.voiceInputState == .idle)
    #expect(recorder.stopCount == 1)
    #expect(transcriber.calls.count == 1)
    #expect(transcriber.calls[0].model == "whisper-1")
    #expect(transcriber.calls[0].prompt == nil)
    #expect(sender.recordedSends() == [
        FakeVoiceSender.SendCall(
            activeSessionId: "live-alpha",
            message: "Hello from voice.",
            mode: .steer
        )
    ])
    // Both drafts survive; the transcript did not clobber either composer.
    #expect(vm.draft(for: "bot-alpha") == "Unsent draft text")
    #expect(vm.draft(for: "bot-beta") == "Beta draft")
    #expect(vm.voiceInputError == nil)
    // The send recorded the row's lastSentAt like a typed send would.
    #expect(vm.state.lastSentAt["bot-alpha"] != nil)
    // The temporary WAV was deleted.
    #expect(recorder.recordedFiles.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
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
        withVoiceInput: true
    )
    vm.startVoiceRecording(for: vm.visibleEntries[0])

    await vm.stopAndSendVoiceRecording()
    #expect(vm.voiceInputState == .idle)
    #expect(transcriber.calls.count == 1)
    #expect(sender.recordedSends().isEmpty)
    #expect(vm.voiceInputError != nil)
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
        withVoiceInput: true
    )
    vm.startVoiceRecording(for: vm.visibleEntries[0])

    await vm.stopAndSendVoiceRecording()
    #expect(vm.voiceInputState == .idle)
    #expect(transcriber.calls.count == 1)
    #expect(sender.recordedSends().isEmpty)
    #expect(vm.voiceInputError == "Transcription failed: HTTP 500")

    // The state machine recovers cleanly: a new recording can start.
    transcriber.result = .success("Second try works")
    vm.startVoiceRecording(for: vm.visibleEntries[0])
    #expect(vm.voiceInputState != .idle)
    #expect(vm.voiceInputError == nil)
    await vm.stopAndSendVoiceRecording()
    #expect(sender.recordedSends().map(\.message) == ["Second try works"])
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
