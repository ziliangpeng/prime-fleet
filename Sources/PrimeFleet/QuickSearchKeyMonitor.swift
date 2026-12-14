import AppKit
import FleetCore

/// Local key-down monitor for the cross-tab bot/session quick-search overlay
/// (`requirements/ui/keyboard.md`, `requirements/ui/sidebar/quick-search.md`).
///
/// - When closed: opens quick search on bare `F` (only when keyboard focus is
///   not inside an editable text control) or exact `Cmd+F` anywhere in the
///   main window, never while a modal sheet or dialog is presented.
/// - When open: routes `Up` / `Down`, `Return`, and `Escape` to the overlay
///   (respecting active IME composition) and keeps `Tab` inside the overlay.
@MainActor
final class QuickSearchKeyMonitor {
    private let tokens = MonitorTokens()

    private final class MonitorTokens: @unchecked Sendable {
        var eventMonitor: Any?
    }

    static func isEditableTextResponder(_ responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        // ComposerTextView temporarily toggles `isEditable = false` during
        // `isWaking || isSending` (`ComposerTextEditor.swift`); bare `F` must
        // still never hijack a focused composer.
        if responder is ComposerTextView {
            return true
        }
        if let textView = responder as? NSTextView {
            return textView.isEditable
                || (textView.isFieldEditor && (textView.delegate as? NSTextField)?.isEditable == true)
        }
        if let text = responder as? NSText {
            return text.isEditable
        }
        if let textField = responder as? NSTextField {
            return textField.isEditable
        }
        return false
    }

    init(
        focusState: WindowFocusState,
        isModalPresented: @escaping () -> Bool,
        open: @escaping () -> Void,
        moveSelection: @escaping (Int) -> Void,
        confirmSelection: @escaping () -> Void,
        dismiss: @escaping () -> Void
    ) {
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let keyCode = Int(event.keyCode)
            let characters = event.charactersIgnoringModifiers
            let isRepeat = event.isARepeat
            // Intersect only the four choice modifiers so Caps Lock and
            // arrow-key `.numericPad`/`.function` bits do not break matches.
            let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
            let commandPressed = flags.contains(.command)
            let shiftPressed = flags.contains(.shift)
            let optionPressed = flags.contains(.option)
            let controlPressed = flags.contains(.control)

            let swallow = MainActor.assumeIsolated { () -> Bool in
                guard let window = NSApp.keyWindow,
                      window === NSApp.mainWindow,
                      window.attachedSheet == nil,
                      NSApp.modalWindow == nil,
                      !isModalPresented()
                else { return false }

                if focusState.isQuickSearchOpen {
                    let hasMarkedText = (window.firstResponder as? NSTextView)?.hasMarkedText() ?? false
                    guard let action = QuickSearchKeyLogic.overlayAction(
                        keyCode: keyCode,
                        charactersIgnoringModifiers: characters,
                        commandPressed: commandPressed,
                        shiftPressed: shiftPressed,
                        optionPressed: optionPressed,
                        controlPressed: controlPressed,
                        hasMarkedText: hasMarkedText
                    ) else { return false }

                    switch action {
                    case .moveUp:
                        moveSelection(-1)
                    case .moveDown:
                        moveSelection(1)
                    case .confirm:
                        confirmSelection()
                    case .dismiss:
                        dismiss()
                    case .consumeNoOp:
                        break
                    }
                    return true
                }

                let isEditable = Self.isEditableTextResponder(window.firstResponder)
                let shouldOpen = QuickSearchKeyLogic.shouldOpen(
                    charactersIgnoringModifiers: characters,
                    commandPressed: commandPressed,
                    shiftPressed: shiftPressed,
                    optionPressed: optionPressed,
                    controlPressed: controlPressed,
                    isRepeat: isRepeat,
                    isEditableTextFocused: isEditable,
                    isModalPresented: false,
                    isAlreadyOpen: false
                )
                guard shouldOpen else { return false }
                open()
                return true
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
        if let eventMonitor = tokens.eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
    }
}
