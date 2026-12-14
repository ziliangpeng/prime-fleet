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

    /// The inspector width while a resize drag is in progress; `nil` when no
    /// drag runs, so the panel shows the persisted width (issue #64).
    @State private var dragWidth: Double?

    var body: some View {
        // A binding source for the composer popover flag on the shared
        // `WindowFocusState` reference (issue #131): `@Bindable` projects
        // the `$focusState` binding the composer takes.
        @Bindable var focusState = context.focusState
        return GeometryReader { geo in
            let placement = InspectorPlacement.placement(
                windowWidth: geo.size.width,
                windowHeight: geo.size.height
            )
            let maxTopHeight = InspectorPlacement.maxTopHeight(paneHeight: geo.size.height)
            let inspectorShown = viewModel.isSubagentPanelVisible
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

                InspectorSplitLayout(placement: placement) {
                    QuietInstrumentMainPaneView(
                        context: context,
                        composerPopoverOpen: $focusState.isComposerPopoverOpen
                    )

                    if inspectorShown {
                        if placement == .trailing {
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
                        } else {
                            QuietHairline()
                        }

                        SideQuestionInspector(viewModel: viewModel, placement: placement) {
                            QuietInstrumentInspectorView(
                                context: context,
                                placement: placement,
                                maxTopHeight: maxTopHeight
                            )
                        }
                        .frame(width: placement == .trailing ? inspectorWidth : nil)
                        .clipped()
                        .accessibilitySortPriority(placement == .top ? 1 : 0)
                    }
                }
                .accessibilityElement(children: .contain)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            // The window's canvas behind its panes.
            .background(QuietInstrumentPalette.window)
            // A hidden inspector or a flip away from trailing ends any width
            // drag, so a live width captured before cannot survive as stale.
            .onChange(of: inspectorShown) { _, shown in
                if !shown { dragWidth = nil }
            }
            .onChange(of: placement) { _, newPlacement in
                if newPlacement != .trailing { dragWidth = nil }
            }
        }
    }
}

/// Places the main pane, separator, and inspector either side-by-side
/// (`.trailing`) or stacked with the inspector above the conversation (`.top`)
/// while preserving the inspector's SwiftUI view identity across flips.
private struct InspectorSplitLayout: Layout {
    let placement: InspectorPlacement

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let mainPane = subviews.first else { return }
        guard subviews.count >= 3 else {
            mainPane.place(
                at: bounds.origin,
                anchor: .topLeading,
                proposal: ProposedViewSize(bounds.size)
            )
            return
        }

        let divider = subviews[1]
        let inspector = subviews[2]

        switch placement {
        case .trailing:
            let dividerSize = divider.sizeThatFits(ProposedViewSize(width: nil, height: bounds.height))
            let inspectorSize = inspector.sizeThatFits(ProposedViewSize(width: nil, height: bounds.height))
            let mainWidth = max(0, bounds.width - dividerSize.width - inspectorSize.width)

            mainPane.place(
                at: bounds.origin,
                anchor: .topLeading,
                proposal: ProposedViewSize(width: mainWidth, height: bounds.height)
            )
            divider.place(
                at: CGPoint(x: bounds.minX + mainWidth, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: dividerSize.width, height: bounds.height)
            )
            inspector.place(
                at: CGPoint(x: bounds.minX + mainWidth + dividerSize.width, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: inspectorSize.width, height: bounds.height)
            )

        case .top:
            let maxTopHeight = InspectorPlacement.maxTopHeight(paneHeight: bounds.height)
            let dividerSize = divider.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            let inspectorMeasured = inspector.sizeThatFits(
                ProposedViewSize(width: bounds.width, height: maxTopHeight)
            )
            let inspectorHeight = min(inspectorMeasured.height, maxTopHeight)
            let mainHeight = max(0, bounds.height - inspectorHeight - dividerSize.height)

            inspector.place(
                at: bounds.origin,
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: inspectorHeight)
            )
            divider.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY + inspectorHeight),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: dividerSize.height)
            )
            mainPane.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY + inspectorHeight + dividerSize.height),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: mainHeight)
            )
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
