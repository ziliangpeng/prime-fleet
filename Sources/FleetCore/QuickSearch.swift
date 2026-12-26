import Foundation

/// Pure matching and ranking for the cross-tab bot/session quick search
/// (`requirements/ui/sidebar/quick-search.md`).
public enum QuickSearchMatcher {
    private enum MatchRank: Int, Comparable {
        case exact = 0
        case prefix = 1
        case substring = 2

        static func < (lhs: MatchRank, rhs: MatchRank) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    /// Returns active rows matching `query` by case-insensitive display name.
    /// An empty or whitespace-only query returns all `entries` in their
    /// existing sidebar order (`B -> S -> L -> C`, Pinned then Recent per tab).
    /// Non-empty queries rank exact matches before prefix matches before
    /// substring matches while preserving sidebar order within each tier.
    public static func results(for query: String, in entries: [SidebarEntry]) -> [SidebarEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return entries }

        var ranked: [(rank: MatchRank, index: Int, entry: SidebarEntry)] = []
        ranked.reserveCapacity(entries.count)

        for (index, entry) in entries.enumerated() {
            guard let rank = matchRank(name: entry.displayName, query: trimmed) else {
                continue
            }
            ranked.append((rank, index, entry))
        }

        ranked.sort { lhs, rhs in
            if lhs.rank != rhs.rank {
                return lhs.rank < rhs.rank
            }
            return lhs.index < rhs.index
        }
        return ranked.map(\.entry)
    }

    private static func matchRank(name: String, query: String) -> MatchRank? {
        if name.localizedCaseInsensitiveCompare(query) == .orderedSame {
            return .exact
        }
        if name.range(of: query, options: [.caseInsensitive, .anchored], locale: .current) != nil {
            return .prefix
        }
        if name.localizedCaseInsensitiveContains(query) {
            return .substring
        }
        return nil
    }
}

/// Value-type state machine for the cross-tab quick-search overlay
/// (`requirements/ui/sidebar/quick-search.md`).
public struct QuickSearchState: Equatable, Sendable {
    public var isPresented: Bool
    public var query: String
    public var selectedIndex: Int

    public init(isPresented: Bool = false, query: String = "", selectedIndex: Int = 0) {
        self.isPresented = isPresented
        self.query = query
        self.selectedIndex = max(0, selectedIndex)
    }

    /// Opens the overlay with a clean query and first-row highlight.
    public mutating func open() {
        isPresented = true
        query = ""
        selectedIndex = 0
    }

    /// Dismisses the overlay and clears transient query state.
    public mutating func dismiss() {
        isPresented = false
        query = ""
        selectedIndex = 0
    }

    /// Updates the live query and resets the highlighted row to the top match.
    public mutating func setQuery(_ newQuery: String) {
        guard newQuery != query else { return }
        query = newQuery
        selectedIndex = 0
    }

    /// Moves the highlighted row by `delta`, clamped to `0 ..< resultCount`.
    public mutating func moveSelection(_ delta: Int, resultCount: Int) {
        guard isPresented, resultCount > 0 else {
            selectedIndex = 0
            return
        }
        selectedIndex = min(max(selectedIndex + delta, 0), resultCount - 1)
    }

    /// Reconciles `selectedIndex` after the underlying roster changes while
    /// open: keeps the highlight on `previousSelectedID` if still present,
    /// otherwise clamps into bounds (or 0 when empty).
    public mutating func reconcileSelection(
        previousSelectedID: SidebarEntryID?,
        in results: [SidebarEntry]
    ) {
        guard !results.isEmpty else {
            selectedIndex = 0
            return
        }
        if let previousSelectedID,
           let idx = results.firstIndex(where: { $0.listID == previousSelectedID })
        {
            selectedIndex = idx
        } else {
            selectedIndex = min(max(selectedIndex, 0), results.count - 1)
        }
    }

    /// Current filtered results for `query` across `entries`.
    public func results(in entries: [SidebarEntry]) -> [SidebarEntry] {
        QuickSearchMatcher.results(for: query, in: entries)
    }

    /// Currently highlighted result, or `nil` when there are no matches.
    public func selectedEntry(in entries: [SidebarEntry]) -> SidebarEntry? {
        let matches = results(in: entries)
        guard !matches.isEmpty else { return nil }
        let clamped = min(max(selectedIndex, 0), matches.count - 1)
        return matches[clamped]
    }
}

/// Actions intercepted while the quick-search overlay is open
/// (`requirements/ui/sidebar/quick-search.md`, `requirements/ui/keyboard.md`).
public enum QuickSearchOverlayKeyAction: Equatable, Sendable {
    case moveUp
    case moveDown
    case confirm
    case dismiss
    case consumeNoOp
}

/// Pure keyboard routing rules for opening and driving quick search
/// (`requirements/ui/keyboard.md`, `requirements/ui/sidebar/quick-search.md`).
public enum QuickSearchKeyLogic {
    /// Returns `true` when a key-down event should open the quick-search overlay:
    /// - Exact `Cmd+F` anywhere in the main window (including editable fields).
    /// - Bare `F` (no Command/Shift/Option/Control modifiers) when keyboard
    ///   focus is not inside an editable text control.
    /// Never fires while a modal sheet/dialog is presented, while quick search
    /// is already open, or on key repeat.
    public static func shouldOpen(
        charactersIgnoringModifiers: String?,
        commandPressed: Bool,
        shiftPressed: Bool,
        optionPressed: Bool,
        controlPressed: Bool,
        isRepeat: Bool,
        isEditableTextFocused: Bool,
        isModalPresented: Bool,
        isAlreadyOpen: Bool
    ) -> Bool {
        guard !isModalPresented, !isAlreadyOpen, !isRepeat else { return false }
        guard charactersIgnoringModifiers?.lowercased() == "f" else { return false }

        if commandPressed {
            return !shiftPressed && !optionPressed && !controlPressed
        }
        guard !shiftPressed, !optionPressed, !controlPressed else { return false }
        return !isEditableTextFocused
    }

    /// Classifies a key-down event while the quick-search overlay is open.
    /// Returns `nil` when the event should pass through to the search input
    /// field (typing, cursor movement, clipboard shortcuts, IME composition).
    public static func overlayAction(
        keyCode: Int,
        charactersIgnoringModifiers: String?,
        commandPressed: Bool,
        shiftPressed: Bool,
        optionPressed: Bool,
        controlPressed: Bool,
        hasMarkedText: Bool
    ) -> QuickSearchOverlayKeyAction? {
        if hasMarkedText {
            return nil
        }

        let noModifiers = !commandPressed && !shiftPressed && !optionPressed && !controlPressed

        if noModifiers {
            switch keyCode {
            case 53: // Escape
                return .dismiss
            case 126: // Up Arrow
                return .moveUp
            case 125: // Down Arrow
                return .moveDown
            case 36, 76: // Return, Keypad Enter
                return .confirm
            default:
                break
            }
        }

        // Keep Tab inside the overlay so focus does not escape behind it.
        if keyCode == 48, !commandPressed, !optionPressed, !controlPressed {
            return .consumeNoOp
        }

        // Swallow repeated Cmd+F while already open.
        if charactersIgnoringModifiers?.lowercased() == "f",
           commandPressed, !shiftPressed, !optionPressed, !controlPressed
        {
            return .consumeNoOp
        }

        return nil
    }
}

/// Focus target to restore when dismissing quick search without activating a match
/// (`requirements/ui/sidebar/quick-search.md`).
public enum QuickSearchDismissFocus: Equatable, Sendable {
    case activityTrace(ActivityTraceControlID)
    case appFocus(AppFocusTarget)
    case firstResponder
    case clear
}

/// Pure focus-resolution rules for closing quick search on dismiss or confirm
/// (`requirements/ui/sidebar/quick-search.md`).
public enum QuickSearchFocusLogic {
    /// Resolves which focus target to restore when quick search is dismissed
    /// without selecting a row.
    public static func dismissTarget(
        priorAppFocus: AppFocusTarget?,
        wasVoiceButtonFocused: Bool,
        priorTraceControl: ActivityTraceControlID?,
        hasRestorableFirstResponder: Bool,
        hasComposer: Bool,
        hasSidebar: Bool,
        hasSubagentTree: Bool,
        hasQuickReply: Bool,
        availableTraceControls: [ActivityTraceControlID],
        availableVoiceClipActions: [VoiceClipAction] = []
    ) -> QuickSearchDismissFocus {
        if let control = priorTraceControl, availableTraceControls.contains(control) {
            return .activityTrace(control)
        }
        if wasVoiceButtonFocused && hasComposer {
            return .appFocus(.voiceButton)
        }
        if let target = priorAppFocus {
            let available: Bool
            switch target {
            case .composer: available = hasComposer
            case .sidebar: available = hasSidebar
            case .subagentTree: available = hasSubagentTree
            case .voiceButton: available = hasComposer
            case .quickReplyButton: available = hasQuickReply
            case let .voiceClipAction(action): available = availableVoiceClipActions.contains(action)
            case .activityTrace: available = false
            }
            if available {
                return .appFocus(target)
            }
        }
        return hasRestorableFirstResponder ? .firstResponder : .clear
    }

    /// Resolves which focus target receives focus after confirming a result.
    public static func confirmTarget(
        priorAppFocus: AppFocusTarget?,
        hasComposer: Bool,
        hasSidebar: Bool
    ) -> AppFocusTarget? {
        if priorAppFocus == .composer && hasComposer {
            return .composer
        }
        if hasSidebar {
            return .sidebar
        }
        if hasComposer {
            return .composer
        }
        return nil
    }
}
