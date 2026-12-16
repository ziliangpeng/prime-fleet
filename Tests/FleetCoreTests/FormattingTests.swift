import Foundation
import Testing
@testable import FleetCore

@Test func relativeTimeFormatsSecondsMinutesHoursDaysYears() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    #expect(RelativeTime.format(now, relativeTo: now) == "now")
    #expect(RelativeTime.format(now.addingTimeInterval(30), relativeTo: now) == "now")
    #expect(RelativeTime.format(now.addingTimeInterval(-59), relativeTo: now) == "now")
    #expect(RelativeTime.format(now.addingTimeInterval(-120), relativeTo: now) == "2m")
    #expect(RelativeTime.format(now.addingTimeInterval(-3600), relativeTo: now) == "1h")
    #expect(RelativeTime.format(now.addingTimeInterval(-3 * 86_400), relativeTo: now) == "3d")
    #expect(RelativeTime.format(now.addingTimeInterval(-400 * 86_400), relativeTo: now) == "1y")
}

@Test func durationFormatsCompactUnits() {
    #expect(DurationFormat.format(0.2) == "<1s")
    #expect(DurationFormat.format(12.4) == "12s")
    #expect(DurationFormat.format(60) == "1m")
    #expect(DurationFormat.format(100) == "1m 40s")
    #expect(DurationFormat.format(3600) == "1h")
    #expect(DurationFormat.format(3720) == "1h 2m")
}

@Test func subagentDurationKeepsSecondsBelowADayAndUsesDaysAndHoursAfterward() {
    #expect(SubagentDurationFormat.format(-15) == "0s")
    #expect(SubagentDurationFormat.format(0) == "0s")
    #expect(SubagentDurationFormat.format(0.9) == "0s")
    #expect(SubagentDurationFormat.format(9) == "9s")
    #expect(SubagentDurationFormat.format(59.9) == "59s")
    #expect(SubagentDurationFormat.format(60) == "1m 00s")
    #expect(SubagentDurationFormat.format(65) == "1m 05s")
    #expect(SubagentDurationFormat.format(3599) == "59m 59s")
    #expect(SubagentDurationFormat.format(3600) == "1h 00m 00s")
    #expect(SubagentDurationFormat.format(3909) == "1h 05m 09s")
    #expect(SubagentDurationFormat.format(86_340) == "23h 59m 00s")
    #expect(SubagentDurationFormat.format(86_399) == "23h 59m 59s")
    #expect(SubagentDurationFormat.format(86_399.9) == "23h 59m 59s")
    #expect(SubagentDurationFormat.format(86_400) == "1d 0h")
    #expect(SubagentDurationFormat.format(27 * 3_600 + 3_599) == "1d 3h")
    #expect(SubagentDurationFormat.format(48 * 3_600) == "2d 0h")
    #expect(SubagentDurationFormat.format(53 * 3_600 + 17) == "2d 5h")
    #expect(SubagentDurationFormat.format(.nan) == "0s")
}

@Test func tokenCountFormatsCompactLabels() {
    #expect(TokenCountFormat.format(450) == "450 tokens")
    #expect(TokenCountFormat.format(1_234) == "1.2k tokens")
    // 9999 rounds up a full unit: integer form, never "10.0k tokens" (issue #61).
    #expect(TokenCountFormat.format(9_999) == "10k tokens")
    #expect(TokenCountFormat.format(157_000) == "157k tokens")
}
