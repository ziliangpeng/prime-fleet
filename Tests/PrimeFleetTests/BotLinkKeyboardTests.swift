import AppKit
import FleetCore
import Testing
@testable import PrimeFleet

// The bot-link keyboard route (issue #302): Tab enters the link family,
// Return / keypad Enter activate the focused link through the same VM
// selection operation a click uses, Esc returns to the composer, and a
// stale link swallows activation as a no-op. Mirrors the clip-action and
// activity-trace key monitor tests.

private func linkID(_ name: String, messageID: String = "fake-message") -> BotLinkFocusID {
    BotLinkFocusID(
        messageID: messageID,
        location: InlineLocation([0], .text),
        name: name,
        occurrence: 0
    )
}

@Suite @MainActor struct BotLinkKeyboardTests {
    @Test func tabEntersStepsThroughAndLeavesTheLinkFamily() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        let editor = ComposerTextView(frame: .init(x: 0, y: 0, width: 200, height: 100))
        window.contentView = editor
        try #require(window.makeFirstResponder(editor))
        defer { window.orderOut(nil) }

        let focus = WindowFocusState()
        let owner = UUID()
        let alpha = linkID("bot-alpha")
        let beta = BotLinkFocusID(
            messageID: "fake-message", location: InlineLocation([1], .item(0)),
            name: "bot-beta", occurrence: 0
        )
        focus.registerBotLinks(ownerID: owner, sessionID: "fake-session", links: [alpha, beta])
        var activatedNames: [String] = []
        var micActivations = 0

        func press(_ key: Int, _ flags: NSEvent.ModifierFlags = []) -> Bool {
            FocusCycleKeyMonitor.intercept(
                in: window, keyCode: key, flags: flags,
                windowState: .init(isMainWindowKey: true, hasAttachedSheet: false,
                                   hasAppKitModalWindow: false, isAppDialogBlocking: false),
                focusMode: .custom,
                setAppFocus: { _ in }, focusState: focus,
                hasComposer: { true }, hasSidebar: { true }, hasSubagentTree: { true },
                hasQuickReply: { false },
                activateVoiceButton: { micActivations += 1 }, voiceInputState: { .idle },
                cancelVoiceRecordingIfActive: { false }, exitSideQuestionIfActive: { false },
                canActivateVoiceClipAction: { _ in false },
                activateVoiceClipAction: { _ in },
                activateBotLink: { activatedNames.append($0) }
            )
        }

        // Composer → voice button → first link.
        #expect(press(48))
        #expect(focus.appFocus == .voiceButton)
        #expect(press(48))
        #expect(focus.focusedBotLink == alpha)
        #expect(window.firstResponder !== editor)

        // Tab steps to the second link, then exits to the subagent tree.
        #expect(press(48))
        #expect(focus.focusedBotLink == beta)
        #expect(press(48))
        #expect(focus.appFocus == .subagentTree)
        #expect(focus.focusedBotLink == nil)

        // Shift+Tab re-enters at the last link.
        #expect(press(48, .shift))
        #expect(focus.focusedBotLink == beta)
        #expect(press(48, .shift))
        #expect(focus.focusedBotLink == alpha)

        // Return and keypad Enter activate the focused link's bot by name.
        #expect(press(36))
        #expect(press(76))
        #expect(activatedNames == ["bot-alpha", "bot-alpha"])

        // Space is not bound to links: it passes through untouched.
        #expect(!press(49))
        #expect(activatedNames == ["bot-alpha", "bot-alpha"])
        #expect(micActivations == 0)
    }

    @Test func returnOnAFocusedLinkActivatesOnlyTheFocusedName() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        defer { window.orderOut(nil) }
        let focus = WindowFocusState()
        let owner = UUID()
        let alpha = linkID("bot-alpha")
        let beta = linkID("bot-beta")
        focus.registerBotLinks(ownerID: owner, sessionID: "fake-session", links: [alpha, beta])
        focus.focusBotLink(beta)
        var activatedNames: [String] = []

        let consumed = FocusCycleKeyMonitor.intercept(
            in: window, keyCode: 36, flags: [],
            windowState: .init(isMainWindowKey: true, hasAttachedSheet: false,
                               hasAppKitModalWindow: false, isAppDialogBlocking: false),
            focusMode: .custom,
            setAppFocus: { _ in }, focusState: focus,
            hasComposer: { true }, hasSidebar: { true }, hasSubagentTree: { false },
            hasQuickReply: { false },
            activateVoiceButton: {}, voiceInputState: { .idle },
            cancelVoiceRecordingIfActive: { false }, exitSideQuestionIfActive: { false },
            canActivateVoiceClipAction: { _ in false },
            activateVoiceClipAction: { _ in },
            activateBotLink: { activatedNames.append($0) }
        )
        #expect(consumed)
        #expect(activatedNames == ["bot-beta"])
    }

    @Test func staleFocusedLinkSwallowsReturnAndTabReEnters() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        let editor = ComposerTextView(frame: .init(x: 0, y: 0, width: 200, height: 100))
        window.contentView = editor
        try #require(window.makeFirstResponder(editor))
        defer { window.orderOut(nil) }
        let focus = WindowFocusState()
        let owner = UUID()
        let alpha = linkID("bot-alpha")
        focus.registerBotLinks(ownerID: owner, sessionID: "fake-session", links: [alpha])
        focus.focusBotLink(alpha)
        // The monitor's own move drops the AppKit editor when a link takes
        // the cycle; mirror that state (a live caret would reclaim focus).
        window.makeFirstResponder(nil)

        var activatedNames: [String] = []
        var focusMoves: [AppFocusTarget?] = []

        func press(_ key: Int, _ flags: NSEvent.ModifierFlags = []) -> Bool {
            FocusCycleKeyMonitor.intercept(
                in: window, keyCode: key, flags: flags,
                windowState: .init(isMainWindowKey: true, hasAttachedSheet: false,
                                   hasAppKitModalWindow: false, isAppDialogBlocking: false),
                focusMode: .custom,
                setAppFocus: { focusMoves.append($0) }, focusState: focus,
                hasComposer: { true }, hasSidebar: { true }, hasSubagentTree: { false },
                hasQuickReply: { false },
                activateVoiceButton: {}, voiceInputState: { .idle },
                cancelVoiceRecordingIfActive: { false }, exitSideQuestionIfActive: { false },
                canActivateVoiceClipAction: { _ in false },
                activateVoiceClipAction: { _ in },
                activateBotLink: { activatedNames.append($0) }
            )
        }

        // The bot left the sidebar: the transcript now reports no links, but
        // the stale focus still owns Return as a swallowed no-op.
        focus.registerBotLinks(ownerID: owner, sessionID: "fake-session", links: [])
        #expect(focus.focusedBotLink == alpha)
        #expect(press(36))
        #expect(press(76))
        #expect(activatedNames.isEmpty)

        // The next Tab re-enters at the first available stop (the composer).
        #expect(press(48))
        #expect(focusMoves == [.composer])
        #expect(focus.focusedBotLink == nil)
    }

    @Test func escapeOnAFocusedLinkReturnsToTheComposer() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        defer { window.orderOut(nil) }
        let focus = WindowFocusState()
        let owner = UUID()
        let alpha = linkID("bot-alpha")
        focus.registerBotLinks(ownerID: owner, sessionID: "fake-session", links: [alpha])
        focus.focusBotLink(alpha)
        var focusMoves: [AppFocusTarget?] = []
        var cancelCount = 0

        func press(_ key: Int) -> Bool {
            FocusCycleKeyMonitor.intercept(
                in: window, keyCode: key, flags: [],
                windowState: .init(isMainWindowKey: true, hasAttachedSheet: false,
                                   hasAppKitModalWindow: false, isAppDialogBlocking: false),
                focusMode: .custom,
                setAppFocus: { focusMoves.append($0) }, focusState: focus,
                hasComposer: { true }, hasSidebar: { true }, hasSubagentTree: { false },
                hasQuickReply: { false },
                activateVoiceButton: {}, voiceInputState: { .idle },
                cancelVoiceRecordingIfActive: {
                    cancelCount += 1
                    return true
                }, exitSideQuestionIfActive: { false },
                canActivateVoiceClipAction: { _ in false },
                activateVoiceClipAction: { _ in },
                activateBotLink: { _ in }
            )
        }

        #expect(press(53))
        #expect(focusMoves == [.composer])
        #expect(focus.focusedBotLink == nil)
        #expect(focus.appFocus == .composer)
        #expect(cancelCount == 0)

        // Without a composer (read-only child transcript), Esc falls to the
        // sidebar. Re-focus the link first.
        focus.focusBotLink(alpha)
        var movesWithoutComposer: [AppFocusTarget?] = []
        let consumed = FocusCycleKeyMonitor.intercept(
            in: window, keyCode: 53, flags: [],
            windowState: .init(isMainWindowKey: true, hasAttachedSheet: false,
                               hasAppKitModalWindow: false, isAppDialogBlocking: false),
            focusMode: .custom,
            setAppFocus: { movesWithoutComposer.append($0) }, focusState: focus,
            hasComposer: { false }, hasSidebar: { true }, hasSubagentTree: { false },
            hasQuickReply: { false },
            activateVoiceButton: {}, voiceInputState: { .idle },
            cancelVoiceRecordingIfActive: { false }, exitSideQuestionIfActive: { false },
            canActivateVoiceClipAction: { _ in false },
            activateVoiceClipAction: { _ in },
            activateBotLink: { _ in }
        )
        #expect(consumed)
        #expect(movesWithoutComposer == [.sidebar])
    }

    @Test func escapeExitsSideQuestionBeforeLeavingAFocusedLink() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        defer { window.orderOut(nil) }
        let focus = WindowFocusState()
        let owner = UUID()
        let alpha = linkID("bot-alpha")
        focus.registerBotLinks(ownerID: owner, sessionID: "fake-session", links: [alpha])
        focus.focusBotLink(alpha)
        var focusMoves: [AppFocusTarget?] = []
        var btwExits = 0

        func press(_ key: Int) -> Bool {
            FocusCycleKeyMonitor.intercept(
                in: window, keyCode: key, flags: [],
                windowState: .init(isMainWindowKey: true, hasAttachedSheet: false,
                                   hasAppKitModalWindow: false, isAppDialogBlocking: false),
                focusMode: .custom,
                setAppFocus: { focusMoves.append($0) }, focusState: focus,
                hasComposer: { true }, hasSidebar: { true }, hasSubagentTree: { false },
                hasQuickReply: { false },
                activateVoiceButton: {}, voiceInputState: { .idle },
                cancelVoiceRecordingIfActive: { false },
                exitSideQuestionIfActive: {
                    btwExits += 1
                    // Inline Side Question mode is active only for the first Esc.
                    return btwExits == 1
                },
                canActivateVoiceClipAction: { _ in false },
                activateVoiceClipAction: { _ in },
                activateBotLink: { _ in }
            )
        }

        // The first Esc exits inline Side Question (BTW) mode and keeps the
        // link focused: BTW exit (row 5) precedes leaving a focused link
        // (row 8) in the key monitor's order (issue #402).
        #expect(press(53))
        #expect(btwExits == 1)
        #expect(focus.focusedBotLink == alpha)
        #expect(focusMoves.isEmpty)

        // The second Esc probes Side Question mode again (now inactive),
        // then leaves the link for the composer.
        #expect(press(53))
        #expect(btwExits == 2)
        #expect(focus.focusedBotLink == nil)
        #expect(focusMoves == [.composer])
        #expect(focus.appFocus == .composer)
    }

    @Test func recordingEscapeStillCancelsBeforeLeavingALink() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        defer { window.orderOut(nil) }
        let focus = WindowFocusState()
        let owner = UUID()
        focus.registerBotLinks(ownerID: owner, sessionID: "fake-session", links: [linkID("bot-alpha")])
        focus.focusBotLink(linkID("bot-alpha"))
        var cancels = 0

        let consumed = FocusCycleKeyMonitor.intercept(
            in: window, keyCode: 53, flags: [],
            windowState: .init(isMainWindowKey: true, hasAttachedSheet: false,
                               hasAppKitModalWindow: false, isAppDialogBlocking: false),
            focusMode: .custom,
            setAppFocus: { _ in }, focusState: focus,
            hasComposer: { true }, hasSidebar: { true }, hasSubagentTree: { false },
            hasQuickReply: { false },
            activateVoiceButton: {},
            voiceInputState: { .recording(targetKey: "bot-alpha", startedAt: Date()) },
            cancelVoiceRecordingIfActive: {
                cancels += 1
                return true
            },
            exitSideQuestionIfActive: { false },
            canActivateVoiceClipAction: { _ in false },
            activateVoiceClipAction: { _ in },
            activateBotLink: { _ in }
        )
        #expect(consumed)
        #expect(cancels == 1)
        #expect(focus.focusedBotLink != nil)
    }

    @Test func quickSearchOpenLeavesLinkKeysAlone() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        defer { window.orderOut(nil) }
        let focus = WindowFocusState()
        let owner = UUID()
        focus.registerBotLinks(ownerID: owner, sessionID: "fake-session", links: [linkID("bot-alpha")])
        focus.focusBotLink(linkID("bot-alpha"))
        focus.isQuickSearchOpen = true
        var activatedNames: [String] = []

        func press(_ key: Int) -> Bool {
            FocusCycleKeyMonitor.intercept(
                in: window, keyCode: key, flags: [],
                windowState: .init(isMainWindowKey: true, hasAttachedSheet: false,
                                   hasAppKitModalWindow: false, isAppDialogBlocking: false),
                focusMode: .custom,
                setAppFocus: { _ in }, focusState: focus,
                hasComposer: { true }, hasSidebar: { true }, hasSubagentTree: { false },
                hasQuickReply: { false },
                activateVoiceButton: {}, voiceInputState: { .idle },
                cancelVoiceRecordingIfActive: { false }, exitSideQuestionIfActive: { false },
                canActivateVoiceClipAction: { _ in false },
                activateVoiceClipAction: { _ in },
                activateBotLink: { activatedNames.append($0) }
            )
        }

        #expect(!press(48))
        #expect(!press(36))
        #expect(!press(53))
        #expect(activatedNames.isEmpty)
    }

    @Test func quickSearchDismissRestoresTheFocusedLink() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        let editor = ComposerTextView(frame: .init(x: 0, y: 0, width: 200, height: 100))
        window.contentView = editor
        try #require(window.makeFirstResponder(editor))
        defer { window.orderOut(nil) }

        let focus = WindowFocusState()
        let owner = UUID()
        let alpha = linkID("bot-alpha")
        focus.registerBotLinks(ownerID: owner, sessionID: "fake-session", links: [alpha])
        focus.focusBotLink(alpha)
        var activatedNames: [String] = []

        func press(_ key: Int) -> Bool {
            FocusCycleKeyMonitor.intercept(
                in: window, keyCode: key, flags: [],
                windowState: .init(isMainWindowKey: true, hasAttachedSheet: false,
                                   hasAppKitModalWindow: false, isAppDialogBlocking: false),
                focusMode: .custom,
                setAppFocus: { _ in }, focusState: focus,
                hasComposer: { true }, hasSidebar: { true }, hasSubagentTree: { false },
                hasQuickReply: { false },
                activateVoiceButton: {}, voiceInputState: { .idle },
                cancelVoiceRecordingIfActive: { false }, exitSideQuestionIfActive: { false },
                canActivateVoiceClipAction: { _ in false },
                activateVoiceClipAction: { _ in },
                activateBotLink: { activatedNames.append($0) }
            )
        }

        // Opening quick search mirrors `MainWindowView.openQuickSearch`: the
        // `.botLink` app focus is snapshotted, then link focus is cleared
        // behind the overlay.
        let priorAppFocus = focus.appFocus
        try #require(priorAppFocus == .botLink(alpha))
        focus.clearBotLinkFocus()
        focus.appFocus = nil
        #expect(focus.focusedBotLink == nil)

        // Esc dismisses through the same pure logic the window uses; the
        // link is still in the live list, so it resolves back to the link.
        let resolution = QuickSearchFocusLogic.dismissTarget(
            priorAppFocus: priorAppFocus,
            wasVoiceButtonFocused: false,
            priorTraceControl: nil,
            hasRestorableFirstResponder: false,
            hasComposer: true,
            hasSidebar: true,
            hasSubagentTree: false,
            hasQuickReply: false,
            availableTraceControls: [],
            availableBotLinks: focus.botLinks
        )
        #expect(resolution == .appFocus(.botLink(alpha)))

        // The restore choreography from `restoreFocusAfterDismiss`: release
        // the overlay's AppKit editor, re-arm the live link focus (not just
        // `appFocus`, which the monitor clears as stale), and leave the
        // SwiftUI focus state alone.
        window.makeFirstResponder(nil)
        guard case let .appFocus(.botLink(linkID)) = resolution else { return }
        focus.focusBotLink(linkID)
        #expect(focus.focusedBotLink == alpha)
        #expect(focus.appFocus == .botLink(alpha))

        // The restored link owns Return again instead of swallowing it.
        #expect(press(36))
        #expect(activatedNames == ["bot-alpha"])
    }
}

@Suite @MainActor struct BotLinkFocusStateTests {
    @Test func registerFocusAndClearLifecycle() {
        let focus = WindowFocusState()
        let owner = UUID()
        let alpha = linkID("bot-alpha")

        // Without a registered transcript, focusing clears instead of
        // inventing an owner scope.
        focus.appFocus = .botLink(alpha)
        focus.focusBotLink(alpha)
        #expect(focus.focusedBotLink == nil)

        focus.registerBotLinks(ownerID: owner, sessionID: "fake-session", links: [alpha])
        focus.focusBotLink(alpha)
        #expect(focus.focusedBotLink == alpha)
        #expect(focus.appFocus == .botLink(alpha))

        focus.clearBotLinkFocus()
        #expect(focus.focusedBotLink == nil)
        #expect(focus.appFocus == nil)
        #expect(focus.botLinks == [alpha])
    }

    @Test func ownerOrSessionChangeClearsFocusEvenWithEqualIDs() {
        let focus = WindowFocusState()
        let alpha = linkID("bot-alpha")
        focus.registerBotLinks(ownerID: UUID(), sessionID: "fake-session", links: [alpha])
        focus.focusBotLink(alpha)

        // A root/child swap (new owner) or session switch with coinciding
        // message IDs never inherits the stale link focus.
        focus.registerBotLinks(ownerID: UUID(), sessionID: "fake-session", links: [alpha])
        #expect(focus.focusedBotLink == nil)
        focus.focusBotLink(alpha)
        focus.registerBotLinks(ownerID: UUID(), sessionID: "other-session", links: [alpha])
        #expect(focus.focusedBotLink == nil)
    }

    @Test func listChangeAloneKeepsTheStaleFocusSwallowRule() {
        let focus = WindowFocusState()
        let owner = UUID()
        let alpha = linkID("bot-alpha")
        focus.registerBotLinks(ownerID: owner, sessionID: "fake-session", links: [alpha])
        focus.focusBotLink(alpha)

        // The link disappeared from the rendered list but the transcript is
        // unchanged: focus survives as a swallowed no-op (clip-action rule).
        focus.registerBotLinks(ownerID: owner, sessionID: "fake-session", links: [])
        #expect(focus.focusedBotLink == alpha)
        #expect(focus.botLinks.isEmpty)
    }

    @Test func unregisterIsOwnershipGuarded() {
        let focus = WindowFocusState()
        let owner = UUID()
        focus.registerBotLinks(ownerID: owner, sessionID: "fake-session", links: [linkID("bot-alpha")])
        focus.focusBotLink(linkID("bot-alpha"))

        // An outgoing view must not wipe an incoming view's registration.
        focus.unregisterBotLinks(ownerID: UUID())
        #expect(focus.botLinks.count == 1)
        #expect(focus.focusedBotLink != nil)

        focus.unregisterBotLinks(ownerID: owner)
        #expect(focus.botLinks.isEmpty)
        #expect(focus.focusedBotLink == nil)
        #expect(focus.appFocus == nil)
    }

    @Test func keyboardScrollTargetSharesTheRowIdentity() {
        // Issue #401 scrolls to the focused link's row; issue #331 qualifies
        // row identity with the transcript epoch, issue #450 with the session.
        // Both the ForEach identity and the scroll target go through
        // `TranscriptRow.rowID`, so this pins them to each other: the scroll
        // must land on the row the list actually built, never the bare
        // message id.
        let message = AssistantMessageItem(id: "fake-message", text: "Hi", isFinal: true)
        let row = TranscriptRow(sessionId: "fake-session", epoch: 7, index: 3, item: .assistant(message))
        let link = linkID("bot-alpha", messageID: message.id)

        #expect(row.id == TranscriptRow.rowID(sessionId: "fake-session", epoch: 7, itemID: message.id))
        #expect(TranscriptRow.rowID(sessionId: "fake-session", epoch: 7, itemID: link.messageID) == row.id)
        // The qualification is real: another epoch is another row.
        #expect(TranscriptRow.rowID(sessionId: "fake-session", epoch: 8, itemID: link.messageID) != row.id)
    }

    @Test func rowIdentityDoesNotCrossSessionsOnCollidingItemIds() {
        // Issue #450: a fresh conversation model starts its id counter at
        // zero, so two sessions can mint the same item id ("0#user-1"
        // collided before). SwiftUI keeps per-row @State alive across an
        // id-equal row replacement, so the session must qualify the id.
        let message = AssistantMessageItem(id: "fake-message", text: "Hi", isFinal: true)
        let first = TranscriptRow(sessionId: "fake-session-a", epoch: 0, index: 0, item: .assistant(message))
        let second = TranscriptRow(sessionId: "fake-session-b", epoch: 0, index: 0, item: .assistant(message))

        #expect(first.id != second.id)
        #expect(first.id == TranscriptRow.rowID(sessionId: "fake-session-a", epoch: 0, itemID: "fake-message"))
        #expect(second.id == TranscriptRow.rowID(sessionId: "fake-session-b", epoch: 0, itemID: "fake-message"))
    }
}
