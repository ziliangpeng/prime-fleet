import FleetCore
import Observation
import SwiftUI

/// Owned by the window shell, not the status chip: selection changes and
/// status/layout updates must not tear down or retarget a staged confirmation.
@MainActor
@Observable
final class RebirthDialog {
    private(set) var confirmation: RebirthConfirmation?
    var isPresented = false
    private var isSheetReady = false

    // Cover the intervals before AppKit attaches the sheet and during dismissal.
    var blocksMainWindow: Bool { confirmation != nil }

    func present(for viewModel: FleetViewModel) {
        guard !blocksMainWindow, let confirmation = viewModel.stageRebirth() else { return }
        self.confirmation = confirmation
        isPresented = true
    }

    func isCurrent(on viewModel: FleetViewModel) -> Bool {
        confirmation.map(viewModel.isStagingRebirth) ?? false
    }

    func sheetDidAppear(_ confirmation: RebirthConfirmation, on viewModel: FleetViewModel) {
        guard isPresented, self.confirmation == confirmation else { return }
        isSheetReady = true
        dismissIfInvalidated(on: viewModel)
    }

    func dismissIfInvalidated(on viewModel: FleetViewModel) {
        // If presentation is still pending, the appearance check handles the
        // invalid token. Cancelling here could suppress the native callback.
        guard isPresented, isSheetReady, let confirmation, !viewModel.isStagingRebirth(confirmation) else { return }
        viewModel.noteRebirthCancellation(confirmation)
        isPresented = false
        // Keep the shared modal guard through the native dismissal callback.
    }

    func confirm(on viewModel: FleetViewModel) {
        guard isPresented, let confirmation else { return }
        // Claim synchronously, before SwiftUI begins the sheet dismissal.
        viewModel.confirmRebirth(confirmation)
        isPresented = false
    }

    func dismiss(on viewModel: FleetViewModel) {
        // Also clears the token on system dismissal. A consumed token is a no-op.
        if let confirmation { viewModel.cancelRebirth(confirmation) }
        confirmation = nil
        isPresented = false
        isSheetReady = false
    }
}

extension View {
    func rebirthSheet(dialog: RebirthDialog, viewModel: FleetViewModel) -> some View {
        @Bindable var dialog = dialog
        return sheet(isPresented: $dialog.isPresented, onDismiss: {
            dialog.dismiss(on: viewModel)
        }) {
            if let confirmation = dialog.confirmation {
                RebirthConfirmationSheet(
                    name: confirmation.name,
                    onCancel: { dialog.isPresented = false },
                    onConfirm: { dialog.confirm(on: viewModel) }
                )
                .onAppear {
                    // Wait for SwiftUI to commit the native sheet presentation before
                    // changing its binding; otherwise it can skip onDismiss entirely.
                    DispatchQueue.main.async { dialog.sheetDidAppear(confirmation, on: viewModel) }
                }
            }
        }
        .onChange(of: dialog.isCurrent(on: viewModel)) { _, _ in
            dialog.dismissIfInvalidated(on: viewModel)
        }
    }
}

struct RebirthConfirmationSheet: View {
    let name: String
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Ask \(name) to start a rebirth?")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text("This asks the bot to start a fresh session with the same name. If it completes, the old session ends and its history is kept. A completed rebirth cannot be undone.")
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.defaultAction)
                // Return belongs to Cancel, never the destructive action.
                Button("Ask to Rebirth", role: .destructive, action: onConfirm)
            }
            .buttonStyle(.bordered)
        }
        .padding(20)
        .frame(width: 410)
        .onExitCommand(perform: onCancel)
    }
}
