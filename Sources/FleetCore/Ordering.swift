/// Sidebar ordering (requirements/product.md P3) and the app state it reads.
import Foundation

/// The minimal per-bot facts the ordering function needs. Issue #3's roster supplies them.
public struct SidebarBot: Equatable, Sendable {
    public let name: String
    /// The bot's last activity time from the daemon roster; nil when unknown.
    public let lastActivityAt: Date?

    public init(name: String, lastActivityAt: Date?) {
        self.name = name
        self.lastActivityAt = lastActivityAt
    }
}

/// The two sidebar sections, in display order.
public struct SidebarSections: Equatable, Sendable {
    public let pinned: [SidebarBot]
    public let recent: [SidebarBot]

    public init(pinned: [SidebarBot], recent: [SidebarBot]) {
        self.pinned = pinned
        self.recent = recent
    }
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

/// Persisted app state (architecture.md A6), keyed by bot name.
public struct AppState: Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    /// Pinned bots in the user's display order.
    public var pinned: [String]
    /// Time of the last successful send from this app, per bot name.
    public var lastSentAt: [String: Date]
    /// Time the user last viewed the bot, per bot name.
    public var lastSeenAt: [String: Date]
    public var selected: String?
    public var sendMode: SendMode
    /// Settings editable in the state file; nil means the default.
    public var terminalCommand: String?
    public var wakePrompt: String?

    public init(
        version: Int = 1,
        pinned: [String] = [],
        lastSentAt: [String: Date] = [:],
        lastSeenAt: [String: Date] = [:],
        selected: String? = nil,
        sendMode: SendMode = .followUp,
        terminalCommand: String? = nil,
        wakePrompt: String? = nil
    ) {
        self.version = version
        self.pinned = pinned
        self.lastSentAt = lastSentAt
        self.lastSeenAt = lastSeenAt
        self.selected = selected
        self.sendMode = sendMode
        self.terminalCommand = terminalCommand
        self.wakePrompt = wakePrompt
    }
}

extension AppState: Codable {
    enum CodingKeys: String, CodingKey {
        case version, pinned, lastSentAt, lastSeenAt, selected, sendMode
        case terminalCommand, wakePrompt
    }

    /// Tolerates missing keys (the file is user-editable) but stays strict about wrong types.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        pinned = try c.decodeIfPresent([String].self, forKey: .pinned) ?? []
        lastSentAt = try c.decodeIfPresent([String: Date].self, forKey: .lastSentAt) ?? [:]
        lastSeenAt = try c.decodeIfPresent([String: Date].self, forKey: .lastSeenAt) ?? [:]
        selected = try c.decodeIfPresent(String.self, forKey: .selected)
        sendMode = try c.decodeIfPresent(SendMode.self, forKey: .sendMode) ?? .followUp
        terminalCommand = try c.decodeIfPresent(String.self, forKey: .terminalCommand)
        wakePrompt = try c.decodeIfPresent(String.self, forKey: .wakePrompt)
    }
}

public extension AppState {
    /// Pins a bot; a newly pinned bot goes to the end of Pinned (P3).
    mutating func pin(_ name: String) {
        guard !pinned.contains(name) else { return }
        pinned.append(name)
    }

    /// Unpins a bot; it then falls into Recent by the automatic rules (P3).
    mutating func unpin(_ name: String) {
        pinned.removeAll { $0 == name }
    }

    /// Moves a pinned bot to a new position within Pinned; clamped, no-op for unpinned names (P3).
    mutating func move(_ name: String, toIndex index: Int) {
        guard let current = pinned.firstIndex(of: name) else { return }
        pinned.remove(at: current)
        pinned.insert(name, at: min(max(index, 0), pinned.count))
    }

    /// Records a successful send; this is the only thing that changes Recent order (P3).
    mutating func recordSent(_ name: String, at date: Date) {
        lastSentAt[name] = date
    }

    /// Records that the user has viewed the bot (clears the unread state; P4).
    mutating func recordSeen(_ name: String, at date: Date) {
        lastSeenAt[name] = date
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

/// Pure ordering function (P3): Pinned in user order, then Recent by last send, then by last activity.
public func orderSidebar(_ bots: [SidebarBot], state: AppState) -> SidebarSections {
    let byName = Dictionary(uniqueKeysWithValues: bots.map { ($0.name, $0) })
    let pinned = state.pinned.compactMap { byName[$0] }
    let pinnedNames = Set(state.pinned)
    let rest = bots.filter { !pinnedNames.contains($0.name) }
    let messaged = rest
        .filter { state.lastSentAt[$0.name] != nil }
        .sorted {
            let a = state.lastSentAt[$0.name]!, b = state.lastSentAt[$1.name]!
            return a != b ? a > b : $0.name < $1.name
        }
    let neverMessaged = rest
        .filter { state.lastSentAt[$0.name] == nil }
        .sorted {
            switch ($0.lastActivityAt, $1.lastActivityAt) {
            case let (a?, b?): return a != b ? a > b : $0.name < $1.name
            case (nil, _?): return false
            case (_?, nil): return true
            default: return $0.name < $1.name
            }
        }
    return SidebarSections(pinned: pinned, recent: messaged + neverMessaged)
}
