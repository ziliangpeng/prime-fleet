/// Sidebar ordering (requirements/ui/sidebar.md), the per-list app state it
/// reads, and the persisted `AppState` (requirements/system/persistence.md). Both sidebar
/// lists — Bots (keyed by bot name) and Sessions (keyed by session id) —
/// share these rules (issue #24).
import Foundation

/// The native sidebar sections, in display order.
public struct SidebarSections: Equatable, Sendable {
    public let fixed: [SidebarEntry]
    public let pinned: [SidebarEntry]
    public let recent: [SidebarEntry]

    public init(fixed: [SidebarEntry] = [], pinned: [SidebarEntry], recent: [SidebarEntry]) {
        self.fixed = fixed
        self.pinned = pinned
        self.recent = recent
    }

    func presentedEntries(projected: [SidebarEntry] = []) -> [SidebarEntry] {
        fixed + pinned + projected + recent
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
    /// When the subagent tree panel was last opened per sidebar key
    /// (bot name / session id; issue #50): a failure older than this is
    /// "seen", so the row's red dot is cleared.
    public var subagentPanelOpenedAt: [String: Date]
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
    /// Agent Effort keyed by durable session id (sidebar key when unavailable).
    public var agentEffortBySession: [String: AgentEffort]
    /// Positive provenance; a legacy Interactive entry with no marker stays unchanged.
    enum EffortOrigin: String, Codable, Sendable {
        case interactiveDefault, interactiveDefaultAlias, explicitAlias

        var isAlias: Bool { self != .interactiveDefault }
        var isAutomatic: Bool { self != .explicitAlias }
    }
    var agentEffortOrigins: [String: EffortOrigin] = [:]
    /// Same-session bot conversions awaiting a supported Balanced thinking write.
    var pendingBalancedSessionIDs: Set<String> = []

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
        subagentPanelOpenedAt: [String: Date] = [:],
        subagentPanelWidth: Double? = nil,
        sideQuestionLayoutMode: SideQuestionLayoutMode = .inline,
        archivedSessionKeys: [String] = [],
        botsSessions: Set<String> = [],
        voiceInput: VoiceInputConfig? = nil,
        voiceClipsDirectory: String? = nil,
        voiceClipsMaxCount: Int? = nil,
        agentEffortBySession: [String: AgentEffort] = [:]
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
        self.subagentPanelOpenedAt = subagentPanelOpenedAt
        self.subagentPanelWidth = subagentPanelWidth
        self.sideQuestionLayoutMode = sideQuestionLayoutMode
        self.archivedSessionKeys = archivedSessionKeys
        self.botsSessions = botsSessions
        self.voiceInput = voiceInput
        self.voiceClipsDirectory = voiceClipsDirectory
        self.voiceClipsMaxCount = voiceClipsMaxCount
        self.agentEffortBySession = agentEffortBySession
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
        case subagentPanelOpenedAt
        case version
        case subagentPanelWidth
        case sideQuestionLayoutMode
        case archivedSessionKeys, botsSessions
        case voiceInput
        case voiceClipsDirectory
        case voiceClipsMaxCount
        case agentEffortBySession, agentEffortOrigins, pendingBalancedSessionIDs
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
        subagentPanelOpenedAt = try c.decodeIfPresent([String: Date].self, forKey: .subagentPanelOpenedAt) ?? [:]
        subagentPanelWidth = try c.decodeIfPresent(Double.self, forKey: .subagentPanelWidth)
        sideQuestionLayoutMode = (try? c.decodeIfPresent(SideQuestionLayoutMode.self, forKey: .sideQuestionLayoutMode)) ?? .inline
        // A legacy `"timestampMode"` key (issue #76, removed by #124) is not
        // in `CodingKeys`, so `KeyedDecodingContainer` ignores it: old
        // `state.json` files load cleanly without it.
        // Issue #99: tolerant like the rest — a missing or wrongly typed
        // key degrades to "nothing archived" instead of failing the state.
        archivedSessionKeys = (try? c.decodeIfPresent([String].self, forKey: .archivedSessionKeys)) ?? []
        botsSessions = (try? c.decodeIfPresent(Set<String>.self, forKey: .botsSessions)) ?? []
        // Issue #115: tolerant like the rest — a missing or wrongly typed
        // key degrades to "voice input off" instead of failing the state.
        voiceInput = (try? c.decodeIfPresent(VoiceInputConfig.self, forKey: .voiceInput)) ?? nil
        // Issue #169: tolerant like the rest — a missing or wrongly typed
        // key degrades to the default (no custom directory, standard cap)
        // instead of failing the whole state.
        voiceClipsDirectory = (try? c.decodeIfPresent(String.self, forKey: .voiceClipsDirectory)) ?? nil
        voiceClipsMaxCount = (try? c.decodeIfPresent(Int.self, forKey: .voiceClipsMaxCount)) ?? nil
        agentEffortBySession = try c.decodeIfPresent([String: AgentEffort].self, forKey: .agentEffortBySession) ?? [:]
        agentEffortOrigins = (try? c.decodeIfPresent([String: EffortOrigin].self, forKey: .agentEffortOrigins)) ?? [:]
        pendingBalancedSessionIDs = (try? c.decodeIfPresent(Set<String>.self, forKey: .pendingBalancedSessionIDs)) ?? []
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
        try c.encode(subagentPanelOpenedAt, forKey: .subagentPanelOpenedAt)
        try c.encodeIfPresent(subagentPanelWidth, forKey: .subagentPanelWidth)
        try c.encode(sideQuestionLayoutMode, forKey: .sideQuestionLayoutMode)
        if !archivedSessionKeys.isEmpty {
            try c.encode(archivedSessionKeys, forKey: .archivedSessionKeys)
        }
        if !botsSessions.isEmpty {
            try c.encode(botsSessions.sorted(), forKey: .botsSessions)
        }
        try c.encodeIfPresent(voiceInput, forKey: .voiceInput)
        try c.encodeIfPresent(voiceClipsDirectory, forKey: .voiceClipsDirectory)
        try c.encodeIfPresent(voiceClipsMaxCount, forKey: .voiceClipsMaxCount)
        if !agentEffortBySession.isEmpty {
            try c.encode(agentEffortBySession, forKey: .agentEffortBySession)
        }
        if !agentEffortOrigins.isEmpty {
            try c.encode(agentEffortOrigins, forKey: .agentEffortOrigins)
        }
        if !pendingBalancedSessionIDs.isEmpty {
            try c.encode(pendingBalancedSessionIDs.sorted(), forKey: .pendingBalancedSessionIDs)
        }
    }
}

extension AppState {
    @discardableResult
    mutating func recordInteractiveDefault(for entry: SidebarEntry) -> Bool {
        guard agentEffortBySession[entry.sessionId] == nil else { return false }
        agentEffortBySession[entry.sessionId] = .interactive
        agentEffortOrigins[entry.sessionId] = entry.durableSessionId == nil ? .interactiveDefaultAlias : .interactiveDefault
        return true
    }

    mutating func chooseAgentEffort(_ effort: AgentEffort, for entry: SidebarEntry) {
        agentEffortBySession[entry.sessionId] = effort
        agentEffortOrigins[entry.sessionId] = entry.durableSessionId == nil ? .explicitAlias : nil
        pendingBalancedSessionIDs.remove(entry.sessionId)
    }

    @discardableResult
    mutating func confirmEffortAlias(_ alias: String, as durableID: String) -> Bool {
        if alias == durableID {
            guard let origin = agentEffortOrigins[alias], origin.isAlias else { return false }
            agentEffortOrigins[alias] = origin == .interactiveDefaultAlias ? .interactiveDefault : nil
            return true
        }
        let origin = agentEffortOrigins.removeValue(forKey: alias)
        guard let tier = agentEffortBySession.removeValue(forKey: alias) else { return origin != nil }
        // Preserve an existing choice or a legacy tier at the durable key.
        if agentEffortBySession[durableID] == nil
            || (origin == .explicitAlias && agentEffortOrigins[durableID] == .interactiveDefault) {
            agentEffortBySession[durableID] = tier
            agentEffortOrigins[durableID] = origin == .interactiveDefaultAlias ? .interactiveDefault : nil
        }
        return true
    }

    mutating func promoteInteractiveDefault(for durableID: String) -> Bool {
        guard agentEffortBySession[durableID] == .interactive,
              agentEffortOrigins[durableID] == .interactiveDefault else { return false }
        agentEffortOrigins.removeValue(forKey: durableID)
        agentEffortBySession[durableID] = .balanced
        pendingBalancedSessionIDs.insert(durableID)
        return true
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

    /// Moves records from old names to new names after roster renames (requirements/system/identity.md).
    mutating func applyRenames(_ renames: [Rename]) {
        for list in SidebarListKind.botLists {
            var listState = listState(list)
            for rename in renames {
                listState.moveRecord(from: rename.from, to: rename.to)
            }
            updateList(list, with: listState)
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
    fixedBotNames: [String] = []
) -> SidebarSections {
    let byKey = sidebarEntriesByKey(entries)
    var fixedKeys: Set<String> = []
    let fixed = fixedBotNames.compactMap { name -> SidebarEntry? in
        guard !name.isEmpty, let entry = byKey[name], entry.kind == .bots,
              fixedKeys.insert(name).inserted else { return nil }
        return entry
    }
    let pinned = state.pinned.filter { !fixedKeys.contains($0) }.compactMap { byKey[$0] }
    let pinnedKeys = Set(state.pinned)
    let recent = entries
        .filter { !pinnedKeys.contains($0.key) && !fixedKeys.contains($0.key) }
        .sorted(by: hasNewerActivity)
    return SidebarSections(
        fixed: fixed,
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
