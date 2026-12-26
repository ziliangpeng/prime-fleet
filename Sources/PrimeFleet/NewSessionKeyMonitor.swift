import AppKit
import FleetCore

/// Intercepts the main-window New Session shortcuts (issue #49, requirements/ui/keyboard.md)
/// and is their single owner: every N-key event with Command held is
/// swallowed here — Cmd+N and Cmd+Shift+N perform their action, every other
/// combination (Cmd+Option+N, Cmd+Ctrl+N, key repeats, ...) does nothing —
/// so AppKit's menu key-equivalent matching, which ignores Option and is
/// lenient about extra modifiers, can never fire a menu item for them. A
/// local `NSEvent` monitor for `.keyDown` sees each key event before
/// `sendEvent` dispatches it. Same pattern as `ListToggleKeyMonitor`.
@MainActor
final class NewSessionKeyMonitor {
    private let tokens = MonitorTokens()

    private final class MonitorTokens: @unchecked Sendable {
        var eventMonitor: Any?
    }

    static func intercept(
        keyCode: UInt16,
        characters: String?,
        flags: NSEvent.ModifierFlags,
        isRepeat: Bool,
        windowState: MainWindowShortcutState,
        isQuickSearchOpen: () -> Bool,
        quickCreate: () -> Void,
        presentOptions: () -> Void
    ) -> Bool {
        guard windowState.allowsShortcuts else { return false }
        let commandPressed = flags.contains(.command)
        // Single owner: every N+Command event in the main window is
        // swallowed, so no menu item can fire for it.
        guard NewSessionKeyLogic.shouldSwallow(
            keyCode: keyCode,
            commandPressed: commandPressed,
            charactersIgnoringModifiers: characters
        ) else { return false }
        guard !isQuickSearchOpen() else { return true }
        switch NewSessionKeyLogic.action(
            charactersIgnoringModifiers: characters,
            commandPressed: commandPressed,
            shiftPressed: flags.contains(.shift),
            optionPressed: flags.contains(.option),
            controlPressed: flags.contains(.control),
            isRepeat: isRepeat
        ) {
        case .quickCreate:
            quickCreate()
        case .presentOptions:
            presentOptions()
        case .none:
            break
        }
        return true
    }

    init(
        shortcutGate: MainWindowShortcutGate,
        quickCreate: @escaping () -> Void,
        presentOptions: @escaping () -> Void,
        isQuickSearchOpen: @escaping () -> Bool
    ) {
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let keyCode = event.keyCode
            let characters = event.charactersIgnoringModifiers
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isRepeat = event.isARepeat
            let swallow = MainActor.assumeIsolated {
                Self.intercept(
                    keyCode: keyCode, characters: characters, flags: flags, isRepeat: isRepeat,
                    windowState: shortcutGate.state, isQuickSearchOpen: isQuickSearchOpen,
                    quickCreate: quickCreate, presentOptions: presentOptions
                )
            }
            return swallow ? nil : event
        }
        tokens.eventMonitor = monitor
    }

    func stop() {
        if let eventMonitor = tokens.eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            tokens.eventMonitor = nil
        }
    }

    deinit {
        // Safe from any thread once the monitor is no longer needed; matches
        // the ListToggleKeyMonitor pattern.
        if let eventMonitor = tokens.eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
    }
}
