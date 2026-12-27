import AppKit
import FleetCore
import Testing
@testable import PrimeFleet

@Test @MainActor func tabAndReverseTabReachVoiceClipActionsWithoutFallingThroughToSend() throws {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                          styleMask: [.titled], backing: .buffered, defer: true)
    let editor = ComposerTextView(frame: .init(x: 0, y: 0, width: 200, height: 100))
    window.contentView = editor
    try #require(window.makeFirstResponder(editor))
    defer { window.orderOut(nil) }

    let focus = WindowFocusState()
    let first = VoiceClipAction.discard("fake-first-clip")
    let second = VoiceClipAction.discard("fake-second-clip")
    let busy = VoiceClipAction.discard("fake-busy-clip")
    let undo = VoiceClipAction.undoDiscard("fake-discarded-clip")
    focus.voiceClipActions = [first, busy, second, undo]
    var enabled: Set<VoiceClipAction> = [first, second, undo]
    var activated: [VoiceClipAction] = []
    var micActivations = 0
    var deliveredToComposer = 0

    func press(_ key: Int, _ flags: NSEvent.ModifierFlags = []) {
        let consumed = FocusCycleKeyMonitor.intercept(
            in: window, keyCode: key, flags: flags,
            windowState: .init(isMainWindowKey: true, hasAttachedSheet: false,
                               hasAppKitModalWindow: false, isAppDialogBlocking: false),
            focusMode: .custom,
            setAppFocus: { _ in }, focusState: focus,
            hasComposer: { true }, hasSidebar: { true }, hasSubagentTree: { false }, hasQuickReply: { true },
            activateVoiceButton: { micActivations += 1 }, voiceInputState: { .idle },
            cancelVoiceRecordingIfActive: { false }, exitSideQuestionIfActive: { false },
            canActivateVoiceClipAction: { enabled.contains($0) },
            activateVoiceClipAction: { activated.append($0) },
            activateBotLink: { _ in }
        )
        if !consumed && (key == 36 || key == 76) { deliveredToComposer += 1 }
        #expect(consumed)
    }

    press(48)
    #expect(focus.appFocus == .voiceButton)
    press(48)
    #expect(focus.appFocus == .quickReplyButton)
    press(48)
    #expect(focus.focusedVoiceClipAction == first)
    #expect(window.firstResponder !== editor)
    press(48)
    #expect(focus.focusedVoiceClipAction == second)
    press(48)
    #expect(focus.focusedVoiceClipAction == undo)
    press(48, .shift)
    #expect(focus.focusedVoiceClipAction == second)
    #expect(activated.isEmpty)

    press(36, .option)
    #expect(activated.isEmpty)
    press(36)
    #expect(activated == [second])
    // Repeat Return before or after the view reports the missing action.
    enabled.remove(second)
    press(36)
    focus.voiceClipActions = [first, busy, undo]
    press(36)
    #expect(activated == [second])
    press(48, .shift)
    #expect(focus.appFocus == .sidebar)
    press(48, .shift)
    #expect(focus.focusedVoiceClipAction == undo)
    press(49)
    #expect(activated == [second, undo])
    enabled.remove(undo)
    press(76)
    press(48)
    #expect(focus.appFocus == .composer)
    #expect(micActivations == 0 && deliveredToComposer == 0)
    #expect(activated == [second, undo])
}


@Test @MainActor func tabCycleReachesAndActivatesTheUnsentClipsDisclosure() throws {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                          styleMask: [.titled], backing: .buffered, defer: true)
    let editor = ComposerTextView(frame: .init(x: 0, y: 0, width: 200, height: 100))
    window.contentView = editor
    try #require(window.makeFirstResponder(editor))
    defer { window.orderOut(nil) }

    let focus = WindowFocusState()
    // Five fake unsent clips: the collapsed bar shows three rows, so the
    // Show-all disclosure is a Tab stop and Space/Return expand the list.
    let clips = (1...5).map { VoiceClipAction.discard("fake-unsent-clip-\($0)") }
    focus.voiceClipActions = clips
    let enabled: Set<VoiceClipAction> = Set(clips)
    var activated: [VoiceClipAction] = []
    var disclosureActivations = 0
    var expanded = false
    var disclosureAvailable = true
    let owner = UUID()
    func registerDisclosure() {
        focus.registerVoiceClipDisclosure(owner: owner, available: disclosureAvailable) {
            disclosureActivations += 1
            expanded.toggle()
        }
    }
    registerDisclosure()
    var micActivations = 0
    var deliveredToComposer = 0

    func press(_ key: Int, _ flags: NSEvent.ModifierFlags = []) {
        let consumed = FocusCycleKeyMonitor.intercept(
            in: window, keyCode: key, flags: flags,
            windowState: .init(isMainWindowKey: true, hasAttachedSheet: false,
                               hasAppKitModalWindow: false, isAppDialogBlocking: false),
            focusMode: .custom,
            setAppFocus: { _ in }, focusState: focus,
            hasComposer: { true }, hasSidebar: { true }, hasSubagentTree: { false }, hasQuickReply: { true },
            activateVoiceButton: { micActivations += 1 }, voiceInputState: { .idle },
            cancelVoiceRecordingIfActive: { false }, exitSideQuestionIfActive: { false },
            canActivateVoiceClipAction: { enabled.contains($0) },
            activateVoiceClipAction: { activated.append($0) },
            activateBotLink: { _ in }
        )
        if !consumed && (key == 36 || key == 49 || key == 76) { deliveredToComposer += 1 }
        #expect(consumed)
    }

    // Tab walks composer → voice button → OK quick reply → disclosure.
    press(48)
    #expect(focus.appFocus == .voiceButton)
    press(48)
    #expect(focus.appFocus == .quickReplyButton)
    press(48)
    #expect(focus.appFocus == .voiceClipDisclosure)
    #expect(focus.isVoiceClipDisclosureFocused)
    #expect(window.firstResponder !== editor)

    // Space expands, Return collapses, keypad Enter expands again.
    press(49)
    #expect(disclosureActivations == 1 && expanded)
    press(36)
    #expect(disclosureActivations == 2 && !expanded)
    press(76)
    #expect(disclosureActivations == 3 && expanded)

    // After expanding, Tab enters the first Discard; Shift+Tab returns to
    // the disclosure.
    press(48)
    #expect(focus.focusedVoiceClipAction == clips[0])
    press(48, .shift)
    #expect(focus.appFocus == .voiceClipDisclosure)

    // Esc on the focused disclosure leaves to the sidebar.
    press(53)
    #expect(focus.appFocus == .sidebar)

    // Walk back to the disclosure, then let the batch drop to the collapsed
    // limit: activation keys are swallowed without firing, and the next Tab
    // re-enters at the first stop.
    press(48)
    #expect(focus.appFocus == .composer)
    press(48)
    #expect(focus.appFocus == .voiceButton)
    press(48)
    #expect(focus.appFocus == .quickReplyButton)
    press(48)
    #expect(focus.appFocus == .voiceClipDisclosure)
    disclosureAvailable = false
    registerDisclosure()
    press(49)
    #expect(disclosureActivations == 3 && expanded)
    press(48)
    #expect(focus.appFocus == .composer)

    // Nothing ever fell through to the composer or the mic.
    #expect(micActivations == 0 && deliveredToComposer == 0 && activated.isEmpty)
}
