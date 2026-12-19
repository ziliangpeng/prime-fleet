import AppKit
import FleetCore

/// Intercepts Cmd+K anywhere in the app and focuses the chat composer
/// (requirements/ui/keyboard.md, issue #94). With an empty draft it also inserts `/` so
/// the slash popover opens right away; an existing draft is kept as-is.
///
/// A local `NSEvent` monitor for `.keyDown` sees each key event before
/// `sendEvent` dispatches it, so the shortcut works no matter which view has
/// focus (the sidebar included), and the exact modifier match keeps
/// Cmd+Shift+K / Cmd+Option+K from firing it.
@MainActor
final class ComposerFocusKeyMonitor {
    private let tokens = MonitorTokens()

    private final class MonitorTokens: @unchecked Sendable {
        var eventMonitor: Any?
    }

    init(rebirthDialog: RebirthDialog, focusComposer: @escaping () -> Void) {
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard MainActor.assumeIsolated({ !rebirthDialog.blocksMainWindow }) else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isCmdK = event.charactersIgnoringModifiers == "k"
                && flags.contains(.command)
                && !flags.contains(.shift)
                && !flags.contains(.option)
                && !flags.contains(.control)
            if isCmdK {
                MainActor.assumeIsolated { focusComposer() }
                // Swallow the event so nothing else (a menu key equivalent,
                // a text binding) sees it.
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
