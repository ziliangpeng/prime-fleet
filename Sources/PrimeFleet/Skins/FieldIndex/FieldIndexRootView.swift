import FleetCore
import SwiftUI

/// Field Index's dedicated root view (issues #144, #147): the full bespoke
/// study-04 layout — a plain `HStack` split (no `NavigationSplitView` chrome)
/// holding the sage sidebar column, a crisp hairline, the conversation pane
/// with its deep-forest bookplate banner, and the resizable subagent tree
/// column — reading the shared window state, focus bindings and helpers from
/// `context`. Everything the user sees is Field Index's own; every behavior
/// (selection, streaming, voice, keyboard focus, skin switching) is the
/// window shell's.
struct FieldIndexRootView: View {
    let context: SkinRootContext

    private var viewModel: FleetViewModel { context.viewModel }

    /// Below this window width the subagent panel stays hidden (issue #50).
    static let subagentPanelMinWindowWidth: CGFloat = SideQuestionLayoutMode.panelMinWindowWidth

    /// The panel width while a resize drag is in progress (issue #64); nil
    /// when no drag runs, so the panel shows the persisted width.
    @State private var dragWidth: Double?

    /// The active skin's tokens, injected by the window shell.
    @Environment(\.fleetSkin) private var skin

    var body: some View {
        // A binding source for the composer popover flag on the shared
        // `WindowFocusState` reference (issue #131): the state arrives
        // through the context instead of `@State`, so `@Bindable` projects
        // the `$focusState` binding the conversation pane takes.
        @Bindable var focusState = context.focusState
        return GeometryReader { geo in
            let panelFits = geo.size.width >= Self.subagentPanelMinWindowWidth
            // Read in the body so the window tracks the flag and re-renders
            // when it changes (a read inside a Binding closure alone is not
            // observed).
            let panelWanted = viewModel.isSubagentPanelVisible
            let panelShown = panelFits && panelWanted
            // The widest width the panel may take in this window, reserving
            // this skin's leading columns (the sidebar clamp plus the
            // conversation's usable floor).
            let sidebarVisible = viewModel.isSidebarVisible
            let sidebarWidth = FieldIndexMetrics.sidebarWidth(forWindowWidth: geo.size.width)
            let reservedLeadingWidth = skin.reservedLeadingWidth - (sidebarVisible ? 0 : Double(sidebarWidth))
            let panelMaxWidth = SubagentPanelWidth.maxWidth(
                windowWidth: Double(geo.size.width),
                reservedLeadingWidth: reservedLeadingWidth
            )
            let panelWidth = min(dragWidth ?? SubagentPanelWidth.effective(viewModel.subagentPanelWidth), panelMaxWidth)
            HStack(spacing: 0) {
                if sidebarVisible {
                    FieldIndexSidebarColumn(
                        viewModel: viewModel,
                        newSessionFlow: context.newSessionFlow,
                        commandKeyMonitor: context.commandKeyMonitor,
                        sidebarFocus: context.sidebarFocus
                    )
                    .frame(width: sidebarWidth)
                }

                FieldIndexConversationPane(
                    context: context,
                    composerPopoverOpen: $focusState.isComposerPopoverOpen,
                    isVoiceButtonFocused: focusState.isVoiceButtonFocused
                )
                .frame(maxWidth: .infinity)

                if panelShown {
                    SubagentPanelResizeHandle(
                        committedWidth: viewModel.subagentPanelWidth,
                        onResize: { dragWidth = min(SubagentPanelWidth.normalized($0), panelMaxWidth) },
                        onEnd: { width in
                            dragWidth = nil
                            viewModel.setSubagentPanelWidth(width)
                        }
                    )
                    SideQuestionInspector(viewModel: viewModel) {
                        FieldIndexTreePanel(viewModel: viewModel)
                    }
                    .frame(width: panelWidth)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            // The window's canvas (issue #136): the archival paper paints
            // everything behind the columns.
            .background(skin.windowBackground)
            // A hidden panel ends any drag (PR #68 review): a live drag width
            // captured before the panel hid would survive as a stale value
            // and apply when the panel comes back.
            .onChange(of: panelShown) { _, shown in
                if !shown { dragWidth = nil }
            }
        }
    }
}
