/// Voice clip persistence (issue #127): recorded voice messages live as
/// `.wav` files under `<baseDirectory>/voice-clips/` next to `state.json`,
/// with lightweight metadata per clip in `voice-clips/index.json`. A pure
/// Swift WAV reader derives each clip's duration and normalized waveform
/// bars, and a pruning cap bounds retained history without removing unsent
/// drafts. The base directory is injectable so tests use a temp directory and
/// never touch real application support.
///
/// An `index.json` that fails to decode (issue #340) is backed up byte-exact
/// beside itself before a fresh index replaces it, so old clips stay
/// recoverable while new recordings still save. Reads then continue on a
/// fresh index; the accepted-batch persistence (`markClipsSent`) keeps
/// failing on an unreadable index so accepted clips stay sent in memory for
/// the rest of the running app.
import CryptoKit
import Foundation

/// Pure 16-bit PCM WAV analysis (issue #127): the duration and normalized
/// waveform bars of a recorded clip, computed from the file bytes with no
/// external dependency. Missing, short or malformed data degrades to a zero
/// duration and flat minimum bars instead of throwing, so a clip is always
/// playable-or-visible, never a dead end.
public enum WAVAudio {
    /// One analysis result: the clip's duration in seconds and its
    /// normalized waveform bars (one peak per bar, `barCount` long).
    public struct Analysis: Equatable, Sendable {
        public let duration: TimeInterval
        public let waveform: [Float]

        init(duration: TimeInterval, waveform: [Float]) {
            self.duration = duration
            self.waveform = waveform
        }
    }

    /// The smallest rendered bar (issue #127): fully normalized peaks still
    /// show as a visible bar, never a zero-height sliver.
    public static let minimumBar: Float = 0.08

    /// Analyzes a 16-bit PCM WAV: walks the RIFF chunks for `fmt ` and
    /// `data`, computes the duration from the frame count, and reduces the
    /// samples to `barCount` peak buckets, each normalized against the
    /// loudest bucket and clamped to `minimumBar…1`.
    public static func analyze(_ data: Data, barCount: Int) -> Analysis {
        let bars = max(1, barCount)
        let flat = Analysis(
            duration: 0,
            waveform: Array(repeating: WAVAudio.minimumBar, count: bars)
        )
        guard data.count >= 12 else { return flat }
        let bytes = [UInt8](data)
        guard String(bytes: bytes[0..<4], encoding: .ascii) == "RIFF",
            String(bytes: bytes[8..<12], encoding: .ascii) == "WAVE"
        else { return flat }

        var sampleRate = 0.0
        var channels = 0
        var dataStart: Int?
        var dataLength = 0

        var offset = 12
        while offset + 8 <= bytes.count {
            let chunkID = String(bytes: bytes[offset..<offset + 4], encoding: .ascii) ?? ""
            let size = Int(readLE32(bytes, offset + 4))
            let bodyStart = offset + 8
            let bodyEnd = min(bodyStart + size, bytes.count)
            if chunkID == "fmt " {
                guard bodyEnd - bodyStart >= 16 else { return flat }
                let format = Int(readLE16(bytes, bodyStart))
                channels = Int(readLE16(bytes, bodyStart + 2))
                sampleRate = Double(readLE32(bytes, bodyStart + 4))
                let bitsPerSample = Int(readLE16(bytes, bodyStart + 14))
                // Only uncompressed 16-bit PCM is analyzed; anything else
                // (or a truncated fmt chunk) degrades to the flat result.
                guard format == 1 || format == 0xFFFE,
                    bitsPerSample == 16, channels > 0, sampleRate > 0
                else { return flat }
            } else if chunkID == "data" {
                dataStart = bodyStart
                dataLength = bodyEnd - bodyStart
            }
            // Chunks are word-aligned: an odd size carries one pad byte.
            offset = bodyStart + size + (size % 2)
        }

        guard let start = dataStart, dataLength > 0, channels > 0, sampleRate > 0 else {
            return flat
        }
        let bytesPerFrame = channels * 2
        let frameCount = dataLength / bytesPerFrame
        let duration = Double(frameCount) / sampleRate

        var peaks = [Float](repeating: 0, count: bars)
        let samplesPerBar = max(1, frameCount / bars)
        var sampleIndex = 0
        var cursor = start
        let dataEnd = start + dataLength
        while cursor + 1 < dataEnd {
            let raw = Int16(bitPattern: UInt16(bytes[cursor]) | (UInt16(bytes[cursor + 1]) << 8))
            let bucket = min(bars - 1, sampleIndex / samplesPerBar)
            let magnitude = abs(Float(raw)) / 32768.0
            if magnitude > peaks[bucket] {
                peaks[bucket] = magnitude
            }
            cursor += 2
            sampleIndex += 1
        }

        guard let maxPeak = peaks.max(), maxPeak > 0 else {
            return Analysis(
                duration: duration,
                waveform: Array(repeating: WAVAudio.minimumBar, count: bars)
            )
        }
        let waveform = peaks.map { peak in
            min(1, max(WAVAudio.minimumBar, peak / maxPeak))
        }
        return Analysis(duration: duration, waveform: waveform)
    }

    private static func readLE16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readLE32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}

/// Chronological merge of one row's voice clips into its projected
/// transcript items (issue #127): each clip is placed before the first
/// transcript item whose timestamp is at or after the clip's, or at the end
/// when none follows. Items without a timestamp do not stop the search, so
/// a clip lands after them and before the next timestamped item — the
/// transcript's own user message (delivered after the clip was recorded)
/// therefore follows its clip.
public enum VoiceClipMerge {
    private static let legacyClipGrace: TimeInterval = 60

    public static func items(clips: [VoiceClipItem], into base: [ConversationItem]) -> [ConversationItem] {
        guard !clips.isEmpty else { return base }
        // Older indexes lack a session id. Keep first-message recordings
        // just before the transcript starts, but hide earlier legacy clips.
        let cutoff = base.lazy.compactMap(\.timestamp).min()?.addingTimeInterval(-legacyClipGrace)
        let eligible = cutoff.map { cutoff in
            clips.filter { $0.sessionId != nil || $0.isTranscribing || $0.timestamp >= cutoff }
        } ?? clips
        // Stable sort: clips recorded in one batch keep their order.
        var pending = eligible.sorted { $0.timestamp < $1.timestamp }
        var merged: [ConversationItem] = []
        merged.reserveCapacity(base.count + pending.count)
        for item in base {
            if let itemTimestamp = item.timestamp {
                while let next = pending.first, next.timestamp <= itemTimestamp {
                    merged.append(.voiceClip(next))
                    pending.removeFirst()
                }
            }
            merged.append(item)
        }
        merged.append(contentsOf: pending.map(ConversationItem.voiceClip))
        return merged
    }
}

/// The compact duration format shared by every skin's voice clip bubble
/// (issue #160): one decimal under a minute (`8.4s`), whole minutes and
/// seconds at or above (`1m 12s`). Both the clip length/playback position
/// and the transcription duration use it, so the two durations on one
/// bubble always match. Values within a rounding step of a minute (59.95s
/// or more) take the minutes form, so the label never reads `60.0s`.
public enum VoiceClipDurationFormat {
    /// Formats a duration in seconds: `4.1s` under a minute, `1m 12s` at or
    /// above. Negative values clamp to `0.0s`.
    public static func format(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds)
        if clamped < 59.95 {
            return String(format: "%.1fs", clamped)
        }
        let total = Int(clamped.rounded())
        return "\(total / 60)m \(total % 60)s"
    }
}

/// Local persistence of recorded voice clips (issue #127). A value type on
/// purpose: every call reads or writes `voice-clips/index.json` outright,
/// so the store has no shared mutable state and is trivially `Sendable`.
public struct VoiceClipStore: Sendable {
    /// The outcome of backing up an unreadable `index.json` (issue #340,
    /// mirroring `StateStore.CorruptStateRecovery` from #348): a successful
    /// backup of the exact corrupt bytes, or a failure that blocks further
    /// index writes. Reported on every load while the corrupt file is in
    /// place; the caller owns presentation and deduplication.
    public enum CorruptIndexRecovery: Equatable, Sendable {
        case backedUp(URL)
        case backupFailed(URL)
    }

    /// The directory holding `state.json` (issue #127), when the store was
    /// built from a base directory; `nil` for a store handed the clips
    /// directory outright (issue #169).
    public let baseDirectory: URL?
    /// The directory holding the `.wav` files and `index.json`: either the
    /// base directory's `voice-clips` subdirectory (issue #127) or a
    /// directory given outright (issue #169).
    public let clipsDirectory: URL
    /// The history cap across all rows, applied when saving a recording.
    /// Unsent drafts and in-progress recordings are never evicted.
    public let maxClips: Int
    /// Reports corrupt-index backups (issue #340); default no-op, so
    /// existing callers keep working unchanged until the view model wires
    /// its own reporting in.
    private let onCorruptIndex: @Sendable (CorruptIndexRecovery) -> Void

    /// Default retention cap (issue #127).
    public static let defaultMaxClips = 200
    /// Waveform bars extracted per clip (issue #127).
    public static let waveformBarCount = 24

    public init(
        baseDirectory: URL? = nil,
        maxClips: Int = VoiceClipStore.defaultMaxClips,
        onCorruptIndex: @escaping @Sendable (CorruptIndexRecovery) -> Void = { _ in }
    ) {
        let base = baseDirectory ?? VoiceClipStore.defaultBaseDirectory()
        self.baseDirectory = base
        self.clipsDirectory = base.appendingPathComponent("voice-clips", isDirectory: true)
        self.maxClips = max(1, maxClips)
        self.onCorruptIndex = onCorruptIndex
    }

    /// Builds the store around an explicit clips directory (issue #169),
    /// e.g. one resolved from `state.voiceClipsDirectory` via
    /// `resolveClipsDirectory(configuredPath:fallbackBaseDirectory:)`.
    public init(
        clipsDirectory: URL,
        maxClips: Int = VoiceClipStore.defaultMaxClips,
        onCorruptIndex: @escaping @Sendable (CorruptIndexRecovery) -> Void = { _ in }
    ) {
        self.baseDirectory = nil
        self.clipsDirectory = clipsDirectory
        self.maxClips = max(1, maxClips)
        self.onCorruptIndex = onCorruptIndex
    }

    /// The directory holding `state.json` (issue #127): the clip store
    /// defaults to the same application support directory, so clips live
    /// next to the app state and follow the same `PRIME_FLEET_STATE`
    /// override.
    public static func defaultBaseDirectory() -> URL {
        StateStore.defaultURL().deletingLastPathComponent()
    }

    /// Resolves the configured clips directory (issue #169): a missing,
    /// empty or whitespace-only path falls back to
    /// `<fallbackBaseDirectory>/voice-clips` (issue #127's default); a path
    /// with a leading `~` or `~/` expands against the current user's home
    /// directory; any other path is used as given.
    public static func resolveClipsDirectory(
        configuredPath: String?,
        fallbackBaseDirectory: URL
    ) -> URL {
        let trimmed = (configuredPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return fallbackBaseDirectory.appendingPathComponent("voice-clips", isDirectory: true)
        }
        if trimmed.hasPrefix("~") {
            return URL(
                fileURLWithPath: (trimmed as NSString).expandingTildeInPath,
                isDirectory: true
            )
        }
        return URL(fileURLWithPath: trimmed, isDirectory: true)
    }

    private var indexURL: URL {
        clipsDirectory.appendingPathComponent("index.json")
    }

    // MARK: - Stored metadata

    /// One clip's persisted metadata; the audio file is `<id>.wav` inside
    /// the clips directory, so the index never stores absolute paths.
    struct StoredClip: Codable, Equatable, Sendable {
        let id: String
        var targetKey: String
        var sessionId: String?
        let timestamp: Date
        let duration: TimeInterval
        let waveform: [Float]
        var transcriptionDuration: TimeInterval?
        var transcriptionError: String? = nil
        var transcript: String? = nil
        var deliveryState: VoiceClipDeliveryState? = nil
    }

    private struct IndexFile: Codable, Sendable {
        var version = 1
        var clips: [StoredClip] = []
    }

    // MARK: - Reading

    /// The clips for this session, oldest first. Legacy clips (or queries
    /// without a session id) match on the original sidebar key.
    public func clips(forKey targetKey: String, sessionId: String? = nil) -> [VoiceClipItem] {
        guard let index = try? loadIndex() else { return [] }
        return index.clips
            .filter { clip in
                if let sessionId, !sessionId.isEmpty, let owner = clip.sessionId, !owner.isEmpty {
                    return owner == sessionId
                }
                return clip.targetKey == targetKey
            }
            .sorted { $0.timestamp < $1.timestamp }
            .map(item)
    }

    /// Rebuilds the clip item from its stored metadata; the audio file is
    /// derived from the fixed `voice-clips/<id>.wav` layout, so the index
    /// never stores absolute paths (the store can move with the app).
    private func item(_ stored: StoredClip) -> VoiceClipItem {
        VoiceClipItem(
            id: stored.id,
            audioURL: clipsFileURL(id: stored.id),
            duration: stored.duration,
            waveform: stored.waveform,
            timestamp: stored.timestamp,
            sessionId: stored.sessionId.flatMap { $0.isEmpty ? nil : $0 },
            transcriptionDuration: stored.transcriptionDuration,
            transcriptionError: stored.transcriptionError,
            transcript: stored.transcript,
            deliveryState: stored.deliveryState ?? .autoSend
        )
    }

    private func clipsFileURL(id: String) -> URL {
        clipsDirectory.appendingPathComponent("\(id).wav")
    }

    // MARK: - Writing

    /// Persists one recorded clip (issue #127): writes the WAV bytes to
    /// `voice-clips/<id>.wav`, derives duration and waveform bars, records
    /// the metadata, prunes past the cap, and returns the clip item. The
    /// audio bytes are saved verbatim — an unparseable file still yields a
    /// clip with a zero duration and flat bars rather than an error.
    @discardableResult
    public func save(
        wavData: Data,
        targetKey: String,
        sessionId: String? = nil,
        timestamp: Date,
        deliveryState: VoiceClipDeliveryState = .autoSend
    ) throws -> VoiceClipItem {
        try saveRecording(
            wavData: wavData, targetKey: targetKey, sessionId: sessionId, timestamp: timestamp,
            deliveryState: deliveryState, protecting: []
        ).clip
    }

    /// Returns the IDs removed from the committed index so cached rows can drop them too.
    func saveRecording(
        wavData: Data, targetKey: String, sessionId: String?, timestamp: Date,
        deliveryState: VoiceClipDeliveryState, protecting activeClipIDs: Set<String>
    ) throws -> (clip: VoiceClipItem, evictedClipIDs: Set<String>) {
        // Normalize to whole milliseconds (issue #446): the index encodes
        // millisecond fractions, and `now()` can carry sub-millisecond
        // digits. The fractional formatter rounds to the nearest
        // millisecond (.6004 stays .600; .9996 rolls into the next
        // second), so the stored value is exactly what a reload decodes
        // and memory and disk stay in agreement — a clip recorded at
        // .6004 cannot still jump above a transcript item at .600 after a
        // reload (the merge compares exactly with `<=`).
        let timestamp = RosterDates.parse(RosterDates.format(timestamp)) ?? timestamp
        var index = try loadIndex()
        let id = UUID().uuidString
        try FileManager.default.createDirectory(at: clipsDirectory, withIntermediateDirectories: true)
        let fileURL = clipsFileURL(id: id)
        try wavData.write(to: fileURL, options: .atomic)

        let analysis = WAVAudio.analyze(wavData, barCount: VoiceClipStore.waveformBarCount)
        let stored = StoredClip(
            id: id,
            targetKey: targetKey,
            sessionId: sessionId.flatMap { $0.isEmpty ? nil : $0 },
            timestamp: timestamp,
            duration: analysis.duration,
            waveform: analysis.waveform,
            transcriptionDuration: nil,
            deliveryState: deliveryState == .autoSend ? nil : deliveryState
        )
        index.clips.append(stored)
        let evicted = prune(&index, protecting: activeClipIDs.union([id]))
        do {
            try saveIndex(index)
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            throw error
        }
        for id in evicted {
            try? FileManager.default.removeItem(at: clipsFileURL(id: id))
        }
        return (item(stored), evicted)
    }

    /// Replace the temporary identity of a confirmed provisional Sessions row.
    func rekeyProvisionalSession(from oldID: String, to newID: String) throws {
        var index = try loadIndex()
        var changed = false
        for i in index.clips.indices where index.clips[i].targetKey == oldID {
            if let owner = index.clips[i].sessionId, owner != oldID { continue }
            index.clips[i].sessionId = newID
            index.clips[i].targetKey = newID
            changed = true
        }
        if changed { try saveIndex(index) }
    }

    /// Marks a delivered clip as sent and saves its elapsed transcription time
    /// so the caption survives restarts. Returns false if the clip is missing
    /// from the index or the index could not be loaded or saved.
    public func updateTranscriptionDuration(clipID: String, duration: TimeInterval) -> Bool {
        updateClip(clipID: clipID) {
            $0.transcriptionDuration = duration
            $0.transcriptionError = nil
            $0.deliveryState = .sent
        }
    }

    /// Persists a transcribed multi-clip draft in the `unsent` state so its
    /// transcript survives session switches and restarts until explicitly sent.
    @discardableResult
    public func updateUnsentTranscript(
        clipID: String, transcript: String, duration: TimeInterval
    ) -> Bool {
        updateClip(clipID: clipID) {
            $0.transcript = transcript
            $0.transcriptionDuration = duration
            $0.transcriptionError = nil
            $0.deliveryState = .unsent
        }
    }

    /// Changes pending membership without touching the recording or pruning history.
    func setDiscarded(_ discarded: Bool, clipID: String) -> Bool {
        let from: VoiceClipDeliveryState = discarded ? .unsent : .discarded
        let to: VoiceClipDeliveryState = discarded ? .discarded : .unsent
        guard var index = try? loadIndex(), let position = index.clips.firstIndex(where: { $0.id == clipID }),
            index.clips[position].deliveryState == from
        else { return false }
        index.clips[position].deliveryState = to
        do {
            try saveIndex(index)
            return true
        } catch {
            return false
        }
    }

    /// Marks the still-indexed accepted clips as sent in one atomic index write.
    /// Missing IDs need no update. Only an index load or save failure returns false.
    @discardableResult
    public func markClipsSent(clipIDs: Set<String>) -> Bool {
        guard !clipIDs.isEmpty else { return true }
        do {
            // Neither a missing nor a corrupt index is proof that individual
            // accepted IDs are gone: the update fails (issue #360), the
            // accepted IDs stay sent in memory for the rest of the running
            // app. A corrupt index is still backed up first, so
            // the recovery copy exists before any later save replaces it.
            var index = try loadIndex(allowFresh: false)
            var foundClip = false
            for i in index.clips.indices where clipIDs.contains(index.clips[i].id) {
                index.clips[i].deliveryState = .sent
                index.clips[i].transcriptionError = nil
                foundClip = true
            }
            if foundClip { try saveIndex(index) }
            return true
        } catch {
            return false
        }
    }

    /// Stores a failed attempt, including the elapsed transcription time
    /// when only delivery failed. A failure before delivery preserves any
    /// duration from an earlier attempt.
    @discardableResult
    public func updateTranscriptionError(
        clipID: String, error: String, duration: TimeInterval? = nil
    ) -> Bool {
        updateClip(clipID: clipID) {
            $0.transcriptionError = error
            if let duration { $0.transcriptionDuration = duration }
        }
    }

    private func updateClip(clipID: String, mutate: (inout StoredClip) -> Void) -> Bool {
        guard var index = try? loadIndex(), let position = index.clips.firstIndex(where: { $0.id == clipID }) else {
            return false
        }
        mutate(&index.clips[position])
        do {
            try saveIndex(index)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Index file

    /// Loads the index (issue #340). `allowFresh` covers both a missing file
    /// and an undecodable one: with it, the store continues on a fresh empty
    /// index (old clips hidden until a repaired `index.json` is in place);
    /// without it, both cases throw. A decode failure is first backed up
    /// byte-exact beside the index, so the corrupt file is never replaced by
    /// a later save before its recovery copy exists. Other read errors
    /// (permissions and the like) propagate untouched, with no backup and no
    /// callback. A failed backup also throws: proceeding past an unbacked
    /// corrupt file could let a save overwrite it. Timestamps decode from
    /// fractional and plain ISO 8601 alike (issue #446), so whole-second
    /// indexes from older builds read with `.000` milliseconds.
    private func loadIndex(allowFresh: Bool = true) throws -> IndexFile {
        let data: Data
        do {
            data = try Data(contentsOf: indexURL)
        } catch CocoaError.fileReadNoSuchFile where allowFresh {
            return IndexFile()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            guard let date = RosterDates.parse(raw) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "expected an ISO 8601 date, got \(raw)"
                )
            }
            return date
        }
        do {
            return try decoder.decode(IndexFile.self, from: data)
        } catch {
            try backUpCorruptIndex(data)
            if allowFresh { return IndexFile() }
            throw error
        }
    }

    /// Backs up the exact bytes of an undecodable index (issue #340) to
    /// `index.json.corrupt-<sha256>` beside it, mirroring the corrupt-state
    /// backup of #348: repeated loads of the same bytes reuse the backup, a
    /// later, different corrupt file gets its own name, and an earlier
    /// recovery copy is never replaced.
    private func backUpCorruptIndex(_ data: Data) throws {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let backup = indexURL.appendingPathExtension("corrupt-\(digest)")
        do {
            if FileManager.default.fileExists(atPath: backup.path) {
                guard try Data(contentsOf: backup) == data else {
                    throw CocoaError(.fileWriteFileExists)
                }
            } else {
                try data.write(to: backup, options: .atomic)
            }
        } catch {
            onCorruptIndex(.backupFailed(indexURL))
            throw error
        }
        onCorruptIndex(.backedUp(backup))
    }

    private func saveIndex(_ index: IndexFile) throws {
        let encoder = JSONEncoder()
        // Millisecond-fractional ISO 8601 (issue #446): whole-second
        // encoding truncated every clip to `.000`, so a clip reloaded from
        // disk lost its position among same-second transcript items and
        // same-second clips collapsed to equal timestamps.
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(RosterDates.format(date))
        }
        encoder.outputFormatting = [.sortedKeys]
        try FileManager.default.createDirectory(at: clipsDirectory, withIntermediateDirectories: true)
        try encoder.encode(index).write(to: indexURL, options: .atomic)
    }

    /// Removes the oldest eligible history entries; their WAV files are
    /// removed only after the updated index is committed.
    private func prune(_ index: inout IndexFile, protecting activeClipIDs: Set<String>) -> Set<String> {
        let history = index.clips.filter { $0.deliveryState != .unsent }
        let excess = history.count - maxClips
        guard excess > 0 else { return [] }
        let evicted = Set(history.filter { !activeClipIDs.contains($0.id) }
            .sorted { $0.timestamp < $1.timestamp }
            .prefix(excess)
            .map(\.id))
        index.clips.removeAll { evicted.contains($0.id) }
        return evicted
    }
}
