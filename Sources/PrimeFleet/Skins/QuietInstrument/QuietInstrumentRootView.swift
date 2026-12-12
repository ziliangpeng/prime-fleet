import FleetCore
import SwiftUI

/// Quiet Instrument's dedicated root view (issues #144, #149): the full
/// bespoke studio layout, built as one custom `HStack` split — the stone
/// sidebar, a hairline, the conversation pane, and the resizable subagent
/// inspector — instead of `NavigationSplitView`, so every background,
/// border and header in the design renders exactly as drawn. The window
/// shell keeps owning the runtime, key monitors, sheets and dialogs; this
/// root reads the shared window state, focus bindings and helpers from its
/// `SkinRootContext`.
struct QuietInstrumentRootView: View {
    let context: SkinRootContext

    private var viewModel: FleetViewModel { context.viewModel }

    /// The sidebar column's fixed width in the design (268 pt): the layout
    /// is a plain HStack, so the user resizes the window, not the columns.
    static let sidebarWidth: CGFloat = 268

    /// Below this window width the inspector stays hidden (Classic's rule,
    /// issue #50).
    static let inspectorMinWindowWidth: CGFloat = SideQuestionLayoutMode.panelMinWindowWidth

    /// The inspector width while a resize drag is in progress; `nil` when no
    /// drag runs, so the panel shows the persisted width (issue #64).
    @State private var dragWidth: Double?
    @Environment(\.fleetSkin) private var skin

    var body: some View {
        // A binding source for the composer popover flag on the shared
        // `WindowFocusState` reference (issue #131), mirroring the Classic
        // root: `@Bindable` projects the `$focusState` binding the composer
        // takes.
        @Bindable var focusState = context.focusState
        return GeometryReader { geo in
            let inspectorFits = geo.size.width >= Self.inspectorMinWindowWidth
            let inspectorWanted = viewModel.isSubagentPanelVisible
            let inspectorShown = inspectorFits && inspectorWanted
            // The widest width the inspector may take here: the leading
            // columns claim the skin's reserved leading width (the sidebar
            // plus the conversation pane's own minimum), so a wider panel
            // would overflow the HStack (PR #68 review's rule, kept).
            let sidebarVisible = viewModel.isSidebarVisible
            let reservedLeadingWidth = skin.reservedLeadingWidth - (sidebarVisible ? 0 : Double(Self.sidebarWidth + 1))
            let inspectorMaxWidth = SubagentPanelWidth.maxWidth(
                windowWidth: Double(geo.size.width),
                reservedLeadingWidth: reservedLeadingWidth
            )
            let inspectorWidth = min(dragWidth ?? SubagentPanelWidth.effective(viewModel.subagentPanelWidth), inspectorMaxWidth)
            HStack(spacing: 0) {
                if sidebarVisible {
                    QuietInstrumentSidebarView(context: context)
                        .frame(width: Self.sidebarWidth)

                    QuietVerticalHairline()
                }

                QuietInstrumentMainPaneView(
                    context: context,
                    composerPopoverOpen: $focusState.isComposerPopoverOpen
                )
                .frame(maxWidth: .infinity)

                if inspectorShown {
                    SubagentPanelResizeHandle(
                        committedWidth: viewModel.subagentPanelWidth,
                        onResize: { dragWidth in
                            self.dragWidth = min(
                                SubagentPanelWidth.normalized(dragWidth),
                                inspectorMaxWidth
                            )
                        },
                        onEnd: { width in
                            self.dragWidth = nil
                            viewModel.setSubagentPanelWidth(width)
                        }
                    )
                    SideQuestionInspector(viewModel: viewModel) {
                        QuietInstrumentInspectorView(context: context)
                    }
                    .frame(width: inspectorWidth)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            // The window's canvas (issue #136): the skin paints the whole
            // window behind its panes.
            .background(skin.windowBackground)
            // A hidden inspector ends any drag, so a live width captured
            // before it hid cannot survive as a stale value (PR #68).
            .onChange(of: inspectorShown) { _, shown in
                if !shown { dragWidth = nil }
            }
        }
    }
}
