/// A per-session preference independent of the session's model.
public enum AgentEffort: String, CaseIterable, Codable, Equatable, Sendable {
    case interactive
    case balanced
    case deep

    public var label: String {
        switch self {
        case .interactive: "⚡ Interactive"
        case .balanced: "⚖️ Balanced"
        case .deep: "🔬 Deep"
        }
    }

    public var compactLabel: String { label }

    public func mappedThinkingLevel(supportedLevels: [ThinkingLevel]) -> ThinkingLevel? {
        guard supportedLevels.count > 1 else { return nil }
        switch self {
        case .interactive:
            return [.off, .minimal, .low].first(where: supportedLevels.contains) ?? supportedLevels.first
        case .balanced:
            return [.medium, .low, .high, .minimal, .off, .xhigh, .max].first(where: supportedLevels.contains)
        case .deep:
            return supportedLevels.contains(.high) ? .high : supportedLevels.last
        }
    }
}

public enum AgentEffortTag {
    public static func prepend(_ effort: AgentEffort, to text: String) -> String {
        guard !text.hasPrefix("/"), strip(from: text).effort == nil else { return text }
        return "\(tag(for: effort))\n\(text)"
    }

    public static func strip(from text: String) -> (effort: AgentEffort?, text: String) {
        // Swift treats CRLF as one Character, so either terminator advances by one index.
        guard let end = text.firstIndex(where: { $0 == "\n" || $0 == "\r\n" }),
              let effort = AgentEffort.allCases.first(where: { tag(for: $0) == text[..<end] })
        else { return (nil, text) }
        return (effort, String(text[text.index(after: end)...]))
    }

    private static func tag(for effort: AgentEffort) -> String {
        "[agent-effort: \(effort.rawValue)]"
    }
}
