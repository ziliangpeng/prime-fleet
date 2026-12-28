import Foundation
import Testing
@testable import FleetCore

// Cross-tab quick search (`requirements/ui/sidebar/quick-search.md`,
// `requirements/ui/keyboard.md`).

private func makeTempDir(_ prefix: String = "pf-qs") -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeFleetJSON(_ dir: URL, botsJSON: String) -> FleetFile {
    let url = dir.appendingPathComponent("fleet/fleet.json")
    try! FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    let payload = "{\"version\": 1, \"bots\": [\(botsJSON)]}"
    try! Data(payload.utf8).write(to: url)
    return FleetFile(url: url)
}

private func isoDate(_ raw: String) -> Date {
    ISO8601DateFormatter().date(from: raw)!
}

private final class StaticSessionLister: SessionLister, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [DaemonSessionInfo]

    init(sessions: [DaemonSessionInfo]) {
        self.sessions = sessions
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        lock.withLock { sessions }
    }
}

private final class RecordingWakeSender: SessionSender, @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []
    private let opens = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    var openedPaths: [String] { lock.withLock { paths } }

    func waitForOpen() async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { [stream = opens.stream] in
                var events = stream.makeAsyncIterator()
                return await events.next() != nil
            }
            group.addTask {
                // Stall guard, not a timing budget (#500): the open event is
                // already event-driven; only this racing bound can false-fail
                // under hosted scheduling starvation. 55 s absorbs that tier.
                try? await Task.sleep(for: .seconds(55))
                return false
            }
            let opened = await group.next() == true
            group.cancelAll()
            return opened
        }
    }

    func send(activeSessionId: String, message: String, mode: SendMode) async throws {}

    func openSavedSession(sessionPath: String) async throws -> String {
        lock.withLock { paths.append(sessionPath) }
        opens.continuation.yield(())
        return "woken-live-id"
    }
}

private struct NoopAttachedHandle: AttachedSessionHandle {
    func startDeliveringEvents() {}
    func detach() async {}
}

private final class RecordingAttacher: SessionAttacher, @unchecked Sendable {
    private let lock = NSLock()
    private var activeIDs: [String] = []

    var attachedActiveIDs: [String] { lock.withLock { activeIDs } }

    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        lock.withLock { activeIDs.append(activeSessionId) }
        return AttachResult(
            snapshot: DaemonSnapshot(
                activeSessionId: activeSessionId,
                sessionFile: nil,
                snapshot: .object([:]),
                messages: [],
                lastEventSequence: 0,
                lastEventGeneration: "g0",
                chunkCount: 0
            ),
            handle: NoopAttachedHandle()
        )
    }
}

// MARK: - Matcher

@Test func matcherFiltersCaseInsensitivelyAcrossAllFourTabsAndRanksExactPrefixSubstring() {
    let entries = [
        SidebarEntry(kind: .bots, key: "bot-alpha", displayName: "bot-alpha"),
        SidebarEntry(kind: .sessions, key: "s-1", displayName: "Alpha Notes"),
        SidebarEntry(kind: .longRunning, key: "long-runner", displayName: "my-alpha-worker"),
        SidebarEntry(kind: .cron, key: "alpha", displayName: "alpha"),
        SidebarEntry(kind: .bots, key: "bot-beta", displayName: "bot-beta"),
    ]

    // Empty and whitespace-only queries return all entries in original order.
    #expect(QuickSearchMatcher.results(for: "", in: entries).map(\.listID) == entries.map(\.listID))
    #expect(QuickSearchMatcher.results(for: "   \n ", in: entries).map(\.listID) == entries.map(\.listID))

    // Case-insensitive query ranks exact -> prefix -> substring, keeping sidebar order within tiers.
    let matched = QuickSearchMatcher.results(for: "ALPHA", in: entries)
    #expect(matched.map(\.displayName) == [
        "alpha",            // exact (C)
        "Alpha Notes",      // prefix (S)
        "bot-alpha",        // substring (B)
        "my-alpha-worker",  // substring (L)
    ])

    // No match returns empty.
    #expect(QuickSearchMatcher.results(for: "nonexistent-xyz", in: entries).isEmpty)
}

// MARK: - State machine

@Test func quickSearchStateNavigationClampsAndQueryChangeResetsSelection() {
    let entries = [
        SidebarEntry(kind: .bots, key: "bot-a", displayName: "bot-a"),
        SidebarEntry(kind: .sessions, key: "s-1", displayName: "session-b"),
        SidebarEntry(kind: .cron, key: "cron-c", displayName: "cron-c"),
    ]

    var state = QuickSearchState()
    #expect(!state.isPresented)

    state.open(in: entries)
    #expect(state.isPresented)
    #expect(state.query.isEmpty)
    #expect(state.highlightedEntryID == entries[0].listID)

    state.moveSelection(1, in: entries)
    #expect(state.highlightedEntryID == entries[1].listID)
    state.moveSelection(10, in: entries)
    #expect(state.highlightedEntryID == entries[2].listID)
    state.moveSelection(-10, in: entries)
    #expect(state.highlightedEntryID == entries[0].listID)

    state.moveSelection(2, in: entries)
    state.setQuery("session", in: entries)
    #expect(state.highlightedEntryID == entries[1].listID)

    state.setQuery("zzz", in: entries)
    state.moveSelection(1, in: entries)
    #expect(state.highlightedEntryID == nil)
    #expect(state.selectedEntry(in: entries) == nil)

    state.dismiss()
    #expect(!state.isPresented)
    #expect(state.query.isEmpty)
    #expect(state.highlightedEntryID == nil)
}

@Test func quickSearchConfirmKeepsHighlightedIdentityBeforeRefreshReconciliation() {
    let alpha = SidebarEntry(kind: .bots, key: "bot-alpha", displayName: "bot-alpha")
    let beta = SidebarEntry(kind: .bots, key: "bot-beta", displayName: "bot-beta")
    let initial = [beta, alpha]
    var state = QuickSearchState()
    state.open(in: initial)
    state.setQuery("bot-", in: initial)
    state.moveSelection(1, in: initial)
    #expect(state.selectedEntry(in: initial)?.listID == alpha.listID)

    // The unlocked sidebar reversed before SwiftUI could reconcile the highlight.
    let refreshed = [alpha, beta]
    let oldIndex = state.results(in: initial).firstIndex { $0.listID == alpha.listID }!
    #expect(state.results(in: refreshed)[oldIndex].listID == beta.listID) // Old Return target.
    #expect(state.selectedEntry(in: refreshed)?.listID == alpha.listID)
    #expect(state.selectedEntry(in: [beta]) == nil) // A vanished row never activates its neighbor.

    state.reconcileSelection(in: refreshed)
    #expect(state.highlightedEntryID == alpha.listID)
    state.reconcileSelection(in: [beta])
    #expect(state.highlightedEntryID == beta.listID)
    state.reconcileSelection(in: [])
    #expect(state.highlightedEntryID == nil)
    state.reconcileSelection(in: [beta, alpha])
    #expect(state.highlightedEntryID == beta.listID)
}

// MARK: - Keyboard gating

@Test func keyLogicOpensOnBareFOutsideEditableFieldsAndCmdFAnywhere() {
    // Bare F outside editable text opens.
    #expect(QuickSearchKeyLogic.shouldOpen(
        charactersIgnoringModifiers: "f",
        commandPressed: false,
        shiftPressed: false,
        optionPressed: false,
        controlPressed: false,
        isRepeat: false,
        isEditableTextFocused: false,
        isModalPresented: false,
        isAlreadyOpen: false
    ))

    // Uppercase F (e.g. Caps Lock without Shift) still opens outside editable text.
    #expect(QuickSearchKeyLogic.shouldOpen(
        charactersIgnoringModifiers: "F",
        commandPressed: false,
        shiftPressed: false,
        optionPressed: false,
        controlPressed: false,
        isRepeat: false,
        isEditableTextFocused: false,
        isModalPresented: false,
        isAlreadyOpen: false
    ))

    // Bare F inside an editable field NEVER intercepts typing.
    #expect(!QuickSearchKeyLogic.shouldOpen(
        charactersIgnoringModifiers: "f",
        commandPressed: false,
        shiftPressed: false,
        optionPressed: false,
        controlPressed: false,
        isRepeat: false,
        isEditableTextFocused: true,
        isModalPresented: false,
        isAlreadyOpen: false
    ))

    // Shift+F, Option+F, Control+F do not open.
    #expect(!QuickSearchKeyLogic.shouldOpen(
        charactersIgnoringModifiers: "F",
        commandPressed: false,
        shiftPressed: true,
        optionPressed: false,
        controlPressed: false,
        isRepeat: false,
        isEditableTextFocused: false,
        isModalPresented: false,
        isAlreadyOpen: false
    ))
    #expect(!QuickSearchKeyLogic.shouldOpen(
        charactersIgnoringModifiers: "f",
        commandPressed: false,
        shiftPressed: false,
        optionPressed: true,
        controlPressed: false,
        isRepeat: false,
        isEditableTextFocused: false,
        isModalPresented: false,
        isAlreadyOpen: false
    ))

    // Exact Cmd+F opens even when an editable text control is focused.
    #expect(QuickSearchKeyLogic.shouldOpen(
        charactersIgnoringModifiers: "f",
        commandPressed: true,
        shiftPressed: false,
        optionPressed: false,
        controlPressed: false,
        isRepeat: false,
        isEditableTextFocused: true,
        isModalPresented: false,
        isAlreadyOpen: false
    ))

    // Cmd+Shift+F / Cmd+Option+F / Cmd+Control+F do not open.
    for (shift, option, control) in [(true, false, false), (false, true, false), (false, false, true)] {
        #expect(!QuickSearchKeyLogic.shouldOpen(
            charactersIgnoringModifiers: "f",
            commandPressed: true,
            shiftPressed: shift,
            optionPressed: option,
            controlPressed: control,
            isRepeat: false,
            isEditableTextFocused: false,
            isModalPresented: false,
            isAlreadyOpen: false
        ))
    }

    // Modal sheet, key repeat, and already-open all block opening.
    #expect(!QuickSearchKeyLogic.shouldOpen(
        charactersIgnoringModifiers: "f",
        commandPressed: true,
        shiftPressed: false,
        optionPressed: false,
        controlPressed: false,
        isRepeat: false,
        isEditableTextFocused: false,
        isModalPresented: true,
        isAlreadyOpen: false
    ))
    #expect(!QuickSearchKeyLogic.shouldOpen(
        charactersIgnoringModifiers: "f",
        commandPressed: false,
        shiftPressed: false,
        optionPressed: false,
        controlPressed: false,
        isRepeat: true,
        isEditableTextFocused: false,
        isModalPresented: false,
        isAlreadyOpen: false
    ))
    #expect(!QuickSearchKeyLogic.shouldOpen(
        charactersIgnoringModifiers: "f",
        commandPressed: true,
        shiftPressed: false,
        optionPressed: false,
        controlPressed: false,
        isRepeat: false,
        isEditableTextFocused: false,
        isModalPresented: false,
        isAlreadyOpen: true
    ))
}

@Test func overlayKeyActionsHandleNavigationConfirmDismissAndIME() {
    #expect(QuickSearchKeyLogic.overlayAction(
        keyCode: 126, charactersIgnoringModifiers: nil,
        commandPressed: false, shiftPressed: false, optionPressed: false, controlPressed: false,
        hasMarkedText: false
    ) == .moveUp)
    #expect(QuickSearchKeyLogic.overlayAction(
        keyCode: 125, charactersIgnoringModifiers: nil,
        commandPressed: false, shiftPressed: false, optionPressed: false, controlPressed: false,
        hasMarkedText: false
    ) == .moveDown)
    #expect(QuickSearchKeyLogic.overlayAction(
        keyCode: 36, charactersIgnoringModifiers: "\r",
        commandPressed: false, shiftPressed: false, optionPressed: false, controlPressed: false,
        hasMarkedText: false
    ) == .confirm)
    #expect(QuickSearchKeyLogic.overlayAction(
        keyCode: 76, charactersIgnoringModifiers: "\r",
        commandPressed: false, shiftPressed: false, optionPressed: false, controlPressed: false,
        hasMarkedText: false
    ) == .confirm)
    #expect(QuickSearchKeyLogic.overlayAction(
        keyCode: 53, charactersIgnoringModifiers: nil,
        commandPressed: false, shiftPressed: false, optionPressed: false, controlPressed: false,
        hasMarkedText: false
    ) == .dismiss)
    #expect(QuickSearchKeyLogic.overlayAction(
        keyCode: 48, charactersIgnoringModifiers: "\t",
        commandPressed: false, shiftPressed: false, optionPressed: false, controlPressed: false,
        hasMarkedText: false
    ) == .consumeNoOp)
    #expect(QuickSearchKeyLogic.overlayAction(
        keyCode: 3, charactersIgnoringModifiers: "f",
        commandPressed: true, shiftPressed: false, optionPressed: false, controlPressed: false,
        hasMarkedText: false
    ) == .consumeNoOp)

    // Typing 'f' passes through to the search TextField.
    #expect(QuickSearchKeyLogic.overlayAction(
        keyCode: 3, charactersIgnoringModifiers: "f",
        commandPressed: false, shiftPressed: false, optionPressed: false, controlPressed: false,
        hasMarkedText: false
    ) == nil)

    // Active IME composition owns Esc / Return / arrows / Tab.
    for code in [53, 36, 125, 126, 48] {
        #expect(QuickSearchKeyLogic.overlayAction(
            keyCode: code, charactersIgnoringModifiers: nil,
            commandPressed: false, shiftPressed: false, optionPressed: false, controlPressed: false,
            hasMarkedText: true
        ) == nil)
    }
}

// MARK: - FleetViewModel cross-tab search & selection/wake integration

@MainActor
@Test func viewModelAllSearchableEntriesCoversBSLCAndExcludesRetiredAndArchived() async throws {
    let dir = makeTempDir("pf-qs-vm-list")
    defer { try? FileManager.default.removeItem(at: dir) }

    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-long", "sessionId": "s-long", "status": "active", "labels": ["long-running"]},
        {"name": "bot-cron", "sessionId": "s-cron", "status": "active", "labels": ["cron"]},
        {"name": "bot-retired", "sessionId": "s-retired", "status": "retired"}
    """#)

    let sessions = [
        DaemonSessionInfo(activeSessionId: "w-alpha", sessionId: "s-alpha", hasLiveWorker: true, lastActivityAt: isoDate("2026-12-14T10:00:00Z")),
        DaemonSessionInfo(activeSessionId: "w-long", sessionId: "s-long", hasLiveWorker: true, lastActivityAt: isoDate("2026-12-14T09:00:00Z")),
        DaemonSessionInfo(activeSessionId: "w-cron", sessionId: "s-cron", hasLiveWorker: true, lastActivityAt: isoDate("2026-12-14T08:00:00Z")),
        DaemonSessionInfo(activeSessionId: "w-plain", sessionId: "s-plain", name: "plain-session", hasLiveWorker: true, lastActivityAt: isoDate("2026-12-14T11:00:00Z")),
        DaemonSessionInfo(activeSessionId: "w-arch", sessionId: "s-arch", name: "archived-session", lifecycle: "archived", hasLiveWorker: true, lastActivityAt: isoDate("2026-12-14T07:00:00Z")),
    ]

    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    let initial = AppState(sidebarList: .bots)
    try store.save(initial)

    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: StaticSessionLister(sessions: sessions)),
        attacher: RecordingAttacher(),
        sender: RecordingWakeSender()
    )
    defer { vm.stop() }
    await vm.refreshNow()

    let searchable = vm.allSearchableEntries
    // bot-long is projected into Bots below Recent (#516): its single result sits at
    // its Bots position (right after the native bot-alpha row), not in the L block.
    #expect(searchable.map(\.listID) == [
        SidebarEntryID(.bots, "bot-alpha"),
        SidebarEntryID(.longRunning, "bot-long"),
        SidebarEntryID(.sessions, "s-plain"),
        SidebarEntryID(.cron, "bot-cron"),
    ])
}

@MainActor
@Test func selectKeyInTabSwitchesAtomicallyTriggersWakeAndPreservesOtherUnread() async throws {
    let dir = makeTempDir("pf-qs-vm-select")
    defer { try? FileManager.default.removeItem(at: dir) }

    let t0 = isoDate("2026-12-14T10:00:00Z")
    let t1 = isoDate("2026-12-14T10:05:00Z")

    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-cron-a", "sessionId": "s-cron-a", "status": "active", "labels": ["cron"]},
        {"name": "bot-cron-b", "sessionId": "s-cron-b", "status": "active", "labels": ["cron"]}
    """#)

    let cronBFile = dir.appendingPathComponent("s-cron-b.jsonl")
    try Data().write(to: cronBFile)

    let sessions = [
        DaemonSessionInfo(activeSessionId: "w-alpha", sessionId: "s-alpha", hasLiveWorker: true, lastActivityAt: t0),
        DaemonSessionInfo(activeSessionId: "w-cron-a", sessionId: "s-cron-a", hasLiveWorker: true, lastActivityAt: t1),
        DaemonSessionInfo(
            activeSessionId: "",
            sessionId: "s-cron-b",
            hasLiveWorker: false,
            lastActivityAt: t1,
            sessionFile: cronBFile.path
        ),
    ]

    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    var initial = AppState(sidebarList: .bots)
    initial.selected = "bot-alpha"
    initial.lastSeenAt = ["bot-alpha": t0]
    initial.cronList = SidebarListState(
        lastSeenAt: ["bot-cron-a": t0, "bot-cron-b": t0],
        selected: "bot-cron-a"
    )
    try store.save(initial)

    final class InstantClock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_700_000_000)
        func now() -> Date { lock.withLock { date } }
        func advance(_ seconds: TimeInterval) {
            lock.withLock { date = date.addingTimeInterval(seconds) }
        }
    }
    let clock = InstantClock()
    let wakeSender = RecordingWakeSender()
    let attacher = RecordingAttacher()
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: StaticSessionLister(sessions: sessions)),
        attacher: attacher,
        sender: wakeSender,
        sessionPath: { dir.appendingPathComponent("\($0).jsonl").path },
        now: { clock.now() },
        sleep: { clock.advance($0) }
    )
    defer { vm.stop() }
    vm.setAppActive(true)
    await vm.refreshNow()

    #expect(vm.visibleList == .bots)
    #expect(vm.selectedEntry?.key == "bot-alpha")
    // Both cron bots start unread before switching.
    #expect(vm.tabCounts(for: .cron).attention == 2)

    // Selecting an unknown key is a safe no-op returning false.
    #expect(!vm.select(key: "does-not-exist", in: .cron))
    #expect(vm.visibleList == .bots)

    // Selecting offline bot-cron-b from B switches to C atomically:
    // - does NOT attach to or clear unread on bot-cron-a
    // - clears unread on bot-cron-b
    // - starts the existing dwell-wake path for offline bot-cron-b
    let ok = vm.select(key: "bot-cron-b", in: .cron)
    #expect(ok)
    #expect(vm.visibleList == .cron)
    #expect(vm.selectedEntry?.key == "bot-cron-b")
    #expect(!attacher.attachedActiveIDs.contains("w-cron-a"))
    #expect(vm.tabCounts(for: .cron).attention == 1)

    try #require(vm.isDwellingWake("bot-cron-b"))
    try #require(await wakeSender.waitForOpen())
    #expect(wakeSender.openedPaths == [cronBFile.path])

    // Persisted state records both the new tab and selection.
    let reloaded = store.load()
    #expect(reloaded.sidebarList == .cron)
    #expect(reloaded.cronList.selected == "bot-cron-b")
}


@MainActor
@Test func selectKeyInSameTabSelectsRowAndResetsSubagentChildView() async throws {
    let dir = makeTempDir("pf-qs-vm-same-tab")
    defer { try? FileManager.default.removeItem(at: dir) }

    let rootFile = dir.appendingPathComponent("s-alpha.jsonl").path
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "s-beta", "status": "active"}
    """#)

    let sessions = [
        DaemonSessionInfo(
            activeSessionId: "w-alpha",
            sessionId: "s-alpha",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-12-14T10:00:00Z"),
            sessionFile: rootFile
        ),
        DaemonSessionInfo(
            activeSessionId: "w-child",
            sessionId: "s-child",
            name: "worker-1",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-12-14T10:01:00Z"),
            rlmDepth: 1,
            parentSessionPath: rootFile,
            rlmChildId: "child-1"
        ),
        DaemonSessionInfo(
            activeSessionId: "w-beta",
            sessionId: "s-beta",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-12-14T09:00:00Z")
        ),
    ]

    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    var initial = AppState(sidebarList: .bots)
    initial.selected = "bot-alpha"
    try store.save(initial)

    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: StaticSessionLister(sessions: sessions)),
        attacher: RecordingAttacher(),
        sender: RecordingWakeSender()
    )
    defer { vm.stop() }
    await vm.refreshNow()

    // Navigate into a subagent child of bot-alpha.
    let childID = try #require(vm.selectedSubagentTree?.childNodes.first?.id)
    vm.selectSubagentNode(childID)
    #expect(vm.isViewingSubagentChild)

    // Selecting the already-selected root via quick search returns to the root conversation.
    #expect(vm.select(key: "bot-alpha", in: .bots))
    #expect(!vm.isViewingSubagentChild)
    #expect(vm.selectedEntry?.key == "bot-alpha")

    // Selecting another row on the same tab switches to it cleanly.
    #expect(vm.select(key: "bot-beta", in: .bots))
    #expect(vm.selectedEntry?.key == "bot-beta")
    #expect(store.load().selected == "bot-beta")
}

// MARK: - Focus restoration & cross-tab edge cases

@Test func focusLogicRestoresQuickReplyButtonVoiceTraceComposerAndFieldFallback() {
    let traceControl = ActivityTraceControlID.group("g-1")

    // Activity trace takes precedence while still registered.
    #expect(QuickSearchFocusLogic.dismissTarget(
        priorAppFocus: .activityTrace,
        wasVoiceButtonFocused: false,
        priorTraceControl: traceControl,
        hasRestorableFirstResponder: false,
        hasComposer: true,
        hasSidebar: true,
        hasSubagentTree: false,
        hasQuickReply: true,
        availableTraceControls: [traceControl]
    ) == .activityTrace(traceControl))

    // Gone trace control clears instead of restoring stale .activityTrace.
    #expect(QuickSearchFocusLogic.dismissTarget(
        priorAppFocus: .activityTrace,
        wasVoiceButtonFocused: false,
        priorTraceControl: traceControl,
        hasRestorableFirstResponder: false,
        hasComposer: true,
        hasSidebar: true,
        hasSubagentTree: false,
        hasQuickReply: true,
        availableTraceControls: []
    ) == .clear)

    // Voice button restores when composer is still present.
    #expect(QuickSearchFocusLogic.dismissTarget(
        priorAppFocus: .voiceButton,
        wasVoiceButtonFocused: true,
        priorTraceControl: nil,
        hasRestorableFirstResponder: false,
        hasComposer: true,
        hasSidebar: true,
        hasSubagentTree: false,
        hasQuickReply: true,
        availableTraceControls: []
    ) == .appFocus(.voiceButton))

    // OK quick reply button (PR #269) restores when available, clears when unavailable.
    #expect(QuickSearchFocusLogic.dismissTarget(
        priorAppFocus: .quickReplyButton,
        wasVoiceButtonFocused: false,
        priorTraceControl: nil,
        hasRestorableFirstResponder: false,
        hasComposer: true,
        hasSidebar: true,
        hasSubagentTree: false,
        hasQuickReply: true,
        availableTraceControls: []
    ) == .appFocus(.quickReplyButton))

    #expect(QuickSearchFocusLogic.dismissTarget(
        priorAppFocus: .quickReplyButton,
        wasVoiceButtonFocused: false,
        priorTraceControl: nil,
        hasRestorableFirstResponder: false,
        hasComposer: true,
        hasSidebar: true,
        hasSubagentTree: false,
        hasQuickReply: false,
        availableTraceControls: []
    ) == .clear)

    let undoAction = VoiceClipAction.undoDiscard("fake-clip")
    for available in [true, false] {
        #expect(QuickSearchFocusLogic.dismissTarget(
            priorAppFocus: .voiceClipAction(undoAction),
            wasVoiceButtonFocused: false,
            priorTraceControl: nil,
            hasRestorableFirstResponder: false,
            hasComposer: true,
            hasSidebar: true,
            hasSubagentTree: false,
            hasQuickReply: true,
            availableTraceControls: [],
            availableVoiceClipActions: available ? [undoAction] : []
        ) == (available ? .appFocus(.voiceClipAction(undoAction)) : .clear))
    }

    // A focused bot link (issue #302) restores while the live link list
    // still contains it, and clears once it disappeared.
    let link = BotLinkFocusID(
        messageID: "fake-message",
        location: InlineLocation([0], .text),
        name: "bot-alpha",
        occurrence: 0
    )
    for available in [true, false] {
        #expect(QuickSearchFocusLogic.dismissTarget(
            priorAppFocus: .botLink(link),
            wasVoiceButtonFocused: false,
            priorTraceControl: nil,
            hasRestorableFirstResponder: false,
            hasComposer: true,
            hasSidebar: true,
            hasSubagentTree: false,
            hasQuickReply: true,
            availableTraceControls: [],
            availableBotLinks: available ? [link] : []
        ) == (available ? .appFocus(.botLink(link)) : .clear))
    }

    // Non-composer TextField (BTW / subagent filter) restores via firstResponder fallback.
    #expect(QuickSearchFocusLogic.dismissTarget(
        priorAppFocus: nil,
        wasVoiceButtonFocused: false,
        priorTraceControl: nil,
        hasRestorableFirstResponder: true,
        hasComposer: true,
        hasSidebar: true,
        hasSubagentTree: true,
        hasQuickReply: true,
        availableTraceControls: []
    ) == .firstResponder)

    // Confirm focus resolution: composer if opened from composer, else sidebar if visible, else composer, else nil.
    #expect(QuickSearchFocusLogic.confirmTarget(priorAppFocus: .composer, hasComposer: true, hasSidebar: true) == .composer)
    #expect(QuickSearchFocusLogic.confirmTarget(priorAppFocus: .sidebar, hasComposer: true, hasSidebar: true) == .sidebar)
    #expect(QuickSearchFocusLogic.confirmTarget(priorAppFocus: .quickReplyButton, hasComposer: true, hasSidebar: true) == .sidebar)
    #expect(QuickSearchFocusLogic.confirmTarget(priorAppFocus: .quickReplyButton, hasComposer: true, hasSidebar: false) == .composer)
    #expect(QuickSearchFocusLogic.confirmTarget(priorAppFocus: .voiceButton, hasComposer: false, hasSidebar: false) == nil)
}

@Test func focusLogicSkipsTheUnmountedComposerEditorWhileRecording() {
    // The recording strip replaces the composer editor (issue #429): the
    // mic / Stop slot stays mounted and still restores; the composer stop
    // does not restore or take confirm focus while recording.
    #expect(QuickSearchFocusLogic.dismissTarget(
        priorAppFocus: .voiceButton,
        wasVoiceButtonFocused: true,
        priorTraceControl: nil,
        hasRestorableFirstResponder: false,
        hasComposer: true,
        hasComposerEditor: false,
        hasSidebar: true,
        hasSubagentTree: false,
        hasQuickReply: false,
        availableTraceControls: []
    ) == .appFocus(.voiceButton))
    #expect(QuickSearchFocusLogic.dismissTarget(
        priorAppFocus: .composer,
        wasVoiceButtonFocused: false,
        priorTraceControl: nil,
        hasRestorableFirstResponder: false,
        hasComposer: true,
        hasComposerEditor: false,
        hasSidebar: true,
        hasSubagentTree: false,
        hasQuickReply: false,
        availableTraceControls: []
    ) == .clear)
    #expect(QuickSearchFocusLogic.confirmTarget(priorAppFocus: .composer, hasComposer: true, hasComposerEditor: false, hasSidebar: true) == .sidebar)
}

@MainActor
@Test func searchableEntriesExcludeSubagentsAndCrossTabJumpMarksOutgoingSeenAndResetsChildView() async throws {
    let dir = makeTempDir("pf-qs-vm-cross-subagent")
    defer { try? FileManager.default.removeItem(at: dir) }

    let t0 = isoDate("2026-12-14T10:00:00Z")
    let t1 = isoDate("2026-12-14T10:05:00Z")
    let rootFile = dir.appendingPathComponent("s-alpha.jsonl").path
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-cron", "sessionId": "s-cron", "status": "active", "labels": ["cron"]}
    """#)

    let sessions = [
        DaemonSessionInfo(
            activeSessionId: "w-alpha",
            sessionId: "s-alpha",
            hasLiveWorker: true,
            lastActivityAt: t1,
            sessionFile: rootFile
        ),
        DaemonSessionInfo(
            activeSessionId: "w-child",
            sessionId: "s-child",
            name: "worker-subagent",
            hasLiveWorker: true,
            lastActivityAt: t1,
            rlmDepth: 1,
            parentSessionPath: rootFile,
            rlmChildId: "child-1"
        ),
        DaemonSessionInfo(
            activeSessionId: "w-cron",
            sessionId: "s-cron",
            hasLiveWorker: true,
            lastActivityAt: t0
        ),
    ]

    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    var initial = AppState(sidebarList: .bots)
    initial.selected = "bot-alpha"
    initial.lastSeenAt = ["bot-alpha": t0]
    try store.save(initial)

    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: StaticSessionLister(sessions: sessions)),
        attacher: RecordingAttacher(),
        sender: RecordingWakeSender(),
        now: { t1 }
    )
    defer { vm.stop() }
    await vm.refreshNow()

    // Subagent child sessions are never included in allSearchableEntries.
    #expect(vm.allSearchableEntries.map(\.listID) == [
        SidebarEntryID(.bots, "bot-alpha"),
        SidebarEntryID(.cron, "bot-cron"),
    ])

    // Enter a subagent child on Bots, then jump cross-tab to Cron via quick search.
    let childID = try #require(vm.selectedSubagentTree?.childNodes.first?.id)
    vm.selectSubagentNode(childID)
    #expect(vm.isViewingSubagentChild)

    #expect(vm.select(key: "bot-cron", in: .cron))
    #expect(vm.visibleList == .cron)
    #expect(vm.selectedEntry?.key == "bot-cron")
    #expect(!vm.isViewingSubagentChild)

    // Outgoing row bot-alpha was marked seen before switching tabs, so a refresh does not mark it unread.
    await vm.refreshNow()
    #expect(vm.tabCounts(for: .bots).attention == 0)
    #expect(store.load().lastSeenAt["bot-alpha"] == t1)
}
