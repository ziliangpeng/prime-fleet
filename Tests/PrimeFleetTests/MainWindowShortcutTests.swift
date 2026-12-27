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
}
