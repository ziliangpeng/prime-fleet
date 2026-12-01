import AppKit
import FleetCore
import SwiftUI

/// Two-pane main window: sidebar on the left, conversation and input bar on the right (P1).
/// Hosts the New Session sheet (issue #27), opened from the sidebar's "+" and
/// the Sidebar menu's "New Session" (Cmd+N). Issue #50 adds the subagent tree
/// panel as a trailing column on the right, hidden below a minimum window
/// width (~900 pt); issue #64 makes the panel user-resizable through a drag
/// handle on its leading edge.
struct MainWindowView: View {
    let viewModel: FleetViewModel
    @Bindable var newSessionFlow: NewSessionFlow
    /// App-lifetime Command-key tracker for the sidebar's shortcut badges
    /// (owned by `AppRuntime`, #62).
    let commandKeyMonitor: CommandKeyMonitor

    /// Below this window width the subagent panel stays hidden (issue #50).
    static let subagentPanelMinWindowWidth: CGFloat = 900

    /// The panel width while a resize drag is in progress (issue #64); nil
    /// when no drag runs, so the panel shows the persisted width.
    @State private var dragWidth: Double?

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
                    SubagentPanelResizeHandle(
                        committedWidth: viewModel.subagentPanelWidth,
                        onResize: { dragWidth = SubagentPanelWidth.normalized($0) },
                        onEnd: { width in
                            dragWidth = nil
                            viewModel.setSubagentPanelWidth(width)
                        }
                    )
                    SubagentPanelView(viewModel: viewModel)
                        .frame(width: dragWidth ?? viewModel.subagentPanelWidth)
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

/// The drag handle on the subagent panel's leading edge (issue #64): a thin
/// divider-like strip the user drags horizontally to resize the panel.
/// Dragging left widens, dragging right narrows. The cursor becomes the
/// horizontal-resize arrow while it hovers the strip (`.onHover` — no global
/// event monitors, no permission prompts). The drag's live width flows back
/// through `onResize`; `onEnd` commits it, so `state.json` is written once
/// per drag, not on every move.
private struct SubagentPanelResizeHandle: View {
    /// The panel's persisted width. It does not change while a drag runs
    /// (only `onEnd` writes it), so it is a stable anchor for the delta.
    let committedWidth: Double
    /// Applies a raw width while the drag is in progress (already clamped
    /// by the caller).
    let onResize: (Double) -> Void
    /// Commits the final width when the drag ends.
    let onEnd: (Double) -> Void

    /// The committed width captured at the drag's start.
    @State private var startWidth: Double?

    var body: some View {
        ZStack {
            Divider()
            Rectangle()
                .fill(.clear)
                .frame(width: 9)
                .contentShape(Rectangle())
        }
        .frame(width: 9)
        .help("Drag to resize the subagents panel")
        .onHover { hovering in
            // push/pop keeps the system's cursor stack balanced, so the
            // arrow comes back when the pointer leaves the strip.
            hovering ? NSCursor.resizeLeftRight.push() : NSCursor.pop()
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    if startWidth == nil { startWidth = committedWidth }
                    // The panel is the trailing column: dragging left
                    // (negative width delta) widens it by that amount.
                    onResize((startWidth ?? committedWidth) - value.translation.width)
                }
                .onEnded { value in
                    let finalWidth = (startWidth ?? committedWidth) - value.translation.width
                    startWidth = nil
                    onEnd(finalWidth)
                }
        )
    }
}
