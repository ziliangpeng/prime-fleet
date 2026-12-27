import AppKit
import FleetCore
import SwiftUI
import Testing
@testable import PrimeFleet

/// The subagent task card's initial expansion (issue #457): the
/// unloaded-child summary page renders the full task card without a
/// disclosure click (its requirement), while the loaded-child transcript
/// card keeps the collapsed default. Rendered through NSHostingView
/// accessibility like the sidebar and wake-failure suites; all daemon data
/// is fake.
private let summaryTaskText = "Fake task for the summary page."
private let summaryTaskTextB = "Fake task for the second child."

@Suite @MainActor struct QuietChildSummaryCardTests {

    @Test func summaryPageRendersTheTaskTextWithoutADisclosureClick() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pf-summary-card-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let daemon = SummaryDaemon()
        let viewModel = FleetViewModel(
            store: StateStore(url: dir.appendingPathComponent("state.json")),
            rosterService: RosterService(fleetFile: FleetFile(agentDirectory: dir), lister: daemon),
            attacher: daemon, sender: daemon
        )
        defer { viewModel.stop() }
        await viewModel.refreshNow()
        viewModel.setVisibleList(.sessions)
        viewModel.select("fake-root")
        try #require(viewModel.selectedSubagentTree != nil)

        // Select the unloaded child: the main pane shows its summary page.
        viewModel.selectSubagentNode("fake-child")
        let child = try #require(viewModel.viewedSubagentChild)
        try #require(!child.workerLoaded)
        try #require(child.taskText == summaryTaskText)

        let (window, host) = hostedPane(viewModel: viewModel)
        defer { window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()

        // The full task card shows without any disclosure press.
        #expect(accessibilityText(in: host).contains(summaryTaskText))
    }

    @Test func transcriptTaskCardStartsCollapsedAndExpandsOnPress() async throws {
        let (window, host) = hostedCard(text: "Fake task for the transcript.")
        defer { window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()

        // The default card starts collapsed: the task text stays hidden
        // behind the disclosure until it is pressed.
        #expect(!accessibilityText(in: host).contains("Fake task for the transcript."))
        let disclosure = try #require(
            accessibilityNodes(in: host).first {
                accessibilityObject($0, "accessibilityRole") as? String == NSAccessibility.Role.button.rawValue
                    && accessibilityObject($0, "accessibilityLabel") as? String == "task prompt"
            }
        )
        let press = NSSelectorFromString("accessibilityPerformPress")
        try #require(disclosure.responds(to: press))
        typealias Press = @convention(c) (AnyObject, Selector) -> ObjCBool
        #expect(unsafeBitCast(disclosure.method(for: press), to: Press.self)(disclosure, press).boolValue)

        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if accessibilityText(in: host).contains("Fake task for the transcript.") { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(accessibilityText(in: host).contains("Fake task for the transcript."))
    }

    @Test func collapsingOneUnloadedChildsCardDoesNotCollapseTheNextChildsSummary() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pf-summary-card-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let daemon = SummaryDaemon()
        let viewModel = FleetViewModel(
            store: StateStore(url: dir.appendingPathComponent("state.json")),
            rosterService: RosterService(fleetFile: FleetFile(agentDirectory: dir), lister: daemon),
            attacher: daemon, sender: daemon
        )
        defer { viewModel.stop() }
        await viewModel.refreshNow()
        viewModel.setVisibleList(.sessions)
        viewModel.select("fake-root")
        try #require(viewModel.selectedSubagentTree != nil)

        // One hosted pane lives across the whole test: switching from child
        // A to child B re-renders the same view tree, which is exactly the
        // path where the card's @State can survive (issue #457).
        viewModel.selectSubagentNode("fake-child")
        try #require(viewModel.viewedSubagentChild?.taskText == summaryTaskText)
        let (window, host) = hostedPane(viewModel: viewModel)
        defer { window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()
        try #require(
            await waitForAccessibility(host) { accessibilityText(in: $0).contains(summaryTaskText) }
        )

        // Collapse child A's card; its task text hides behind the disclosure.
        let disclosure = try #require(
            accessibilityNodes(in: host).first {
                accessibilityObject($0, "accessibilityRole") as? String == NSAccessibility.Role.button.rawValue
                    && accessibilityObject($0, "accessibilityLabel") as? String == "task prompt"
            }
        )
        let press = NSSelectorFromString("accessibilityPerformPress")
        try #require(disclosure.responds(to: press))
        typealias Press = @convention(c) (AnyObject, Selector) -> ObjCBool
        #expect(unsafeBitCast(disclosure.method(for: press), to: Press.self)(disclosure, press).boolValue)
        try #require(
            await waitForAccessibility(host) { !accessibilityText(in: $0).contains(summaryTaskText) }
        )

        // Selecting the next unloaded child shows its own page with its own
        // task card expanded — A's collapsed state must not carry over.
        viewModel.selectSubagentNode("fake-child-b")
        try #require(viewModel.viewedSubagentChild?.taskText == summaryTaskTextB)
        try #require(
            await waitForAccessibility(host) { accessibilityText(in: $0).contains(summaryTaskTextB) }
        )
        #expect(!accessibilityText(in: host).contains(summaryTaskText))
    }

    /// Poll the hosted view's accessibility text until `condition` holds
    /// (bounded, like the expand-on-press wait above).
    private func waitForAccessibility(
        _ host: NSView, timeout: TimeInterval = 10, _ condition: (NSView) -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(Int(timeout))
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if condition(host) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition(host)
    }

    // MARK: - Fixtures

    private struct SummaryDaemon: SessionLister, SessionAttacher, SessionSender {
        func listSessions() async throws -> [DaemonSessionInfo] {
            [
                DaemonSessionInfo(
                    activeSessionId: "fake-root", sessionId: "fake-root", name: "Fixture root",
                    sessionFile: "/tmp/pf-summary-root.jsonl"
                ),
                DaemonSessionInfo(
                    activeSessionId: "fake-child", sessionId: "fake-child", name: "Fixture worker",
                    hasLiveWorker: false, lastActivityAt: Date(timeIntervalSince1970: 1_700_000_050),
                    rlmDepth: 1, firstMessage: summaryTaskText,
                    sessionFile: "/tmp/pf-summary-child.jsonl",
                    parentSessionPath: "/tmp/pf-summary-root.jsonl",
                    createdAt: Date(timeIntervalSince1970: 1_700_000_000)
                ),
                DaemonSessionInfo(
                    activeSessionId: "fake-child-b", sessionId: "fake-child-b", name: "Fixture worker B",
                    hasLiveWorker: false, lastActivityAt: Date(timeIntervalSince1970: 1_700_000_050),
                    rlmDepth: 1, firstMessage: summaryTaskTextB,
                    sessionFile: "/tmp/pf-summary-child-b.jsonl",
                    parentSessionPath: "/tmp/pf-summary-root.jsonl",
                    createdAt: Date(timeIntervalSince1970: 1_700_000_000)
                ),
            ]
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
    }

    // MARK: - Hosting and accessibility

    private func hostedPane(viewModel: FleetViewModel) -> (NSWindow, NSHostingView<HostedChildPane>) {
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: CGSize(width: 700, height: 500)),
            styleMask: [.titled], backing: .buffered, defer: true
        )
        let host = NSHostingView(rootView: HostedChildPane(viewModel: viewModel))
        window.contentView = host
        return (window, host)
    }

    private func hostedCard(text: String) -> (NSWindow, NSHostingView<QuietTaskCard>) {
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: CGSize(width: 400, height: 200)),
            styleMask: [.titled], backing: .buffered, defer: true
        )
        let host = NSHostingView(rootView: QuietTaskCard(text: text))
        window.contentView = host
        return (window, host)
    }

    private func accessibilityText(in host: NSView) -> [String] {
        enableAccessibilityTree()
        return accessibilityNodes(in: host).flatMap { node in
            [accessibilityObject(node, "accessibilityLabel"), accessibilityObject(node, "accessibilityValue")]
                .compactMap { $0 as? String }
        }
    }

    private func enableAccessibilityTree() {
        // Match the existing sidebar AX test: no VoiceOver or visible window
        // is required once the accessibility tree is enabled.
        let app = NSApplication.shared
        let enhancedUI = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        app.accessibilitySetValue(true, forAttribute: enhancedUI)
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

private struct HostedChildPane: View {
    let viewModel: FleetViewModel

    @FocusState private var focus: AppFocusTarget?
    @State private var newSessionFlow = NewSessionFlow()
    @State private var rebirthDialog = RebirthDialog()
    @State private var commandKeyMonitor = CommandKeyMonitor()
    @State private var voiceClipPlayer = VoiceClipPlayer()
    @State private var focusState = WindowFocusState()

    var body: some View {
        QuietInstrumentChildPaneView(context: SkinRootContext(
            viewModel: viewModel, newSessionFlow: newSessionFlow, rebirthDialog: rebirthDialog,
            showRebirthConfirmation: {}, commandKeyMonitor: commandKeyMonitor,
            voiceClipPlayer: voiceClipPlayer, focusState: focusState, appFocus: $focus
        ))
    }
}
