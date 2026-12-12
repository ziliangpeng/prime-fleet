import AppKit
import FleetCore

/// Intercepts plain Control-Tab anywhere in the app and toggles the sidebar
/// between Bots and Sessions (requirements/ui/keyboard.md, issue #24).
///
/// A local `NSEvent` monitor for `.keyDown` sees each key event before
/// `sendEvent` dispatches it, so this works even while the composer
/// `NSTextView` has focus: the tab neither reaches the text view (no tab is
/// inserted) nor triggers AppKit's next-key-view focus move. That focus move
/// is exactly why a menu key equivalent alone is not reliable for Ctrl+Tab.
@MainActor
final class ListToggleKeyMonitor {
    private let tokens = MonitorTokens()

    private final class MonitorTokens: @unchecked Sendable {
        var eventMonitor: Any?
    }

    init(toggle: @escaping () -> Void) {
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isToggle = SidebarToggleKeyLogic.shouldToggle(
                charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                controlPressed: flags.contains(.control),
                optionPressed: flags.contains(.option),
                commandPressed: flags.contains(.command),
                shiftPressed: flags.contains(.shift)
            )
            if isToggle {
                MainActor.assumeIsolated { toggle() }
                // Swallow the event so AppKit never turns it into a tab or a
                // key-view focus move.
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
