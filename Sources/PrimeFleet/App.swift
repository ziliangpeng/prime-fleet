import AppKit
import FleetCore
import Observation
import SwiftUI

/// One queued recovery notice: a corrupt-state or corrupt voice-clip index
/// outcome reported by the stores.
enum RecoveryNotice: Equatable {
    case state(StateStore.CorruptStateRecovery)
    case voiceIndex(VoiceClipStore.CorruptIndexRecovery)
}

/// Presents corrupt-state and corrupt voice-clip index recoveries through a
/// single alert. macOS SwiftUI shows only one alert per view at a time: a
/// second alert whose presentation binding becomes true while the first is
/// up is silently dropped and never re-presents, so notices queue here in
/// report order and the next one is promoted only after AppKit has finished
/// closing the current sheet.
/// Both kinds of recovery reports are deduplicated by value: each distinct
/// outcome is shown once per run. A later success after failure (or failure
/// after success), or a different backup path, still presents. A seen value
/// never returns after dismissal.
@MainActor
@Observable
final class RecoveryAlerts {
    /// Undismissed notices in report order; the head is the one shown.
    private var queue: [RecoveryNotice] = []
    private(set) var current: RecoveryNotice?
    private var seen: [RecoveryNotice] = []

    var next: RecoveryNotice? { queue.first }

    /// True while any notice is waiting or showing; only clear once every
    /// reported notice has been dismissed.
    var isBlocking: Bool { !queue.isEmpty }

    func report(_ recovery: StateStore.CorruptStateRecovery) {
        admit(.state(recovery))
    }

    func report(_ recovery: VoiceClipStore.CorruptIndexRecovery) {
        admit(.voiceIndex(recovery))
    }

    private func admit(_ notice: RecoveryNotice) {
        guard !seen.contains(notice) else { return }
        seen.append(notice)
        queue.append(notice)
    }

    /// Promotes the head of the queue unless a notice already shows or a
    /// sheet is still attached (AppKit has not finished closing it).
    func presentNext(hasAttachedSheet: Bool) {
        guard current == nil, !hasAttachedSheet, let next else { return }
        current = next
    }

    /// SwiftUI sends extra `set(false)` calls, including ones capturing a
    /// stale or nil notice; only the currently presented notice is dismissed,
    /// so every other call is a no-op.
    func dismiss(_ notice: RecoveryNotice?) {
        guard let notice, notice == current else { return }
        current = nil
        queue.removeFirst()
    }
}

/// Owns the app-wide `FleetViewModel`, optional `--fixtures` demo server, and
/// foreground/background notification hooks.
@MainActor
final class AppRuntime: ControlAppFacts {
    let viewModel: FleetViewModel?
    let newSessionFlow = NewSessionFlow()
    let quickSearchFlow = QuickSearchFlow()
    let rebirthDialog = RebirthDialog()
    let recoveryAlerts = RecoveryAlerts()
    var shortcutGate: MainWindowShortcutGate {
        MainWindowShortcutGate(
            viewModel: viewModel, newSessionFlow: newSessionFlow,
            rebirthDialog: rebirthDialog, recoveryAlerts: recoveryAlerts
        )
    }
    var menuActions: MainWindowMenuActions {
        MainWindowMenuActions(shortcutGate: shortcutGate, quickSearchFlow: quickSearchFlow,
                              quickCreate: newSessionFlow.quickCreate(viewModel:),
                              quoteSelection: quoteSelectedTranscriptText(on:))
    }
    /// Tracks the Command modifier for the sidebar's Cmd+1…9 badges. Owned
    /// here for the whole app lifetime, so the monitor is installed once,
    /// not on every sidebar view init (#62).
    let commandKeyMonitor = CommandKeyMonitor()
    /// The window's shared single-clip voice player (issue #127), hoisted
    /// from the transcript list's `@State` to app level (issue #131): audio
    /// playback survives view-tree refreshes, and the player is passed down
    /// to whatever transcript is showing.
    let voiceClipPlayer = VoiceClipPlayer()
    let startupError: String?
    let buildStamp: BuildStamp?
    private let demoEnvironment: DemoEnvironment?
    private var agentControl: AppControlRuntime?
    private var observers: [NSObjectProtocol] = []
    private var listToggleMonitor: ListToggleKeyMonitor?
    private var newSessionKeyMonitor: NewSessionKeyMonitor?
    private var composerFocusMonitor: ComposerFocusKeyMonitor?

    enum StartupInput {
        case demo(DemoEnvironment)
        case production(stateURL: URL, agentDirectory: URL, cliPath: String, userDefaults: UserDefaults)
    }

    static func makeStartupViewModel(
        for input: StartupInput,
        recoveryAlerts: RecoveryAlerts
    ) -> FleetViewModel {
        let reportCorruption: @Sendable (StateStore.CorruptStateRecovery) -> Void = { recovery in
            Task { @MainActor in recoveryAlerts.report(recovery) }
        }
        let reportCorruptIndex: @Sendable (VoiceClipStore.CorruptIndexRecovery) -> Void = { recovery in
            Task { @MainActor in recoveryAlerts.report(recovery) }
        }
        switch input {
        case .demo(let demo):
            return demo.makeViewModel(
                onCorruptState: reportCorruption,
                onCorruptIndex: reportCorruptIndex
            )
        case let .production(stateURL, agentDirectory, cliPath, userDefaults):
            return FleetViewModel.makeProduction(
                agentDirectory: agentDirectory,
                stateStore: StateStore(url: stateURL, onCorruptState: reportCorruption),
                cliPath: cliPath,
                isDemoMode: false,
                userDefaults: userDefaults,
                onCorruptIndex: reportCorruptIndex
            )
        }
    }

    init(
        arguments args: [String] = ProcessInfo.processInfo.arguments,
        environment env: [String: String] = ProcessInfo.processInfo.environment,
        stateURL productionState: @autoclosure () -> URL = StateStore.defaultURL(),
        defaults: UserDefaults = .standard,
        notificationCenter center: NotificationCenter = .default,
        makeDemo: (Bool) throws -> DemoEnvironment = {
            try DemoEnvironment(resetFleetFile: $0, includeRebirthFixture: true)
        },
        makeViewModel: @MainActor (StartupInput, RecoveryAlerts) -> FleetViewModel = AppRuntime.makeStartupViewModel
    ) {
        self.buildStamp = Bundle.main.infoDictionary.flatMap(BuildStamp.init(info:))
        let useDemo = args.contains("--fixtures")
            || args.contains("--demo")
            || env["PRIME_FLEET_DEMO"] == "1"

        let stateURL: URL
        if useDemo {
            do {
                let demo = try makeDemo(args.contains("--reset-demo"))
                stateURL = demo.stateURL
                self.demoEnvironment = demo
                self.viewModel = makeViewModel(.demo(demo), recoveryAlerts)
                self.startupError = nil
            } catch {
                // Never fall back to the real daemon when demo mode fails to start.
                self.demoEnvironment = nil
                self.viewModel = nil
                self.startupError = "Demo mode failed to start: \(error)"
                return
            }
        } else {
            stateURL = productionState()
            self.demoEnvironment = nil
            self.viewModel = makeViewModel(
                .production(stateURL: stateURL, agentDirectory: AgentPaths.agentDirectory(),
                            cliPath: DaemonDiscovery.cliPath, userDefaults: defaults),
                recoveryAlerts
            )
            self.startupError = nil
        }

        guard let vm = self.viewModel else { return }
        agentControl = AppControlRuntime(viewModel: vm, app: self, stateURL: stateURL,
                                         defaults: defaults, environment: env)
        // Ctrl+Tab cycles the sidebar list forward and Cmd+Shift+E cycles it
        // in reverse (issues #24, #272); installed here so both work no matter
        // which view has focus, the composer included. Both are inert while
        // quick search is open so neither changes state behind the overlay.
        self.listToggleMonitor = ListToggleKeyMonitor(
            shortcutGate: shortcutGate,
            toggle: { [weak self] in
                guard let self, !self.quickSearchFlow.isPresented else { return }
                vm.toggleVisibleList()
            },
            reverseToggle: { [weak self] in
                guard let self, !self.quickSearchFlow.isPresented else { return }
                vm.toggleVisibleListBackward()
            }
        )
        // Cmd+N quick-creates and Cmd+Shift+N opens the options sheet
        // (issue #49); exact modifier matching, ahead of menu key equivalents.
        self.newSessionKeyMonitor = NewSessionKeyMonitor(
            shortcutGate: shortcutGate,
            quickCreate: { [weak self] in
                self?.quickCreateNewSession()
            },
            presentOptions: { [weak self] in
                self?.newSessionFlow.present()
            },
            isQuickSearchOpen: { [weak self] in self?.quickSearchFlow.isPresented == true }
        )
        // Cmd+K focuses the composer and opens the slash popover on an empty
        // draft (issue #94); inert while quick search is open so it cannot
        // steal focus or insert `/` behind the overlay.
        self.composerFocusMonitor = ComposerFocusKeyMonitor(shortcutGate: shortcutGate) { [weak self] in
            guard let self, !self.quickSearchFlow.isPresented else { return }
            vm.requestInputFocus()
            if vm.currentDraft.isEmpty {
                vm.currentDraft = "/"
            }
        }
        let demo = self.demoEnvironment
        observers.append(
            center.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in vm.setAppActive(true) }
            }
        )
        observers.append(
            center.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in vm.setAppActive(false) }
            }
        )
        observers.append(
            center.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { [weak self, weak center] _ in
                // Synchronous on purpose (#170): a scheduled Task would never
                // run before the process exits, so the polite `detach` frames
                // must be flushed here, bounded by `stopBlocking`'s timeout.
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.agentControl?.stop()
                    vm.stopBlocking()
                    demo?.stop()
                    self.listToggleMonitor?.stop()
                    self.newSessionKeyMonitor?.stop()
                    self.composerFocusMonitor?.stop()
                    self.commandKeyMonitor.stop()
                    if let center { self.observers.forEach(center.removeObserver) }
                    self.observers.removeAll()
                }
            }
        )
    }

    private func quoteSelectedTranscriptText(on viewModel: FleetViewModel) {
        guard viewModel.selectedEntry != nil, !viewModel.isViewingSubagentChild,
            let window = NSApp.keyWindow,
            let text = TranscriptSelectionQuoter.explicitSelection(in: window)
        else { return }
        viewModel.quoteSelection(text)
    }

    @discardableResult
    func start() -> Task<Void, Never>? {
        guard let viewModel else { return nil }
        viewModel.setAppActive(NSApp?.isActive ?? true)
        viewModel.start()
        return agentControl?.start()
    }

    var controlBuildCommit: String? {
        guard case let .git(commit, _)? = buildStamp?.provenance else { return nil }
        return commit
    }

    var controlFrontmost: Bool { NSApp?.isActive == true }

    var controlOpenDialog: String? {
        if rebirthDialog.blocksMainWindow { return "rebirth" }
        if viewModel?.pendingRetireBot != nil { return "retire" }
        if viewModel?.pendingModelSwitch != nil { return "modelSwitch" }
        if newSessionFlow.isPresented { return "newSession" }
        if recoveryAlerts.isBlocking { return "recovery" }
        let gate = shortcutGate.state
        return gate.hasAttachedSheet || gate.hasAppKitModalWindow ? "other" : nil
    }

    /// Issue #49: the menu/monitor entry point for New Session — create right
    /// away in the home directory with the daemon default model; on failure
    /// the options sheet opens with the error inline (requirements/ui/sidebar/new-session.md).
    func quickCreateNewSession() {
        guard shortcutGate.state.allowsShortcuts, let viewModel else { return }
        newSessionFlow.quickCreate(viewModel: viewModel)
    }
}

/// Presents queued recovery notices through one `.alert` modifier. The head
/// of the queue is promoted when it is admitted (or when an earlier notice
/// is dismissed with no sheet attached) and again after AppKit has finished
/// closing any sheet — never on a bare task hop, which can race SwiftUI's
/// own sheet teardown and leave the old sheet attached to the next notice.
struct RecoveryAlertPresenter: ViewModifier {
    let alerts: RecoveryAlerts

    func body(content: Content) -> some View {
        // Captured by this body's binding: dismissal only takes effect for
        // the notice this presentation was built from.
        let notice = alerts.current
        content
            .alert(
                Self.title(for: notice),
                isPresented: Binding(
                    get: { alerts.current != nil },
                    set: { if !$0 { alerts.dismiss(notice) } }
                ),
                presenting: notice
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { notice in
                Self.message(for: notice)
            }
            .onChange(of: alerts.next, initial: true) { _, _ in
                presentIfClear()
            }
            .onReceive(NotificationCenter.default.publisher(
                for: NSWindow.didEndSheetNotification
            )) { _ in
                Task { @MainActor in presentIfClear() }
            }
    }

    private func presentIfClear() {
        alerts.presentNext(hasAttachedSheet: NSApp.windows.contains { $0.attachedSheet != nil })
    }

    private static func title(for notice: RecoveryNotice?) -> String {
        switch notice {
        case .state: "Saved State Could Not Be Read"
        case .voiceIndex: "Voice Clip Index Could Not Be Read"
        case nil: ""
        }
    }

    private static func message(for notice: RecoveryNotice) -> Text {
        switch notice {
        case .state(.backedUp(let backup)):
            Text("A copy of the original file was saved at \(backup.path).")
        case .state(.backupFailed(let source)):
            Text("The original file at \(source.path) could not be backed up. Prime Fleet won’t replace it until a backup succeeds.")
        case .voiceIndex(.backedUp(let backup)):
            Text(
                "A copy of the original file was kept at \(backup.path). "
                    + "Saved clips are hidden until the index is repaired; "
                    + "new recordings still save. Repair steps are in the "
                    + "README’s deployment notes."
            )
        case .voiceIndex(.backupFailed(let source)):
            Text(
                "The file at \(source.path) could not be backed up. "
                    + "New recordings cannot be saved until it is repaired, removed, "
                    + "or a backup succeeds. The original file was left untouched."
            )
        }
    }
}

@main
struct PrimeFleetApp: App {
    @State private var runtime = AppRuntime()

    var body: some Scene {
        WindowGroup("Prime Fleet") {
            if let viewModel = runtime.viewModel {
                MainWindowView(
                    viewModel: viewModel,
                    newSessionFlow: runtime.newSessionFlow,
                    quickSearchFlow: runtime.quickSearchFlow,
                    rebirthDialog: runtime.rebirthDialog,
                    shortcutGate: runtime.shortcutGate,
                    commandKeyMonitor: runtime.commandKeyMonitor,
                    voiceClipPlayer: runtime.voiceClipPlayer
                )
                .environment(\.buildStamp, runtime.buildStamp)
                .modifier(RecoveryAlertPresenter(alerts: runtime.recoveryAlerts))
                .onAppear {
                    runtime.start()
                }
            } else {
                ContentUnavailableView(
                    "Unable to start Prime Fleet",
                    systemImage: "exclamationmark.triangle",
                    description: Text(runtime.startupError ?? "Unknown startup error.")
                )
                .frame(minWidth: 520, minHeight: 320)
            }
        }
        .defaultSize(width: 1020, height: 680)
        .commands {
            // Issue #49: the default File > New Window item also claims Cmd+N,
            // and the first menu match wins — Cmd+N would open a duplicate
            // window instead of quick-creating. The app is one window (requirements/ui.md),
            // so the item is removed and Cmd+N stays with Sidebar > New
            // Session.
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .saveItem) {
                VoiceToggleMenuItem(menuActions: runtime.menuActions)
            }
            CommandGroup(after: .pasteboard) {
                QuoteSelectionMenuItem(menuActions: runtime.menuActions)
            }
            SidebarCommands(menuActions: runtime.menuActions)
            ViewCommands(menuActions: runtime.menuActions)
        }
    }
}

/// View › Show Subagents with `Cmd+Option+I` (issue #50): toggles the
/// subagent tree panel. The menu key equivalent works while the composer
/// has focus and never moves focus to the panel. View › Go to Parent
/// Subagent with `Cmd+[` (issue #51) walks the breadcrumb of the child view
/// one level up; a safe no-op at the root.
private struct ViewCommands: Commands {
    let menuActions: MainWindowMenuActions

    var body: some Commands {
        CommandMenu("View") {
            // Guard at action time: disabling these items for a dialog can
            // leave stale key equivalents until the menu is reopened.
            SidebarVisibilityMenuItem(menuActions: menuActions)
            SideQuestionMenuItem(menuActions: menuActions)

            Button("Show Subagents") {
                menuActions.perform(.toggleSubagentPanel)
            }
            .keyboardShortcut("i", modifiers: [.command, .option])

            // Keep enabled at the root so Cmd+[ does not become stale.
            Button("Go to Parent Subagent") {
                menuActions.perform(.goToParentSubagent)
            }
            .keyboardShortcut("[", modifiers: [.command])
        }
    }
}

private struct SidebarVisibilityMenuItem: View {
    let menuActions: MainWindowMenuActions

    var body: some View {
        let viewModel = menuActions.shortcutGate.viewModel
        Button(viewModel?.isSidebarVisible == false ? "Show Sidebar" : "Hide Sidebar") {
            menuActions.perform(.toggleSidebar)
        }
        .keyboardShortcut("d", modifiers: .command)
        .disabled(viewModel == nil)
    }
}

private struct SideQuestionMenuItem: View {
    let menuActions: MainWindowMenuActions

    var body: some View {
        let viewModel = menuActions.shortcutGate.viewModel
        Button("Toggle Side Question (/btw)") {
            menuActions.perform(.toggleSideQuestion)
        }
        .keyboardShortcut("b", modifiers: .command)
        .disabled(viewModel?.selectedEntry == nil || (
            viewModel?.isViewingSubagentChild == true && viewModel?.voiceInputState.targetKey == nil
        ))
    }
}

private struct VoiceToggleMenuItem: View {
    let menuActions: MainWindowMenuActions
    private var viewModel: FleetViewModel? { menuActions.shortcutGate.viewModel }

    private var title: String {
        if case .recording? = viewModel?.voiceInputState {
            if viewModel?.isMultiClipVoiceMode == true && viewModel?.isRecordingSideQuestion != true {
                return "Stop & Save Voice Clip"
            }
            return "Stop & Send Voice Recording"
        }
        return "Start Voice Recording"
    }

    var body: some View {
        Button(title) {
            menuActions.perform(.toggleVoice)
        }
        .keyboardShortcut("s", modifiers: .command)
        .disabled(!(viewModel?.canToggleVoiceRecording ?? false))
    }
}

private struct QuoteSelectionMenuItem: View {
    let menuActions: MainWindowMenuActions

    var body: some View {
        let viewModel = menuActions.shortcutGate.viewModel
        Button("Quote Selection") {
            menuActions.perform(.quoteSelection)
        }
        .keyboardShortcut(TranscriptSelectionQuoter.shortcut, modifiers: .command)
        .disabled(viewModel?.selectedEntry == nil || viewModel?.isViewingSubagentChild == true)
    }
}

private struct SidebarCommands: Commands {
    let menuActions: MainWindowMenuActions

    var body: some Commands {
        CommandMenu("Sidebar") {
            SidebarMenuItems(menuActions: menuActions)
        }
    }
}

private struct SidebarMenuItems: View {
    private static let sidebarSlots: [(position: Int, key: KeyEquivalent)] = [
        (1, "1"), (2, "2"), (3, "3"),
        (4, "4"), (5, "5"), (6, "6"),
        (7, "7"), (8, "8"), (9, "9"),
    ]

    let menuActions: MainWindowMenuActions
    private var shortcutGate: MainWindowShortcutGate { menuActions.shortcutGate }
    private var viewModel: FleetViewModel? { shortcutGate.viewModel }

    private var rowNoun: String {
        (viewModel?.visibleList ?? .bots).rowNoun
    }

    var body: some View {
        // Routed through QuickSearchKeyMonitor (exact Cmd+F and bare F ahead
        // of menu matching), so the item carries no key equivalent — AppKit's
        // lenient menu matching would otherwise fire on Cmd+Option+F /
        // Cmd+Shift+F or during modal sheets (same single-owner pattern as
        // NewSessionKeyMonitor, issue #62) and would contend with macOS
        // Ctrl+Cmd+F full screen.
        Button("Find Bot or Session…") {
            menuActions.perform(.findBotOrSession)
        }
        .disabled(
            viewModel == nil
                || shortcutGate.isAppDialogBlocking
        )

        Divider()

        // Issue #26: explicit list selectors next to the Ctrl+Tab toggle. Setting
        // the already-visible list is a no-op in `setVisibleList`.
        Button("Show Bots") {
            menuActions.perform(.showList(.bots))
        }
        .keyboardShortcut("[", modifiers: [.command, .shift])

        Button("Show Sessions") {
            menuActions.perform(.showList(.sessions))
        }
        .keyboardShortcut("]", modifiers: [.command, .shift])

        Button("Show Long Running") {
            menuActions.perform(.showList(.longRunning))
        }

        Button("Show Cron") {
            menuActions.perform(.showList(.cron))
        }

        // Issue #101: Cmd+E as a left-hand toggle between the two lists,
        // next to Ctrl+Tab and the Cmd+Shift+[ / ] selectors above. The
        // menu key equivalent alone is enough, also with the composer
        // focused: the app's Edit menu carries no Find > Use Selection for
        // Find item that could claim Cmd+E, verified with an in-process
        // event probe.
        Button("Switch List") {
            menuActions.perform(.switchList)
        }
        .keyboardShortcut("e", modifiers: .command)

        // Issue #272: Cmd+Shift+E cycles the tabs in reverse (B → C → L → S → B).
        // The keyboard event is owned by ListToggleKeyMonitor (exact modifier
        // matching, ahead of menu matching), so the item carries no key
        // equivalent — AppKit's lenient matching would otherwise fire the
        // Cmd+E "Switch List" item on Cmd+Shift+E, and a displayed ⌘⇧E would
        // never fire from the keyboard (same single-owner pattern as the New
        // Session items, #62).
        Button("Switch List Backward") {
            menuActions.perform(.switchListBackward)
        }

        Divider()

        // Issue #49: Cmd+N creates right away in the home directory with the
        // daemon default model; the sheet (issue #27) stays available behind
        // Option-click on "+" and Cmd+Shift+N. The keyboard events are routed
        // through NewSessionKeyMonitor (exact modifier matching, ahead of
        // menu matching), so the items carry no key equivalents — a displayed
        // ⌘N/⇧⌘N would never fire from the keyboard and mislead (#62). The
        // menu is the mouse fallback; without a view model (startup error)
        // the items are disabled instead of dead clicks (#62).
        Button("New Session") {
            menuActions.perform(.quickCreateSession)
        }
        .disabled(viewModel == nil)

        Button("New Session with Options…") {
            menuActions.perform(.presentNewSessionOptions)
        }
        .disabled(viewModel == nil)

        Divider()

        Button(viewModel?.isSelectedEntryPinned == true ? "Unpin" : "Pin") {
            menuActions.perform(.togglePin)
        }
        .keyboardShortcut("x", modifiers: [.command, .shift])
        .disabled(viewModel?.canPinSelectedEntry != true)

        Divider()

        // Issue #11: each item names the row it selects, so the menu (and its
        // shortcuts) say what "Go to Bot 2" actually goes to.
        ForEach(Self.sidebarSlots, id: \.position) { slot in
            Button(viewModel?.goToMenuTitle(position: slot.position) ?? "Go to \(rowNoun) \(slot.position)") {
                menuActions.perform(.selectSidebarSlot(slot.position))
            }
            .keyboardShortcut(slot.key, modifiers: .command)
            .disabled(viewModel?.entry(atSidebarIndex: slot.position - 1) == nil)
        }
    }
}
