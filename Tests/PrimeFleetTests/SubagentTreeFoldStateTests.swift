import AppKit
import FleetCore
import SwiftUI
import Testing
@testable import PrimeFleet

/// Quiet-fold expansion state in the subagent tree panel (issue #452): the
/// fold is keyed by the parent's durable session id, so the live→durable
/// row-key flip when a viewed worker unloads cannot collapse an open fold
/// (the summary-view path). Rendered through NSHostingView accessibility
/// like the sidebar and wake-failure suites; all daemon data is fake.
@Suite @MainActor struct SubagentTreeFoldStateTests {
    private static let foldLabel = "1 finished, direct subagents of Fixture worker"

    @Test func expandedFoldSurvivesTheViewedWorkersLiveToDurableRowKeyFlip() async throws {
        let app = NSApplication.shared
        // Match the existing sidebar AX test: no VoiceOver or visible window
        // is required once the accessibility tree is enabled.
        let enhancedUI = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let priorEnhancedUI = app.accessibilityAttributeValue(enhancedUI) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhancedUI)
        defer { app.accessibilitySetValue(priorEnhancedUI, forAttribute: enhancedUI) }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pf-fold-state-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let daemon = FoldDaemon()
        let store = StateStore(url: dir.appendingPathComponent("state.json"))
        try store.save(AppState(sessionsList: .init(selected: "fake-root"), sidebarList: .sessions))
        let viewModel = FleetViewModel(
            store: store,
            rosterService: RosterService(fleetFile: FleetFile(agentDirectory: dir), lister: daemon),
            attacher: daemon, sender: daemon
        )
        defer { viewModel.stop() }
        await viewModel.refreshNow()
        viewModel.setVisibleList(.sessions)
        viewModel.select("fake-root")
        try #require(viewModel.selectedSubagentTree != nil)

        // View the live worker: running, so its finished grandchild sits
        // behind a quiet fold keyed by the worker's live row key.
        viewModel.selectSubagentNode("fake-mid-live")
        try #require(viewModel.viewedSubagentChild?.id == "fake-mid-live")

        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: CGSize(width: 340, height: 600)),
            styleMask: [.titled], backing: .buffered, defer: true
        )
        let host = NSHostingView(rootView: HostedInspector(
            viewModel: viewModel, placement: .trailing, maxTopHeight: 300
        ))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil) }

        // Expand the fold through its rendered disclosure button.
        try #require(foldButton(in: host) != nil)
        #expect(foldValue(in: host) == "Collapsed")
        try pressFold(in: host)
        try await requireEventually {
            host.layoutSubtreeIfNeeded()
            return self.foldValue(in: host) == "Expanded"
        }
        #expect(accessibilityText(in: host).contains("Fixture quiet worker"))

        // The viewed worker unloads: its row key flips from the live id to
        // the durable id and the main pane falls back to the summary page —
        // the open fold must stay expanded on the durable key.
        daemon.setRows([FoldDaemon.rootRow, FoldDaemon.midRow(online: false), FoldDaemon.leafRow])
        await viewModel.refreshNow()
        try await requireEventually {
            viewModel.viewedSubagentChild?.id == "fake-mid-durable"
                && viewModel.viewedSubagentChild?.workerLoaded == false
        }
        host.layoutSubtreeIfNeeded()
        #expect(foldValue(in: host) == "Expanded")
        #expect(accessibilityText(in: host).contains("Fixture quiet worker"))
    }

    // MARK: - Fixtures

    private final class FoldDaemon: SessionLister, SessionAttacher, SessionSender, @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [DaemonSessionInfo] = [rootRow, midRow(online: true), leafRow]

        func setRows(_ rows: [DaemonSessionInfo]) {
            lock.withLock { self.rows = rows }
        }

        func listSessions() async throws -> [DaemonSessionInfo] {
            lock.withLock { rows }
        }

        func attach(
            activeSessionId: String, resumeCursor: ResumeCursor?,
            onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
            onDisconnect: @escaping @Sendable () -> Void
        ) async throws -> AttachResult {
            throw DaemonClient.ClientError.daemonRefusal("attach", "Offline fixture")
        }

        func send(activeSessionId: String, message: String, mode: SendMode) async throws {
            throw DaemonClient.ClientError.daemonRefusal("send", "Offline fixture")
        }

        func openSavedSession(sessionPath: String) async throws -> String {
            throw DaemonClient.ClientError.daemonRefusal("create", "Offline fixture")
        }

        static let rootRow = DaemonSessionInfo(
            activeSessionId: "fake-root", sessionId: "fake-root", name: "Fixture root",
            sessionFile: "/tmp/pf-fold-root.jsonl"
        )

        /// The viewed worker: its row key is the live id while loaded and
        /// the durable id once unloaded (issue #452's flip).
        static func midRow(online: Bool) -> DaemonSessionInfo {
            DaemonSessionInfo(
                activeSessionId: online ? "fake-mid-live" : "fake-mid-durable",
                sessionId: "fake-mid-durable", name: "Fixture worker",
                activity: online ? "working" : nil, hasLiveWorker: online,
                lastActivityAt: Date(timeIntervalSince1970: 1_700_000_050),
                rlmDepth: 1, sessionFile: "/tmp/pf-fold-mid.jsonl",
                parentSessionPath: "/tmp/pf-fold-root.jsonl",
                createdAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
        }

        static let leafRow = DaemonSessionInfo(
            activeSessionId: "fake-leaf", sessionId: "fake-leaf", name: "Fixture quiet worker",
            lastActivityAt: Date(timeIntervalSince1970: 1_700_000_100),
            rlmDepth: 2, sessionFile: "/tmp/pf-fold-leaf.jsonl",
            parentSessionPath: "/tmp/pf-fold-mid.jsonl",
            createdAt: Date(timeIntervalSince1970: 1_700_000_010)
        )
    }

    // MARK: - Hosting and accessibility

    private func requireEventually(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }

    private func foldButton(in host: NSHostingView<HostedInspector>) -> NSObject? {
        accessibilityNodes(in: host).first {
            accessibilityObject($0, "accessibilityRole") as? String == NSAccessibility.Role.button.rawValue
                && accessibilityObject($0, "accessibilityLabel") as? String == Self.foldLabel
        }
    }

    private func foldValue(in host: NSHostingView<HostedInspector>) -> String? {
        foldButton(in: host).flatMap { accessibilityObject($0, "accessibilityValue") as? String }
    }

    private func pressFold(in host: NSHostingView<HostedInspector>) throws {
        let fold = try #require(foldButton(in: host))
        let press = NSSelectorFromString("accessibilityPerformPress")
        try #require(fold.responds(to: press))
        typealias Press = @convention(c) (AnyObject, Selector) -> ObjCBool
        #expect(unsafeBitCast(fold.method(for: press), to: Press.self)(fold, press).boolValue)
    }

    private func accessibilityText(in host: NSHostingView<HostedInspector>) -> [String] {
        accessibilityNodes(in: host).flatMap { node in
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

private struct HostedInspector: View {
    let viewModel: FleetViewModel
    let placement: InspectorPlacement
    let maxTopHeight: CGFloat

    @FocusState private var focus: AppFocusTarget?
    @State private var newSessionFlow = NewSessionFlow()
    @State private var rebirthDialog = RebirthDialog()
    @State private var commandKeyMonitor = CommandKeyMonitor()
    @State private var voiceClipPlayer = VoiceClipPlayer()
    @State private var focusState = WindowFocusState()

    var body: some View {
        QuietInstrumentInspectorView(
            context: SkinRootContext(
                viewModel: viewModel, newSessionFlow: newSessionFlow,
                rebirthDialog: rebirthDialog, showRebirthConfirmation: {},
                commandKeyMonitor: commandKeyMonitor, voiceClipPlayer: voiceClipPlayer,
                focusState: focusState, appFocus: $focus
            ),
            placement: placement,
            maxTopHeight: maxTopHeight
        )
    }
}
