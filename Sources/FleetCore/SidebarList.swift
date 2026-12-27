/// The two sidebar lists (issue #24): FleetOS bots and non-bot root sessions,
/// and the shared row model both lists use.
import Foundation

/// Which list the sidebar shows (requirements/ui/sidebar.md). Persisted in `state.json`.
public enum SidebarListKind: String, Codable, Sendable, CaseIterable {
    /// Active FleetOS bots from `fleet.json` without `long-running` or `cron` labels, keyed by bot name.
    case bots
    /// Other root Prime Agent sessions from the daemon list, keyed by session id.
    case sessions
    /// Active FleetOS bots from `fleet.json` labeled `long-running` (and not `cron`), keyed by bot name.
    case longRunning
    /// Active FleetOS bots from `fleet.json` labeled `cron` (takes precedence over `long-running`), keyed by bot name.
    case cron

    public static let longRunningLabelID = "long-running"
    public static let cronLabelID = "cron"

    /// All sidebar tabs backed by FleetOS bots from `fleet.json`.
    public static let botLists: [SidebarListKind] = [.bots, .longRunning, .cron]

    /// True for bot-backed lists (`B`, `L`, `C`); presentation in Bots does not change a session's kind.
    public var isBotList: Bool {
        self != .sessions
    }

    /// Single-letter tab label rendered in the sidebar switcher (`B`, `S`, `L`, `C`).
    public var shortLabel: String {
        switch self {
        case .bots: return "B"
        case .sessions: return "S"
        case .longRunning: return "L"
        case .cron: return "C"
        }
    }

    /// Full human-readable name used in tooltips, accessibility labels, and menus.
    public var title: String {
        switch self {
        case .bots: return "Bots"
        case .sessions: return "Sessions"
        case .longRunning: return "Long Running"
        case .cron: return "Cron"
        }
    }

    /// Noun used in menu items and shortcut labels ("Go to Bot 2" / "Go to Session 2").
    public var rowNoun: String {
        isBotList ? "Bot" : "Session"
    }

    /// Next tab in the `Cmd+E` / `Ctrl+Tab` cycle: `B → S → L → C → B`.
    public var next: SidebarListKind {
        switch self {
        case .bots: return .sessions
        case .sessions: return .longRunning
        case .longRunning: return .cron
        case .cron: return .bots
        }
    }

    /// Previous tab in the `Cmd+Shift+E` reverse cycle: `B → C → L → S → B`.
    public var previous: SidebarListKind {
        switch self {
        case .bots: return .cron
        case .sessions: return .bots
        case .longRunning: return .sessions
        case .cron: return .longRunning
        }
    }

    /// Adjacent tab to the left in the switcher (`nil` at the leading edge).
    public var leftNeighbor: SidebarListKind? {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self), idx > 0 else { return nil }
        return all[idx - 1]
    }

    /// Adjacent tab to the right in the switcher (`nil` at the trailing edge).
    public var rightNeighbor: SidebarListKind? {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self), idx + 1 < all.count else { return nil }
        return all[idx + 1]
    }

    /// Classifies an active FleetOS bot into its sidebar tab from its explicit
    /// `fleet.json` label IDs. `cron` takes precedence over `long-running` so a
    /// dual-tagged bot appears only in Cron.
    public static func botTab(for labels: [BotLabel]) -> SidebarListKind {
        let ids = Set(labels.map(\.id))
        if ids.contains(cronLabelID) { return .cron }
        if ids.contains(longRunningLabelID) { return .longRunning }
        return .bots
    }

    /// Tooltip string for the sidebar tab button, including full name, count breakdown, and shortcut.
    public func tooltip(counts: SidebarTabCounts) -> String {
        let shortcut: String
        switch self {
        case .bots: shortcut = "⌘⇧["
        case .sessions: shortcut = "⌘⇧]"
        case .longRunning, .cron: shortcut = "⌘E"
        }
        return "\(title): \(counts.attention) unread, \(counts.running) running, \(counts.total) total (\(shortcut))"
    }

    /// Accessibility label for the sidebar tab button, including full name and count breakdown.
    public func accessibilityLabel(counts: SidebarTabCounts) -> String {
        "\(title), \(counts.attention) unread, \(counts.running) running, \(counts.total) total"
    }
}

/// Per-tab row counts displayed as `yellow / green / total` (requirements/ui/sidebar.md),
/// following the same precedence as `SidebarRowStatusTint`: working (green) takes precedence
/// over unread (yellow).
public struct SidebarTabCounts: Equatable, Sendable {
    /// Idle unread rows (yellow / amber tint).
    public let attention: Int
    /// Working rows (green tint; root or any subagent running, even if unread).
    public let running: Int
    /// Total visible rows in the tab.
    public let total: Int

    public init(attention: Int = 0, running: Int = 0, total: Int = 0) {
        self.attention = attention
        self.running = running
        self.total = total
    }

    public static let zero = SidebarTabCounts()
}

/// The background tint for a row in either sidebar list (requirements/ui/sidebar/rows.md).
public enum SidebarRowStatusTint: Equatable, Sendable {
    case running
    case needsAttention
    case idle
}

/// Canonical identity of a sidebar row: its source list and its key in that
/// list. Per-row runtime state uses this pair regardless of presentation.
public struct SidebarEntryID: Hashable, Sendable {
    public let list: SidebarListKind
    public let key: String

    public init(_ list: SidebarListKind, _ key: String) {
        self.list = list
        self.key = key
    }
}

/// One sidebar row, shared by both lists (issue #24): bots and non-bot
/// sessions get the same ordering, pins, unread dot, working indicator,
/// context menu, shortcuts, sending and waking. Only identity and display
/// name differ.
public struct SidebarEntry: Equatable, Identifiable, Sendable {
    public let kind: SidebarListKind
    /// Identity within the list: the bot's name, or the session's id (requirements/system/identity.md, #24).
    public let key: String
    /// What the row shows: bot/session name, or the first characters of the
    /// session's first message when it has no name (rendered in italics, requirements/ui/sidebar/rows.md).
    public let displayName: String
    /// True when `displayName` was derived from the first message (requirements/ui/sidebar/rows.md).
    public let isDisplayNameDerived: Bool
    /// The session routing id (durable session id when known, else the bot
    /// name or live `activeSessionId` alias); changes on bot rebirth.
    public let sessionId: String
    /// The confirmed durable session id when reported by `fleet.json` or the
    /// daemon, or `nil` when `sessionId` is only a bot-name or live-id fallback.
    public let durableSessionId: String?
    /// The daemon's live session id while online; what `attach` needs.
    public let activeSessionId: String?
    public let isOnline: Bool
    /// True while the session is running a turn (`activity == "working"`).
    public let isWorking: Bool
    public let lastActivityAt: Date?
    /// Saved-session file path used when waking this entry offline: the
    /// daemon list row's `sessionFile` for sessions. Bots derive the path
    /// from the agent directory instead (this stays `nil` for them).
    public let savedSessionPath: String?
    public let workingDirectory: String?
    /// Runtime status from the daemon `list` row (model, thinking level,
    /// activity detail, subagents, cron, queued messages, usage), shown in
    /// the status line under the input bar (#32); nil when unknown.
    public let status: SessionStatus?
    public let labels: [BotLabel]

    public init(
        kind: SidebarListKind,
        key: String,
        displayName: String? = nil,
        isDisplayNameDerived: Bool = false,
        sessionId: String? = nil,
        hasDurableSessionId: Bool? = nil,
        activeSessionId: String? = nil,
        isOnline: Bool = false,
        isWorking: Bool = false,
        lastActivityAt: Date? = nil,
        savedSessionPath: String? = nil,
        status: SessionStatus? = nil,
        workingDirectory: String? = nil,
        labels: [BotLabel] = []
    ) {
        self.kind = kind
        self.key = key
        self.displayName = displayName ?? key
        self.isDisplayNameDerived = isDisplayNameDerived
        let resolvedSessionId = sessionId ?? key
        self.sessionId = resolvedSessionId
        if let hasDurableSessionId {
            self.durableSessionId = hasDurableSessionId ? resolvedSessionId : nil
        } else {
            self.durableSessionId = (kind == .sessions) ? resolvedSessionId : sessionId
        }
        self.activeSessionId = activeSessionId
        self.isOnline = isOnline
        self.isWorking = isWorking
        self.lastActivityAt = lastActivityAt
        self.savedSessionPath = savedSessionPath
        self.workingDirectory = workingDirectory
        self.status = status
        self.labels = labels
    }

    public var id: String { key }

    public var listID: SidebarEntryID { SidebarEntryID(kind, key) }

    /// A copy assigned to another sidebar list (used when normalizing bot-tab membership).
    public func withKind(_ newKind: SidebarListKind) -> SidebarEntry {
        SidebarEntry(
            kind: newKind,
            key: key,
            displayName: displayName,
            isDisplayNameDerived: isDisplayNameDerived,
            sessionId: sessionId,
            hasDurableSessionId: durableSessionId != nil,
            activeSessionId: activeSessionId,
            isOnline: isOnline,
            isWorking: isWorking,
            lastActivityAt: lastActivityAt,
            savedSessionPath: savedSessionPath,
            status: status,
            workingDirectory: workingDirectory,
            labels: labels
        )
    }

    /// A copy with new liveness, as reported right after waking the entry
    /// offline through the daemon.
    public func withLiveState(
        activeSessionId: String?,
        isOnline: Bool,
        isWorking: Bool,
        lastActivityAt: Date?
    ) -> SidebarEntry {
        SidebarEntry(
            kind: kind,
            key: key,
            displayName: displayName,
            isDisplayNameDerived: isDisplayNameDerived,
            sessionId: sessionId,
            hasDurableSessionId: durableSessionId != nil,
            activeSessionId: activeSessionId,
            isOnline: isOnline,
            isWorking: isWorking,
            lastActivityAt: lastActivityAt,
            savedSessionPath: savedSessionPath,
            status: status,
            workingDirectory: workingDirectory,
            labels: labels
        )
    }
}

/// Display name for an unnamed session (issue #24): the first characters of
/// its first message, as a single line, truncated (requirements/system/roster.md).
/// A leading line carrying the retired effort feature's tag (issue #413) is
/// skipped, so sessions created during that feature's window keep distinct
/// titles instead of all showing the same tag.
public enum SessionDisplayName {
    public static let maxLength = 48

    /// The exact tag lines the removed effort feature (#399) wrote at the
    /// start of a session's first message.
    private static let retiredEffortTagLines: Set<String> = [
        "[agent-effort: interactive]", "[agent-effort: balanced]", "[agent-effort: deep]",
    ]

    public static func from(firstMessage: String?) -> String? {
        guard let firstMessage else { return nil }
        let firstLine = firstMessage.prefix { !$0.isNewline }
        guard !firstLine.isEmpty else { return nil }
        if retiredEffortTagLines.contains(firstLine.trimmingCharacters(in: .whitespaces)) {
            return firstMessage.dropFirst(firstLine.count).split(
                omittingEmptySubsequences: false, whereSeparator: \.isNewline
            ).lazy.compactMap { title(fromLine: $0) }.first
                ?? title(fromLine: firstLine)
        }
        return title(fromLine: firstLine)
    }

    private static func title(fromLine line: some StringProtocol) -> String? {
        let collapsed = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= maxLength { return collapsed }
        return String(collapsed.prefix(maxLength)) + "…"
    }
}

/// Pure decision logic for the sidebar-list keyboard switching (issue #24, #272,
/// requirements/ui/keyboard.md): plain Control-Tab cycles forward
/// `B → S → L → C → B`, exact Cmd+Shift+E cycles in reverse `B → C → L → S → B`;
/// any other modifier combination is left to AppKit's normal behavior.
public enum SidebarToggleKeyLogic {
    public static func shouldToggle(
        charactersIgnoringModifiers: String?,
        controlPressed: Bool,
        optionPressed: Bool,
        commandPressed: Bool,
        shiftPressed: Bool
    ) -> Bool {
        guard charactersIgnoringModifiers == "\t" else { return false }
        return controlPressed && !optionPressed && !commandPressed && !shiftPressed
    }

    /// Exact `Cmd+Shift+E` only: Command and Shift held, no Option or
    /// Control, on the layout's E key (case-insensitive, so the shifted
    /// uppercase `E` and an unshifted `e` both match). Every other
    /// combination is left to AppKit (the `Cmd+E` menu item keeps owning
    /// the forward cycle).
    public static func shouldReverseCycle(
        charactersIgnoringModifiers: String?,
        controlPressed: Bool,
        optionPressed: Bool,
        commandPressed: Bool,
        shiftPressed: Bool
    ) -> Bool {
        guard charactersIgnoringModifiers?.lowercased() == "e" else { return false }
        return commandPressed && shiftPressed && !optionPressed && !controlPressed
    }
}
