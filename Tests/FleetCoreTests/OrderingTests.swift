import Foundation
import Testing
@testable import FleetCore

@Test(arguments: [true, false]) func sidebarVisibilityRoundTrips(visible: Bool) throws {
    var state = AppState()
    state.sidebarVisible = visible
    let data = try JSONEncoder().encode(state)
    #expect(try JSONDecoder().decode(AppState.self, from: data) == state)
}

@Test func sidebarVisibilityIsOptionalInOlderState() throws {
    let data = Data(#"{"version":2,"bots":{"pinned":["bot-alpha"]}}"#.utf8)
    let state = try JSONDecoder().decode(AppState.self, from: data)
    #expect(state.sidebarVisible == nil)
    #expect(state.pinned == ["bot-alpha"])
    let encoded = try JSONEncoder().encode(state)
    let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    #expect(object["sidebarVisible"] == nil)
}

// Ordering rules from requirements/ui/sidebar.md.

private func date(_ s: String) -> Date {
    ISO8601DateFormatter().date(from: s)!
}

private func names(_ entries: [SidebarEntry]) -> [String] {
    entries.map(\.key)
}

private func bot(_ key: String, _ lastActivityAt: Date?) -> SidebarEntry {
    SidebarEntry(kind: .bots, key: key, lastActivityAt: lastActivityAt)
}

@Test func fixedBotsPartitionNativeRowsInPreferenceOrder() {
    let entries = [
        bot("bot-alpha", date("2026-01-02T00:00:00Z")),
        bot("bot-beta", nil),
        bot("bot-pinned", nil),
        SidebarEntry(kind: .bots, key: "bot-gamma", displayName: "bot-display"),
        SidebarEntry(kind: .sessions, key: "session-fake", displayName: "bot-missing"),
        SidebarEntry(kind: .bots, key: ""),
    ]
    let state = SidebarListState(pinned: ["bot-beta", "bot-pinned"])
    let sections = orderSidebar(entries, state: state, staff: StaffRoster(flat: [
        "", "bot-beta", "bot-alpha", "bot-beta", "bot-missing", "BOT-GAMMA", "bot-display", "session-fake",
    ]))
    #expect(names(sections.fixed) == ["bot-beta", "bot-alpha"])
    #expect(names(sections.pinned) == ["bot-pinned"])
    #expect(names(sections.recent) == ["", "bot-gamma", "session-fake"])
    #expect(Set(sections.presentedEntries().map(\.listID)).count == entries.count)

    let baseline = orderSidebar(entries, state: state)
    #expect(baseline.fixed.isEmpty)
    #expect(names(baseline.pinned) == ["bot-beta", "bot-pinned"])
    #expect(names(baseline.recent) == ["bot-alpha", "", "bot-gamma", "session-fake"])
    #expect(orderSidebar(entries, state: state, staff: StaffRoster(flat: ["bot-missing"])) == baseline)
}

@Test func fixedBotNamesRequireAStringArray() throws {
    let suite = "local.prime-fleet.test.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let key = "fixedBotNames"
    #expect(loadFixedBotNames(from: defaults).isEmpty)
    defaults.set("bot-alpha", forKey: key)
    #expect(loadFixedBotNames(from: defaults).isEmpty)
    defaults.set(["bot-alpha", 42] as [Any], forKey: key)
    #expect(loadFixedBotNames(from: defaults).isEmpty)
    defaults.set(["bot-beta", "bot-alpha"], forKey: key)
    #expect(loadFixedBotNames(from: defaults) == ["bot-beta", "bot-alpha"])
}

@Test func pinnedFollowUserOrderNotInputOrder() {
    let bots = [
        bot("bot-alpha", date("2026-01-01T00:02:00Z")),
        bot("bot-beta", date("2026-01-02T00:01:00Z")),
        bot("bot-gamma", date("2026-01-03T00:00:00Z")),
    ]
    var state = AppState()
    state.pinned = ["bot-gamma", "bot-alpha"]
    let sections = orderSidebar(bots, state: state.listState(.bots))
    #expect(names(sections.pinned) == ["bot-gamma", "bot-alpha"])
}

@Test func duplicateKeysDoNotTrap() {
    // A roster glitch that yields two rows with one key must not crash the
    // sidebar (`Dictionary(uniqueKeysWithValues:)` would trap).
    let bots = [
        bot("bot-alpha", date("2026-01-02T00:00:00Z")),
        bot("bot-alpha", date("2026-01-01T00:00:00Z")),
        bot("bot-beta", date("2026-01-03T00:00:00Z")),
    ]
    let sections = orderSidebar(bots, state: SidebarListState())
    // No trap; Recent keeps every row (the key map is only for Pinned).
    #expect(names(sections.recent) == ["bot-beta", "bot-alpha", "bot-alpha"])

    // A pinned duplicate key maps to exactly one row (first wins).
    var state = SidebarListState()
    state.pin("bot-alpha")
    let pinned = orderSidebar(bots, state: state)
    #expect(names(pinned.pinned) == ["bot-alpha"])
    #expect(names(pinned.recent) == ["bot-beta"])
}

@Test func pinnedNameWithoutActiveBotIsNotShown() {
    let bots = [bot("bot-alpha", nil)]
    var state = AppState()
    state.pinned = ["bot-retired", "bot-alpha"]
    let sections = orderSidebar(bots, state: state.listState(.bots))
    #expect(names(sections.pinned) == ["bot-alpha"])
    #expect(sections.recent.isEmpty)
}

@Test func unlockedPinsFollowRecentOrderWithoutChangingSavedState() {
    let timestamp = date("2026-01-02T00:00:00Z")
    let bots = [
        bot("bot-bravo", nil),
        bot("bot-alpha", nil),
        bot("bot-delta", timestamp),
        bot("bot-charlie", timestamp),
        bot("bot-echo", date("2026-01-03T00:00:00Z")),
        bot("bot-unpinned", date("2026-01-04T00:00:00Z")),
    ]
    let state = SidebarListState(
        pinned: ["bot-bravo", "bot-absent", "bot-delta", "bot-echo", "bot-alpha", "bot-charlie"],
        lastSentAt: ["bot-bravo": date("2026-02-01T00:00:00Z")],
        lastSeenAt: ["bot-delta": date("2026-02-02T00:00:00Z")],
        selected: "bot-alpha",
        pinnedOrderLocked: false
    )
    let saved = state
    let expected = ["bot-echo", "bot-charlie", "bot-delta", "bot-alpha", "bot-bravo"]
    let sections = orderSidebar(bots, state: state)
    #expect(names(sections.pinned) == expected)
    #expect(names(sections.recent) == ["bot-unpinned"])
    let allRecent = orderSidebar(bots, state: SidebarListState()).recent
    #expect(names(sections.pinned) == names(allRecent.filter { state.pinned.contains($0.key) }))
    #expect(names(orderSidebar(bots.reversed(), state: state).pinned) == expected)

    let refreshed = bots.map { entry in
        entry.key == "bot-alpha" ? bot(entry.key, date("2026-01-05T00:00:00Z")) : entry
    }
    let refreshedSections = orderSidebar(refreshed, state: state)
    #expect(names(refreshedSections.pinned) == ["bot-alpha", "bot-echo", "bot-charlie", "bot-delta", "bot-bravo"])
    #expect(refreshedSections.recent == sections.recent)
    #expect(state == saved)
}

@Test func pinnedKeysReplaceOnlyVisibleSlots() {
    let saved = ["bot-alpha", "bot-absent-z", "bot-beta", "bot-absent-a", "bot-gamma"]
    let visible = ["bot-gamma", "bot-beta", "bot-alpha"]
    #expect(pinnedKeysReplacingVisibleOrder(saved, with: visible) == [
        "bot-gamma", "bot-absent-z", "bot-beta", "bot-absent-a", "bot-alpha",
    ])
}

@Test func recentSortsByLastActivityAtRegardlessOfLastSentAt() {
    let bots = [
        bot("bot-alpha", date("2026-01-01T00:00:00Z")),
        bot("bot-beta", date("2026-01-03T00:00:00Z")),
        bot("bot-gamma", date("2026-01-02T00:00:00Z")),
    ]
    let state = SidebarListState(lastSentAt: [
        "bot-alpha": date("2026-02-03T00:00:00Z"),
        "bot-beta": date("2026-02-01T00:00:00Z"),
    ])
    let sections = orderSidebar(bots, state: state)
    #expect(names(sections.recent) == ["bot-beta", "bot-gamma", "bot-alpha"])
}

@Test func recentSortsNilDatesLastAndBreaksTiesByKey() {
    let timestamp = date("2026-01-01T00:00:00Z")
    let bots = [
        bot("bot-beta", nil),
        bot("bot-delta", timestamp),
        bot("bot-alpha", nil),
        bot("bot-charlie", timestamp),
    ]
    let state = SidebarListState(lastSentAt: ["bot-beta": timestamp, "bot-delta": timestamp])
    let expected = ["bot-charlie", "bot-delta", "bot-alpha", "bot-beta"]
    #expect(names(orderSidebar(bots, state: state).recent) == expected)
    #expect(names(orderSidebar(bots.reversed(), state: state).recent) == expected)
}

@Test func pinGoesToEndOfPinnedAndDoesNotDuplicate() {
    var state = AppState()
    state.pin("bot-alpha")
    state.pin("bot-beta")
    state.pin("bot-alpha")
    #expect(state.pinned == ["bot-alpha", "bot-beta"])
}

@Test func unpinDropsToRecentByAutomaticRules() {
    let bots = [
        bot("bot-alpha", date("2026-01-05T00:00:00Z")),
        bot("bot-beta", date("2026-01-04T00:00:00Z")),
    ]
    var state = AppState()
    state.pinned = ["bot-alpha"]
    state.lastSentAt = ["bot-beta": date("2026-02-01T00:00:00Z")]
    #expect(names(orderSidebar(bots, state: state.listState(.bots)).pinned) == ["bot-alpha"])

    state.unpin("bot-alpha")
    let sections = orderSidebar(bots, state: state.listState(.bots))
    #expect(sections.pinned.isEmpty)
    #expect(names(sections.recent) == ["bot-alpha", "bot-beta"])
}

@Test func moveReordersWithinPinnedAndClamps() {
    var state = AppState()
    state.pinned = ["bot-alpha", "bot-beta", "bot-gamma"]
    state.move("bot-gamma", toIndex: 0)
    #expect(state.pinned == ["bot-gamma", "bot-alpha", "bot-beta"])
    state.move("bot-alpha", toIndex: 99)
    #expect(state.pinned == ["bot-gamma", "bot-beta", "bot-alpha"])
    state.move("bot-alpha", toIndex: -5)
    #expect(state.pinned == ["bot-alpha", "bot-gamma", "bot-beta"])
    state.unpin("bot-gamma")
    state.move("bot-gamma", toIndex: 0) // unpinned names are a no-op
    #expect(state.pinned == ["bot-alpha", "bot-beta"])
}

@Test func renamesMigratePinsSendTimesAndSelection() {
    var state = AppState()
    state.pinned = ["bot-old", "bot-alpha"]
    state.lastSentAt = ["bot-old": date("2026-02-01T00:00:00Z")]
    state.lastSeenAt = ["bot-old": date("2026-02-02T00:00:00Z")]
    state.selected = "bot-old"

    state.applyRenames([Rename(from: "bot-old", to: "bot-new")])
    #expect(state.pinned == ["bot-new", "bot-alpha"])
    #expect(state.lastSentAt == ["bot-new": date("2026-02-01T00:00:00Z")])
    #expect(state.lastSeenAt == ["bot-new": date("2026-02-02T00:00:00Z")])
    #expect(state.selected == "bot-new")

    // Records under an existing new name are not overwritten by the old one.
    var conflicting = AppState()
    conflicting.lastSentAt = [
        "bot-old": date("2026-01-01T00:00:00Z"),
        "bot-new": date("2026-02-01T00:00:00Z"),
    ]
    conflicting.applyRenames([Rename(from: "bot-old", to: "bot-new")])
    #expect(conflicting.lastSentAt == ["bot-new": date("2026-02-01T00:00:00Z")])
}

// MARK: - Sessions list (issue #24)

@Test func sessionsListOrdersIndependentlyOfTheBotsList() {
    let sessions = [
        bot("fake-session-alpha", date("2026-01-05T00:00:00Z")),
        bot("fake-session-beta", date("2026-01-04T00:00:00Z")),
    ]
    var sessionState = SidebarListState()
    sessionState.pinned = ["fake-session-beta"]
    sessionState.lastSentAt = ["fake-session-alpha": date("2026-02-01T00:00:00Z")]

    var state = AppState()
    state.pinned = ["bot-gamma"]
    state.lastSentAt = ["bot-gamma": date("2026-02-02T00:00:00Z")]
    state.updateList(.sessions, with: sessionState)

    // The Sessions list reads only its own records…
    let sections = orderSidebar(sessions, state: state.listState(.sessions))
    #expect(names(sections.pinned) == ["fake-session-beta"])
    #expect(names(sections.recent) == ["fake-session-alpha"])

    // …and the Bots list is unaffected by session records and vice versa.
    let bots = [bot("bot-gamma", nil)]
    #expect(names(orderSidebar(bots, state: state.listState(.bots)).pinned) == ["bot-gamma"])

    var botsState = state.listState(.bots)
    botsState.pin("bot-new")
    state.updateList(.bots, with: botsState)
    #expect(state.listState(.sessions).pinned == ["fake-session-beta"])
    #expect(state.pinned == ["bot-gamma", "bot-new"])

    var sessionsState2 = state.listState(.sessions)
    sessionsState2.pin("fake-session-gamma")
    state.updateList(.sessions, with: sessionsState2)
    #expect(state.pinned == ["bot-gamma", "bot-new"])
    #expect(state.sessionsList.pinned == ["fake-session-beta", "fake-session-gamma"])
}
