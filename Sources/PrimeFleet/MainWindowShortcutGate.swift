import AppKit
import FleetCore

struct MainWindowShortcutState {
    var isMainWindowKey: Bool
    var hasAttachedSheet: Bool
    var hasAppKitModalWindow: Bool
    var isAppDialogBlocking: Bool

    var allowsShortcuts: Bool {
        isMainWindowKey && !hasAttachedSheet && !hasAppKitModalWindow && !isAppDialogBlocking
    }
}

@MainActor
struct MainWindowShortcutGate {
    let viewModel: FleetViewModel?
    let newSessionFlow: NewSessionFlow
    let rebirthDialog: RebirthDialog
    let stateRecoveryAlert: StateRecoveryAlert
    let voiceIndexRecoveryAlert: VoiceIndexRecoveryAlert

    var isAppDialogBlocking: Bool {
        rebirthDialog.blocksMainWindow || newSessionFlow.isPresented || stateRecoveryAlert.recovery != nil
            || voiceIndexRecoveryAlert.recovery != nil
            || viewModel?.pendingRetireBot != nil || viewModel?.pendingModelSwitch != nil
    }

    var state: MainWindowShortcutState {
        let mainWindow = NSApp?.mainWindow
        // SwiftUI's state blocks shortcuts even before AppKit attaches a sheet.
        return MainWindowShortcutState(
            isMainWindowKey: mainWindow != nil && NSApp?.keyWindow === mainWindow,
            hasAttachedSheet: mainWindow?.attachedSheet != nil,
            hasAppKitModalWindow: NSApp?.modalWindow != nil,
            isAppDialogBlocking: isAppDialogBlocking
        )
    }
}

/// Shared action path for main-window menu items.
@MainActor
struct MainWindowMenuActions {
    enum Command {
        case toggleSidebar, toggleSideQuestion, toggleSubagentPanel, goToParentSubagent
        case findBotOrSession, showList(SidebarListKind), switchList, switchListBackward
        case quickCreateSession, presentNewSessionOptions, togglePin, selectSidebarSlot(Int)
        case quoteSelection, toggleVoice
    }

    let shortcutGate: MainWindowShortcutGate
    let quickSearchFlow: QuickSearchFlow
    let quickCreate: (FleetViewModel) -> Void
    let quoteSelection: (FleetViewModel) -> Void

    private static func isFindBotOrSession(_ command: Command) -> Bool {
        if case .findBotOrSession = command { return true }
        return false
    }

    func perform(_ command: Command) {
        perform(command) { shortcutGate.state }
    }

    @discardableResult
    func perform(_ command: Command, state: @escaping @MainActor () -> MainWindowShortcutState) -> Task<Void, Never>? {
        // An enabled NSMenu item can dispatch its key equivalent even when
        // the event is for an attached sheet. Check again at action time.
        guard state().allowsShortcuts else { return nil }

        // The quick-search overlay owns the keyboard while presented, so menu
        // key equivalents and menu clicks must not run behind it. The
        // overlay's own key monitor passes non-Cmd+F combinations through to
        // menu matching and is itself gated on allowsShortcuts, so this
        // check must not go into isAppDialogBlocking (it would disable the
        // monitor's overlay navigation too). The Find Bot or Session command
        // stays allowed (while already open, the open path is a guarded
        // no-op).
        if quickSearchFlow.isPresented, !Self.isFindBotOrSession(command) { return nil }

        let viewModel = shortcutGate.viewModel
        switch command {
        case .toggleSidebar: viewModel?.toggleSidebar()
        case .toggleSideQuestion: viewModel?.toggleSideQuestionMode()
        case .toggleSubagentPanel: viewModel?.toggleSubagentPanel()
        case .goToParentSubagent: viewModel?.goToParentSubagentNode()
        case .findBotOrSession: quickSearchFlow.requestOpen()
        case let .showList(list): viewModel?.setVisibleList(list)
        case .switchList: viewModel?.toggleVisibleList()
        case .switchListBackward: viewModel?.toggleVisibleListBackward()
        case .quickCreateSession:
            if let viewModel { quickCreate(viewModel) }
        case .presentNewSessionOptions: shortcutGate.newSessionFlow.present()
        case .togglePin: viewModel?.togglePinSelected()
        case let .selectSidebarSlot(position): viewModel?.select(atSidebarIndex: position - 1)
        case .quoteSelection:
            if let viewModel { quoteSelection(viewModel) }
        case .toggleVoice:
            return Task {
                // A modal or the quick-search overlay can open before this
                // task starts.
                guard state().allowsShortcuts, !quickSearchFlow.isPresented else { return }
                await viewModel?.toggleVoiceRecording()
            }
        }
        return nil
    }
}
