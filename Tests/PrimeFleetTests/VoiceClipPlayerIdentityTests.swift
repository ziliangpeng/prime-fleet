import AVFoundation
import FleetCore
import Testing
@testable import PrimeFleet

// Issue #461: the player's finish callback must only reset the state of the
// player that setup captured; a stale callback from a replaced player must
// leave the current player untouched.

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct VoiceClipPlayerIdentityTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pf-clip-identity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeClip(dir: URL) throws -> VoiceClipItem {
        // A long clip: under load a short one can genuinely finish (and
        // legitimately reset the player) while the test is still yielding,
        // which would fail the "still playing" expectations for a reason
        // unrelated to the guard under test.
        let wav = VoiceAudioNormalizer.normalizeToPCM16WAV(
            samples: Array(repeating: 0, count: 960_000), sampleRate: 16_000)
        let url = dir.appendingPathComponent("fake-clip.wav")
        try wav.write(to: url)
        return VoiceClipItem(
            id: "fake-clip",
            audioURL: url,
            duration: 60,
            waveform: .init(repeating: 0.5, count: 24),
            timestamp: Date(),
            sessionId: "fake-session-a",
            deliveryState: .autoSend
        )
    }

    @Test func staleFinishCallbackFromAReplacedPlayerDoesNotResetTheCurrentOne() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let clip = try makeClip(dir: dir)
        let player = VoiceClipPlayer()

        player.toggle(clip: clip)
        #expect(player.isPlaying)
        #expect(player.playingClipID == clip.id)

        // A different AVAudioPlayer instance finishing (the replaced player
        // from an earlier setup) must not reset the current state.
        let stale = try AVAudioPlayer(contentsOf: clip.audioURL)
        player.audioPlayerDidFinishPlaying(stale, successfully: true)
        // Let the main-actor hop from the callback run.
        for _ in 0..<20 { await Task.yield() }
        #expect(player.isPlaying)
        #expect(player.playingClipID == clip.id)
        #expect(player.currentTime >= 0)

        // The guard holds for a failed-finish callback from any other
        // instance as well: still ignored while the current one plays.
        let stale2 = try AVAudioPlayer(contentsOf: clip.audioURL)
        player.audioPlayerDidFinishPlaying(stale2, successfully: false)
        for _ in 0..<20 { await Task.yield() }
        #expect(player.isPlaying)
        #expect(player.playingClipID == clip.id)

        player.stop()
        #expect(!player.isPlaying)
        #expect(player.playingClipID == nil)
    }

    @Test func callbackQueuedForAReplacedPlayerDoesNotResetTheReplacement() async throws {
        // The address-reuse hole (final review): the finish callback for
        // player A is queued, A is replaced (freed) before the main-actor
        // hop runs, and a new player B may take A's address. The callback
        // must still not reset B: the hop keeps the finished player alive
        // and compares identity, so a stale callback can never match.
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let clipA = try makeClip(dir: dir)
        let clipB = VoiceClipItem(
            id: "fake-clip-b",
            audioURL: dir.appendingPathComponent("fake-clip-b.wav"),
            duration: 60,
            waveform: .init(repeating: 0.5, count: 24),
            timestamp: Date(),
            sessionId: "fake-session-a",
            deliveryState: .autoSend
        )
        let wav = VoiceAudioNormalizer.normalizeToPCM16WAV(
            samples: Array(repeating: 0, count: 960_000), sampleRate: 16_000)
        try wav.write(to: clipB.audioURL)

        let player = VoiceClipPlayer()

        // Queue a finish callback for the real current player and replace
        // it before the main-actor hop can run. The callback fires inside
        // its own autoreleasepool with no outer strong reference, so the
        // finished player can actually be freed and its address reused by
        // the replacement — the hole the guard must survive. Repeat: a
        // single pass would not exercise a reuse.
        for _ in 0..<20 {
            try autoreleasepool {
                player.toggle(clip: clipA)
                guard let current = player.currentPlayerForTesting else {
                    Issue.record("expected a current player"); return
                }
                player.audioPlayerDidFinishPlaying(current, successfully: true)
            }
            try autoreleasepool {
                player.toggle(clip: clipB)
                #expect(player.playingClipID == clipB.id)
                #expect(player.isPlaying)
            }
        }

        for _ in 0..<50 { await Task.yield() }
        // B survives every stale callback queued for a replaced player.
        #expect(player.isPlaying)
        #expect(player.playingClipID == clipB.id)

        // A genuine finish of B still resets.
        guard let currentB = player.currentPlayerForTesting else {
            Issue.record("expected player B"); return
        }
        player.audioPlayerDidFinishPlaying(currentB, successfully: true)
        for _ in 0..<50 { await Task.yield() }
        #expect(!player.isPlaying)
        #expect(player.playingClipID == nil)
    }
}
