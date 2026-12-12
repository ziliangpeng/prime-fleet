import Foundation

/// Identifies one keyboard-focusable activity trace disclosure control in the
/// active transcript (issue #242): either a group summary header or an
/// expandable event row header inside an open group.
public enum ActivityTraceControlID: Hashable, Sendable {
    case group(String)
    case entry(groupID: String, entryID: String)
}

/// In-memory, session-scoped disclosure state for activity trace groups and
/// individual event rows (issue #242).
///
/// Two independent levels replace the old three-step group click cycle:
/// - Each group is either closed or open (showing one-line compact rows).
/// - Each eligible row inside a group expands or collapses its own detail card,
///   keyed by `ActivityEntry.id`. Multiple rows may be open at once.
///
/// Closing a group hides its rows while remembering their expanded IDs for the
/// lifetime of the rendered session. Calling `reset()` on session switch clears
/// all state so nothing leaks across sessions. Nothing is persisted to disk.
public struct ActivityTraceDisclosureState: Equatable, Sendable {
    /// Group IDs currently open.
    public private(set) var openGroupIDs: Set<String> = []
    /// Expanded `ActivityEntry.id`s per `ActivityGroup.id`, retained while a
    /// group is closed so reopening restores the same open rows.
    public private(set) var expandedEntryIDsByGroup: [String: Set<String>] = [:]

    public init() {}

    /// Whether an entry currently has non-empty detail text.
    public static func hasDetail(_ entry: ActivityEntry) -> Bool {
        !entry.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether a row can be expanded: any row with detail text, plus a running
    /// row before its detail arrives (showing a running placeholder). Finished
    /// rows with empty detail are not interactive.
    public static func canExpand(_ entry: ActivityEntry) -> Bool {
        entry.isRunning || hasDetail(entry)
    }

    public func isGroupOpen(_ groupID: String) -> Bool {
        openGroupIDs.contains(groupID)
    }

    /// Toggles a group between closed and open without clearing its remembered
    /// expanded row IDs.
    public mutating func toggleGroup(_ groupID: String) {
        if openGroupIDs.contains(groupID) {
            openGroupIDs.remove(groupID)
        } else {
            openGroupIDs.insert(groupID)
        }
    }

    /// Whether an entry's detail card is currently expanded. Returns `false`
    /// for ineligible (finished empty) rows even if the ID was previously open
    /// while running.
    public func isEntryExpanded(_ entry: ActivityEntry, inGroup groupID: String) -> Bool {
        Self.canExpand(entry) && (expandedEntryIDsByGroup[groupID]?.contains(entry.id) ?? false)
    }

    /// Toggles one eligible row's detail card. Finished empty rows are ignored.
    public mutating func toggleEntry(_ entry: ActivityEntry, inGroup groupID: String) {
        guard Self.canExpand(entry) else { return }
        var set = expandedEntryIDsByGroup[groupID] ?? []
        if set.contains(entry.id) {
            set.remove(entry.id)
        } else {
            set.insert(entry.id)
        }
        if set.isEmpty {
            expandedEntryIDsByGroup.removeValue(forKey: groupID)
        } else {
            expandedEntryIDsByGroup[groupID] = set
        }
    }

    /// Clears all group and row disclosure state (called when switching sessions).
    public mutating func reset() {
        openGroupIDs.removeAll()
        expandedEntryIDsByGroup.removeAll()
    }

    /// Ordered list of currently visible, keyboard-focusable trace controls in
    /// `items`: each activity group header, followed by its expandable row
    /// headers when that group is open. Finished empty rows are omitted.
    public func focusableControls(in items: some Sequence<ConversationItem>) -> [ActivityTraceControlID] {
        var controls: [ActivityTraceControlID] = []
        for item in items {
            guard case let .activityGroup(group) = item else { continue }
            controls.append(.group(group.id))
            if isGroupOpen(group.id) {
                for entry in group.entries where Self.canExpand(entry) {
                    controls.append(.entry(groupID: group.id, entryID: entry.id))
                }
            }
        }
        return controls
    }

    /// Steps keyboard focus within `controls` forward (`Tab`) or backward
    /// (`Shift+Tab`). Returns `nil` when stepping past the end or start so the
    /// caller exits to the adjacent `AppFocusTarget` without trapping Tab.
    public static func stepFocus(
        from current: ActivityTraceControlID?,
        in controls: [ActivityTraceControlID],
        forward: Bool
    ) -> ActivityTraceControlID? {
        guard !controls.isEmpty else { return nil }
        guard let current, let index = controls.firstIndex(of: current) else {
            return forward ? controls.first : controls.last
        }
        if forward {
            let next = index + 1
            return next < controls.count ? controls[next] : nil
        } else {
            let previous = index - 1
            return previous >= 0 ? controls[previous] : nil
        }
    }
}

/// Accessibility labels and disclosure values for activity trace controls
/// (issue #242).
public enum ActivityTraceAccessibility {
    public static func kindLabel(for kind: ActivityEntry.Kind) -> String {
        switch kind {
        case .thinking: return "Thinking"
        case .toolCall: return "Tool"
        case .subagentReply: return "Subagent reply"
        case .agentMessage: return "Agent message"
        case .heartbeat: return "Heartbeat"
        case let .other(label):
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Event" : trimmed
        }
    }

    public static func entryLabel(for entry: ActivityEntry) -> String {
        var parts: [String] = [kindLabel(for: entry.kind)]
        let trimmedTitle = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            parts.append(trimmedTitle)
        }
        if entry.isRunning {
            parts.append("running")
        } else if let duration = entry.duration {
            parts.append(DurationFormat.format(duration))
        }
        if entry.isError {
            parts.append("error")
        }
        return parts.joined(separator: ", ")
    }

    public static func groupLabel(for group: ActivityGroup) -> String {
        var parts: [String] = ["Activity trace", group.summaryWithDurations]
        if group.entries.contains(where: \.isRunning) {
            parts.append("running")
        }
        if group.entries.contains(where: \.isError) {
            parts.append("has errors")
        }
        return parts.joined(separator: ", ")
    }

    public static func disclosureValue(isExpanded: Bool) -> String {
        isExpanded ? "Expanded" : "Collapsed"
    }
}
