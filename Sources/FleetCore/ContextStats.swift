/// Context usage of one session, decoded from a read-only `get_session_stats`
/// daemon response (issue #42): the current context size against the model's
/// context window, shown by the status line as `ctx 103k / 300k (34%)`.
///
/// Only `contextUsage.tokens` and `contextUsage.contextWindow` are needed; an
/// older daemon that omits them decodes to `nil` and the status line simply
/// hides the context item (requirements/ui/status-line.md).
import Foundation

public struct ContextStats: Equatable, Sendable {
    /// `contextUsage.tokens` — the session's current context size in tokens.
    public let contextTokens: Int
    /// `contextUsage.contextWindow` — the model's context window in tokens.
    public let contextWindow: Int

    public init(contextTokens: Int, contextWindow: Int) {
        self.contextTokens = contextTokens
        self.contextWindow = contextWindow
    }

    /// Decode the `data` object of a `get_session_stats` response. Returns
    /// `nil` when `contextUsage` or its token/window fields are absent (older
    /// daemon): the context item is then simply hidden.
    public init?(value: JSONValue) {
        let usage = value["contextUsage"]
        guard let tokens = usage?["tokens"]?.intValue,
            let window = usage?["contextWindow"]?.intValue,
            tokens >= 0,
            window > 0
        else { return nil }
        self.init(contextTokens: Int(tokens), contextWindow: Int(window))
    }

    /// The used share of the window, in whole percent (rounded).
    public var percent: Int {
        guard contextWindow > 0, contextTokens > 0 else { return 0 }
        return Int((Double(contextTokens) / Double(contextWindow) * 100).rounded())
    }

    /// At >= 80% of the window the status line's context item warns (orange).
    public var isWarning: Bool { percent >= 80 }
}
