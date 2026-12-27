import AppKit
import FleetCore
import SwiftUI
import Testing
@testable import PrimeFleet

@Suite @MainActor struct QuietInstrumentWakeFailureTests {
    enum Content: CaseIterable {
        case history, pendingOnly, empty
    }

    @Test(arguments: Content.allCases)
    func wakeFailureShowsRetryWithoutReplacingContent(content: Content) async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pf-wake-failure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let daemon = WakeFailureDaemon(hasHistory: content == .history)
        let vm = FleetViewModel(
            store: StateStore(url: dir.appendingPathComponent("state.json")),
            rosterService: RosterService(fleetFile: FleetFile(agentDirectory: dir), lister: daemon),
            attacher: daemon, sender: daemon
        )
        defer { vm.stop() }
        await vm.refreshNow()
        vm.setVisibleList(.sessions)
        vm.select(WakeFailureDaemon.selectedID)
        try await requireEventually { vm.connectionState == .attached }
        if content == .pendingOnly {
            // The fake accepts the message without echoing it into history.
            vm.currentDraft = "Pending fixture message"
            await vm.sendMessage()
        }

        await daemon.goOffline()
        await vm.refreshNow()
        try #require(vm.connectionState == .offline)
        await vm.wake(WakeFailureDaemon.selectedID)
        let reason = try #require(vm.wakeError(for: WakeFailureDaemon.selectedID))
        #expect(await daemon.openedPaths == [WakeFailureDaemon.selectedFile])
        #expect(vm.conversationItems.count == (content == .history ? 1 : 0))
        #expect(vm.currentPendingMessages.count == (content == .pendingOnly ? 1 : 0))

        try pressRenderedRetry(vm, reason: reason, content: content)
        try await requireEventually {
            await daemon.openedPaths.count >= 2 && !vm.isWaking(WakeFailureDaemon.selectedID)
        }
        #expect(await daemon.openedPaths == [WakeFailureDaemon.selectedFile, WakeFailureDaemon.selectedFile])
        #expect(vm.selectedKey == WakeFailureDaemon.selectedID)
        #expect(await daemon.sendCount == (content == .pendingOnly ? 1 : 0))
    }

    @Test func recoveredSessionDoesNotShowAnOldWakeFailureWhenOfflineAgain() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pf-wake-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let daemon = WakeFailureDaemon(hasHistory: true)
        let vm = FleetViewModel(
            store: StateStore(url: dir.appendingPathComponent("state.json")),
            rosterService: RosterService(fleetFile: FleetFile(agentDirectory: dir), lister: daemon),
            attacher: daemon, sender: daemon
        )
        defer { vm.stop() }
        let key = WakeFailureDaemon.selectedID
        await vm.refreshNow()
        vm.setVisibleList(.sessions)
        vm.select(key)
        try await requireEventually { vm.connectionState == .attached }
        let sessionID = try #require(vm.selectedEntry?.sessionId)
        try #require(vm.conversationItems.count == 1)

        await daemon.goOffline()
        await vm.refreshNow()
        try #require(vm.connectionState == .offline)
        await vm.wake(key)
        let reason = try #require(vm.wakeError(for: key))

        // The same worker is brought online by the roster, not by another wake.
        await daemon.goOnline()
        await vm.refreshNow()
        try await requireEventually { vm.connectionState == .attached }
        #expect(vm.selectedEntry?.sessionId == sessionID)
        #expect(vm.wakeError(for: key) == nil)

        await daemon.goOffline()
        await vm.refreshNow()
        try #require(vm.connectionState == .offline)
        #expect(vm.selectedEntry?.sessionId == sessionID)
        #expect(vm.wakeError(for: key) == nil)
        withPaneAccessibilityNodes(vm) { nodes in
            let text = accessibilityText(in: nodes)
            #expect(text.contains("Old fixture message"))
            #expect(!text.contains("Wake failed"))
            #expect(!text.contains(reason))
            #expect(retryButtons(in: nodes).isEmpty)
        }
        #expect(await daemon.openedPaths == [WakeFailureDaemon.selectedFile])
        #expect(await daemon.attachCount == 2)
        #expect(await daemon.sendCount == 0)
    }

    private func requireEventually(_ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await condition())
    }

    private func pressRenderedRetry(_ vm: FleetViewModel, reason: String, content: Content) throws {
        try withPaneAccessibilityNodes(vm) { nodes in
            let text = accessibilityText(in: nodes)
            #expect(text.contains("Wake failed"))
            #expect(text.contains(reason))
            #expect(text.contains("Old fixture message") == (content == .history), "Hosted pane AX text: \(text)")
            #expect(text.contains("Pending fixture message") == (content == .pendingOnly))
            #expect(!text.contains("No messages in this session yet."))
            let retries = retryButtons(in: nodes)
            try #require(retries.count == 1)
            let retry = try #require(retries.first)
            let press = NSSelectorFromString("accessibilityPerformPress")
            try #require(retry.responds(to: press))
            typealias Press = @convention(c) (AnyObject, Selector) -> ObjCBool
            #expect(unsafeBitCast(retry.method(for: press), to: Press.self)(retry, press).boolValue)
        }
    }

    private func withPaneAccessibilityNodes(
        _ vm: FleetViewModel, perform: ([NSObject]) throws -> Void
    ) rethrows {
        let app = NSApplication.shared
        // Match the existing sidebar AX test: no VoiceOver or visible window is required.
        let enhancedUI = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let priorEnhancedUI = app.accessibilityAttributeValue(enhancedUI) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhancedUI)
        defer { app.accessibilitySetValue(priorEnhancedUI, forAttribute: enhancedUI) }

        let size = CGSize(width: 850, height: 540)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: true)
        let host = NSHostingView(rootView: HostedPane(viewModel: vm).frame(width: size.width, height: size.height))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil) }

        try perform(accessibilityNodes(in: host))
    }

    private func accessibilityText(in nodes: [NSObject]) -> [String] {
        nodes.flatMap { node in
            [accessibilityObject(node, "accessibilityLabel"), accessibilityObject(node, "accessibilityValue")]
                .compactMap { $0 as? String }
        }
    }

    private func retryButtons(in nodes: [NSObject]) -> [NSObject] {
        nodes.filter {
            accessibilityObject($0, "accessibilityRole") as? String == NSAccessibility.Role.button.rawValue
                && accessibilityObject($0, "accessibilityLabel") as? String == "Retry"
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

private struct HostedPane: View {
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
    }
}

private actor WakeFailureDaemon: SessionLister, SessionAttacher, SessionSender {
    static let selectedID = "fake-session-beta"
    static let selectedFile = "/tmp/fake-session-beta.jsonl"
    let hasHistory: Bool
    private var isOnline = true
    private(set) var openedPaths: [String] = []
    private(set) var sendCount = 0
    private(set) var attachCount = 0

    init(hasHistory: Bool) { self.hasHistory = hasHistory }

    func goOffline() { isOnline = false }
    func goOnline() { isOnline = true }

    func listSessions() async throws -> [DaemonSessionInfo] {
        [
            DaemonSessionInfo(activeSessionId: "fake-session-alpha", sessionId: "fake-session-alpha",
                              name: "Fixture alpha", sessionFile: "/tmp/fake-session-alpha.jsonl"),
            DaemonSessionInfo(activeSessionId: Self.selectedID, sessionId: Self.selectedID, name: "Fixture beta",
                              activity: "idle", hasLiveWorker: isOnline, sessionFile: Self.selectedFile),
        ]
    }

    func attach(
        activeSessionId: String, resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        attachCount += 1
        let messages: [JSONValue] = hasHistory
            ? [.object(["role": .string("assistant"), "content": .array([
                .object(["type": .string("text"), "text": .string("Old fixture message")]),
            ])])]
            : []
        return AttachResult(snapshot: DaemonSnapshot(
            activeSessionId: activeSessionId, sessionFile: Self.selectedFile,
            snapshot: .object(["state": .object(["status": .string("idle")])]),
            messages: messages, lastEventSequence: 1, lastEventGeneration: "g1", chunkCount: 1
        ), handle: FixtureAttachment())
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws { sendCount += 1 }

    func openSavedSession(sessionPath: String) async throws -> String {
        openedPaths.append(sessionPath)
        throw DaemonClient.ClientError.daemonRefusal("create", "Fixture wake refused")
    }
}

private struct FixtureAttachment: AttachedSessionHandle {
    func startDeliveringEvents() {}
    func detach() async {}
}
