import AppKit
import FleetCore
import Testing
@testable import PrimeFleet

@Suite @MainActor struct FocusCycleKeyMonitorTests {
    @Test(arguments: [false, true])
    func fullKeyboardAccessPassesTabToTheSystemWithoutRebirth(keyboardNavigation: Bool) {
        let mode = FocusCycleKeyMonitor.FocusMode(
            fullKeyboardAccess: true, keyboardNavigation: keyboardNavigation, hasRebirthAction: false
        )
        #expect(action([], in: mode) == .passThrough)
        #expect(action(.shift, in: mode) == .passThrough)
        #expect(action(.capsLock, in: mode) == .passThrough)
        #expect(action([.shift, .capsLock], in: mode) == .passThrough)
    }

    @Test(arguments: [false, true])
    func disablingFullKeyboardAccessRestoresCustomTraversal(keyboardNavigation: Bool) {
        let mode = FocusCycleKeyMonitor.FocusMode(
            fullKeyboardAccess: false, keyboardNavigation: keyboardNavigation, hasRebirthAction: false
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
            fullKeyboardAccess: false, keyboardNavigation: true, hasRebirthAction: true
        )
        let accessibility = FocusCycleKeyMonitor.FocusMode(
            fullKeyboardAccess: true, keyboardNavigation: true, hasRebirthAction: true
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

    @Test func tabDuringRecordingSkipsTheUnmountedComposerEditor() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        defer { window.orderOut(nil) }
        let focus = WindowFocusState()
        focus.appFocus = .sidebar
        var focusMoves: [AppFocusTarget?] = []

        func intercept(_ key: Int, _ flags: NSEvent.ModifierFlags = []) -> Bool {
            FocusCycleKeyMonitor.intercept(
                in: window, keyCode: key, flags: flags,
                windowState: .init(isMainWindowKey: true, hasAttachedSheet: false,
                                   hasAppKitModalWindow: false, isAppDialogBlocking: false),
                focusMode: .custom,
                setAppFocus: { focusMoves.append($0) }, focusState: focus,
                hasComposer: { true }, hasComposerEditor: { false },
                hasSidebar: { true }, hasSubagentTree: { false }, hasQuickReply: { false },
                activateVoiceButton: { },
                voiceInputState: { .recording(targetKey: "bot-alpha", startedAt: Date()) },
                cancelVoiceRecordingIfActive: { false }, exitSideQuestionIfActive: { false },
                canActivateVoiceClipAction: { _ in false }, activateVoiceClipAction: { _ in }, activateBotLink: { _ in }
            )
        }

        // The first Tab from the sidebar lands on the mounted Stop slot
        // (issue #429), not on the unmounted composer editor; Shift+Tab
        // from the Stop slot reaches the sidebar.
        #expect(intercept(48))
        #expect(focusMoves == [.voiceButton])
        focus.isVoiceButtonFocused = true
        focus.appFocus = .voiceButton
        #expect(intercept(48, [.shift]))
        #expect(focusMoves == [.voiceButton, .sidebar])
    }

    @Test func escapeFallbacksNeverTargetTheUnmountedComposerEditor() throws {
        // #436: no focus fallback may land on the composer editor while it
        // is unmounted. In production Escape during a recording cancels the
        // recording first (FocusCycleEscape.action), so these fallback arms
        // are defense-in-depth; this test pins their rule directly — with
        // neither sidebar nor editor present, focus clears instead of
        // moving to the absent editor, and with the sidebar present the
        // escape lands on the sidebar.
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        defer { window.orderOut(nil) }
        let focus = WindowFocusState()
        var hasSidebar = false
        var focusMoves: [AppFocusTarget?] = []

        func intercept() -> Bool {
            FocusCycleKeyMonitor.intercept(
                in: window, keyCode: 53, flags: [],
                windowState: .init(isMainWindowKey: true, hasAttachedSheet: false,
                                   hasAppKitModalWindow: false, isAppDialogBlocking: false),
                focusMode: .custom,
                setAppFocus: { focusMoves.append($0) }, focusState: focus,
                hasComposer: { true }, hasComposerEditor: { false },
                hasSidebar: { hasSidebar }, hasSubagentTree: { false }, hasQuickReply: { false },
                activateVoiceButton: { },
                voiceInputState: { .idle },
                cancelVoiceRecordingIfActive: { false }, exitSideQuestionIfActive: { false },
                canActivateVoiceClipAction: { _ in false }, activateVoiceClipAction: { _ in }, activateBotLink: { _ in }
            )
        }

        // Leaving the voice button with no sidebar and no mounted editor
        // clears focus; it never moves to the unmounted editor.
        focus.isVoiceButtonFocused = true
        focus.appFocus = .voiceButton
        #expect(intercept())
        #expect(focusMoves == [nil])
        #expect(!focus.isVoiceButtonFocused)

        // With the sidebar present, the same escape lands on the sidebar.
        hasSidebar = true
        focus.isVoiceButtonFocused = true
        focus.appFocus = .voiceButton
        focusMoves.removeAll()
        #expect(intercept())
        #expect(focusMoves == [.sidebar])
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
