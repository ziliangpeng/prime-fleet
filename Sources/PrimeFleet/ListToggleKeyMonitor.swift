import AppKit
import FleetCore

/// Intercepts the sidebar list-switching keys anywhere in the app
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

    init(
        rebirthDialog: RebirthDialog,
        toggle: @escaping () -> Void,
        reverseToggle: @escaping () -> Void
    ) {
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard MainActor.assumeIsolated({ !rebirthDialog.blocksMainWindow }) else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let characters = event.charactersIgnoringModifiers
            let controlPressed = flags.contains(.control)
            let optionPressed = flags.contains(.option)
            let commandPressed = flags.contains(.command)
            let shiftPressed = flags.contains(.shift)
            let isToggle = SidebarToggleKeyLogic.shouldToggle(
                charactersIgnoringModifiers: characters,
                controlPressed: controlPressed,
                optionPressed: optionPressed,
                commandPressed: commandPressed,
                shiftPressed: shiftPressed
            )
            if isToggle {
                MainActor.assumeIsolated { toggle() }
                // Swallow the event so AppKit never turns it into a tab or a
                // key-view focus move.
                return nil
            }
            let isReverseToggle = SidebarToggleKeyLogic.shouldReverseCycle(
                charactersIgnoringModifiers: characters,
                controlPressed: controlPressed,
                optionPressed: optionPressed,
                commandPressed: commandPressed,
                shiftPressed: shiftPressed
            )
            if isReverseToggle {
                MainActor.assumeIsolated { reverseToggle() }
                // Swallow the event so AppKit's lenient menu matching never
                // fires the Cmd+E "Switch List" item for it.
                return nil
            }
            return event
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
