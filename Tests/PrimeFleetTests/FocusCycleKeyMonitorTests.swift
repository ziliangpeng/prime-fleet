import AppKit
import FleetCore
import Testing
@testable import PrimeFleet

@Suite @MainActor struct FocusCycleKeyMonitorTests {
    @Test(arguments: [false, true])
    func fullKeyboardAccessPassesTabToTheSystemWithoutRebirth(keyboardNavigation: Bool) {
        let mode = FocusCycleKeyMonitor.FocusMode(
            fullKeyboardAccess: true, keyboardNavigation: keyboardNavigation, hasRebirthButton: false
        )
        #expect(action([], in: mode) == .passThrough)
        #expect(action(.shift, in: mode) == .passThrough)
        #expect(action(.capsLock, in: mode) == .passThrough)
        #expect(action([.shift, .capsLock], in: mode) == .passThrough)
    }

    @Test(arguments: [false, true])
    func disablingFullKeyboardAccessRestoresCustomTraversal(keyboardNavigation: Bool) {
        let mode = FocusCycleKeyMonitor.FocusMode(
            fullKeyboardAccess: false, keyboardNavigation: keyboardNavigation, hasRebirthButton: false
        )
        #expect(action([], in: mode) == .custom(.plain))
        #expect(action(.capsLock, in: mode) == .custom(.plain))
        #expect(action([.shift, .capsLock], in: mode) == .custom(.shift))
        #expect(action([.control, .capsLock], in: mode) == nil)
        #expect(action(.option, in: mode) == nil)
        #expect(action(.command, in: mode) == nil)
    }

    @Test func fullKeyboardAccessTakesPriorityOverTheRebirthKeyViewLoop() {
        let rebirth = FocusCycleKeyMonitor.FocusMode(
            fullKeyboardAccess: false, keyboardNavigation: true, hasRebirthButton: true
        )
        let accessibility = FocusCycleKeyMonitor.FocusMode(
            fullKeyboardAccess: true, keyboardNavigation: true, hasRebirthButton: true
        )
        #expect(action([], in: rebirth) == .rebirthKeyView(.plain))
        #expect(action(.shift, in: rebirth) == .rebirthKeyView(.shift))
        #expect(action([], in: accessibility) == .passThrough)
        #expect(action(.shift, in: accessibility) == .passThrough)
    }

    @Test func localEditorsKeepTab() {
        #expect(action([], in: .custom, hasMarkedText: true) == .passThrough)
        #expect(action([], in: .custom, hasActiveComposerPopover: true) == .passThrough)
    }

    @Test func fullKeyboardAccessReadsTheAccessibilityPreference() {
        for value in [false, true] {
            let actual = FocusCycleKeyMonitor.readFullKeyboardAccess { key, domain in
                #expect(key == "keyboardAccessEnabled")
                #expect(domain == "com.apple.universalaccess")
                return value
            }
            #expect(actual == value)
        }
    }

    @Test func interceptLeavesTabAndMicActivationToFullKeyboardAccess() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        let editor = ComposerTextView(frame: .init(x: 0, y: 0, width: 200, height: 100))
        window.contentView = editor
        try #require(window.makeFirstResponder(editor))
        defer { window.orderOut(nil) }
        let focus = WindowFocusState()
        var focusMoves: [AppFocusTarget?] = []
        var micActivations = 0

        func intercept(_ key: Int, _ flags: NSEvent.ModifierFlags = [], in mode: FocusCycleKeyMonitor.FocusMode) -> Bool {
            FocusCycleKeyMonitor.intercept(
                in: window, keyCode: key, flags: flags,
                windowState: .init(isMainWindowKey: true, hasAttachedSheet: false,
                                   hasAppKitModalWindow: false, isAppDialogBlocking: false),
                focusMode: mode,
                setAppFocus: { focusMoves.append($0) }, focusState: focus,
                hasComposer: { true }, hasSidebar: { true }, hasSubagentTree: { false }, hasQuickReply: { false },
                activateVoiceButton: { micActivations += 1 }, voiceInputState: { .idle },
                cancelVoiceRecordingIfActive: { false }, exitSideQuestionIfActive: { false },
                canActivateVoiceClipAction: { _ in false }, activateVoiceClipAction: { _ in }, activateBotLink: { _ in }
            )
        }

        #expect(!intercept(48, in: .fullKeyboardAccess))
        #expect(!intercept(48, [.shift, .capsLock], in: .fullKeyboardAccess))
        #expect(window.firstResponder === editor)
        #expect(focusMoves.isEmpty)

        #expect(intercept(48, in: .custom))
        #expect(focusMoves == [.voiceButton])
        #expect(focus.isVoiceButtonFocused)
        #expect(!intercept(49, in: .fullKeyboardAccess))
        #expect(micActivations == 0)

        #expect(!intercept(49, [.option, .capsLock], in: .custom))
        #expect(micActivations == 0)
        #expect(intercept(49, .capsLock, in: .custom))
        #expect(micActivations == 1)
    }

    private func action(
        _ flags: NSEvent.ModifierFlags,
        in mode: FocusCycleKeyMonitor.FocusMode,
        hasMarkedText: Bool = false,
        hasActiveComposerPopover: Bool = false
    ) -> FocusCycleKeyMonitor.TabAction? {
        FocusCycleKeyMonitor.tabAction(
            keyCode: 48,
            flags: flags,
            focusMode: mode,
            hasMarkedText: hasMarkedText,
            hasActiveComposerPopover: hasActiveComposerPopover
        )
    }
}
