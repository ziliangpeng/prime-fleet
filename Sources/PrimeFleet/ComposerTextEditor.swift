import AppKit
import FleetCore
import SwiftUI

/// Custom `NSTextView` capturing marked-text and modifier state at `keyDown`
/// before AppKit's input manager runs, so Return during IME composition never
/// triggers send (even for third-party IMEs that emit `insertNewline:` on
/// commit). Return commands reach the coordinator through several selectors
/// (`insertNewline:`, `insertNewlineIgnoringFieldEditor:` for Option+Return,
/// `insertLineBreak:` for Control+Return, `noop:` for Command+Return);
/// `ComposerKeyLogic.actionForReturnSelector` decides each one.
final class ComposerTextView: NSTextView {
    private(set) var hadMarkedTextOnKeyDown = false
    private(set) var lastKeyEventModifiers: NSEvent.ModifierFlags = []

    override func keyDown(with event: NSEvent) {
        hadMarkedTextOnKeyDown = hasMarkedText()
        lastKeyEventModifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        super.keyDown(with: event)
    }
}

/// AppKit-backed multi-line text input with IME-safe Return-key handling
/// and smooth dynamic height up to ~6 lines. `focusToken` focuses the editor
/// whenever it changes (the New Session flow asks for input focus, issue #27;
/// Cmd+K does too, issue #94). While a popover is open it owns the Tab,
/// arrow, Return and Esc keys (issues #94, #107): ↑/↓ move the popover's
/// selection, Tab completes (slash) or accepts (mention), Return accepts
/// (never sends the half-typed command or mention), Esc closes the popover —
/// and with both closed, Esc unfocuses the composer back to the sidebar.
/// The caret's UTF-16 offset is tracked for the mention popover's token
/// parser, and a pending caret position overrides the programmatic update's
/// end-of-text jump (issue #107).
struct ComposerTextEditor: NSViewRepresentable {
    static let minHeight: CGFloat = 34
    static let maxHeight: CGFloat = 132

    @Binding var text: String
    /// A stable identity of the draft source the binding reads: the row's
    /// draft identity (which survives row rekeys, issue #534) plus the
    /// composer mode, e.g. main vs inline side question. Two drafts can
    /// carry equal text — both empty is common — so the deferral logic of
    /// issue #476 detects a programmatic switch by this id as well as by the
    /// text.
    var draftID: String
    @Binding var dynamicHeight: CGFloat
    @Binding var isComposing: Bool
    var isDisabled: Bool
    var focusToken: UInt64?
    var consumeFocusToken: (UInt64) -> Bool
    var canActivate: () -> Bool = { true }
    /// The composer's typography: font size and weight, text color and
    /// text-container inset. Applied in `makeNSView` and again in
    /// `updateNSView` only when a value changes, so a normal update pass
    /// never reflows the height.
    var fontSize: CGFloat
    var fontWeight: NSFont.Weight
    var textColor: Color
    var inset: CGSize
    /// The slash popover's state (issue #94); the coordinator drives it from
    /// the key events and the view renders it.
    @Binding var slashSession: SlashCommandSession
    /// The `@` bot-mention popover's state (issue #107), driven the same way.
    @Binding var mentionSession: BotMentionSession
    /// The caret's UTF-16 offset into the draft, tracked for the mention
    /// popover's token parser (issue #107).
    @Binding var cursorUTF16: Int
    /// A caret position to apply with the next programmatic draft update
    /// (issue #107) — accepting a mention sets its own caret instead of the
    /// default end-of-text jump.
    @Binding var pendingCursorUTF16: Int?
    /// Accept the mention popover's selected row (issue #107): Tab, Return
    /// or a row click.
    var onMentionAccept: () -> Void
    /// Called with the send mode the Return key picked (#43).
    var onSubmit: (SendMode) -> Void
    /// Apply an accepted slash popover row (issue #94).
    var onSlashOutcome: (SlashCommandOutcome) -> Void
    /// Esc with the popover closed: hand focus back to the sidebar (issue #94).
    var onEscapeUnfocus: () -> Void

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
        applyStyle(to: textView)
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
        context.coordinator.appliedStyle = currentStyle
        // A recreated editor (recording removes it; Stop/Cancel rebuilds it)
        // starts with its own caret while the tracked `cursorUTF16` keeps the
        // previous editor's value (issue #449). Sync the binding to the live
        // selection once the view is on screen — the same deferred read as
        // the programmatic-rewrite path, so the mention parser never runs on
        // the old editor's caret.
        DispatchQueue.main.async { [weak textView] in
            guard let textView, !textView.hasMarkedText() else { return }
            context.coordinator.parent.cursorUTF16 = textView.selectedRange().location
        }
        // The initial draft value and identity are current from the start
        // (issue #476: a switch between passes is what defers an update).
        context.coordinator.lastDraftBinding = text
        context.coordinator.lastDraftID = draftID
        DispatchQueue.main.async {
            context.coordinator.recalculateHeight()
        }
        return scrollView
    }

    /// The style values currently requested, as the snapshot `updateNSView`
    /// compares against what was last applied.
    private var currentStyle: AppliedStyle {
        AppliedStyle(fontSize: fontSize, fontWeight: fontWeight, textColor: textColor, inset: inset)
    }

    /// Applies the typography style to the backing text view on the main actor.
    private func applyStyle(to textView: ComposerTextView) {
        textView.font = NSFont.systemFont(ofSize: fontSize, weight: fontWeight)
        let color = NSColor(textColor)
        textView.textColor = color
        textView.insertionPointColor = color
        textView.textContainerInset = NSSize(width: inset.width, height: inset.height)
    }

    /// The style snapshot compared between updates: plain `Equatable` values,
    /// so a change is detected exactly and nothing else reflows the height.
    struct AppliedStyle: Equatable {
        var fontSize: CGFloat
        var fontWeight: NSFont.Weight
        var textColor: Color
        var inset: CGSize
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }

        let shouldBeEditable = !isDisabled
        if textView.isEditable != shouldBeEditable {
            textView.isEditable = shouldBeEditable
        }

        // A style change re-applies the font, colors and inset and reflows
        // the height; equal styles never touch the text view, so the normal
        // update pass cannot loop the layout.
        if context.coordinator.appliedStyle != currentStyle {
            context.coordinator.appliedStyle = currentStyle
            applyStyle(to: textView)
            DispatchQueue.main.async {
                context.coordinator.recalculateHeight()
            }
        }

        if let focusToken {
            DispatchQueue.main.async { [weak textView] in
                guard let textView, let window = textView.window,
                    context.coordinator.parent.canActivate(),
                    consumeFocusToken(focusToken)
                else { return }
                window.makeFirstResponder(textView)
            }
        }

        // The programmatic draft update (issue #476): applied directly when
        // no input method is composing, deferred while one is. The caret
        // binding sync for the mention parser (issue #449) lives inside the
        // programmatic apply path.
        context.coordinator.applyProgrammaticDraftUpdate(
            text, draftID: draftID, pendingCursorUTF16: pendingCursorUTF16
        )
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextEditor
        weak var textView: ComposerTextView?
        var isProgrammaticUpdate = false
        /// The draft binding value last known to be current — recorded by
        /// `makeNSView`, every `updateNSView` pass, and every coordinator
        /// write of the draft (issue #476: without the write records, an IME
        /// that commits and immediately recomposes inside one key event
        /// would look like a programmatic switch and the next segment would
        /// be discarded).
        var lastDraftBinding: String?
        /// The draft identity last known to be current, recorded alongside
        /// `lastDraftBinding`; a change of text OR id is a programmatic draft
        /// switch (issue #476: two drafts can carry equal text).
        var lastDraftID: String?
        /// Whether a programmatic draft update arrived while an input method
        /// was composing (issue #476): the composition is left alone and the
        /// update is applied when the composition ends — on the commit's
        /// `textDidChange`, or the next unmarked `updateNSView` pass. Only
        /// the flag is needed: the draft binding itself always carries the
        /// newest programmatic value, so the drain applies the binding.
        var hasPendingProgrammaticDraft = false
        /// The style last applied to the text view (issue #133); `nil` until
        /// `makeNSView` records its initial application.
        var appliedStyle: AppliedStyle?

        init(parent: ComposerTextEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard !isProgrammaticUpdate, let textView else { return }
            let marked = textView.hasMarkedText()
            if parent.isComposing != marked {
                parent.isComposing = marked
            }
            // The composition just ended with a programmatic draft pending
            // (the draft switched while an input method was composing,
            // issue #476): the programmatic draft wins, the just-committed
            // composition text belonged to the pre-switch draft and is
            // never read into the binding.
            if !marked, hasPendingProgrammaticDraft {
                hasPendingProgrammaticDraft = false
                applyProgrammaticDraft(parent.text, pendingCursorUTF16: parent.pendingCursorUTF16)
                parent.cursorUTF16 = textView.selectedRange().location
                recalculateHeight()
                return
            }
            if !marked {
                parent.text = textView.string
                // The commit is the draft's newest value: record it, or a
                // recomposition in the same key event would look like a
                // programmatic switch (issue #476).
                lastDraftBinding = textView.string
                parent.cursorUTF16 = textView.selectedRange().location
            }
            recalculateHeight()
        }

        /// Apply (or defer) a programmatic draft update (issue #476). While
        /// an input method has active marked text the text view is never
        /// touched and the update is only flagged pending — but only when
        /// the draft itself changed since the last known value, by text OR
        /// by id (two drafts can carry equal text), so an ordinary
        /// composition (which also makes the view's string diverge from the
        /// binding) still commits normally. Without marked text a pending
        /// update drains with the current draft (last-wins: the binding
        /// always carries the newest programmatic value) and the text view
        /// is rewritten whenever it differs.
        func applyProgrammaticDraftUpdate(_ draft: String, draftID: String, pendingCursorUTF16: Int?) {
            defer {
                lastDraftBinding = draft
                lastDraftID = draftID
            }
            guard let textView else { return }
            if textView.hasMarkedText() {
                if draft != lastDraftBinding || draftID != lastDraftID {
                    hasPendingProgrammaticDraft = true
                }
                return
            }
            hasPendingProgrammaticDraft = false
            guard textView.string != draft else { return }
            applyProgrammaticDraft(draft, pendingCursorUTF16: pendingCursorUTF16)
        }

        /// Overwrite the text view's draft programmatically: guarded by
        /// `isProgrammaticUpdate`, the caret placed by a pending mention
        /// replacement (issue #107) or at the end of the text.
        func applyProgrammaticDraft(_ draft: String, pendingCursorUTF16: Int?) {
            guard let textView else { return }
            // The applied draft is the binding's current value: record it so
            // the next composition is not mistaken for a switch (issue #476).
            lastDraftBinding = draft
            isProgrammaticUpdate = true
            textView.string = draft
            let nsLength = (draft as NSString).length
            let location = pendingCursorUTF16.map { min($0, nsLength) } ?? nsLength
            textView.setSelectedRange(NSRange(location: location, length: 0))
            // The programmatic caret move skips `textViewDidChangeSelection`
            // (the `isProgrammaticUpdate` guard below), so the binding must
            // be synced for the mention parser (issue #449) — but deferred:
            // SwiftUI drops a synchronous `@State` write made during
            // `updateNSView`, which left the parser on the caret from before
            // the rewrite. Reading the text view's CURRENT selection on the
            // next run-loop turn also means a newer caret that landed in
            // between is never overwritten.
            DispatchQueue.main.async { [weak textView] in
                guard let textView, !textView.hasMarkedText() else { return }
                self.parent.cursorUTF16 = textView.selectedRange().location
            }
            isProgrammaticUpdate = false
            if let pending = pendingCursorUTF16 {
                // Consumed: clear it off the main update pass so a later
                // render does not reuse it (a newer pending value wins).
                DispatchQueue.main.async {
                    guard self.parent.pendingCursorUTF16 == pending else { return }
                    self.parent.pendingCursorUTF16 = nil
                }
            }
            DispatchQueue.main.async {
                self.recalculateHeight()
            }
        }

        /// Track the caret for the mention popover (issue #107): every caret
        /// move — typing, arrows, clicks — re-parses the `@` token. Skipped
        /// while an input method has active marked text (its inline session
        /// moves the caret constantly) and while the coordinator itself
        /// rewrote the draft.
        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isProgrammaticUpdate, let textView, !textView.hasMarkedText() else { return }
            parent.cursorUTF16 = textView.selectedRange().location
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard parent.canActivate() else { return false }
            let composerView = textView as? ComposerTextView
            let modifiers = composerView?.lastKeyEventModifiers
                ?? NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask)
                ?? []
            let selectorName = NSStringFromSelector(commandSelector)
            let action = ComposerKeyLogic.actionForReturnSelector(
                selectorName: selectorName,
                hasMarkedText: textView.hasMarkedText(),
                hadMarkedTextOnKeyDown: composerView?.hadMarkedTextOnKeyDown ?? false,
                shiftPressed: modifiers.contains(.shift),
                optionPressed: modifiers.contains(.option),
                controlOrCommandPressed: !modifiers.intersection([.control, .command]).isEmpty
            )

            // The popovers own their keys while they are open (issues #94,
            // #107); an input method composing always wins over everything
            // else.
            let composing = textView.hasMarkedText()
                || (composerView?.hadMarkedTextOnKeyDown ?? false)
            // The mention popover goes first (issue #107): it shares its keys
            // with the slash popover and must never fall through to the slash
            // handling or the composer's own Esc unfocus below.
            if !composing, parent.mentionSession.isOpen {
                switch selectorName {
                case "moveUp:", "moveDown:":
                    parent.mentionSession.moveSelection(selectorName == "moveUp:" ? -1 : 1)
                    return true
                case "insertTab:", "insertTabIgnoringFieldEditor:":
                    parent.onMentionAccept()
                    return true
                case ComposerKeyLogic.insertNewlineSelector,
                    ComposerKeyLogic.insertNewlineIgnoringFieldEditorSelector,
                    ComposerKeyLogic.insertLineBreakSelector,
                    ComposerKeyLogic.noopSelector:
                    // While the popover is open a Return accepts the selected
                    // row instead of sending the half-typed mention — but
                    // only for the keys that would send or no-op; a plain
                    // newline (Shift/Control+Return) keeps its own meaning.
                    switch action {
                    case .send, .appkitDefault, nil:
                        parent.onMentionAccept()
                        return true
                    case .insertNewline:
                        return false
                    case .ignoreForIME:
                        return true
                    }
                case "cancelOperation:", "cancel:":
                    // Esc closes the popover for this token without
                    // unfocusing the composer.
                    _ = parent.mentionSession.escape()
                    return true
                default:
                    break
                }
            } else if !composing, parent.slashSession.isOpen {
                switch selectorName {
                case "moveUp:", "moveDown:":
                    parent.slashSession.moveSelection(selectorName == "moveUp:" ? -1 : 1)
                    return true
                case "insertTab:", "insertTabIgnoringFieldEditor:":
                    if let completed = parent.slashSession.tabCompletion() {
                        parent.onSlashOutcome(.draft(completed))
                    }
                    return true
                case ComposerKeyLogic.insertNewlineSelector,
                    ComposerKeyLogic.insertNewlineIgnoringFieldEditorSelector,
                    ComposerKeyLogic.insertLineBreakSelector,
                    ComposerKeyLogic.noopSelector:
                    // While the popover is open a Return accepts the selected
                    // row instead of sending the half-typed command — but
                    // only for the keys that would send or no-op; a plain
                    // newline (Shift/Control+Return) keeps its own meaning.
                    switch action {
                    case .send, .appkitDefault, nil:
                        parent.onSlashOutcome(parent.slashSession.accept())
                        return true
                    case .insertNewline:
                        // Shift/Control+Return keeps its own meaning: the
                        // newline ends the command phase and closes the
                        // popover on the next draft update.
                        return false
                    case .ignoreForIME:
                        return true
                    }
                case "cancelOperation:", "cancel:":
                    _ = parent.slashSession.escape()
                    return true
                default:
                    break
                }
            } else if !composing, selectorName == "cancelOperation:" || selectorName == "cancel:" {
                // Esc with the popover closed: unfocus back to the sidebar
                // (issue #94), so the arrow keys navigate the list again.
                parent.onEscapeUnfocus()
                return true
            }

            guard let action else { return false }

            switch action {
            case let .send(mode):
                // A deferred programmatic draft switch (issue #476) can
                // still be pending when the composition ended silently — no
                // change notification, no update pass. The deferred draft
                // wins over the stale pre-switch string, so the send
                // proceeds on it instead of syncing the old draft back.
                if hasPendingProgrammaticDraft {
                    hasPendingProgrammaticDraft = false
                    applyProgrammaticDraft(parent.text, pendingCursorUTF16: parent.pendingCursorUTF16)
                }
                // Sync the final committed string before submitting.
                if parent.text != textView.string {
                    parent.text = textView.string
                    lastDraftBinding = textView.string
                }
                parent.onSubmit(mode)
                return true
            case .insertNewline, .appkitDefault:
                return false
            case .ignoreForIME:
                return true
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
