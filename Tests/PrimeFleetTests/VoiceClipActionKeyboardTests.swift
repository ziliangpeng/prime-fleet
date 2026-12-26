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
            in: window, keyCode: key, flags: flags, usesNativeTab: false,
            setAppFocus: { _ in }, focusState: focus,
            hasComposer: { true }, hasSidebar: { true }, hasSubagentTree: { false }, hasQuickReply: { true },
            activateVoiceButton: { micActivations += 1 }, voiceInputState: { .idle },
            cancelVoiceRecordingIfActive: { false }, exitSideQuestionIfActive: { false },
            canActivateVoiceClipAction: { enabled.contains($0) },
            activateVoiceClipAction: { activated.append($0) }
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
