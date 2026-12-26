import AppKit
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
