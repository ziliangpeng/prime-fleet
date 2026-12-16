/// Pure display formatting helpers for sidebar timestamps, activity durations,
/// and compaction token counts (requirements/ui/sidebar/rows.md,
/// requirements/ui/conversation/activity-trace.md,
/// requirements/ui/conversation/transcript.md).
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

/// Compact subagent elapsed/span formatting for the tree and child header
/// (requirements/ui/inspector/subagent-tree.md). Seconds are shown below a day;
/// longer spans show whole days and remaining hours.
/// Kept separate from `DurationFormat` so activity-trace durations stay unchanged.
public enum SubagentDurationFormat {
    public static func format(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite else { return "0s" }
        let total = Int(max(0, seconds))
        if total < 60 {
            return "\(total)s"
        }
        let minutes = total / 60
        let remSeconds = total % 60
        if minutes < 60 {
            return String(format: "%dm %02ds", minutes, remSeconds)
        }
        let hours = minutes / 60
        if hours >= 24 {
            return "\(hours / 24)d \(hours % 24)h"
        }
        let remMinutes = minutes % 60
        return String(format: "%dh %02dm %02ds", hours, remMinutes, remSeconds)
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
