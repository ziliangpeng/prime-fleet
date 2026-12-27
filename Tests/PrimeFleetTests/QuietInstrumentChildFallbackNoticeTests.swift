import AppKit
import FleetCore
import SwiftUI
import Testing
@testable import PrimeFleet

@Suite @MainActor struct QuietInstrumentChildFallbackNoticeTests {
    @Test func missingChildNoticeRendersAtEitherDestinationAndDoesNotFollowNavigation() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pf-child-fallback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let daemon = ChildFallbackFixtureDaemon()
        let store = StateStore(url: dir.appendingPathComponent("state.json"))
        try store.save(AppState(sessionsList: .init(selected: "fixture-root"), sidebarList: .sessions))
        let vm = FleetViewModel(
            store: store,
            rosterService: RosterService(fleetFile: FleetFile(agentDirectory: dir), lister: daemon),
            attacher: daemon, sender: daemon
        )
        defer { vm.stop() }
        await vm.refreshNow()
        vm.selectSubagentNode("fixture-grandchild")
        try #require(vm.viewedSubagentChild?.id == "fixture-grandchild")

        await daemon.remove("fixture-grandchild")
        await vm.refreshNow()
        try #require(vm.viewedSubagentChild?.id == "fixture-parent")
        let nestedNotice = try #require(vm.childViewNotice)
        #expect(paneText(vm).contains(nestedNotice))

        vm.selectSubagentNode("fixture-sibling")
        try #require(vm.viewedSubagentChild?.id == "fixture-sibling")
        #expect(!paneText(vm).contains(nestedNotice))
        vm.selectSubagentNode("fixture-parent")
        #expect(!paneText(vm).contains(nestedNotice))

        await daemon.remove("fixture-parent")
        await vm.refreshNow()
        try #require(!vm.isViewingSubagentChild)
        try #require(vm.selectedEntry?.key == "fixture-root")
        let rootNotice = try #require(vm.childViewNotice)
        #expect(paneText(vm).contains(rootNotice))

        vm.selectSubagentNode("fixture-sibling")
        #expect(!paneText(vm).contains(rootNotice))
        vm.goToParentSubagentNode()
        #expect(!paneText(vm).contains(rootNotice))
    }

    private func paneText(_ vm: FleetViewModel) -> [String] {
        let app = NSApplication.shared
        let enhancedUI = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let prior = app.accessibilityAttributeValue(enhancedUI) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhancedUI)
        defer { app.accessibilitySetValue(prior, forAttribute: enhancedUI) }

        let size = CGSize(width: 850, height: 540)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: true)
        let host = NSHostingView(rootView: HostedPane(viewModel: vm).frame(width: size.width, height: size.height))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil) }
        return accessibilityText(in: host)
    }

    private func accessibilityText(in node: NSObject) -> [String] {
        func attribute(_ name: String) -> AnyObject? {
            let selector = NSSelectorFromString(name)
            guard node.responds(to: selector) else { return nil }
            return node.perform(selector)?.takeUnretainedValue()
        }
        let text = [attribute("accessibilityLabel"), attribute("accessibilityValue")].compactMap { $0 as? String }
        let children = attribute("accessibilityChildren") as? [NSObject] ?? []
        return text + children.flatMap { accessibilityText(in: $0) }
    }
}

private struct HostedPane: View {
    let viewModel: FleetViewModel
    @FocusState private var focus: AppFocusTarget?

    var body: some View {
        QuietInstrumentMainPaneView(context: SkinRootContext(
            viewModel: viewModel, newSessionFlow: NewSessionFlow(), rebirthDialog: RebirthDialog(),
            showRebirthConfirmation: {}, commandKeyMonitor: CommandKeyMonitor(),
            voiceClipPlayer: VoiceClipPlayer(), focusState: WindowFocusState(), appFocus: $focus
        ), composerPopoverOpen: .constant(false))
    }
}

private actor ChildFallbackFixtureDaemon: SessionLister, SessionAttacher, SessionSender {
    private var rows = [
        ChildFallbackFixtureDaemon.row("fixture-root", depth: 0),
        ChildFallbackFixtureDaemon.row("fixture-parent", depth: 1, parent: "fixture-root"),
        ChildFallbackFixtureDaemon.row("fixture-grandchild", depth: 2, parent: "fixture-parent"),
        ChildFallbackFixtureDaemon.row("fixture-sibling", depth: 1, parent: "fixture-root"),
    ]

    private static func row(_ id: String, depth: Int, parent: String? = nil) -> DaemonSessionInfo {
        DaemonSessionInfo(activeSessionId: id, sessionId: id, name: id, rlmDepth: depth,
                          sessionFile: "/tmp/\(id).jsonl", parentSessionPath: parent.map { "/tmp/\($0).jsonl" })
    }

    func remove(_ id: String) { rows.removeAll { $0.activeSessionId == id } }
    func listSessions() async throws -> [DaemonSessionInfo] { rows }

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
