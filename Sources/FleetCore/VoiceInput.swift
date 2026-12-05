/// Click-to-record voice input (issue #115): the testable protocols the
/// view model drives, their production implementations (an `AVAudioRecorder`
/// capture and an OpenAI-compatible `/audio/transcriptions` client), and the
/// state/error types the composer renders. Everything is main-actor
/// isolated: the state machine lives on the UI side and both clients are
/// called from it, so no non-Sendable AVFoundation object ever crosses an
/// isolation boundary.
import AVFoundation
import Foundation

/// Microphone capture (issue #115): start a recording into a fresh temporary
/// WAV file, stop it and get the file, or cancel and discard it.
@MainActor
public protocol VoiceRecording {
    /// Starts recording to a new temporary file and returns its URL.
    func startRecording() throws -> URL
    /// Stops the current recording and returns the completed file's URL.
    func stopRecording() throws -> URL
    /// Stops and deletes the current recording; never throws.
    func cancelRecording()
}

/// Speech-to-text against a user-configured endpoint (issue #115).
@MainActor
public protocol VoiceTranscribing {
    func transcribe(audioURL: URL, config: VoiceInputConfig) async throws -> String
}

/// The voice input's state machine (issue #115): the mic starts a recording
/// for one sidebar row (captured by `targetKey`), Stop transcribes it, and
/// the transcript auto-sends to that same row even if the user switched
/// rows while speaking.
public enum VoiceInputState: Equatable, Sendable {
    case idle
    case recording(targetKey: String, startedAt: Date)
    case transcribing(targetKey: String)

    /// The key of the row the current recording/transcription belongs to,
    /// nil when idle.
    public var targetKey: String? {
        switch self {
        case .idle: return nil
        case let .recording(key, _): return key
        case let .transcribing(key): return key
        }
    }
}

/// Voice input failures surfaced inline under the composer (issue #115).
public enum VoiceInputError: LocalizedError, Equatable {
    /// `state.voiceInput` is nil — the user must configure it first.
    case notConfigured
    /// A recording or transcription is already in flight.
    case alreadyActive
    /// The recorder failed to start or stop (mic permission, disk).
    case recordingFailed(String)
    /// The row the recording targeted no longer exists.
    case targetMissing
    /// The row was mid-send or mid-wake when the transcript was ready.
    case sendBusy
    /// The endpoint errored, returned a bad status, or an unparseable body.
    case transcriptionFailed(String)
    /// The endpoint transcribed the clip to blank text.
    case emptyTranscription

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return
                "Voice input is not configured. Add a \"voiceInput\" object "
                + "with \"endpointURL\" and \"model\" to the state file."
        case .alreadyActive:
            return "A voice recording is already in progress."
        case .recordingFailed(let why):
            return "Recording failed: \(why)"
        case .targetMissing:
            return "The row this recording was made for is gone."
        case .sendBusy:
            return "The row was busy sending or waking — the transcript was not delivered."
        case .transcriptionFailed(let why):
            return "Transcription failed: \(why)"
        case .emptyTranscription:
            return "Nothing intelligible was transcribed from the clip."
        }
    }
}

/// `AVAudioRecorder`-backed recorder (issue #115): 16 kHz mono 16-bit
/// linear-PCM WAV into the system temporary directory. Main-actor isolated
/// because `AVAudioRecorder` is neither thread-safe nor Sendable.
@MainActor
public final class AVFoundationVoiceRecorder: VoiceRecording {
    private var recorder: AVAudioRecorder?
    private var fileURL: URL?

    public init() {}

    public func startRecording() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("primefleet-voice-\(UUID().uuidString).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let recorder = try AVAudioRecorder(url: url, settings: settings)
        guard recorder.record() else {
            throw VoiceInputError.recordingFailed("AVAudioRecorder refused to start")
        }
        self.recorder = recorder
        fileURL = url
        return url
    }

    public func stopRecording() throws -> URL {
        guard let active = recorder, let url = fileURL else {
            throw VoiceInputError.recordingFailed("no recording in progress")
        }
        active.stop()
        recorder = nil
        fileURL = nil
        return url
    }

    public func cancelRecording() {
        recorder?.stop()
        recorder?.deleteRecording()
        if let url = fileURL {
            // Belt and braces: deleteRecording() should already have removed
            // the partial file, but the recorder may have closed it first.
            try? FileManager.default.removeItem(at: url)
        }
        recorder = nil
        fileURL = nil
    }
}

/// Transcription against an OpenAI-compatible `/audio/transcriptions`
/// endpoint (issue #115): a multipart/form-data POST with `model`, the WAV
/// `file` and an optional `prompt`; Bearer auth from `apiKeyCommand` (its
/// trimmed stdout) or `apiKeyEnvVar`; the JSON `{"text": …}` reply is the
/// transcript. Multipart building, response parsing and token resolution
/// are static helpers so tests exercise them without any network.
@MainActor
public final class OpenAIVoiceTranscriber: VoiceTranscribing {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func transcribe(audioURL: URL, config: VoiceInputConfig) async throws -> String {
        let audioData: Data
        do {
            audioData = try Data(contentsOf: audioURL)
        } catch {
            throw VoiceInputError.transcriptionFailed(
                "could not read the recorded audio: \(error.localizedDescription)"
            )
        }
        guard let url = URL(string: config.endpointURL) else {
            throw VoiceInputError.transcriptionFailed(
                "invalid endpoint URL \"\(config.endpointURL)\""
            )
        }
        let boundary = "primefleet-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(
            "multipart/form-data; boundary=\(boundary)",
            forHTTPHeaderField: "Content-Type"
        )
        if let token = try Self.resolveBearerToken(config) {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = Self.buildMultipartBody(
            boundary: boundary,
            model: config.model,
            audioData: audioData,
            fileName: audioURL.lastPathComponent,
            prompt: config.prompt
        )

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw VoiceInputError.transcriptionFailed(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw VoiceInputError.transcriptionFailed("not an HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw VoiceInputError.transcriptionFailed("HTTP \(http.statusCode)")
        }
        return try Self.parseResponse(data)
    }

    /// Resolves the Bearer token (issue #115): `apiKeyCommand` wins — its
    /// trimmed stdout — else `apiKeyEnvVar` from the environment. Nil when
    /// neither is configured (endpoints that need no auth).
    public nonisolated static func resolveBearerToken(_ config: VoiceInputConfig) throws -> String? {
        if let command = config.apiKeyCommand, !command.isEmpty {
            return try runCommand(command)
        }
        if let name = config.apiKeyEnvVar,
            !name.isEmpty,
            let value = ProcessInfo.processInfo.environment[name],
            !value.isEmpty
        {
            return value
        }
        return nil
    }

    /// Runs `command` and returns its trimmed stdout. A command without
    /// whitespace runs as the executable path directly; anything else runs
    /// via `/bin/sh -c`. Throws on a nonzero exit or an unrunnable command.
    nonisolated static func runCommand(_ command: String) throws -> String {
        let process = Process()
        if command.contains(where: { $0.isWhitespace }) {
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
        } else {
            process.executableURL = URL(fileURLWithPath: command)
        }
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            throw VoiceInputError.transcriptionFailed(
                "could not run the API key command: \(error.localizedDescription)"
            )
        }
        process.waitUntilExit()
        let output = String(
            data: stdout.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? ""
        guard process.terminationStatus == 0 else {
            throw VoiceInputError.transcriptionFailed(
                "API key command exited with status \(process.terminationStatus)"
            )
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Builds the multipart/form-data body (issue #115): a `model` field,
    /// the WAV `file` field, and an optional `prompt` field, framed by
    /// `boundary`. Static and pure so tests verify it without a network.
    public nonisolated static func buildMultipartBody(
        boundary: String,
        model: String,
        audioData: Data,
        fileName: String,
        prompt: String?
    ) -> Data {
        var body = Data()
        func append(_ string: String) {
            body.append(Data(string.utf8))
        }
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"model\"\r\n\r\n")
        append(model)
        append("\r\n")
        if let prompt, !prompt.isEmpty {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"prompt\"\r\n\r\n")
            append(prompt)
            append("\r\n")
        }
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n")
        append("Content-Type: audio/wav\r\n\r\n")
        body.append(audioData)
        append("\r\n--\(boundary)--\r\n")
        return body
    }

    /// Parses the endpoint's JSON `{"text": "…"}` reply (issue #115); a
    /// missing `text` decodes as an empty transcript (the view model turns
    /// that into the empty-transcription error).
    public nonisolated static func parseResponse(_ data: Data) throws -> String {
        struct TranscriptionReply: Decodable {
            let text: String?
        }
        let reply: TranscriptionReply
        do {
            reply = try JSONDecoder().decode(TranscriptionReply.self, from: data)
        } catch {
            throw VoiceInputError.transcriptionFailed("unexpected response body")
        }
        return reply.text ?? ""
    }
}
