import AppKit
import FleetCore
import SwiftUI

/// The Classic skin's root view (issue #144): the native split-view shell —
/// sidebar, conversation pane, and the resizable subagent panel as a
/// trailing column — extracted from `MainWindowView`'s old body unchanged.
/// The window shell keeps the monitors, sheets and modals; this view owns
/// only the layout and reads the shared window state from its
/// `SkinRootContext`, so the four studio skin roots can delegate here until
/// their bespoke layouts land (and any root can mix the shared panes into a
/// custom layout the same way).
struct ClassicRootView: View {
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
        // the `$focusState` binding `ConversationView` takes.
        @Bindable var focusState = context.focusState
        return GeometryReader { geo in
            let panelFits = geo.size.width >= Self.subagentPanelMinWindowWidth
            // Read in the body so the window tracks the flag and re-renders
            // when it changes (a read inside a Binding closure alone is not
            // observed).
            let panelWanted = viewModel.isSubagentPanelVisible
            let panelShown = panelFits && panelWanted
            // The widest width the panel may take in this window: the split
            // view keeps its ~587 pt minimum, so a wider panel overflows the
            // HStack and clips the sidebar and the panel (PR #68 review).
            let sidebarVisible = viewModel.isSidebarVisible
            let reservedLeadingWidth = skin.reservedLeadingWidth - (sidebarVisible ? 0 : Double(skin.sidebarMinWidth))
            let panelMaxWidth = SubagentPanelWidth.maxWidth(
                windowWidth: Double(geo.size.width),
                reservedLeadingWidth: reservedLeadingWidth
            )
            let panelWidth = min(dragWidth ?? SubagentPanelWidth.effective(viewModel.subagentPanelWidth), panelMaxWidth)
            HStack(spacing: 0) {
                NavigationSplitView(columnVisibility: Binding(
                    get: { viewModel.isSidebarVisible ? .all : .detailOnly },
                    set: { viewModel.setSidebarVisible($0 != .detailOnly) }
                )) {
                    SidebarView(
                        viewModel: viewModel,
                        newSessionFlow: context.newSessionFlow,
                        commandKeyMonitor: context.commandKeyMonitor,
                        sidebarFocus: context.sidebarFocus
                    )
                        .navigationSplitViewColumnWidth(
                            min: skin.sidebarMinWidth,
                            ideal: skin.sidebarIdealWidth,
                            max: skin.sidebarMaxWidth
                        )
                } detail: {
                    ConversationView(
                        viewModel: viewModel,
                        voiceClipPlayer: context.voiceClipPlayer,
                        onRetryVoiceClip: { viewModel.retryVoiceClip($0.id) },
                        composerFocus: context.composerFocus,
                        composerPopoverOpen: $focusState.isComposerPopoverOpen,
                        isVoiceButtonFocused: focusState.isVoiceButtonFocused
                    )
                }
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
                        SubagentPanelView(viewModel: viewModel)
                    }
                    .frame(width: panelWidth)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            // The window's canvas (issue #136): Classic keeps it transparent
            // over the native window chrome; a skin paints the whole window
            // behind its panes, so every gap (the resize handle's strip, the
            // composer's margins) lands on the skin's surface.
            .background(skin.windowBackground)
            // A hidden panel ends any drag: without this a live drag width
            // captured before the panel hid (window narrowed below 900 pt,
            // or the user toggled the panel off mid-drag) would survive as a
            // stale value and apply when the panel comes back (PR #68
            // review). The handle resets its own drag anchor on disappear.
            .onChange(of: panelShown) { _, shown in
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

    /// The hit strip's width. The visible line stays a hairline `Divider`;
    /// a wider invisible strip is easier to land the pointer on (issue #73).
    private static let hitWidth: CGFloat = 14

    var body: some View {
        ZStack {
            SkinHairline()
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
