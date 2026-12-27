import AppKit
import FleetCore
import Testing
@testable import PrimeFleet

@Suite struct MainWindowShortcutTests {
    private static let unblocked = MainWindowShortcutState(
        isMainWindowKey: true, hasAttachedSheet: false, hasAppKitModalWindow: false, isAppDialogBlocking: false
    )

    enum Blocker: CaseIterable {
        case noMainKeyWindow, attachedSheet, appKitModalWindow, appDialog

        var state: MainWindowShortcutState {
            var state = MainWindowShortcutTests.unblocked
            switch self {
            case .noMainKeyWindow: state.isMainWindowKey = false
            case .attachedSheet: state.hasAttachedSheet = true
            case .appKitModalWindow: state.hasAppKitModalWindow = true
            case .appDialog: state.isAppDialogBlocking = true
            }
            return state
        }
    }

    @Test @MainActor func livePresentationStateBlocksBeforeAnAppKitSheetAttaches() {
        let newSession = NewSessionFlow()
        let recoveryAlerts = RecoveryAlerts()
        let gate = MainWindowShortcutGate(
            viewModel: nil, newSessionFlow: newSession,
            rebirthDialog: RebirthDialog(), recoveryAlerts: recoveryAlerts
        )

        #expect(!gate.isAppDialogBlocking)
        newSession.present()
        #expect(gate.isAppDialogBlocking)
        newSession.isPresented = false
        #expect(!gate.isAppDialogBlocking)

        let fakeSource: StateStore.CorruptStateRecovery = .backedUp(
            FileManager.default.temporaryDirectory.appendingPathComponent("fake-state.json")
        )
        recoveryAlerts.report(fakeSource)
        #expect(gate.isAppDialogBlocking)
        recoveryAlerts.presentNext(hasAttachedSheet: false)
        recoveryAlerts.dismiss(recoveryAlerts.current)
        #expect(!gate.isAppDialogBlocking)

        let fakeClips: VoiceClipStore.CorruptIndexRecovery = .backedUp(
            FileManager.default.temporaryDirectory
                .appendingPathComponent("voice-clips", isDirectory: true)
                .appendingPathComponent("index.json.corrupt-fake")
        )
        recoveryAlerts.report(fakeClips)
        #expect(gate.isAppDialogBlocking)
        recoveryAlerts.presentNext(hasAttachedSheet: false)
        recoveryAlerts.dismiss(recoveryAlerts.current)
        #expect(!gate.isAppDialogBlocking)
    }

    enum Confirmation: CaseIterable {
        case rebirth, retire, modelSwitch
    }

    @Test(.timeLimit(.minutes(1)), arguments: Confirmation.allCases) @MainActor
    func pendingConfirmationBlocksShortcutsUntilCancelled(_ confirmation: Confirmation) async throws {
        let fixture = try await RebirthDialogTests.makeDialogFixture()
        defer { fixture.close() }
        let viewModel = fixture.viewModel
        let dialog = RebirthDialog()
        let gate = MainWindowShortcutGate(
            viewModel: viewModel, newSessionFlow: NewSessionFlow(),
            rebirthDialog: dialog, recoveryAlerts: RecoveryAlerts()
        )
        #expect(!gate.isAppDialogBlocking)

        // Fake only the window state; the app-dialog blocker comes from the
        // staged confirmation. Rebirth's native Return and Escape controls
        // are exercised separately by RebirthDialogTests.sheetKeysCancelWithoutSending.
        let menu = MainWindowMenuActions(shortcutGate: gate, quickSearchFlow: QuickSearchFlow(),
                                         quickCreate: { _ in }, quoteSelection: { _ in })
        let initialSidebarVisibility = viewModel.isSidebarVisible
        func tryToggleSidebar() {
            var state = Self.unblocked
            state.isAppDialogBlocking = gate.isAppDialogBlocking
            menu.perform(.toggleSidebar) { state }
        }

        switch confirmation {
        case .rebirth:
            dialog.present(for: viewModel)
            try #require(dialog.isPresented)
            #expect(gate.isAppDialogBlocking)
            dialog.isPresented = false
            #expect(gate.isAppDialogBlocking) // The native dismissal is not yet complete.
            tryToggleSidebar()
            #expect(viewModel.isSidebarVisible == initialSidebarVisibility)
            dialog.dismiss(on: viewModel)
        case .retire:
            let selected = try #require(viewModel.selectedEntry)
            viewModel.requestRetireBot(selected.key)
            try #require(viewModel.pendingRetireBot != nil)
            #expect(gate.isAppDialogBlocking)
            tryToggleSidebar()
            #expect(viewModel.isSidebarVisible == initialSidebarVisibility)
            viewModel.cancelRetireBot()
        case .modelSwitch:
            await viewModel.loadContextStats()
            let tokens = try #require(viewModel.contextStats?.contextTokens)
            let modelWindow = 32_000
            let model = AvailableModel(provider: "fake-provider", id: "fake-small-model",
                                       name: "Fake Small Model", contextWindow: modelWindow)
            try #require(tokens > modelWindow)
            await viewModel.switchModel(to: model)
            try #require(viewModel.pendingModelSwitch != nil)
            #expect(gate.isAppDialogBlocking)
            tryToggleSidebar()
            #expect(viewModel.isSidebarVisible == initialSidebarVisibility)
            viewModel.cancelModelSwitch()
        }
        #expect(!gate.isAppDialogBlocking)
        tryToggleSidebar()
        #expect(viewModel.isSidebarVisible != initialSidebarVisibility)
        #expect(fixture.demo.server.recordedSends().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func menuActionsRunOnlyWithAnUnblockedMainWindow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pf-menu-actions-\(UUID())")
        let sessions = DemoFixtures.defaultSessions() + (1...9).map {
            DemoSession(activeSessionId: "fake-slot-\($0)", sessionName: "Fake Slot \($0)")
        }
        let demo = try DemoEnvironment(agentDirectory: root, stateURL: root.appendingPathComponent("state.json"),
                                       sessions: sessions, enablePeriodicDemoEvents: false, includeRebirthFixture: true)
        let viewModel = demo.makeViewModel()
        defer {
            viewModel.stop()
            demo.stop()
            try? FileManager.default.removeItem(at: root)
        }
        try #require(await viewModel.refreshNow().failure == nil)
        let newSession = NewSessionFlow()
        let quickSearch = QuickSearchFlow()
        let gate = MainWindowShortcutGate(viewModel: viewModel, newSessionFlow: newSession,
                                          rebirthDialog: RebirthDialog(), recoveryAlerts: RecoveryAlerts())
        var quickCreates = 0
        var quotes = 0
        let menu = MainWindowMenuActions(shortcutGate: gate, quickSearchFlow: quickSearch,
                                         quickCreate: { _ in quickCreates += 1 },
                                         quoteSelection: { _ in quotes += 1 })

        func check<Value: Equatable>(
            _ command: MainWindowMenuActions.Command, changesTo expected: Value, _ value: () -> Value,
            sourceLocation: SourceLocation = #_sourceLocation
        ) {
            let before = value()
            #expect(before != expected, "The unblocked action must make an observable change", sourceLocation: sourceLocation)
            for blocker in Blocker.allCases {
                menu.perform(command) { blocker.state }
                #expect(value() == before, "Blocked by \(blocker)", sourceLocation: sourceLocation)
            }
            menu.perform(command) { Self.unblocked }
            #expect(value() == expected, sourceLocation: sourceLocation)
        }

        viewModel.setVisibleList(.sessions)
        for list in [SidebarListKind.bots, .sessions, .longRunning, .cron] {
            check(.showList(list), changesTo: list) { viewModel.visibleList }
        }
        check(.switchListBackward, changesTo: .longRunning) { viewModel.visibleList }
        check(.switchList, changesTo: .cron) { viewModel.visibleList }
        check(.findBotOrSession, changesTo: 1) { quickSearch.openRequestCount }
        check(.quickCreateSession, changesTo: 1) { quickCreates }
        check(.quoteSelection, changesTo: 1) { quotes }
        check(.presentNewSessionOptions, changesTo: true) { newSession.isPresented }
        newSession.isPresented = false

        viewModel.setVisibleList(.sessions)
        for position in 1...9 {
            let entry = try #require(viewModel.entry(atSidebarIndex: position - 1))
            viewModel.select(nil)
            check(.selectSidebarSlot(position), changesTo: entry.key) { viewModel.selectedKey }
        }
        try #require(viewModel.canPinSelectedEntry)
        let wasPinned = viewModel.isSelectedEntryPinned
        check(.togglePin, changesTo: !wasPinned) { viewModel.isSelectedEntryPinned }
        check(.togglePin, changesTo: wasPinned) { viewModel.isSelectedEntryPinned }

        viewModel.setVisibleList(.bots)
        viewModel.select("bot-alpha")
        let wasVisible = viewModel.isSidebarVisible
        check(.toggleSidebar, changesTo: !wasVisible) { viewModel.isSidebarVisible }
        check(.toggleSideQuestion, changesTo: true) { viewModel.isSideQuestionModeActive }
        viewModel.exitSideQuestionMode()
        let wasShowingSubagents = viewModel.isSubagentPanelVisible
        check(.toggleSubagentPanel, changesTo: !wasShowingSubagents) { viewModel.isSubagentPanelVisible }
        let rootNode = try #require(viewModel.selectedSubagentTree)
        let child = try #require(rootNode.childNodes.first)
        viewModel.selectSubagentNode(child.id)
        check(.goToParentSubagent, changesTo: rootNode.id) { viewModel.selectedSubagentNode?.id }

        // A selected fixture row permits the toggle. No voice configuration
        // means the allowed action fails before it can reach the recorder.
        try #require(viewModel.canToggleVoiceRecording)
        try #require(viewModel.state.voiceInput == nil)
        #expect(viewModel.voiceInputError == nil)
        for blocker in Blocker.allCases {
            await menu.perform(.toggleVoice, state: { blocker.state })?.value
            #expect(viewModel.voiceInputError == nil, "Blocked by \(blocker)")
        }
        var stateReads = 0
        await menu.perform(.toggleVoice, state: {
            stateReads += 1
            return stateReads == 1 ? Self.unblocked : Blocker.appDialog.state
        })?.value
        #expect(stateReads == 2)
        #expect(viewModel.voiceInputError == nil)

        await menu.perform(.toggleVoice, state: { Self.unblocked })?.value
        #expect(viewModel.voiceInputError == VoiceInputError.notConfigured.errorDescription)
    }

    @Test(arguments: Blocker.allCases) @MainActor
    func shortcutsReachTheMainWindowOnlyWithoutABlocker(blocker: Blocker) {
        // The focus-cycle monitor reads firstResponder only on the allowed
        // path. This test window is never shown and owns no app/daemon state.
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        let focus = WindowFocusState()
        focus.isVoiceButtonFocused = true

        var actions: [String] = []
        func exercise(_ state: MainWindowShortcutState, shouldConsume: Bool) {
            #expect(state.allowsShortcuts == shouldConsume)
            for (characters, flags) in [("n", NSEvent.ModifierFlags.command), ("N", [.command, .shift])] {
                let consumed = NewSessionKeyMonitor.intercept(
                    keyCode: 45, characters: characters, flags: flags, isRepeat: false,
                    windowState: state, isQuickSearchOpen: { false },
                    quickCreate: { actions.append("create") }, presentOptions: { actions.append("options") }
                )
                #expect(consumed == shouldConsume)
            }
            for (characters, flags) in [("\t", NSEvent.ModifierFlags.control), ("E", [.command, .shift])] {
                let consumed = ListToggleKeyMonitor.intercept(
                    characters: characters, flags: flags, windowState: state,
                    toggle: { actions.append("cycle") }, reverseToggle: { actions.append("reverse") }
                )
                #expect(consumed == shouldConsume)
            }
            let composer = ComposerFocusKeyMonitor.intercept(
                characters: "k", flags: .command, windowState: state,
                focusComposer: { actions.append("composer") }
            )
            #expect(composer == shouldConsume)
            let recording = FocusCycleKeyMonitor.intercept(
                in: window, keyCode: 36, flags: [], windowState: state, focusMode: .custom,
                setAppFocus: { _ in }, focusState: focus,
                hasComposer: { true }, hasSidebar: { true }, hasSubagentTree: { false }, hasQuickReply: { false },
                activateVoiceButton: { actions.append("record") }, voiceInputState: { .idle },
                cancelVoiceRecordingIfActive: { false }, exitSideQuestionIfActive: { false },
                canActivateVoiceClipAction: { _ in false }, activateVoiceClipAction: { _ in }, activateBotLink: { _ in }
            )
            #expect(recording == shouldConsume)
        }

        exercise(blocker.state, shouldConsume: false)
        #expect(actions.isEmpty)
        // Negative control: the same keys reach each action when only the
        // blocker is removed, without real input, session creation or audio.
        exercise(Self.unblocked, shouldConsume: true)
        #expect(actions == ["create", "options", "cycle", "reverse", "composer", "record"])
    }

    // MARK: - Quick-search overlay gate

    private final class MenuActionCounters {
        var quickCreates = 0
        var quotes = 0
    }

    /// A demo view model plus the real menu-action rig, mirroring
    /// `menuActionsRunOnlyWithAnUnblockedMainWindow`. No voice configuration,
    /// so an unguarded voice toggle fails at the recorder config check and
    /// surfaces `VoiceInputError.notConfigured` — the observable the overlay
    /// gate must keep at `nil`.
    private struct OverlayRig {
        let root: URL
        let demo: DemoEnvironment
        let viewModel: FleetViewModel
        let newSession: NewSessionFlow
        let quickSearch: QuickSearchFlow
        let menu: MainWindowMenuActions
        let counters: MenuActionCounters

        @MainActor func close() {
            viewModel.stop()
            demo.stop()
            try? FileManager.default.removeItem(at: root)
        }
    }

    @MainActor
    private static func makeOverlayRig() async throws -> OverlayRig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pf-menu-overlay-\(UUID())")
        let sessions = DemoFixtures.defaultSessions() + (1...9).map {
            DemoSession(activeSessionId: "fake-slot-\($0)", sessionName: "Fake Slot \($0)")
        }
        let demo = try DemoEnvironment(agentDirectory: root, stateURL: root.appendingPathComponent("state.json"),
                                       sessions: sessions, enablePeriodicDemoEvents: false,
                                       includeRebirthFixture: true)
        let viewModel = demo.makeViewModel()
        let newSession = NewSessionFlow()
        let quickSearch = QuickSearchFlow()
        let gate = MainWindowShortcutGate(viewModel: viewModel, newSessionFlow: newSession,
                                          rebirthDialog: RebirthDialog(), stateRecoveryAlert: StateRecoveryAlert(),
                                          voiceIndexRecoveryAlert: VoiceIndexRecoveryAlert())
        let counters = MenuActionCounters()
        let menu = MainWindowMenuActions(shortcutGate: gate, quickSearchFlow: quickSearch,
                                         quickCreate: { _ in counters.quickCreates += 1 },
                                         quoteSelection: { _ in counters.quotes += 1 })
        _ = try #require(await viewModel.refreshNow().failure == nil)
        return OverlayRig(root: root, demo: demo, viewModel: viewModel, newSession: newSession,
                          quickSearch: quickSearch, menu: menu, counters: counters)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func quickSearchOverlayRefusesMainWindowMenuActions() async throws {
        let rig = try await Self.makeOverlayRig()
        defer { rig.close() }
        let viewModel = rig.viewModel
        func perform(_ command: MainWindowMenuActions.Command) {
            rig.menu.perform(command) { Self.unblocked }
        }

        // A selected, pinnable bot row on the bots list makes every command's
        // effect observable; the existing unblocked test proves each one
        // really changes this state without the overlay.
        viewModel.setVisibleList(.bots)
        viewModel.select("bot-alpha")
        try #require(viewModel.canPinSelectedEntry)
        try #require(viewModel.canToggleVoiceRecording)
        let wasPinned = viewModel.isSelectedEntryPinned
        let wasSidebarVisible = viewModel.isSidebarVisible
        let wasSideQuestionActive = viewModel.isSideQuestionModeActive
        let wasSubagentPanelVisible = viewModel.isSubagentPanelVisible
        let rootNode = try #require(viewModel.selectedSubagentTree)
        let childNode = try #require(rootNode.childNodes.first)
        let visibleList = viewModel.visibleList

        rig.quickSearch.isPresented = true
        perform(.toggleSidebar)
        #expect(viewModel.isSidebarVisible == wasSidebarVisible)
        // At the root with a bot selected, an unguarded Cmd+B would activate
        // side-question mode and move focus into the hidden BTW draft (the
        // Issue's lead symptom), so this root-level assertion pins the gate;
        // the child-view selection for the parent-navigation check happens
        // only after it.
        perform(.toggleSideQuestion)
        #expect(viewModel.isSideQuestionModeActive == wasSideQuestionActive)
        perform(.toggleSubagentPanel)
        #expect(viewModel.isSubagentPanelVisible == wasSubagentPanelVisible)
        perform(.togglePin)
        #expect(viewModel.isSelectedEntryPinned == wasPinned)
        perform(.showList(.sessions))
        #expect(viewModel.visibleList == visibleList)
        perform(.switchList)
        #expect(viewModel.visibleList == visibleList)
        perform(.switchListBackward)
        #expect(viewModel.visibleList == visibleList)
        viewModel.selectSubagentNode(childNode.id)
        perform(.goToParentSubagent)
        #expect(viewModel.selectedSubagentNode?.id == childNode.id)
        perform(.quickCreateSession)
        #expect(rig.counters.quickCreates == 0)
        perform(.presentNewSessionOptions)
        #expect(!rig.newSession.isPresented)
        perform(.quoteSelection)
        #expect(rig.counters.quotes == 0)
        viewModel.select(nil)
        perform(.selectSidebarSlot(1))
        #expect(viewModel.selectedKey == nil)

        // The menu item that owns the overlay stays available while open.
        perform(.findBotOrSession)
        #expect(rig.quickSearch.openRequestCount == 1)

        // Negative controls: with the overlay closed the same actions run.
        rig.quickSearch.isPresented = false
        perform(.toggleSidebar)
        #expect(viewModel.isSidebarVisible != wasSidebarVisible)
        // Back at the root with a bot selected, Cmd+B activates the mode.
        viewModel.goToParentSubagentNode()
        viewModel.select("bot-alpha")
        perform(.toggleSideQuestion)
        #expect(viewModel.isSideQuestionModeActive != wasSideQuestionActive)
        viewModel.exitSideQuestionMode()

        // The overlay's own navigation keys stay owned by the overlay monitor;
        // full coverage in FleetCoreTests' QuickSearchTests
        // `overlayKeyActionsHandleNavigationConfirmDismissAndIME`.
        #expect(QuickSearchKeyLogic.overlayAction(
            keyCode: 126, charactersIgnoringModifiers: nil,
            commandPressed: false, shiftPressed: false, optionPressed: false, controlPressed: false,
            hasMarkedText: false
        ) == .moveUp)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func quickSearchOverlayBlocksVoiceToggleAtActionTime() async throws {
        let rig = try await Self.makeOverlayRig()
        defer { rig.close() }
        let viewModel = rig.viewModel
        viewModel.setVisibleList(.bots)
        viewModel.select("bot-alpha")
        try #require(viewModel.canToggleVoiceRecording)
        try #require(viewModel.state.voiceInput == nil)
        #expect(viewModel.voiceInputError == nil)

        rig.quickSearch.isPresented = true
        await rig.menu.perform(.toggleVoice, state: { Self.unblocked })?.value
        #expect(viewModel.state.voiceInput == nil)
        #expect(viewModel.voiceInputError == nil)

        // Negative control: without the overlay the same perform reaches the
        // recorder config check and surfaces the fixture's missing config.
        rig.quickSearch.isPresented = false
        await rig.menu.perform(.toggleVoice, state: { Self.unblocked })?.value
        #expect(viewModel.voiceInputError == VoiceInputError.notConfigured.errorDescription)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func quickSearchOpenedBeforeTheVoiceTaskStartsBlocksTheToggle() async throws {
        let rig = try await Self.makeOverlayRig()
        defer { rig.close() }
        let viewModel = rig.viewModel
        viewModel.setVisibleList(.bots)
        viewModel.select("bot-alpha")
        try #require(viewModel.canToggleVoiceRecording)
        try #require(viewModel.state.voiceInput == nil)
        #expect(viewModel.voiceInputError == nil)

        // The overlay opens between the menu dispatch and the task start; the
        // task is main-actor isolated, so it cannot run before this
        // suspension and reads the presented overlay.
        let task = rig.menu.perform(.toggleVoice, state: { Self.unblocked })
        rig.quickSearch.isPresented = true
        await task?.value
        #expect(viewModel.state.voiceInput == nil)
        #expect(viewModel.voiceInputError == nil)

        // Negative control: with the overlay closed the toggle runs.
        rig.quickSearch.isPresented = false
        await rig.menu.perform(.toggleVoice, state: { Self.unblocked })?.value
        #expect(viewModel.voiceInputError == VoiceInputError.notConfigured.errorDescription)
    }
}
