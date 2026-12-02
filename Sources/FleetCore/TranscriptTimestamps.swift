/// Transcript timestamp display (issue #76): the two display modes, the pure
/// per-row computations both modes need (gap dividers, same-minute dimming),
/// and the tiny text formats (tool-row durations, gutter and divider times,
/// hover tooltips). All computation is O(n) in the windowed items, never in
/// the whole session (#71/#72).
import Foundation

/// How transcript timestamps are shown (issue #76). Chosen from the status
/// line's clock menu and persisted in `state.json`; default `gaps`.
public enum TranscriptTimestampMode: String, Codable, Sendable, CaseIterable {
    /// Design D (default): a faint centered divider before the first item
    /// and before any item more than 5 minutes after the previous row; tool
    /// rows show a tiny `+12s` duration.
    case gaps
    /// Design A: a narrow left gutter with a tiny `HH:MM` per item and per
    /// tool row; a time equal to the previous row's minute is dimmed further.
    case everyItem

    /// Menu title in the status line's clock menu.
    public var title: String {
        switch self {
        case .gaps: return "Gaps"
        case .everyItem: return "Every item"
        }
    }

    /// What the mode shows, for the clock menu's help tooltip.
    public var summary: String {
        switch self {
        case .gaps:
            return "A faint divider before the first item and after idle gaps of more than 5 minutes"
        case .everyItem:
            return "A small time next to every item and tool row"
        }
    }
}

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
        }
    }
}

/// Per-item timestamp layout of one transcript window (issue #76), computed
/// in a single O(n) pass over the mounted (windowed) items. Arrays are
/// index-aligned with the items the layout was computed from.
public struct TranscriptTimestampLayout: Equatable, Sendable {
    /// Gaps mode: the divider date preceding each item; `nil` renders no
    /// divider. A divider precedes the first timestamped item and any item
    /// more than `TranscriptTimestamps.gapThreshold` after the previous
    /// timestamped row (tool rows inside groups count as rows).
    public let dividerBeforeItem: [Date?]
    /// Every-item mode: whether each item's own gutter time repeats the
    /// previous row's minute (rendered dimmer).
    public let itemDimmed: [Bool]
    /// Every-item mode: per item, one dimmed flag per activity entry in
    /// order (empty for items without an activity group).
    public let entryDimmed: [[Bool]]

    public init(dividerBeforeItem: [Date?], itemDimmed: [Bool], entryDimmed: [[Bool]]) {
        self.dividerBeforeItem = dividerBeforeItem
        self.itemDimmed = itemDimmed
        self.entryDimmed = entryDimmed
    }
}

/// Pure timestamp computations for the transcript (issue #76).
public enum TranscriptTimestamps {
    /// More than this much idle time between two rows shows a gap divider
    /// (Gaps mode).
    public static let gapThreshold: TimeInterval = 5 * 60

    /// The layout of one transcript window (both modes' data, one pass).
    public static func layout(for items: [ConversationItem]) -> TranscriptTimestampLayout {
        layout(for: items[...])
    }

    /// Same as `layout(for:)` for a windowed slice (issue #71: the head of a
    /// long transcript stays unmounted; the layout covers only what renders).
    public static func layout(for items: ArraySlice<ConversationItem>) -> TranscriptTimestampLayout {
        var dividerBeforeItem: [Date?] = []
        var itemDimmed: [Bool] = []
        var entryDimmed: [[Bool]] = []
        // The last timestamped row seen (item or tool row): gap dividers
        // measure against it, like the approved mockup's timeline.
        var previousRowDate: Date?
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
                let showsDivider = previousRowDate == nil
                    || itemDate.timeIntervalSince(previousRowDate!) > gapThreshold
                dividerBeforeItem.append(showsDivider ? itemDate : nil)
                previousRowDate = itemDate
                itemDimmed.append(advanceMinute(itemDate))
            } else {
                dividerBeforeItem.append(nil)
                itemDimmed.append(false)
            }

            var entryDims: [Bool] = []
            if case let .activityGroup(group) = item {
                for entry in group.entries {
                    if let entryDate = entry.timestamp {
                        // Tool rows advance the clock (a later item's gap is
                        // measured from the group's last tool) but never get
                        // a divider of their own.
                        previousRowDate = entryDate
                        entryDims.append(advanceMinute(entryDate))
                    } else {
                        entryDims.append(false)
                    }
                }
            }
            entryDimmed.append(entryDims)
        }
        return TranscriptTimestampLayout(
            dividerBeforeItem: dividerBeforeItem,
            itemDimmed: itemDimmed,
            entryDimmed: entryDimmed
        )
    }

    /// The minute bucket of `date` for same-minute comparison: dates within
    /// one displayed minute compare equal in any time zone with whole-minute
    /// offsets.
    static func minuteKey(_ date: Date) -> Int {
        Int((date.timeIntervalSinceReferenceDate / 60).rounded(.down))
    }
}

/// Compact duration shown on a tool row inside an activity group (issue #76,
/// Gaps mode): a leading plus marks it as a duration (`+12s`, `1m 05s` with
/// the plus, `+2h 03m`), seconds zero-padded to two digits whenever a larger
/// unit is shown. Below one second it reads `<1s` like `DurationFormat`.
public enum ToolDurationFormat {
    public static func format(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds)
        if clamped < 1 {
            return "<1s"
        }
        let total = Int(clamped.rounded())
        if total < 60 {
            return "+\(total)s"
        }
        let minutes = total / 60
        let remSeconds = total % 60
        if minutes < 60 {
            return String(format: "+%dm %02ds", minutes, remSeconds)
        }
        let hours = minutes / 60
        let remMinutes = minutes % 60
        return String(format: "+%dh %02dm", hours, remMinutes)
    }
}

/// Locale-aware timestamp text for dividers, gutters and hover tooltips
/// (issue #76). The 12/24-hour form follows the system setting through the
/// current locale; no separate app preference.
public enum TimestampText {
    /// `14:02` or `2:02 PM` per the system's 12/24-hour setting: the divider
    /// and gutter label. A timestamp not on `now`'s calendar day also shows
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
