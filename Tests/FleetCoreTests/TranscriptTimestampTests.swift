import Foundation
import Testing
@testable import FleetCore

// Transcript timestamp display (issues #76, #124): same-minute dimming of
// the per-item left gutter, the gutter/tooltip time formats, the legacy
// `timestampMode` state key that must be ignored, and the spawn-line
// timestamp the terminal notice carries. All data is fake; no real daemon
// is ever contacted.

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

// MARK: - Same-minute dimming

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
    #expect(layout.itemDimmed.count == 2)
    #expect(layout.entryDimmed.count == 2)
    // Within the window, the first row is never dimmed; the second repeats
    // no minute of the mounted rows before it.
    #expect(layout.itemDimmed == [false, false])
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

// MARK: - Legacy state files (issue #124)

private func temporaryStateURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("prime-fleet-tests-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("state.json")
}

@Test func legacyTimestampModeKeyDecodesCleanly() throws {
    // A `state.json` written before issue #124 carries a `"timestampMode"`
    // key. The key is gone from `AppState`'s `CodingKeys`, so
    // `KeyedDecodingContainer` ignores it — the file loads cleanly with the
    // rest of the state intact, whatever value (or type) it holds.
    let store = StateStore(url: temporaryStateURL())
    try FileManager.default.createDirectory(
        at: store.url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    for legacy in [#"{ "version": 2, "timestampMode": "gaps" }"#,
                   #"{ "version": 2, "timestampMode": "everyItem" }"#,
                   #"{ "version": 2, "timestampMode": 7 }"#] {
        try legacy.data(using: .utf8)!.write(to: store.url)
        let loaded = store.load()
        #expect(loaded == AppState())
    }
}

@Test func timestampModeIsNoLongerPersisted() throws {
    // Saving the current state never writes a `"timestampMode"` key.
    let store = StateStore(url: temporaryStateURL())
    var state = AppState()
    state.pinned = ["bot-alpha"]
    try store.save(state)
    let raw = try String(contentsOf: store.url, encoding: .utf8)
    #expect(!raw.contains("timestampMode"))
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
