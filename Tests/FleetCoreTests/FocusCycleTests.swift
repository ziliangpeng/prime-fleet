import Foundation
import Testing
@testable import FleetCore

// The Tab focus cycle (issue #119): three stops while a composer is visible
// (composer → mic → sidebar → composer, reversed by Shift+Tab), collapsed
// onto the sidebar when no composer is shown (read-only subagent child or
// nothing selected). Pure logic, no AppKit.

// MARK: - Forward cycle (Tab)

@Test func nextWalksTheFullThreeStopCycle() {
    #expect(AppFocusCycle.next(from: .composer, hasComposer: true) == .voiceButton)
    #expect(AppFocusCycle.next(from: .voiceButton, hasComposer: true) == .sidebar)
    #expect(AppFocusCycle.next(from: .sidebar, hasComposer: true) == .composer)
    // And around again: three steps return to the start.
    let around = AppFocusCycle.next(
        from: AppFocusCycle.next(
            from: AppFocusCycle.next(from: .composer, hasComposer: true),
            hasComposer: true
        ),
        hasComposer: true
    )
    #expect(around == .composer)
}

@Test func nextFromNilEntersAtTheComposer() {
    #expect(AppFocusCycle.next(from: nil, hasComposer: true) == .composer)
}

@Test func nextWithoutComposerLandsOnTheSidebar() {
    #expect(AppFocusCycle.next(from: .composer, hasComposer: false) == .sidebar)
    #expect(AppFocusCycle.next(from: .voiceButton, hasComposer: false) == .sidebar)
    #expect(AppFocusCycle.next(from: .sidebar, hasComposer: false) == .sidebar)
    #expect(AppFocusCycle.next(from: nil, hasComposer: false) == .sidebar)
}

// MARK: - Reverse cycle (Shift+Tab)

@Test func previousWalksTheFullThreeStopCycle() {
    #expect(AppFocusCycle.previous(from: .composer, hasComposer: true) == .sidebar)
    #expect(AppFocusCycle.previous(from: .sidebar, hasComposer: true) == .voiceButton)
    #expect(AppFocusCycle.previous(from: .voiceButton, hasComposer: true) == .composer)
}

@Test func previousFromNilEntersAtTheSidebar() {
    #expect(AppFocusCycle.previous(from: nil, hasComposer: true) == .sidebar)
}

@Test func previousWithoutComposerLandsOnTheSidebar() {
    #expect(AppFocusCycle.previous(from: .composer, hasComposer: false) == .sidebar)
    #expect(AppFocusCycle.previous(from: .voiceButton, hasComposer: false) == .sidebar)
    #expect(AppFocusCycle.previous(from: .sidebar, hasComposer: false) == .sidebar)
    #expect(AppFocusCycle.previous(from: nil, hasComposer: false) == .sidebar)
}

@Test func hiddenSidebarCyclesBetweenComposerAndVoiceButton() {
    #expect(AppFocusCycle.next(from: .composer, hasComposer: true, hasSidebar: false) == .voiceButton)
    #expect(AppFocusCycle.next(from: .voiceButton, hasComposer: true, hasSidebar: false) == .composer)
    #expect(AppFocusCycle.previous(from: .composer, hasComposer: true, hasSidebar: false) == .voiceButton)
    #expect(AppFocusCycle.previous(from: .voiceButton, hasComposer: true, hasSidebar: false) == .composer)
}

@Test func hiddenSidebarWithoutComposerLeavesTabToAppKit() {
    #expect(AppFocusCycle.next(from: nil, hasComposer: false, hasSidebar: false) == nil)
    #expect(AppFocusCycle.previous(from: .sidebar, hasComposer: false, hasSidebar: false) == nil)
}

// MARK: - Tab classification (issue #165)

// Both plain Tab and Shift+Tab always arrive as virtual keyCode 48
// (`kVK_Tab`), so that is the only keyCode the focus cycle intercepts.

@Test func tabIsAlwaysKeyCode48() {
    #expect(FocusCycleTab.kind(keyCode: 48, shift: false, hasOtherModifiers: false) == .plain)
    #expect(FocusCycleTab.kind(keyCode: 48, shift: true, hasOtherModifiers: false) == .shift)
}

@Test func ansi9KeyIsNeverATab() {
    // Virtual keyCode 25 is `kVK_ANSI_9` — the "9" key, "(" with Shift —
    // not the `NSBackTabCharacter` value 0x19: it must never be intercepted
    // as a focus-cycle Tab, with or without Shift (issue #165).
    #expect(FocusCycleTab.kind(keyCode: 25, shift: false, hasOtherModifiers: false) == nil)
    #expect(FocusCycleTab.kind(keyCode: 25, shift: true, hasOtherModifiers: false) == nil)
}

@Test func tabWithOtherModifiersPassesThrough() {
    #expect(FocusCycleTab.kind(keyCode: 48, shift: false, hasOtherModifiers: true) == nil)
    #expect(FocusCycleTab.kind(keyCode: 48, shift: true, hasOtherModifiers: true) == nil)
}

// MARK: - The two directions agree

@Test func nextAndPreviousAreEachOthersInverse() {
    let stops: [AppFocusTarget] = [.composer, .voiceButton, .sidebar]
    for stop in stops {
        #expect(
            AppFocusCycle.previous(
                from: AppFocusCycle.next(from: stop, hasComposer: true),
                hasComposer: true
            ) == stop
        )
        #expect(
            AppFocusCycle.next(
                from: AppFocusCycle.previous(from: stop, hasComposer: true),
                hasComposer: true
            ) == stop
        )
    }
}

// MARK: - Escape (issue #197)

@Test(arguments: [AppFocusTarget.composer, .sidebar, .voiceButton, nil] as [AppFocusTarget?])
func escapeCancelsRecordingRegardlessOfFocus(current: AppFocusTarget?) {
    #expect(FocusCycleEscape.action(
        keyCode: 53, hasModifiers: false, hasMarkedText: false, hasActiveComposerPopover: false,
        voiceInputState: .recording(targetKey: "bot-alpha", startedAt: Date()), current: current
    ) == .cancelRecording)
}

@Test func otherKeysAndModifiedEscapeDoNotCancelRecording() {
    let recording = VoiceInputState.recording(targetKey: "bot-alpha", startedAt: Date())
    #expect(FocusCycleEscape.action(
        keyCode: 49, hasModifiers: false, hasMarkedText: false, hasActiveComposerPopover: false,
        voiceInputState: recording, current: .voiceButton
    ) == nil)
    // The app layer collapses modifiers such as Command and Option to this flag.
    #expect(FocusCycleEscape.action(
        keyCode: 53, hasModifiers: true, hasMarkedText: false, hasActiveComposerPopover: false,
        voiceInputState: recording, current: .voiceButton
    ) == nil)
}

@Test func escapeLetsInputMethodOrPopoverHandleItBeforeRecording() {
    let recording = VoiceInputState.recording(targetKey: "bot-alpha", startedAt: Date())
    #expect(FocusCycleEscape.action(
        keyCode: 53, hasModifiers: false, hasMarkedText: true, hasActiveComposerPopover: false,
        voiceInputState: recording, current: .composer
    ) == nil)
    #expect(FocusCycleEscape.action(
        keyCode: 53, hasModifiers: false, hasMarkedText: false,
        hasActiveComposerPopover: FocusCycleEscape.hasActiveComposerPopover(
            isComposerFirstResponder: true, isComposerPopoverOpen: true
        ),
        voiceInputState: recording, current: .composer
    ) == nil)
}

@Test(arguments: [AppFocusTarget.composer, .sidebar, .voiceButton, nil] as [AppFocusTarget?])
func escapeWhileIdleOnlyHandlesLeavingTheVoiceButton(current: AppFocusTarget?) {
    #expect(FocusCycleEscape.action(
        keyCode: 53, hasModifiers: false, hasMarkedText: false, hasActiveComposerPopover: false,
        voiceInputState: .idle, current: current
    ) == (current == .voiceButton ? .leaveVoiceButton : nil))
}

@Test func escapeCancelsRecordingWhenAnUnmountedEditorLeavesAStalePopoverFlag() {
    #expect(FocusCycleEscape.action(
        keyCode: 53, hasModifiers: false, hasMarkedText: false,
        hasActiveComposerPopover: FocusCycleEscape.hasActiveComposerPopover(
            isComposerFirstResponder: false, isComposerPopoverOpen: true
        ),
        voiceInputState: .recording(targetKey: "bot-alpha", startedAt: Date()), current: .composer
    ) == .cancelRecording)
}

// MARK: - Subagent tree stop in Tab cycle and Escape (requirements/ui/keyboard.md)

@Test func subagentTreeParticipatesInTabCycleWhenVisible() {
    let stops: [AppFocusTarget] = [.composer, .voiceButton, .subagentTree, .sidebar]
    #expect(AppFocusCycle.next(from: .composer, hasComposer: true, hasSidebar: true, hasSubagentTree: true) == .voiceButton)
    #expect(AppFocusCycle.next(from: .voiceButton, hasComposer: true, hasSidebar: true, hasSubagentTree: true) == .subagentTree)
    #expect(AppFocusCycle.next(from: .subagentTree, hasComposer: true, hasSidebar: true, hasSubagentTree: true) == .sidebar)
    #expect(AppFocusCycle.next(from: .sidebar, hasComposer: true, hasSidebar: true, hasSubagentTree: true) == .composer)
    for stop in stops {
        #expect(
            AppFocusCycle.previous(
                from: AppFocusCycle.next(from: stop, hasComposer: true, hasSidebar: true, hasSubagentTree: true),
                hasComposer: true, hasSidebar: true, hasSubagentTree: true
            ) == stop
        )
    }
}

@Test func subagentTreeCyclesWithSidebarWhenViewingReadOnlyChild() {
    #expect(AppFocusCycle.next(from: .sidebar, hasComposer: false, hasSidebar: true, hasSubagentTree: true) == .subagentTree)
    #expect(AppFocusCycle.next(from: .subagentTree, hasComposer: false, hasSidebar: true, hasSubagentTree: true) == .sidebar)
    #expect(AppFocusCycle.previous(from: .sidebar, hasComposer: false, hasSidebar: true, hasSubagentTree: true) == .subagentTree)
    #expect(AppFocusCycle.previous(from: .subagentTree, hasComposer: false, hasSidebar: true, hasSubagentTree: true) == .sidebar)
    #expect(AppFocusCycle.next(from: nil, hasComposer: false, hasSidebar: false, hasSubagentTree: true) == .subagentTree)
}

@Test func escapeLeavesSubagentTreeWhenIdleAndCancelsRecordingWhenActive() {
    #expect(FocusCycleEscape.action(
        keyCode: 53, hasModifiers: false, hasMarkedText: false, hasActiveComposerPopover: false,
        voiceInputState: .idle, current: .subagentTree
    ) == .leaveSubagentTree)
    #expect(FocusCycleEscape.action(
        keyCode: 53, hasModifiers: false, hasMarkedText: false, hasActiveComposerPopover: false,
        voiceInputState: .recording(targetKey: "bot-alpha", startedAt: Date()), current: .subagentTree
    ) == .cancelRecording)
    #expect(FocusCycleEscape.action(
        keyCode: 53, hasModifiers: false, hasMarkedText: true, hasActiveComposerPopover: false,
        voiceInputState: .idle, current: .subagentTree
    ) == nil)
}

// MARK: - Activity trace stop in Tab cycle and Escape (issue #242)

@Test func activityTraceParticipatesInTabCycleWithSubagentTree() {
    let stops: [AppFocusTarget] = [.composer, .voiceButton, .activityTrace, .subagentTree, .sidebar]
    #expect(AppFocusCycle.next(from: .voiceButton, hasComposer: true, hasSidebar: true, hasSubagentTree: true, hasActivityTrace: true) == .activityTrace)
    #expect(AppFocusCycle.next(from: .activityTrace, hasComposer: true, hasSidebar: true, hasSubagentTree: true, hasActivityTrace: true) == .subagentTree)
    #expect(AppFocusCycle.previous(from: .subagentTree, hasComposer: true, hasSidebar: true, hasSubagentTree: true, hasActivityTrace: true) == .activityTrace)
    #expect(AppFocusCycle.previous(from: .activityTrace, hasComposer: true, hasSidebar: true, hasSubagentTree: true, hasActivityTrace: true) == .voiceButton)
    for stop in stops {
        #expect(
            AppFocusCycle.previous(
                from: AppFocusCycle.next(from: stop, hasComposer: true, hasSidebar: true, hasSubagentTree: true, hasActivityTrace: true),
                hasComposer: true, hasSidebar: true, hasSubagentTree: true, hasActivityTrace: true
            ) == stop
        )
    }
}

@Test func activityTraceCyclesInReadOnlyChildTranscript() {
    #expect(AppFocusCycle.next(from: nil, hasComposer: false, hasSidebar: true, hasSubagentTree: true, hasActivityTrace: true) == .activityTrace)
    #expect(AppFocusCycle.next(from: .activityTrace, hasComposer: false, hasSidebar: true, hasSubagentTree: true, hasActivityTrace: true) == .subagentTree)
    #expect(AppFocusCycle.next(from: .subagentTree, hasComposer: false, hasSidebar: true, hasSubagentTree: true, hasActivityTrace: true) == .sidebar)
    #expect(AppFocusCycle.next(from: .sidebar, hasComposer: false, hasSidebar: true, hasSubagentTree: true, hasActivityTrace: true) == .activityTrace)
}

@Test func escapeLeavesActivityTraceWhenIdleAndCancelsRecordingWhenActive() {
    #expect(FocusCycleEscape.action(
        keyCode: 53, hasModifiers: false, hasMarkedText: false, hasActiveComposerPopover: false,
        voiceInputState: .idle, current: .activityTrace
    ) == .leaveActivityTrace)
    #expect(FocusCycleEscape.action(
        keyCode: 53, hasModifiers: false, hasMarkedText: false, hasActiveComposerPopover: false,
        voiceInputState: .recording(targetKey: "bot-alpha", startedAt: Date()), current: .activityTrace
    ) == .cancelRecording)
}

// MARK: - OK quick reply stop in Tab cycle (issue #268)

@Test func quickReplySitsBetweenVoiceButtonAndSidebar() {
    #expect(AppFocusCycle.next(from: .voiceButton, hasComposer: true, hasQuickReply: true) == .quickReplyButton)
    #expect(AppFocusCycle.next(from: .quickReplyButton, hasComposer: true, hasQuickReply: true) == .sidebar)
    #expect(AppFocusCycle.previous(from: .sidebar, hasComposer: true, hasQuickReply: true) == .quickReplyButton)
    #expect(AppFocusCycle.previous(from: .quickReplyButton, hasComposer: true, hasQuickReply: true) == .voiceButton)
    #expect(AppFocusCycle.next(from: .composer, hasComposer: true, hasQuickReply: true) == .voiceButton)
}

@Test func quickReplyStopIsSkippedWhenUnavailable() {
    #expect(AppFocusCycle.next(from: .voiceButton, hasComposer: true, hasQuickReply: false) == .sidebar)
    #expect(AppFocusCycle.previous(from: .sidebar, hasComposer: true, hasQuickReply: false) == .voiceButton)
    // A stale focused OK (its button disappeared) re-enters at the composer.
    #expect(AppFocusCycle.next(from: .quickReplyButton, hasComposer: true, hasQuickReply: false) == .composer)
    #expect(AppFocusCycle.previous(from: .quickReplyButton, hasComposer: true, hasQuickReply: false) == .sidebar)
}

@Test func quickReplyNeedsAComposer() {
    #expect(AppFocusCycle.next(from: .sidebar, hasComposer: false, hasQuickReply: true) == .sidebar)
    #expect(AppFocusCycle.next(from: nil, hasComposer: false, hasQuickReply: true) == .sidebar)
    #expect(AppFocusCycle.previous(from: .quickReplyButton, hasComposer: false, hasQuickReply: true) == .sidebar)
}

@Test func quickReplyKeepsItsPlaceAmongAllStops() {
    let stops: [AppFocusTarget] = [.composer, .voiceButton, .quickReplyButton, .activityTrace, .subagentTree, .sidebar]
    #expect(AppFocusCycle.next(
        from: .voiceButton, hasComposer: true, hasSidebar: true, hasSubagentTree: true,
        hasActivityTrace: true, hasQuickReply: true
    ) == .quickReplyButton)
    #expect(AppFocusCycle.next(
        from: .quickReplyButton, hasComposer: true, hasSidebar: true, hasSubagentTree: true,
        hasActivityTrace: true, hasQuickReply: true
    ) == .activityTrace)
    #expect(AppFocusCycle.previous(
        from: .activityTrace, hasComposer: true, hasSidebar: true, hasSubagentTree: true,
        hasActivityTrace: true, hasQuickReply: true
    ) == .quickReplyButton)
    for stop in stops {
        #expect(
            AppFocusCycle.previous(
                from: AppFocusCycle.next(
                    from: stop, hasComposer: true, hasSidebar: true, hasSubagentTree: true,
                    hasActivityTrace: true, hasQuickReply: true
                ),
                hasComposer: true, hasSidebar: true, hasSubagentTree: true,
                hasActivityTrace: true, hasQuickReply: true
            ) == stop
        )
    }
}

// Focusing the OK stop is only a focus move: Space / Return (keyCodes 49 /
// 36) are not classified as a cycle action and never activate anything for
// the quick reply stop — activation stays a click (or a native button
// press), so focus alone cannot send.

@Test func spaceOrReturnOnFocusedQuickReplyIsNotAnActivation() {
    for keyCode in [49, 36] {
        #expect(FocusCycleEscape.action(
            keyCode: keyCode, hasModifiers: false, hasMarkedText: false,
            hasActiveComposerPopover: false, voiceInputState: .idle, current: .quickReplyButton
        ) == nil)
        #expect(FocusCycleTab.kind(keyCode: keyCode, shift: false, hasOtherModifiers: false) == nil)
    }
    // While recording, Esc still cancels from anywhere — including a stale
    // focused OK stop.
    #expect(FocusCycleEscape.action(
        keyCode: 53, hasModifiers: false, hasMarkedText: false,
        hasActiveComposerPopover: false,
        voiceInputState: .recording(targetKey: "bot-alpha", startedAt: Date()),
        current: .quickReplyButton
    ) == .cancelRecording)
}

@Test func existingEscapeBehaviorIsUnchangedWithQuickReplyFocused() {
    // Idle Esc does not treat the OK stop like the voice button: it stays
    // unhandled by the cycle so native behavior applies.
    #expect(FocusCycleEscape.action(
        keyCode: 53, hasModifiers: false, hasMarkedText: false,
        hasActiveComposerPopover: false, voiceInputState: .idle, current: .quickReplyButton
    ) == nil)
}

// MARK: - Composer stop while recording (issue #429)

// The recording strip replaces the composer editor while a recording runs:
// the composer stop is absent from the cycle, the mic / Stop slot keeps its
// stop, and the first Tab / Shift+Tab is never swallowed on the gone editor.

@Test func composerStopIsSkippedWhileRecordingButTheVoiceButtonKeepsItsStop() {
    #expect(AppFocusCycle.next(from: .sidebar, hasComposer: true, hasComposerEditor: false) == .voiceButton)
    #expect(AppFocusCycle.previous(from: .voiceButton, hasComposer: true, hasComposerEditor: false) == .sidebar)
    #expect(AppFocusCycle.next(from: .voiceButton, hasComposer: true, hasComposerEditor: false) == .sidebar)
    #expect(AppFocusCycle.previous(from: .sidebar, hasComposer: true, hasComposerEditor: false) == .voiceButton)
    // A stale composer stop (focus held there when the recording started)
    // re-enters at the first / last available stop instead of swallowing.
    #expect(AppFocusCycle.next(from: .composer, hasComposer: true, hasComposerEditor: false) == .voiceButton)
    #expect(AppFocusCycle.previous(from: .composer, hasComposer: true, hasComposerEditor: false) == .sidebar)
    // With the sidebar hidden, the Stop slot is the only composer-family stop.
    #expect(AppFocusCycle.next(from: .voiceButton, hasComposer: true, hasComposerEditor: false, hasSidebar: false) == .voiceButton)
    #expect(AppFocusCycle.previous(from: .sidebar, hasComposer: true, hasComposerEditor: false, hasSidebar: false) == .voiceButton)
}

@Test func composerStopReturnsWhenTheEditorIsMounted() {
    #expect(AppFocusCycle.next(from: .sidebar, hasComposer: true, hasComposerEditor: true) == .composer)
    #expect(AppFocusCycle.previous(from: .voiceButton, hasComposer: true, hasComposerEditor: true) == .composer)
    #expect(AppFocusCycle.next(from: .voiceButton, hasComposer: false, hasComposerEditor: false) == .sidebar)
}

// MARK: - Unsent-clips Show-all disclosure stop in Tab cycle (issue #311)

@Test func disclosureSitsBetweenQuickReplyAndClipActions() {
    let first = VoiceClipAction.discard("fake-first-clip")
    #expect(AppFocusCycle.next(
        from: .quickReplyButton, hasComposer: true, hasQuickReply: true,
        hasVoiceClipDisclosure: true, voiceClipActions: [first]
    ) == .voiceClipDisclosure)
    #expect(AppFocusCycle.next(
        from: .voiceClipDisclosure, hasComposer: true, hasQuickReply: true,
        hasVoiceClipDisclosure: true, voiceClipActions: [first]
    ) == .voiceClipAction(first))
    #expect(AppFocusCycle.previous(
        from: .voiceClipAction(first), hasComposer: true, hasQuickReply: true,
        hasVoiceClipDisclosure: true, voiceClipActions: [first]
    ) == .voiceClipDisclosure)
    #expect(AppFocusCycle.previous(
        from: .voiceClipDisclosure, hasComposer: true, hasQuickReply: true,
        hasVoiceClipDisclosure: true, voiceClipActions: [first]
    ) == .quickReplyButton)
}

@Test func disclosureStopIsSkippedWhenUnavailable() {
    let first = VoiceClipAction.discard("fake-first-clip")
    #expect(AppFocusCycle.next(
        from: .quickReplyButton, hasComposer: true, hasQuickReply: true,
        hasVoiceClipDisclosure: false, voiceClipActions: [first]
    ) == .voiceClipAction(first))
    #expect(AppFocusCycle.previous(
        from: .voiceClipAction(first), hasComposer: true, hasQuickReply: true,
        hasVoiceClipDisclosure: false, voiceClipActions: [first]
    ) == .quickReplyButton)
    // A stale focused disclosure (the batch dropped to the collapsed limit)
    // re-enters at the composer forward and the sidebar backward.
    #expect(AppFocusCycle.next(
        from: .voiceClipDisclosure, hasComposer: true, hasQuickReply: true,
        hasVoiceClipDisclosure: false, voiceClipActions: [first]
    ) == .composer)
    #expect(AppFocusCycle.previous(
        from: .voiceClipDisclosure, hasComposer: true, hasQuickReply: true,
        hasVoiceClipDisclosure: false, voiceClipActions: [first]
    ) == .sidebar)
}

@Test func disclosureNeedsAComposer() {
    #expect(AppFocusCycle.next(
        from: .sidebar, hasComposer: false, hasVoiceClipDisclosure: true
    ) == .sidebar)
    #expect(AppFocusCycle.next(
        from: .voiceClipDisclosure, hasComposer: false, hasVoiceClipDisclosure: true
    ) == .sidebar)
    #expect(AppFocusCycle.previous(
        from: .voiceClipDisclosure, hasComposer: false, hasVoiceClipDisclosure: true
    ) == .sidebar)
}

@Test func disclosureKeepsTheCycleInverseAmongAllStops() {
    let first = VoiceClipAction.discard("fake-first-clip")
    let stops: [AppFocusTarget] = [
        .composer, .voiceButton, .quickReplyButton, .voiceClipDisclosure,
        .voiceClipAction(first), .activityTrace, .subagentTree, .sidebar
    ]
    for stop in stops {
        #expect(
            AppFocusCycle.previous(
                from: AppFocusCycle.next(
                    from: stop, hasComposer: true, hasSidebar: true, hasSubagentTree: true,
                    hasActivityTrace: true, hasQuickReply: true,
                    hasVoiceClipDisclosure: true, voiceClipActions: [first]
                ),
                hasComposer: true, hasSidebar: true, hasSubagentTree: true,
                hasActivityTrace: true, hasQuickReply: true,
                hasVoiceClipDisclosure: true, voiceClipActions: [first]
            ) == stop
        )
        #expect(
            AppFocusCycle.next(
                from: AppFocusCycle.previous(
                    from: stop, hasComposer: true, hasSidebar: true, hasSubagentTree: true,
                    hasActivityTrace: true, hasQuickReply: true,
                    hasVoiceClipDisclosure: true, voiceClipActions: [first]
                ),
                hasComposer: true, hasSidebar: true, hasSubagentTree: true,
                hasActivityTrace: true, hasQuickReply: true,
                hasVoiceClipDisclosure: true, voiceClipActions: [first]
            ) == stop
        )
    }
}

@Test func escapeLeavesDisclosureLikeAClipActionAndCancelsWhileRecording() {
    #expect(FocusCycleEscape.action(
        keyCode: 53, hasModifiers: false, hasMarkedText: false, hasActiveComposerPopover: false,
        voiceInputState: .idle, current: .voiceClipDisclosure
    ) == .leaveVoiceClipAction)
    #expect(FocusCycleEscape.action(
        keyCode: 53, hasModifiers: false, hasMarkedText: false, hasActiveComposerPopover: false,
        voiceInputState: .recording(targetKey: "bot-alpha", startedAt: Date()),
        current: .voiceClipDisclosure
    ) == .cancelRecording)
}

@Test func quickSearchDismissRestoresFocusedDisclosureWhenAvailable() {
    let base = QuickSearchFocusLogic.dismissTarget(
        priorAppFocus: .voiceClipDisclosure,
        wasVoiceButtonFocused: false,
        priorTraceControl: nil,
        hasRestorableFirstResponder: false,
        hasComposer: true,
        hasSidebar: true,
        hasSubagentTree: false,
        hasQuickReply: true,
        availableTraceControls: [],
        hasVoiceClipDisclosure: true
    )
    #expect(base == .appFocus(.voiceClipDisclosure))

    // Unavailable (batch at or below the collapsed limit) or composer gone:
    // no stale stop is restored; focus falls through to the clear fallback.
    #expect(QuickSearchFocusLogic.dismissTarget(
        priorAppFocus: .voiceClipDisclosure,
        wasVoiceButtonFocused: false,
        priorTraceControl: nil,
        hasRestorableFirstResponder: false,
        hasComposer: true,
        hasSidebar: true,
        hasSubagentTree: false,
        hasQuickReply: true,
        availableTraceControls: [],
        hasVoiceClipDisclosure: false
    ) == .clear)
    #expect(QuickSearchFocusLogic.dismissTarget(
        priorAppFocus: .voiceClipDisclosure,
        wasVoiceButtonFocused: false,
        priorTraceControl: nil,
        hasRestorableFirstResponder: false,
        hasComposer: false,
        hasSidebar: true,
        hasSubagentTree: false,
        hasQuickReply: true,
        availableTraceControls: [],
        hasVoiceClipDisclosure: true
    ) == .clear)
}

// MARK: - Bot link stops in Tab cycle and Escape (issue #302)

private func botLink(_ name: String) -> BotLinkFocusID {
    BotLinkFocusID(
        messageID: "fake-message",
        location: InlineLocation([0], .text),
        name: name,
        occurrence: 0
    )
}

@Test func botLinksSitBetweenActivityTraceAndSubagentTree() {
    let alpha = botLink("bot-alpha")
    let beta = botLink("bot-beta")
    #expect(AppFocusCycle.next(
        from: .activityTrace, hasComposer: true, hasSidebar: true, hasSubagentTree: true,
        hasActivityTrace: true, botLinks: [alpha, beta]
    ) == .botLink(alpha))
    #expect(AppFocusCycle.next(
        from: .botLink(alpha), hasComposer: true, hasSidebar: true, hasSubagentTree: true,
        hasActivityTrace: true, botLinks: [alpha, beta]
    ) == .botLink(beta))
    #expect(AppFocusCycle.next(
        from: .botLink(beta), hasComposer: true, hasSidebar: true, hasSubagentTree: true,
        hasActivityTrace: true, botLinks: [alpha, beta]
    ) == .subagentTree)
    #expect(AppFocusCycle.previous(
        from: .subagentTree, hasComposer: true, hasSidebar: true, hasSubagentTree: true,
        hasActivityTrace: true, botLinks: [alpha, beta]
    ) == .botLink(beta))
    #expect(AppFocusCycle.previous(
        from: .botLink(alpha), hasComposer: true, hasSidebar: true, hasSubagentTree: true,
        hasActivityTrace: true, botLinks: [alpha, beta]
    ) == .activityTrace)
}

@Test func botLinkFamilyIsSkippedWhenEmpty() {
    #expect(AppFocusCycle.next(
        from: .activityTrace, hasComposer: true, hasSidebar: true, hasSubagentTree: true,
        hasActivityTrace: true, botLinks: []
    ) == .subagentTree)
    #expect(AppFocusCycle.previous(
        from: .subagentTree, hasComposer: true, hasSidebar: true, hasSubagentTree: true,
        hasActivityTrace: true, botLinks: []
    ) == .activityTrace)
}

@Test func botLinksWorkWithoutATraceOrComposer() {
    let alpha = botLink("bot-alpha")
    // A read-only child transcript: links between the trace-less transcript
    // and the tree, and cycling without a composer still reaches them.
    #expect(AppFocusCycle.next(
        from: .sidebar, hasComposer: false, hasSidebar: true, hasSubagentTree: true,
        botLinks: [alpha]
    ) == .botLink(alpha))
    #expect(AppFocusCycle.next(
        from: nil, hasComposer: false, hasSidebar: false, hasSubagentTree: false,
        botLinks: [alpha]
    ) == .botLink(alpha))
}

@Test func staleFocusedBotLinkReEntersAtTheCycleEdges() {
    let alpha = botLink("bot-alpha")
    let gone = BotLinkFocusID(
        messageID: "fake-message", location: InlineLocation([9], .text), name: "bot-gone", occurrence: 0
    )
    // The focused link disappeared (roster or transcript change): the stop
    // list no longer contains it, so Tab re-enters at the first stop and
    // Shift+Tab at the last (the clip-action rule).
    #expect(AppFocusCycle.next(
        from: .botLink(gone), hasComposer: true, hasSidebar: true, botLinks: [alpha]
    ) == .composer)
    #expect(AppFocusCycle.previous(
        from: .botLink(gone), hasComposer: true, hasSidebar: true, botLinks: [alpha]
    ) == .sidebar)
}

@Test func botLinksKeepTheCycleInverseAmongAllStops() {
    let first = VoiceClipAction.discard("fake-first-clip")
    let alpha = botLink("bot-alpha")
    let beta = botLink("bot-beta")
    let stops: [AppFocusTarget] = [
        .composer, .voiceButton, .quickReplyButton, .voiceClipDisclosure,
        .voiceClipAction(first), .activityTrace, .botLink(alpha), .botLink(beta),
        .subagentTree, .sidebar
    ]
    for stop in stops {
        #expect(
            AppFocusCycle.previous(
                from: AppFocusCycle.next(
                    from: stop, hasComposer: true, hasSidebar: true, hasSubagentTree: true,
                    hasActivityTrace: true, hasQuickReply: true,
                    hasVoiceClipDisclosure: true, voiceClipActions: [first],
                    botLinks: [alpha, beta]
                ),
                hasComposer: true, hasSidebar: true, hasSubagentTree: true,
                hasActivityTrace: true, hasQuickReply: true,
                hasVoiceClipDisclosure: true, voiceClipActions: [first],
                botLinks: [alpha, beta]
            ) == stop
        )
        #expect(
            AppFocusCycle.next(
                from: AppFocusCycle.previous(
                    from: stop, hasComposer: true, hasSidebar: true, hasSubagentTree: true,
                    hasActivityTrace: true, hasQuickReply: true,
                    hasVoiceClipDisclosure: true, voiceClipActions: [first],
                    botLinks: [alpha, beta]
                ),
                hasComposer: true, hasSidebar: true, hasSubagentTree: true,
                hasActivityTrace: true, hasQuickReply: true,
                hasVoiceClipDisclosure: true, voiceClipActions: [first],
                botLinks: [alpha, beta]
            ) == stop
        )
    }
}

@Test func escapeLeavesBotLinkWhenIdleAndCancelsRecordingWhenActive() {
    #expect(FocusCycleEscape.action(
        keyCode: 53, hasModifiers: false, hasMarkedText: false, hasActiveComposerPopover: false,
        voiceInputState: .idle, current: .botLink(botLink("bot-alpha"))
    ) == .leaveBotLink)
    #expect(FocusCycleEscape.action(
        keyCode: 53, hasModifiers: false, hasMarkedText: false, hasActiveComposerPopover: false,
        voiceInputState: .recording(targetKey: "bot-alpha", startedAt: Date()),
        current: .botLink(botLink("bot-alpha"))
    ) == .cancelRecording)
    #expect(FocusCycleEscape.action(
        keyCode: 53, hasModifiers: false, hasMarkedText: true, hasActiveComposerPopover: false,
        voiceInputState: .idle, current: .botLink(botLink("bot-alpha"))
    ) == nil)
}
