import FleetCore
import SwiftUI

/// Two-pane main window: sidebar on the left, conversation and input bar on the right (P1).
/// Hosts the New Session sheet (issue #27), opened from the sidebar's "+" and
/// the Sidebar menu's "New Session" (Cmd+N).
struct MainWindowView: View {
    let viewModel: FleetViewModel
    @Bindable var newSessionFlow: NewSessionFlow

    var body: some View {
        NavigationSplitView {
            SidebarView(viewModel: viewModel, newSessionFlow: newSessionFlow)
                .navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 320)
        } detail: {
            ConversationView(viewModel: viewModel)
        }
        .frame(minWidth: 740, minHeight: 480)
        .sheet(isPresented: $newSessionFlow.isPresented) {
            NewSessionSheetView(viewModel: viewModel, flow: newSessionFlow)
        }
    }
}
