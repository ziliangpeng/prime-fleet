import Foundation
import Testing
@testable import FleetCore

// The `@` bot-mention popover (issue #107): the pure token parser, the
// filter/selection state machine (`BotMentionSession`), acceptance and Esc
// dismissal, and the view model's `activeBots` candidate list. All daemon
// interactions go through fakes; no real daemon is ever contacted.

// MARK: - Parser: which `@` token, if any, ends at the caret

@Test func mentionTokenAtStartOfText() {
    let token = BotMentionParser.activeToken(in: "@", cursorUTF16: 1)
    #expect(token == BotMentionToken(range: 0..<1, query: ""))
    let typed = BotMentionParser.activeToken(in: "@al", cursorUTF16: 3)
    #expect(typed == BotMentionToken(range: 0..<3, query: "al"))
    // The caret right on the `@` (nothing typed yet) is no token.
    #expect(BotMentionParser.activeToken(in: "@", cursorUTF16: 0) == nil)
}

@Test func mentionTokenAfterWhitespaceOrNewline() {
    // A space, a tab or a newline before the `@` all make it a live token.
    #expect(
        BotMentionParser.activeToken(in: "hello @be", cursorUTF16: 9)
            == BotMentionToken(range: 6..<9, query: "be")
    )
    #expect(
        BotMentionParser.activeToken(in: "hi\n@gamma", cursorUTF16: 9)
            == BotMentionToken(range: 3..<9, query: "gamma")
    )
    // Mid-sentence: the token still ends at the caret, the text after it is
    // untouched.
    #expect(
        BotMentionParser.activeToken(in: "tell @al to run", cursorUTF16: 8)
            == BotMentionToken(range: 5..<8, query: "al")
    )
}

@Test func mentionTokenInsideAWordOrEmailNeverTriggers() {
    // `foo@bar.com`: the `@` is inside a word, so no popover.
    #expect(BotMentionParser.activeToken(in: "foo@bar.com", cursorUTF16: 11) == nil)
    #expect(BotMentionParser.activeToken(in: "foo@ba", cursorUTF16: 6) == nil)
    // An `@` glued to an emoji counts as inside a word too (the code unit
    // before it — the emoji's low surrogate — is not whitespace).
    #expect(BotMentionParser.activeToken(in: "\u{1F642}@be", cursorUTF16: 5) == nil)
}

@Test func mentionTokenWithWhitespaceInTheQueryCloses() {
    // A space inside the query ends the token scan before the `@`, so the
    // popover closes (`@bot one` is prose, not a mention).
    #expect(BotMentionParser.activeToken(in: "@bot one", cursorUTF16: 8) == nil)
    // A newline inside the query does the same.
    #expect(BotMentionParser.activeToken(in: "@bot\none", cursorUTF16: 8) == nil)
}

@Test func mentionTokenHandlesCJKAndUTF16Offsets() {
    // CJK characters are one UTF-16 unit each; the offsets still line up.
    #expect(
        BotMentionParser.activeToken(in: "你好 @小", cursorUTF16: 5)
            == BotMentionToken(range: 3..<5, query: "小")
    )
    // An emoji inside the query is two UTF-16 units; the range covers them
    // whole and the query keeps the character.
    let emoji = BotMentionParser.activeToken(in: "你好 @\u{1F642}", cursorUTF16: 6)
    #expect(emoji == BotMentionToken(range: 3..<6, query: "\u{1F642}"))
    // An emoji before the `@` (after a space) does not break the scan.
    #expect(
        BotMentionParser.activeToken(in: "\u{1F642} @be", cursorUTF16: 6)
            == BotMentionToken(range: 3..<6, query: "be")
    )
}

@Test func mentionTokenClampsTheCaretOffset() {
    #expect(BotMentionParser.activeToken(in: "@be", cursorUTF16: 4) == nil)
    #expect(BotMentionParser.activeToken(in: "@be", cursorUTF16: -1) == nil)
    // One past the end (an empty trailing token) is in bounds.
    #expect(
        BotMentionParser.activeToken(in: "@be", cursorUTF16: 3)
            == BotMentionToken(range: 0..<3, query: "be")
    )
}

// MARK: - Session: filtering, selection

private let fakeBots: [BotMentionCandidate] = [
    BotMentionCandidate(name: "bot-alpha", isOnline: true),
    BotMentionCandidate(name: "bot-beta", isOnline: false),
    BotMentionCandidate(name: "bot-gamma", isOnline: true),
]

@Test func mentionSessionListsAllBotsOnBareAtSign() {
    var session = BotMentionSession()
    session.update(text: "@", cursorUTF16: 1, bots: fakeBots)
    #expect(session.isOpen)
    #expect(session.items == fakeBots)
    #expect(session.selectedIndex == 0)
    #expect(session.activeToken == BotMentionToken(range: 0..<1, query: ""))
}

@Test func mentionSessionFiltersCaseInsensitivelyInSidebarOrder() {
    var session = BotMentionSession()
    session.update(text: "@BE", cursorUTF16: 3, bots: fakeBots)
    #expect(session.items.map(\.name) == ["bot-beta"])

    session.update(text: "@GAMMA", cursorUTF16: 6, bots: fakeBots)
    #expect(session.items.map(\.name) == ["bot-gamma"])

    // A shared substring keeps the sidebar order (Pinned then Recent).
    session.update(text: "@ot", cursorUTF16: 3, bots: fakeBots)
    #expect(session.items.map(\.name) == ["bot-alpha", "bot-beta", "bot-gamma"])

    // No match: logically active but closed (Enter accepts nothing).
    session.update(text: "@zzz", cursorUTF16: 4, bots: fakeBots)
    #expect(!session.isOpen)
    #expect(session.items.isEmpty)
}

@Test func mentionSessionSelectionMovesClampedAndKeepsRowByName() {
    var session = BotMentionSession()
    session.update(text: "@", cursorUTF16: 1, bots: fakeBots)
    session.moveSelection(-1)
    #expect(session.selectedIndex == 0)
    session.moveSelection(10)
    #expect(session.selectedIndex == 2)
    session.moveSelection(-1)
    #expect(session.selectedIndex == 1)
    // A row click sets the selection, clamped like the keys.
    session.select(99)
    #expect(session.selectedIndex == 2)
    session.select(-3)
    #expect(session.selectedIndex == 0)

    // While the selected bot still matches, filtering keeps it selected…
    session.select(1)
    session.update(text: "@ot", cursorUTF16: 3, bots: fakeBots)
    #expect(session.selectedIndex == 1)
    // …and once it drops out, the selection resets to the top.
    session.update(text: "@ga", cursorUTF16: 3, bots: fakeBots)
    #expect(session.items.map(\.name) == ["bot-gamma"])
    #expect(session.selectedIndex == 0)
}

// MARK: - Session: acceptance

@Test func mentionAcceptAtEndOfTextAppendsWithSpace() {
    var session = BotMentionSession()
    session.update(text: "@al", cursorUTF16: 3, bots: fakeBots)
    session.moveSelection(0)
    let replacement = session.accept(in: "@al", cursorUTF16: 3)
    #expect(replacement == BotMentionReplacement(text: "@bot-alpha ", cursorUTF16: 11))
    #expect(!session.isOpen)
    #expect(session.activeToken == nil)
}

@Test func mentionAcceptMidSentenceKeepsTheRest() {
    var session = BotMentionSession()
    session.update(text: "hi @be there", cursorUTF16: 6, bots: fakeBots)
    let replacement = session.accept(in: "hi @be there", cursorUTF16: 6)
    // `@bot-beta ` replaces `@be`, the caret lands right after the inserted
    // space, and the rest of the sentence is untouched.
    #expect(replacement == BotMentionReplacement(text: "hi @bot-beta there", cursorUTF16: 13))
}

@Test func mentionAcceptWithExistingSpaceAvoidsDoubleSpace() {
    var session = BotMentionSession()
    // The caret is before the space that already follows the token.
    session.update(text: "@be rest", cursorUTF16: 3, bots: fakeBots)
    let replacement = session.accept(in: "@be rest", cursorUTF16: 3)
    #expect(replacement == BotMentionReplacement(text: "@bot-beta rest", cursorUTF16: 10))
    // At the very end of the text a space is appended (no double space
    // either, because nothing follows the token).
    session.update(text: "hi @be ", cursorUTF16: 6, bots: fakeBots)
    #expect(session.accept(in: "hi @be ", cursorUTF16: 6) == BotMentionReplacement(text: "hi @bot-beta ", cursorUTF16: 13))
}

@Test func mentionAcceptWithNothingOpenReturnsNil() {
    var session = BotMentionSession()
    #expect(session.accept(in: "@al", cursorUTF16: 3) == nil)
    session.update(text: "@zzz", cursorUTF16: 4, bots: fakeBots)
    #expect(!session.isOpen)
    #expect(session.accept(in: "@zzz", cursorUTF16: 4) == nil)
}

@Test func mentionAcceptFollowsTheLiveCaret() {
    // Issue #449: acceptance is guarded by the caret being in or at the end
    // of the token, so a stale caret elsewhere in the draft never accepts
    // into the token.
    var session = BotMentionSession()
    session.update(text: "hi @al there", cursorUTF16: 6, bots: fakeBots)
    #expect(session.isOpen)

    // The caret before the token: nothing to accept.
    #expect(session.accept(in: "hi @al there", cursorUTF16: 2) == nil)
    // The caret after the token (past "there"): nothing to accept.
    #expect(session.accept(in: "hi @al there", cursorUTF16: 12) == nil)

    // The caret at the token's end is the normal accept position…
    #expect(
        session.accept(in: "hi @al there", cursorUTF16: 6)
            == BotMentionReplacement(text: "hi @bot-alpha there", cursorUTF16: 14)
    )
    // …and a caret inside the token still accepts (the token is live).
    // (Re-update first: the earlier accept closed the session.)
    session.update(text: "hi @al there", cursorUTF16: 6, bots: fakeBots)
    #expect(
        session.accept(in: "hi @al there", cursorUTF16: 5)
            == BotMentionReplacement(text: "hi @bot-alpha there", cursorUTF16: 14)
    )
}

// MARK: - Session: Esc dismissal and re-trigger

@Test func mentionEscapeDismissesForTheTokenOnly() {
    var session = BotMentionSession()
    session.update(text: "@al", cursorUTF16: 3, bots: fakeBots)
    #expect(session.isOpen)

    // Esc dismisses the popover but keeps the text and the token.
    let escaped = session.escape()
    #expect(escaped)
    #expect(!session.isOpen)
    #expect(session.activeToken == BotMentionToken(range: 0..<3, query: "al"))
    // Re-updating with the same token keeps it dismissed; Enter, Tab and
    // clicks accept nothing.
    session.update(text: "@al", cursorUTF16: 3, bots: fakeBots)
    #expect(!session.isOpen)
    #expect(session.accept(in: "@al", cursorUTF16: 3) == nil)

    // Typing on changes the token and re-opens the popover.
    session.update(text: "@alp", cursorUTF16: 4, bots: fakeBots)
    #expect(session.isOpen)
    #expect(session.accept(in: "@alp", cursorUTF16: 4) == BotMentionReplacement(text: "@bot-alpha ", cursorUTF16: 11))

    // Esc on a closed popover is not consumed (the composer turns it into
    // its own unfocus).
    session.update(text: "no mention", cursorUTF16: 10, bots: fakeBots)
    let escapedAgain = session.escape()
    #expect(!escapedAgain)
}

// MARK: - View model: the candidate list

private func makeTempDir(_ prefix: String = "pf-mention") -> URL {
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

private final class FakeSessionLister: SessionLister, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [DaemonSessionInfo]

    init(sessions: [DaemonSessionInfo] = []) {
        self.sessions = sessions
    }

    func listSessions() async throws -> [DaemonSessionInfo] {
        lock.withLock { sessions }
    }
}

private final class FakeAttachedHandle: AttachedSessionHandle, @unchecked Sendable {
    func startDeliveringEvents() {}
    func detach() async {}
}

private final class FakeSessionAttacher: SessionAttacher, @unchecked Sendable {
    func attach(
        activeSessionId: String,
        resumeCursor: ResumeCursor?,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> AttachResult {
        AttachResult(
            snapshot: DaemonSnapshot(
                activeSessionId: activeSessionId,
                sessionFile: "/tmp/\(activeSessionId).jsonl",
                snapshot: .object([:]),
                messages: [],
                lastEventSequence: 1,
                lastEventGeneration: "g1",
                chunkCount: 1
            ),
            handle: FakeAttachedHandle()
        )
    }
}

@Test @MainActor func activeBotsListPinnedThenRecentOnBothTabs() async {
    let dir = makeTempDir()
    let fleetFile = writeFleetJSON(dir, botsJSON: #"""
        {"name": "bot-alpha", "sessionId": "s-alpha", "status": "active"},
        {"name": "bot-beta", "sessionId": "s-beta", "status": "active"},
        {"name": "bot-gamma", "sessionId": "s-gamma", "status": "active"},
    """#)

    let store = StateStore(url: dir.appendingPathComponent("state.json"))
    try! store.save(AppState(pinned: ["bot-alpha"]))

    // beta is the most recently active, gamma second; alpha has no live
    // session at all (it stays listed, offline).
    let lister = FakeSessionLister(sessions: [
        DaemonSessionInfo(
            activeSessionId: "s-gamma",
            sessionId: "s-gamma",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-01-01T00:00:00Z")
        ),
        DaemonSessionInfo(
            activeSessionId: "s-beta",
            sessionId: "s-beta",
            activity: "idle",
            hasLiveWorker: true,
            lastActivityAt: isoDate("2026-02-01T00:00:00Z")
        ),
    ])
    let vm = FleetViewModel(
        store: store,
        rosterService: RosterService(fleetFile: fleetFile, lister: lister),
        attacher: FakeSessionAttacher()
    )
    await vm.refreshNow()

    // Sidebar order: Pinned first, then Recent (newest activity first);
    // every row is a bot and carries its online state.
    #expect(vm.activeBots.map(\.key) == ["bot-alpha", "bot-beta", "bot-gamma"])
    #expect(vm.activeBots.allSatisfy { $0.kind == .bots })
    #expect(vm.activeBots.map(\.isOnline) == [false, true, true])

    // The same list is available while the Sessions tab is visible — the
    // mention popover works there too.
    vm.setVisibleList(.sessions)
    #expect(vm.activeBots.map(\.key) == ["bot-alpha", "bot-beta", "bot-gamma"])
}
