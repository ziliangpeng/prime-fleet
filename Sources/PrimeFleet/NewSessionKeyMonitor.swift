import AppKit
import FleetCore

/// Intercepts the New Session shortcuts anywhere in the app (issue #49, requirements/ui/keyboard.md)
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

    init(
        rebirthDialog: RebirthDialog,
        quickCreate: @escaping () -> Void,
        presentOptions: @escaping () -> Void,
        isOptionsSheetPresented: @escaping () -> Bool
    ) {
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard MainActor.assumeIsolated({ !rebirthDialog.blocksMainWindow }) else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let commandPressed = flags.contains(.command)
            // Single owner of the New Session keys: every N+Command event is
            // claimed and swallowed here, so no menu item can fire for it.
            guard NewSessionKeyLogic.shouldSwallow(
                keyCode: event.keyCode,
                commandPressed: commandPressed,
                charactersIgnoringModifiers: event.charactersIgnoringModifiers
            ) else { return event }
            let action = NewSessionKeyLogic.action(
                charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                commandPressed: commandPressed,
                shiftPressed: flags.contains(.shift),
                optionPressed: flags.contains(.option),
                controlPressed: flags.contains(.control),
                isRepeat: event.isARepeat
            )
            // While the options sheet is up, neither shortcut does anything
            // (no quick create behind a modal sheet); the event is still
            // swallowed so the lenient menu matching cannot fire either.
            if MainActor.assumeIsolated({ isOptionsSheetPresented() }) {
                return nil
            }
            switch action {
            case .quickCreate:
                MainActor.assumeIsolated { quickCreate() }
            case .presentOptions:
                MainActor.assumeIsolated { presentOptions() }
            case .none:
                // An extra modifier or a key repeat: swallowed, nothing
                // happens (the menu must not fire either).
                break
            }
            return nil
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
