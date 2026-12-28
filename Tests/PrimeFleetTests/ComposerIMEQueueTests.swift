import AppKit
import FleetCore
import SwiftUI
import Testing
@testable import PrimeFleet

/// The issue #476 contract: a programmatic draft update that arrives while
/// an input method is composing is deferred (last-wins) and applied when the
/// composition ends, and the editor never reads the composing text view's
/// string into the draft binding. Driven through a headless `ComposerTextView`
/// and the editor's coordinator — the same objects `makeNSView` and
/// `updateNSView` drive. SwiftUI's representable `Context` cannot be built in
/// a test, so each update pass calls the coordinator's entry point directly.
@MainActor
struct ComposerIMEQueueTests {
    /// The draft state the editor's bindings read and write.
    private final class DraftState {
        var text = "old draft"
        /// What each submit carried, captured by the `onSubmit` closure.
        var submitted: [String] = []
        var dynamicHeight: CGFloat = 34
        var isComposing = false
        var cursorUTF16 = 0
        var pendingCursorUTF16: Int?
        var slashSession = SlashCommandSession()
        var mentionSession = BotMentionSession()
    }

    /// A coordinator wired to a real text view, like `makeNSView` does.
    /// `draftID` is the draft identity the editor is first wired to.
    private func makeRig(
        _ state: DraftState, draftID: String = "main"
    ) -> (coordinator: ComposerTextEditor.Coordinator, textView: ComposerTextView) {
        let editor = ComposerTextEditor(
            text: Binding(get: { state.text }, set: { state.text = $0 }),
            draftID: draftID,
            dynamicHeight: Binding(get: { state.dynamicHeight }, set: { state.dynamicHeight = $0 }),
            isComposing: Binding(get: { state.isComposing }, set: { state.isComposing = $0 }),
            isDisabled: false,
            focusToken: nil,
            consumeFocusToken: { _ in false },
            fontSize: 13,
            fontWeight: .regular,
            textColor: Color.primary,
            inset: CGSize(width: 4, height: 4),
            slashSession: Binding(get: { state.slashSession }, set: { state.slashSession = $0 }),
            mentionSession: Binding(get: { state.mentionSession }, set: { state.mentionSession = $0 }),
            cursorUTF16: Binding(get: { state.cursorUTF16 }, set: { state.cursorUTF16 = $0 }),
            pendingCursorUTF16: Binding(get: { state.pendingCursorUTF16 }, set: { state.pendingCursorUTF16 = $0 }),
            onMentionAccept: {},
            onSubmit: { _ in state.submitted.append(state.text) },
            onSlashOutcome: { _ in },
            onEscapeUnfocus: {}
        )
        let coordinator = editor.makeCoordinator()
        coordinator.parent = editor
        let textView = ComposerTextView()
        textView.delegate = coordinator
        textView.font = NSFont.systemFont(ofSize: 13)
        textView.string = state.text
        coordinator.textView = textView
        coordinator.lastDraftBinding = state.text
        coordinator.lastDraftID = draftID
        return (coordinator, textView)
    }

    @Test func programmaticSwitchDuringCompositionIsDeferredNotApplied() throws {
        let state = DraftState()
        let rig = makeRig(state)
        // An IME composition starts: marked text enters the view.
        rig.textView.setMarkedText("nihao", selectedRange: NSRange(location: 0, length: 0),
                                  replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(rig.textView.hasMarkedText())

        // A programmatic draft switch (e.g. an inline BTW toggle) changes
        // the binding; the update pass defers it.
        state.text = "new draft"
        rig.coordinator.applyProgrammaticDraftUpdate("new draft", draftID: "main", pendingCursorUTF16: nil)

        // The composition is untouched and nothing was read back.
        try #require(rig.textView.hasMarkedText())
        #expect(rig.textView.string.contains("nihao"))
        #expect(rig.coordinator.hasPendingProgrammaticDraft)
        #expect(state.text == "new draft")
    }

    @Test func deferredDraftWinsWhenTheCompositionCommits() throws {
        let state = DraftState()
        let rig = makeRig(state)
        rig.textView.setMarkedText("nihao", selectedRange: NSRange(location: 0, length: 0),
                                  replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(rig.textView.hasMarkedText())
        state.text = "new draft"
        rig.coordinator.applyProgrammaticDraftUpdate("new draft", draftID: "main", pendingCursorUTF16: nil)
        try #require(rig.coordinator.hasPendingProgrammaticDraft)

        // The IME commits: the marked text is replaced and unmarked.
        rig.textView.insertText("typed commit", replacementRange: rig.textView.markedRange())

        // The deferred programmatic draft wins; the committed composition
        // text (which belonged to the pre-switch draft) never reaches the
        // binding or the view.
        try #require(!rig.textView.hasMarkedText())
        #expect(rig.textView.string == "new draft")
        #expect(!rig.coordinator.hasPendingProgrammaticDraft)
        #expect(state.text == "new draft")
        #expect(state.isComposing == false)
    }

    @Test func ordinaryCompositionStillCommitsIntoTheDraft() throws {
        let state = DraftState()
        let rig = makeRig(state)
        rig.textView.setMarkedText("ni", selectedRange: NSRange(location: 0, length: 0),
                                  replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(rig.textView.hasMarkedText())

        // An update pass with an unchanged binding defers nothing.
        rig.coordinator.applyProgrammaticDraftUpdate(state.text, draftID: "main", pendingCursorUTF16: nil)
        #expect(!rig.coordinator.hasPendingProgrammaticDraft)

        // The commit lands in the draft as before.
        rig.textView.insertText("commit", replacementRange: rig.textView.markedRange())
        try #require(!rig.textView.hasMarkedText())
        #expect(state.text == rig.textView.string)
        #expect(state.text.contains("commit"))
    }

    @Test func deferredDraftWinsWhenReturnSendsAfterSilentCompositionEnd() throws {
        let state = DraftState()
        let rig = makeRig(state)
        rig.textView.setMarkedText("ni", selectedRange: NSRange(location: 0, length: 0),
                                  replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(rig.textView.hasMarkedText())
        state.text = "new draft"
        rig.coordinator.applyProgrammaticDraftUpdate("new draft", draftID: "main", pendingCursorUTF16: nil)
        try #require(rig.coordinator.hasPendingProgrammaticDraft)

        // The composition ends silently — no change notification reaches
        // the coordinator and no update pass runs — and Return sends.
        rig.textView.delegate = nil
        rig.textView.unmarkText()
        rig.textView.delegate = rig.coordinator
        let handled = rig.coordinator.textView(
            rig.textView, doCommandBy: NSSelectorFromString("insertNewline:")
        )

        // The deferred draft won: the send carried the new draft, and the
        // stale pre-switch string was never synced back into the binding.
        try #require(handled)
        #expect(!rig.coordinator.hasPendingProgrammaticDraft)
        #expect(rig.textView.string == "new draft")
        #expect(state.text == "new draft")
        #expect(state.submitted == ["new draft"])
    }


    @Test func immediateRecompositionKeepsBothCommittedSegments() throws {
        // The B1 regression: an IME that commits and immediately starts the
        // next composition inside one key event must not look like a
        // programmatic draft switch — the coordinator records its own
        // commit writes — so the second segment is never discarded.
        let state = DraftState()
        let rig = makeRig(state)
        // The first segment commits into the draft (unmarked).
        rig.textView.insertText("A", replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(!rig.textView.hasMarkedText())
        try #require(state.text == rig.textView.string)

        // The IME immediately recomposes, and an update pass runs carrying
        // the binding the first commit wrote: no false pending flag.
        rig.textView.setMarkedText("b", selectedRange: NSRange(location: 0, length: 0),
                                  replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(rig.textView.hasMarkedText())
        rig.coordinator.applyProgrammaticDraftUpdate(state.text, draftID: "main", pendingCursorUTF16: nil)
        #expect(!rig.coordinator.hasPendingProgrammaticDraft)

        // The second segment commits; both survive in the draft.
        rig.textView.insertText("B", replacementRange: rig.textView.markedRange())
        try #require(!rig.textView.hasMarkedText())
        #expect(state.text == rig.textView.string)
        #expect(state.text.contains("A"))
        #expect(state.text.contains("B"))
    }

    @Test func rowRekeyMidCompositionPreservesTheInFlightSegment() throws {
        // Issue #534: a row rekey (a provisional row gaining its durable key,
        // a verified bot rename, a tab reclassification) rekeys the draft and
        // its identity together in the view model, so the update pass after
        // the rekey carries the same migrated text under the same identity —
        // no draft switch is detected, nothing is queued, and the in-flight
        // composition segment is preserved.
        let state = DraftState()
        let rig = makeRig(state)
        rig.textView.setMarkedText("ni", selectedRange: NSRange(location: 0, length: 0),
                                  replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(rig.textView.hasMarkedText())

        // The roster rekeyed the row mid-composition; the draft (and its
        // identity, issue #534) followed the row, so the pass sees no change.
        rig.coordinator.applyProgrammaticDraftUpdate(state.text, draftID: "main", pendingCursorUTF16: nil)
        #expect(!rig.coordinator.hasPendingProgrammaticDraft)

        // The commit lands in the draft; the segment is never discarded.
        rig.textView.insertText("nihao", replacementRange: rig.textView.markedRange())
        try #require(!rig.textView.hasMarkedText())
        #expect(state.text == rig.textView.string)
        #expect(state.text.contains("nihao"))
    }

    @Test func equalTextDraftSwitchStillDefersAndKeepsTheNewDraft() throws {
        // The B2 case: the inline BTW toggle between two EMPTY drafts. The
        // text is equal, so only the draft id detects the switch; the
        // composition must never land in the new draft.
        let state = DraftState()
        state.text = ""
        let rig = makeRig(state)
        rig.textView.setMarkedText("ni", selectedRange: NSRange(location: 0, length: 0),
                                  replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(rig.textView.hasMarkedText())

        // The draft switches to an equal (empty) draft with a different id.
        rig.coordinator.applyProgrammaticDraftUpdate("", draftID: "side", pendingCursorUTF16: nil)
        #expect(rig.coordinator.hasPendingProgrammaticDraft)
        #expect(state.text == "")

        // The commit drains: the empty draft wins, the composition never
        // lands in it.
        rig.textView.insertText("commit", replacementRange: rig.textView.markedRange())
        try #require(!rig.textView.hasMarkedText())
        #expect(state.text == "")
        #expect(rig.textView.string == "")
        #expect(!rig.coordinator.hasPendingProgrammaticDraft)
    }

    @Test func deferredDraftDrainsOnTheNextUnmarkedPassLastWins() throws {
        let state = DraftState()
        let rig = makeRig(state)
        rig.textView.setMarkedText("ni", selectedRange: NSRange(location: 0, length: 0),
                                  replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(rig.textView.hasMarkedText())

        // Two successive programmatic switches arrive during the composition;
        // the update pass defers them and the binding keeps the newest.
        state.text = "draft-a"
        rig.coordinator.applyProgrammaticDraftUpdate("draft-a", draftID: "main", pendingCursorUTF16: nil)
        state.text = "draft-b"
        rig.coordinator.applyProgrammaticDraftUpdate("draft-b", draftID: "main", pendingCursorUTF16: nil)
        try #require(rig.coordinator.hasPendingProgrammaticDraft)
        try #require(rig.textView.hasMarkedText())

        // The composition ends; the next unmarked update pass drains the
        // deferred update with the current draft (last-wins).
        state.text = "draft-c"
        rig.textView.unmarkText()
        rig.coordinator.applyProgrammaticDraftUpdate("draft-c", draftID: "main", pendingCursorUTF16: nil)

        try #require(!rig.textView.hasMarkedText())
        #expect(!rig.coordinator.hasPendingProgrammaticDraft)
        #expect(rig.textView.string == "draft-c")
        #expect(state.text == "draft-c")
    }
}
