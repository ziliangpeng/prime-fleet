import AppKit
import FleetCore
import SwiftUI

/// The main window shell (P1): hosts the New Session sheet (issue #27),
/// the window-level key monitors, and the single window root view
/// (`QuietInstrumentRootView`, issue #241). The shell owns `AppRuntime`-level
/// state, `VoiceClipPlayer`, `WindowFocusState`, `FocusCycleKeyMonitor`,
/// `NewSessionSheetView`, and modal dialogs, handing the live window state
/// down through `SkinRootContext`.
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

    /// The shared window state handed to the root view (model, runtime
    /// state, voice player, live focus, focus binding) plus small helpers.
    private var rootContext: SkinRootContext {
        SkinRootContext(
            viewModel: viewModel,
            newSessionFlow: newSessionFlow,
            commandKeyMonitor: commandKeyMonitor,
            voiceClipPlayer: voiceClipPlayer,
            focusState: focusState,
            appFocus: $appFocus
        )
    }

    var body: some View {
        QuietInstrumentRootView(context: rootContext)
            .frame(minWidth: 740, minHeight: 480)
            .overlay { TranscriptQuoteOverlay(viewModel: viewModel) }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                viewModel.sideQuestionWindowWidth = $0
            }
        .environment(\.transcriptWorkingDirectory, viewModel.transcriptWorkingDirectory)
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
            if let newValue {
                focusState.appFocus = newValue
                if newValue != .voiceButton {
                    focusState.isVoiceButtonFocused = false
                }
                if newValue != .activityTrace {
                    focusState.focusedActivityTraceControl = nil
                }
            } else if !focusState.isVoiceButtonFocused && focusState.focusedActivityTraceControl == nil {
                focusState.appFocus = nil
            }
        }
        .onChange(of: viewModel.isSidebarVisible) { _, visible in
            guard !visible, appFocus == .sidebar || focusState.appFocus == .sidebar else { return }
            let target: AppFocusTarget? = hasComposer ? .composer : (hasSubagentTree ? .subagentTree : nil)
            appFocus = target
            focusState.appFocus = target
        }
        .onChange(of: hasSubagentTree) { _, available in
            // Let the BTW draft take focus when the tree unmounts.
            guard !available, !showsBTWTab,
                  appFocus == .subagentTree || focusState.appFocus == .subagentTree else { return }
            let target: AppFocusTarget? = hasComposer ? .composer : (viewModel.isSidebarVisible ? .sidebar : nil)
            appFocus = target
            focusState.appFocus = target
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
        .onAppear {
            installFocusCycleMonitor()
        }
        .onDisappear {
            focusCycleMonitor?.stop()
            focusCycleMonitor = nil
        }
    }

    private var hasComposer: Bool {
        !viewModel.isViewingSubagentChild && viewModel.selectedEntry != nil
    }

    private var showsBTWTab: Bool {
        viewModel.effectiveSideQuestionLayout == .panel
            && viewModel.selectedEntry != nil
            && !viewModel.isViewingSubagentChild
            && viewModel.rightInspectorTab == .btw
    }

    private var hasSubagentTree: Bool {
        let inspectorFits = viewModel.sideQuestionWindowWidth >= SideQuestionLayoutMode.panelMinWindowWidth
        return inspectorFits
            && viewModel.isSubagentPanelVisible
            && !showsBTWTab
            && (viewModel.selectedSubagentTree?.hasDescendants == true)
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
            hasComposer: { hasComposer },
            hasSidebar: { viewModel.isSidebarVisible },
            hasSubagentTree: { hasSubagentTree },
            activateVoiceButton: {
                // Space/Return on the mic button (issue #119): start a
                // recording, or stop the running one — the clip shows at
                // once and its transcript auto-sends from the background
                // (issue #127). Like the mic button, only starting a
                // recording is blocked while waking or sending.
                switch viewModel.voiceInputState {
                case .idle:
                    guard let entry = viewModel.selectedEntry,
                        !viewModel.isWaking(entry.key),
                        !viewModel.isSending(entry.key)
                    else { return }
                    viewModel.startVoiceRecording(for: entry)
                case .recording:
                    Task { await viewModel.stopAndSendVoiceRecording() }
                }
            },
            voiceInputState: { viewModel.voiceInputState },
            cancelVoiceRecordingIfActive: {
                guard case .recording = viewModel.voiceInputState else { return false }
                viewModel.cancelVoiceRecording()
                return true
            },
            exitSideQuestionIfActive: {
                guard viewModel.isSideQuestionModeActive else { return false }
                viewModel.exitSideQuestionMode()
                return true
            }
        )
    }
}
