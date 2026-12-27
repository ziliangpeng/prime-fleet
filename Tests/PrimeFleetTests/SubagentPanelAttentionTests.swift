import AppKit
import FleetCore
import SwiftUI
import Testing
@testable import PrimeFleet

@Suite(.serialized) @MainActor struct SubagentPanelAttentionTests {
    @Test func panelAlreadyOpenWhenFirstRosterArrives() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.show()
        try await waitUntil { fixture.didAppear }
        try #require(fixture.viewModel.isSubagentPanelVisible)
        try #require(fixture.viewModel.selectedKey == nil)
        #expect(fixture.store.load().subagentSeenFailedChildren.isEmpty)

        await fixture.viewModel.refreshNow()

        try #require(fixture.viewModel.selectedKey == "root-alpha")
        try #require(fixture.viewModel.selectedSubagentTree?.errorDescendants.count == 1)
        try await waitUntil { !fixture.viewModel.hasUnopenedSubagentFailure("root-alpha") }
        #expect(fixture.viewModel.selectedSubagentLineInfo?.hasUnopenedFailure == false)
        #expect(fixture.store.load().subagentSeenFailedChildren["root-alpha"] == ["child-alpha"])
        #expect(fixture.viewModel.hasUnopenedSubagentFailure("root-beta"))
    }

    @Test func switchingRootsClearsTheNewRootWhilePanelStaysOpen() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        await fixture.viewModel.refreshNow()
        try #require(fixture.viewModel.selectedKey == "root-alpha")
        fixture.show()
        try await waitUntil { !fixture.viewModel.hasUnopenedSubagentFailure("root-alpha") }
        try #require(fixture.viewModel.hasUnopenedSubagentFailure("root-beta"))

        fixture.viewModel.select("root-beta")

        try #require(fixture.viewModel.selectedKey == "root-beta")
        #expect(fixture.viewModel.isSubagentPanelVisible)
        try await waitUntil { !fixture.viewModel.hasUnopenedSubagentFailure("root-beta") }
        #expect(fixture.store.load().subagentSeenFailedChildren["root-beta"] == ["child-beta"])
    }

    @Test(arguments: [false, true])
    func hiddenSubagentsKeepTheDotUntilShown(showBTW: Bool) async throws {
        let fixture = try Fixture(showBTW: showBTW)
        if !showBTW { fixture.viewModel.setSubagentPanelVisible(false) }
        defer { fixture.close() }
        fixture.show()
        try await waitUntil { fixture.didAppear }
        await fixture.viewModel.refreshNow()
        fixture.viewModel.select("root-beta")
        fixture.window.contentView?.layoutSubtreeIfNeeded()

        try #require(fixture.viewModel.selectedKey == "root-beta")
        #expect(fixture.viewModel.isSubagentPanelVisible == showBTW)
        #expect(fixture.viewModel.hasUnopenedSubagentFailure("root-alpha"))
        #expect(fixture.viewModel.hasUnopenedSubagentFailure("root-beta"))
        #expect(fixture.store.load().subagentSeenFailedChildren.isEmpty)

        if showBTW {
            fixture.viewModel.rightInspectorTab = .subagents
        } else {
            fixture.viewModel.setSubagentPanelVisible(true)
        }
        try await waitUntil { !fixture.viewModel.hasUnopenedSubagentFailure("root-beta") }
        #expect(fixture.viewModel.hasUnopenedSubagentFailure("root-alpha"))
    }

    private func waitUntil(
        sourceLocation: SourceLocation = #_sourceLocation, _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), sourceLocation: sourceLocation)
    }

    @MainActor private final class Fixture {
        let dir: URL
        let store: StateStore
        let viewModel: FleetViewModel
        let window: NSWindow
        private(set) var didAppear = false

        init(showBTW: Bool = false) throws {
            dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("pf-panel-attention-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            store = StateStore(url: dir.appendingPathComponent("state.json"))
            try store.save(AppState(sessionsList: .init(selected: "root-alpha"), sidebarList: .sessions,
                                    sideQuestionLayoutMode: showBTW ? .panel : .inline))
            let daemon = FixtureDaemon()
            viewModel = FleetViewModel(
                store: store, rosterService: RosterService(fleetFile: FleetFile(agentDirectory: dir), lister: daemon),
                attacher: daemon, sender: daemon
            )
            if showBTW { viewModel.rightInspectorTab = .btw }

            _ = NSApplication.shared
            let size = CGSize(width: 1000, height: 560)
            window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
        }

        func show() {
            window.contentView = NSHostingView(rootView: HostedRoot(viewModel: viewModel)
                .onAppear { [weak self] in self?.didAppear = true })
            window.orderBack(nil)
        }

        func close() {
            window.orderOut(nil)
            viewModel.stop()
            try? FileManager.default.removeItem(at: dir)
        }
    }
}

private struct HostedRoot: View {
    let viewModel: FleetViewModel
    @FocusState private var focus: AppFocusTarget?
    @State private var newSessionFlow = NewSessionFlow()
    @State private var rebirthDialog = RebirthDialog()
    @State private var commandKeyMonitor = CommandKeyMonitor()
    @State private var voiceClipPlayer = VoiceClipPlayer()
    @State private var focusState = WindowFocusState()

    var body: some View {
        QuietInstrumentRootView(context: SkinRootContext(
            viewModel: viewModel, newSessionFlow: newSessionFlow, rebirthDialog: rebirthDialog,
            showRebirthConfirmation: {}, commandKeyMonitor: commandKeyMonitor,
            voiceClipPlayer: voiceClipPlayer, focusState: focusState, appFocus: $focus
        ))
    }
}

private struct FixtureDaemon: SessionLister, SessionAttacher, SessionSender {
    func send(activeSessionId: String, message: String, mode: SendMode) async throws {
        throw DaemonClient.ClientError.daemonRefusal("send", "Offline fixture")
    }

    func openSavedSession(sessionPath: String) async throws -> String {
        throw DaemonClient.ClientError.daemonRefusal("create", "Offline fixture")
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        ["alpha", "beta"].flatMap { label in
            [
                DaemonSessionInfo(activeSessionId: "root-\(label)", sessionId: "root-\(label)", name: "Fixture \(label)",
                                  hasLiveWorker: false, rlmDepth: 0, sessionFile: "/tmp/pf-root-\(label).jsonl"),
                DaemonSessionInfo(activeSessionId: "child-\(label)", sessionId: "child-\(label)", name: "Fixture worker",
                                  hasLiveWorker: false, lastActivityAt: Date(timeIntervalSince1970: 1_700_000_000),
                                  rlmDepth: 1, sessionFile: "/tmp/pf-child-\(label).jsonl",
                                  parentSessionPath: "/tmp/pf-root-\(label).jsonl", taskState: "error"),
            ]
        }
    }

    func attach(
        activeSessionId: String, resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void, onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        throw DaemonClient.ClientError.daemonRefusal("attach", "Offline fixture")
    }
}
