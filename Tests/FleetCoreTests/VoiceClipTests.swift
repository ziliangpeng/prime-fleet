import Foundation
import Testing
@testable import FleetCore

// Unit tests for issue #127: the pure 16-bit PCM WAV analysis (duration +
// normalized waveform bars, graceful degradation on bad data), the
// `VoiceClipStore` round-trip (save, reload, transcription duration, eviction
// cap with file deletion), and the chronological merge of voice clips into
// projected conversation items. Everything runs against temp directories; no
// real application support is ever touched.
//
// Issue #169 adds the configurable clips directory and retention cap: the
// `state.json` round-trip of the two new optional fields, the tilde-aware
// directory resolver, save/reload in a configured custom directory, custom
// `voiceClipsMaxCount` pruning, and the view model wiring that reads both
// settings when no clip store was injected.

private func makeTempDir(_ prefix: String = "pf-voiceclip") -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func isoDate(_ raw: String) -> Date {
    ISO8601DateFormatter().date(from: raw)!
}

/// Builds a synthetic 16-bit PCM WAV (issue #127): a minimal RIFF file with
/// one `fmt ` and one `data` chunk holding `samples` interleaved per
/// `channels`. Shared with the view model voice tests.
func makeWavData(samples: [Int16], sampleRate: Int = 16_000, channels: Int = 1) -> Data {
    var data = Data()
    func appendUInt32(_ value: UInt32) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    func appendUInt16(_ value: UInt16) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    let dataSize = samples.count * 2 * channels
    data.append(contentsOf: Array("RIFF".utf8))
    appendUInt32(UInt32(36 + dataSize))
    data.append(contentsOf: Array("WAVE".utf8))
    data.append(contentsOf: Array("fmt ".utf8))
    appendUInt32(16)
    appendUInt16(1)  // PCM
    appendUInt16(UInt16(channels))
    appendUInt32(UInt32(sampleRate))
    appendUInt32(UInt32(sampleRate * channels * 2))  // byte rate
    appendUInt16(UInt16(channels * 2))  // block align
    appendUInt16(16)  // bits per sample
    data.append(contentsOf: Array("data".utf8))
    appendUInt32(UInt32(dataSize))
    for sample in samples {
        appendUInt16(UInt16(bitPattern: sample))
    }
    return data
}

private func clipItem(
    id: String,
    timestamp: Date,
    transcriptionDuration: TimeInterval? = nil
) -> VoiceClipItem {
    VoiceClipItem(
        id: id,
        audioURL: URL(fileURLWithPath: "/tmp/voice-clips/\(id).wav"),
        duration: 8,
        waveform: Array(repeating: 0.5, count: VoiceClipStore.waveformBarCount),
        timestamp: timestamp,
        transcriptionDuration: transcriptionDuration
    )
}

// MARK: - WAV analysis

@Test func wavAnalysisReadsDurationAndNormalizedWaveform() {
    // One second at 16 kHz: the first half at amplitude 16000, the second
    // at 8000 — the loud half normalizes to 1.0, the quiet half to 0.5.
    let loud = Array(repeating: Int16(16_000), count: 8_000)
    let quiet = Array(repeating: Int16(8_000), count: 8_000)
    let analysis = WAVAudio.analyze(makeWavData(samples: loud + quiet), barCount: 24)

    #expect(abs(analysis.duration - 1.0) < 0.001)
    #expect(analysis.waveform.count == 24)
    #expect(analysis.waveform[0] == 1.0)
    #expect(abs(analysis.waveform[23] - 0.5) < 0.01)
    #expect(analysis.waveform.allSatisfy { $0 >= WAVAudio.minimumBar && $0 <= 1.0 })
}

@Test func wavAnalysisClampsSilentBarsToTheVisibleMinimum() {
    // A silent first half next to a loud second half: the silent bars clamp
    // to the minimum so every bar stays visible (issue #127).
    let silent = Array(repeating: Int16(0), count: 8_000)
    let loud = Array(repeating: Int16(20_000), count: 8_000)
    let analysis = WAVAudio.analyze(makeWavData(samples: silent + loud), barCount: 24)

    #expect(abs(analysis.duration - 1.0) < 0.001)
    #expect(analysis.waveform[0] == WAVAudio.minimumBar)
    #expect(analysis.waveform[23] == 1.0)
}

@Test func wavAnalysisDegradesGracefullyOnBadData() {
    let bad = [
        Data("not a wav at all".utf8),
        Data(),
        Data([0x52, 0x49, 0x46]),  // truncated below a header
    ]
    for data in bad {
        let analysis = WAVAudio.analyze(data, barCount: 24)
        #expect(analysis.duration == 0)
        #expect(analysis.waveform == Array(repeating: WAVAudio.minimumBar, count: 24))
    }
    // A non-PCM format is refused the same way (flat, zero duration).
    let floatWav = makeWavData(samples: [1_000, -1_000])
    // Rewrite the format tag to IEEE float (3): the parser must not treat
    // the payload as 16-bit PCM.
    var patched = floatWav
    patched[20] = 3
    patched[21] = 0
    let analysis = WAVAudio.analyze(patched, barCount: 4)
    #expect(analysis.duration == 0)
    #expect(analysis.waveform.count == 4)
}

// MARK: - VoiceClipStore

@Test func storeSavesAndReloadsClipsPerTargetKey() throws {
    let dir = makeTempDir()
    let store = VoiceClipStore(baseDirectory: dir)
    let wav = makeWavData(samples: Array(repeating: Int16(12_000), count: 8_000))  // 0.5 s

    let first = try store.save(wavData: wav, targetKey: "bot-alpha", timestamp: isoDate("2026-02-01T10:00:00Z"))
    let second = try store.save(wavData: wav, targetKey: "bot-alpha", timestamp: isoDate("2026-02-01T10:01:00Z"))
    _ = try store.save(wavData: wav, targetKey: "bot-beta", timestamp: isoDate("2026-02-01T10:02:00Z"))

    // The audio files live under voice-clips/ next to the state directory.
    #expect(FileManager.default.fileExists(atPath: first.audioURL.path))
    #expect(first.audioURL.deletingLastPathComponent().lastPathComponent == "voice-clips")

    // A fresh store instance reloads the clips from index.json, oldest
    // first, with duration and waveform intact.
    let reloaded = VoiceClipStore(baseDirectory: dir).clips(forKey: "bot-alpha")
    #expect(reloaded.map(\.id) == [first.id, second.id])
    #expect(abs(reloaded[0].duration - 0.5) < 0.001)
    #expect(reloaded[0].waveform.count == VoiceClipStore.waveformBarCount)
    #expect(reloaded[0].transcriptionDuration == nil)
    #expect(VoiceClipStore(baseDirectory: dir).clips(forKey: "bot-beta").count == 1)
    #expect(VoiceClipStore(baseDirectory: dir).clips(forKey: "bot-gamma").isEmpty)
}

@Test func storePersistsTranscriptionDurationAcrossInstances() throws {
    let dir = makeTempDir()
    let store = VoiceClipStore(baseDirectory: dir)
    let clip = try store.save(
        wavData: makeWavData(samples: Array(repeating: Int16(9_000), count: 4_000)),
        targetKey: "bot-alpha",
        timestamp: isoDate("2026-02-01T11:00:00Z")
    )

    #expect(store.updateTranscriptionDuration(clipID: clip.id, duration: 1.4))
    // An unknown clip id reports failure instead of corrupting the index.
    #expect(!store.updateTranscriptionDuration(clipID: "missing", duration: 2.0))

    let reloaded = VoiceClipStore(baseDirectory: dir).clips(forKey: "bot-alpha")
    #expect(reloaded.count == 1)
    #expect(reloaded[0].transcriptionDuration == 1.4)
}

@Test func storeRoundTripsVoiceClipFailureThenClearsItOnSuccess() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VoiceClipStore(baseDirectory: dir)
    let key = "bot-alpha"
    let clip = try store.save(wavData: makeWavData(samples: [9_000]), targetKey: key, timestamp: Date())
    #expect(store.updateTranscriptionError(clipID: clip.id, error: "Delivery failed", duration: 1.4))
    #expect(store.updateTranscriptionError(clipID: clip.id, error: "Transcription failed"))
    #expect(!store.updateTranscriptionError(clipID: "missing", error: "Transcription failed"))

    let reloaded = VoiceClipStore(baseDirectory: dir)
    let failed = try #require(reloaded.clips(forKey: key).first)
    #expect(failed.transcriptionError == "Transcription failed")
    #expect(failed.transcriptionDuration == 1.4)
    #expect(failed.canRetryTranscription)
    #expect(!failed.isTranscribing)

    #expect(store.updateTranscriptionDuration(clipID: clip.id, duration: 2.0))
    let recovered = try #require(reloaded.clips(forKey: key).first)
    #expect(recovered.transcriptionError == nil)
    #expect(recovered.transcriptionDuration == 2.0)
    #expect(!recovered.canRetryTranscription)
}

@Test func storeMarksIndexedClipsSentAndSkipsMissingIDs() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VoiceClipStore(baseDirectory: dir)
    let key = "bot-alpha"
    let wav = makeWavData(samples: [1_000])
    let timestamp = isoDate("2026-02-01T10:00:00Z")
    let accepted = try store.save(
        wavData: wav, targetKey: key, timestamp: timestamp, deliveryState: .unsent)
    let acceptedToo = try store.save(
        wavData: wav, targetKey: key, timestamp: timestamp.addingTimeInterval(1),
        deliveryState: .unsent)
    let draft = try store.save(
        wavData: wav, targetKey: key, timestamp: timestamp.addingTimeInterval(2),
        deliveryState: .unsent)
    #expect(store.updateUnsentTranscript(
        clipID: accepted.id, transcript: "Hello from a fake bot.", duration: 1.4))
    #expect(store.updateTranscriptionError(clipID: accepted.id, error: "Delivery failed"))

    // A batch mixing one ID missing from the index with two still indexed:
    // both indexed clips flip to sent, the missing one is skipped rather
    // than recreated.
    #expect(store.markClipsSent(clipIDs: ["missing", accepted.id, acceptedToo.id]))

    let reloaded = VoiceClipStore(baseDirectory: dir).clips(forKey: key)
    #expect(reloaded.map(\.id) == [accepted.id, acceptedToo.id, draft.id])
    #expect(reloaded.map(\.deliveryState) == [.sent, .sent, .unsent])

    let sent = try #require(reloaded.first)
    #expect(sent.transcriptionError == nil)
    #expect(sent.transcript == "Hello from a fake bot.")
    #expect(sent.transcriptionDuration == 1.4)
    #expect(!sent.isUnsent)
    #expect(!sent.canRetryTranscription)

    // The unrelated draft stays unsent with its file intact.
    let untouched = try #require(reloaded.last)
    #expect(untouched.deliveryState == .unsent)
    #expect(untouched.isUnsent)
    #expect(untouched.transcript == nil)
    #expect(try Data(contentsOf: draft.audioURL) == wav)
}

@Test func storeSkipsTheWriteWhenNoAcceptedClipRemainsIndexed() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VoiceClipStore(baseDirectory: dir)
    _ = try store.save(
        wavData: makeWavData(samples: [1_000]), targetKey: "bot-alpha",
        timestamp: isoDate("2026-02-01T10:00:00Z"), deliveryState: .unsent)
    let indexURL = store.clipsDirectory.appendingPathComponent("index.json")
    // A rewrite would remove this valid trailing whitespace.
    var before = try Data(contentsOf: indexURL)
    before.append(0x0a)
    try before.write(to: indexURL, options: .atomic)

    #expect(store.markClipsSent(clipIDs: ["fake-missing-clip"]))
    #expect(try Data(contentsOf: indexURL) == before)
}

@Test func storeMarkClipsSentFailsOnAnUndecodableIndexWithoutTouchingIt() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VoiceClipStore(clipsDirectory: dir)
    let indexURL = dir.appendingPathComponent("index.json")
    let corrupt = Data("definitely not json".utf8)
    try corrupt.write(to: indexURL)

    #expect(!store.markClipsSent(clipIDs: ["fake-clip"]))
    #expect(try Data(contentsOf: indexURL) == corrupt)
}

@Test func storeLoadsLegacyVoiceClipIndexWithoutTranscriptionError() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VoiceClipStore(clipsDirectory: dir)
    let legacy = #"""
    {"version":1,"clips":[
      {"id":"fake-clip","targetKey":"bot-alpha",
       "timestamp":"2026-02-01T11:00:00Z","duration":1,"waveform":[0.5]},
      {"id":"fake-completed-clip","targetKey":"bot-alpha",
       "timestamp":"2026-02-01T11:01:00Z","duration":2,"waveform":[0.5],
       "transcriptionDuration":1.4}
    ]}
    """#
    try Data(legacy.utf8).write(to: dir.appendingPathComponent("index.json"))

    let clips = store.clips(forKey: "bot-alpha", sessionId: "fake-session-alpha")
    #expect(clips.count == 2)

    let incomplete = clips[0]
    #expect(incomplete.id == "fake-clip")
    #expect(incomplete.sessionId == nil)
    #expect(incomplete.transcriptionError == nil)
    #expect(incomplete.transcript == nil)
    #expect(incomplete.deliveryState == .autoSend)
    #expect(!incomplete.isUnsent)
    #expect(!incomplete.isTranscribing)
    #expect(incomplete.canRetryTranscription)

    let completed = clips[1]
    #expect(completed.id == "fake-completed-clip")
    #expect(completed.transcript == nil)
    #expect(completed.deliveryState == .autoSend)
    #expect(!completed.isUnsent)
    #expect(!completed.isTranscribing)
    #expect(!completed.canRetryTranscription)
}

@Test func discardedClipIsKeptUntilTheNextHistoryCapPass() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VoiceClipStore(clipsDirectory: dir, maxClips: 1)
    let wav = makeWavData(samples: [1_000])
    let timestamp = isoDate("2026-02-01T10:00:00Z")
    let key = "bot-alpha"
    let discarded = try store.save(wavData: wav, targetKey: key, timestamp: timestamp, deliveryState: .unsent)
    let pending = try store.save(
        wavData: wav, targetKey: key, timestamp: timestamp.addingTimeInterval(1), deliveryState: .unsent
    )
    let history = try store.save(wavData: wav, targetKey: key, timestamp: timestamp.addingTimeInterval(2))

    #expect(store.setDiscarded(true, clipID: discarded.id))
    #expect(store.clips(forKey: key).map(\.id) == [discarded.id, pending.id, history.id])
    #expect(try Data(contentsOf: discarded.audioURL) == wav)

    let newRecording = try store.save(
        wavData: wav, targetKey: key, timestamp: timestamp.addingTimeInterval(3), deliveryState: .unsent
    )
    #expect(store.clips(forKey: key).map(\.id) == [pending.id, history.id, newRecording.id])
    #expect(!FileManager.default.fileExists(atPath: discarded.audioURL.path))
}

@Test func preDiscardDeliveryEnumCannotDecodeAnIndexContainingDiscardedClips() throws {
    // Only model the legacy fields needed to exercise its whole-index decoder.
    struct LegacyIndex: Decodable {
        struct Clip: Decodable {
            enum DeliveryState: String, Decodable { case autoSend, unsent, sent }
            let deliveryState: DeliveryState?
        }
        let clips: [Clip]
    }
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VoiceClipStore(clipsDirectory: dir)
    let key = "bot-alpha"
    let wav = makeWavData(samples: [1_000])
    _ = try store.save(wavData: wav, targetKey: key, timestamp: isoDate("2026-02-01T10:00:00Z"))
    let clip = try store.save(
        wavData: wav, targetKey: key, timestamp: isoDate("2026-02-01T10:01:00Z"), deliveryState: .unsent
    )
    let indexURL = dir.appendingPathComponent("index.json")
    let originalIndex = try Data(contentsOf: indexURL)
    #expect(try JSONDecoder().decode(LegacyIndex.self, from: originalIndex).clips.count == 2)
    #expect(store.setDiscarded(true, clipID: clip.id))

    let updatedIndex = try Data(contentsOf: indexURL)
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(LegacyIndex.self, from: updatedIndex) }
    #expect(store.clips(forKey: key).map(\.deliveryState) == [.autoSend, .discarded])
    try originalIndex.write(to: indexURL, options: .atomic)
    #expect(store.clips(forKey: key).map(\.deliveryState) == [.autoSend, .unsent])
    #expect(try Data(contentsOf: clip.audioURL) == wav)
}

@Test func storeMatchesSessionAcrossSidebarKeysAndDoesNotMixRebornBotClips() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VoiceClipStore(baseDirectory: dir)
    let wav = makeWavData(samples: [1_000])
    let first = try store.save(wavData: wav, targetKey: "bot-alpha", sessionId: "fake-old", timestamp: Date())
    let second = try store.save(wavData: wav, targetKey: "bot-alpha", sessionId: "fake-new", timestamp: Date())

    let reloaded = VoiceClipStore(baseDirectory: dir)
    #expect(first.sessionId == "fake-old")
    #expect(reloaded.clips(forKey: "fake-old", sessionId: "fake-old").map(\.id) == [first.id])
    #expect(reloaded.clips(forKey: "bot-alpha", sessionId: "fake-new").map(\.id) == [second.id])
    #expect(reloaded.clips(forKey: "bot-alpha").count == 2)
    #expect(reloaded.clips(forKey: "bot-alpha", sessionId: "").count == 2)
    #expect(FileManager.default.fileExists(atPath: first.audioURL.path))
}

@Test func storeEvictsOldestClipsPastTheCapAndDeletesTheirFiles() throws {
    let dir = makeTempDir()
    let store = VoiceClipStore(baseDirectory: dir, maxClips: 2)
    let wav = makeWavData(samples: Array(repeating: Int16(12_000), count: 4_000))

    let oldest = try store.save(wavData: wav, targetKey: "bot-alpha", timestamp: isoDate("2026-02-01T12:00:00Z"))
    let middle = try store.save(wavData: wav, targetKey: "bot-alpha", timestamp: isoDate("2026-02-01T12:01:00Z"))
    let newest = try store.save(wavData: wav, targetKey: "bot-beta", timestamp: isoDate("2026-02-01T12:02:00Z"))

    // The cap holds across target keys: the two most recent clips survive.
    #expect(!FileManager.default.fileExists(atPath: oldest.audioURL.path))
    #expect(FileManager.default.fileExists(atPath: middle.audioURL.path))
    #expect(FileManager.default.fileExists(atPath: newest.audioURL.path))
    #expect(VoiceClipStore(baseDirectory: dir).clips(forKey: "bot-alpha").map(\.id) == [middle.id])
    #expect(VoiceClipStore(baseDirectory: dir).clips(forKey: "bot-beta").map(\.id) == [newest.id])
}

// MARK: - Chronological merge

@Test func mergePlacesEachClipBeforeTheFirstItemAtOrAfterItsTimestamp() {
    let base: [ConversationItem] = [
        .user(UserMessageItem(id: "u1", text: "old", timestamp: isoDate("2026-02-01T10:00:00Z"))),
        .user(UserMessageItem(id: "u2", text: "new", timestamp: isoDate("2026-02-01T10:05:00Z"))),
    ]
    let clip = clipItem(id: "c1", timestamp: isoDate("2026-02-01T10:03:00Z"))

    let merged = VoiceClipMerge.items(clips: [clip], into: base)
    #expect(merged.map(\.id) == ["u1", "c1", "u2"])
}

@Test func mergeAppendsTheClipAtTheEndWhenNoItemFollows() {
    let base: [ConversationItem] = [
        .user(UserMessageItem(id: "u1", text: "old", timestamp: isoDate("2026-02-01T10:00:00Z"))),
    ]
    let clip = clipItem(id: "c1", timestamp: isoDate("2026-02-01T10:03:00Z"))

    #expect(VoiceClipMerge.items(clips: [clip], into: base).map(\.id) == ["u1", "c1"])
    // An empty transcript shows the clip on its own.
    #expect(VoiceClipMerge.items(clips: [clip], into: []).map(\.id) == ["c1"])
}

@Test func mergePassesItemsWithoutATimestampThroughInOrder() {
    // Items without a timestamp never stop the search: the clip lands after
    // them and before the next timestamped item (issue #127).
    let base: [ConversationItem] = [
        .user(UserMessageItem(id: "u1", text: "no time", timestamp: nil)),
        .user(UserMessageItem(id: "u2", text: "timed", timestamp: isoDate("2026-02-01T10:05:00Z"))),
    ]
    let clip = clipItem(id: "c1", timestamp: isoDate("2026-02-01T10:04:00Z"))

    #expect(VoiceClipMerge.items(clips: [clip], into: base).map(\.id) == ["u1", "c1", "u2"])

    // With nothing timestamped after the clip, it lands at the very end.
    let untimestamped: [ConversationItem] = [
        .user(UserMessageItem(id: "u1", text: "no time", timestamp: nil)),
    ]
    #expect(VoiceClipMerge.items(clips: [clip], into: untimestamped).map(\.id) == ["u1", "c1"])
}

@Test func mergeSortsMultipleClipsAndKeepsEqualTimestampsStable() {
    let base: [ConversationItem] = [
        .user(UserMessageItem(id: "u1", text: "boundary", timestamp: isoDate("2026-02-01T10:05:00Z"))),
    ]
    // Handed over out of order; a clip recorded exactly at the item's
    // timestamp still precedes it (the item's timestamp is >= the clip's).
    let late = clipItem(id: "late", timestamp: isoDate("2026-02-01T10:06:00Z"))
    let early = clipItem(id: "early", timestamp: isoDate("2026-02-01T10:04:30Z"))
    let boundary = clipItem(id: "boundary", timestamp: isoDate("2026-02-01T10:05:00Z"))

    let merged = VoiceClipMerge.items(clips: [late, early, boundary], into: base)
    #expect(merged.map(\.id) == ["early", "boundary", "u1", "late"])
    #expect(merged[1] == .voiceClip(boundary))
}

@Test func mergeFiltersOnlyLegacyClipsBeforeTheGracePeriod() {
    let start = isoDate("2026-02-01T10:00:00Z")
    let base: [ConversationItem] = [.startPrompt(UserMessageItem(id: "start", text: "Fake start", timestamp: start))]
    let old = clipItem(id: "old", timestamp: start.addingTimeInterval(-61))
    let edge = clipItem(id: "edge", timestamp: start.addingTimeInterval(-60))
    let later = clipItem(id: "later", timestamp: start.addingTimeInterval(5))
    let scoped = VoiceClipItem(
        id: "scoped", audioURL: old.audioURL, duration: old.duration, waveform: old.waveform,
        timestamp: start.addingTimeInterval(-100), sessionId: "fake-session-alpha"
    )
    var running = clipItem(id: "running", timestamp: start.addingTimeInterval(-90))
    running.isTranscribing = true

    let merged = VoiceClipMerge.items(clips: [old, edge, later, scoped, running], into: base)
    #expect(merged.map(\.id) == ["scoped", "running", "edge", "start", "later"])
}

@Test func mergeWithoutClipsReturnsTheBaseItems() {
    let base: [ConversationItem] = [
        .user(UserMessageItem(id: "u1", text: "only", timestamp: nil)),
    ]
    #expect(VoiceClipMerge.items(clips: [], into: base) == base)
}

// MARK: - Sub-second index timestamps (issue #446)

/// Fractional fixture dates go through `RosterDates.parse`, which accepts
/// both the daemon's forms; the `isoDate` helper force-unwraps a plain-only
/// formatter and crashes on fractions.
private func msDate(_ raw: String) -> Date {
    RosterDates.parse(raw)!
}

/// Records corrupt-index callbacks so tests can assert none fired. The
/// callback is `@Sendable`, so access is locked.
private final class CorruptIndexCallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [VoiceClipStore.CorruptIndexRecovery] = []

    func record(_ event: VoiceClipStore.CorruptIndexRecovery) {
        lock.withLock { calls.append(event) }
    }

    var all: [VoiceClipStore.CorruptIndexRecovery] { lock.withLock { calls } }
}

/// The `index.json.corrupt-*` recovery backups beside the index.
private func corruptIndexBackups(in dir: URL) -> [URL] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    return names.filter { $0.hasPrefix("index.json.corrupt-") }
        .map { dir.appendingPathComponent($0) }
}

@Test func storeRoundTripsMillisecondClipTimestamps() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VoiceClipStore(clipsDirectory: dir)
    let clip = try store.save(
        wavData: makeWavData(samples: [1_000]), targetKey: "bot-alpha",
        timestamp: msDate("2026-02-01T10:00:00.600Z")
    )

    // The raw index carries the fraction, not a whole-second truncation.
    let rawIndex = try String(
        decoding: Data(contentsOf: dir.appendingPathComponent("index.json")), as: UTF8.self
    )
    #expect(rawIndex.contains("\"2026-02-01T10:00:00.600Z\""))

    // A fresh store reloads the clip with its milliseconds intact.
    let reloaded = try #require(VoiceClipStore(clipsDirectory: dir).clips(forKey: "bot-alpha").first)
    #expect(reloaded.timestamp == clip.timestamp)
    #expect(reloaded.timestamp == msDate("2026-02-01T10:00:00.600Z"))
}

@Test func sameSecondClipsSavedInReverseOrderStayDistinctAfterReload() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VoiceClipStore(clipsDirectory: dir)
    let wav = makeWavData(samples: [1_000])

    // Whole-second encoding made both clips reload as .000; saving the
    // later one first also exercises the store's oldest-first re-sort.
    let late = try store.save(wavData: wav, targetKey: "bot-alpha", timestamp: msDate("2026-02-01T10:00:00.700Z"))
    let early = try store.save(wavData: wav, targetKey: "bot-alpha", timestamp: msDate("2026-02-01T10:00:00.200Z"))

    let reloaded = VoiceClipStore(clipsDirectory: dir).clips(forKey: "bot-alpha")
    #expect(reloaded.map(\.id) == [early.id, late.id])
    #expect(reloaded[0].timestamp == msDate("2026-02-01T10:00:00.200Z"))
    #expect(reloaded[1].timestamp == msDate("2026-02-01T10:00:00.700Z"))
}

@Test func saveNormalizesSubMillisecondTimestampsToWholeMilliseconds() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VoiceClipStore(clipsDirectory: dir)
    // `now()` can carry sub-millisecond digits: .6004 would still sort
    // above a transcript item at .600 after a reload, because the merge
    // compares exactly with `<=` (issue #446).
    let subMillisecond = msDate("2026-02-01T10:00:00.600Z").addingTimeInterval(0.0004)
    let clip = try store.save(
        wavData: makeWavData(samples: [1_000]), targetKey: "bot-alpha",
        timestamp: subMillisecond
    )

    let itemAt600 = UserMessageItem(
        id: "u1", text: "same millisecond", timestamp: msDate("2026-02-01T10:00:00.600Z")
    )
    let beforeReload = VoiceClipMerge.items(
        clips: [clipItem(id: clip.id, timestamp: clip.timestamp)], into: [.user(itemAt600)]
    )
    #expect(beforeReload.map(\.id) == [clip.id, "u1"])

    // The saved timestamp, the reloaded timestamp, and the merge order all
    // agree — no bubble jump across a reload.
    let reloadedClip = try #require(VoiceClipStore(clipsDirectory: dir).clips(forKey: "bot-alpha").first)
    #expect(reloadedClip.timestamp == clip.timestamp)
    let afterReload = VoiceClipMerge.items(clips: [reloadedClip], into: [.user(itemAt600)])
    #expect(afterReload.map(\.id) == beforeReload.map(\.id))
}

@Test func wholeSecondIndexSurvivesAFractionalRewriteWithoutRecovery() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    // A whole-second index as every pre-#446 build wrote it: one sent
    // history clip and one unsent multi-clip draft with its transcript.
    let legacy = #"""
    {"version":1,"clips":[
      {"id":"fake-old-clip","targetKey":"bot-alpha",
       "timestamp":"2026-02-01T10:00:00Z","duration":1,"waveform":[0.5],
       "deliveryState":"sent"},
      {"id":"fake-draft-clip","targetKey":"bot-alpha",
       "timestamp":"2026-02-01T10:01:00Z","duration":2,"waveform":[0.5],
       "transcript":"Hello from a fake bot.","transcriptionDuration":1.4,
       "deliveryState":"unsent"}
    ]}
    """#
    try Data(legacy.utf8).write(to: dir.appendingPathComponent("index.json"))

    // A new fractional save rewrites the index in place.
    let reports = CorruptIndexCallRecorder()
    let store = VoiceClipStore(clipsDirectory: dir) { reports.record($0) }
    let newClip = try store.save(
        wavData: makeWavData(samples: [1_000]), targetKey: "bot-alpha",
        timestamp: msDate("2026-02-01T10:02:00.600Z")
    )

    // Every clip and field survives the rewrite; the old whole-second
    // dates decode as .000 and the new one keeps its fraction. The rewrite
    // is a plain migration, never the corrupt-index recovery path.
    let reloaded = VoiceClipStore(clipsDirectory: dir).clips(forKey: "bot-alpha")
    #expect(reloaded.map(\.id) == ["fake-old-clip", "fake-draft-clip", newClip.id])
    #expect(reloaded.map(\.timestamp) == [
        isoDate("2026-02-01T10:00:00Z"),
        isoDate("2026-02-01T10:01:00Z"),
        msDate("2026-02-01T10:02:00.600Z"),
    ])
    let oldClip = try #require(reloaded.first { $0.id == "fake-old-clip" })
    #expect(oldClip.deliveryState == .sent)
    let draft = try #require(reloaded.first { $0.id == "fake-draft-clip" })
    #expect(draft.isUnsent)
    #expect(draft.transcript == "Hello from a fake bot.")
    #expect(draft.transcriptionDuration == 1.4)
    #expect(draft.duration == 2)
    #expect(corruptIndexBackups(in: dir).isEmpty)
    #expect(reports.all.isEmpty)
}

@Test func issue446ClipKeepsItsPlaceBetweenFractionalTranscriptItems() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    // The issue's acceptance case: transcript items at .300 and .900 in the
    // same second, the clip recorded at .600 between them. Timestamps come
    // through the production parser (`ConversationModel.messageTimestamp`,
    // `Date.ISO8601FormatStyle`) exactly as a real attach snapshot does.
    func messageAt(_ raw: String) -> Date {
        ConversationModel.messageTimestamp(JSONValue.string(raw))!
    }
    let store = VoiceClipStore(clipsDirectory: dir)
    let clip = try store.save(
        wavData: makeWavData(samples: [1_000]), targetKey: "bot-alpha",
        sessionId: "fake-session-alpha",
        timestamp: messageAt("2026-06-01T12:00:00.600Z")
    )
    let base: [ConversationItem] = [
        .user(UserMessageItem(id: "item-300", text: "earlier", timestamp: messageAt("2026-06-01T12:00:00.300Z"))),
        .user(UserMessageItem(id: "item-900", text: "later", timestamp: messageAt("2026-06-01T12:00:00.900Z"))),
    ]

    // The in-memory merge already places the clip between the neighbors.
    let mergedInMemory = VoiceClipMerge.items(clips: [clip], into: base)
    #expect(mergedInMemory.map(\.id) == ["item-300", clip.id, "item-900"])

    // A fresh store reloads the clip from index.json with its milliseconds
    // intact, so the projection after a reload matches (no .000 jump above
    // the .300 item).
    let reloadedClips = VoiceClipStore(clipsDirectory: dir)
        .clips(forKey: "bot-alpha", sessionId: "fake-session-alpha")
    let mergedAfterReload = VoiceClipMerge.items(clips: reloadedClips, into: base)
    #expect(mergedAfterReload.map(\.id) == ["item-300", clip.id, "item-900"])
}


// MARK: - VoiceClipDurationFormat (issue #160)

/// The shared compact duration format (issue #160): one decimal under a
/// minute, whole minutes and seconds at or above, and the same form for
/// clip length, playback position, and transcription duration.
@Test func durationFormatUnderAMinuteUsesOneDecimal() {
    #expect(VoiceClipDurationFormat.format(0) == "0.0s")
    #expect(VoiceClipDurationFormat.format(4.14) == "4.1s")
    #expect(VoiceClipDurationFormat.format(59.9) == "59.9s")
}

@Test func durationFormatAtOrAboveAMinuteUsesMinutesAndSeconds() {
    #expect(VoiceClipDurationFormat.format(60) == "1m 0s")
    #expect(VoiceClipDurationFormat.format(72.4) == "1m 12s")
    #expect(VoiceClipDurationFormat.format(125) == "2m 5s")
}

@Test func durationFormatNearTheMinuteBoundaryNeverReads60PointZero() {
    #expect(VoiceClipDurationFormat.format(59.95) == "1m 0s")
    #expect(VoiceClipDurationFormat.format(59.99) == "1m 0s")
}

@Test func durationFormatClampsNegativeDurationsToZero() {
    #expect(VoiceClipDurationFormat.format(-3.2) == "0.0s")
}

// MARK: - Configured clips directory and cap (issue #169)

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

private final class ClipConfigLister: SessionLister, @unchecked Sendable {
    func listSessions() async throws -> [DaemonSessionInfo] { [] }
}

/// The view model never attaches in these tests, so the attacher only needs
/// to exist.
private struct UnreachableAttacher: SessionAttacher, @unchecked Sendable {
    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        throw DaemonClient.ClientError.daemonRefusal("attach", "unreachable")
    }
}

@Test func stateRoundTripsVoiceClipsSettings() throws {
    let dir = makeTempDir()
    let store = StateStore(url: dir.appendingPathComponent("state.json"))

    try store.save(AppState(voiceClipsDirectory: "~/clips", voiceClipsMaxCount: 42))
    let loaded = store.load()
    #expect(loaded.voiceClipsDirectory == "~/clips")
    #expect(loaded.voiceClipsMaxCount == 42)
}

@Test func stateWithoutVoiceClipsSettingsLoadsDefaultsAndWritesNone() throws {
    let dir = makeTempDir()
    let url = dir.appendingPathComponent("state.json")
    // A pre-#169 state file: no voice clip keys at all.
    try Data(
        """
        {"version": 2, "bots": {"pinned": [], "lastSentAt": {}, "lastSeenAt": {}, "selected": null}}
        """.utf8
    ).write(to: url)
    let state = StateStore(url: url).load()
    #expect(state.voiceClipsDirectory == nil)
    #expect(state.voiceClipsMaxCount == nil)

    // A wrongly typed key degrades to the default instead of failing the state.
    try Data(
        """
        {"version": 2, "bots": {"pinned": []}, "voiceClipsDirectory": 5, "voiceClipsMaxCount": "many"}
        """.utf8
    ).write(to: url)
    let degraded = StateStore(url: url).load()
    #expect(degraded.voiceClipsDirectory == nil)
    #expect(degraded.voiceClipsMaxCount == nil)

    // A default state saves without the two keys, so old files stay old.
    try StateStore(url: url).save(AppState())
    let raw = try String(contentsOf: url, encoding: .utf8)
    #expect(!raw.contains("voiceClips"))
}

@Test func resolveClipsDirectoryFallsBackWhenUnconfiguredOrBlank() {
    let base = makeTempDir()
    let fallback = base.appendingPathComponent("voice-clips", isDirectory: true)
    #expect(
        VoiceClipStore.resolveClipsDirectory(configuredPath: nil, fallbackBaseDirectory: base).path
            == fallback.path)
    for blank in ["", "  ", "\t\n"] {
        #expect(
            VoiceClipStore.resolveClipsDirectory(configuredPath: blank, fallbackBaseDirectory: base).path
                == fallback.path)
    }
}

@Test func resolveClipsDirectoryExpandsTildeAndTrimsWhitespace() {
    let home = FileManager.default.homeDirectoryForCurrentUser
    #expect(
        VoiceClipStore.resolveClipsDirectory(
            configuredPath: "~/clips", fallbackBaseDirectory: makeTempDir()
        ).path == home.appendingPathComponent("clips", isDirectory: true).path)
    #expect(
        VoiceClipStore.resolveClipsDirectory(
            configuredPath: "  ~/clips  ", fallbackBaseDirectory: makeTempDir()
        ).path == home.appendingPathComponent("clips", isDirectory: true).path)
    #expect(
        VoiceClipStore.resolveClipsDirectory(
            configuredPath: "~", fallbackBaseDirectory: makeTempDir()
        ).path == home.path)
}

@Test func resolveClipsDirectoryUsesACustomPathAsGiven() {
    let custom = makeTempDir()
    #expect(
        VoiceClipStore.resolveClipsDirectory(
            configuredPath: custom.path, fallbackBaseDirectory: makeTempDir()
        ).path == custom.path)
}

@Test func storeSavesAndReloadsClipsInConfiguredCustomDirectory() throws {
    let stateDir = makeTempDir()
    let custom = makeTempDir("pf-customclips")
    let resolved = VoiceClipStore.resolveClipsDirectory(
        configuredPath: "  \(custom.path)  ", fallbackBaseDirectory: stateDir
    )
    let store = VoiceClipStore(clipsDirectory: resolved, maxClips: 50)
    let wav = makeWavData(samples: Array(repeating: Int16(12_000), count: 8_000))  // 0.5 s

    let clip = try store.save(
        wavData: wav, targetKey: "bot-alpha", timestamp: isoDate("2026-04-01T10:00:00Z"))

    // The audio file and index live in the configured directory, not next to
    // the state file.
    #expect(clip.audioURL.deletingLastPathComponent().path == custom.path)
    #expect(FileManager.default.fileExists(atPath: custom.appendingPathComponent("index.json").path))
    #expect(!FileManager.default.fileExists(
        atPath: stateDir.appendingPathComponent("voice-clips", isDirectory: true)
            .appendingPathComponent("index.json").path))

    // A fresh store on the same configured directory reloads the clip.
    let reloaded = VoiceClipStore(clipsDirectory: resolved).clips(forKey: "bot-alpha")
    #expect(reloaded.map(\.id) == [clip.id])
    #expect(abs(reloaded[0].duration - 0.5) < 0.001)
}

@Test func storePrunesPastTheConfiguredMaxCount() throws {
    let custom = makeTempDir()
    let store = VoiceClipStore(clipsDirectory: custom, maxClips: 1)
    let wav = makeWavData(samples: Array(repeating: Int16(12_000), count: 4_000))

    let older = try store.save(
        wavData: wav, targetKey: "bot-alpha", timestamp: isoDate("2026-04-01T11:00:00Z"))
    let newer = try store.save(
        wavData: wav, targetKey: "bot-alpha", timestamp: isoDate("2026-04-01T11:01:00Z"))

    #expect(!FileManager.default.fileExists(atPath: older.audioURL.path))
    #expect(FileManager.default.fileExists(atPath: newer.audioURL.path))
    #expect(VoiceClipStore(clipsDirectory: custom).clips(forKey: "bot-alpha").map(\.id) == [newer.id])
}

@Test @MainActor func fleetViewModelUsesConfiguredClipsDirectoryAndCap() throws {
    let stateDir = makeTempDir()
    let custom = makeTempDir("pf-customclips")
    let stateStore = StateStore(url: stateDir.appendingPathComponent("state.json"))
    try stateStore.save(AppState(voiceClipsDirectory: custom.path, voiceClipsMaxCount: 7))

    let fleetFile = writeFleetJSON(
        stateDir,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"}
        """#)
    let vm = FleetViewModel(
        store: stateStore,
        rosterService: RosterService(fleetFile: fleetFile, lister: ClipConfigLister()),
        attacher: UnreachableAttacher()
    )
    #expect(vm.voiceClipStore.clipsDirectory.path == custom.path)
    #expect(vm.voiceClipStore.maxClips == 7)
}

@Test @MainActor func fleetViewModelDefaultsToTheStateDirectoryAndStandardCap() throws {
    let stateDir = makeTempDir()
    let fleetFile = writeFleetJSON(
        stateDir,
        botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "fake-session-alpha", "status": "active"}
        """#)
    let vm = FleetViewModel(
        store: StateStore(url: stateDir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: ClipConfigLister()),
        attacher: UnreachableAttacher()
    )
    #expect(
        vm.voiceClipStore.clipsDirectory.path
            == stateDir.appendingPathComponent("voice-clips", isDirectory: true).path)
    #expect(vm.voiceClipStore.maxClips == VoiceClipStore.defaultMaxClips)

    // An explicitly injected store still wins over the state settings.
    let injected = VoiceClipStore(baseDirectory: stateDir, maxClips: 3)
    let overridden = FleetViewModel(
        store: StateStore(url: stateDir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: fleetFile, lister: ClipConfigLister()),
        attacher: UnreachableAttacher(),
        voiceClipStore: injected
    )
    #expect(overridden.voiceClipStore.clipsDirectory == injected.clipsDirectory)
    #expect(overridden.voiceClipStore.maxClips == injected.maxClips)
}
