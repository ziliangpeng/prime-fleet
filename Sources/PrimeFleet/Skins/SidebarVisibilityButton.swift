import FleetCore
import SwiftUI

/// The sidebar visibility toggle button (`Cmd+D`).
struct SidebarVisibilityButton: View {
    let viewModel: FleetViewModel

    private var title: String { viewModel.isSidebarVisible ? "Hide Sidebar" : "Show Sidebar" }
    private var helpText: String { "\(title) (⌘D)" }

    var body: some View {
        QuietIconButton(systemImage: "sidebar.left", action: viewModel.toggleSidebar, help: helpText)
            .accessibilityLabel(title)
    }
}

/// A minimal conversation header when there isn't a selection to supply one.
/// It stays within the window content area, below the native title bar.
struct EmptyConversationSidebarHeader: View {
    let viewModel: FleetViewModel

    var body: some View {
        if !viewModel.isSidebarVisible {
            SidebarVisibilityButton(viewModel: viewModel)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(QuietInstrumentPalette.sidebar)
            QuietHairline()
        }
    }
}
