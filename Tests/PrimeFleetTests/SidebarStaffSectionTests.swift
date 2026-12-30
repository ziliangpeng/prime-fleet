import AppKit
import FleetCore
import SwiftUI
import Testing
@testable import PrimeFleet

// The Staff section heading above the fixed-bot rows (issue #362, requirements/ui/sidebar.md §2).

private func makeTempDir(_ prefix: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeFleetJSON(_ dir: URL, botsJSON: String) -> FleetFile {
    let url = dir.appendingPathComponent("fleet/fleet.json")
    try! FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    let payload = "{\"version\": 1, \"bots\": [\(botsJSON)]}"
    try! Data(payload.utf8).write(to: url)
    return FleetFile(url: url)
}

private func isoDate(_ raw: String) -> Date {
    ISO8601DateFormatter().date(from: raw)!
}

private final class StaticSessionLister: SessionLister, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [DaemonSessionInfo]

    init(sessions: [DaemonSessionInfo]) {
        self.sessions = sessions
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        lock.withLock { sessions }
    }
}

private struct NoopSender: SessionSender {
    func send(activeSessionId: String, message: String, mode: SendMode) async throws {}
    func openSavedSession(sessionPath: String) async throws -> String { "" }
}

private struct NoopAttachedHandle: AttachedSessionHandle {
    func startDeliveringEvents() {}
    func detach() async {}
}

private struct NoopAttacher: SessionAttacher {
    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        AttachResult(
            snapshot: DaemonSnapshot(activeSessionId: activeSessionId, sessionFile: nil, snapshot: .object([:]), messages: [], lastEventSequence: 0, lastEventGeneration: "g0", chunkCount: 0),
            handle: NoopAttachedHandle()
        )
    }
}

@Suite @MainActor struct SidebarStaffSectionTests {
    /// Text or a label found in the rendered accessibility tree, with its frame.
    private struct RenderedText {
        let value: String
        let frame: CGRect
    }

    @Test func staffHeaderLabelsFixedRowsAbovePinnedSessionsAndRecent() async throws {
        let vm = try await makeViewModel(fixedBotNames: ["bot-beta", "bot-alpha"])
        defer { vm.stop() }
        let texts = try renderedStaticTexts(of: vm)

        let staff = try uniqueText("Staff", in: texts)
        let pinned = try uniqueText("Pinned", in: texts)
        let sessions = try uniqueText("Sessions", in: texts)
        let recent = try uniqueText("Recent", in: texts)

        // Screen coordinates grow upward: the Staff header sits above the
        // fixed rows, which sit above Pinned, Sessions, and Recent.
        #expect(staff.frame.minY > pinned.frame.maxY)
        #expect(pinned.frame.minY > sessions.frame.maxY)
        #expect(sessions.frame.minY > recent.frame.maxY)

        // The fixed rows keep the preference's order between Staff and Pinned.
        let beta = try uniqueText("bot-beta", in: texts)
        let alpha = try uniqueText("bot-alpha", in: texts)
        #expect(staff.frame.minY > beta.frame.maxY)
        #expect(beta.frame.minY > alpha.frame.maxY)
        #expect(alpha.frame.minY > pinned.frame.maxY)
    }

    @Test func staffHeaderIsExactlyOnePassiveLabel() async throws {
        let vm = try await makeViewModel(fixedBotNames: ["bot-beta"])
        defer { vm.stop() }
        let (texts, _, buttons) = try renderedTextAndLabels(of: vm)

        // Exactly one static text, spelled exactly "Staff" (the header helper's
        // plain title, same style as Sessions / Recent).
        #expect(texts.filter { $0.value == "Staff" }.count == 1)
        // Passive header: no button carries the Staff label or value.
        let buttonTexts = buttons.flatMap { [$0.label, $0.value] }
        #expect(!buttonTexts.contains("Staff"))
    }

    @Test func staffHeaderStaysAbsentWithoutFixedRowsWhileOtherSectionsRender() async throws {
        let vm = try await makeViewModel(fixedBotNames: [])
        defer { vm.stop() }
        let texts = try renderedStaticTexts(of: vm)

        #expect(!texts.contains { $0.value == "Staff" })
        _ = try uniqueText("Pinned", in: texts)
        _ = try uniqueText("Sessions", in: texts)
        _ = try uniqueText("Recent", in: texts)
        _ = try uniqueText("bot-pinned", in: texts)
        _ = try uniqueText("plain session", in: texts)
    }

    @Test func optedInLongRunningRowRendersInRecentWithoutASeparateHeader() async throws {
        let vm = try await makeViewModel(fixedBotNames: [], includeLongRunning: true)
        defer { vm.stop() }
        // The labeled bot name is an accessibility group, not a static text value.
        let rowLabel = "bot-long, Labels: long-running"
        func expectNoLongRunningRowOrHeader() throws {
            let sidebar = try renderedTextAndLabels(of: vm)
            #expect(!sidebar.texts.contains { ["Long Running", "bot-long"].contains($0.value) })
            #expect(!sidebar.labels.contains { $0.value == rowLabel })
            _ = try uniqueText("bot-alpha", in: sidebar.texts)
        }
        try expectNoLongRunningRowOrHeader()

        vm.setVisibleList(.longRunning)
        let longRunning = try #require(vm.visibleEntries.first { $0.key == "bot-long" })
        vm.setShownInBots(true, for: longRunning)
        #expect(vm.showsBotsBadge(longRunning))
        vm.setVisibleList(.bots)
        #expect(!vm.showsBotsBadge(longRunning))
        let optedIn = try renderedTextAndLabels(of: vm)
        #expect(!optedIn.texts.contains { $0.value == "Long Running" })
        let recent = try uniqueText("Recent", in: optedIn.texts)
        let newer = try uniqueText("bot-alpha", in: optedIn.texts)
        let added = try uniqueText(rowLabel, in: optedIn.labels)
        let older = try uniqueText("bot-beta", in: optedIn.texts)
        #expect(recent.frame.minY > newer.frame.maxY)
        #expect(newer.frame.minY > added.frame.maxY)
        #expect(added.frame.minY > older.frame.maxY)
        vm.setShownInBots(false, for: longRunning)
        try expectNoLongRunningRowOrHeader()
    }

    @Test func reportsAreIndentedBelowTheirManagerAndNameIt() async throws {
        let vm = try await makeViewModel(fixedBotNames: [], staffJSON: #"""
            {"name": "bot-alpha", "reportsTo": "bot-beta"}, {"name": "bot-beta", "title": "Coordinator", "reportsTo": null}
        """#)
        defer { vm.stop() }
        let app = NSApplication.shared
        let enhancedUI = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let priorEnhancedUI = app.accessibilityAttributeValue(enhancedUI) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhancedUI)
        defer { app.accessibilitySetValue(priorEnhancedUI, forAttribute: enhancedUI) }

        let host = try renderSidebar(vm)
        let names = accessibilityNodes(in: host).compactMap { node -> (label: String, frame: CGRect)? in
            guard let label = accessibilityObject(node, "accessibilityLabel") as? String else { return nil }
            return (label, accessibilityFrame(node))
        }
        let manager = try #require(names.first { $0.label == "bot-beta, Coordinator, 1 direct report" })
        let report = try #require(names.first { $0.label == "bot-alpha, Reports to bot-beta" })
        #expect(report.frame.maxY < manager.frame.minY)
        #expect(report.frame.minX - manager.frame.minX == QuietSidebarRow.indent(depth: 1))
    }

    @Test func staffBadgePrefixesTheNameAndFollowsRosterRefresh() async throws {
        let dir = makeTempDir("pf-staff-badge")
        defer { try? FileManager.default.removeItem(at: dir) }
        let vm = try await makeViewModel(fixedBotNames: [], staffJSON: #"""
            {"name": "bot-alpha", "badge": "[A]"}, {"name": "bot-beta"}
        """#, dir: dir)
        defer { vm.stop() }

        let before = try renderedStaticTexts(of: vm)
        _ = try uniqueText("[A] bot-alpha", in: before)
        _ = try uniqueText("bot-beta", in: before)

        try Data(#"""
            {"version": 1, "staff": [{"name": "bot-alpha", "badge": ""}, {"name": "bot-beta", "badge": 12}]}
        """#.utf8).write(to: dir.appendingPathComponent("fleet/staff.json"))
        #expect(await vm.refreshNow().failure == nil)

        let after = try renderedStaticTexts(of: vm)
        _ = try uniqueText("bot-alpha", in: after)
        _ = try uniqueText("bot-beta", in: after)
    }

    // MARK: - Fixtures

    /// A Bots-tab view model with two fixed bots, one pinned bot, one session
    /// opted into Bots, and one ordinary session row.
    private func makeViewModel(
        fixedBotNames: [String], staffJSON: String? = nil, includeLongRunning: Bool = false,
        dir: URL = makeTempDir("pf-staff-section")
    ) async throws -> FleetViewModel {
        let longRunningJSON = includeLongRunning ? #", {"name":"bot-long","sessionId":"s-long","status":"active","labels":["long-running"]}"# : ""
        let fleetFile = writeFleetJSON(dir, botsJSON: #"""
            {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
            {"name": "bot-beta", "sessionId": "s-beta", "status": "active"},
            {"name": "bot-pinned", "sessionId": "s-pinned", "status": "active"}
        """# + longRunningJSON)
        if let staffJSON {
            try Data("{\"version\": 1, \"staff\": [\(staffJSON)]}".utf8)
                .write(to: dir.appendingPathComponent("fleet/staff.json"))
        }
        let time = isoDate("2026-01-01T00:00:00Z")
        let lister = StaticSessionLister(sessions: [
            DaemonSessionInfo(activeSessionId: "w-alpha", sessionId: "s-alpha", hasLiveWorker: true, lastActivityAt: time),
            DaemonSessionInfo(activeSessionId: "w-plain", sessionId: "s-plain", name: "plain session", hasLiveWorker: true),
        ] + (includeLongRunning ? [
            DaemonSessionInfo(activeSessionId: "w-long", sessionId: "s-long", hasLiveWorker: true,
                              lastActivityAt: time.addingTimeInterval(-60)),
        ] : []))
        let store = StateStore(url: dir.appendingPathComponent("state.json"))
        var state = AppState(pinned: ["bot-pinned"])
        state.botsSessions = ["s-plain"]
        try store.save(state)
        let vm = FleetViewModel(
            store: store,
            rosterService: RosterService(fleetFile: fleetFile, lister: lister),
            attacher: NoopAttacher(),
            sender: NoopSender(),
            now: { time },
            sleep: { _ in throw CancellationError() },
            fixedBotNames: fixedBotNames
        )
        #expect(await vm.refreshNow().failure == nil)
        if staffJSON == nil { #expect(vm.fixedEntries.count == fixedBotNames.count) }
        return vm
    }

    /// The sidebar rendered through a window focus host, so the view gets a
    /// real `FocusState` binding like `MainWindowView` provides.
    private struct SidebarFocusHost: View {
        let makeContext: (FocusState<AppFocusTarget?>.Binding) -> SkinRootContext
        @FocusState private var appFocus: AppFocusTarget?

        var body: some View {
            QuietInstrumentSidebarView(context: makeContext($appFocus))
                .frame(width: 240, height: 640)
        }
    }

    private func renderSidebar(_ viewModel: FleetViewModel) throws -> NSHostingView<SidebarFocusHost> {
        let commandKeyMonitor = CommandKeyMonitor()
        let newSessionFlow = NewSessionFlow()
        let rebirthDialog = RebirthDialog()
        let focusState = WindowFocusState()
        let voiceClipPlayer = VoiceClipPlayer()
        let host = NSHostingView(rootView: SidebarFocusHost { binding in
            SkinRootContext(
                viewModel: viewModel,
                newSessionFlow: newSessionFlow,
                rebirthDialog: rebirthDialog,
                showRebirthConfirmation: {},
                commandKeyMonitor: commandKeyMonitor,
                voiceClipPlayer: voiceClipPlayer,
                focusState: focusState,
                appFocus: binding
            )
        })
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: CGSize(width: 240, height: 640)),
            styleMask: [.titled], backing: .buffered, defer: true
        )
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        commandKeyMonitor.stop()
        return host
    }

    private func renderedStaticTexts(of viewModel: FleetViewModel) throws -> [RenderedText] {
        try renderedTextAndLabels(of: viewModel).texts
    }

    /// Collects static texts and labels with their frames, and button text for passivity checks.
    private func renderedTextAndLabels(of viewModel: FleetViewModel) throws
        -> (texts: [RenderedText], labels: [RenderedText], buttons: [(label: String?, value: String?)]) {
        let app = NSApplication.shared
        // Enable the accessibility tree for this test process without VoiceOver
        // or a visible window (same trick as SidebarAccessibilityTests).
        let enhancedUI = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let priorEnhancedUI = app.accessibilityAttributeValue(enhancedUI) as? Bool ?? false
        app.accessibilitySetValue(true, forAttribute: enhancedUI)
        defer { app.accessibilitySetValue(priorEnhancedUI, forAttribute: enhancedUI) }

        let host = try renderSidebar(viewModel)
        var texts: [RenderedText] = []
        var labels: [RenderedText] = []
        var buttons: [(label: String?, value: String?)] = []
        for node in accessibilityNodes(in: host) {
            let role = accessibilityObject(node, "accessibilityRole") as? String
            let label = accessibilityObject(node, "accessibilityLabel") as? String
            let value = accessibilityObject(node, "accessibilityValue") as? String
            if let label {
                labels.append(RenderedText(value: label, frame: accessibilityFrame(node)))
            }
            if role == NSAccessibility.Role.staticText.rawValue, let value {
                texts.append(RenderedText(value: value, frame: accessibilityFrame(node)))
            } else if role == NSAccessibility.Role.button.rawValue {
                buttons.append((label, value))
            }
        }
        return (texts, labels, buttons)
    }

    private func uniqueText(_ value: String, in texts: [RenderedText]) throws -> RenderedText {
        let matches = texts.filter { $0.value == value }
        try #require(matches.count == 1, "Expected one rendered element for \(value)")
        return try #require(matches.first)
    }

    // SwiftUI's accessibility nodes respond to these selectors without
    // conforming to NSAccessibilityProtocol (SidebarAccessibilityTests).
    private func accessibilityNodes(in node: NSObject) -> [NSObject] {
        let children = accessibilityObject(node, "accessibilityChildren") as? [NSObject] ?? []
        return [node] + children.flatMap { accessibilityNodes(in: $0) }
    }

    private func accessibilityObject(_ node: NSObject, _ name: String) -> AnyObject? {
        let selector = NSSelectorFromString(name)
        guard node.responds(to: selector) else { return nil }
        return node.perform(selector)?.takeUnretainedValue()
    }

    /// The node's frame in screen coordinates (non-flipped: y grows upward).
    /// Struct-returning selectors cannot go through `perform`, so call the
    /// resolved IMP directly (same bit-cast approach as `accessibilityBool`
    /// in SidebarAccessibilityTests).
    private func accessibilityFrame(_ node: NSObject) -> CGRect {
        let selector = NSSelectorFromString("accessibilityFrame")
        guard node.responds(to: selector) else { return .zero }
        typealias Method = @convention(c) (AnyObject, Selector) -> CGRect
        return unsafeBitCast(node.method(for: selector), to: Method.self)(node, selector)
    }
}
