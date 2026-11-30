import AppKit
import Observation

/// Tracks whether the Command modifier is currently held, so the sidebar can
/// show each row's Cmd+1…9 shortcut number while the key is down (product.md P4).
///
/// Uses a local `NSEvent` monitor for `.flagsChanged` (fires as modifiers are
/// pressed and released) and clears the flag when the app resigns active, so
/// badges never stay stuck when Command is released outside Prime Fleet.
@MainActor
@Observable
final class CommandKeyMonitor {
    /// True while the Command key is held and the app is active.
    private(set) var isCommandHeld = false

    /// Box holding the install tokens so `deinit` (nonisolated) can read them;
    /// only touched from the main actor while the monitor is running.
    @ObservationIgnored private let tokens = MonitorTokens()

    private final class MonitorTokens: @unchecked Sendable {
        var eventMonitor: Any?
        var resignObserver: (any NSObjectProtocol)?
    }

    init() {
        start()
    }

    func start() {
        guard tokens.eventMonitor == nil, tokens.resignObserver == nil else { return }
        tokens.eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated {
                self?.setCommandHeld(event.modifierFlags.contains(.command))
            }
            return event
        }
        tokens.resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.setCommandHeld(false)
            }
        }
    }

    func stop() {
        if let eventMonitor = tokens.eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            tokens.eventMonitor = nil
        }
        if let resignObserver = tokens.resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            tokens.resignObserver = nil
        }
        setCommandHeld(false)
    }

    private func setCommandHeld(_ held: Bool) {
        isCommandHeld = held
    }

    deinit {
        // The Sendable token box is readable from this nonisolated deinit; removal
        // is safe from any thread once the monitor is no longer needed.
        if let eventMonitor = tokens.eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
        if let resignObserver = tokens.resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
        }
    }
}
