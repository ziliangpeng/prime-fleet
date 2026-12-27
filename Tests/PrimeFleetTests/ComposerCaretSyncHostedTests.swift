import AppKit
import FleetCore
import SwiftUI
import Testing
@testable import PrimeFleet

/// Hosted regression tests for issue #449 (conversation/UI batch): the
/// composer's tracked caret (`cursorUTF16`) must follow the REAL caret of
/// the backing `NSTextView` after a programmatic draft rewrite
/// (`updateNSView`) and after the editor is recreated by the recording
/// flow. Before the fix, the synchronous `@State` write made during
/// `updateNSView` was dropped by SwiftUI, so the tracked caret stayed at
/// its pre-rewrite value: the `@` mention popover opened on the stale
/// caret and Return accepted a row at the wrong offset, rewriting
/// "@chief review this" into "@chief f review this". The unit-level
/// `BotMentionTests` cannot see that SwiftUI drop, so these tests host the
/// real pane offscreen (the `QuietInstrumentWakeFailureTests` pattern) and
/// drive the real `ComposerTextView`.
@Suite @MainActor struct ComposerCaretSyncHostedTests {

    // MARK: Issue #449, programmatic rewrite path: type "hello" (caret 5),
    // set the draft to "@chief review this" from outside the editor, then
    // check the popover stays closed and Return leaves the draft intact.
    @Test func programmaticDraftRewriteKeepsPopoverClosedAndReturnIntact() async throws {
        let fixture = try ComposerCaretFixture()
        defer { fixture.close() }
        try await fixture.selectSession()

        // Sanity: the fixture can open the popover at all — typing `@ch`
        // with the caret inside the token shows the mention list.
        let textView = try fixture.requireComposerTextView()
        textView.insertText("@ch" as NSString)
        try await fixture.eventually { fixture.paneText().contains("Mention a bot") }

        // Type `hello` (caret 5); the typing path tracks the caret itself.
        textView.selectAll(nil)
        textView.insertText("hello" as NSString)
        try await fixture.eventually { fixture.viewModel.draft(for: fixture.key) == "hello" }

        // The programmatic rewrite (a draft set from outside the editor —
        // a mention replacement, a slash outcome, a restored draft) must
        // carry the tracked caret to the caret it really placed…
        fixture.viewModel.setDraft("@chief review this", for: fixture.key)
        try await fixture.eventually { textView.string == "@chief review this" }
        // …so the popover never opens on the stale caret 5.
        try await fixture.eventually { !fixture.paneText().contains("Mention a bot") }

        // And Return sends the draft instead of accepting a popover row at
        // the stale caret (which rewrote it to "@chief f review this").
        // The fixture daemon refuses the send, so a clean submit keeps the
        // draft and shows the error line — the corrupted accept never sends.
        try fixture.pressReturn(on: textView)
        try await fixture.eventually { fixture.viewModel.sendError(for: fixture.key) != nil }
        #expect(fixture.viewModel.draft(for: fixture.key) == "@chief review this")
        #expect(await fixture.daemon.sentMessages == ["@chief review this"])
    }

    // MARK: Issue #449, editor-recreation path: recording removes the
    // editor, and ending the recording rebuilds it with its own caret while
    // the tracked caret keeps the value from before the recording.
    @Test func editorRecreationAfterRecordingKeepsPopoverClosedAndReturnIntact() async throws {
        let fixture = try ComposerCaretFixture()
        defer { fixture.close() }
        try await fixture.selectSession()

        // A caret at 3 in a draft without any `@` token: nothing is
        // dismissed, and 3 sits inside the token of the draft set below.
        let textView = try fixture.requireComposerTextView()
        textView.insertText("abc" as NSString)
        try await fixture.eventually { fixture.viewModel.draft(for: fixture.key) == "abc" }

        // Recording removes the editor; the tracked caret keeps its value.
        let entry = try #require(fixture.viewModel.selectedEntry)
        fixture.viewModel.startVoiceRecording(for: entry)
        #expect(fixture.viewModel.voiceInputError == nil)
        try await fixture.eventually { fixture.findComposerTextView() == nil }

        // While no editor exists, the draft is rewritten programmatically
        // (nothing can move the tracked caret).
        fixture.viewModel.setDraft("@alpha other words", for: fixture.key)
        try await fixture.eventually { fixture.viewModel.draft(for: fixture.key) == "@alpha other words" }

        // Ending the recording rebuilds the editor with its own caret; the
        // popover must not open on the stale caret from before the
        // recording (pre-fix it opened on caret 3 inside "@alpha").
        fixture.viewModel.cancelVoiceRecording()
        let rebuilt = try await fixture.eventuallyValue { fixture.findComposerTextView() }
        try await fixture.eventually { !fixture.paneText().contains("Mention a bot") }

        // Return sends the draft instead of accepting a popover row at the
        // stale caret (which rewrote it to "@alpha pha other words").
        try fixture.pressReturn(on: rebuilt)
        try await fixture.eventually { fixture.viewModel.sendError(for: fixture.key) != nil }
        #expect(fixture.viewModel.draft(for: fixture.key) == "@alpha other words")
        #expect(await fixture.daemon.sentMessages == ["@alpha other words"])
    }
}

/// Everything one hosted caret test needs: a temp home with a two-bot
/// `fleet.json` (mention candidates), a fake daemon that attaches but
/// refuses sends (so a clean submit keeps the draft and reports the error
/// line), a `FleetViewModel` with a fake voice recorder, and an offscreen
/// window hosting the real main pane.
@MainActor private final class ComposerCaretFixture {
    let dir: URL
    let daemon = CaretSyncDaemon()
    let viewModel: FleetViewModel
    let window: NSWindow
    let host: NSHostingView<HostedComposerPane>
    let key = CaretSyncDaemon.selectedID

    init() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pf-caret-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.dir = dir

        let fleetURL = dir.appendingPathComponent("fleet/fleet.json")
        try FileManager.default.createDirectory(
            at: fleetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fleet = """
        {
          "version": 1,
          "bots": [
            {"name": "chief", "sessionId": "bot-chief-session", "status": "active"},
            {"name": "alpha", "sessionId": "bot-alpha-session", "status": "active"}
          ]
        }
        """
        try Data(fleet.utf8).write(to: fleetURL)

        // The voice input config lets `startVoiceRecording` run with the
        // fake recorder (the recording flow removes the composer editor).
        let state = """
        {
          "version": 2,
          "voiceInput": {
            "endpointURL": "https://api.example.com/v1/audio/transcriptions",
            "model": "whisper-1"
          }
        }
        """
        try Data(state.utf8).write(to: dir.appendingPathComponent("state.json"))

        viewModel = FleetViewModel(
            store: StateStore(url: dir.appendingPathComponent("state.json")),
            rosterService: RosterService(
                fleetFile: FleetFile(agentDirectory: dir), lister: daemon
            ),
            attacher: daemon,
            sender: daemon,
            voiceRecorder: FakeCaretRecorder()
        )

        let size = CGSize(width: 850, height: 540)
        window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.titled], backing: .buffered, defer: true
        )
        host = NSHostingView(rootView: HostedComposerPane(viewModel: viewModel))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
    }

    func close() {
        viewModel.stop()
        window.orderOut(nil)
        try? FileManager.default.removeItem(at: dir)
    }

    /// Loads the roster, selects the fixture session and waits for the
    /// attach that makes the composer send-capable.
    func selectSession() async throws {
        await viewModel.refreshNow()
        viewModel.setVisibleList(.sessions)
        viewModel.select(key)
        try await eventually { viewModel.connectionState == .attached }
    }

    /// The composer's backing text view, when the editor is on screen.
    func findComposerTextView() -> ComposerTextView? {
        findComposerTextView(in: host)
    }

    /// Press Return the way AppKit does: the `insertNewline:` command
    /// selector delivered to the editor's delegate — the exact path the
    /// composer's Return handling (popover accept vs send) is wired to.
    /// (The delegate consumes the command, so no newline is inserted.)
    func pressReturn(on textView: ComposerTextView) throws {
        let coordinator = try #require(
            textView.delegate as? ComposerTextEditor.Coordinator,
            "the hosted editor's delegate is its coordinator"
        )
        let consumed = coordinator.textView(
            textView, doCommandBy: NSSelectorFromString("insertNewline:")
        )
        #expect(consumed, "the composer must consume the Return command")
    }

    func requireComposerTextView() throws -> ComposerTextView {
        try #require(findComposerTextView())
    }

    private func findComposerTextView(in view: NSView) -> ComposerTextView? {
        if let composer = view as? ComposerTextView { return composer }
        for subview in view.subviews {
            if let found = findComposerTextView(in: subview) { return found }
        }
        return nil
    }

    /// All accessibility text in the hosted pane (the popover's header
    /// "Mention a bot" is how the tests see the mention popover).
    func paneText() -> String {
        let app = NSApplication.shared
        // Match the wake-failure hosted tests: no VoiceOver needed.
        let enhancedUI = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let priorEnhancedUI = app.accessibilityAttributeValue(enhancedUI) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhancedUI)
        defer { app.accessibilitySetValue(priorEnhancedUI, forAttribute: enhancedUI) }
        return accessibilityText(in: accessibilityNodes(in: host)).joined(separator: "\n")
    }

    func eventually(_ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await condition())
    }

    func eventuallyValue<T>(_ value: @MainActor () -> T?) async throws -> T {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if let value = value() { return value }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try #require(value())
    }

    private func accessibilityText(in nodes: [NSObject]) -> [String] {
        nodes.flatMap { node in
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
}

/// The hosted main pane, mirroring the wake-failure tests' `HostedPane`.
private struct HostedComposerPane: View {
    let viewModel: FleetViewModel
    @FocusState private var focus: AppFocusTarget?
    @State private var newSessionFlow = NewSessionFlow()
    @State private var rebirthDialog = RebirthDialog()
    @State private var commandKeyMonitor = CommandKeyMonitor()
    @State private var voiceClipPlayer = VoiceClipPlayer()
    @State private var focusState = WindowFocusState()

    var body: some View {
        QuietInstrumentMainPaneView(context: SkinRootContext(
            viewModel: viewModel, newSessionFlow: newSessionFlow, rebirthDialog: rebirthDialog,
            showRebirthConfirmation: {}, commandKeyMonitor: commandKeyMonitor,
            voiceClipPlayer: voiceClipPlayer, focusState: focusState, appFocus: $focus
        ), composerPopoverOpen: .constant(false))
        .frame(width: 850, height: 540)
    }
}

/// Lists the two fleet bots (online) plus the selected session, attaches
/// the selected session, and refuses every send — so a clean composer
/// submit keeps the draft and surfaces the error line, while the corrupted
/// mention accept (the #449 bug) never reaches `send` at all.
private actor CaretSyncDaemon: SessionLister, SessionAttacher, SessionSender {
    static let selectedID = "caret-session-beta"
    static let selectedFile = "/tmp/caret-session-beta.jsonl"

    private(set) var sentMessages: [String] = []

    func listSessions() async throws -> [DaemonSessionInfo] {
        [
            DaemonSessionInfo(
                activeSessionId: "bot-chief-live", sessionId: "bot-chief-session", name: "chief",
                hasLiveWorker: true, sessionFile: "/tmp/bot-chief.jsonl"
            ),
            DaemonSessionInfo(
                activeSessionId: "bot-alpha-live", sessionId: "bot-alpha-session", name: "alpha",
                hasLiveWorker: true, sessionFile: "/tmp/bot-alpha.jsonl"
            ),
            DaemonSessionInfo(
                activeSessionId: Self.selectedID, sessionId: Self.selectedID, name: "Fixture beta",
                activity: "idle", hasLiveWorker: true, sessionFile: Self.selectedFile
            ),
        ]
    }

    func attach(
        activeSessionId: String, resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        AttachResult(snapshot: DaemonSnapshot(
            activeSessionId: activeSessionId, sessionFile: Self.selectedFile,
            snapshot: .object(["state": .object(["status": .string("idle")])]),
            messages: [], lastEventSequence: 1, lastEventGeneration: "g1", chunkCount: 1
        ), handle: CaretSyncAttachment())
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        sentMessages.append(message)
        throw DaemonClient.ClientError.daemonRefusal("send", "Fixture send refused")
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        throw DaemonClient.ClientError.daemonRefusal("create", "Fixture open refused")
    }
}

private struct CaretSyncAttachment: AttachedSessionHandle {
    func startDeliveringEvents() {}
    func detach() async {}
}

/// Records to real temporary files (the cancel path deletes them) without
/// touching a microphone.
@MainActor private final class FakeCaretRecorder: VoiceRecording {
    private var current: URL?

    func startRecording() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pf-caret-rec-\(UUID().uuidString).wav")
        try Data([0]).write(to: url)
        current = url
        return url
    }

    func stopRecording() throws -> URL {
        guard let current else { throw VoiceInputError.notConfigured }
        return current
    }

    func cancelRecording() {
        if let url = current {
            try? FileManager.default.removeItem(at: url)
        }
        current = nil
    }
}
