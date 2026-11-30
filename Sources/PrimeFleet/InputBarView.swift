import AppKit
import FleetCore
import SwiftUI

/// Bottom input bar for the conversation pane (requirements/product.md P6):
/// - Multi-line composer: Return sends, Shift+Return inserts a newline, Return
///   while an input method (e.g. Chinese IME) is composing never sends.
/// - Send mode toggle: Follow-up (default) or Steer, persisted in `state.json`.
/// - Shows `waking…` while waking an offline row (bot or session) and a red
///   error line on failure.
struct InputBarView: View {
    let viewModel: FleetViewModel
    let entry: SidebarEntry

    @State private var editorHeight: CGFloat = ComposerTextEditor.minHeight
    @State private var isComposing: Bool = false

    private var draftBinding: Binding<String> {
        Binding(
            get: { viewModel.draft(for: entry.key) },
            set: { viewModel.setDraft($0, for: entry.key) }
        )
    }

    private var sendModeBinding: Binding<SendMode> {
        Binding(
            get: { viewModel.sendMode },
            set: { viewModel.setSendMode($0) }
        )
    }

    private var isWaking: Bool {
        viewModel.isWaking(entry.key)
    }

    private var isSending: Bool {
        viewModel.isSending(entry.key)
    }

    private var sendError: String? {
        viewModel.sendError(for: entry.key)
    }

    private var canSend: Bool {
        !isWaking
            && !isSending
            && !viewModel.draft(for: entry.key).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = sendError {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption)
                    Text(error)
                        .font(.caption)
                        .textSelection(.enabled)
                    Spacer(minLength: 8)
                    Button {
                        viewModel.clearSendError(for: entry.key)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss error")
                }
                .foregroundStyle(.red)
            }

            if isWaking {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("waking…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            ZStack(alignment: .topLeading) {
                if viewModel.draft(for: entry.key).isEmpty && !isComposing {
                    Text(placeholderText)
                        .font(.body)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                }

                ComposerTextEditor(
                    text: draftBinding,
                    dynamicHeight: $editorHeight,
                    isComposing: $isComposing,
                    isDisabled: isWaking || isSending,
                    focusToken: viewModel.inputFocusRequestID,
                    onSubmit: submit
                )
                .frame(height: editorHeight)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.primary.opacity(0.14), lineWidth: 1)
            )

            HStack(spacing: 10) {
                Picker("Send mode", selection: sendModeBinding) {
                    Text("Follow-up").tag(SendMode.followUp)
                    Text("Steer").tag(SendMode.steer)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(maxWidth: 180)
                .help(
                    viewModel.sendMode == .followUp
                        ? "Follow-up: queues behind the running turn when it is busy"
                        : "Steer: delivers into the running turn when it is busy"
                )

                Text("Return to send · Shift+Return for newline")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Button(action: submit) {
                    Label(isWaking ? "Waking…" : "Send", systemImage: "arrow.up.circle.fill")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canSend)
            }

            StatusLineView(status: entry.status, isOnline: entry.isOnline)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var placeholderText: String {
        let noun = entry.kind.rowNoun.lowercased()
        if entry.isOnline {
            return "Message \(entry.displayName)…"
        }
        return "Message \(entry.displayName) (wakes offline \(noun))…"
    }

    private func submit() {
        guard canSend else { return }
        let targetKey = entry.key
        Task {
            await viewModel.sendMessage(for: targetKey)
        }
    }
}

/// The read-only status line under the input bar (issue #32, product.md P5):
/// model, thinking level, current activity detail, running subagents, cron,
/// queued messages and usage of the selected entry, from the daemon `list`
/// row the roster refresh already fetched. Hidden when there is nothing to
/// show; offline entries show only what is known (the model).
struct StatusLineView: View {
    let status: SessionStatus?
    let isOnline: Bool

    var body: some View {
        if let status {
            let line = StatusLineFormat.line(status, isOnline: isOnline)
            if !line.isEmpty {
                Text(line)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(line)
            }
        }
    }
}

/// Custom `NSTextView` capturing marked-text and modifier state at `keyDown`
/// before AppKit's input manager runs, so Return during IME composition never
/// triggers send (even for third-party IMEs that emit `insertNewline:` on commit).
final class ComposerTextView: NSTextView {
    private(set) var hadMarkedTextOnKeyDown = false
    private(set) var lastKeyEventModifiers: NSEvent.ModifierFlags = []

    override func keyDown(with event: NSEvent) {
        hadMarkedTextOnKeyDown = hasMarkedText()
        lastKeyEventModifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        super.keyDown(with: event)
    }
}

/// AppKit-backed multi-line text input with IME-safe Return/Shift+Return handling
/// and smooth dynamic height up to ~6 lines. `focusToken` focuses the editor
/// whenever it changes (the New Session flow asks for input focus, issue #27).
struct ComposerTextEditor: NSViewRepresentable {
    static let minHeight: CGFloat = 34
    static let maxHeight: CGFloat = 132

    @Binding var text: String
    @Binding var dynamicHeight: CGFloat
    @Binding var isComposing: Bool
    var isDisabled: Bool
    var focusToken: UInt64
    var onSubmit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true

        let textView = ComposerTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.drawsBackground = false
        textView.font = NSFont.preferredFont(forTextStyle: .body)
        textView.textColor = NSColor.labelColor
        textView.insertionPointColor = NSColor.labelColor
        textView.textContainerInset = NSSize(width: 6, height: 7)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: 0,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.string = text
        textView.isEditable = !isDisabled

        scrollView.documentView = textView
        context.coordinator.textView = textView
        DispatchQueue.main.async {
            context.coordinator.recalculateHeight()
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }

        let shouldBeEditable = !isDisabled
        if textView.isEditable != shouldBeEditable {
            textView.isEditable = shouldBeEditable
        }

        if context.coordinator.lastFocusToken != focusToken {
            let token = focusToken
            DispatchQueue.main.async {
                guard context.coordinator.lastFocusToken != token else { return }
                context.coordinator.lastFocusToken = token
                if let window = textView.window {
                    window.makeFirstResponder(textView)
                }
            }
        }

        // Never overwrite while an input method has active marked text.
        if !textView.hasMarkedText(), textView.string != text {
            context.coordinator.isProgrammaticUpdate = true
            textView.string = text
            textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            context.coordinator.isProgrammaticUpdate = false
            DispatchQueue.main.async {
                context.coordinator.recalculateHeight()
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextEditor
        weak var textView: ComposerTextView?
        var isProgrammaticUpdate = false
        var lastFocusToken: UInt64 = 0

        init(parent: ComposerTextEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard !isProgrammaticUpdate, let textView else { return }
            let marked = textView.hasMarkedText()
            if parent.isComposing != marked {
                parent.isComposing = marked
            }
            if !marked {
                parent.text = textView.string
            }
            recalculateHeight()
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.insertNewline(_:)) else {
                return false
            }

            let composerView = textView as? ComposerTextView
            let modifiers = composerView?.lastKeyEventModifiers
                ?? NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask)
                ?? []
            let action = ComposerKeyLogic.actionForReturn(
                hasMarkedText: textView.hasMarkedText(),
                hadMarkedTextOnKeyDown: composerView?.hadMarkedTextOnKeyDown ?? false,
                shiftPressed: modifiers.contains(.shift),
                otherModifiersPressed: !modifiers.intersection([.option, .control, .command]).isEmpty
            )

            switch action {
            case .send:
                // Sync the final committed string before submitting.
                if parent.text != textView.string {
                    parent.text = textView.string
                }
                parent.onSubmit()
                return true
            case .insertNewline:
                return false
            case .ignoreForIME:
                return !textView.hasMarkedText()
            }
        }

        func recalculateHeight() {
            guard let textView,
                let layoutManager = textView.layoutManager,
                let textContainer = textView.textContainer
            else { return }
            layoutManager.ensureLayout(for: textContainer)
            let usedRect = layoutManager.usedRect(for: textContainer)
            let insetHeight = textView.textContainerInset.height * 2
            let target = min(
                max(ceil(usedRect.height + insetHeight), ComposerTextEditor.minHeight),
                ComposerTextEditor.maxHeight
            )
            if abs(parent.dynamicHeight - target) > 0.5 {
                parent.dynamicHeight = target
            }
        }
    }
}
