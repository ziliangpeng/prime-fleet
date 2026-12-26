import AppKit
import FleetCore

/// Intercepts the sidebar list-switching keys in the main window
/// (requirements/ui/keyboard.md, issue #24, #272): plain Control-Tab cycles
/// the tabs forward, exact Cmd+Shift+E cycles them in reverse.
///
/// A local `NSEvent` monitor for `.keyDown` sees each key event before
/// `sendEvent` dispatches it, so this works even while the composer
/// `NSTextView` has focus: the tab neither reaches the text view (no tab is
/// inserted) nor triggers AppKit's next-key-view focus move. That focus move
/// is exactly why a menu key equivalent alone is not reliable for Ctrl+Tab.
/// The monitor also claims Cmd+Shift+E ahead of AppKit's lenient menu
/// key-equivalent matching, which would otherwise fire the Cmd+E
/// "Switch List" menu item for it (same single-owner pattern as
/// NewSessionKeyMonitor, #62).
@MainActor
final class ListToggleKeyMonitor {
    private let tokens = MonitorTokens()

    private final class MonitorTokens: @unchecked Sendable {
        var eventMonitor: Any?
    }

    /// Returns true when AppKit must not dispatch the event again.
    static func intercept(
        characters: String?,
        flags: NSEvent.ModifierFlags,
        windowState: MainWindowShortcutState,
        toggle: () -> Void,
        reverseToggle: () -> Void
    ) -> Bool {
        guard windowState.allowsShortcuts else { return false }
        let controlPressed = flags.contains(.control)
        let optionPressed = flags.contains(.option)
        let commandPressed = flags.contains(.command)
        let shiftPressed = flags.contains(.shift)
        if SidebarToggleKeyLogic.shouldToggle(
            charactersIgnoringModifiers: characters,
            controlPressed: controlPressed,
            optionPressed: optionPressed,
            commandPressed: commandPressed,
            shiftPressed: shiftPressed
        ) {
            toggle()
            // Avoid inserting a tab or moving keyboard focus.
            return true
        }
        if SidebarToggleKeyLogic.shouldReverseCycle(
            charactersIgnoringModifiers: characters,
            controlPressed: controlPressed,
            optionPressed: optionPressed,
            commandPressed: commandPressed,
            shiftPressed: shiftPressed
        ) {
            reverseToggle()
            // Avoid AppKit's lenient match with the Cmd+E menu shortcut.
            return true
        }
        return false
    }

    init(
        shortcutGate: MainWindowShortcutGate,
        toggle: @escaping () -> Void,
        reverseToggle: @escaping () -> Void
    ) {
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let characters = event.charactersIgnoringModifiers
            let swallow = MainActor.assumeIsolated {
                Self.intercept(
                    characters: characters, flags: flags, windowState: shortcutGate.state,
                    toggle: toggle, reverseToggle: reverseToggle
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
        // the CommandKeyMonitor pattern.
        if let eventMonitor = tokens.eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
    }
}
