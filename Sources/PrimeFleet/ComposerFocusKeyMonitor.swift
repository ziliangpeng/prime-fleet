import AppKit
import FleetCore

/// Intercepts Cmd+K in the main window and focuses the chat composer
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

    static func intercept(
        characters: String?,
        flags: NSEvent.ModifierFlags,
        windowState: MainWindowShortcutState,
        focusComposer: () -> Void
    ) -> Bool {
        guard windowState.allowsShortcuts,
              characters == "k", flags.contains(.command),
              flags.intersection([.shift, .option, .control]).isEmpty
        else { return false }
        focusComposer()
        // Do not dispatch to a menu key equivalent or text binding as well.
        return true
    }

    init(shortcutGate: MainWindowShortcutGate, focusComposer: @escaping () -> Void) {
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let characters = event.charactersIgnoringModifiers
            let swallow = MainActor.assumeIsolated {
                Self.intercept(
                    characters: characters, flags: flags, windowState: shortcutGate.state,
                    focusComposer: focusComposer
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
