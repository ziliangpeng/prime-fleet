/// The slash-command popover of the chat composer (issue #94): a pure,
/// unit-tested registry, parser, filter and two-level state machine. The
/// popover itself, its keyboard wiring and the daemon fetch live in
/// `PrimeFleet` (`InputBarView`) and `FleetViewModel`; everything here is
/// plain data plus decisions, so the behaviour is testable without a GUI.
///
/// The two levels (requirements/ui/composer/popovers.md):
/// - Level 1, while the user types the command word (`/mod…`): the command
///   list, filtered live (case-insensitive substring).
/// - Level 2, after `/model ` or `/thinking `: the entry's available models
///   or thinking levels, filtered the same way. A skill command has no level
///   2: accepting it just inserts `/skill:<name> ` so the user can type the
///   request and send it as a normal message (the daemon expands the prefix).
import Foundation

/// One skill command of a daemon `get_commands` response
/// (`data.commands[]` with `source: "skill"`; docs/daemon-protocol.md). The
/// name stays the wire form (`skill:<name>`); prompt-template entries
/// (`source: "prompt"`) are not slash commands for this app and are skipped
/// while decoding — the same choice the terminal UI's completion makes.
public struct SkillCommand: Equatable, Sendable {
    /// The wire name, `skill:<name>`.
    public let name: String
    public let description: String?

    public init(name: String, description: String? = nil) {
        self.name = name
        self.description = description
    }

    public init?(value: JSONValue) {
        guard value["source"]?.stringValue == "skill",
            let name = value["name"]?.stringValue,
            !name.isEmpty
        else { return nil }
        self.init(name: name, description: value["description"]?.stringValue)
    }

    /// Decode the `data` object of a `get_commands` response; entries that
    /// are not skills are skipped.
    public static func skills(from data: JSONValue) -> [SkillCommand] {
        (data["commands"]?.arrayValue ?? []).compactMap(SkillCommand.init(value:))
    }

    /// `<name>` without the `skill:` prefix (the popover's display form).
    public var displayName: String {
        name.hasPrefix("skill:") ? String(name.dropFirst("skill:".count)) : name
    }
}

/// What one popover row does when accepted (issue #94).
public enum SlashCommandItemKind: Equatable, Sendable {
    /// `/model` — opens the level-2 model picker.
    case modelCommand
    /// `/thinking` — opens the level-2 thinking picker.
    case thinkingCommand
    /// `/skill:<name>` — inserts the prefix into the composer.
    case skill(name: String)
    /// A concrete model of the level-2 picker.
    case model(AvailableModel)
    /// A thinking level of the level-2 picker.
    case thinking(ThinkingLevel)
}

/// One selectable row of the slash-command popover.
public struct SlashCommandItem: Equatable, Identifiable, Sendable {
    /// The row's main text: `model`, `thinking`, `skill:<name>` at level 1;
    /// the model's display name or the level at level 2. The view prefixes
    /// level-1 rows with `/`.
    public let title: String
    public let detail: String?
    public let kind: SlashCommandItemKind

    public init(title: String, detail: String?, kind: SlashCommandItemKind) {
        self.title = title
        self.detail = detail
        self.kind = kind
    }

    public var id: String {
        switch kind {
        case .modelCommand: return "command:model"
        case .thinkingCommand: return "command:thinking"
        case let .skill(name): return "skill:\(name)"
        case let .model(model): return "model:\(model.modelID)"
        case let .thinking(level): return "thinking:\(level.rawValue)"
        }
    }
}

/// The command registry of level 1: the two builtin commands plus the
/// session's skill commands (from `get_commands`; empty when the daemon did
/// not report any — issue #94's graceful fallback).
public struct SlashCommandCatalog: Equatable, Sendable {
    public let skills: [SkillCommand]

    public init(skills: [SkillCommand] = []) {
        self.skills = skills
    }

    public static let empty = SlashCommandCatalog()

    /// Level-1 rows filtered by the typed query (case-insensitive substring
    /// on the title); an empty query lists everything.
    public func commandItems(matching query: String) -> [SlashCommandItem] {
        var items: [SlashCommandItem] = [
            SlashCommandItem(
                title: "model",
                detail: "Switch the session's model",
                kind: .modelCommand
            ),
            SlashCommandItem(
                title: "thinking",
                detail: "Set the thinking level",
                kind: .thinkingCommand
            ),
        ]
        items += skills.map { skill in
            SlashCommandItem(
                title: skill.name,
                detail: skill.description,
                kind: .skill(name: skill.name)
            )
        }
        return Self.filter(items, query: query)
    }

    /// Level-2 rows for the model picker.
    public static func modelItems(_ models: [AvailableModel], matching query: String) -> [SlashCommandItem] {
        filter(
            models.map { model in
                SlashCommandItem(title: model.displayName, detail: model.modelID, kind: .model(model))
            },
            query: query
        )
    }

    /// Level-2 rows for the thinking picker.
    public static func thinkingItems(
        _ levels: [ThinkingLevel],
        matching query: String
    ) -> [SlashCommandItem] {
        filter(
            levels.map { level in
                SlashCommandItem(title: level.rawValue, detail: nil, kind: .thinking(level))
            },
            query: query
        )
    }

    /// Case-insensitive substring filter on the title.
    static func filter(_ items: [SlashCommandItem], query: String) -> [SlashCommandItem] {
        guard !query.isEmpty else { return items }
        return items.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }
}

/// Which picker the popover shows (issue #94).
public enum SlashCommandMode: Equatable, Sendable {
    /// No popover: the draft is not a slash command, its argument phase
    /// runs, or the user dismissed the popover with Esc.
    case closed
    /// Level 1: the command list.
    case commands
    /// Level 2: the model picker (`/model `).
    case model
    /// Level 2: the thinking picker (`/thinking `).
    case thinking
}

/// What accepting the selected row does (issue #94). The composer applies
/// `.draft` itself; `.switchModel` / `.setThinking` go straight to the view
/// model's existing actions, and `.offline` only surfaces the session's
/// inline error.
public enum SlashCommandOutcome: Equatable, Sendable {
    case none
    /// Replace the composer's text (Tab-style completion, entering level 2,
    /// or inserting a skill prefix).
    case draft(String)
    case switchModel(AvailableModel)
    case setThinking(ThinkingLevel)
    /// An online-only command was picked while the entry is offline; the
    /// message also lands in the session's `inlineError`.
    case offline(String)
}

/// Pure parse of the composer's draft (issue #94): which picker, if any, the
/// text calls for. `/` only counts as the very first character of the very
/// first line — a `/` mid-sentence or on a later line never opens anything.
public enum SlashCommandParse: Equatable, Sendable {
    /// Not a slash command (no leading `/`): nothing to show, and a previous
    /// dismissal is forgotten.
    case none
    /// `/que…` — level 1 with the typed query.
    case commands(query: String)
    /// `/model que…` — level 2 (model picker) with the argument query.
    case model(query: String)
    /// `/thinking que…` — level 2 (thinking picker).
    case thinking(query: String)
    /// A command word plus a space (a skill's argument, an unknown command,
    /// or any text past the first line): the command phase is over, the
    /// popover stays closed.
    case argument

    public static func parse(_ text: String, isOnline: Bool) -> SlashCommandParse {
        guard text.hasPrefix("/") else { return .none }
        if text.contains("\n") { return .argument }
        let body = text.dropFirst()
        if body.isEmpty { return .commands(query: "") }
        guard let separator = body.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
            return .commands(query: String(body))
        }
        let command = String(body[..<separator])
        let query = String(body[body.index(after: separator)...])
        // Online-only pickers: while the entry is offline the space just
        // ends the command phase (accepting the row reports the offline
        // error instead, so nothing fails silently).
        let isOnlineCommand = command.caseInsensitiveCompare("model") == .orderedSame
            || command.caseInsensitiveCompare("thinking") == .orderedSame
        guard isOnline, isOnlineCommand else { return .argument }
        if command.caseInsensitiveCompare("model") == .orderedSame { return .model(query: query) }
        return .thinking(query: query)
    }
}

/// The popover's state machine (issue #94): mode, filtered rows, selected
/// row, and the transient inline error of an offline pick. The composer
/// calls `update(text:…)` on every draft change and after every action that
/// rewrites the draft; `moveSelection`, `tabCompletion`, `accept` and
/// `escape` answer the popover's keys (↑/↓, Tab, Return, Esc).
public struct SlashCommandSession: Equatable, Sendable {
    public private(set) var mode: SlashCommandMode = .closed
    public private(set) var items: [SlashCommandItem] = []
    public private(set) var selectedIndex: Int = 0
    /// A brief inline error under the composer (an online-only command
    /// picked while offline); cleared by the next draft change.
    public private(set) var inlineError: String?
    /// Whether the selected entry was online at the last `update` — level-1
    /// rows render their offline note from this.
    public private(set) var isOnline: Bool = true

    /// The picker an Esc dismissed, so typing on in the same picker keeps it
    /// closed until the text leaves slash mode or moves to another picker.
    private var dismissedKey: String?

    public init() {}

    public var isOpen: Bool { mode != .closed }

    /// The selected row, if any.
    public var selectedItem: SlashCommandItem? {
        guard isOpen, items.indices.contains(selectedIndex) else { return nil }
        return items[selectedIndex]
    }

    /// Recompute the popover for the current draft. Pure: same inputs, same
    /// state; the selection resets when the filtered rows change.
    public mutating func update(
        text: String,
        catalog: SlashCommandCatalog,
        models: [AvailableModel],
        thinkingLevels: [ThinkingLevel],
        isOnline: Bool
    ) {
        self.isOnline = isOnline
        inlineError = nil
        switch SlashCommandParse.parse(text, isOnline: isOnline) {
        case .none:
            dismissedKey = nil
            transition(to: .closed, items: [])
        case .argument:
            transition(to: .closed, items: [])
        case let .commands(query):
            if dismissedKey == SlashCommandSession.commandsKey {
                transition(to: .closed, items: [])
            } else {
                dismissedKey = nil
                transition(to: .commands, items: catalog.commandItems(matching: query))
            }
        case let .model(query):
            if dismissedKey == SlashCommandSession.modelKey {
                transition(to: .closed, items: [])
            } else {
                dismissedKey = nil
                transition(
                    to: .model,
                    items: SlashCommandCatalog.modelItems(models, matching: query)
                )
            }
        case let .thinking(query):
            if dismissedKey == SlashCommandSession.thinkingKey {
                transition(to: .closed, items: [])
            } else {
                dismissedKey = nil
                transition(
                    to: .thinking,
                    items: SlashCommandCatalog.thinkingItems(thinkingLevels, matching: query)
                )
            }
        }
    }

    /// ↑/↓ while the popover is open: move the selection, clamped to the
    /// rows. A closed popover or an empty list is a no-op.
    public mutating func moveSelection(_ delta: Int) {
        guard isOpen, !items.isEmpty else { return }
        selectedIndex = min(max(selectedIndex + delta, 0), items.count - 1)
    }

    /// Set the selection from a popover row click (clamped like the keys).
    public mutating func select(_ index: Int) {
        guard isOpen, !items.isEmpty else { return }
        selectedIndex = min(max(index, 0), items.count - 1)
    }

    /// Tab while the popover is open: complete the selected command name
    /// into `/<name> ` (which opens the picker for model/thinking, or the
    /// argument phase for a skill). Returns the new draft text, or `nil`
    /// when there is nothing to complete (level 2, empty list) — the caller
    /// still consumes the key. An online-only command picked while offline
    /// completes nothing and reports the inline error instead.
    public mutating func tabCompletion() -> String? {
        guard isOpen, let item = selectedItem else { return nil }
        switch item.kind {
        case .modelCommand, .thinkingCommand:
            guard isOnline else {
                _ = reportOffline(item.title)
                return nil
            }
            return "/\(item.title) "
        case let .skill(name):
            return "/\(name) "
        case .model, .thinking:
            // Level 2 has no completion; Tab is consumed to keep the draft
            // free of tab characters.
            return nil
        }
    }

    /// Return (or a popover row click) while the popover is open: accept the
    /// selected row. Never sends the draft as a message — the composer only
    /// submits when the popover is closed.
    public mutating func accept() -> SlashCommandOutcome {
        guard isOpen, let item = selectedItem else { return .none }
        switch item.kind {
        case .modelCommand:
            guard isOnline else { return .offline(reportOffline(item.title)) }
            return .draft("/model ")
        case .thinkingCommand:
            guard isOnline else { return .offline(reportOffline(item.title)) }
            return .draft("/thinking ")
        case let .skill(name):
            return .draft("/\(name) ")
        case let .model(model):
            return .switchModel(model)
        case let .thinking(level):
            return .setThinking(level)
        }
    }

    /// Esc: close the popover but keep the text (issue #94). Returns whether
    /// the popover consumed the key; `false` means it was already closed, so
    /// the composer turns the Esc into its own unfocus.
    public mutating func escape() -> Bool {
        guard isOpen else { return false }
        dismissedKey = dismissKey(for: mode)
        mode = .closed
        items = []
        selectedIndex = 0
        return true
    }

    // MARK: - Internals

    private static let commandsKey = "commands"
    private static let modelKey = "model"
    private static let thinkingKey = "thinking"

    private func dismissKey(for mode: SlashCommandMode) -> String? {
        switch mode {
        case .closed: return nil
        case .commands: return Self.commandsKey
        case .model: return Self.modelKey
        case .thinking: return Self.thinkingKey
        }
    }

    private mutating func transition(to mode: SlashCommandMode, items: [SlashCommandItem]) {
        let changed = self.mode != mode || self.items != items
        self.mode = mode
        self.items = items
        if changed {
            selectedIndex = 0
        } else {
            selectedIndex = min(selectedIndex, max(items.count - 1, 0))
        }
    }

    /// Record the inline error of an online-only command picked offline.
    private mutating func reportOffline(_ command: String) -> String {
        let message = "/\(command) is only available while the row is online."
        inlineError = message
        return message
    }
}
