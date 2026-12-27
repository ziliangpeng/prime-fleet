import AVFoundation
import FleetCore
import Observation

/// Single-clip audio playback for the voice clip bubbles (issue #127): one
/// shared `AVAudioPlayer` per transcript — starting a clip stops any other
/// — tracking the playing clip, live progress, and total duration for the
/// bubble's Play/Pause button and waveform fill. Main-actor isolated
/// (`AVAudioPlayer` is not Sendable); the delegate callback hops back to
/// the main actor cleanly under Swift 6 strict concurrency, and progress
/// polling runs as a cancellable task on the main actor.
///
/// Playback is scoped to the surface that hosts the playing clip's
/// controls (issue #428, requirements/ui/voice.md): the player is app-level
/// and shared, but each playing surface calls `stop()` when it goes away or
/// is replaced — the root transcript is replaced by another session's (bot
/// switch), the main pane is replaced by the subagent child view, or the
/// unsent-clips bar sends and clears — so audio never keeps playing without
/// a visible control. Ordinary transcript content changes, epoch bumps, and
/// reconnects within the same surface never stop playback.
@MainActor
@Observable
public final class VoiceClipPlayer: NSObject, AVAudioPlayerDelegate {
    /// The clip currently loaded (playing or paused mid-clip), `nil` at
    /// rest.
    public private(set) var playingClipID: String?
    public private(set) var isPlaying = false
    /// Playback position of the loaded clip, in seconds.
    public private(set) var currentTime: TimeInterval = 0
    /// Duration of the loaded clip (the parsed clip duration, corrected by
    /// the player's own measurement when they disagree).
    public private(set) var duration: TimeInterval = 0

    private var player: AVAudioPlayer?
    private var pollTask: Task<Void, Never>?

    public override init() {
        super.init()
    }

    /// Play/Pause the clip (issue #127): the loaded clip pauses and resumes
    /// in place; any other clip stops the current one and starts from the
    /// beginning.
    public func toggle(clip: VoiceClipItem) {
        guard playingClipID == clip.id, let player else {
            start(clip: clip, atFraction: 0)
            return
        }
        if isPlaying {
            player.pause()
            isPlaying = false
            stopPolling()
        } else {
            player.play()
            isPlaying = true
            startPolling()
        }
    }

    /// Seek within the clip (issue #127): the loaded clip jumps to the
    /// fraction and keeps playing (a paused clip resumes); any other clip
    /// starts there directly. A missing or unreadable file resets cleanly.
    public func seek(clip: VoiceClipItem, fraction: Double) {
        let clamped = min(max(fraction, 0), 1)
        guard playingClipID == clip.id, let player else {
            start(clip: clip, atFraction: clamped)
            return
        }
        player.currentTime = max(0, min(clamped * duration, player.duration))
        currentTime = player.currentTime
        if !isPlaying {
            player.play()
            isPlaying = true
            startPolling()
        }
    }

    /// Stops playback and resets the tracked state (issue #127).
    public func stop() {
        player?.stop()
        reset()
    }

    // MARK: - Internals

    private func start(clip: VoiceClipItem, atFraction: Double) {
        stop()
        let newPlayer: AVAudioPlayer
        do {
            newPlayer = try AVAudioPlayer(contentsOf: clip.audioURL)
        } catch {
            // A missing or unreadable file leaves the player reset (issue
            // #127): the bubble stays, clicking Play just does nothing.
            reset()
            return
        }
        newPlayer.delegate = self
        duration = max(clip.duration, newPlayer.duration)
        newPlayer.currentTime = max(0, min(atFraction * duration, newPlayer.duration))
        newPlayer.prepareToPlay()
        newPlayer.play()
        player = newPlayer
        playingClipID = clip.id
        isPlaying = true
        currentTime = newPlayer.currentTime
        startPolling()
    }

    private func reset() {
        player?.delegate = nil
        player = nil
        playingClipID = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        stopPolling()
    }

    private func startPolling() {
        stopPolling()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard let self, self.isPlaying else { break }
                if let player = self.player {
                    self.currentTime = player.currentTime
                }
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: - AVAudioPlayerDelegate

    /// Playback finished (or failed): hop back to the main actor (the
    /// delegate method is nonisolated under Swift 6 strict concurrency)
    /// and reset the tracked state.
    nonisolated public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.reset()
        }
    }
}
