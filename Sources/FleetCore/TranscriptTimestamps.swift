/// Transcript timestamp display (issues #76 and #124): the pure per-row
/// computations the per-item left-gutter layout needs (same-minute dimming)
/// and the tiny text formats (gutter and hover tooltip times). All
/// computation is O(n) in the windowed items, never in the whole session
/// (#71/#72).
import Foundation

public extension ConversationItem {
    /// The timestamp shown for this item (issue #76); `nil` hides every
    /// timestamp affordance for it. An activity group uses its first entry
    /// with a timestamp — the group's own start.
    var timestamp: Date? {
        switch self {
        case let .startPrompt(item): return item.timestamp
        case let .user(item): return item.timestamp
        case let .assistant(item): return item.timestamp
        case let .activityGroup(group): return group.entries.compactMap(\.timestamp).first
        case let .compaction(item): return item.timestamp
        case let .error(item): return item.timestamp
        case let .spawnLine(item): return item.timestamp
        case let .voiceClip(item): return item.timestamp
        }
    }
}

/// Per-item timestamp layout of one transcript window (issue #76), computed
/// in a single O(n) pass over the mounted (windowed) items. Arrays are
/// index-aligned with the items the layout was computed from.
public struct TranscriptTimestampLayout: Equatable, Sendable {
    /// Whether each item's own gutter time repeats the previous row's
    /// minute (rendered dimmer).
    public let itemDimmed: [Bool]
    /// Per item, one dimmed flag per activity entry in order (empty for
    /// items without an activity group).
    public let entryDimmed: [[Bool]]

    public init(itemDimmed: [Bool], entryDimmed: [[Bool]]) {
        self.itemDimmed = itemDimmed
        self.entryDimmed = entryDimmed
    }
}

/// Pure timestamp computations for the transcript (issue #76).
public enum TranscriptTimestamps {
    /// The layout of one transcript window, one pass.
    public static func layout(for items: [ConversationItem]) -> TranscriptTimestampLayout {
        layout(for: items[...])
    }

    /// Same as `layout(for:)` for a windowed slice (issue #71: the head of a
    /// long transcript stays unmounted; the layout covers only what renders).
    public static func layout(for items: ArraySlice<ConversationItem>) -> TranscriptTimestampLayout {
        var itemDimmed: [Bool] = []
        var entryDimmed: [[Bool]] = []
        // The previous row's minute, for same-minute dimming.
        var previousMinute: Int?

        // Returns whether `date` repeats the previous row's minute and makes
        // it the new previous minute.
        func advanceMinute(_ date: Date) -> Bool {
            let minute = minuteKey(date)
            let repeated = previousMinute == minute
            previousMinute = minute
            return repeated
        }

        for item in items {
            if let itemDate = item.timestamp {
                itemDimmed.append(advanceMinute(itemDate))
            } else {
                itemDimmed.append(false)
            }

            var entryDims: [Bool] = []
            if case let .activityGroup(group) = item {
                for entry in group.entries {
                    if let entryDate = entry.timestamp {
                        entryDims.append(advanceMinute(entryDate))
                    } else {
                        entryDims.append(false)
                    }
                }
            }
            entryDimmed.append(entryDims)
        }
        return TranscriptTimestampLayout(itemDimmed: itemDimmed, entryDimmed: entryDimmed)
    }

    /// The minute bucket of `date` for same-minute comparison: dates within
    /// one displayed minute compare equal in any time zone with whole-minute
    /// offsets.
    static func minuteKey(_ date: Date) -> Int {
        Int((date.timeIntervalSinceReferenceDate / 60).rounded(.down))
    }
}

/// Locale-aware timestamp text for gutters and hover tooltips (issue #76).
/// The 12/24-hour form follows the system setting through the current
/// locale; no separate app preference.
public enum TimestampText {
    /// `14:02` or `2:02 PM` per the system's 12/24-hour setting: the gutter
    /// label. A timestamp not on `now`'s calendar day also shows
    /// its date (`Dec 1, 14:02`), with the year too when it differs from
    /// `now`'s (`Dec 1, 2025, 14:02`), so the older rows of a long-lived
    /// session stay readable (issue #93). `now` and `calendar` default to
    /// the current date and calendar; tests inject fixed ones.
    public static func clock(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        }
        return date.formatted(.dateTime.year().month(.abbreviated).day().hour().minute())
    }

    /// Full tooltip text with weekday, date and seconds (`Tue, Dec 1,
    /// 14:02:16` in en_US), shown on hover over any item or tool row.
    public static func tooltip(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()
            .hour().minute().second())
    }
}
