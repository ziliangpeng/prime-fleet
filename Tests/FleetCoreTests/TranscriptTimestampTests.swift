import Foundation
import Testing
@testable import FleetCore

// Transcript timestamp display (issue #76): gap divider placement (the 5
// minute threshold and the first item), same-minute dimming, tool-row
// duration formatting, mode persistence with tolerant decode, and the
// spawn-line timestamp the terminal notice carries. All data is fake; no
// real daemon is ever contacted.

// MARK: - Helpers

private func date(_ iso: String) -> Date {
    ISO8601DateFormatter().date(from: iso)!
}

private func userItem(_ text: String, at iso: String?) -> ConversationItem {
    .user(UserMessageItem(id: "u-\(text)", text: text, timestamp: iso.map(date)))
}

private func assistantItem(_ text: String, at iso: String?) -> ConversationItem {
    .assistant(AssistantMessageItem(id: "a-\(text)", text: text, timestamp: iso.map(date)))
}

private func toolEntry(_ id: String, at iso: String?, duration: TimeInterval? = nil) -> ActivityEntry {
    ActivityEntry(
        id: id,
        kind: .toolCall(name: "bash"),
        title: "bash: fake command \(id)",
        detail: "Fake output.",
        timestamp: iso.map(date),
        duration: duration
    )
}

private func group(_ id: String, _ entries: [ActivityEntry]) -> ConversationItem {
    .activityGroup(ActivityGroup(id: id, entries: entries))
}

private func compactionItem(at iso: String?) -> ConversationItem {
    .compaction(CompactionItem(id: "c-1", timestamp: iso.map(date)))
}

// MARK: - Gap divider placement (Gaps mode)

@Test func firstTimestampedItemGetsADivider() {
    let layout = TranscriptTimestamps.layout(for: [
        userItem("hello", at: "2026-03-01T14:02:11Z"),
        assistantItem("hi", at: "2026-03-01T14:02:15Z"),
    ])
    // Before the first item of the window, always (and with its own time).
    #expect(layout.dividerBeforeItem[0] == date("2026-03-01T14:02:11Z"))
    // 4 s later: no divider.
    #expect(layout.dividerBeforeItem[1] == nil)
}

@Test func dividerOnlyAfterMoreThanFiveIdleMinutes() {
    let base = "2026-03-01T14:00:00Z"
    // Exactly 5 minutes: no divider (strictly more than the threshold).
    var layout = TranscriptTimestamps.layout(for: [
        userItem("a", at: base),
        assistantItem("b", at: "2026-03-01T14:05:00Z"),
    ])
    #expect(layout.dividerBeforeItem[1] == nil)

    // One second past 5 minutes: divider with the later item's time.
    layout = TranscriptTimestamps.layout(for: [
        userItem("a", at: base),
        assistantItem("b", at: "2026-03-01T14:05:01Z"),
    ])
    #expect(layout.dividerBeforeItem[1] == date("2026-03-01T14:05:01Z"))
}

@Test func itemsWithoutTimestampsShowAndGapNothing() {
    let layout = TranscriptTimestamps.layout(for: [
        userItem("a", at: "2026-03-01T14:00:00Z"),
        // No timestamp: no divider, no gutter time, no clock advance.
        assistantItem("silent", at: nil),
        // Still within 5 minutes of the first item.
        assistantItem("b", at: "2026-03-01T14:04:00Z"),
        // A window whose first item has no timestamp: its divider waits for
        // the first timestamped item.
    ])
    #expect(layout.dividerBeforeItem[0] != nil)
    #expect(layout.dividerBeforeItem[1] == nil)
    #expect(layout.dividerBeforeItem[2] == nil)
    #expect(layout.itemDimmed[1] == false)
}

@Test func firstTimestampedItemAfterTimestamplessHeadGetsTheDivider() {
    let layout = TranscriptTimestamps.layout(for: [
        assistantItem("no time", at: nil),
        userItem("a", at: "2026-03-01T14:00:00Z"),
        assistantItem("b", at: "2026-03-01T14:01:00Z"),
    ])
    #expect(layout.dividerBeforeItem[0] == nil)
    #expect(layout.dividerBeforeItem[1] == date("2026-03-01T14:00:00Z"))
    #expect(layout.dividerBeforeItem[2] == nil)
}

@Test func toolRowsAdvanceTheClockButNeverGetADivider() {
    // A group's entries are rows: the gap after the group is measured from
    // its last tool, not from the group's own header time.
    let layout = TranscriptTimestamps.layout(for: [
        userItem("a", at: "2026-03-01T14:00:00Z"),
        group("g1", [
            toolEntry("t1", at: "2026-03-01T14:00:10Z"),
            toolEntry("t2", at: "2026-03-01T14:00:20Z"),
        ]),
        // 5:01 after the group's start but only 4:51 after its last tool
        // (t2): the divider rule uses the last row, so no divider here.
        assistantItem("b", at: "2026-03-01T14:05:11Z"),
        // 5:19 after b: divider.
        assistantItem("c", at: "2026-03-01T14:10:30Z"),
    ])
    #expect(layout.dividerBeforeItem[0] == date("2026-03-01T14:00:00Z"))
    #expect(layout.dividerBeforeItem[1] == nil)
    #expect(layout.dividerBeforeItem[2] == nil)
    #expect(layout.dividerBeforeItem[3] == date("2026-03-01T14:10:30Z"))
}

@Test func dividerBeforeAGroupUsesTheGroupsOwnTime() {
    let layout = TranscriptTimestamps.layout(for: [
        userItem("a", at: "2026-03-01T14:00:00Z"),
        group("g1", [
            toolEntry("t1", at: "2026-03-01T14:20:10Z"),
        ]),
    ])
    // The group's item timestamp is its first entry's time; the divider in
    // front of it carries that time.
    #expect(layout.dividerBeforeItem[1] == date("2026-03-01T14:20:10Z"))
}

@Test func layoutIsIndexAlignedWithAWindowedSlice() {
    // Issue #71: the layout covers only the mounted window (a suffix
    // slice), and its arrays index from zero within that slice.
    let items: [ConversationItem] = [
        userItem("1", at: "2026-03-01T13:00:00Z"),
        userItem("2", at: "2026-03-01T13:01:00Z"),
        userItem("3", at: "2026-03-01T14:00:00Z"),
    ]
    let window = items.suffix(2)
    let layout = TranscriptTimestamps.layout(for: window)
    #expect(layout.dividerBeforeItem.count == 2)
    #expect(layout.dividerBeforeItem[0] == date("2026-03-01T13:01:00Z"))
    #expect(layout.dividerBeforeItem[1] == date("2026-03-01T14:00:00Z"))
}

// MARK: - Same-minute dimming (Every item mode)

@Test func repeatedMinutesAreDimmedAcrossItemsAndEntries() {
    let layout = TranscriptTimestamps.layout(for: [
        userItem("a", at: "2026-03-01T14:02:11Z"),
        // Same displayed minute: dimmed.
        assistantItem("b", at: "2026-03-01T14:02:59Z"),
        // Next minute: full opacity. The group's header time is its first
        // entry's time, so the first tool row repeats the header's minute
        // and is dimmed too (like the approved mockup).
        group("g1", [
            toolEntry("t1", at: "2026-03-01T14:03:01Z"),
            // Same minute as t1: dimmed.
            toolEntry("t2", at: "2026-03-01T14:03:30Z"),
            // No timestamp: never dimmed, no gutter time.
            toolEntry("t3", at: nil),
        ]),
        // Still 14:03: dimmed against the last row (t2).
        assistantItem("c", at: "2026-03-01T14:03:59Z"),
    ])
    #expect(layout.itemDimmed == [false, true, false, true])
    #expect(layout.entryDimmed[2] == [true, true, false])
}

@Test func timestamplessRowsDoNotResetTheMinute() {
    let layout = TranscriptTimestamps.layout(for: [
        userItem("a", at: "2026-03-01T14:02:00Z"),
        assistantItem("silent", at: nil),
        // Same minute as the user item, with a timestamp-less row between:
        // still a repeat.
        assistantItem("b", at: "2026-03-01T14:02:30Z"),
    ])
    #expect(layout.itemDimmed == [false, false, true])
}

// MARK: - Clock text: the date on other days (issue #93)

private var utcCalendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}

private var tokyoCalendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
    return calendar
}

// Reference styles in the same (current) locale the production code uses,
// so the assertions hold on any machine locale: they pin which fields the
// label carries, not their localized spelling.
private func timeOnly(_ date: Date) -> String {
    date.formatted(date: .omitted, time: .shortened)
}

private func monthDayTime(_ date: Date) -> String {
    date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
}

private func yearMonthDayTime(_ date: Date) -> String {
    date.formatted(.dateTime.year().month(.abbreviated).day().hour().minute())
}

@Test func clockOnTheCurrentDayShowsTimeOnly() {
    let now = date("2026-03-01T14:30:00Z")
    // Earlier the same day, and the day's first minute: the calendar day,
    // not the time of day, drives the branch.
    for sameDay in ["2026-03-01T02:02:00Z", "2026-03-01T00:00:00Z"] {
        let label = TimestampText.clock(date(sameDay), now: now, calendar: utcCalendar)
        #expect(label == timeOnly(date(sameDay)))
        // No month, day or year fields sneak in.
        #expect(label != monthDayTime(date(sameDay)))
    }
}

@Test func clockOnAPreviousDaySameYearShowsMonthDayAndTime() {
    // Two minutes before `now`, but on the previous calendar day.
    let now = date("2026-03-01T00:01:00Z")
    let yesterday = date("2026-02-28T23:59:00Z")
    let label = TimestampText.clock(yesterday, now: now, calendar: utcCalendar)
    #expect(label == monthDayTime(yesterday))
    // The date really is in the label, not just the time.
    #expect(label != timeOnly(yesterday))
}

@Test func clockOnADifferentYearAlsoShowsTheYear() {
    let now = date("2026-01-01T09:00:00Z")
    let lastYear = date("2025-12-31T14:02:00Z")
    #expect(
        TimestampText.clock(lastYear, now: now, calendar: utcCalendar)
            == yearMonthDayTime(lastYear)
    )
}

@Test func clockDayComparisonUsesTheInjectedCalendar() {
    // 20:00 UTC on Mar 1 and 02:00 UTC on Mar 2 are the same calendar day
    // (Mar 2) in Tokyo but different days in UTC.
    let now = date("2026-03-01T20:00:00Z")
    let later = date("2026-03-02T02:00:00Z")
    // Same Tokyo day: time only.
    #expect(TimestampText.clock(later, now: now, calendar: tokyoCalendar) == timeOnly(later))
    // Different UTC days: the date shows.
    #expect(TimestampText.clock(later, now: now, calendar: utcCalendar) == monthDayTime(later))
}

// MARK: - Tool-row duration formatting

@Test func toolDurationsCarryAPlusAndPadSeconds() {
    #expect(ToolDurationFormat.format(12) == "+12s")
    #expect(ToolDurationFormat.format(0.4) == "<1s")
    #expect(ToolDurationFormat.format(59.4) == "+59s")
    // 65 s -> `1m 05s` with the plus, seconds zero-padded.
    #expect(ToolDurationFormat.format(65) == "+1m 05s")
    #expect(ToolDurationFormat.format(60) == "+1m 00s")
    #expect(ToolDurationFormat.format(7_380) == "+2h 03m")
    // Negative durations clamp to zero.
    #expect(ToolDurationFormat.format(-5) == "<1s")
}

// MARK: - Mode persistence

private func temporaryStateURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("prime-fleet-tests-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("state.json")
}

@Test func timestampModeDefaultsToGapsAndRoundTrips() throws {
    let store = StateStore(url: temporaryStateURL())
    // A state file from before issue #76: no key, default Gaps.
    try FileManager.default.createDirectory(
        at: store.url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try #"{"version": 2}"#.data(using: .utf8)!.write(to: store.url)
    #expect(store.load().timestampMode == .gaps)

    // Round trip through the store.
    var state = AppState()
    state.timestampMode = .everyItem
    try store.save(state)
    #expect(store.load().timestampMode == .everyItem)
}

@Test func timestampModeDecodesTolerantly() throws {
    let store = StateStore(url: temporaryStateURL())
    try FileManager.default.createDirectory(
        at: store.url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    for bad in [#"{ "version": 2, "timestampMode": "fancy" }"#,
                #"{ "version": 2, "timestampMode": 7 }"#] {
        try bad.data(using: .utf8)!.write(to: store.url)
        // An unknown or wrongly typed value falls back to Gaps; the rest of
        // the state still loads (never a reset to empty).
        let loaded = store.load()
        #expect(loaded.timestampMode == .gaps)
        #expect(loaded == AppState())
    }

    try #"{ "version": 2, "timestampMode": "everyItem" }"#.data(using: .utf8)!
        .write(to: store.url)
    #expect(store.load().timestampMode == .everyItem)
}

// MARK: - Spawn-line timestamps

@Test func terminalNoticeTimestampLandsOnTheSpawnLine() throws {
    let notice: JSONValue = .object([
        "role": .string("custom"),
        "customType": .string("rlm_child_terminal_notice"),
        "display": .bool(true),
        "content": .string("[child-exited: completed child:sub-7]"),
        "details": .object([
            "kind": .string("completed"),
            "childId": .string("sub-7"),
            "sessionName": .string("fake-worker"),
        ]),
        "timestamp": .string("2026-03-01T14:02:16Z"),
    ])
    let model = ConversationModel(
        snapshot: DaemonSnapshot(
            activeSessionId: "fake-root",
            sessionFile: "/tmp/pf-fake/fake-root.jsonl",
            snapshot: .object(["state": .object(["status": .string("idle")])]),
            messages: [notice],
            lastEventSequence: 1,
            lastEventGeneration: "g1",
            chunkCount: 1
        )
    )
    guard case let .spawnLine(line)? = model.items.first else {
        Issue.record("expected the notice to anchor a spawn line")
        return
    }
    #expect(line.timestamp == date("2026-03-01T14:02:16Z"))
    #expect(model.items.first?.timestamp == date("2026-03-01T14:02:16Z"))
}

@Test func liveChildUpdateWithoutTimestampShowsNoneAndKeepsANoticeTime() throws {
    var model = ConversationModel()
    // A live `rlm_child_update` carries no timestamp (docs/daemon-protocol.md):
    // the line shows no time.
    let applied = model.apply(
        DaemonEventFrame(
            type: "session_event",
            value: .object([
                "activeSessionId": .string("fake-root"),
                "event": .object([
                    "type": .string("rlm_child_update"),
                    "child": .object([
                        "id": .string("sub-8"),
                        "sessionName": .string("fake-worker"),
                        "status": .string("running"),
                    ]),
                ]),
                "meta": .object([
                    "sequence": .int(2),
                    "cursor": .object([
                        "generation": .string("g1"),
                        "sequence": .int(2),
                    ]),
                ]),
            ])
        )
    )
    #expect(applied)
    #expect(model.items.first?.timestamp == nil)

    // The terminal notice later anchors the same line and its timestamp
    // sticks; a further live re-emit never overwrites it.
    let noticeFrame = DaemonEventFrame(
        type: "session_event",
        value: .object([
            "activeSessionId": .string("fake-root"),
            "event": .object([
                "type": .string("message_end"),
                "message": .object([
                    "role": .string("custom"),
                    "customType": .string("rlm_child_terminal_notice"),
                    "display": .bool(true),
                    "content": .string("[child-exited: completed child:sub-8]"),
                    "details": .object([
                        "kind": .string("completed"),
                        "childId": .string("sub-8"),
                        "sessionName": .string("fake-worker"),
                    ]),
                    "timestamp": .string("2026-03-01T15:02:16Z"),
                ]),
            ]),
            "meta": .object([
                "sequence": .int(3),
                "cursor": .object([
                    "generation": .string("g1"),
                    "sequence": .int(3),
                ]),
            ]),
        ])
    )
    let noticeApplied = model.apply(noticeFrame)
    #expect(noticeApplied)
    #expect(model.items.count == 1)
    #expect(model.items.first?.timestamp == date("2026-03-01T15:02:16Z"))
}
