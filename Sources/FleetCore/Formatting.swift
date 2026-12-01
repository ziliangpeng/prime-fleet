/// Pure display formatting helpers for sidebar timestamps, activity durations,
/// and compaction token counts (requirements/product.md P4, P5).
import Foundation

/// Short relative timestamp for sidebar rows (`now`, `2m`, `1h`, `3d`, `1y`).
public enum RelativeTime {
    public static func format(_ date: Date, relativeTo now: Date = Date()) -> String {
        let elapsed = max(0, Int(now.timeIntervalSince(date)))
        if elapsed < 60 {
            return "now"
        }
        let minutes = elapsed / 60
        if minutes < 60 {
            return "\(minutes)m"
        }
        let hours = minutes / 60
        if hours < 24 {
            return "\(hours)h"
        }
        let days = hours / 24
        if days < 365 {
            return "\(days)d"
        }
        let years = days / 365
        return "\(years)y"
    }
}

/// Compact duration formatting for collapsed activity groups and tool entries (`12s`, `1m 40s`).
public enum DurationFormat {
    public static func format(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds)
        if clamped < 1 {
            return "<1s"
        }
        let total = Int(clamped.rounded())
        if total < 60 {
            return "\(total)s"
        }
        let minutes = total / 60
        let remSeconds = total % 60
        if minutes < 60 {
            return remSeconds == 0 ? "\(minutes)m" : "\(minutes)m \(remSeconds)s"
        }
        let hours = minutes / 60
        let remMinutes = minutes % 60
        return remMinutes == 0 ? "\(hours)h" : "\(hours)h \(remMinutes)m"
    }
}

/// Compact token count label for compaction dividers (`157k tokens`, `1.2k tokens`).
/// A value that rounds up to 10k uses the integer form (`9999` is `10k
/// tokens`, never `10.0k tokens`; issue #61).
public enum TokenCountFormat {
    public static func format(_ tokens: Int) -> String {
        if tokens < 1_000 {
            return "\(tokens) tokens"
        }
        if tokens < 10_000 {
            let text = String(format: "%.1fk tokens", Double(tokens) / 1_000.0)
            return text == "10.0k tokens" ? "10k tokens" : text
        }
        let roundedK = Int((Double(tokens) / 1_000.0).rounded())
        return "\(roundedK)k tokens"
    }
}
