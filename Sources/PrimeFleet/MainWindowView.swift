import FleetCore
import SwiftUI

/// Two-pane main window: sidebar on the left, conversation and input bar on the right (P1).
struct MainWindowView: View {
    let viewModel: FleetViewModel

    var body: some View {
        NavigationSplitView {
            SidebarView(viewModel: viewModel)
                .navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 320)
        } detail: {
            ConversationView(viewModel: viewModel)
        }
        .frame(minWidth: 740, minHeight: 480)
    }
}
