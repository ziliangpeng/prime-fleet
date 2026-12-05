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
    /// The app-level shared single-clip voice player (issue #131): owned by
    /// `AppRuntime` so playback survives view-tree refreshes, passed down to
    /// the conversation pane's transcript.
    let voiceClipPlayer: VoiceClipPlayer
    /// The selected interface skin (issues #136, #139), persisted via
    /// `@AppStorage` so the View › Interface menu, the header picker and
    /// this window observe the same UserDefaults key instantly; Field Index
    /// is the default and an unknown stored value falls back to it.
    @AppStorage("primeFleet.selectedSkinID") private var selectedSkinIDRaw = FleetSkinID.fieldIndex.rawValue

    /// The active skin's tokens (issue #136): resolved from the persisted
    /// selection and injected into the window's whole tree below, so every
    /// pane reads `@Environment(\.fleetSkin)` and a switch repaints live
    /// over the same view tree (scroll position, drafts and voice playback
    /// survive — no `.id()` teardown).
    private var skin: FleetSkin {
        (FleetSkinID(rawValue: selectedSkinIDRaw) ?? .fieldIndex).skin
    }

    /// Below this window width the subagent panel stays hidden (issue #50).
    static let subagentPanelMinWindowWidth: CGFloat = 900

    /// The panel width while a resize drag is in progress (issue #64); nil
    /// when no drag runs, so the panel shows the persisted width.
    @State private var dragWidth: Double?
    /// The window's keyboard focus (issue #94): the sidebar list, the
    /// composer, and the mic button (issue #119) register here, so `Esc` in
    /// the composer can hand focus back to the sidebar (and its arrow-key
    /// row navigation).
    @FocusState private var appFocus: AppFocusTarget?
    /// Live, reference-backed keyboard-focus state (issue #123): the
    /// mic-button focus flag and the composer popover flag. The Tab-cycle
    /// key monitor reads this instance directly — a captured
    /// `FocusState.Binding` reads back stale or `nil` inside the `NSEvent`
    /// monitor, which is why Space/Return never started a recording on the
    /// mic button.
    @State private var focusState = WindowFocusState()
    /// The window's Tab / Space / Escape key monitor (issue #119). Owned
    /// here (not in `AppRuntime`) because it drives this window's
    /// `@FocusState` binding; installed once on appear.
    @State private var focusCycleMonitor: FocusCycleKeyMonitor?

    var body: some View {
        GeometryReader { geo in
            let panelFits = geo.size.width >= Self.subagentPanelMinWindowWidth
            // Read in the body so the window tracks the flag and re-renders
            // when it changes (a read inside a Binding closure alone is not
            // observed).
            let panelWanted = viewModel.isSubagentPanelVisible
            let panelShown = panelFits && panelWanted
            // The widest width the panel may take in this window: the split
            // view keeps its ~587 pt minimum, so a wider panel overflows the
            // HStack and clips the sidebar and the panel (PR #68 review).
            let panelMaxWidth = SubagentPanelWidth.maxWidth(
                windowWidth: Double(geo.size.width),
                reservedLeadingWidth: skin.reservedLeadingWidth
            )
            // The rendered width: the stored preference capped for this
            // window (the stored value itself stays as chosen for wider
            // windows); a drag in progress shows its live width, capped by
            // the same limit so the panel never overflows mid-drag.
            let panelWidth = dragWidth ?? SubagentPanelWidth.effective(
                viewModel.subagentPanelWidth,
                windowWidth: Double(geo.size.width),
                reservedLeadingWidth: skin.reservedLeadingWidth
            )
            HStack(spacing: 0) {
                NavigationSplitView {
                    SidebarView(
                        viewModel: viewModel,
                        newSessionFlow: newSessionFlow,
                        commandKeyMonitor: commandKeyMonitor,
                        sidebarFocus: $appFocus
                    )
                        .navigationSplitViewColumnWidth(
                            min: skin.sidebarMinWidth,
                            ideal: skin.sidebarIdealWidth,
                            max: skin.sidebarMaxWidth
                        )
                } detail: {
                    ConversationView(
                        viewModel: viewModel,
                        voiceClipPlayer: voiceClipPlayer,
                        composerFocus: $appFocus,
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
                    SubagentPanelView(viewModel: viewModel)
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
            // or the user toggled the panel off mid-drag) would survive as
            // a stale value and apply when the panel comes back (PR #68
            // review). The handle resets its own drag anchor on disappear.
            .onChange(of: panelShown) { _, shown in
                if !shown { dragWidth = nil }
            }
        }
        .frame(minWidth: 740, minHeight: 480)
        // Issue #136: the skin is injected once at the window's root. The
        // tree below is never torn down on a switch — the environment value
        // change re-renders in place.
        .environment(\.fleetSkin, skin)
        .sheet(isPresented: $newSessionFlow.isPresented) {
            NewSessionSheetView(viewModel: viewModel, flow: newSessionFlow)
        }
        // Whenever the `@FocusState` moves to the composer or the sidebar
        // (programmatic focus, a mouse click on another control, Esc in the
        // composer), the mic button stops owning the cycle (issue #123).
        // The value is also mirrored into the live `WindowFocusState`
        // (issue #131), so the Tab-cycle key monitor reads it from the
        // reference object instead of a captured `FocusState.Binding`.
        .onChange(of: appFocus) { _, newValue in
            focusState.appFocus = newValue
            if newValue == .composer || newValue == .sidebar {
                focusState.isVoiceButtonFocused = false
            }
        }
        // The mic button disappears with the composer: a subagent child
        // view (issue #51) or no selection must clear its focus flag, or a
        // later Tab would treat the gone button as the cycle's current stop
        // (issue #123).
        .onChange(of: viewModel.isViewingSubagentChild) { _, viewingChild in
            if viewingChild {
                focusState.isVoiceButtonFocused = false
            }
        }
        .onChange(of: viewModel.selectedEntry) { _, entry in
            if entry == nil {
                focusState.isVoiceButtonFocused = false
            }
        }
        // Issue #136: switching skins repaints the input bar; the mic
        // button's focus flag does not survive as a stale accent ring.
        .onChange(of: skin.id) { _, _ in
            focusState.isVoiceButtonFocused = false
        }
        .onAppear {
            installFocusCycleMonitor()
        }
        .onDisappear {
            focusCycleMonitor?.stop()
            focusCycleMonitor = nil
        }
    }

    /// Installs the window's Tab-cycle key monitor (issue #119) once. The
    /// monitor reads the live state at event time — the `WindowFocusState`
    /// reference (focus, popover flag), the composer's presence, and the
    /// voice state machine — so it never goes stale as the selection and
    /// views change; only focus *moves* go through the captured
    /// `@FocusState` binding (writes are safe, issue #123).
    private func installFocusCycleMonitor() {
        guard focusCycleMonitor == nil else { return }
        // The current focus reaches the monitor through the live
        // `WindowFocusState` only (issue #131): the initial value is synced
        // here, later changes through `.onChange(of: appFocus)`. No
        // captured `FocusState.Binding` is read inside the `NSEvent`
        // monitor anymore (issue #123).
        focusState.appFocus = appFocus
        let focus = $appFocus
        focusCycleMonitor = FocusCycleKeyMonitor(
            setAppFocus: { focus.wrappedValue = $0 },
            focusState: focusState,
            hasComposer: {
                // The composer is hidden while a subagent child is viewed
                // (read-only, issue #51) and when nothing is selected; the
                // cycle then collapses onto the sidebar (issue #119).
                !viewModel.isViewingSubagentChild && viewModel.selectedEntry != nil
            },
            activateVoiceButton: {
                // Space/Return on the mic button (issue #119): start a
                // recording, or stop the running one — the clip shows at
                // once and its transcript auto-sends from the background
                // (issue #127). Matches the (disabled-while-busy) button.
                guard let entry = viewModel.selectedEntry,
                    !viewModel.isWaking(entry.key),
                    !viewModel.isSending(entry.key)
                else { return }
                switch viewModel.voiceInputState {
                case .idle:
                    viewModel.startVoiceRecording(for: entry)
                case .recording:
                    Task { await viewModel.stopAndSendVoiceRecording() }
                }
            },
            cancelVoiceRecordingIfActive: {
                // Escape on the mic button while recording (issue #119).
                guard case .recording = viewModel.voiceInputState else { return false }
                viewModel.cancelVoiceRecording()
                return true
            }
        )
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
