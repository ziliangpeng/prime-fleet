import AppKit
import FleetCore
import SwiftUI

/// Report only actions exposed by each rendered list (not all stored clips).
struct VoiceClipActionFocusPreference: PreferenceKey {
    struct Value: Equatable, Sendable {
        var discards: [VoiceClipAction] = []
        var undos: [VoiceClipAction] = []
    }

    static let defaultValue = Value()

    static func reduce(value: inout Value, nextValue: () -> Value) {
        let next = nextValue()
        value.discards += next.discards
        value.undos += next.undos
    }
}

private struct QuickSearchPriorFocus {
    let appFocus: AppFocusTarget?
    let isVoiceButtonFocused: Bool
    let activityTraceControl: ActivityTraceControlID?
    weak var firstResponder: NSResponder?
}

/// The main window shell (requirements/ui.md): hosts the New Session sheet (issue #27),
/// the window-level key monitors, and the single window root view
/// (`QuietInstrumentRootView`, issue #241). The shell owns `AppRuntime`-level
/// state, `VoiceClipPlayer`, `WindowFocusState`, `FocusCycleKeyMonitor`,
/// `NewSessionSheetView`, and modal dialogs, handing the live window state
/// down through `SkinRootContext`.
struct MainWindowView: View {
    let viewModel: FleetViewModel
    @Bindable var newSessionFlow: NewSessionFlow
    @Bindable var quickSearchFlow: QuickSearchFlow
    @Bindable var rebirthDialog: RebirthDialog
    let shortcutGate: MainWindowShortcutGate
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
    @State private var quickSearchState = QuickSearchState()
    @State private var quickSearchPriorFocus: QuickSearchPriorFocus?
    @State private var quickSearchKeyMonitor: QuickSearchKeyMonitor?

    /// The shared window state handed to the root view (model, runtime
    /// state, voice player, live focus, focus binding) plus small helpers.
    private var rootContext: SkinRootContext {
        SkinRootContext(
            viewModel: viewModel,
            newSessionFlow: newSessionFlow,
            rebirthDialog: rebirthDialog,
            showRebirthConfirmation: showRebirthConfirmation,
            commandKeyMonitor: commandKeyMonitor,
            voiceClipPlayer: voiceClipPlayer,
            focusState: focusState,
            appFocus: $appFocus
        )
    }

    var body: some View {
        QuietInstrumentRootView(context: rootContext)
            .onPreferenceChange(VoiceClipActionFocusPreference.self) { actions in
                focusState.voiceClipActions = actions.discards + actions.undos
            }
            .frame(minWidth: 740, minHeight: 480)
            .overlay { TranscriptQuoteOverlay(viewModel: viewModel, rebirthDialog: rebirthDialog) }
            .overlay {
                if quickSearchState.isPresented {
                    QuickSearchOverlayView(
                        viewModel: viewModel,
                        state: $quickSearchState,
                        onSelect: { confirmQuickSearchSelection($0, in: $1) },
                        onDismiss: { dismissQuickSearch() }
                    )
                }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: {
                viewModel.windowSize = $0
            }
        .environment(\.transcriptWorkingDirectory, viewModel.transcriptWorkingDirectory)
        .environment(\.botLinkRoster, viewModel.botLinkRoster)
        .environment(\.openURL, OpenURLAction { url in
            botLinkOpenURLResult(BotLinkRoute.route(url)) { name in
                _ = viewModel.openBotLink(named: name)
            }
        })
        .sheet(isPresented: $newSessionFlow.isPresented) {
            NewSessionSheetView(viewModel: viewModel, flow: newSessionFlow)
        }
        .sheet(isPresented: $rebirthDialog.isPresented, onDismiss: {
            rebirthDialog.dismiss(on: viewModel)
        }) {
            if let confirmation = rebirthDialog.confirmation {
                RebirthConfirmationSheet(
                    name: confirmation.name,
                    onCancel: { rebirthDialog.isPresented = false },
                    onConfirm: { rebirthDialog.confirm(on: viewModel) }
                )
            }
        }
        // Whenever the `@FocusState` moves to the composer or the sidebar
        // (programmatic focus, a mouse click on another control, Esc in the
        // composer), the mic button stops owning the cycle (issue #123).
        // The value is also mirrored into the live `WindowFocusState`
        // (issue #131), so the Tab-cycle key monitor reads it from the
        // reference object instead of a captured `FocusState.Binding`.
        .onChange(of: appFocus) { _, newValue in
            if let newValue {
                if newValue != .voiceButton {
                    focusState.clearVoiceButtonFocus()
                }
                if newValue != .activityTrace {
                    focusState.clearActivityTraceFocus()
                }
                if case .botLink = newValue {} else {
                    focusState.clearBotLinkFocus()
                }
                focusState.appFocus = newValue
            } else if !focusState.isVoiceButtonFocused && focusState.focusedActivityTraceControl == nil
                        && focusState.focusedVoiceClipAction == nil
                        && focusState.focusedBotLink == nil
                        && !focusState.isVoiceClipDisclosureFocused {
                // The disclosure stop lives on the focus state like a clip
                // action (issue #311): moving onto it drops the `@FocusState`
                // to nil, which must not wipe the live stop.
                focusState.appFocus = nil
            }
        }
        .onChange(of: viewModel.isSidebarVisible) { _, visible in
            guard !visible, appFocus == .sidebar || focusState.appFocus == .sidebar else { return }
            // The composer editor is unmounted while a recording runs
            // (#429, #436): its stop is skipped then, so the fallback never
            // targets the absent editor.
            let target: AppFocusTarget? = hasComposerEditor ? .composer : (hasSubagentTree ? .subagentTree : nil)
            appFocus = target
            focusState.appFocus = target
        }
        .onChange(of: hasSubagentTree) { _, available in
            // Let the BTW draft take focus when the tree unmounts.
            guard !available, !viewModel.isShowingBTWInspectorTab,
                  appFocus == .subagentTree || focusState.appFocus == .subagentTree else { return }
            let target: AppFocusTarget? = hasComposerEditor ? .composer : (viewModel.isSidebarVisible ? .sidebar : nil)
            appFocus = target
            focusState.appFocus = target
        }
        .onChange(of: rebirthDialog.isCurrent(on: viewModel)) { _, _ in
            rebirthDialog.dismissIfInvalidated(on: viewModel)
        }
        // The mic button disappears with the composer: a subagent child
        // view (issue #51) or no selection must clear its focus flag, or a
        // later Tab would treat the gone button as the cycle's current stop
        // (issue #123).
        .onChange(of: viewModel.isViewingSubagentChild) { _, viewingChild in
            if viewingChild {
                focusState.clearVoiceButtonFocus()
            }
        }
        .onChange(of: viewModel.selectedEntry) { _, entry in
            if entry == nil {
                focusState.clearVoiceButtonFocus()
            }
        }
        .onChange(of: quickSearchFlow.openRequestCount) { _, _ in
            openQuickSearch()
        }
        .onChange(of: newSessionFlow.isPresented) { _, presented in
            if presented && quickSearchState.isPresented {
                dismissQuickSearch(restoreFocus: false)
            }
        }
        .onChange(of: viewModel.pendingRetireBot != nil) { _, presented in
            if presented && quickSearchState.isPresented {
                dismissQuickSearch(restoreFocus: false)
            }
        }
        .onChange(of: viewModel.pendingModelSwitch != nil) { _, presented in
            if presented && quickSearchState.isPresented {
                dismissQuickSearch(restoreFocus: false)
            }
        }
        .onAppear {
            installFocusCycleMonitor()
            installQuickSearchKeyMonitor()
        }
        .onDisappear {
            focusCycleMonitor?.stop()
            focusCycleMonitor = nil
            quickSearchKeyMonitor?.stop()
            quickSearchKeyMonitor = nil
            focusState.isQuickSearchOpen = false
            quickSearchFlow.isPresented = false
        }
    }

    private var hasComposer: Bool {
        !viewModel.isViewingSubagentChild && viewModel.selectedEntry != nil
    }

    /// Whether the composer's text editor is mounted and can take focus:
    /// the recording strip replaces the editor while a recording runs
    /// (issue #429), so the composer is not a Tab-cycle stop then. The mic /
    /// Stop slot and the rest of the composer card stay mounted, so
    /// `hasComposer` keeps covering them.
    private var hasComposerEditor: Bool {
        if case .recording = viewModel.voiceInputState { return false }
        return hasComposer
    }

    /// Whether the composer's OK quick-reply button is a Tab-cycle stop
    /// (issue #268): shown and enabled only while a root session is
    /// selected, not recording, not in inline Side Question mode, and the
    /// target is not waking or sending.
    private var hasQuickReply: Bool {
        guard let entry = viewModel.selectedEntry else { return false }
        if case .recording = viewModel.voiceInputState { return false }
        return hasComposer
            && !viewModel.isInlineSideQuestionComposerActive
            && viewModel.canSendQuickReply(for: entry.key)
    }

    private var hasSubagentTree: Bool {
        viewModel.isSubagentPanelVisible
            && !viewModel.isShowingBTWInspectorTab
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
            hasComposerEditor: { hasComposerEditor },
            hasSidebar: { viewModel.isSidebarVisible },
            hasSubagentTree: { hasSubagentTree },
            hasQuickReply: { hasQuickReply },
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
            shortcutGate: shortcutGate,
            hasRebirthButton: {
                switch viewModel.selectedRebirthItem {
                case .available, .notSent: true
                default: false
                }
            },
            cancelVoiceRecordingIfActive: {
                guard case .recording = viewModel.voiceInputState else { return false }
                viewModel.cancelVoiceRecording()
                return true
            },
            exitSideQuestionIfActive: {
                guard viewModel.isSideQuestionModeActive else { return false }
                viewModel.exitSideQuestionMode()
                return true
            },
            canActivateVoiceClipAction: canActivateVoiceClipAction,
            activateVoiceClipAction: { action in
                switch action {
                case let .discard(id): viewModel.discardVoiceClip(id)
                case let .undoDiscard(id): viewModel.restoreDiscardedVoiceClip(id)
                }
            },
            activateBotLink: { name in
                // Return on a focused bot link (issue #302): the same VM
                // selection operation the click route uses.
                _ = viewModel.openBotLink(named: name)
            }
        )
    }

    private func canActivateVoiceClipAction(_ action: VoiceClipAction) -> Bool {
        switch action {
        case let .discard(id): viewModel.canDiscardVoiceClip(id)
        case let .undoDiscard(id): viewModel.canRestoreDiscardedVoiceClip(id)
        }
    }

    private func showRebirthConfirmation() {
        guard shortcutGate.state.allowsShortcuts, !quickSearchFlow.isPresented else { return }
        rebirthDialog.present(for: viewModel)
    }

    /// Unwraps AppKit's shared window field editor (`NSTextView` with
    /// `isFieldEditor == true`) to its owning control (`delegate`, typically an
    /// `NSTextField`), because opening the quick-search `TextField` rebinds the
    /// same shared field editor to the overlay's own field.
    private static func restorableFirstResponder(for responder: NSResponder?) -> NSResponder? {
        guard let responder else { return nil }
        if let textView = responder as? NSTextView, textView.isFieldEditor {
            return textView.delegate as? NSResponder
        }
        return responder
    }

    private func installQuickSearchKeyMonitor() {
        guard quickSearchKeyMonitor == nil else { return }
        quickSearchKeyMonitor = QuickSearchKeyMonitor(
            focusState: focusState,
            shortcutGate: shortcutGate,
            open: { openQuickSearch() },
            moveSelection: { delta in
                quickSearchState.moveSelection(delta, in: viewModel.allSearchableEntries)
            },
            confirmSelection: {
                guard let entry = quickSearchState.selectedEntry(in: viewModel.allSearchableEntries) else {
                    if quickSearchState.highlightedEntryID != nil { dismissQuickSearch() }
                    return
                }
                confirmQuickSearchSelection(entry, in: viewModel.quickSearchTab(for: entry))
            },
            dismiss: { dismissQuickSearch() }
        )
    }

    private func openQuickSearch() {
        guard !quickSearchState.isPresented, shortcutGate.state.allowsShortcuts else { return }
        let window = NSApp.mainWindow
        let rawFirstResponder = window?.firstResponder
        let isComposerResponder = rawFirstResponder is ComposerTextView
        let isOtherEditableField = !isComposerResponder
            && QuickSearchKeyMonitor.isEditableTextResponder(rawFirstResponder)
        // Always read live `focusState.appFocus` (never captured `@FocusState`,
        // issues #123/#131) because this runs from an escaping NSEvent monitor.
        let currentAppFocus: AppFocusTarget?
        let wasVoiceButtonFocused: Bool
        let priorTraceControl: ActivityTraceControlID?
        if isComposerResponder {
            currentAppFocus = .composer
            wasVoiceButtonFocused = false
            priorTraceControl = nil
        } else if isOtherEditableField {
            currentAppFocus = nil
            wasVoiceButtonFocused = false
            priorTraceControl = nil
        } else {
            currentAppFocus = focusState.appFocus
            wasVoiceButtonFocused = focusState.isVoiceButtonFocused
            priorTraceControl = focusState.focusedActivityTraceControl
        }
        let restorableResponder: NSResponder? = (currentAppFocus == nil
            && !wasVoiceButtonFocused
            && priorTraceControl == nil)
            ? Self.restorableFirstResponder(for: rawFirstResponder)
            : nil
        quickSearchPriorFocus = QuickSearchPriorFocus(
            appFocus: currentAppFocus,
            isVoiceButtonFocused: wasVoiceButtonFocused,
            activityTraceControl: priorTraceControl,
            firstResponder: restorableResponder
        )
        // Clear transient focus rings behind the overlay so they never stay
        // lit while quick search is open or leak if confirmation lands on nil.
        focusState.clearVoiceButtonFocus()
        focusState.clearActivityTraceFocus()
        focusState.clearBotLinkFocus()
        focusState.appFocus = nil
        appFocus = nil
        focusState.isQuickSearchOpen = true
        quickSearchFlow.isPresented = true
        quickSearchState.open(in: viewModel.allSearchableEntries)
    }

    private func dismissQuickSearch(restoreFocus: Bool = true) {
        guard quickSearchState.isPresented else { return }
        let prior = quickSearchPriorFocus
        quickSearchPriorFocus = nil
        quickSearchState.dismiss()
        focusState.isQuickSearchOpen = false
        quickSearchFlow.isPresented = false
        if restoreFocus {
            // Re-issue a suppressed request only on dismissal without modal preemption (issue #448).
            viewModel.reissuePendingInputFocus()
            restoreFocusAfterDismiss(prior)
        }
    }

    private func confirmQuickSearchSelection(_ entry: SidebarEntry, in tab: SidebarListKind) {
        let prior = quickSearchPriorFocus
        quickSearchPriorFocus = nil
        quickSearchState.dismiss()
        focusState.isQuickSearchOpen = false
        quickSearchFlow.isPresented = false
        // Re-issue a suppressed request whether or not the result still exists (issue #448).
        viewModel.reissuePendingInputFocus()
        guard viewModel.selectSearchResult(entry, in: tab) else {
            restoreFocusAfterDismiss(prior)
            return
        }
        focusState.clearVoiceButtonFocus()
        focusState.clearActivityTraceFocus()
        let target = QuickSearchFocusLogic.confirmTarget(
            priorAppFocus: prior?.appFocus,
            hasComposer: hasComposer,
            hasComposerEditor: hasComposerEditor,
            hasSidebar: viewModel.isSidebarVisible
        )
        switch target {
        case .composer:
            appFocus = .composer
            focusState.appFocus = .composer
            if case .idle = viewModel.voiceInputState {
                viewModel.requestInputFocus()
            }
        case let other?:
            NSApp.mainWindow?.makeFirstResponder(nil)
            appFocus = other
            focusState.appFocus = other
        case nil:
            NSApp.mainWindow?.makeFirstResponder(nil)
            appFocus = nil
            focusState.appFocus = nil
        }
    }

    private func restoreFocusAfterDismiss(_ prior: QuickSearchPriorFocus?) {
        let window = NSApp.mainWindow
        let restorableView: NSView? = {
            guard let view = prior?.firstResponder as? NSView, view.window === window else {
                return nil
            }
            return view
        }()
        let resolution = QuickSearchFocusLogic.dismissTarget(
            priorAppFocus: prior?.appFocus,
            wasVoiceButtonFocused: prior?.isVoiceButtonFocused == true,
            priorTraceControl: prior?.activityTraceControl,
            hasRestorableFirstResponder: restorableView != nil,
            hasComposer: hasComposer,
            hasComposerEditor: hasComposerEditor,
            hasSidebar: viewModel.isSidebarVisible,
            hasSubagentTree: hasSubagentTree,
            hasQuickReply: hasQuickReply,
            availableTraceControls: focusState.activityTraceControls,
            availableVoiceClipActions: focusState.voiceClipActions.filter(canActivateVoiceClipAction),
            hasVoiceClipDisclosure: focusState.isVoiceClipDisclosureAvailable,
            availableBotLinks: focusState.botLinks
        )
        switch resolution {
        case .activityTrace(let control):
            window?.makeFirstResponder(nil)
            focusState.focusActivityTrace(control)
            appFocus = nil
        case .appFocus(let target):
            focusState.clearVoiceButtonFocus()
            focusState.clearActivityTraceFocus()
            if target == .voiceButton {
                focusState.isVoiceButtonFocused = true
                window?.makeFirstResponder(nil)
            } else if target == .quickReplyButton || target == .sidebar || target == .subagentTree {
                window?.makeFirstResponder(nil)
            }
            switch target {
            case .voiceClipAction, .voiceClipDisclosure:
                // The live focus state owns these stops: drop the AppKit
                // editor so activation never falls through to Send.
                window?.makeFirstResponder(nil)
                appFocus = nil
            case let .botLink(linkID):
                // The live focus state owns the link stop too (issue #302):
                // re-arm `activeBotLinkFocus` (not just `focusState.appFocus`,
                // which the monitor would clear as stale) so the Tab cycle
                // and Return land on the link again, and keep the overlay's
                // AppKit editor released.
                window?.makeFirstResponder(nil)
                focusState.focusBotLink(linkID)
                appFocus = nil
            default:
                appFocus = target
            }
            focusState.appFocus = target
            if target == .composer, case .idle = viewModel.voiceInputState {
                viewModel.requestInputFocus()
            }
        case .firstResponder:
            focusState.clearVoiceButtonFocus()
            focusState.clearActivityTraceFocus()
            appFocus = nil
            focusState.appFocus = nil
            window?.makeFirstResponder(nil)
            guard let view = restorableView else { return }
            // Defer until SwiftUI finishes unmounting QuickSearchOverlayView so
            // the overlay's TextField teardown does not release or re-clobber
            // the shared AppKit field editor after we restore it.
            let focusState = self.focusState
            DispatchQueue.main.async { [weak window, weak view] in
                guard let window, let view,
                      view.window === window,
                      window === NSApp.keyWindow,
                      window.attachedSheet == nil,
                      NSApp.modalWindow == nil,
                      !rebirthDialog.blocksMainWindow,
                      !focusState.isQuickSearchOpen,
                      focusState.appFocus == nil,
                      !focusState.isVoiceButtonFocused,
                      focusState.focusedActivityTraceControl == nil
                else { return }
                window.makeFirstResponder(view)
            }
        case .clear:
            focusState.clearVoiceButtonFocus()
            focusState.clearActivityTraceFocus()
            window?.makeFirstResponder(nil)
            appFocus = nil
            focusState.appFocus = nil
        }
    }
}
