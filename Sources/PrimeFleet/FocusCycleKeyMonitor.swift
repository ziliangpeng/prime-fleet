import AppKit
import FleetCore

/// Intercepts plain Tab / Shift+Tab for the window's focus cycle
/// (requirements/ui/keyboard.md), focused control activation and Escape
/// while recording in the main window.
///
/// A local `NSEvent` monitor for `.keyDown` sees each key event before
/// `sendEvent` dispatches it, so the cycle works even while the composer
/// `NSTextView` has focus. Accessibility Full Keyboard Access owns system
/// traversal. Separately, the native key-view loop owns Tab when a Rebirth
/// button is visible and Keyboard navigation is enabled. Ctrl+Tab (the
/// sidebar list toggle, #24) and any Cmd/Option combination pass through
/// untouched, as does Tab while the composer's slash/mention popover is
/// open or an input method has marked text: those keep their existing
/// Tab-complete/accept behavior (issues #94, #107).
///
/// Issues #123, #131: the current focus is derived from live AppKit state
/// plus the reference-backed `WindowFocusState`, never from a captured
/// `FocusState.Binding` (which reads back stale or `nil` inside the escaping
/// monitor callback, so Space/Return on the mic never fired). The composer
/// check matches the composer's own `ComposerTextView` subclass, not any
/// `NSTextView`: AppKit's field editors (for example the subagent panel's
/// filter `TextField`) would otherwise be mistaken for the composer and get
/// composer-specific Tab handling (issue #131).
@MainActor
final class FocusCycleKeyMonitor {
    private let tokens = MonitorTokens()

    private final class MonitorTokens: @unchecked Sendable {
        var eventMonitor: Any?
        var mouseMonitor: Any?
        var resignKeyObserver: (any NSObjectProtocol)?
    }

    enum FocusMode {
        case custom
        case rebirthKeyView
        case fullKeyboardAccess

        init(fullKeyboardAccess: Bool, keyboardNavigation: Bool, hasRebirthButton: Bool) {
            if fullKeyboardAccess {
                self = .fullKeyboardAccess
            } else if keyboardNavigation, hasRebirthButton {
                self = .rebirthKeyView
            } else {
                self = .custom
            }
        }
    }

    /// AppKit's `isFullKeyboardAccessEnabled` reports Keyboard navigation,
    /// not Accessibility Full Keyboard Access. macOS has no public getter for
    /// the latter. This undocumented preference is read-only; if absent, the
    /// system accessor returns false and the app retains its usual focus mode.
    static func readFullKeyboardAccess(
        readBoolean: (String, String) -> Bool = { key, domain in
            CFPreferencesGetAppBooleanValue(key as CFString, domain as CFString, nil)
        }
    ) -> Bool {
        readBoolean("keyboardAccessEnabled", "com.apple.universalaccess")
    }

    enum TabAction: Equatable {
        case passThrough
        case rebirthKeyView(FocusCycleTab)
        case custom(FocusCycleTab)
    }

    /// `nil` means this is not a Tab the window focus cycle handles.
    static func tabAction(
        keyCode: Int,
        flags: NSEvent.ModifierFlags,
        focusMode: FocusMode,
        hasMarkedText: Bool,
        hasActiveComposerPopover: Bool
    ) -> TabAction? {
        guard let tab = FocusCycleTab.kind(
            keyCode: keyCode,
            shift: flags.contains(.shift),
            hasOtherModifiers: !flags.intersection([.control, .option, .command]).isEmpty
        ) else { return nil }
        guard !hasMarkedText, !hasActiveComposerPopover else { return .passThrough }
        switch focusMode {
        case .fullKeyboardAccess: return .passThrough
        case .rebirthKeyView: return .rebirthKeyView(tab)
        case .custom: return .custom(tab)
        }
    }

    /// Handles one key-down event: true means swallow it, false lets AppKit
    /// dispatch it as usual. The caller extracts the plain values first —
    /// `NSEvent` is not `Sendable`, so it cannot cross into this main-actor
    /// function.
    static func intercept(
        in window: NSWindow,
        keyCode: Int,
        flags eventFlags: NSEvent.ModifierFlags,
        windowState: MainWindowShortcutState,
        focusMode: FocusMode,
        setAppFocus: (AppFocusTarget?) -> Void,
        focusState: WindowFocusState,
        hasComposer: () -> Bool,
        hasComposerEditor: () -> Bool = { true },
        hasSidebar: () -> Bool,
        hasSubagentTree: () -> Bool,
        hasQuickReply: () -> Bool,
        activateVoiceButton: () -> Void,
        voiceInputState: () -> VoiceInputState,
        cancelVoiceRecordingIfActive: () -> Bool,
        exitSideQuestionIfActive: () -> Bool,
        canActivateVoiceClipAction: (VoiceClipAction) -> Bool,
        activateVoiceClipAction: (VoiceClipAction) -> Void,
        activateBotLink: (String) -> Void
    ) -> Bool {
        // Quick search owns Tab, Esc, Up, Down, and Return while open.
        guard windowState.allowsShortcuts, !focusState.isQuickSearchOpen else { return false }
        // Caps Lock and other device flags are not shortcut modifiers.
        let flags = eventFlags.intersection([.shift, .control, .option, .command])
        // The effective current focus (issues #123, #131), derived from
        // live AppKit state plus the reference-backed `WindowFocusState` —
        // a captured `FocusState.Binding` reads back stale or `nil` inside
        // this monitor, which is why Space/Return never fired on the mic.
        // Only the composer's own `ComposerTextView` counts as the
        // composer: a generic `NSTextView` match would also hit AppKit's
        // field editors inside `TextField`s (the subagent panel's filter
        // field) and wrongly apply composer Tab behavior there.
        let composerTextView = window.firstResponder as? ComposerTextView
        let textViewResponder = window.firstResponder as? NSTextView
        let isOtherActiveTextResponder = composerTextView == nil
            && textViewResponder.map { $0.isEditable || $0.selectedRange().length > 0 } == true
        let current: AppFocusTarget?
        if composerTextView != nil {
            current = .composer
            // The user clicked back into the text box with the mouse: the
            // mic-button and trace focus flags die immediately (issues #123, #242).
            focusState.clearVoiceButtonFocus()
            focusState.clearActivityTraceFocus()
            focusState.clearVoiceClipActionFocus()
            focusState.clearVoiceClipDisclosureFocus()
            focusState.clearBotLinkFocus()
        } else if isOtherActiveTextResponder {
            // Another editable field (subagent filter, BTW draft, etc.) or an
            // active transcript text selection owns focus: clear stale
            // transient mic and trace focus atomically so Space/Return/Esc
            // behave natively and never activate mic or trace.
            focusState.clearVoiceButtonFocus()
            focusState.clearActivityTraceFocus()
            focusState.clearVoiceClipActionFocus()
            focusState.clearVoiceClipDisclosureFocus()
            focusState.clearBotLinkFocus()
            current = focusState.appFocus
        } else if focusState.isVoiceButtonFocused {
            current = .voiceButton
        } else if focusState.focusedActivityTraceControl != nil {
            current = .activityTrace
        } else if let botLink = focusState.focusedBotLink {
            current = .botLink(botLink)
        } else {
            // If `appFocus` still holds a transient stop without its active
            // owner, clear it atomically so later keys never see a stale stop.
            if focusState.appFocus == .activityTrace {
                focusState.clearActivityTraceFocus()
            }
            if case .botLink = focusState.appFocus, focusState.focusedBotLink == nil {
                focusState.clearBotLinkFocus()
            }
            if focusState.appFocus == .voiceButton {
                focusState.clearVoiceButtonFocus()
            }
            if focusState.appFocus == .quickReplyButton, !hasQuickReply() {
                focusState.appFocus = nil
            }
            // A disclosure stop without its composer (the bar lives in the
            // composer card) is stale and clears; a merely unavailable
            // disclosure keeps its stop so the activation keys below stay
            // swallowed, exactly like a focused clip action that disappeared
            // (issue #311).
            if focusState.appFocus == .voiceClipDisclosure, !hasComposer() {
                focusState.clearVoiceClipDisclosureFocus()
            }
            current = focusState.appFocus
        }

        let hasMarkedText = (window.firstResponder as? NSTextView)?.hasMarkedText() ?? false

        // An input method or composer popover keeps its local Tab handling.
        if let action = tabAction(
            keyCode: keyCode,
            flags: eventFlags,
            focusMode: focusMode,
            hasMarkedText: hasMarkedText,
            hasActiveComposerPopover: current == .composer && focusState.isComposerPopoverOpen
        ) {
            // The Rebirth exception is AppKit key-view traversal, not
            // Accessibility Full Keyboard Access. Only it needs an explicit
            // focus move from the composer, whose editor would consume Tab.
            if case let .rebirthKeyView(tab) = action {
                focusState.clearVoiceButtonFocus()
                focusState.clearActivityTraceFocus()
                focusState.clearVoiceClipActionFocus()
                focusState.clearVoiceClipDisclosureFocus()
                focusState.clearBotLinkFocus()
                guard composerTextView != nil else { return false }
                if tab == .plain {
                    window.selectNextKeyView(nil)
                } else {
                    window.selectPreviousKeyView(nil)
                }
                return true
            }
            guard case let .custom(tab) = action else { return false }
            let composer = hasComposer()
            // The recording strip replaces the composer editor while a
            // recording runs (issue #429): only a mounted editor is a
            // stop; the mic / Stop slot keeps its stop.
            let composerEditor = composer && hasComposerEditor()
            let sidebar = hasSidebar()
            let subagentTree = hasSubagentTree()
            let activityTrace = !focusState.activityTraceControls.isEmpty
            let quickReply = composer && hasQuickReply()
            let voiceClipDisclosure = composer && focusState.isVoiceClipDisclosureAvailable
            let voiceClipActions = composer ? focusState.voiceClipActions.filter(canActivateVoiceClipAction) : []
            let botLinks = focusState.botLinks
            let isForward = tab == .plain

            // While focus is inside the transcript's activity trace, Tab /
            // Shift+Tab step through its visible controls and exit cleanly at
            // the boundary into the adjacent app focus stop (issue #242).
            if current == .activityTrace, activityTrace,
               let nextControl = ActivityTraceDisclosureState.stepFocus(
                   from: focusState.focusedActivityTraceControl,
                   in: focusState.activityTraceControls,
                   forward: isForward
               )
            {
                focusState.focusActivityTrace(nextControl)
                return true
            }

            let target = isForward
                ? AppFocusCycle.next(
                    from: current,
                    hasComposer: composer,
                    hasComposerEditor: composerEditor,
                    hasSidebar: sidebar,
                    hasSubagentTree: subagentTree,
                    hasActivityTrace: activityTrace,
                    hasQuickReply: quickReply,
                    hasVoiceClipDisclosure: voiceClipDisclosure,
                    voiceClipActions: voiceClipActions,
                    botLinks: botLinks
                )
                : AppFocusCycle.previous(
                    from: current,
                    hasComposer: composer,
                    hasComposerEditor: composerEditor,
                    hasSidebar: sidebar,
                    hasSubagentTree: subagentTree,
                    hasActivityTrace: activityTrace,
                    hasQuickReply: quickReply,
                    hasVoiceClipDisclosure: voiceClipDisclosure,
                    voiceClipActions: voiceClipActions,
                    botLinks: botLinks
                )
            guard let target else { return false }
            if target == .activityTrace,
               let entryControl = ActivityTraceDisclosureState.stepFocus(
                   from: nil,
                   in: focusState.activityTraceControls,
                   forward: isForward
               )
            {
                focusState.focusActivityTrace(entryControl)
            } else {
                focusState.clearActivityTraceFocus()
            }
            // Entering a bot link stop transfers focus to that link's live
            // owner; any other target clears link focus (issue #302).
            if case let .botLink(linkID) = target {
                focusState.focusBotLink(linkID)
            } else {
                focusState.clearBotLinkFocus()
            }
            moveFocus(to: target, in: window, focusState: focusState, setAppFocus: setAppFocus)
            // Swallow the event so AppKit neither inserts a tab nor runs
            // its key-view focus move.
            return true
        }

        // The active editor's marked text and composer popovers take priority,
        // then recording cancellation, then leaving BTW without moving focus.
        if keyCode == 53 {
            let hasActivePopover = FocusCycleEscape.hasActiveComposerPopover(
                isComposerFirstResponder: composerTextView != nil,
                isComposerPopoverOpen: focusState.isComposerPopoverOpen
            )
            guard flags.isEmpty, !hasMarkedText, !hasActivePopover else { return false }
            switch FocusCycleEscape.action(
                keyCode: keyCode,
                hasModifiers: !flags.isEmpty,
                hasMarkedText: hasMarkedText,
                hasActiveComposerPopover: hasActivePopover,
                voiceInputState: voiceInputState(),
                current: current
            ) {
            case .cancelRecording:
                return cancelVoiceRecordingIfActive()
            case .leaveVoiceButton, .leaveVoiceClipAction:
                if exitSideQuestionIfActive() { return true }
                // The composer editor is unmounted while a recording runs
                // (#436): leaving the voice surface must not land on the
                // absent editor — the sidebar, or a cleared focus when
                // neither is present.
                if hasSidebar() {
                    moveFocus(to: .sidebar, in: window, focusState: focusState, setAppFocus: setAppFocus)
                } else if hasComposer() && hasComposerEditor() {
                    moveFocus(to: .composer, in: window, focusState: focusState, setAppFocus: setAppFocus)
                } else {
                    focusState.clearVoiceButtonFocus()
                    window.makeFirstResponder(nil)
                    setAppFocus(nil)
                }
                return true
            case .leaveActivityTrace:
                if exitSideQuestionIfActive() { return true }
                focusState.clearActivityTraceFocus()
                if let target: AppFocusTarget = hasSidebar() ? .sidebar : (hasComposer() && hasComposerEditor() ? .composer : nil) {
                    moveFocus(to: target, in: window, focusState: focusState, setAppFocus: setAppFocus)
                } else {
                    focusState.clearVoiceButtonFocus()
                    window.makeFirstResponder(nil)
                    setAppFocus(nil)
                }
                return true
            case .leaveBotLink:
                if exitSideQuestionIfActive() { return true }
                focusState.clearBotLinkFocus()
                if let target: AppFocusTarget = hasComposer() && hasComposerEditor() ? .composer : (hasSidebar() ? .sidebar : nil) {
                    moveFocus(to: target, in: window, focusState: focusState, setAppFocus: setAppFocus)
                } else {
                    focusState.clearVoiceButtonFocus()
                    window.makeFirstResponder(nil)
                    setAppFocus(nil)
                }
                return true
            case .leaveSubagentTree:
                if exitSideQuestionIfActive() { return true }
                if let target: AppFocusTarget = hasSidebar() ? .sidebar : (hasComposer() && hasComposerEditor() ? .composer : nil) {
                    moveFocus(to: target, in: window, focusState: focusState, setAppFocus: setAppFocus)
                } else {
                    focusState.clearVoiceButtonFocus()
                    window.makeFirstResponder(nil)
                    setAppFocus(nil)
                }
                return true
            case nil:
                return exitSideQuestionIfActive()
            }
        }

        // Own activation even if the focused row disappeared before SwiftUI
        // reconciled its controls. Return must not fall through to Send.
        if focusMode == .custom, let action = focusState.focusedVoiceClipAction,
           keyCode == 49 || keyCode == 36 || keyCode == 76
        {
            if flags.isEmpty, !hasMarkedText,
               focusState.voiceClipActions.contains(action), canActivateVoiceClipAction(action)
            {
                activateVoiceClipAction(action)
            }
            return true
        }
        // Space (49), Return (36), or keypad Enter (76) on the focused
        // unsent-clips Show-all disclosure: expand or collapse the bar list
        // (issue #311). Swallowed even when the disclosure disappeared before
        // SwiftUI reconciled, so the key never falls through to the composer —
        // the same rule as clip actions above.
        if focusMode == .custom, current == .voiceClipDisclosure,
           keyCode == 49 || keyCode == 36 || keyCode == 76
        {
            if flags.isEmpty, !hasMarkedText,
               focusState.isVoiceClipDisclosureAvailable,
               let activate = focusState.activateVoiceClipDisclosure
            {
                activate()
            }
            return true
        }
        // Return (36) or keypad Enter (76) on a focused bot link: open the
        // named bot with the same VM selection operation as a click
        // (issue #302). Space (49) is not bound for links. Swallowed even
        // when the focused link disappeared before SwiftUI reconciled the
        // transcript, so the key never falls through to the composer — the
        // same rule as clip actions.
        if focusMode == .custom, let link = focusState.focusedBotLink,
           keyCode == 36 || keyCode == 76
        {
            if flags.isEmpty, !hasMarkedText, focusState.botLinks.contains(link) {
                activateBotLink(link.name)
            }
            return true
        }
        guard flags.isEmpty else { return false }
        // Space (49) or Return (36) on the mic button: start a recording, or
        // stop the running one, transcribe, and auto-send. Swallowed so AppKit
        // never scrolls or activates the button a second time (issue #123).
        if focusMode == .custom, current == .voiceButton, keyCode == 49 || keyCode == 36 {
            activateVoiceButton()
            return true
        }
        // Space (49) or Return (36) on a focused activity trace button: toggle
        // that group or row reliably even with Full Keyboard Access off
        // (issue #242).
        if focusMode == .custom, current == .activityTrace,
           let control = focusState.focusedActivityTraceControl,
           keyCode == 49 || keyCode == 36
        {
            focusState.activateActivityTraceControl?(control)
            return true
        }
        return false
    }

    /// Applies one focus move (issue #119, #123): the SwiftUI `@FocusState`
    /// does the focusing; moving to the mic button also drops the window's
    /// first responder first, so the composer's caret is really gone — with
    /// Full Keyboard Access off the button may not become first responder,
    /// and a live caret would otherwise still eat Space as typing. The
    /// mic-button flag in the live `WindowFocusState` (not the
    /// `FocusState.Binding`, which reads back stale inside the monitor,
    /// issue #123) tracks whether the button owns the cycle, so Space /
    /// Return on it fire reliably.
    private static func moveFocus(
        to target: AppFocusTarget,
        in window: NSWindow,
        focusState: WindowFocusState,
        setAppFocus: (AppFocusTarget?) -> Void
    ) {
        focusState.isVoiceButtonFocused = target == .voiceButton
        if case .botLink = target {
            // The live focus state owns the link stop; `focusBotLink` already
            // set it, and the AppKit editor must not keep activation keys.
        } else {
            focusState.clearBotLinkFocus()
        }
        if target != .activityTrace {
            focusState.clearActivityTraceFocus()
            focusState.appFocus = target
        }
        switch target {
        case .activityTrace, .botLink, .voiceClipAction, .voiceClipDisclosure:
            // The live state owns these controls; clear the prior AppKit
            // editor so clip and disclosure activation can never fall
            // through to Send.
            window.makeFirstResponder(nil)
            setAppFocus(nil)
        case .voiceButton, .quickReplyButton:
            window.makeFirstResponder(nil)
            setAppFocus(target)
        default:
            setAppFocus(target)
        }
    }

    init(
        setAppFocus: @escaping (AppFocusTarget?) -> Void,
        focusState: WindowFocusState,
        hasComposer: @escaping () -> Bool,
        hasComposerEditor: @escaping () -> Bool = { true },
        hasSidebar: @escaping () -> Bool,
        hasSubagentTree: @escaping () -> Bool = { false },
        hasQuickReply: @escaping () -> Bool = { false },
        activateVoiceButton: @escaping () -> Void,
        voiceInputState: @escaping () -> VoiceInputState,
        shortcutGate: MainWindowShortcutGate,
        hasRebirthButton: @escaping () -> Bool = { false },
        cancelVoiceRecordingIfActive: @escaping () -> Bool,
        exitSideQuestionIfActive: @escaping () -> Bool = { false },
        canActivateVoiceClipAction: @escaping (VoiceClipAction) -> Bool,
        activateVoiceClipAction: @escaping (VoiceClipAction) -> Void,
        activateBotLink: @escaping (String) -> Void
    ) {
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // `NSEvent` is not Sendable: extract values before entering the main actor.
            let keyCode = Int(event.keyCode)
            let flags = event.modifierFlags
            let swallow = MainActor.assumeIsolated {
                let windowState = shortcutGate.state
                guard windowState.allowsShortcuts, let window = NSApp?.mainWindow else { return false }
                return FocusCycleKeyMonitor.intercept(
                    in: window,
                    keyCode: keyCode,
                    flags: flags,
                    windowState: windowState,
                    focusMode: FocusMode(
                        fullKeyboardAccess: FocusCycleKeyMonitor.readFullKeyboardAccess(),
                        keyboardNavigation: NSApp.isFullKeyboardAccessEnabled,
                        hasRebirthButton: hasRebirthButton()
                    ),
                    setAppFocus: setAppFocus,
                    focusState: focusState,
                    hasComposer: hasComposer,
                    hasComposerEditor: hasComposerEditor,
                    hasSidebar: hasSidebar,
                    hasSubagentTree: hasSubagentTree,
                    hasQuickReply: hasQuickReply,
                    activateVoiceButton: activateVoiceButton,
                    voiceInputState: voiceInputState,
                    cancelVoiceRecordingIfActive: cancelVoiceRecordingIfActive,
                    exitSideQuestionIfActive: exitSideQuestionIfActive,
                    canActivateVoiceClipAction: canActivateVoiceClipAction,
                    activateVoiceClipAction: activateVoiceClipAction,
                    activateBotLink: activateBotLink
                )
            }
            return swallow ? nil : event
        }
        tokens.eventMonitor = monitor

        // Any pointer click in the main window (text selection, clicking the
        // background, or clicking another control) clears keyboard trace focus
        // without swallowing the click, so Space/Return are never hijacked
        // after genuine focus loss (issue #242).
        tokens.mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            MainActor.assumeIsolated {
                if !shortcutGate.rebirthDialog.blocksMainWindow,
                   event.window === NSApp.mainWindow {
                    focusState.clearVoiceClipActionFocus()
                    focusState.clearVoiceClipDisclosureFocus()
                    if focusState.activeTraceFocus != nil {
                        focusState.clearActivityTraceFocus()
                    }
                    if focusState.activeBotLinkFocus != nil {
                        focusState.clearBotLinkFocus()
                    }
                    if focusState.isVoiceButtonFocused || focusState.appFocus == .voiceButton {
                        focusState.clearVoiceButtonFocus()
                    }
                }
            }
            return event
        }

        // Resigning key window (app backgrounded or another window focused)
        // clears keyboard trace focus cleanly (issue #242).
        tokens.resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { notification in
            let resignedWindow = notification.object as? NSWindow
            MainActor.assumeIsolated {
                if resignedWindow === NSApp.mainWindow || resignedWindow == nil {
                    focusState.clearActivityTraceFocus()
                    focusState.clearVoiceClipActionFocus()
                    focusState.clearVoiceClipDisclosureFocus()
                    focusState.clearBotLinkFocus()
                }
            }
        }
    }

    func stop() {
        if let eventMonitor = tokens.eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            tokens.eventMonitor = nil
        }
        if let mouseMonitor = tokens.mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            tokens.mouseMonitor = nil
        }
        if let observer = tokens.resignKeyObserver {
            NotificationCenter.default.removeObserver(observer)
            tokens.resignKeyObserver = nil
        }
    }

    deinit {
        // Safe from any thread once the monitor is no longer needed; matches
        // the CommandKeyMonitor pattern.
        if let eventMonitor = tokens.eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
        if let mouseMonitor = tokens.mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
        }
        if let observer = tokens.resignKeyObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}
