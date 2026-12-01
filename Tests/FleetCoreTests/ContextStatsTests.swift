import Foundation
import Testing
@testable import FleetCore

// The status line's context item (issue #42): decoding of the `get_session_stats`
// response (with and without context fields — older daemons keep working),
// the `ctx <used> / <window> (<pct>%)` format (units, percent, warning
// threshold), the tooltip that holds the cumulative usage, and the fake
// daemon's `get_session_stats` wire shape. All daemon interactions go through
// the fake Unix socket; no real daemon is ever contacted.

private func jsonValue(_ raw: String) -> JSONValue {
    try! JSONValue.fromString(raw)
}

// MARK: - Decoding

@Test func contextStatsDecodesFromSessionStatsData() {
    // The daemon's `data` shape (fake values): message counts, cumulative
    // tokens/cost, and the `contextUsage` object the item reads.
    let data = jsonValue(
        #"""
        {
            "sessionFile": "/tmp/pf-demo-sessions/fake-session.jsonl",
            "sessionId": "fake-session",
            "userMessages": 1, "assistantMessages": 3,
            "toolCalls": 1, "toolResults": 1, "totalMessages": 5,
            "tokens": {"input": 6, "output": 1219, "cacheRead": 0, "cacheWrite": 56830, "total": 58055},
            "cost": 0.31,
            "contextUsage": {"tokens": 103000, "contextWindow": 300000, "percent": 34.33}
        }
        """#
    )
    let stats = ContextStats(value: data)
    #expect(stats?.contextTokens == 103_000)
    #expect(stats?.contextWindow == 300_000)
    #expect(stats?.percent == 34)
    #expect(stats?.isWarning == false)
}

@Test func contextStatsIsNilWithoutContextFields() {
    // Older daemon: no contextUsage at all — the item is simply hidden.
    #expect(ContextStats(value: jsonValue(#"{"userMessages": 1, "cost": 0.31}"#)) == nil)
    // contextUsage present but incomplete: no tokens, no window.
    #expect(ContextStats(value: jsonValue(#"{"contextUsage": {"percent": 34.33}}"#)) == nil)
    #expect(ContextStats(value: jsonValue(#"{"contextUsage": {"tokens": 1000}}"#)) == nil)
    #expect(ContextStats(value: jsonValue(#"{"contextUsage": {"contextWindow": 300000}}"#)) == nil)
    // A zero window or negative count cannot be a share; zero context is fine (fresh session).
    #expect(ContextStats(value: jsonValue(#"{"contextUsage": {"tokens": 1000, "contextWindow": 0}}"#)) == nil)
    #expect(ContextStats(value: jsonValue(#"{"contextUsage": {"tokens": -5, "contextWindow": 300000}}"#)) == nil)
    #expect(ContextStats(contextTokens: 100, contextWindow: 0).percent == 0)
    let fresh = ContextStats(value: jsonValue(#"{"contextUsage": {"tokens": 0, "contextWindow": 300000}}"#))
    #expect(fresh?.percent == 0)
    #expect(ContextStats(value: jsonValue("{}")) == nil)
}

// MARK: - Formatting

@Test func contextItemTextUsesKAndMUnitsAndWholePercent() {
    #expect(
        StatusLineFormat.contextText(ContextStats(contextTokens: 103_000, contextWindow: 300_000))
            == "ctx 103k / 300k (34%)"
    )
    #expect(
        StatusLineFormat.contextText(ContextStats(contextTokens: 858, contextWindow: 200_000))
            == "ctx 858 / 200k (0%)"
    )
    #expect(
        StatusLineFormat.contextText(ContextStats(contextTokens: 1_240_000, contextWindow: 2_000_000))
            == "ctx 1.2M / 2.0M (62%)"
    )
    // Rounding to whole percent, not truncation: 79.6 -> 80 (warning).
    let almostFull = ContextStats(contextTokens: 159_200, contextWindow: 200_000)
    #expect(StatusLineFormat.contextText(almostFull) == "ctx 159k / 200k (80%)")
}

@Test func contextItemWarnsAtEightyPercentAndAbove() {
    #expect(ContextStats(contextTokens: 79_000, contextWindow: 100_000).isWarning == false)
    #expect(ContextStats(contextTokens: 80_000, contextWindow: 100_000).isWarning == true)
    #expect(ContextStats(contextTokens: 99_900, contextWindow: 100_000).isWarning == true)
    // Exactly 79.5% rounds to 80% — the display and the color agree.
    #expect(ContextStats(contextTokens: 79_500, contextWindow: 100_000).isWarning == true)
}

@Test func tooltipHoldsTheCumulativeUsage() {
    let full = SessionStatus(modelName: "opus-5.5", inputTokens: 257_000, outputTokens: 2_400, cost: 0.29)
    #expect(StatusLineFormat.usageTooltip(full) == "257k in / 2.4k out · $0.29")

    // Only the present sides show; cost keeps two decimals.
    let noOut = SessionStatus(inputTokens: 858, cost: 1.5758)
    #expect(StatusLineFormat.usageTooltip(noOut) == "858 in · $1.58")
    let noCost = SessionStatus(inputTokens: 4_511_168, outputTokens: 12_245)
    #expect(StatusLineFormat.usageTooltip(noCost) == "4.5M in / 12k out")

    // No usage at all: no tooltip text (the view falls back to a generic help).
    #expect(StatusLineFormat.usageTooltip(SessionStatus(modelName: "opus-5.5")) == nil)
    #expect(StatusLineFormat.usageTooltip(SessionStatus(inputTokens: 0, outputTokens: 0, cost: 0)) == nil)
}

@Test func contextItemIsPartOfTheStatusLine() {
    let status = SessionStatus(modelName: "opus-5.5", inputTokens: 257_000, outputTokens: 2_400, cost: 0.29)
    let context = ContextStats(contextTokens: 103_000, contextWindow: 300_000)
    let items = StatusLineFormat.items(status, context: context, isOnline: true)
    #expect(items.last == .context(context))
    #expect(items.last?.text == "ctx 103k / 300k (34%)")
    // Offline entries never show the context item.
    #expect(StatusLineFormat.items(status, context: context, isOnline: false) == [.model("opus-5.5")])
}

// MARK: - Fake daemon serves get_session_stats on the wire

@Test func contextStatsOverTheFakeSocket() async throws {
    let server = try DemoDaemonServer(
        sessions: [
            DemoSession(
                activeSessionId: "fake-session-alpha",
                sessionName: "bot-alpha",
                status: SessionStatus(modelName: "demo-opus-5.5"),
                stats: ContextStats(contextTokens: 103_000, contextWindow: 300_000)
            ),
            DemoSession(activeSessionId: "fake-session-unnamed"),
        ],
        enablePeriodicDemoEvents: false
    )
    defer { server.stop() }

    let controller = DaemonStatusController(socketPath: server.socketPath)

    // The wire command carries the session scope; the data decodes.
    let stats = try await controller.contextStats(activeSessionId: "fake-session-alpha")
    #expect(stats == ContextStats(contextTokens: 103_000, contextWindow: 300_000))
    let recorded = server.recordedStatusCommands()["get_session_stats"]?.first
    #expect(recorded?["type"]?.stringValue == "get_session_stats")
    #expect(recorded?["activeSessionId"]?.stringValue == "fake-session-alpha")

    // A session without stats (older-daemon shape) decodes to nil.
    #expect(try await controller.contextStats(activeSessionId: "fake-session-unnamed") == nil)

    // A refusal surfaces as an error, not a crash.
    server.setStatusQueryFailure("simulated stats refusal")
    do {
        _ = try await controller.contextStats(activeSessionId: "fake-session-alpha")
        Issue.record("get_session_stats should have thrown")
    } catch let error as DaemonClient.ClientError {
        guard case let .daemonRefusal(command, message) = error else {
            Issue.record("unexpected error kind")
            return
        }
        #expect(command == "get_session_stats")
        #expect(message?.contains("simulated stats refusal") == true)
    }
}

@Test func demoFixturesIncludeContextStats() {
    let sessions = DemoFixtures.defaultSessions()
    // bot-alpha sits at 30% (normal color), bot-beta at 85% (warning color),
    // so both states are visible in demo mode.
    #expect(
        sessions.first { $0.sessionName == "bot-alpha" }?.stats
            == ContextStats(contextTokens: 90_000, contextWindow: 300_000)
    )
    let beta = sessions.first { $0.sessionName == "bot-beta" }?.stats
    #expect(beta?.percent == 85)
    #expect(beta?.isWarning == true)
    // research-notes shows the item in the Sessions list too.
    #expect(sessions.first { $0.sessionName == "research-notes" }?.stats != nil)
    // Offline rows have no live session to query.
    #expect(sessions.first { $0.sessionName == "bot-gamma" }?.stats == nil)
}
