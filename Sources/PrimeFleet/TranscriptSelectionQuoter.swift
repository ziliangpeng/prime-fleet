import AppKit
import FleetCore
import SwiftUI

/// Reads the selection only from a transcript in the active window. SwiftUI's
/// selectable Text can use a non-editable NSTextField field editor; field
/// editors are safe only when neither the editor nor its field is editable.
@MainActor
struct TranscriptSelectionQuoter {
    static let scrollIdentifier = NSUserInterfaceItemIdentifier("prime-fleet-transcript")
    static let shortcut: KeyEquivalent = "'"
    static let shortcutHint = "⌘'"

    static func transcriptScrollView(containing view: NSView?) -> NSScrollView? {
        var ancestor = view
        while let candidate = ancestor {
            if let scrollView = candidate as? NSScrollView, scrollView.identifier == scrollIdentifier {
                return scrollView
            }
            ancestor = candidate.superview
        }
        return nil
    }

    static func passiveSelection(in window: NSWindow) -> String? {
        guard let responder = window.firstResponder as? NSView,
            !isEditable(responder), transcriptScrollView(containing: responder) != nil
        else { return nil }

        if let textView = responder as? NSTextView {
            let text = textView.string as NSString
            let selectedText = textView.selectedRanges.compactMap { value -> String? in
                let range = value.rangeValue
                guard range.location <= text.length, range.length > 0,
                    range.length <= text.length - range.location
                else { return nil }
                return text.substring(with: range)
            }.joined(separator: "\n")
            if !selectedText.isEmpty { return nonblank(selectedText) }
        }

        if let selectedText = nonblank(responder.accessibilitySelectedText()) {
            return selectedText
        }
        // AppKit's ObjC focused-element getter is not available on NSView in
        // Swift. Query the responder, not global accessibility or another app.
        let focusedGetter = NSSelectorFromString("accessibilityFocusedUIElement")
        if responder.responds(to: focusedGetter),
            let focused = responder.perform(focusedGetter)?.takeUnretainedValue() as? NSAccessibilityProtocol {
            return nonblank(focused.accessibilitySelectedText())
        }
        return nil
    }

    static func explicitSelection(in window: NSWindow) -> String? {
        if let selected = passiveSelection(in: window) { return selected }
        let copyAction = #selector(NSText.copy(_:))
        guard let responder = window.firstResponder as? NSView, !isEditable(responder),
            let target = NSApp.target(forAction: copyAction, to: nil, from: nil) as? NSView,
            target.window === window, !isEditable(target),
            transcriptScrollView(containing: target) != nil
        else { return nil }

        // Copy all types of every item, not just plain text. Abort if a
        // promised type cannot be materialized or the pasteboard changes while
        // reading it; restoring in either case would risk losing user data.
        let board = NSPasteboard.general
        let previousChange = board.changeCount
        var snapshot: [NSPasteboardItem] = []
        for item in board.pasteboardItems ?? [] {
            let savedItem = NSPasteboardItem()
            for type in item.types {
                guard let data = item.data(forType: type), savedItem.setData(data, forType: type) else {
                    return nil
                }
            }
            snapshot.append(savedItem)
        }
        guard board.changeCount == previousChange else { return nil }

        NSApp.sendAction(copyAction, to: target, from: nil)
        let copyChange = board.changeCount
        guard copyChange != previousChange else { return nil }
        let selected = nonblank(board.string(forType: .string))
        // Don't overwrite an intervening write from another app.
        guard board.changeCount == copyChange else { return nil }
        board.clearContents()
        if !snapshot.isEmpty { board.writeObjects(snapshot) }
        return selected
    }

    private static func isEditable(_ view: NSView) -> Bool {
        if let text = view as? NSTextView {
            return text is ComposerTextView || text.isEditable
                || (text.isFieldEditor && (text.delegate as? NSTextField)?.isEditable == true)
        }
        return (view as? NSTextField)?.isEditable == true
    }

    private static func nonblank(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }
}

struct TranscriptQuoteOverlay: View {
    let viewModel: FleetViewModel
    let rebirthDialog: RebirthDialog
    @State private var controller = TranscriptQuoteFloatingController()

    var body: some View {
        GeometryReader { geometry in
            if let pill = controller.pill {
                Button {
                    controller.dismiss()
                    // A click with old values never quotes (issue #331): the
                    // pill is valid only for the session and row epoch it
                    // captured.
                    guard !rebirthDialog.blocksMainWindow, !viewModel.isViewingSubagentChild,
                        pill.sessionID == (viewModel.conversation.activeSessionId ?? ""),
                        pill.epoch == viewModel.conversation.transcriptEpoch
                    else { return }
                    viewModel.quoteSelection(pill.text)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "quote.opening")
                            .accessibilityHidden(true)
                        Text("Quote")
                        Text(TranscriptSelectionQuoter.shortcutHint)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: controller.pillSize.width, height: controller.pillSize.height)
                    .background(.regularMaterial, in: Capsule())
                    .overlay { Capsule().strokeBorder(.secondary.opacity(0.25)) }
                    .shadow(color: .black.opacity(0.16), radius: 4, x: 0, y: 2)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Quote Selection (\(TranscriptSelectionQuoter.shortcutHint))")
                .position(controller.pillCenter(near: pill.point, in: geometry.size))
            }
        }
        .background {
            TranscriptQuoteMonitorAnchor(controller: controller, viewModel: viewModel, rebirthDialog: rebirthDialog)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onChange(of: viewModel.selectedEntry?.id) { _, _ in controller.dismiss() }
        .onChange(of: viewModel.isViewingSubagentChild) { _, _ in controller.dismiss() }
        // The pill dies with the session or row epoch it was captured under
        // (issue #331); a plain revision change only closes it when the
        // selection no longer reads the same.
        .onChange(of: viewModel.conversation.activeSessionId) { _, _ in controller.dismiss() }
        .onChange(of: viewModel.conversation.transcriptEpoch) { _, _ in controller.dismiss() }
        .onChange(of: viewModel.conversation.itemsRevision) { _, _ in
            controller.dismissIfSelectionNoLongerMatches()
        }
        .onDisappear { controller.stop() }
    }
}

/// Gives the event monitor a coordinate space matching the SwiftUI overlay.
private struct TranscriptQuoteMonitorAnchor: NSViewRepresentable {
    let controller: TranscriptQuoteFloatingController
    let viewModel: FleetViewModel
    let rebirthDialog: RebirthDialog

    func makeNSView(context: Context) -> AnchorView {
        let anchor = AnchorView()
        anchor.onWindowChange = { [weak controller, weak viewModel] view in
            controller?.start(
                at: view,
                rebirthDialog: rebirthDialog,
                canQuote: {
                    viewModel?.selectedEntry != nil && viewModel?.isViewingSubagentChild == false
                },
                quoteContext: {
                    (sessionID: viewModel?.conversation.activeSessionId ?? "",
                     epoch: viewModel?.conversation.transcriptEpoch ?? 0)
                }
            )
        }
        anchor.onDetach = { [weak controller] in controller?.stop() }
        return anchor
    }

    func updateNSView(_ nsView: AnchorView, context: Context) {}

    static func dismantleNSView(_ nsView: AnchorView, coordinator: ()) {
        nsView.onDetach?()
        nsView.onWindowChange = nil
        nsView.onDetach = nil
    }

    final class AnchorView: NSView {
        var onWindowChange: ((NSView) -> Void)?
        var onDetach: (() -> Void)?
        override var isFlipped: Bool { true }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(self)
        }
    }
}

@MainActor @Observable
private final class TranscriptQuoteFloatingController {
    struct Pill {
        let text: String
        let point: CGPoint
        /// Session and row-epoch the pill was captured under (issue #331):
        /// a click with old values never quotes.
        let sessionID: String
        let epoch: UInt64
    }

    private(set) var pill: Pill?
    let pillSize = CGSize(width: 102, height: 30)
    private weak var anchor: NSView?
    private var monitor: Any?
    private var selectionObserver: (any NSObjectProtocol)?
    private var windowObserver: (any NSObjectProtocol)?
    private var finishTask: Task<Void, Never>?
    private var selectionStart: CGPoint?
    private var isMultiClick = false
    private var canQuote: () -> Bool = { false }
    private var quoteContext: () -> (sessionID: String, epoch: UInt64) = { ("", 0) }

    func start(
        at anchor: NSView,
        rebirthDialog: RebirthDialog,
        canQuote: @escaping () -> Bool,
        quoteContext: @escaping () -> (sessionID: String, epoch: UInt64)
    ) {
        stop()
        guard let window = anchor.window else { return }
        self.anchor = anchor
        self.canQuote = canQuote
        self.quoteContext = quoteContext
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .scrollWheel, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated {
                if !rebirthDialog.blocksMainWindow { self?.handle(event) }
            }
            return event
        }
        selectionObserver = NotificationCenter.default.addObserver(
            forName: NSTextView.didChangeSelectionNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let text = note.object as? NSTextView else { return }
            MainActor.assumeIsolated { self?.selectionChanged(in: text) }
        }
        windowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }
    }

    func stop() {
        dismiss()
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let selectionObserver { NotificationCenter.default.removeObserver(selectionObserver) }
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        monitor = nil
        selectionObserver = nil
        windowObserver = nil
        anchor = nil
    }

    func dismiss() {
        finishTask?.cancel()
        finishTask = nil
        selectionStart = nil
        pill = nil
    }

    func pillCenter(near point: CGPoint, in bounds: CGSize) -> CGPoint {
        let inset: CGFloat = 8
        let x = pillSize.width / 2 + inset
        let y = pillSize.height / 2 + inset
        let preferredY = point.y + y <= bounds.height - y ? point.y + y : point.y - y
        return CGPoint(
            x: min(max(point.x, x), bounds.width - x),
            y: min(max(preferredY, y), bounds.height - y)
        )
    }

    private func handle(_ event: NSEvent) {
        guard let anchor, let window = anchor.window, event.window === window else { return }
        let point = anchor.convert(event.locationInWindow, from: nil)
        switch event.type {
        case .leftMouseDown:
            if let pill {
                let center = pillCenter(near: pill.point, in: anchor.bounds.size)
                let frame = CGRect(x: center.x - pillSize.width / 2, y: center.y - pillSize.height / 2,
                                   width: pillSize.width, height: pillSize.height)
                if frame.contains(point) { return }
            }
            dismiss()
            if canQuote(), let content = window.contentView {
                // hitTest expects coordinates in the receiver's superview.
                let hit = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil)
                    ?? event.locationInWindow)
                if TranscriptSelectionQuoter.transcriptScrollView(containing: hit) != nil {
                    selectionStart = point
                    isMultiClick = event.clickCount > 1
                }
            }
        case .leftMouseUp:
            finishSelection(at: point)
        case .scrollWheel:
            dismiss()
        case .keyDown:
            dismiss()
        default:
            break
        }
    }

    private func selectionChanged(in text: NSTextView) {
        guard let anchor, let window = anchor.window, text.window === window else { return }
        if let pill, TranscriptSelectionQuoter.passiveSelection(in: window) != pill.text { dismiss() }
        // NSTextView can consume mouse-up in its tracking loop, bypassing
        // the local monitor. AppKit still posts the final selection change
        // on that mouse-up, distinct from changes earlier in the drag.
        guard selectionStart != nil, let event = NSApp.currentEvent,
            event.type == .leftMouseUp, event.window === window,
            TranscriptSelectionQuoter.transcriptScrollView(containing: text) != nil
        else { return }
        finishSelection(at: anchor.convert(event.locationInWindow, from: nil))
    }

    private func finishSelection(at point: CGPoint) {
        guard let start = selectionStart else { return }
        selectionStart = nil
        // A plain click can leave a stale first responder in the transcript.
        // Don't reopen its pill unless this gesture selected text.
        guard isMultiClick || hypot(point.x - start.x, point.y - start.y) >= 3 else { return }
        finishTask = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
            finishTask = nil
            guard canQuote(), let anchor, let window = anchor.window, window.isKeyWindow,
                let text = TranscriptSelectionQuoter.passiveSelection(in: window)
            else { return }
            let context = quoteContext()
            pill = Pill(text: text, point: point, sessionID: context.sessionID, epoch: context.epoch)
        }
    }

    /// Decision 12 (issue #331): after a re-projection, keep the pill only
    /// while the selection still reads the captured text; the pill holds its
    /// own captured text and a rebuilt text view is never the source.
    func dismissIfSelectionNoLongerMatches() {
        guard let pill, let window = anchor?.window else { return }
        if TranscriptSelectionQuoter.passiveSelection(in: window) != pill.text {
            dismiss()
        }
    }
}
