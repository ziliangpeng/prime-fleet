/// Sidebar ordering (requirements/product.md P3), the per-list app state it
/// reads, and the persisted `AppState` (architecture.md A6). Both sidebar
/// lists — Bots (keyed by bot name) and Sessions (keyed by session id) —
/// share these rules (issue #24).
import Foundation

/// The two sidebar sections, in display order.
public struct SidebarSections: Equatable, Sendable {
    public let pinned: [SidebarEntry]
    public let recent: [SidebarEntry]

    public init(pinned: [SidebarEntry], recent: [SidebarEntry]) {
        self.pinned = pinned
        self.recent = recent
    }

    public static let empty = SidebarSections(pinned: [], recent: [])
}

/// A rename taken from a roster entry's `previousNames` (architecture.md A6).
public struct Rename: Equatable, Sendable {
    public let from: String
    public let to: String

    public init(from: String, to: String) {
        self.from = from
        self.to = to
    }
}

public enum SendMode: String, Codable, Sendable {
    case followUp
    case steer
}

/// Persisted state of one sidebar list (issue #24): pins and their manual
/// order, send/view times, and the selected row. Bots are keyed by name,
/// sessions by session id, so the two lists never read each other's records.
public struct SidebarListState: Equatable, Sendable {
    public var pinned: [String]
    public var lastSentAt: [String: Date]
    public var lastSeenAt: [String: Date]
    public var selected: String?

    public init(
        pinned: [String] = [],
        lastSentAt: [String: Date] = [:],
        lastSeenAt: [String: Date] = [:],
        selected: String? = nil
    ) {
        self.pinned = pinned
        self.lastSentAt = lastSentAt
        self.lastSeenAt = lastSeenAt
        self.selected = selected
    }

    /// Pins a row; a newly pinned row goes to the end of Pinned (P3).
    public mutating func pin(_ key: String) {
        guard !pinned.contains(key) else { return }
        pinned.append(key)
    }

    /// Unpins a row; it then falls into Recent by the automatic rules (P3).
    public mutating func unpin(_ key: String) {
        pinned.removeAll { $0 == key }
    }

    /// Moves a pinned row to a new position within Pinned; clamped, no-op for unpinned keys (P3).
    public mutating func move(_ key: String, toIndex index: Int) {
        guard let current = pinned.firstIndex(of: key) else { return }
        pinned.remove(at: current)
        pinned.insert(key, at: min(max(index, 0), pinned.count))
    }

    /// Records a successful send; this is the only thing that changes Recent order (P3).
    public mutating func recordSent(_ key: String, at date: Date) {
        lastSentAt[key] = date
    }

    /// Records that the user has viewed the row (clears the unread state; P4).
    public mutating func recordSeen(_ key: String, at date: Date) {
        lastSeenAt[key] = date
    }

    /// Moves one key's records to another key: when a provisional
    /// just-created row merges into the real roster row under a different
    /// key (#36). Same shape as `AppState.applyRenames`.
    mutating func moveRecord(from oldKey: String, to newKey: String) {
        if lastSentAt[oldKey] != nil, lastSentAt[newKey] == nil {
            lastSentAt[newKey] = lastSentAt[oldKey]
        }
        lastSentAt[oldKey] = nil
        if lastSeenAt[oldKey] != nil, lastSeenAt[newKey] == nil {
            lastSeenAt[newKey] = lastSeenAt[oldKey]
        }
        lastSeenAt[oldKey] = nil
        if let index = pinned.firstIndex(of: oldKey), !pinned.contains(newKey) {
            pinned[index] = newKey
        } else {
            pinned.removeAll { $0 == oldKey }
        }
        if selected == oldKey {
            selected = newKey
        }
    }
}

extension SidebarListState: Codable {
    /// Tolerates missing keys (the file is user-editable) but stays strict about wrong types.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pinned = try c.decodeIfPresent([String].self, forKey: .pinned) ?? []
        lastSentAt = try c.decodeIfPresent([String: Date].self, forKey: .lastSentAt) ?? [:]
        lastSeenAt = try c.decodeIfPresent([String: Date].self, forKey: .lastSeenAt) ?? [:]
        selected = try c.decodeIfPresent(String.self, forKey: .selected)
    }

    enum CodingKeys: String, CodingKey {
        case pinned, lastSentAt, lastSeenAt, selected
    }
}

/// Persisted app state (architecture.md A6). The Bots list keeps the legacy
/// flat fields (`pinned`, `lastSentAt`, `lastSeenAt`, `selected`) so existing
/// state files keep working; the Sessions list (issue #24) and the visible
/// list choice live in new fields with defaults.
public struct AppState: Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    /// Pinned bots in the user's display order (legacy bots-list field).
    public var pinned: [String]
    /// Time of the last successful send from this app, per bot name.
    public var lastSentAt: [String: Date]
    /// Time the user last viewed the bot, per bot name.
    public var lastSeenAt: [String: Date]
    /// The selected bot (legacy bots-list field).
    public var selected: String?
    /// Settings editable in the state file; nil means the default.
    public var terminalCommand: String?
    public var wakePrompt: String?
    /// Per-list state of the Sessions sidebar list (issue #24).
    public var sessionsList: SidebarListState
    /// Which sidebar list is visible; persisted so the choice survives restarts (#24).
    public var sidebarList: SidebarListKind
    /// When the subagent tree panel was last opened per sidebar key
    /// (bot name / session id; issue #50): a failure older than this is
    /// "seen", so the row's red dot is cleared.
    public var subagentPanelOpenedAt: [String: Date]

    public init(
        version: Int = 1,
        pinned: [String] = [],
        lastSentAt: [String: Date] = [:],
        lastSeenAt: [String: Date] = [:],
        selected: String? = nil,
        terminalCommand: String? = nil,
        wakePrompt: String? = nil,
        sessionsList: SidebarListState = SidebarListState(),
        sidebarList: SidebarListKind = .bots,
        subagentPanelOpenedAt: [String: Date] = [:]
    ) {
        self.version = version
        self.pinned = pinned
        self.lastSentAt = lastSentAt
        self.lastSeenAt = lastSeenAt
        self.selected = selected
        self.terminalCommand = terminalCommand
        self.wakePrompt = wakePrompt
        self.sessionsList = sessionsList
        self.sidebarList = sidebarList
        self.subagentPanelOpenedAt = subagentPanelOpenedAt
    }
}

extension AppState: Codable {
    enum CodingKeys: String, CodingKey {
        case version, pinned, lastSentAt, lastSeenAt, selected
        case terminalCommand, wakePrompt
        case sessionsList = "sessions"
        case sidebarList
        case subagentPanelOpenedAt
    }

    /// Tolerates missing keys (the file is user-editable) but stays strict about wrong types.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        pinned = try c.decodeIfPresent([String].self, forKey: .pinned) ?? []
        lastSentAt = try c.decodeIfPresent([String: Date].self, forKey: .lastSentAt) ?? [:]
        lastSeenAt = try c.decodeIfPresent([String: Date].self, forKey: .lastSeenAt) ?? [:]
        selected = try c.decodeIfPresent(String.self, forKey: .selected)
        terminalCommand = try c.decodeIfPresent(String.self, forKey: .terminalCommand)
        wakePrompt = try c.decodeIfPresent(String.self, forKey: .wakePrompt)
        sessionsList = try c.decodeIfPresent(SidebarListState.self, forKey: .sessionsList)
            ?? SidebarListState()
        sidebarList = try c.decodeIfPresent(SidebarListKind.self, forKey: .sidebarList) ?? .bots
        subagentPanelOpenedAt = try c.decodeIfPresent([String: Date].self, forKey: .subagentPanelOpenedAt) ?? [:]
    }
}

public extension AppState {
    /// The persisted state of one sidebar list. The Bots list is stored in the
    /// legacy flat fields; the Sessions list in `sessionsList`.
    func listState(_ list: SidebarListKind) -> SidebarListState {
        switch list {
        case .bots:
            return SidebarListState(
                pinned: pinned, lastSentAt: lastSentAt, lastSeenAt: lastSeenAt, selected: selected
            )
        case .sessions:
            return sessionsList
        }
    }

    /// Writes back the state of one sidebar list.
    mutating func updateList(_ list: SidebarListKind, with state: SidebarListState) {
        switch list {
        case .bots:
            pinned = state.pinned
            lastSentAt = state.lastSentAt
            lastSeenAt = state.lastSeenAt
            selected = state.selected
        case .sessions:
            sessionsList = state
        }
    }

    /// Pins a bot; a newly pinned bot goes to the end of Pinned (P3).
    mutating func pin(_ name: String) {
        var list = listState(.bots)
        list.pin(name)
        updateList(.bots, with: list)
    }

    /// Unpins a bot; it then falls into Recent by the automatic rules (P3).
    mutating func unpin(_ name: String) {
        var list = listState(.bots)
        list.unpin(name)
        updateList(.bots, with: list)
    }

    /// Moves a pinned bot to a new position within Pinned; clamped, no-op for unpinned names (P3).
    mutating func move(_ name: String, toIndex index: Int) {
        var list = listState(.bots)
        list.move(name, toIndex: index)
        updateList(.bots, with: list)
    }

    /// Records a successful send; this is the only thing that changes Recent order (P3).
    mutating func recordSent(_ name: String, at date: Date) {
        var list = listState(.bots)
        list.recordSent(name, at: date)
        updateList(.bots, with: list)
    }

    /// Records that the user has viewed the bot (clears the unread state; P4).
    mutating func recordSeen(_ name: String, at date: Date) {
        var list = listState(.bots)
        list.recordSeen(name, at: date)
        updateList(.bots, with: list)
    }

    /// Moves records from old names to new names after roster renames (A6).
    mutating func applyRenames(_ renames: [Rename]) {
        for rename in renames {
            if lastSentAt[rename.from] != nil && lastSentAt[rename.to] == nil {
                lastSentAt[rename.to] = lastSentAt[rename.from]
            }
            lastSentAt[rename.from] = nil
            if lastSeenAt[rename.from] != nil && lastSeenAt[rename.to] == nil {
                lastSeenAt[rename.to] = lastSeenAt[rename.from]
            }
            lastSeenAt[rename.from] = nil
            if let i = pinned.firstIndex(of: rename.from), !pinned.contains(rename.to) {
                pinned[i] = rename.to
            } else {
                pinned.removeAll { $0 == rename.from }
            }
            if selected == rename.from {
                selected = rename.to
            }
        }
    }
}

/// Pure ordering function (P3), shared by both lists (#24): Pinned in user
/// order, then Recent by last send, then by last activity.
public func orderSidebar(_ entries: [SidebarEntry], state: SidebarListState) -> SidebarSections {
    let byKey = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0) })
    let pinned = state.pinned.compactMap { byKey[$0] }
    let pinnedKeys = Set(state.pinned)
    let rest = entries.filter { !pinnedKeys.contains($0.key) }
    let messaged = rest
        .filter { state.lastSentAt[$0.key] != nil }
        .sorted {
            let a = state.lastSentAt[$0.key]!, b = state.lastSentAt[$1.key]!
            return a != b ? a > b : $0.key < $1.key
        }
    let neverMessaged = rest
        .filter { state.lastSentAt[$0.key] == nil }
        .sorted {
            switch ($0.lastActivityAt, $1.lastActivityAt) {
            case let (a?, b?): return a != b ? a > b : $0.key < $1.key
            case (nil, _?): return false
            case (_?, nil): return true
            default: return $0.key < $1.key
            }
        }
    return SidebarSections(pinned: pinned, recent: messaged + neverMessaged)
}
