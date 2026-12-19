import FleetCore
import SwiftUI

/// The live window state passed from `MainWindowView` to the window's root
/// layout (`QuietInstrumentRootView`). The window shell owns the runtime,
/// key monitors, New Session sheet and modal dialogs; this context carries
/// the shared state, focus bindings and small helpers down to the panes
/// (`ComposerTextEditor`, `MarkdownBlocksView`, `VoiceClipPlayer`). It is
/// `@MainActor` like the view model and focus state it carries, so the
/// helper methods and bindings stay synchronous on the main actor.
@MainActor
struct SkinRootContext {
    /// The app's live view model: entries, drafts, transcripts, voice input.
    let viewModel: FleetViewModel
    /// The New Session flow (issue #27): a bespoke sidebar's "+" opens the
    /// options sheet through it.
    let newSessionFlow: NewSessionFlow
    let rebirthDialog: RebirthDialog
    let showRebirthConfirmation: () -> Void
    /// App-lifetime Command-key tracker for the sidebar's Cmd+1…9 badges
    /// (owned by `AppRuntime`, #62).
    let commandKeyMonitor: CommandKeyMonitor
    /// The app-level shared single-clip voice player (issue #131): playback
    /// survives view-tree refreshes, so every transcript plays through it.
    let voiceClipPlayer: VoiceClipPlayer
    /// The window's live reference-backed focus state (issue #123): the
    /// mic-button focus flag, the composer popover flag and the mirrored
    /// `appFocus`. The Tab-cycle key monitor reads this same instance.
    let focusState: WindowFocusState
    /// The window's keyboard-focus binding (issue #94): a layout registers
    /// its list as `.sidebar`, its composer as `.composer`, its mic button
    /// as `.voiceButton`, so `Esc` and the Tab cycle keep working in any
    /// layout.
    var appFocus: FocusState<AppFocusTarget?>.Binding

    // MARK: - Focus aliases

    /// The shared focus binding under the names the panes take it as: the
    /// sidebar's `sidebarFocus` and the composer's `composerFocus` are the
    /// same window binding.
    var sidebarFocus: FocusState<AppFocusTarget?>.Binding { appFocus }
    var composerFocus: FocusState<AppFocusTarget?>.Binding { appFocus }
    var subagentTreeFocus: FocusState<AppFocusTarget?>.Binding { appFocus }

    // MARK: - Subagent inspector bindings

    /// Whether the subagent inspector column is shown (issue #50), as a
    /// binding so a bespoke header or toolbar toggle drives it directly.
    var showInspector: Binding<Bool> {
        Binding(
            get: { viewModel.isSubagentPanelVisible },
            set: { viewModel.setSubagentPanelVisible($0) }
        )
    }

    /// The inspector's persisted width (issue #64), normalized on write.
    var inspectorWidth: Binding<Double> {
        Binding(
            get: { viewModel.subagentPanelWidth },
            set: { viewModel.setSubagentPanelWidth($0) }
        )
    }

    // MARK: - New Session helpers

    /// Creates a session right away in the home directory with the daemon
    /// default model (issue #49): the "+" button's click action.
    func startNewSession() {
        guard !rebirthDialog.blocksMainWindow else { return }
        newSessionFlow.quickCreate(viewModel: viewModel)
    }

    /// Opens the New Session options sheet (issue #27): the "+" button's
    /// Option-click action.
    func presentNewSessionOptions() {
        guard !rebirthDialog.blocksMainWindow else { return }
        newSessionFlow.present()
    }
}
