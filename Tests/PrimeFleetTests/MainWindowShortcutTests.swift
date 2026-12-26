import AppKit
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
        let recoveryAlert = StateRecoveryAlert()
        let gate = MainWindowShortcutGate(
            viewModel: nil, newSessionFlow: newSession,
            rebirthDialog: RebirthDialog(), stateRecoveryAlert: recoveryAlert
        )

        #expect(!gate.isAppDialogBlocking)
        newSession.present()
        #expect(gate.isAppDialogBlocking)
        newSession.isPresented = false
        #expect(!gate.isAppDialogBlocking)

        let fakeSource = FileManager.default.temporaryDirectory.appendingPathComponent("fake-state.json")
        recoveryAlert.report(.backedUp(fakeSource))
        #expect(gate.isAppDialogBlocking)
        recoveryAlert.dismiss()
        #expect(!gate.isAppDialogBlocking)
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
                canActivateVoiceClipAction: { _ in false }, activateVoiceClipAction: { _ in }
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
