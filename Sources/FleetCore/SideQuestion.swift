import Foundation

public enum SideQuestionLayoutMode: String, Codable, CaseIterable, Sendable {
    case inline
    case panel

    public static let panelMinWindowWidth: CGFloat = InspectorPlacement.trailingMinWindowWidth

    public func effectiveLayout(placement: InspectorPlacement) -> Self {
        placement == .trailing ? self : .inline
    }

    public func effectiveLayout(windowWidth: CGFloat) -> Self {
        windowWidth < Self.panelMinWindowWidth ? .inline : self
    }
}

public enum RightInspectorTab: String, Equatable, Sendable {
    case subagents
    case btw
}

public enum SideQuestionStatus: String, Codable, Sendable {
    case running
    case complete
    case cancelled
    case error
}

public struct SideQuestionTurn: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let question: String
    public let answer: String
    public let status: SideQuestionStatus
    public let errorMessage: String?

    public var blocks: [MarkdownBlock] { MarkdownParser.parse(answer) }

    public init(id: String, question: String, answer: String = "",
                status: SideQuestionStatus = .running, errorMessage: String? = nil) {
        self.id = id
        self.question = question
        self.answer = answer
        self.status = status
        self.errorMessage = errorMessage
    }
}

public struct SideQuestionPreviousTurn: Codable, Equatable, Sendable {
    public let question: String
    public let answer: String

    public init(question: String, answer: String) {
        self.question = question
        self.answer = answer
    }
}

public struct SideQuestionSessionState: Equatable, Sendable {
    public internal(set) var turns: [SideQuestionTurn] = []
    /// Dedicated BTW draft, edited in either layout but never in the main composer mode.
    public internal(set) var panelDraft = ""
    public internal(set) var isInlineCardVisible = false

    public var activeRunId: String? { turns.last(where: { $0.status == .running })?.id }
    public var isRunning: Bool { activeRunId != nil }
}

public enum SideQuestionInput {
    public static func extractCommand(from text: String) -> String? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard parts.count == 2, parts[0].lowercased() == "/btw" else { return nil }
        let question = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        return question.isEmpty ? nil : question
    }
}
