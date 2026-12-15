import AppKit
import SwiftUI

/// Single-line `NSTextField` subclass that notifies its coordinator the moment
/// AppKit attaches it to a window so quick search can claim first responder
/// without relying on SwiftUI's `@FocusState` reconciliation.
final class QuickSearchQueryTextField: NSTextField {
    var onMoveToWindow: ((QuickSearchQueryTextField) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            onMoveToWindow?(self)
        }
    }
}

/// AppKit-backed single-line search input for `QuickSearchOverlayView`
/// (`requirements/ui/sidebar/quick-search.md`).
///
/// Using `NSTextField` directly with `window.makeFirstResponder(_:)` avoids a
/// SwiftUI macOS `@FocusState` race where clearing `MainWindowView.appFocus`
/// (`appFocus = nil`) in the same update transaction as opening the overlay
/// clobbers a child `.onAppear { isQueryFocused = true }` and leaves
/// `window.firstResponder` on `NSWindow`.
struct QuickSearchTextField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var textColor: NSColor
    var accessibilityLabel: String
    var isActive: Bool
    var focusRequestID: UInt64

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> QuickSearchQueryTextField {
        let field = QuickSearchQueryTextField()
        field.placeholderString = placeholder
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.textColor = textColor
        field.isEditable = true
        field.isSelectable = true
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        if let cell = field.cell as? NSTextFieldCell {
            cell.isScrollable = true
            cell.wraps = false
        }
        field.setAccessibilityLabel(accessibilityLabel)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.required, for: .vertical)
        field.delegate = context.coordinator
        field.stringValue = text
        field.onMoveToWindow = { [weak coordinator = context.coordinator] movedField in
            coordinator?.focusOnAttach(movedField)
        }
        return field
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: QuickSearchQueryTextField,
        context: Context
    ) -> CGSize? {
        let fitting = nsView.fittingSize
        return CGSize(
            width: proposal.width ?? fitting.width,
            height: fitting.height
        )
    }

    func updateNSView(_ field: QuickSearchQueryTextField, context: Context) {
        context.coordinator.parent = self

        if field.placeholderString != placeholder {
            field.placeholderString = placeholder
        }
        field.textColor = textColor
        field.setAccessibilityLabel(accessibilityLabel)

        // Never overwrite active IME composition (marked text).
        let editor = field.currentEditor() as? NSTextView
        let hasMarkedText = editor?.hasMarkedText() ?? false
        if !hasMarkedText, field.stringValue != text {
            field.stringValue = text
        }

        if isActive, context.coordinator.lastRequestedFocusID != focusRequestID {
            context.coordinator.lastRequestedFocusID = focusRequestID
            context.coordinator.scheduleFocus(for: field, requestID: focusRequestID)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: QuickSearchTextField
        var lastRequestedFocusID: UInt64 = 0

        init(_ parent: QuickSearchTextField) {
            self.parent = parent
        }

        func focusOnAttach(_ field: QuickSearchQueryTextField) {
            guard parent.isActive else { return }
            applyFocus(to: field)
        }

        func scheduleFocus(for field: QuickSearchQueryTextField, requestID: UInt64) {
            applyFocus(to: field)
            // Re-assert on the next main-queue turn so a same-transaction
            // parent `@FocusState = nil` clear cannot leave `firstResponder`
            // on `NSWindow`.
            DispatchQueue.main.async { [weak self, weak field] in
                guard let self, let field,
                      self.parent.isActive,
                      self.lastRequestedFocusID == requestID
                else { return }
                self.applyFocus(to: field)
            }
        }

        private func applyFocus(to field: NSTextField) {
            guard parent.isActive,
                  let window = field.window,
                  field.superview != nil,
                  window.attachedSheet == nil,
                  NSApp.modalWindow == nil
            else { return }

            let isAlreadyFocused: Bool = {
                if window.firstResponder === field { return true }
                if let editor = window.firstResponder as? NSTextView,
                   editor.isFieldEditor,
                   (editor.delegate as? NSTextField) === field
                {
                    return true
                }
                return false
            }()

            if !isAlreadyFocused {
                window.makeFirstResponder(field)
            }
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }
    }
}
