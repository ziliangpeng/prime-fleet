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

    var isAppDialogBlocking: Bool {
        rebirthDialog.blocksMainWindow || newSessionFlow.isPresented || stateRecoveryAlert.recovery != nil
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
