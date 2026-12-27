import CryptoKit
import Foundation
import Testing
@testable import FleetCore

// Tests for corrupt voice-clip index recovery (issue #340, requirements/
// system/voice.md): an `index.json` that fails to decode is backed up
// byte-exact beside itself before a fresh index replaces it, reads continue
// on a fresh index so new recordings still save, the accepted-batch update
// keeps failing on an unreadable index, a failed backup blocks index writes,
// and the view-model paths survive a corrupt index — the recording path with
// the default no-op callback, the `onCorruptIndex` wiring reporting through
// the view model, a failed save keeping the recording, and an accepted batch
// never prompting the daemon twice across a repair. Everything runs against
// temp directories with fake data; no real application support is ever
// touched.

private func makeTempDir(_ prefix: String = "pf-voiceclip-recovery") -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func isoDate(_ raw: String) -> Date {
    ISO8601DateFormatter().date(from: raw)!
}

/// Records every corrupt-index report (issue #340) so tests can assert the
/// exact callback traffic. The callback is `@Sendable`, so access is locked.
private final class CorruptIndexReports: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [VoiceClipStore.CorruptIndexRecovery] = []

    func record(_ event: VoiceClipStore.CorruptIndexRecovery) {
        lock.withLock { events.append(event) }
    }

    var all: [VoiceClipStore.CorruptIndexRecovery] { lock.withLock { events } }
}

/// The `index.json.corrupt-*` recovery backups currently beside the index.
private func corruptBackups(in dir: URL) -> [URL] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    return names.filter { $0.hasPrefix("index.json.corrupt-") }
        .map { dir.appendingPathComponent($0) }
        .sorted { $0.path < $1.path }
}

private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// The recovery backup path for a given corrupt payload (issue #340): the
/// same digest scheme the store uses, so tests can predict the exact name.
private func corruptBackupURL(dir: URL, bytes: Data) -> URL {
    dir.appendingPathComponent("index.json.corrupt-\(sha256Hex(bytes))")
}

/// Polls a main-actor condition until it holds or the timeout passes; used
/// to wait for the selected row's attach to settle.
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

private func voiceClips(in items: [ConversationItem]) -> [VoiceClipItem] {
    items.compactMap { item -> VoiceClipItem? in
        if case let .voiceClip(clip) = item { return clip }
        return nil
    }
}

// MARK: - Recovery keeps a corrupt index and new recordings

/// The undecodable index shapes a corrupt `index.json` can take (issue
/// #340): non-JSON garbage, a JSON document cut off mid-object, and an empty
/// file (an empty read is a decode failure, not a missing file).
private let corruptIndexFixtures: [(name: String, bytes: Data)] = [
    (name: "garbage", bytes: Data("definitely not json".utf8)),
    (name: "truncated", bytes: Data("{\"version\":1,\"clips\":[{\"id\":\"fake-cl".utf8)),
    (name: "empty", bytes: Data()),
]

@Test(arguments: corruptIndexFixtures)
func corruptIndexIsBackedUpAndAFreshIndexKeepsSavingRecordings(name: String, bytes corrupt: Data) throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let indexURL = dir.appendingPathComponent("index.json")
    let key = "bot-alpha"

    // Two real prior clips first, so old WAVs and a valid index exist.
    let seed = VoiceClipStore(clipsDirectory: dir)
    let wav = makeWavData(samples: [1_000])
    let oldOne = try seed.save(wavData: wav, targetKey: key, timestamp: isoDate("2026-02-01T10:00:00Z"))
    let oldTwo = try seed.save(wavData: wav, targetKey: key, timestamp: isoDate("2026-02-01T10:01:00Z"))
    try corrupt.write(to: indexURL, options: .atomic)

    let reports = CorruptIndexReports()
    let store = VoiceClipStore(clipsDirectory: dir) { reports.record($0) }

    // Reads continue on a fresh index: old clips hidden, exact corrupt bytes
    // preserved beside the index, and the backup reported.
    #expect(store.clips(forKey: key).isEmpty)
    let backup = corruptBackupURL(dir: dir, bytes: corrupt)
    #expect(FileManager.default.fileExists(atPath: backup.path))
    #expect(try Data(contentsOf: backup) == corrupt)
    #expect(reports.all == [.backedUp(backup)])

    // A new recording still saves; the corrupt file is replaced only after
    // its backup exists. The save's own index load reports the same backup
    // again — the callback may fire on every load while corruption is in
    // place, and the caller owns deduplication.
    let newClip = try store.save(wavData: wav, targetKey: key, timestamp: isoDate("2026-02-01T10:02:00Z"))
    #expect(FileManager.default.fileExists(atPath: newClip.audioURL.path))
    #expect(reports.all == [.backedUp(backup), .backedUp(backup)])
    #expect(try JSONSerialization.jsonObject(with: try Data(contentsOf: indexURL)) is [String: Any])
    #expect(store.clips(forKey: key).map(\.id) == [newClip.id])

    // The fresh index does not list the old clips, so the history cap cannot
    // evict them: their WAVs stay on disk for a manual repair.
    #expect(FileManager.default.fileExists(atPath: oldOne.audioURL.path))
    #expect(FileManager.default.fileExists(atPath: oldTwo.audioURL.path))
}

@Test func repairedIndexRestoresOldClipsWithoutLosingAnyWav() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let indexURL = dir.appendingPathComponent("index.json")
    let key = "bot-alpha"
    let wav = makeWavData(samples: [1_000])

    // A tight cap exercises the eviction risk: after recovery the fresh
    // index is empty, so the cap cannot evict the old clips' WAVs either —
    // even though the recovery store's cap (1) is tighter than the two old
    // clips it does not know about. (The seeding store uses cap 2 so both
    // old clips are on disk before the corruption happens.)
    let seed = VoiceClipStore(clipsDirectory: dir, maxClips: 2)
    let oldOne = try seed.save(wavData: wav, targetKey: key, timestamp: isoDate("2026-02-01T10:00:00Z"))
    let oldTwo = try seed.save(wavData: wav, targetKey: key, timestamp: isoDate("2026-02-01T10:01:00Z"))
    let originalIndex = try Data(contentsOf: indexURL)
    try Data("definitely not json".utf8).write(to: indexURL, options: .atomic)

    let store = VoiceClipStore(clipsDirectory: dir, maxClips: 1)
    let newClip = try store.save(wavData: wav, targetKey: key, timestamp: isoDate("2026-02-01T10:02:00Z"))
    #expect(store.clips(forKey: key).map(\.id) == [newClip.id])

    // Repair (app quit + restored index, requirements/system/voice.md): the
    // old clips return, and the new recording's WAV survives beside them
    // even though the restored index does not list it.
    try originalIndex.write(to: indexURL, options: .atomic)
    let reloaded = VoiceClipStore(clipsDirectory: dir, maxClips: 1)
    #expect(reloaded.clips(forKey: key).map(\.id) == [oldOne.id, oldTwo.id])
    for url in [oldOne.audioURL, oldTwo.audioURL, newClip.audioURL] {
        #expect(FileManager.default.fileExists(atPath: url.path))
    }
}

@Test func healthyAndMissingIndexesNeverTriggerRecovery() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let reports = CorruptIndexReports()
    let store = VoiceClipStore(clipsDirectory: dir) { reports.record($0) }
    let key = "bot-alpha"

    // A missing index loads as fresh with no backup and no report.
    #expect(store.clips(forKey: key).isEmpty)
    // Normal save/load cycles stay quiet too.
    let clip = try store.save(wavData: makeWavData(samples: [1_000]), targetKey: key, timestamp: isoDate("2026-02-01T10:00:00Z"))
    #expect(store.updateTranscriptionDuration(clipID: clip.id, duration: 1.2))
    #expect(store.markClipsSent(clipIDs: [clip.id]))
    #expect(VoiceClipStore(clipsDirectory: dir).clips(forKey: key).count == 1)
    #expect(corruptBackups(in: dir).isEmpty)
    #expect(reports.all.isEmpty)
}

@Test func identicalCorruptionReusesOneBackupAndDistinctBytesGetDistinctBackups() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let indexURL = dir.appendingPathComponent("index.json")
    let first = Data("{\"version\":1,\"clips\":[{\"id\":\"fake-cl".utf8)
    try first.write(to: indexURL, options: .atomic)

    let reports = CorruptIndexReports()
    let store = VoiceClipStore(clipsDirectory: dir) { reports.record($0) }
    #expect(store.clips(forKey: "bot-alpha").isEmpty)
    // A second load of the same bytes reuses the existing backup.
    #expect(store.clips(forKey: "bot-beta").isEmpty)
    #expect(corruptBackups(in: dir) == [corruptBackupURL(dir: dir, bytes: first)])
    #expect(reports.all == [
        .backedUp(corruptBackupURL(dir: dir, bytes: first)),
        .backedUp(corruptBackupURL(dir: dir, bytes: first)),
    ])

    // A different corrupt file gets its own backup name; the earlier
    // recovery copy is never replaced.
    let second = Data("also not json".utf8)
    try second.write(to: indexURL, options: .atomic)
    #expect(store.clips(forKey: "bot-alpha").isEmpty)
    #expect(Set(corruptBackups(in: dir)) == Set([
        corruptBackupURL(dir: dir, bytes: first),
        corruptBackupURL(dir: dir, bytes: second),
    ]))
    #expect(try Data(contentsOf: corruptBackupURL(dir: dir, bytes: first)) == first)
    #expect(try Data(contentsOf: corruptBackupURL(dir: dir, bytes: second)) == second)
}

@Test func failedBackupBlocksIndexWritesAndKeepsTheCorruptFile() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let indexURL = dir.appendingPathComponent("index.json")
    let corrupt = Data("definitely not json".utf8)
    try corrupt.write(to: indexURL, options: .atomic)
    // Occupy the backup path with a directory: the backup write fails.
    let backup = corruptBackupURL(dir: dir, bytes: corrupt)
    try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)

    let reports = CorruptIndexReports()
    let store = VoiceClipStore(clipsDirectory: dir) { reports.record($0) }
    #expect(throws: (any Error).self) {
        try store.save(
            wavData: makeWavData(samples: [1_000]),
            targetKey: "bot-alpha",
            timestamp: isoDate("2026-02-01T10:00:00Z")
        )
    }
    // The unbacked corrupt index is never overwritten, the failure is
    // reported against it, no WAV was left behind, and reads see no clips.
    #expect(try Data(contentsOf: indexURL) == corrupt)
    #expect(reports.all == [.backupFailed(indexURL)])
    let wavs = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".wav") }
    #expect(wavs.isEmpty)
    #expect(store.clips(forKey: "bot-alpha").isEmpty)
}

// MARK: - Accepted batches and clip mutations

@Test func markClipsSentFailsOnACorruptIndexAndSucceedsAfterRepair() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let indexURL = dir.appendingPathComponent("index.json")
    let key = "bot-alpha"
    let seed = VoiceClipStore(clipsDirectory: dir)
    let clip = try seed.save(
        wavData: makeWavData(samples: [1_000]), targetKey: key,
        timestamp: isoDate("2026-02-01T10:00:00Z"), deliveryState: .unsent
    )
    let originalIndex = try Data(contentsOf: indexURL)
    let corrupt = Data("definitely not json".utf8)
    try corrupt.write(to: indexURL, options: .atomic)

    // The accepted-batch update fails on an unreadable index (issue #360:
    // no fresh-index recovery for accepted batches), so accepted clips
    // stay sent for the rest of the running app — but the recovery backup
    // is still made before the update gives up.
    let store = VoiceClipStore(clipsDirectory: dir)
    #expect(!store.markClipsSent(clipIDs: [clip.id]))
    #expect(FileManager.default.fileExists(atPath: corruptBackupURL(dir: dir, bytes: corrupt).path))

    try originalIndex.write(to: indexURL, options: .atomic)
    #expect(VoiceClipStore(clipsDirectory: dir).markClipsSent(clipIDs: [clip.id]))
    #expect(VoiceClipStore(clipsDirectory: dir).clips(forKey: key).map(\.deliveryState) == [.sent])
}

@Test func unknownDeliveryStateBacksUpAndSavesNewRecordings() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let indexURL = dir.appendingPathComponent("index.json")
    // An otherwise-valid index written by a newer build (downgrade case):
    // an unknown delivery state rejects the whole index.
    let downgraded = Data(#"""
    {"version":1,"clips":[
      {"id":"fake-clip","targetKey":"bot-alpha",
       "timestamp":"2026-02-01T10:00:00Z","duration":1,"waveform":[0.5],
       "deliveryState":"unknown-state"}
    ]}
    """#.utf8)
    try downgraded.write(to: indexURL)

    let reports = CorruptIndexReports()
    let store = VoiceClipStore(clipsDirectory: dir) { reports.record($0) }
    #expect(store.clips(forKey: "bot-alpha").isEmpty)
    let backup = corruptBackupURL(dir: dir, bytes: downgraded)
    #expect(try Data(contentsOf: backup) == downgraded)
    #expect(reports.all == [.backedUp(backup)])

    let clip = try store.save(
        wavData: makeWavData(samples: [1_000]), targetKey: "bot-alpha",
        timestamp: isoDate("2026-02-01T10:01:00Z")
    )
    #expect(store.clips(forKey: "bot-alpha").map(\.id) == [clip.id])
}

@Test func junkTimestampTakesTheCorruptIndexBackupPath() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let indexURL = dir.appendingPathComponent("index.json")
    // Valid JSON, but a timestamp no ISO 8601 form parses (issue #446's
    // custom decoding): the whole index rejects like any other invalid
    // shape and takes the corrupt-index backup path.
    let junk = Data(#"""
    {"version":1,"clips":[
      {"id":"fake-clip","targetKey":"bot-alpha",
       "timestamp":"junk","duration":1,"waveform":[0.5]}
    ]}
    """#.utf8)
    try junk.write(to: indexURL, options: .atomic)

    let reports = CorruptIndexReports()
    let store = VoiceClipStore(clipsDirectory: dir) { reports.record($0) }
    #expect(store.clips(forKey: "bot-alpha").isEmpty)

    // The exact corrupt bytes are backed up beside the index and reported;
    // the unreadable file itself is left in place.
    let backup = corruptBackupURL(dir: dir, bytes: junk)
    #expect(try Data(contentsOf: backup) == junk)
    #expect(try Data(contentsOf: indexURL) == junk)
    #expect(reports.all == [.backedUp(backup)])
}

@Test func mutatingClipOperationsFailOnACorruptIndexWithoutTouchingIt() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let indexURL = dir.appendingPathComponent("index.json")
    let corrupt = Data("definitely not json".utf8)
    try corrupt.write(to: indexURL)

    let store = VoiceClipStore(clipsDirectory: dir)
    #expect(!store.setDiscarded(true, clipID: "fake-clip"))
    #expect(!store.updateTranscriptionDuration(clipID: "fake-clip", duration: 1.0))
    #expect(try Data(contentsOf: indexURL) == corrupt)
}

@Test func unreadableIndexFailsWithoutABackupOrReport() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let indexURL = dir.appendingPathComponent("index.json")
    let wavData = makeWavData(samples: [1_000])
    try wavData.write(to: indexURL)  // readable bytes; the mode does the refusing
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: indexURL.path)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: indexURL.path)
    }

    let reports = CorruptIndexReports()
    let store = VoiceClipStore(clipsDirectory: dir) { reports.record($0) }
    #expect(throws: (any Error).self) {
        try store.save(wavData: wavData, targetKey: "bot-alpha", timestamp: isoDate("2026-02-01T10:00:00Z"))
    }
    // A read error other than a missing file propagates untouched: no
    // backup (the bytes are not known to be corrupt), no report.
    #expect(corruptBackups(in: dir).isEmpty)
    #expect(reports.all.isEmpty)
}

// MARK: - View-model recording path

/// Minimal send recorder for the view-model path test (issue #340): only
/// the main-send path matters here, so the side-question members keep their
/// protocol defaults.
private final class RecoveryVoiceSender: SessionSender, @unchecked Sendable {
    private let lock = NSLock()
    private var sendCountStorage = 0

    var sendCount: Int { lock.withLock { sendCountStorage } }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        lock.withLock { sendCountStorage += 1 }
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        "fake-recovery-live"
    }
}

@Test @MainActor func viewModelRecordingPathSurvivesACorruptIndex() async throws {
    let dir = makeTempDir("pf-voiceclip-recovery-vm")
    defer { try? FileManager.default.removeItem(at: dir) }
    // A corrupt index sits where the view model's default clip store will
    // read it — issue #340's user path: before the fix, stopping the
    // recording deleted the just-recorded WAV and surfaced an error.
    let clipsDir = dir.appendingPathComponent("voice-clips", isDirectory: true)
    try FileManager.default.createDirectory(at: clipsDir, withIntermediateDirectories: true)
    let corrupt = Data("definitely not json".utf8)
    try corrupt.write(to: clipsDir.appendingPathComponent("index.json"))

    let recorder = FakeVoiceRecorder()
    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .success("Recovered recording.")
    let sender = RecoveryVoiceSender()
    let vm = await makeVoiceViewModel(
        dir: dir,
        recorder: recorder,
        transcriber: transcriber,
        sender: sender,
        withVoiceInput: true,
        attacher: EmptyTranscriptAttacher()
    )
    defer { vm.stop() }
    let attached = await waitUntilMain { vm.connectionState == .attached }
    #expect(attached)

    let alpha = try #require(vm.visibleEntries.first { $0.key == "bot-alpha" })
    vm.startVoiceRecording(for: alpha)
    await vm.stopAndSendVoiceRecording()
    await vm.awaitPendingVoiceTranscriptions()

    // The just-recorded clip is visible, playable and delivered; its WAV is
    // on disk and the corrupt index was replaced by a valid one only after
    // its backup was written (the default store callback is a no-op).
    #expect(vm.voiceInputError == nil)
    let clips = voiceClips(in: vm.conversationItems)
    #expect(clips.count == 1)
    #expect(FileManager.default.fileExists(atPath: clips[0].audioURL.path))
    #expect(!corruptBackups(in: clipsDir).isEmpty)
    #expect(try Data(contentsOf: clipsDir.appendingPathComponent("index.json")) != corrupt)
    #expect(sender.sendCount == 1)
}

@Test @MainActor func viewModelWiringReportsACorruptIndexOnClipLoad() async throws {
    let dir = makeTempDir("pf-voiceclip-recovery-vm")
    defer { try? FileManager.default.removeItem(at: dir) }
    // The view model's internally built clip store reports corrupt-index
    // recoveries through the `onCorruptIndex` init parameter (issue #340),
    // so the app can present the alert instead of silently replacing the
    // file.
    let clipsDir = dir.appendingPathComponent("voice-clips", isDirectory: true)
    try FileManager.default.createDirectory(at: clipsDir, withIntermediateDirectories: true)
    let corrupt = Data("definitely not json".utf8)
    try corrupt.write(to: clipsDir.appendingPathComponent("index.json"))

    let reports = CorruptIndexReports()
    let vm = await makeVoiceViewModel(
        dir: dir,
        recorder: FakeVoiceRecorder(),
        transcriber: FakeVoiceTranscriber(),
        sender: RecoveryVoiceSender(),
        withVoiceInput: true,
        onCorruptIndex: { reports.record($0) },
        attacher: EmptyTranscriptAttacher()
    )
    defer { vm.stop() }
    let attached = await waitUntilMain { vm.connectionState == .attached }
    #expect(attached)

    // Selecting a row loads its clips, which reads the corrupt index: the
    // backup is reported through the view-model wiring (the callback may
    // fire on every load; presentation deduplicates by value).
    let backup = corruptBackupURL(dir: clipsDir, bytes: corrupt)
    let reported = await waitUntilMain { reports.all.contains(.backedUp(backup)) }
    #expect(reported)
    #expect(FileManager.default.fileExists(atPath: backup.path))
}

@Test @MainActor func viewModelKeepsTheRecordingWhenTheClipSaveFails() async throws {
    let dir = makeTempDir("pf-voiceclip-recovery-vm")
    defer { try? FileManager.default.removeItem(at: dir) }
    // A corrupt index whose backup cannot be written (a directory sits at
    // the backup path) makes the clip save fail; the just-recorded WAV must
    // survive in the clips directory instead of being deleted (issue #340).
    let clipsDir = dir.appendingPathComponent("voice-clips", isDirectory: true)
    try FileManager.default.createDirectory(at: clipsDir, withIntermediateDirectories: true)
    let indexURL = clipsDir.appendingPathComponent("index.json")
    let corrupt = Data("definitely not json".utf8)
    try corrupt.write(to: indexURL)
    try FileManager.default.createDirectory(
        at: corruptBackupURL(dir: clipsDir, bytes: corrupt),
        withIntermediateDirectories: true
    )

    let recorder = FakeVoiceRecorder()
    let vm = await makeVoiceViewModel(
        dir: dir,
        recorder: recorder,
        transcriber: FakeVoiceTranscriber(),
        sender: RecoveryVoiceSender(),
        withVoiceInput: true,
        attacher: EmptyTranscriptAttacher()
    )
    defer { vm.stop() }
    let attached = await waitUntilMain { vm.connectionState == .attached }
    #expect(attached)

    let alpha = try #require(vm.visibleEntries.first { $0.key == "bot-alpha" })
    vm.startVoiceRecording(for: alpha)
    await vm.stopAndSendVoiceRecording()
    await vm.awaitPendingVoiceTranscriptions()

    // No clip bubble appears and the corrupt index is left untouched.
    #expect(voiceClips(in: vm.conversationItems).isEmpty)
    #expect(try Data(contentsOf: indexURL) == corrupt)

    // The recording was kept in the clips directory (never left in the
    // temporary directory) and the inline error names where it lives.
    let unsaved = try FileManager.default.contentsOfDirectory(atPath: clipsDir.path)
        .filter { $0.hasPrefix("unsaved-") && $0.hasSuffix(".wav") }
    #expect(unsaved.count == 1)
    let keptAt = clipsDir.appendingPathComponent(unsaved[0])
    #expect(vm.voiceInputError?.contains(keptAt.path) == true)
    #expect(vm.voiceInputError?.contains("Could not save the voice clip") == true)
    #expect(!FileManager.default.fileExists(atPath: recorder.recordedFiles[0].path))
}

@Test @MainActor func acceptedBatchOverACorruptIndexNeverPromptsTwiceAfterRepair() async throws {
    let dir = makeTempDir("pf-voiceclip-recovery-vm")
    defer { try? FileManager.default.removeItem(at: dir) }
    // Issue #360's accepted-batch guard extended to a corrupt index: the
    // daemon accepts the one joined prompt, the local sent-marking fails on
    // the unreadable index, and after a repaired index is put back the
    // batch is only persisted — never prompted again in the same app run
    // (across a restart there is no exactly-once guarantee, per the
    // accepted-batch rule).
    let clipsDir = dir.appendingPathComponent("voice-clips", isDirectory: true)
    try FileManager.default.createDirectory(at: clipsDir, withIntermediateDirectories: true)
    let indexURL = clipsDir.appendingPathComponent("index.json")

    let transcriber = FakeVoiceTranscriber()
    transcriber.result = .success("Unsent draft transcript.")
    let sender = RecoveryVoiceSender()
    let vm = await makeVoiceViewModel(
        dir: dir,
        recorder: FakeVoiceRecorder(),
        transcriber: transcriber,
        sender: sender,
        withVoiceInput: true,
        attacher: EmptyTranscriptAttacher()
    )
    defer { vm.stop() }
    let attached = await waitUntilMain { vm.connectionState == .attached }
    #expect(attached)

    // One multi-clip draft, transcribed and saved into a valid index.
    let key = "bot-alpha"
    vm.setMultiClipVoiceMode(true)
    vm.startVoiceRecording(for: try #require(vm.visibleEntries.first { $0.key == key }))
    await vm.stopAndSendVoiceRecording()
    await vm.awaitPendingVoiceTranscriptions()
    try #require(vm.canSendUnsentVoiceClips(for: key))
    let repairedIndex = try Data(contentsOf: indexURL)

    // The accepted batch's local sent-marking fails on the corrupt index;
    // the corrupt bytes are backed up and left in place.
    let corrupt = Data("definitely not json".utf8)
    try corrupt.write(to: indexURL, options: .atomic)
    await vm.sendUnsentVoiceClips()
    #expect(sender.sendCount == 1)
    #expect(vm.voiceInputError == VoiceInputError.acceptedBatchNotSaved.errorDescription)
    #expect(vm.unsentVoiceClips(for: key).isEmpty)
    #expect(FileManager.default.fileExists(atPath: corruptBackupURL(dir: clipsDir, bytes: corrupt).path))

    // Repair (app quit + restored index, requirements/system/voice.md):
    // reselecting commits the accepted IDs, and a later Send finds nothing
    // unsent — exactly one daemon prompt in total.
    try repairedIndex.write(to: indexURL, options: .atomic)
    vm.select("bot-beta")
    vm.select(key)
    #expect(vm.voiceClipsByKey[key]?.map(\.deliveryState) == [.sent])
    #expect(vm.voiceInputError == nil)
    await vm.sendUnsentVoiceClips()
    #expect(sender.sendCount == 1)
}
