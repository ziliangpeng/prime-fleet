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

/// Shared action path for the View and Sidebar menu items.
@MainActor
struct MainWindowMenuActions {
    enum Command {
        case toggleSidebar, toggleSideQuestion, toggleSubagentPanel, goToParentSubagent
        case findBotOrSession, showList(SidebarListKind), switchListBackward
        case quickCreateSession, presentNewSessionOptions, togglePin, selectSidebarSlot(Int)
    }

    let shortcutGate: MainWindowShortcutGate
    let quickSearchFlow: QuickSearchFlow
    let quickCreate: (FleetViewModel) -> Void

    func perform(_ command: Command) {
        perform(command, state: shortcutGate.state)
    }

    func perform(_ command: Command, state: MainWindowShortcutState) {
        // An enabled NSMenu item can dispatch its key equivalent even when
        // the event is for an attached sheet. Check again at action time.
        guard state.allowsShortcuts else { return }

        let viewModel = shortcutGate.viewModel
        switch command {
        case .toggleSidebar: viewModel?.toggleSidebar()
        case .toggleSideQuestion: viewModel?.toggleSideQuestionMode()
        case .toggleSubagentPanel: viewModel?.toggleSubagentPanel()
        case .goToParentSubagent: viewModel?.goToParentSubagentNode()
        case .findBotOrSession: quickSearchFlow.requestOpen()
        case let .showList(list): viewModel?.setVisibleList(list)
        case .switchListBackward: viewModel?.toggleVisibleListBackward()
        case .quickCreateSession:
            if let viewModel { quickCreate(viewModel) }
        case .presentNewSessionOptions: shortcutGate.newSessionFlow.present()
        case .togglePin: viewModel?.togglePinSelected()
        case let .selectSidebarSlot(position): viewModel?.select(atSidebarIndex: position - 1)
        }
    }
}
