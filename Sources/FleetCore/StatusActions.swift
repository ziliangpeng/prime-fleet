/// Status-line actions (issue #38): switching the selected session's model and
/// thinking level (write, sent immediately — issue #89 confirms only when the
/// target model's context window is smaller than the session's current
/// context) and viewing its heartbeats and subagents (read only), all through
/// the daemon socket (requirements/system/session-controls.md; docs/daemon-protocol.md).
/// Issue #42 adds the read-only `get_session_stats` query behind the context
/// item.
///
/// The daemon sends NO session event after `set_model` / `set_thinking_level`,
/// so the caller refreshes the roster right after a success; a `success:false`
/// response is a definitive refusal surfaced as an error string.
import Foundation

/// One model the session can switch to, from `get_available_models`
/// (`data.models[]`: `provider`, `id`, `name`).
///
/// Deliberately NOT `Identifiable`: the bare `id` is not unique — two
/// providers can serve the same model id. Lists (`ForEach`) key rows by
/// `modelID` (the provider/id pair `set_model` uses).
public struct AvailableModel: Equatable, Sendable {
    public let provider: String
    public let id: String
    public let name: String?
    /// The model's context window in tokens (`contextWindow`), when the
    /// daemon reports it (issue #89): switching to a model whose window is
    /// smaller than the session's current context asks for confirmation.
    public let contextWindow: Int?
    public let reasoning: Bool?
    public let availableThinkingLevels: [String]?
    public let thinkingLevelMap: [String: String?]?

    public init(
        provider: String,
        id: String,
        name: String? = nil,
        contextWindow: Int? = nil,
        reasoning: Bool? = nil,
        availableThinkingLevels: [String]? = nil,
        thinkingLevelMap: [String: String?]? = nil
    ) {
        self.provider = provider
        self.id = id
        self.name = name
        self.contextWindow = contextWindow
        self.reasoning = reasoning
        self.availableThinkingLevels = availableThinkingLevels
        self.thinkingLevelMap = thinkingLevelMap
    }

    /// Stable identity: the provider/id pair the daemon uses in `set_model`.
    public var modelID: String { "\(provider)/\(id)" }

    /// What the menu shows: `name` falling back to `id`.
    public var displayName: String { name ?? id }

    public init?(value: JSONValue) {
        guard let provider = value["provider"]?.stringValue,
            let id = value["id"]?.stringValue,
            !provider.isEmpty, !id.isEmpty
        else { return nil }
        self.init(value: value, provider: provider, id: id)
    }

    fileprivate init(value: JSONValue, provider: String, id: String) {
        // A non-positive window is bogus data, treated as unknown.
        let window = value["contextWindow"]?.intValue.map(Int.init)
        let levelMap = value["thinkingLevelMap"]?.objectValue?.reduce(into: [String: String?]()) { map, field in
            if field.value.isNull || field.value.stringValue != nil {
                // Unlike subscript assignment, updateValue preserves an explicit null.
                map.updateValue(field.value.stringValue, forKey: field.key)
            }
        }
        self.init(
            provider: provider,
            id: id,
            name: value["name"]?.stringValue,
            contextWindow: (window ?? 0) > 0 ? window : nil,
            reasoning: value["reasoning"]?.boolValue,
            availableThinkingLevels: value["availableThinkingLevels"]?.arrayValue?.compactMap(\.stringValue),
            thinkingLevelMap: levelMap
        )
    }

    /// Decode the `data.models[]` array of a `get_available_models` response;
    /// entries without a provider/id pair are skipped.
    public static func models(from data: JSONValue) -> [AvailableModel] {
        (data["models"]?.arrayValue ?? []).compactMap(AvailableModel.init(value:))
    }
}

/// The thinking levels the daemon accepts in `set_thinking_level`
/// (off, minimal, low, medium, high, xhigh, max).
public enum ThinkingLevel: String, CaseIterable, Equatable, Sendable {
    case off
    case minimal
    case low
    case medium
    case high
    case xhigh
    case max

    /// The menu label (`thinking off`, matching the status line item).
    public var label: String { rawValue }
}

/// Derive the selected model's supported thinking levels from daemon metadata.
public enum ThinkingLevelMenu {
    /// Derive the levels from a model response, or return nil if it had no level metadata.
    public static func levels(for model: AvailableModel) -> [String]? {
        if let levels = model.availableThinkingLevels, !levels.isEmpty {
            return levels
        }
        if model.reasoning == false {
            return [ThinkingLevel.off.rawValue]
        }
        guard let map = model.thinkingLevelMap else { return nil }
        var enabled: Set<ThinkingLevel> = [.off, .minimal, .low, .medium, .high]
        for (key, value) in map {
            guard let level = ThinkingLevel(rawValue: key) else { continue }
            if value == nil {
                enabled.remove(level)
            } else {
                enabled.insert(level)
            }
        }
        return ThinkingLevel.allCases.filter { enabled.contains($0) }.map(\.rawValue)
    }

    public static func supportedLevels(
        availableThinkingLevels: [String]?,
        modelReasoning: Bool?
    ) -> [ThinkingLevel] {
        if let levels = availableThinkingLevels {
            return ThinkingLevel.allCases.filter { levels.contains($0.rawValue) }
        }
        if modelReasoning == false {
            return [.off]
        }
        return ThinkingLevel.allCases
    }
}

/// The selected model's thinking readout and any choices the user can set.
public struct ThinkingLevelDisplay: Equatable, Sendable {
    public let valueText: String
    public let tooltip: String?
    public let selectableLevels: [ThinkingLevel]
    public var isInteractive: Bool { !selectableLevels.isEmpty }

    public static func resolve(
        supportedLevels: [ThinkingLevel], currentLevel: String?, modelId: String?
    ) -> ThinkingLevelDisplay {
        if supportedLevels.isEmpty {
            return Self(valueText: "unknown", tooltip: "The supported thinking levels are unknown", selectableLevels: [])
        }
        if supportedLevels == [.off] {
            if isRoutingAlias(modelId: modelId) {
                return Self(
                    valueText: "backend decides",
                    tooltip: "Effective thinking depends on the routed backend model",
                    selectableLevels: []
                )
            }
            return Self(valueText: "none", tooltip: "This model does not support thinking", selectableLevels: [])
        }
        if !supportedLevels.contains(.off) {
            if supportedLevels.count == 1 {
                return Self(
                    valueText: "always on",
                    tooltip: "Thinking is always enabled at a fixed level on this model",
                    selectableLevels: []
                )
            }
            let valueText = currentLevel.flatMap(ThinkingLevel.init(rawValue:)).map { level in
                supportedLevels.contains(level) ? "\(level.rawValue) (always on)" : "always on"
            } ?? "always on"
            return Self(valueText: valueText, tooltip: nil, selectableLevels: supportedLevels)
        }
        return Self(
            valueText: currentLevel.flatMap { $0.isEmpty ? nil : $0 } ?? "unknown",
            tooltip: nil,
            selectableLevels: supportedLevels
        )
    }

    public static func isRoutingAlias(modelId: String?) -> Bool {
        guard let id = modelId?.lowercased() else { return false }
        let pathTail = id.split(separator: "/").last ?? Substring(id)
        let dotTail = pathTail.split(separator: ".").last ?? pathTail
        return [Substring(id), pathTail, dotTail].contains { candidate in
            candidate == "auto" || candidate.hasSuffix("-auto") || candidate.hasPrefix("tier-")
                || candidate.contains("-tier-") || candidate.contains("-auto-")
        }
    }
}

/// One registered cron job (heartbeat) from `cron_list` (`data.jobs[]`).
/// Prompt text is kept so the popover can show it truncated.
public struct HeartbeatJob: Equatable, Sendable {
    public let label: String?
    /// `schedule.expression` (for example `*/5 * * * *` or an interval text).
    public let scheduleExpression: String?
    public let nextRunAt: Date?
    public let lastRunAt: Date?
    public let status: String?
    public let deliveryMode: String?
    public let runCount: Int
    public let prompt: String?

    public init(
        label: String? = nil,
        scheduleExpression: String? = nil,
        nextRunAt: Date? = nil,
        lastRunAt: Date? = nil,
        status: String? = nil,
        deliveryMode: String? = nil,
        runCount: Int = 0,
        prompt: String? = nil
    ) {
        self.label = label
        self.scheduleExpression = scheduleExpression
        self.nextRunAt = nextRunAt
        self.lastRunAt = lastRunAt
        self.status = status
        self.deliveryMode = deliveryMode
        self.runCount = runCount
        self.prompt = prompt
    }

    public init?(value: JSONValue) {
        self.init(
            label: value["label"]?.stringValue,
            scheduleExpression: value["schedule"]?["expression"]?.stringValue,
            nextRunAt: value["nextRunAt"]?.stringValue.flatMap(RosterDates.parse),
            lastRunAt: value["lastRunAt"]?.stringValue.flatMap(RosterDates.parse),
            status: value["status"]?.stringValue,
            deliveryMode: value["deliveryMode"]?.stringValue,
            runCount: Int(value["runCount"]?.intValue ?? 0),
            prompt: value["prompt"]?.stringValue
        )
    }

    /// Decode the `data.jobs[]` array of a `cron_list` response.
    public static func jobs(from data: JSONValue) -> [HeartbeatJob] {
        (data["jobs"]?.arrayValue ?? []).compactMap(HeartbeatJob.init(value:))
    }
}

/// One running subagent from `get_rlm_children` (`data.children[]`:
/// `sessionName`, `model`, `status`, `durationMs`, `label` = task preview).
public struct SubagentChild: Equatable, Identifiable, Sendable {
    public let id: String
    public let sessionName: String?
    public let model: String?
    public let status: String?
    public let durationMs: Int?
    public let label: String?

    public init(
        id: String = UUID().uuidString,
        sessionName: String? = nil,
        model: String? = nil,
        status: String? = nil,
        durationMs: Int? = nil,
        label: String? = nil
    ) {
        self.id = id
        self.sessionName = sessionName
        self.model = model
        self.status = status
        self.durationMs = durationMs
        self.label = label
    }

    public init?(value: JSONValue) {
        let model = value["model"]?.stringValue
            ?? value["model"]?["name"]?.stringValue
            ?? value["model"]?["id"]?.stringValue
        let identifier = value["id"]?.stringValue
            ?? value["activeSessionId"]?.stringValue
            ?? value["sessionName"]?.stringValue
        guard let identifier, !identifier.isEmpty else { return nil }
        self.init(
            id: identifier,
            sessionName: value["sessionName"]?.stringValue,
            model: model,
            status: value["status"]?.stringValue,
            durationMs: value["durationMs"]?.intValue.map(Int.init),
            label: value["label"]?.stringValue
        )
    }

    /// Decode the `data.children[]` array of a `get_rlm_children` response.
    public static func children(from data: JSONValue) -> [SubagentChild] {
        (data["children"]?.arrayValue ?? []).compactMap(SubagentChild.init(value:))
    }
}

/// Abstraction over the status-line's daemon commands (issue #38) so
/// `FleetViewModel` is unit-tested with fakes while production speaks the
/// daemon protocol (requirements/system/session-controls.md).
public protocol SessionStatusController: Sendable {
    /// The models the session can switch to (`get_available_models`).
    func availableModels(activeSessionId: String) async throws -> [AvailableModel]

    /// Switch the session's model (`set_model`); returns the new model.
    func setModel(activeSessionId: String, provider: String, modelId: String) async throws -> AvailableModel

    /// Switch the session's thinking level (`set_thinking_level`).
    func setThinkingLevel(activeSessionId: String, level: String) async throws

    /// The session's registered cron jobs, active ones only (`cron_list`).
    func heartbeats(activeSessionId: String) async throws -> [HeartbeatJob]

    /// The session's running subagents (`get_rlm_children`).
    func subagents(activeSessionId: String) async throws -> [SubagentChild]

    /// The session's context size against its model's context window
    /// (`get_session_stats`, issue #42); `nil` when the daemon's response
    /// carried no `contextUsage` (older daemon — the item is hidden).
    func contextStats(activeSessionId: String) async throws -> ContextStats?

    /// The session's skill slash commands (`get_commands`, issue #94). The
    /// default serves none, so fake controllers (and older daemons, via the
    /// caller's graceful fallback) keep working without it.
    func slashCommands(activeSessionId: String) async throws -> [SkillCommand]
}

public extension SessionStatusController {
    func slashCommands(activeSessionId: String) async throws -> [SkillCommand] {
        []
    }
}

/// Production `SessionStatusController`: discovers the daemon socket (unless
/// an explicit `socketPath` is given), opens a short-lived `DaemonClient` per
/// command — the same shape as the roster lister and sender.
public struct DaemonStatusController: SessionStatusController {
    public let cliPath: String
    public let socketPath: String?
    public let handshakeTimeout: TimeInterval
    public let requestTimeout: TimeInterval
    public let metrics: DaemonRPCMetrics?

    public init(
        cliPath: String = DaemonDiscovery.cliPath,
        socketPath: String? = nil,
        handshakeTimeout: TimeInterval = DaemonClient.handshakeTimeout,
        requestTimeout: TimeInterval = DaemonClient.requestTimeout,
        metrics: DaemonRPCMetrics? = nil
    ) {
        self.cliPath = cliPath
        self.socketPath = socketPath
        self.handshakeTimeout = handshakeTimeout
        self.requestTimeout = requestTimeout
        self.metrics = metrics
    }

    public func availableModels(activeSessionId: String) async throws -> [AvailableModel] {
        let models = try await withClient {
            try await $0.getAvailableModels(activeSessionId: activeSessionId, timeout: self.requestTimeout)
        }
        return models.compactMap(AvailableModel.init(value:))
    }

    public func setModel(
        activeSessionId: String,
        provider: String,
        modelId: String
    ) async throws -> AvailableModel {
        let data = try await withClient {
            try await $0.setModel(
                activeSessionId: activeSessionId,
                provider: provider,
                modelId: modelId,
                timeout: self.requestTimeout
            )
        }
        return AvailableModel(
            value: data,
            provider: data["provider"]?.stringValue ?? provider,
            id: data["id"]?.stringValue ?? modelId
        )
    }

    public func setThinkingLevel(activeSessionId: String, level: String) async throws {
        _ = try await withClient {
            try await $0.setThinkingLevel(
                activeSessionId: activeSessionId,
                level: level,
                timeout: self.requestTimeout
            )
        }
    }

    public func heartbeats(activeSessionId: String) async throws -> [HeartbeatJob] {
        let jobs = try await withClient {
            try await $0.cronList(
                activeSessionId: activeSessionId,
                includeInactive: false,
                timeout: self.requestTimeout
            )
        }
        return jobs.compactMap(HeartbeatJob.init(value:))
    }

    public func subagents(activeSessionId: String) async throws -> [SubagentChild] {
        let children = try await withClient {
            try await $0.getRlmChildren(activeSessionId: activeSessionId, timeout: self.requestTimeout)
        }
        return children.compactMap(SubagentChild.init(value:))
    }

    public func contextStats(activeSessionId: String) async throws -> ContextStats? {
        let data = try await withClient {
            try await $0.getSessionStats(activeSessionId: activeSessionId, timeout: self.requestTimeout)
        }
        return ContextStats(value: data)
    }

    public func slashCommands(activeSessionId: String) async throws -> [SkillCommand] {
        let data = try await withClient {
            try await $0.getCommands(activeSessionId: activeSessionId, timeout: self.requestTimeout)
        }
        return SkillCommand.skills(from: data)
    }

    /// Run one command on a short-lived connection and return its result.
    private func withClient<T: Sendable>(
        _ call: @escaping @Sendable (DaemonClient) async throws -> T
    ) async throws -> T {
        let client = try await connectClient()
        defer { client.disconnect() }
        return try await call(client)
    }

    private func connectClient() async throws -> DaemonClient {
        let cliPath = self.cliPath
        let explicitSocketPath = self.socketPath
        let handshakeTimeout = self.handshakeTimeout
        let metrics = self.metrics

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    // Cached discovery + one stale-socket retry, shared with
                    // every other daemon caller (issue #183).
                    let client = try DaemonDiscovery.connect(
                        cliPath: cliPath,
                        explicitSocketPath: explicitSocketPath,
                        clientId: "prime-fleet-status",
                        timeout: handshakeTimeout,
                        metrics: metrics
                    )
                    continuation.resume(returning: client)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
