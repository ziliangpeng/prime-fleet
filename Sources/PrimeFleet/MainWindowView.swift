import FleetCore
import SwiftUI

/// Two-pane main window: sidebar on the left, conversation and input bar on the right (P1).
/// Hosts the New Session sheet (issue #27), opened from the sidebar's "+" and
/// the Sidebar menu's "New Session" (Cmd+N). Issue #50 adds the subagent tree
/// panel as a trailing column (~260 pt) on the right, hidden below a minimum
/// window width (~900 pt).
struct MainWindowView: View {
    let viewModel: FleetViewModel
    @Bindable var newSessionFlow: NewSessionFlow
    /// App-lifetime Command-key tracker for the sidebar's shortcut badges
    /// (owned by `AppRuntime`, #62).
    let commandKeyMonitor: CommandKeyMonitor

    /// Below this window width the subagent panel stays hidden (issue #50).
    static let subagentPanelMinWindowWidth: CGFloat = 900
    /// The subagent panel's fixed width (issue #50).
    static let subagentPanelWidth: CGFloat = 260

    var body: some View {
        GeometryReader { geo in
            let panelFits = geo.size.width >= Self.subagentPanelMinWindowWidth
            // Read in the body so the window tracks the flag and re-renders
            // when it changes (a read inside a Binding closure alone is not
            // observed).
            let panelWanted = viewModel.isSubagentPanelVisible
            let panelShown = panelFits && panelWanted
            HStack(spacing: 0) {
                NavigationSplitView {
                    SidebarView(
                        viewModel: viewModel,
                        newSessionFlow: newSessionFlow,
                        commandKeyMonitor: commandKeyMonitor
                    )
                        .navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 320)
                } detail: {
                    ConversationView(viewModel: viewModel)
                }
                .frame(maxWidth: .infinity)

                if panelShown {
                    Divider()
                    SubagentPanelView(viewModel: viewModel)
                        .frame(width: Self.subagentPanelWidth)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .frame(minWidth: 740, minHeight: 480)
        .sheet(isPresented: $newSessionFlow.isPresented) {
            NewSessionSheetView(viewModel: viewModel, flow: newSessionFlow)
        }
    }
}
