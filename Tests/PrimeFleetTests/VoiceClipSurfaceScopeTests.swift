import AppKit
import FleetCore
import SwiftUI
import Testing
@testable import PrimeFleet

// Tests for surface-scoped voice clip playback (issue #428,
// requirements/ui/voice.md): the app-level shared player stops when the
// surface hosting the playing clip's controls goes away or is replaced —
// the root transcript replaced by another session's (bot switch), the
// surface unmounting (the subagent child view replacing the main pane), or
// the unsent-clips bar sending and clearing — while an ordinary content
// change within the same surface never stops playback. Playback runs on a
// real tiny silent PCM WAV written into a temp directory; no fixtures ship.

@Suite(.serialized) @MainActor struct VoiceClipSurfaceScopeTests {

    private let size = CGSize(width: 700, height: 500)

    // MARK: - Fixtures

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pf-clip-surface-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A real playable clip: 2 s of silent 16 kHz mono 16-bit PCM WAV, long
    /// enough that playback never finishes inside a test.
    private func makePlayingClip(dir: URL) throws -> VoiceClipItem {
        let wav = VoiceAudioNormalizer.normalizeToPCM16WAV(
            samples: Array(repeating: 0, count: 32_000), sampleRate: 16_000)
        let url = dir.appendingPathComponent("fake-clip.wav")
        try wav.write(to: url)
        return VoiceClipItem(
            id: "fake-clip",
            audioURL: url,
            duration: 2,
            waveform: .init(repeating: 0.5, count: 24),
            timestamp: Date(),
            sessionId: "fake-session-a",
            deliveryState: .autoSend
        )
    }

    /// The transcript surface, re-drivable with another session (bot
    /// switch), extra content (ordinary change), or unmounted (the subagent
    /// child pane replacing the main pane).
    private struct TranscriptSurfaceHost: View {
        let player: VoiceClipPlayer
        let clip: VoiceClipItem
        var sessionId: String
        var extraItem: ConversationItem?
        var mounted = true

        var body: some View {
            if mounted {
                QuietInstrumentTranscriptView(
                    entryName: "fake",
                    sessionId: sessionId,
                    items: [.voiceClip(clip)] + (extraItem.map { [$0] } ?? []),
                    pendingMessages: [],
                    isWorking: false,
                    isWaking: false,
                    voiceClipPlayer: player
                )
                .frame(width: 500, height: 400)
            } else {
                Text("Nothing selected")
            }
        }
    }

    private final class AcceptingDaemon: SessionLister, SessionAttacher, SessionSender {
        static let selectedID = "fake-session-beta"

        func listSessions() async throws -> [DaemonSessionInfo] {
            [
                DaemonSessionInfo(
                    activeSessionId: Self.selectedID, sessionId: Self.selectedID,
                    name: "Fixture beta", hasLiveWorker: true,
                    sessionFile: "/tmp/fake-session-beta.jsonl"
                )
            ]
        }

        func attach(
            activeSessionId: String, resumeCursor: ResumeCursor?,
            onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
            onDisconnect: @escaping @Sendable () -> Void
        ) async throws -> AttachResult {
            AttachResult(snapshot: DaemonSnapshot(
                activeSessionId: activeSessionId,
                sessionFile: "/tmp/fake-session-beta.jsonl",
                snapshot: .object(["state": .object(["status": .string("idle")])]),
                messages: [
                    .object(["role": .string("assistant"), "content": .array([
                        .object(["type": .string("text"), "text": .string("Old fixture message")])
                    ])])
                ],
                lastEventSequence: 1, lastEventGeneration: "g1", chunkCount: 1
            ), handle: SurfaceScopeAttachment())
        }

        func send(activeSessionId: String, message: String, mode: SendMode) async throws {}

        func openSavedSession(sessionPath: String) async throws -> String {
            throw DaemonClient.ClientError.daemonRefusal("create", "Fixture refused")
        }
    }

    private struct SurfaceScopeAttachment: AttachedSessionHandle {
        func startDeliveringEvents() {}
        func detach() async {}
    }

    private struct MainPaneHost: View {
        let viewModel: FleetViewModel
        let player: VoiceClipPlayer
        @FocusState private var focus: AppFocusTarget?

        var body: some View {
            QuietInstrumentMainPaneView(context: SkinRootContext(
                viewModel: viewModel,
                newSessionFlow: NewSessionFlow(),
                rebirthDialog: RebirthDialog(),
                showRebirthConfirmation: {},
                commandKeyMonitor: CommandKeyMonitor(),
                voiceClipPlayer: player,
                focusState: WindowFocusState(),
                appFocus: $focus
            ), composerPopoverOpen: .constant(false))
        }
    }

    // MARK: - Hosting helpers

    private func hostInWindow<Content: View>(_ root: Content) -> (NSHostingView<Content>, NSWindow) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: root)
        window.contentView = host
        window.orderBack(nil)
        return (host, window)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // The same accessibility approach as the wake-failure pane tests: no
    // VoiceOver or visible window is required, only the enhanced-UI flag.
    private func axText(in host: NSView) -> [String] {
        let app = NSApplication.shared
        let enhancedUI = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let prior = app.accessibilityAttributeValue(enhancedUI) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhancedUI)
        defer { app.accessibilitySetValue(prior, forAttribute: enhancedUI) }
        return accessibilityNodes(in: host).flatMap { node in
            [accessibilityObject(node, "accessibilityLabel"), accessibilityObject(node, "accessibilityValue")]
                .compactMap { $0 as? String }
        }
    }

    private func accessibilityNodes(in node: NSObject) -> [NSObject] {
        let children = accessibilityObject(node, "accessibilityChildren") as? [NSObject] ?? []
        return [node] + children.flatMap { accessibilityNodes(in: $0) }
    }

    private func accessibilityObject(_ node: NSObject, _ name: String) -> AnyObject? {
        let selector = NSSelectorFromString(name)
        guard node.responds(to: selector) else { return nil }
        return node.perform(selector)?.takeUnretainedValue()
    }

    // MARK: - Tests

    @Test func botSwitchToAnotherSessionStopsPlayback() async throws {
        let dir = try makeTempDir("bot-switch")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clip = try makePlayingClip(dir: dir)
        let player = VoiceClipPlayer()
        let (host, window) = hostInWindow(TranscriptSurfaceHost(
            player: player, clip: clip, sessionId: "fake-session-a"
        ))
        defer { window.orderOut(nil) }

        player.toggle(clip: clip)
        try #require(player.isPlaying && player.playingClipID == clip.id)

        // Selecting another bot keeps the view mounted but replaces the
        // transcript surface with another session's.
        host.rootView = TranscriptSurfaceHost(
            player: player, clip: clip, sessionId: "fake-session-b"
        )
        try await waitUntil { !player.isPlaying && player.playingClipID == nil }
        #expect(!player.isPlaying && player.playingClipID == nil)
    }

    @Test func surfaceUnmountStopsPlayback() async throws {
        let dir = try makeTempDir("unmount")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clip = try makePlayingClip(dir: dir)
        let player = VoiceClipPlayer()
        let (host, window) = hostInWindow(TranscriptSurfaceHost(
            player: player, clip: clip, sessionId: "fake-session-a"
        ))
        defer { window.orderOut(nil) }

        player.toggle(clip: clip)
        try #require(player.isPlaying && player.playingClipID == clip.id)

        // The subagent child pane replaces the main pane: the transcript
        // surface unmounts entirely.
        host.rootView = TranscriptSurfaceHost(
            player: player, clip: clip, sessionId: "fake-session-a", mounted: false
        )
        try await waitUntil { !player.isPlaying && player.playingClipID == nil }
        #expect(!player.isPlaying && player.playingClipID == nil)
    }

    @Test func contentChangeWithinTheSameSurfaceKeepsPlayback() async throws {
        let dir = try makeTempDir("content-change")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clip = try makePlayingClip(dir: dir)
        let player = VoiceClipPlayer()
        let (host, window) = hostInWindow(TranscriptSurfaceHost(
            player: player, clip: clip, sessionId: "fake-session-a"
        ))
        defer { window.orderOut(nil) }

        player.toggle(clip: clip)
        try #require(player.isPlaying && player.playingClipID == clip.id)

        // An ordinary content change in the same session's surface: a new
        // message arrives, the surface itself stays. Playback must survive
        // the re-render (an erroneous stop would have fired by now).
        host.rootView = TranscriptSurfaceHost(
            player: player, clip: clip, sessionId: "fake-session-a",
            extraItem: .assistant(AssistantMessageItem(id: "fake-reply", text: "Fake reply", isFinal: true))
        )
        try await Task.sleep(for: .milliseconds(600))
        #expect(player.isPlaying && player.playingClipID == clip.id)
        player.stop()
    }

    @Test func sendingTheUnsentClipsBarStopsPlayback() async throws {
        let dir = try makeTempDir("unsent-send")
        defer { try? FileManager.default.removeItem(at: dir) }

        // One ready unsent clip in the default clip store next to state.json.
        let clipStore = VoiceClipStore(baseDirectory: dir)
        let wav = VoiceAudioNormalizer.normalizeToPCM16WAV(
            samples: Array(repeating: 0, count: 32_000), sampleRate: 16_000)
        let saved = try clipStore.save(
            wavData: wav,
            targetKey: AcceptingDaemon.selectedID,
            sessionId: AcceptingDaemon.selectedID,
            timestamp: Date(),
            deliveryState: .unsent
        )
        clipStore.updateUnsentTranscript(clipID: saved.id, transcript: "Fake unsent clip", duration: 0.8)

        let daemon = AcceptingDaemon()
        let vm = FleetViewModel(
            store: StateStore(url: dir.appendingPathComponent("state.json")),
            rosterService: RosterService(fleetFile: FleetFile(agentDirectory: dir), lister: daemon),
            attacher: daemon, sender: daemon
        )
        defer { vm.stop() }
        await vm.refreshNow()
        vm.setVisibleList(.sessions)
        vm.select(AcceptingDaemon.selectedID)
        try await waitUntil { vm.connectionState == .attached }
        let clips = vm.unsentVoiceClips(for: AcceptingDaemon.selectedID)
        try #require(clips.count == 1)

        let player = VoiceClipPlayer()
        let (host, window) = hostInWindow(MainPaneHost(viewModel: vm, player: player))
        defer { window.orderOut(nil) }
        // The unsent-clips bar must be on screen before Send: its clearing
        // is the surface transition under test.
        try await waitUntil { axText(in: host).contains("unsent voice clip") }

        player.toggle(clip: clips[0])
        try #require(player.isPlaying && player.playingClipID == clips[0].id)

        // The daemon accepts the batch: the bar's clips are marked sent and
        // the bar clears.
        await vm.sendUnsentVoiceClips(for: AcceptingDaemon.selectedID)
        try await waitUntil { !player.isPlaying && player.playingClipID == nil }
        #expect(!player.isPlaying && player.playingClipID == nil)
        #expect(vm.unsentVoiceClips(for: AcceptingDaemon.selectedID).isEmpty)
    }
}
