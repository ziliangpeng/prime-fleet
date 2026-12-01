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

@Test func tokenCountFormatsCompactLabels() {
    #expect(TokenCountFormat.format(450) == "450 tokens")
    #expect(TokenCountFormat.format(1_234) == "1.2k tokens")
    // 9999 rounds up a full unit: integer form, never "10.0k tokens" (issue #61).
    #expect(TokenCountFormat.format(9_999) == "10k tokens")
    #expect(TokenCountFormat.format(157_000) == "157k tokens")
}
