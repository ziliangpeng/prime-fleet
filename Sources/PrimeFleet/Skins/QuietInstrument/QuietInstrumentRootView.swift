import AppKit
import FleetCore
import SwiftUI

/// The Prime Fleet window root view (issues #144, #149, #241): one custom
/// `HStack` split — the stone sidebar, a hairline, the conversation pane,
/// and the resizable subagent inspector — so every background, border and
/// header renders directly. The window shell (`MainWindowView`) owns the
/// runtime, key monitors, sheets and dialogs; this root reads the shared
/// window state, focus bindings and helpers from its `SkinRootContext`.
struct QuietInstrumentRootView: View {
    let context: SkinRootContext

    private var viewModel: FleetViewModel { context.viewModel }

    /// The sidebar column's fixed width in the design (268 pt): the layout
    /// is a plain HStack, so the user resizes the window, not the columns.
    static let sidebarWidth: CGFloat = 268

    /// The leading width reserved for the sidebar, hairline, conversation
    /// minimum and resize handle when clamping the inspector's max width.
    static let reservedLeadingWidth: Double = 607

    /// Below this window width the inspector stays hidden (issue #50).
    static let inspectorMinWindowWidth: CGFloat = SideQuestionLayoutMode.panelMinWindowWidth

    /// The inspector width while a resize drag is in progress; `nil` when no
    /// drag runs, so the panel shows the persisted width (issue #64).
    @State private var dragWidth: Double?

    var body: some View {
        // A binding source for the composer popover flag on the shared
        // `WindowFocusState` reference (issue #131): `@Bindable` projects
        // the `$focusState` binding the composer takes.
        @Bindable var focusState = context.focusState
        return GeometryReader { geo in
            let inspectorFits = geo.size.width >= Self.inspectorMinWindowWidth
            let inspectorWanted = viewModel.isSubagentPanelVisible
            let inspectorShown = inspectorFits && inspectorWanted
            // The widest width the inspector may take here: the leading
            // columns claim the reserved leading width (the sidebar plus the
            // conversation pane's own minimum), so a wider panel would
            // overflow the HStack (PR #68 review's rule, kept).
            let sidebarVisible = viewModel.isSidebarVisible
            let reservedLeadingWidth = Self.reservedLeadingWidth - (sidebarVisible ? 0 : Double(Self.sidebarWidth + 1))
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
            // The window's canvas behind its panes.
            .background(QuietInstrumentPalette.window)
            // A hidden inspector ends any drag, so a live width captured
            // before it hid cannot survive as a stale value (PR #68).
            .onChange(of: inspectorShown) { _, shown in
                if !shown { dragWidth = nil }
            }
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
struct SubagentPanelResizeHandle: View {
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
    /// Whether the resize cursor is currently pushed (issue #73).
    @State private var isCursorPushed = false

    /// The hit strip's width. The visible line stays a 1 pt hairline;
    /// a wider invisible strip is easier to land the pointer on (issue #73).
    private static let hitWidth: CGFloat = 14

    var body: some View {
        ZStack {
            Rectangle()
                .fill(QuietInstrumentPalette.cardLine)
                .frame(height: 1)
            Rectangle()
                .fill(.clear)
                .frame(width: Self.hitWidth)
                .contentShape(Rectangle())
        }
        .frame(width: Self.hitWidth)
        .help("Drag to resize the subagents panel")
        .onHover { hovering in
            // push/pop keeps the system's cursor stack balanced, so the
            // arrow comes back when the pointer leaves the strip.
            isCursorPushed = hovering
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
        // The panel — and with it the handle — can leave the view tree while
        // a drag runs (window narrowed below 900 pt, panel toggled off), so
        // the gesture never gets its end event: drop the anchor here or the
        // next drag would start from the stale one (PR #68 review).
        // If the strip disappears while hovered, `onHover(false)` never
        // fires and the pushed resize cursor would linger: pop it here
        // (issue #73).
        .onDisappear {
            startWidth = nil
            if isCursorPushed {
                NSCursor.pop()
                isCursorPushed = false
            }
        }
    }
}
