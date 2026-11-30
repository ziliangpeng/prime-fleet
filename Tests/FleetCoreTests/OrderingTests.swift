import Foundation
import Testing
@testable import FleetCore

// Ordering rules from requirements/product.md P3.

private func date(_ s: String) -> Date {
    ISO8601DateFormatter().date(from: s)!
}

private func names(_ bots: [SidebarBot]) -> [String] {
    bots.map(\.name)
}

@Test func pinnedFollowUserOrderNotInputOrder() {
    let bots = [
        SidebarBot(name: "bot-alpha", lastActivityAt: date("2026-01-01T00:02:00Z")),
        SidebarBot(name: "bot-beta", lastActivityAt: date("2026-01-02T00:01:00Z")),
        SidebarBot(name: "bot-gamma", lastActivityAt: date("2026-01-03T00:00:00Z")),
    ]
    var state = AppState()
    state.pinned = ["bot-gamma", "bot-alpha"]
    let sections = orderSidebar(bots, state: state)
    #expect(names(sections.pinned) == ["bot-gamma", "bot-alpha"])
}

@Test func pinnedNameWithoutActiveBotIsNotShown() {
    let bots = [SidebarBot(name: "bot-alpha", lastActivityAt: nil)]
    var state = AppState()
    state.pinned = ["bot-retired", "bot-alpha"]
    let sections = orderSidebar(bots, state: state)
    #expect(names(sections.pinned) == ["bot-alpha"])
    #expect(sections.recent.isEmpty)
}

@Test func recentSortsMessagedBotsByLastSentAtNewestFirst() {
    let bots = [
        SidebarBot(name: "bot-alpha", lastActivityAt: date("2026-01-01T00:00:00Z")),
        SidebarBot(name: "bot-beta", lastActivityAt: date("2026-01-02T00:00:00Z")),
        SidebarBot(name: "bot-gamma", lastActivityAt: date("2026-01-03T00:00:00Z")),
    ]
    var state = AppState()
    state.lastSentAt = [
        "bot-alpha": date("2026-02-03T00:00:00Z"),
        "bot-beta": date("2026-02-01T00:00:00Z"),
        "bot-gamma": date("2026-02-02T00:00:00Z"),
    ]
    let sections = orderSidebar(bots, state: state)
    #expect(names(sections.recent) == ["bot-alpha", "bot-gamma", "bot-beta"])
}

@Test func neverMessagedBotsFollowMessagedOnesAndSortByLastActivity() {
    let bots = [
        SidebarBot(name: "bot-alpha", lastActivityAt: date("2026-01-05T00:00:00Z")),
        SidebarBot(name: "bot-beta", lastActivityAt: date("2026-01-07T00:00:00Z")),
        SidebarBot(name: "bot-gamma", lastActivityAt: date("2026-01-06T00:00:00Z")),
        SidebarBot(name: "bot-delta", lastActivityAt: nil),
    ]
    var state = AppState()
    state.lastSentAt = ["bot-gamma": date("2026-02-01T00:00:00Z")]
    let sections = orderSidebar(bots, state: state)
    #expect(names(sections.recent) == ["bot-gamma", "bot-beta", "bot-alpha", "bot-delta"])
}

@Test func sendingChangesOrderSelectingOrSeenDoesNot() {
    let bots = [
        SidebarBot(name: "bot-alpha", lastActivityAt: date("2026-01-05T00:00:00Z")),
        SidebarBot(name: "bot-beta", lastActivityAt: date("2026-01-04T00:00:00Z")),
    ]
    var before = AppState()
    before.lastSentAt = ["bot-alpha": date("2026-02-01T00:00:00Z")]
    let baseline = orderSidebar(bots, state: before)

    var after = before
    after.recordSeen("bot-beta", at: date("2026-03-01T00:00:00Z"))
    after.selected = "bot-beta"
    let untouched = orderSidebar(bots.reversed(), state: after)
    #expect(untouched == baseline)

    after.recordSent("bot-beta", at: date("2026-03-02T00:00:00Z"))
    let moved = orderSidebar(bots, state: after)
    #expect(names(moved.recent) == ["bot-beta", "bot-alpha"])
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
        SidebarBot(name: "bot-alpha", lastActivityAt: date("2026-01-05T00:00:00Z")),
        SidebarBot(name: "bot-beta", lastActivityAt: date("2026-01-04T00:00:00Z")),
    ]
    var state = AppState()
    state.pinned = ["bot-alpha"]
    state.lastSentAt = ["bot-beta": date("2026-02-01T00:00:00Z")]
    #expect(names(orderSidebar(bots, state: state).pinned) == ["bot-alpha"])

    state.unpin("bot-alpha")
    let sections = orderSidebar(bots, state: state)
    #expect(sections.pinned.isEmpty)
    #expect(names(sections.recent) == ["bot-beta", "bot-alpha"])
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
