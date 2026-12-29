/// Sidebar ordering (requirements/ui/sidebar.md), the per-list app state it
/// reads, and the persisted `AppState` (requirements/system/persistence.md). Both sidebar
/// lists — Bots (keyed by bot name) and Sessions (keyed by session id) —
/// share these rules (issue #24).
import Foundation

/// The native sidebar sections, in display order.
public struct SidebarSections: Equatable, Sendable {
    public let staff: [StaffTreeRow]
    public let pinned: [SidebarEntry]
    public let recent: [SidebarEntry]

    /// The Staff rows' entries, top to bottom.
    public var fixed: [SidebarEntry] { staff.map(\.entry) }

    public init(staff: [StaffTreeRow] = [], pinned: [SidebarEntry], recent: [SidebarEntry]) {
        self.staff = staff
        self.pinned = pinned
        self.recent = recent
    }

    func presentedEntries(projectedSessions: [SidebarEntry] = [], recentRows: [SidebarEntry]? = nil) -> [SidebarEntry] {
        fixed + pinned + projectedSessions + (recentRows ?? recent)
    }

    public static let empty = SidebarSections(pinned: [], recent: [])
}

func loadFixedBotNames(from defaults: UserDefaults) -> [String] {
    defaults.object(forKey: "fixedBotNames") as? [String] ?? []
}

/// A rename taken from a roster entry's `previousNames` (requirements/system/identity.md).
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
    public var pinnedOrderLocked: Bool
    public var lastSentAt: [String: Date]
    public var lastSeenAt: [String: Date]
    public var selected: String?

    public init(
        pinned: [String] = [],
        lastSentAt: [String: Date] = [:],
        lastSeenAt: [String: Date] = [:],
        selected: String? = nil,
        pinnedOrderLocked: Bool = true
    ) {
        self.pinned = pinned
        self.pinnedOrderLocked = pinnedOrderLocked
        self.lastSentAt = lastSentAt
        self.lastSeenAt = lastSeenAt
        self.selected = selected
    }

    /// Appends a pin to the saved manual order (requirements/ui/sidebar.md).
    public mutating func pin(_ key: String) {
        guard !pinned.contains(key) else { return }
        pinned.append(key)
    }

    /// Unpins a row; it then falls into Recent by the automatic rules (requirements/ui/sidebar.md).
    public mutating func unpin(_ key: String) {
        pinned.removeAll { $0 == key }
    }

    /// Moves a pinned row to a new position within Pinned; clamped, no-op for unpinned keys (requirements/ui/sidebar.md).
    public mutating func move(_ key: String, toIndex index: Int) {
        guard let current = pinned.firstIndex(of: key) else { return }
        pinned.remove(at: current)
        pinned.insert(key, at: min(max(index, 0), pinned.count))
    }

    /// Records a successful send in the persisted list state.
    public mutating func recordSent(_ key: String, at date: Date) {
        lastSentAt[key] = date
    }

    /// Records that the user has viewed the row (clears the unread state; requirements/system/roster.md).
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
    /// A missing or malformed lock preference means locked. Other keys retain their existing types.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pinned = try c.decodeIfPresent([String].self, forKey: .pinned) ?? []
        lastSentAt = try c.decodeIfPresent([String: Date].self, forKey: .lastSentAt) ?? [:]
        lastSeenAt = try c.decodeIfPresent([String: Date].self, forKey: .lastSeenAt) ?? [:]
        selected = try c.decodeIfPresent(String.self, forKey: .selected)
        pinnedOrderLocked = (try? c.decodeIfPresent(Bool.self, forKey: .pinnedOrderLocked)) ?? true
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(pinned, forKey: .pinned)
        try c.encode(lastSentAt, forKey: .lastSentAt)
        try c.encode(lastSeenAt, forKey: .lastSeenAt)
        try c.encodeIfPresent(selected, forKey: .selected)
        if !pinnedOrderLocked {
            try c.encode(false, forKey: .pinnedOrderLocked)
        }
    }

    enum CodingKeys: String, CodingKey {
        case pinned, lastSentAt, lastSeenAt, selected, pinnedOrderLocked
    }
}

/// User-configured voice input settings (issue #115), persisted under
/// `voiceInput` in the state file. Everything is user-supplied: no endpoint,
/// model or secret is hardcoded in the app.
public struct VoiceInputConfig: Codable, Equatable, Sendable {
    /// OpenAI-compatible `POST /v1/audio/transcriptions` endpoint,
    /// e.g. `https://api.example.com/v1/audio/transcriptions`.
    public var endpointURL: String
    /// Transcription model name, e.g. `whisper-1`.
    public var model: String
    /// Optional command whose trimmed stdout is the Bearer token. A value
    /// without whitespace runs as the executable directly; anything else
    /// runs via `/bin/sh -c`.
    public var apiKeyCommand: String?
    /// Optional environment variable holding the Bearer token, used when
    /// `apiKeyCommand` is nil.
    public var apiKeyEnvVar: String?
    /// Optional transcription hint, sent as the multipart `prompt` field.
    public var prompt: String?

    public init(
        endpointURL: String,
        model: String,
        apiKeyCommand: String? = nil,
        apiKeyEnvVar: String? = nil,
        prompt: String? = nil
    ) {
        self.endpointURL = endpointURL
        self.model = model
        self.apiKeyCommand = apiKeyCommand
        self.apiKeyEnvVar = apiKeyEnvVar
        self.prompt = prompt
    }
}

/// Persisted app state (requirements/system/persistence.md). Both sidebar lists are stored
/// as `SidebarListState` objects (`bots` and `sessions`); the flat
/// `pinned`/`lastSentAt`/`lastSeenAt`/`selected` fields of version 1 files
/// are still read (as the Bots list) but no longer written — the first save
/// migrates them into the `bots` object (issue #11).
public struct AppState: Equatable, Sendable {
    public static let currentVersion = 2

    public var version: Int
    /// Pinned bots in saved manual order (legacy bots-list field).
    public var pinned: [String]
    public var pinnedOrderLocked: Bool
    /// Time of the last successful send from this app, per bot name.
    public var lastSentAt: [String: Date]
    /// Time the user last viewed the bot, per bot name.
    public var lastSeenAt: [String: Date]
    /// The selected bot (legacy bots-list field).
    public var selected: String?
    /// Settings editable in the state file; nil means the default.
    public var wakePrompt: String?
    /// Per-list state of the Sessions sidebar list (issue #24).
    public var sessionsList: SidebarListState
    /// Per-list state of the Long Running bots sidebar list.
    public var longRunningList: SidebarListState
    /// Per-list state of the Cron bots sidebar list.
    public var cronList: SidebarListState
    /// Which sidebar list is visible; persisted so the choice survives restarts (#24).
    public var sidebarList: SidebarListKind
    /// Whether the sidebar is shown. A missing preference means visible.
    public var sidebarVisible: Bool? = nil
    /// Per sidebar key (bot name / session id), the session ids of failed
    /// subagent descendants the user has already seen (issues #50, #473):
    /// opening the panel on a root records the ids of its current failed
    /// descendants (both each row's live id and its durable id), and the
    /// red dot re-arms only for a failure whose id is not in the set — so
    /// a roster refresh that only bumps a failed row's timestamps never
    /// re-arms a cleared dot.
    public var subagentSeenFailedChildren: [String: Set<String>]
    /// The subagent panel's user-chosen width in points (issue #64); nil
    /// means the default width (never dragged, or a state file from before
    /// the panel was resizable). The raw value is stored; readers clamp it
    /// into `SubagentPanelWidth`'s range.
    public var subagentPanelWidth: Double?
    public var sideQuestionLayoutMode: SideQuestionLayoutMode
    /// Session keys the user archived from the Sessions list (issue #99),
    /// most recent first. They stay out of the active list (Pinned/Recent)
    /// and feed the Archived footer until restored.
    public var archivedSessionKeys: [String]
    /// Durable session IDs opted into the Sessions section of Bots.
    public var botsSessions: Set<String>
    /// Opted-in bot names and their last known durable IDs, which disambiguate old aliases.
    public var botsLongRunning: [String: String]
    /// Voice input settings (issue #115); nil disables the mic button.
    public var voiceInput: VoiceInputConfig?
    /// Path to the folder storing voice clips (issue #169): `index.json`
    /// and `<uuid>.wav`. `nil` (or an empty string) means the default
    /// `<state-dir>/voice-clips` directory. A leading `~/` expands against
    /// the current user's home directory.
    public var voiceClipsDirectory: String?
    /// Optional voice clip history cap (issue #169), `>= 1`. Unsent drafts
    /// are exempt. `nil` means `VoiceClipStore.defaultMaxClips`.
    public var voiceClipsMaxCount: Int?
    public init(
        version: Int = currentVersion,
        pinned: [String] = [],
        lastSentAt: [String: Date] = [:],
        lastSeenAt: [String: Date] = [:],
        selected: String? = nil,
        pinnedOrderLocked: Bool = true,
        wakePrompt: String? = nil,
        sessionsList: SidebarListState = SidebarListState(),
        longRunningList: SidebarListState = SidebarListState(),
        cronList: SidebarListState = SidebarListState(),
        sidebarList: SidebarListKind = .bots,
        subagentSeenFailedChildren: [String: Set<String>] = [:],
        subagentPanelWidth: Double? = nil,
        sideQuestionLayoutMode: SideQuestionLayoutMode = .inline,
        archivedSessionKeys: [String] = [],
        botsSessions: Set<String> = [],
        botsLongRunning: [String: String] = [:],
        voiceInput: VoiceInputConfig? = nil,
        voiceClipsDirectory: String? = nil,
        voiceClipsMaxCount: Int? = nil
    ) {
        self.version = version
        self.pinned = pinned
        self.pinnedOrderLocked = pinnedOrderLocked
        self.lastSentAt = lastSentAt
        self.lastSeenAt = lastSeenAt
        self.selected = selected
        self.wakePrompt = wakePrompt
        self.sessionsList = sessionsList
        self.longRunningList = longRunningList
        self.cronList = cronList
        self.sidebarList = sidebarList
        self.subagentSeenFailedChildren = subagentSeenFailedChildren
        self.subagentPanelWidth = subagentPanelWidth
        self.sideQuestionLayoutMode = sideQuestionLayoutMode
        self.archivedSessionKeys = archivedSessionKeys
        self.botsSessions = botsSessions
        self.botsLongRunning = botsLongRunning
        self.voiceInput = voiceInput
        self.voiceClipsDirectory = voiceClipsDirectory
        self.voiceClipsMaxCount = voiceClipsMaxCount
    }
}

extension AppState: Codable {
    enum CodingKeys: String, CodingKey {
        // Legacy flat Bots-list fields (version 1): read-only, never written.
        case pinned, lastSentAt, lastSeenAt, selected
        case wakePrompt
        case botsList = "bots"
        case sessionsList = "sessions"
        case longRunningList = "longRunning"
        case cronList = "cron"
        case sidebarList
        case sidebarVisible
        case subagentSeenFailedChildren
        case version
        case subagentPanelWidth
        case sideQuestionLayoutMode
        case archivedSessionKeys, botsSessions, botsLongRunning
        case voiceInput
        case voiceClipsDirectory
        case voiceClipsMaxCount
    }

    /// Tolerates missing keys (the file is user-editable) but stays strict
    /// about wrong types. Version 1 files carry the Bots list in the flat
    /// fields; version 2 carries both lists as objects. Reading accepts
    /// either, writing emits only the object form (issue #11).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        if let bots = try c.decodeIfPresent(SidebarListState.self, forKey: .botsList) {
            pinned = bots.pinned
            lastSentAt = bots.lastSentAt
            lastSeenAt = bots.lastSeenAt
            selected = bots.selected
            pinnedOrderLocked = bots.pinnedOrderLocked
        } else {
            // Legacy flat Bots-list fields (state version 1).
            pinned = try c.decodeIfPresent([String].self, forKey: .pinned) ?? []
            lastSentAt = try c.decodeIfPresent([String: Date].self, forKey: .lastSentAt) ?? [:]
            lastSeenAt = try c.decodeIfPresent([String: Date].self, forKey: .lastSeenAt) ?? [:]
            selected = try c.decodeIfPresent(String.self, forKey: .selected)
            pinnedOrderLocked = true
        }
        wakePrompt = try c.decodeIfPresent(String.self, forKey: .wakePrompt)
        sessionsList = try c.decodeIfPresent(SidebarListState.self, forKey: .sessionsList)
            ?? SidebarListState()
        longRunningList = try c.decodeIfPresent(SidebarListState.self, forKey: .longRunningList)
            ?? SidebarListState()
        cronList = try c.decodeIfPresent(SidebarListState.self, forKey: .cronList)
            ?? SidebarListState()
        sidebarList = try c.decodeIfPresent(SidebarListKind.self, forKey: .sidebarList) ?? .bots
        sidebarVisible = try c.decodeIfPresent(Bool.self, forKey: .sidebarVisible)
        // Issue #473: tolerant like the rest — a missing or wrongly typed
        // key degrades to "nothing seen". The legacy `subagentPanelOpenedAt`
        // timestamps (issue #50) are not in `CodingKeys`, so old `state.json`
        // files load cleanly; their seen state is dropped once and the next
        // panel open records the identity-keyed form.
        subagentSeenFailedChildren = (try? c.decodeIfPresent(
            [String: Set<String>].self, forKey: .subagentSeenFailedChildren
        )) ?? [:]
        subagentPanelWidth = try c.decodeIfPresent(Double.self, forKey: .subagentPanelWidth)
        sideQuestionLayoutMode = (try? c.decodeIfPresent(SideQuestionLayoutMode.self, forKey: .sideQuestionLayoutMode)) ?? .inline
        // A legacy `"timestampMode"` key (issue #76, removed by #124) is not
        // in `CodingKeys`, so `KeyedDecodingContainer` ignores it: old
        // `state.json` files load cleanly without it.
        // Issue #99: tolerant like the rest — a missing or wrongly typed
        // key degrades to "nothing archived" instead of failing the state.
        archivedSessionKeys = (try? c.decodeIfPresent([String].self, forKey: .archivedSessionKeys)) ?? []
        botsSessions = (try? c.decodeIfPresent(Set<String>.self, forKey: .botsSessions)) ?? []
        botsLongRunning = (try? c.decodeIfPresent([String: String].self, forKey: .botsLongRunning)) ?? [:]
        // Issue #115: tolerant like the rest — a missing or wrongly typed
        // key degrades to "voice input off" instead of failing the state.
        voiceInput = (try? c.decodeIfPresent(VoiceInputConfig.self, forKey: .voiceInput)) ?? nil
        // Issue #169: tolerant like the rest — a missing or wrongly typed
        // key degrades to the default (no custom directory, standard cap)
        // instead of failing the whole state.
        voiceClipsDirectory = (try? c.decodeIfPresent(String.self, forKey: .voiceClipsDirectory)) ?? nil
        voiceClipsMaxCount = (try? c.decodeIfPresent(Int.self, forKey: .voiceClipsMaxCount)) ?? nil
        // Legacy Agent Effort keys (issue #399, feature removed) are not in
        // `CodingKeys`, so `KeyedDecodingContainer` ignores them: old
        // `state.json` files load cleanly and the next save drops them.
    }

    /// Writes only the unified form (issue #11): both lists as objects, the
    /// legacy flat fields never serialized again.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.currentVersion, forKey: .version)
        try c.encodeIfPresent(wakePrompt, forKey: .wakePrompt)
        try c.encode(listState(.bots), forKey: .botsList)
        try c.encode(sessionsList, forKey: .sessionsList)
        if longRunningList != SidebarListState() {
            try c.encode(longRunningList, forKey: .longRunningList)
        }
        if cronList != SidebarListState() {
            try c.encode(cronList, forKey: .cronList)
        }
        try c.encode(sidebarList, forKey: .sidebarList)
        try c.encodeIfPresent(sidebarVisible, forKey: .sidebarVisible)
        if !subagentSeenFailedChildren.isEmpty {
            try c.encode(subagentSeenFailedChildren.mapValues { $0.sorted() }, forKey: .subagentSeenFailedChildren)
        }
        try c.encodeIfPresent(subagentPanelWidth, forKey: .subagentPanelWidth)
        try c.encode(sideQuestionLayoutMode, forKey: .sideQuestionLayoutMode)
        if !archivedSessionKeys.isEmpty {
            try c.encode(archivedSessionKeys, forKey: .archivedSessionKeys)
        }
        if !botsSessions.isEmpty {
            try c.encode(botsSessions.sorted(), forKey: .botsSessions)
        }
        if !botsLongRunning.isEmpty {
            try c.encode(botsLongRunning, forKey: .botsLongRunning)
        }
        try c.encodeIfPresent(voiceInput, forKey: .voiceInput)
        try c.encodeIfPresent(voiceClipsDirectory, forKey: .voiceClipsDirectory)
        try c.encodeIfPresent(voiceClipsMaxCount, forKey: .voiceClipsMaxCount)
    }
}

public extension AppState {
    /// The persisted state of one sidebar list. In the file both lists are
    /// stored as objects (`bots`, `sessions`); in memory the Bots list keeps
    /// the legacy flat properties as its storage (issue #11).
    func listState(_ list: SidebarListKind) -> SidebarListState {
        switch list {
        case .bots:
            return SidebarListState(
                pinned: pinned, lastSentAt: lastSentAt, lastSeenAt: lastSeenAt,
                selected: selected, pinnedOrderLocked: pinnedOrderLocked
            )
        case .sessions:
            return sessionsList
        case .longRunning:
            return longRunningList
        case .cron:
            return cronList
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
            pinnedOrderLocked = state.pinnedOrderLocked
        case .sessions:
            sessionsList = state
        case .longRunning:
            longRunningList = state
        case .cron:
            cronList = state
        }
    }

    /// Appends a bot pin to the saved manual order (requirements/ui/sidebar.md).
    mutating func pin(_ name: String) {
        var list = listState(.bots)
        list.pin(name)
        updateList(.bots, with: list)
    }

    /// Unpins a bot; it then falls into Recent by the automatic rules (requirements/ui/sidebar.md).
    mutating func unpin(_ name: String) {
        var list = listState(.bots)
        list.unpin(name)
        updateList(.bots, with: list)
    }

    /// Moves a pinned bot to a new position within Pinned; clamped, no-op for unpinned names (requirements/ui/sidebar.md).
    mutating func move(_ name: String, toIndex index: Int) {
        var list = listState(.bots)
        list.move(name, toIndex: index)
        updateList(.bots, with: list)
    }

    /// Records a successful send in the persisted Bots list state.
    mutating func recordSent(_ name: String, at date: Date) {
        var list = listState(.bots)
        list.recordSent(name, at: date)
        updateList(.bots, with: list)
    }

    /// Records that the user has viewed the bot (clears the unread state; requirements/system/roster.md).
    mutating func recordSeen(_ name: String, at date: Date) {
        var list = listState(.bots)
        list.recordSeen(name, at: date)
        updateList(.bots, with: list)
    }

    static func verifiedLongRunningIdentity(name: String, id: String, in roster: [FleetEntry]) -> FleetEntry? {
        let matches = roster.filter { bot in
            (bot.name == name || bot.previousNames.contains(name)) &&
                (bot.sessionId == id || bot.previousSessionIds.contains(id))
        }
        return matches.count == 1 ? matches.first : nil
    }

    /// Move opt-ins only when roster name and durable lineage agree.
    /// Return the verified rows so a selected projection follows the same decision.
    mutating func reconcileLongRunningInBots(with roster: [FleetEntry]) -> [String: FleetEntry] {
        var matchesByName: [String: FleetEntry] = [:]
        for (name, id) in botsLongRunning {
            matchesByName[name] = Self.verifiedLongRunningIdentity(name: name, id: id, in: roster)
        }
        // Keep conflicting choices at their saved keys; independent moves and swaps can proceed.
        while true {
            let destinations = Dictionary(grouping: botsLongRunning.keys, by: { matchesByName[$0]?.name ?? $0 })
            let conflicts = destinations.values.filter { $0.count > 1 }.flatMap { $0 }
            let withdrawn = conflicts.filter { matchesByName[$0]?.name != $0 && matchesByName[$0] != nil }
            guard !withdrawn.isEmpty else { break }
            for name in withdrawn { matchesByName.removeValue(forKey: name) }
        }
        botsLongRunning = Dictionary(uniqueKeysWithValues: botsLongRunning.map { name, id in
            let match = matchesByName[name]
            return (match?.name ?? name, match?.sessionId ?? id)
        })
        return matchesByName
    }

    /// Moves records from old names to new names after roster renames (requirements/system/identity.md).
    /// The seen failed-descendant ids follow the rename (issue #473): the
    /// set is keyed by bot name, so a renamed bot keeps its cleared dots.
    mutating func applyRenames(_ renames: [Rename]) {
        for list in SidebarListKind.botLists {
            var listState = listState(list)
            for rename in renames {
                listState.moveRecord(from: rename.from, to: rename.to)
            }
            updateList(list, with: listState)
        }
        for rename in renames {
            if let seen = subagentSeenFailedChildren.removeValue(forKey: rename.from) {
                subagentSeenFailedChildren[rename.to] = seen.union(subagentSeenFailedChildren[rename.to] ?? [])
            }
        }
    }
}

/// Replaces the visible slots with a permutation of their keys, leaving absent slots in place.
func pinnedKeysReplacingVisibleOrder(_ keys: [String], with visible: [String]) -> [String] {
    let visibleKeys = Set(visible)
    var nextVisible = visible.makeIterator()
    return keys.map { key in
        visibleKeys.contains(key) ? (nextVisible.next() ?? key) : key
    }
}

/// Pure ordering shared by all tabs. Only native Bots rows can have fixed placement.
public func orderSidebar(
    _ entries: [SidebarEntry],
    state: SidebarListState,
    staff: StaffRoster = .empty
) -> SidebarSections {
    let byKey = sidebarEntriesByKey(entries)
    let staffRows = staffTreeRows(staff, entriesByKey: byKey)
    let fixedKeys = Set(staffRows.map(\.entry.key))
    let pinned = state.pinned.filter { !fixedKeys.contains($0) }.compactMap { byKey[$0] }
    let pinnedKeys = Set(state.pinned)
    let recent = entries
        .filter { !pinnedKeys.contains($0.key) && !fixedKeys.contains($0.key) }
        .sorted(by: hasNewerActivity)
    return SidebarSections(
        staff: staffRows,
        pinned: state.pinnedOrderLocked ? pinned : pinned.sorted(by: hasNewerActivity),
        recent: recent
    )
}

private func sidebarEntriesByKey(_ entries: [SidebarEntry]) -> [String: SidebarEntry] {
    // First-wins on duplicate keys (a roster glitch).
    Dictionary(entries.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
}

func hasNewerActivity(_ a: SidebarEntry, _ b: SidebarEntry) -> Bool {
    switch (a.lastActivityAt, b.lastActivityAt) {
    case let (aDate?, bDate?) where aDate != bDate: return aDate > bDate
    case (nil, _?): return false
    case (_?, nil): return true
    default: return a.key < b.key
    }
}
