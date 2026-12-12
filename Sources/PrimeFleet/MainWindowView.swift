import AppKit
import FleetCore
import SwiftUI

/// The main window shell (P1): hosts the New Session sheet (issue #27),
/// the window-level key monitors, and the per-skin root router (issue
/// #144). The shell owns everything that must survive a skin switch —
/// `AppRuntime`-level state, the `VoiceClipPlayer`, the `WindowFocusState`,
/// the `FocusCycleKeyMonitor`, `NewSessionSheetView`, the modal dialogs and
/// the persisted skin id — and hands the live window state to the active
/// skin's root view through a `SkinRootContext`, so a skin owns its whole
/// layout inside the window canvas without the shell re-rendering it.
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
    /// pane reads `@Environment(\.fleetSkin)`. Switching skins swaps the
    /// routed root view (issue #144); drafts live in the view model and
    /// voice playback in the app-level player, so they survive the swap.
    private var skin: FleetSkin {
        (FleetSkinID(rawValue: selectedSkinIDRaw) ?? .fieldIndex).skin
    }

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

    /// The shared window state handed to the active skin's root view
    /// (issue #144): one struct, so a skin root sees everything the shell
    /// keeps alive across a skin switch (model, runtime state, voice
    /// player, live focus, focus binding) plus small helpers.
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

    /// The window's content: routed by the active skin id, exhaustively
    /// (no `default:`), so a new skin without a root view is a compile
    /// error, not a silent Classic (issue #144). Each root gets the same
    /// context; a bespoke layout renders entirely inside its own file, so
    /// parallel mockup implementations cannot conflict with each other.
    @ViewBuilder
    private var skinRoot: some View {
        switch skin.id {
        case .fieldIndex:
            FieldIndexRootView(context: rootContext)
        case .atmosphericPrecision:
            AtmosphericPrecisionRootView(context: rootContext)
        case .quietInstrument:
            QuietInstrumentRootView(context: rootContext)
        case .emberGraphite:
            EmberGraphiteRootView(context: rootContext)
        case .classic:
            ClassicRootView(context: rootContext)
        }
    }

    var body: some View {
        skinRoot
            .frame(minWidth: 740, minHeight: 480)
            .overlay { TranscriptQuoteOverlay(viewModel: viewModel) }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                viewModel.sideQuestionWindowWidth = $0
            }
        // Issue #136: the skin is injected once at the window's root, so
        // every pane below reads `@Environment(\.fleetSkin)`. Switching
        // skins swaps the routed root view (issue #144); the shell —
        // runtime, monitors, sheets, voice player — stays mounted.
        .environment(\.fleetSkin, skin)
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
            focusState.appFocus = newValue
            if newValue == .composer || newValue == .sidebar {
                focusState.isVoiceButtonFocused = false
            }
        }
        .onChange(of: viewModel.isSidebarVisible) { _, visible in
            guard !visible, appFocus == .sidebar || focusState.appFocus == .sidebar else { return }
            let target: AppFocusTarget? = hasComposer ? .composer : nil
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

    private var hasComposer: Bool {
        !viewModel.isViewingSubagentChild && viewModel.selectedEntry != nil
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
