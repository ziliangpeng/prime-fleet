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
    /// existing sidebar order (`B -> S -> L -> C`).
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
    public private(set) var isPresented = false
    public private(set) var query = ""
    public private(set) var highlightedEntryID: SidebarEntryID?
    private var lastHighlightedIndex = 0

    public init() {}

    /// Opens the overlay with a clean query and first-row highlight.
    public mutating func open(in entries: [SidebarEntry]) {
        self = QuickSearchState()
        isPresented = true
        highlight(at: 0, in: entries)
    }

    /// Dismisses the overlay and clears transient query state.
    public mutating func dismiss() {
        self = QuickSearchState()
    }

    /// Updates the live query and resets the highlighted row to the top match.
    public mutating func setQuery(_ newQuery: String, in entries: [SidebarEntry]) {
        guard newQuery != query else { return }
        query = newQuery
        let matches = results(in: entries)
        highlight(at: 0, in: matches)
    }

    /// Moves from the current position of the highlighted identity, not its old index.
    public mutating func moveSelection(_ delta: Int, in entries: [SidebarEntry]) {
        guard isPresented else { return }
        let matches = results(in: entries)
        let index = selectionIndex(in: matches)
        highlight(at: index + delta, in: matches)
    }

    /// Keeps the same highlighted ID after a refresh, or picks a nearby match if it vanished.
    public mutating func reconcileSelection(in results: [SidebarEntry]) {
        let index = selectionIndex(in: results)
        highlight(at: index, in: results)
    }

    private func selectionIndex(in results: [SidebarEntry]) -> Int {
        results.firstIndex { $0.listID == highlightedEntryID }
            ?? min(lastHighlightedIndex, max(0, results.count - 1))
    }

    private mutating func highlight(at index: Int, in results: [SidebarEntry]) {
        lastHighlightedIndex = min(max(index, 0), max(0, results.count - 1))
        highlightedEntryID = results.indices.contains(lastHighlightedIndex)
            ? results[lastHighlightedIndex].listID : nil
    }

    /// Current filtered results for `query` across `entries`.
    public func results(in entries: [SidebarEntry]) -> [SidebarEntry] {
        QuickSearchMatcher.results(for: query, in: entries)
    }

    /// Resolve the highlighted identity against the latest matches, even before the view reconciles.
    public func selectedEntry(in entries: [SidebarEntry]) -> SidebarEntry? {
        results(in: entries).first { $0.listID == highlightedEntryID }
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
        hasComposerEditor: Bool = true,
        hasSidebar: Bool,
        hasSubagentTree: Bool,
        hasQuickReply: Bool,
        availableTraceControls: [ActivityTraceControlID],
        availableVoiceClipActions: [VoiceClipAction] = [],
        hasVoiceClipDisclosure: Bool = false,
        availableBotLinks: [BotLinkFocusID] = []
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
            // The recording strip replaces the composer editor while a
            // recording runs (issue #429): only a mounted editor restores;
            // the mic / Stop slot below stays mounted and keeps restoring.
            case .composer: available = hasComposer && hasComposerEditor
            case .sidebar: available = hasSidebar
            case .subagentTree: available = hasSubagentTree
            case .voiceButton: available = hasComposer
            case .quickReplyButton: available = hasQuickReply
            case let .voiceClipAction(action): available = availableVoiceClipActions.contains(action)
            case .voiceClipDisclosure: available = hasComposer && hasVoiceClipDisclosure
            // A bot link restores only while the live link list still
            // contains it; a stale link clears like a stale trace control
            // (issue #302). Activity trace never restores through this
            // switch: it restores via `priorTraceControl` above.
            case let .botLink(id): available = availableBotLinks.contains(id)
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
        hasComposerEditor: Bool = true,
        hasSidebar: Bool
    ) -> AppFocusTarget? {
        if priorAppFocus == .composer && hasComposer && hasComposerEditor {
            return .composer
        }
        if hasSidebar {
            return .sidebar
        }
        if hasComposer && hasComposerEditor {
            return .composer
        }
        return nil
    }
}
