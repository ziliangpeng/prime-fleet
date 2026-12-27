/// Click-to-record voice input (issue #115): the testable protocols the
/// view model drives, their production implementations (an `AVAudioRecorder`
/// capture and an OpenAI-compatible `/audio/transcriptions` client), and the
/// state/error types the composer renders. Everything is main-actor
/// isolated: the state machine lives on the UI side and both clients are
/// called from it, so no non-Sendable AVFoundation object ever crosses an
/// isolation boundary.
import AVFoundation
import Dispatch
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

/// The voice input's state machine (issues #115, #127): the mic starts a
/// recording for one sidebar row (captured by `targetKey`), and Stop saves
/// a playable clip and returns to idle at once — transcription runs as
/// silent background work with no state of its own, so the input bar never
/// shows a "Transcribing…" placeholder.
public enum VoiceInputState: Equatable, Sendable {
    case idle
    case recording(targetKey: String, startedAt: Date)

    /// The key of the row the current recording belongs to, nil when idle.
    public var targetKey: String? {
        switch self {
        case .idle: return nil
        case let .recording(key, _): return key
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
    /// The daemon accepted the clip or batch, but the local index update failed.
    case acceptedBatchNotSaved
    /// The recording could not be saved into the clip store; `keptAt` is
    /// where the WAV was kept so it is never silently lost (issue #340).
    case clipNotSaved(reason: String, keptAt: URL)
    /// The recording was saved, but its transcript could not be saved.
    case transcriptNotSaved
    /// A local-only change to a clip's pending status could not be saved.
    case discardStatusNotSaved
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
        case .acceptedBatchNotSaved:
            return "Voice clips were sent, but their sent status could not be saved. "
                + "If they appear unsent or offer Retry after restarting, check the conversation before sending again."
        case .clipNotSaved(let reason, let keptAt):
            return "Could not save the voice clip: \(reason.trimmingCharacters(in: CharacterSet(charactersIn: "."))). "
                + "The recording was kept at \(keptAt.path)."
        case .transcriptNotSaved:
            return "Could not save the voice transcript. The recording was kept; use Retry to transcribe it again."
        case .discardStatusNotSaved:
            return "Could not save the change to the voice clip. Its status is unchanged."
        case .transcriptionFailed(let why):
            return "Transcription failed: \(why)"
        case .emptyTranscription:
            return "Nothing intelligible was transcribed from the clip."
        }
    }
}

/// `AVAudioRecorder`-backed recorder (issues #115, #163): captures 16 kHz
/// mono 32-bit float PCM into a temporary file (full dynamic range even at
/// very low microphone levels), and on stop converts it through
/// `VoiceAudioNormalizer` into a normalized 16 kHz / 16-bit mono linear-PCM
/// WAV — the format players and transcription endpoints expect. Main-actor
/// isolated because `AVAudioRecorder` and `AVAudioFile` are neither
/// thread-safe nor Sendable.
@MainActor
public final class AVFoundationVoiceRecorder: VoiceRecording {
    private var recorder: AVAudioRecorder?
    private var floatURL: URL?

    public init() {}

    public func startRecording() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("primefleet-voice-float-\(UUID().uuidString).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let recorder = try AVAudioRecorder(url: url, settings: settings)
        guard recorder.record() else {
            throw VoiceInputError.recordingFailed("AVAudioRecorder refused to start")
        }
        self.recorder = recorder
        floatURL = url
        return url
    }

    public func stopRecording() throws -> URL {
        guard let active = recorder, let captured = floatURL else {
            throw VoiceInputError.recordingFailed("no recording in progress")
        }
        active.stop()
        recorder = nil
        floatURL = nil
        // The raw float capture is temporary by definition: it is removed on
        // every path out of this method, success or failure.
        defer { try? FileManager.default.removeItem(at: captured) }
        let wav: Data
        do {
            let (samples, sampleRate) = try Self.readFloatSamples(from: captured)
            wav = VoiceAudioNormalizer.normalizeToPCM16WAV(samples: samples, sampleRate: sampleRate)
        } catch {
            throw VoiceInputError.recordingFailed(
                "could not convert the recording: \(error.localizedDescription)"
            )
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("primefleet-voice-\(UUID().uuidString).wav")
        do {
            try wav.write(to: url, options: .atomic)
        } catch {
            throw VoiceInputError.recordingFailed(
                "could not write the normalized WAV: \(error.localizedDescription)"
            )
        }
        return url
    }

    public func cancelRecording() {
        recorder?.stop()
        recorder?.deleteRecording()
        if let url = floatURL {
            // Belt and braces: deleteRecording() should already have removed
            // the partial file, but the recorder may have closed it first.
            try? FileManager.default.removeItem(at: url)
        }
        recorder = nil
        floatURL = nil
    }

    /// Reads a 32-bit float PCM WAV captured by `startRecording` into flat
    /// mono samples plus its sample rate (issue #163). Static and nonisolated
    /// so unit tests exercise the exact conversion path the recorder uses,
    /// without a microphone.
    nonisolated static func readFloatSamples(
        from url: URL
    ) throws -> (samples: [Float], sampleRate: Int) {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw VoiceInputError.recordingFailed(
                "could not open the captured audio: \(error.localizedDescription)"
            )
        }
        let format = file.processingFormat
        guard format.commonFormat == .pcmFormatFloat32, format.channelCount == 1 else {
            throw VoiceInputError.recordingFailed("unexpected capture format")
        }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(clamping: file.length)
        ) else {
            throw VoiceInputError.recordingFailed("could not allocate a read buffer")
        }
        do {
            try file.read(into: buffer)
        } catch {
            throw VoiceInputError.recordingFailed(
                "could not read the captured audio: \(error.localizedDescription)"
            )
        }
        guard let channel = buffer.floatChannelData?[0] else {
            throw VoiceInputError.recordingFailed("capture had no float channel data")
        }
        let samples = Array(
            UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
        )
        return (samples, Int(format.sampleRate))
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
        if let token = try await Self.resolveBearerToken(config) {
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
    /// neither is configured (endpoints that need no auth). The command
    /// branch is async and nonisolated (issue #320): the helper runs off
    /// the main actor, bounded by `commandLimit`; the environment-variable
    /// branch stays synchronous and quick.
    public nonisolated static func resolveBearerToken(
        _ config: VoiceInputConfig,
        commandLimit: DispatchTimeInterval = .seconds(10)
    ) async throws -> String? {
        if let command = config.apiKeyCommand, !command.isEmpty {
            return try await runCommand(command, commandLimit: commandLimit)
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

    /// Runs `command` and returns its trimmed stdout (issues #115, #320). A
    /// command without whitespace runs as the executable path directly;
    /// anything else runs via `/bin/sh -c`; stdin is `/dev/null` and the
    /// child inherits the parent environment. The child runs through
    /// `ChildProcessRunner` — async and nonisolated, so a slow helper never
    /// blocks the main actor — with stdout and stderr drained concurrently
    /// while it runs and completion bounded by `commandLimit` (default 10 s,
    /// matching `ChildProcessRunner`'s bound; SIGTERM, then
    /// SIGKILL after 1 s; combined output capped at 1 MB). Failures report
    /// only the exit status or the exceeded bound, never the command's
    /// output, so a leaking credential never reaches an error message.
    nonisolated static func runCommand(
        _ command: String,
        commandLimit: DispatchTimeInterval = .seconds(10)
    ) async throws -> String {
        let shell = command.contains(where: { $0.isWhitespace })
        let runnerCommand = ChildProcessRunner.Command(
            executable: shell ? "/bin/sh" : command,
            arguments: shell ? ["-c", command] : [],
            environment: ProcessInfo.processInfo.environment
        )
        let output: ChildProcessRunner.Output
        do {
            output = try ChildProcessRunner().run(runnerCommand, limit: commandLimit)
        } catch ChildProcessRunner.Failure.timedOut {
            throw VoiceInputError.transcriptionFailed(
                "API key command timed out after 10 seconds"
            )
        } catch ChildProcessRunner.Failure.outputLimit {
            throw VoiceInputError.transcriptionFailed(
                "API key command produced more than 1 MB of output"
            )
        } catch ChildProcessRunner.Failure.system(let code) {
            throw VoiceInputError.transcriptionFailed(
                "could not run the API key command (system error \(code))"
            )
        } catch {
            throw VoiceInputError.transcriptionFailed(
                "could not run the API key command: \(error.localizedDescription)"
            )
        }
        guard output.status == 0 else {
            // The runner reports the raw waitpid status; decode it (Darwin
            // encodes a normal exit in bits 8…15 and a fatal signal in the
            // low seven bits) so the message carries the exit status or the
            // signal — never the command's output.
            let detail = (output.status & 0x7f) == 0
                ? "exited with status \((output.status >> 8) & 0xff)"
                : "was terminated by signal \(output.status & 0x7f)"
            throw VoiceInputError.transcriptionFailed("API key command \(detail)")
        }
        let text = String(data: output.stdout, encoding: .utf8) ?? ""
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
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
