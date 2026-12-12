/// Runtime status decoded from a daemon `list` row (issue #32) and the
/// one-line format shown under the input bar: model, thinking level, current
/// activity detail, running subagents, cron, queued messages and usage
/// (requirements/ui/status-line.md; docs/daemon-protocol.md).
///
/// Every field is optional so older daemons whose `list` rows lack them keep
/// working: a row with none of these fields decodes to `nil` and the status
/// line still offers local controls such as Agent Effort.
import Foundation

/// The status fields of one daemon `list` row, as reported by the roster
/// refresh (no extra requests; issue #32).
public struct SessionStatus: Equatable, Sendable {
    /// `model.name`, falling back to `model.id`.
    public let modelName: String?
    /// `model.id` (issue #38: marks the current model in the switch menu).
    public let modelId: String?
    /// `model.provider` — with `modelId` the exact pair the switch menu's
    /// checkmark matches (two providers can serve the same model id; issue
    /// #87). Older rows without it fall back to the bare id.
    public let modelProvider: String?
    /// `model.reasoning` (issue #38: false models only support `thinking off`).
    public let modelReasoning: Bool?
    /// `thinkingLevel` ("off", "low", "medium", "high").
    public let thinkingLevel: String?
    public let isStreaming: Bool
    public let isRunningTools: Bool
    public let isBashRunning: Bool
    public let isCompacting: Bool
    public let isQuotaParked: Bool
    public let hasRunningSubagents: Bool
    public let hasRegisteredCronJob: Bool
    /// `sessionActions.queuedCount` plus the counts of its `steering` and
    /// `followUps` arrays.
    public let queuedCount: Int
    public let steeringCount: Int
    public let followUpCount: Int
    /// `usage.inputTokens` / `outputTokens` / `cost`.
    public let inputTokens: Int
    public let outputTokens: Int
    public let cost: Double

    public init(
        modelName: String? = nil,
        modelId: String? = nil,
        modelProvider: String? = nil,
        modelReasoning: Bool? = nil,
        thinkingLevel: String? = nil,
        isStreaming: Bool = false,
        isRunningTools: Bool = false,
        isBashRunning: Bool = false,
        isCompacting: Bool = false,
        isQuotaParked: Bool = false,
        hasRunningSubagents: Bool = false,
        hasRegisteredCronJob: Bool = false,
        queuedCount: Int = 0,
        steeringCount: Int = 0,
        followUpCount: Int = 0,
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cost: Double = 0
    ) {
        self.modelName = modelName
        self.modelId = modelId
        self.modelProvider = modelProvider
        self.modelReasoning = modelReasoning
        self.thinkingLevel = thinkingLevel
        self.isStreaming = isStreaming
        self.isRunningTools = isRunningTools
        self.isBashRunning = isBashRunning
        self.isCompacting = isCompacting
        self.isQuotaParked = isQuotaParked
        self.hasRunningSubagents = hasRunningSubagents
        self.hasRegisteredCronJob = hasRegisteredCronJob
        self.queuedCount = queuedCount
        self.steeringCount = steeringCount
        self.followUpCount = followUpCount
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cost = cost
    }

    /// Decode the status fields of one `list` row. Returns `nil` when the row
    /// carries none of them (older daemon, or a shape that never has them).
    public init?(value: JSONValue) {
        let modelName = value["model"]?["name"]?.stringValue ?? value["model"]?["id"]?.stringValue
        let modelId = value["model"]?["id"]?.stringValue
        let modelProvider = value["model"]?["provider"]?.stringValue
        let modelReasoning = value["model"]?["reasoning"]?.boolValue
        let thinkingLevel = value["thinkingLevel"]?.stringValue
        let isStreaming = value["isStreaming"]?.boolValue ?? false
        let isRunningTools = value["isRunningTools"]?.boolValue ?? false
        let isBashRunning = value["isBashRunning"]?.boolValue ?? false
        let isCompacting = value["isCompacting"]?.boolValue ?? false
        let isQuotaParked = value["isQuotaParked"]?.boolValue ?? false
        let hasRunningSubagents = value["hasRunningSubagents"]?.boolValue ?? false
        let hasRegisteredCronJob = value["hasRegisteredCronJob"]?.boolValue ?? false
        let queuedCount = value["sessionActions"]?["queuedCount"]?.intValue ?? 0
        let steeringCount = value["sessionActions"]?["steering"]?.arrayValue?.count ?? 0
        let followUpCount = value["sessionActions"]?["followUps"]?.arrayValue?.count ?? 0
        let inputTokens = value["usage"]?["inputTokens"]?.intValue ?? 0
        let outputTokens = value["usage"]?["outputTokens"]?.intValue ?? 0
        let cost = value["usage"]?["cost"]?.doubleValue ?? 0

        // Absent fields decode to their defaults; a row that has none of them
        // at all is not a status (nothing to show).
        let hasAny = modelName != nil
            || thinkingLevel != nil
            || value["isStreaming"] != nil
            || value["isRunningTools"] != nil
            || value["isBashRunning"] != nil
            || value["isCompacting"] != nil
            || value["isQuotaParked"] != nil
            || value["hasRunningSubagents"] != nil
            || value["hasRegisteredCronJob"] != nil
            || value["sessionActions"] != nil
            || value["usage"] != nil
        guard hasAny else { return nil }

        self.init(
            modelName: modelName,
            modelId: modelId,
            modelProvider: modelProvider,
            modelReasoning: modelReasoning,
            thinkingLevel: thinkingLevel,
            isStreaming: isStreaming,
            isRunningTools: isRunningTools,
            isBashRunning: isBashRunning,
            isCompacting: isCompacting,
            isQuotaParked: isQuotaParked,
            hasRunningSubagents: hasRunningSubagents,
            hasRegisteredCronJob: hasRegisteredCronJob,
            queuedCount: Int(queuedCount),
            steeringCount: steeringCount,
            followUpCount: followUpCount,
            inputTokens: Int(inputTokens),
            outputTokens: Int(outputTokens),
            cost: cost
        )
    }
}

/// One item of the status line under the input bar. `StatusLineFormat.items`
/// is the single source both the plain-text line (issue #32) and the
/// interactive status line (issue #38: model/thinking menus, heartbeat and
/// subagent popovers) render from.
public enum StatusLineItem: Equatable, Sendable {
    /// The model name; a menu switching the model (issue #38).
    case model(String)
    /// The thinking level; a menu switching it (issue #38).
    case thinking(String)
    case effort(AgentEffort)
    /// The most specific current activity detail.
    case activity(String)
    /// Running subagents (issue #38); issue #50 turns it into the subagent
    /// tree panel's entry point: shows the running count, explicitly labels
    /// idle-only trees, and toggles the panel. Without a tree it keeps the
    /// legacy `⑂ subagents` label from `hasRunningSubagents`.
    case subagents(SubagentLineInfo?)
    /// Heartbeats / registered cron; opens the heartbeats popover (issue
    /// #38). The label is the text after ⏱: `demo-check (*/5 * * * *)` for a
    /// fetched `rlm_heartbeat` job, `2 heartbeats` for several, or the bare
    /// `cron` when only the roster row's flag is known (issue #111).
    case cron(String)
    case queued(Int)
    case steering(Int)
    case followUps(Int)
    /// Context size against the model's context window (issue #42); the
    /// cumulative input/output tokens and cost live in this item's tooltip.
    case context(ContextStats)

    /// The item's plain-text label (menu and popover affordances included).
    public var text: String {
        switch self {
        case let .model(name): return name
        case let .thinking(level): return "thinking \(level)"
        case let .effort(effort): return effort.compactLabel
        case let .activity(detail): return detail
        case let .subagents(info):
            if let info {
                return "⑂ \(info.countLabel)"
            }
            return "⑂ subagents"
        case let .cron(label): return "⏱ \(label)"
        case let .queued(count): return "\(count) queued"
        case let .steering(count): return "\(count) steering"
        case let .followUps(count): return count == 1 ? "1 follow-up" : "\(count) follow-ups"
        case let .context(stats): return StatusLineFormat.contextText(stats)
        }
    }
}

/// The one-line status format under the input bar (issue #32), e.g.
/// `opus-5.5 · thinking off · running bash · ⑂ subagents · ⏱ cron · 2 queued ·
/// ctx 103k / 300k (34%)`. Items that are false or empty are left out; an
/// offline entry shows only what is known (the model), or nothing. The
/// cumulative token counts and cost are in the context item's tooltip,
/// not in an inline item (issue #217).
public enum StatusLineFormat {
    public static func subagentTooltip(_ info: SubagentLineInfo?) -> String {
        var lines: [String] = []
        if let info {
            if info.runningCount > 0 {
                lines.append(subagentNames(label: "Running", count: info.runningCount, names: info.runningNames))
            }
            if info.idleCount > 0 {
                lines.append(subagentNames(label: "Idle", count: info.idleCount, names: info.idleNames))
            }
            if info.hasUnopenedFailure { lines.append("A subagent failed") }
        }
        lines.append("Show the subagent tree (Cmd+Option+I)")
        return lines.joined(separator: "\n")
    }

    private static func subagentNames(label: String, count: Int, names: [String]) -> String {
        let limit = 5
        var preview = Array(names.prefix(limit))
        if names.count > limit { preview.append("+\(names.count - limit) more") }
        let label = "\(label) (\(count))"
        return preview.isEmpty ? label : label + ": " + preview.joined(separator: ", ")
    }

    public static func line(
        _ status: SessionStatus,
        context: ContextStats? = nil,
        subagents: SubagentLineInfo? = nil,
        heartbeats: [HeartbeatJob] = [],
        isOnline: Bool
    ) -> String {
        items(status, context: context, subagents: subagents, heartbeats: heartbeats, isOnline: isOnline)
            .map(\.text).joined(separator: " · ")
    }

    /// The status line's items in display order (issue #32; issue #38 makes
    /// the model, thinking, subagents and cron items interactive; issue #42
    /// adds the context item when a `get_session_stats` response provided it;
    /// issue #50 lets the roster's subagent tree drive the ⑂ item; issue #111
    /// lets fetched heartbeat jobs drive the ⏱ item).
    public static func items(
        _ status: SessionStatus,
        context: ContextStats? = nil,
        subagents: SubagentLineInfo? = nil,
        heartbeats: [HeartbeatJob] = [],
        thinkingDisplay: ThinkingLevelDisplay? = nil,
        agentEffort: AgentEffort? = nil,
        isOnline: Bool
    ) -> [StatusLineItem] {
        var items: [StatusLineItem] = []
        if let modelName = status.modelName, !modelName.isEmpty {
            items.append(.model(modelName))
        }
        let display = thinkingDisplay ?? ThinkingLevelDisplay.resolve(
            supportedLevels: ThinkingLevelMenu.supportedLevels(
                availableThinkingLevels: nil, modelReasoning: status.modelReasoning
            ),
            currentLevel: status.thinkingLevel,
            modelId: status.modelId
        )
        let hasThinkingLevel = status.thinkingLevel?.isEmpty == false
        let hasModel = status.modelId != nil || status.modelName != nil
        if (isOnline || thinkingDisplay != nil),
            hasThinkingLevel || !display.isInteractive || (thinkingDisplay != nil && hasModel)
        {
            items.append(.thinking(display.valueText))
        }
        if let agentEffort {
            items.append(.effort(agentEffort))
        }
        guard isOnline else {
            // The subagent tree is roster-driven and works while the root is
            // offline (issue #50), so its entry point stays visible.
            if let subagents {
                items.append(.subagents(subagents))
            }
            return items
        }
        if let activity = activityDetail(status) {
            items.append(.activity(activity))
        }
        if let subagents {
            items.append(.subagents(subagents))
        } else if status.hasRunningSubagents {
            items.append(.subagents(nil))
        }
        if !heartbeats.isEmpty {
            items.append(.cron(heartbeatLabel(heartbeats)))
        } else if status.hasRegisteredCronJob {
            items.append(.cron("cron"))
        }
        if status.queuedCount > 0 {
            items.append(.queued(status.queuedCount))
        }
        if status.steeringCount > 0 {
            items.append(.steering(status.steeringCount))
        }
        if status.followUpCount > 0 {
            items.append(.followUps(status.followUpCount))
        }
        if let context {
            items.append(.context(context))
        }
        return items
    }

    /// The ⏱ item's label for fetched heartbeat jobs (issue #111): one job
    /// shows its label and schedule, several collapse into a count. Agent-owned
    /// `rlm_heartbeat` jobs reach the status bar this way even though the
    /// roster row reports `hasRegisteredCronJob: false`.
    public static func heartbeatLabel(_ heartbeats: [HeartbeatJob]) -> String {
        guard heartbeats.count == 1, let job = heartbeats.first else {
            return "\(heartbeats.count) heartbeats"
        }
        let label = job.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let schedule = job.scheduleExpression?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch (label.isEmpty, schedule.isEmpty) {
        case (false, false): return "\(label) (\(schedule))"
        case (false, true): return label
        case (true, false): return "heartbeat (\(schedule))"
        case (true, true): return "heartbeat"
        }
    }

    /// The context item's text: `ctx 103k / 300k (34%)` (issue #42), token
    /// counts in k/M like the cumulative usage.
    public static func contextText(_ stats: ContextStats) -> String {
        "ctx \(tokenCount(stats.contextTokens)) / \(tokenCount(stats.contextWindow)) (\(stats.percent)%)"
    }

    /// Formats session totals without a label. Returns `nil` when no usage
    /// has been reported.
    public static func usageTooltip(_ status: SessionStatus) -> String? {
        var parts: [String] = []
        if status.inputTokens > 0 {
            parts.append("\(tokenCount(status.inputTokens)) in")
        }
        if status.outputTokens > 0 {
            parts.append("\(tokenCount(status.outputTokens)) out")
        }
        guard !parts.isEmpty else {
            return status.cost > 0 ? cost(status.cost) : nil
        }
        var text = parts.joined(separator: " / ")
        if status.cost > 0 {
            text += " · \(cost(status.cost))"
        }
        return text
    }

    /// The context item's tooltip reports session totals, not context size.
    public static func contextTooltip(_ status: SessionStatus?) -> String {
        status.flatMap(usageTooltip).map { "Session total: \($0)" } ?? "No token usage reported yet"
    }

    /// The status line's fallback tooltip, including when the context item is absent.
    public static func lineUsageTooltip(_ status: SessionStatus?) -> String {
        status.flatMap(usageTooltip).map { "Session total: \($0)" } ?? ""
    }

    /// The single most specific current activity (issue #32 objective:
    /// "current activity detail"): the rare, important states win over the
    /// generic ones, and the more specific tool flag wins over the general.
    static func activityDetail(_ status: SessionStatus) -> String? {
        if status.isCompacting { return "compacting" }
        if status.isQuotaParked { return "quota parked" }
        if status.isBashRunning { return "running bash" }
        if status.isRunningTools { return "running tools" }
        if status.isStreaming { return "streaming" }
        return nil
    }

    /// Compact token count: `858`, `2.4k`, `257k`, `4.5M`, `12M`. A value
    /// that rounds up to the next unit uses the integer form (`9999` is
    /// `10k`, never `10.0k`; issue #61).
    static func tokenCount(_ tokens: Int) -> String {
        if tokens < 1_000 {
            return "\(tokens)"
        }
        if tokens < 10_000 {
            let text = String(format: "%.1fk", Double(tokens) / 1_000)
            return text == "10.0k" ? "10k" : text
        }
        if tokens < 1_000_000 {
            return "\(Int((Double(tokens) / 1_000).rounded()))k"
        }
        if tokens < 10_000_000 {
            let text = String(format: "%.1fM", Double(tokens) / 1_000_000)
            return text == "10.0M" ? "10M" : text
        }
        return "\(Int((Double(tokens) / 1_000_000).rounded()))M"
    }

    /// Cost with two decimals (`$0.29`); a zero cost is omitted by the caller.
    static func cost(_ value: Double) -> String {
        String(format: "$%.2f", value)
    }
}
