import Foundation
import Testing
@testable import FleetCore

// Status line under the input bar (issue #32): decoding of the daemon `list`
// row status fields (optional, so older daemons keep working) and the
// one-line format (token units, cost, omission of false/empty items).

// MARK: - Decoding

private func row(_ fields: String) -> JSONValue {
    // `fields` is "" or already starts with a comma.
    let json = #"{"activeSessionId":"fake-1","sessionName":"bot-alpha"\#(fields)}"#
    return try! JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
}

@Test func statusDecodesAllFields() throws {
    let value = row(
        #"""
        ,"model": {"id": "some-model-id", "name": "opus-5.5"},
        "thinkingLevel": "off",
        "isStreaming": true,
        "isRunningTools": false,
        "isBashRunning": true,
        "isCompacting": false,
        "isQuotaParked": false,
        "hasRunningSubagents": true,
        "hasRegisteredCronJob": true,
        "sessionActions": {"queuedCount": 2, "steering": ["s1", "s2"], "followUps": ["f1"]},
        "usage": {"inputTokens": 257000, "outputTokens": 2400, "cost": 0.29}
        """#
    )
    let status = SessionStatus(value: value)
    #expect(status?.modelName == "opus-5.5")
    #expect(status?.thinkingLevel == "off")
    #expect(status?.isStreaming == true)
    #expect(status?.isRunningTools == false)
    #expect(status?.isBashRunning == true)
    #expect(status?.isCompacting == false)
    #expect(status?.isQuotaParked == false)
    #expect(status?.hasRunningSubagents == true)
    #expect(status?.hasRegisteredCronJob == true)
    #expect(status?.queuedCount == 2)
    #expect(status?.steeringCount == 2)
    #expect(status?.followUpCount == 1)
    #expect(status?.inputTokens == 257_000)
    #expect(status?.outputTokens == 2_400)
    #expect(status?.cost == 0.29)
}

@Test func statusModelFallsBackToModelId() {
    let value = row(#", "model": {"id": "glm-5.3"}"#)
    #expect(SessionStatus(value: value)?.modelName == "glm-5.3")
}

@Test func statusIsNilWhenRowHasNoStatusFields() {
    // A row from an older daemon: none of the issue #32 fields.
    #expect(SessionStatus(value: row("")) == nil)
    // Unknown extra fields alone do not make a status.
    #expect(SessionStatus(value: row(#", "messageCount": 40"#)) == nil)
}

@Test func statusDecodesPartiallyPresentFields() {
    // Only usage present: everything else defaults, nothing crashes.
    let value = row(#", "usage": {"inputTokens": 858, "outputTokens": 0, "cost": 0.0}"#)
    let status = SessionStatus(value: value)
    #expect(status?.inputTokens == 858)
    #expect(status?.outputTokens == 0)
    #expect(status?.cost == 0)
    #expect(status?.modelName == nil)
    #expect(status?.thinkingLevel == nil)
    #expect(status?.queuedCount == 0)
}

@Test func daemonSessionInfoCarriesStatus() throws {
    let withStatus = DaemonSessionInfo(
        value: row(
            #"""
            ,"activity": "working",
            "model": {"id": "opus-5.5", "name": "opus-5.5"},
            "isBashRunning": true
            """#
        )
    )
    #expect(withStatus?.status?.modelName == "opus-5.5")
    #expect(withStatus?.status?.isBashRunning == true)

    let withoutStatus = DaemonSessionInfo(value: row(#", "activity": "idle""#))
    #expect(withoutStatus?.status == nil)
}

@Test func mergesCarryStatusIntoSidebarEntries() {
    let entries = [FleetEntry(name: "bot-alpha", sessionId: "fake-session-alpha", status: "active")]
    let sessions = [
        DaemonSessionInfo(
            activeSessionId: "fake-live-1",
            sessionId: "fake-session-alpha",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "opus-5.5", thinkingLevel: "off")
        ),
        DaemonSessionInfo(
            activeSessionId: "fake-session-research",
            name: "research-notes",
            hasLiveWorker: true,
            status: SessionStatus(modelName: "gemini-4-neon", inputTokens: 4_511_168)
        ),
        DaemonSessionInfo(activeSessionId: "fake-session-unnamed", hasLiveWorker: true),
    ]
    let (bots, _) = mergeRoster(entries: entries, sessions: sessions)
    #expect(bots[0].status?.modelName == "opus-5.5")

    let list = mergeSessions(sessions: sessions, excludingBotSessionIds: ["fake-session-alpha"])
    let research = list.first { $0.key == "fake-session-research" }
    #expect(research?.status?.inputTokens == 4_511_168)
    #expect(list.first { $0.key == "fake-session-unnamed" }?.status == nil)
}

// MARK: - Formatting

@Test func statusLineMatchesTheIssueExample() {
    let status = SessionStatus(
        modelName: "sample-model",
        thinkingLevel: "off",
        isBashRunning: true,
        hasRunningSubagents: true,
        hasRegisteredCronJob: true,
        queuedCount: 2,
        inputTokens: 257_000,
        outputTokens: 2_400,
        cost: 0.29
    )
    // The context item is optional; session totals never appear inline.
    #expect(
        StatusLineFormat.line(status, isOnline: true)
            == "sample-model · thinking off · running bash · ⑂ subagents · ⏱ cron · 2 queued"
    )
    #expect(
        StatusLineFormat.line(status, context: ContextStats(contextTokens: 103_000, contextWindow: 300_000), isOnline: true)
            == "sample-model · thinking off · running bash · ⑂ subagents · ⏱ cron · 2 queued · ctx 103k / 300k (34%)"
    )
}

@Test func statusLineHeartbeatItemFollowsFetchedJobs() {
    // Agent-owned `rlm_heartbeat` jobs leave `hasRegisteredCronJob` false on
    // the roster row; the fetched jobs still drive the ⏱ item (issue #111).
    let status = SessionStatus(modelName: "opus-5.5", thinkingLevel: "off")

    // One job: label and schedule, label only, schedule only, neither —
    // surrounding whitespace trimmed.
    let both = HeartbeatJob(label: "  build-watch  ", scheduleExpression: "\n*/5 * * * * ")
    #expect(
        StatusLineFormat.items(status, heartbeats: [both], isOnline: true)
            == [.model("opus-5.5"), .thinking("off"), .cron("build-watch (*/5 * * * *)")]
    )
    #expect(
        StatusLineFormat.items(status, heartbeats: [HeartbeatJob(label: "build-watch")], isOnline: true)
            == [.model("opus-5.5"), .thinking("off"), .cron("build-watch")]
    )
    #expect(
        StatusLineFormat.items(status, heartbeats: [HeartbeatJob(scheduleExpression: "*/5 * * * *")], isOnline: true)
            == [.model("opus-5.5"), .thinking("off"), .cron("heartbeat (*/5 * * * *)")]
    )
    #expect(
        StatusLineFormat.items(status, heartbeats: [HeartbeatJob(label: "  ")], isOnline: true)
            == [.model("opus-5.5"), .thinking("off"), .cron("heartbeat")]
    )

    // Several jobs collapse into a count.
    let many = [
        HeartbeatJob(label: "build-watch", scheduleExpression: "*/5 * * * *"),
        HeartbeatJob(label: "poll-check", scheduleExpression: "0 * * * *")
    ]
    #expect(
        StatusLineFormat.items(status, heartbeats: many, isOnline: true)
            == [.model("opus-5.5"), .thinking("off"), .cron("2 heartbeats")]
    )
    #expect(
        StatusLineFormat.line(status, heartbeats: many, isOnline: true)
            == "opus-5.5 · thinking off · ⏱ 2 heartbeats"
    )

    // Fetched jobs win over the roster flag; the flag alone keeps the bare
    // `⏱ cron`; without either, no item at all.
    let flagged = SessionStatus(modelName: "opus-5.5", hasRegisteredCronJob: true)
    #expect(
        StatusLineFormat.items(flagged, heartbeats: [HeartbeatJob(label: "poll-check")], isOnline: true)
            == [.model("opus-5.5"), .cron("poll-check")]
    )
    #expect(
        StatusLineFormat.items(flagged, isOnline: true) == [.model("opus-5.5"), .cron("cron")]
    )
    #expect(
        StatusLineFormat.items(status, isOnline: true) == [.model("opus-5.5"), .thinking("off")]
    )

    // Offline drops the heartbeat item like every other runtime item.
    #expect(
        StatusLineFormat.items(flagged, heartbeats: many, isOnline: false) == [.model("opus-5.5")]
    )
}

@Test func statusLineTokenUnits() {
    #expect(StatusLineFormat.tokenCount(858) == "858")
    #expect(StatusLineFormat.tokenCount(2_400) == "2.4k")
    // 9999 rounds up a full unit: integer form, never "10.0k" (issue #61).
    #expect(StatusLineFormat.tokenCount(9_999) == "10k")
    #expect(StatusLineFormat.tokenCount(9_949) == "9.9k")
    #expect(StatusLineFormat.tokenCount(257_000) == "257k")
    #expect(StatusLineFormat.tokenCount(4_511_168) == "4.5M")
    #expect(StatusLineFormat.tokenCount(12_345_678) == "12M")
}

@Test func statusLineOmitsInlineSessionTotals() {
    let context = ContextStats(contextTokens: 103_000, contextWindow: 300_000)
    let both = SessionStatus(modelName: "sample-model", inputTokens: 257_000, outputTokens: 2_400, cost: 0.29)
    #expect(StatusLineFormat.items(both, context: context, isOnline: true) == [.model("sample-model"), .context(context)])
    #expect(StatusLineFormat.items(both, isOnline: true) == [.model("sample-model")])
    #expect(StatusLineFormat.items(SessionStatus(inputTokens: 858), isOnline: true).isEmpty)
    #expect(StatusLineFormat.items(SessionStatus(outputTokens: 2), isOnline: true).isEmpty)
}

@Test func statusLineTooltipsShowSessionTotals() {
    let cases: [(SessionStatus, String)] = [
        (SessionStatus(inputTokens: 257_000, outputTokens: 2_400, cost: 0.29), "Session total: 257k in / 2.4k out · $0.29"),
        (SessionStatus(inputTokens: 4_511_168, outputTokens: 12_345_678), "Session total: 4.5M in / 12M out"),
        (SessionStatus(inputTokens: 858), "Session total: 858 in"),
        (SessionStatus(outputTokens: 2_400), "Session total: 2.4k out"),
        (SessionStatus(cost: 1.5758), "Session total: $1.58"),
    ]
    for (status, expected) in cases {
        #expect(StatusLineFormat.contextTooltip(status) == expected)
        #expect(StatusLineFormat.lineUsageTooltip(status) == expected)
    }
}

@Test func statusLineTooltipsWithoutUsage() {
    for status: SessionStatus? in [SessionStatus(), nil] {
        #expect(StatusLineFormat.contextTooltip(status) == "No token usage reported yet")
        #expect(StatusLineFormat.lineUsageTooltip(status).isEmpty)
    }
}

@Test func statusLineCostFormatting() {
    #expect(StatusLineFormat.cost(0.29) == "$0.29")
    #expect(StatusLineFormat.cost(1.5758) == "$1.58")
    #expect(StatusLineFormat.cost(6.1483) == "$6.15")
}

@Test func statusLineOmitsFalseAndEmptyItems() {
    // Everything false/empty: only the model remains.
    let idle = SessionStatus(modelName: "opus-5.5", thinkingLevel: "off")
    #expect(StatusLineFormat.line(idle, isOnline: true) == "opus-5.5 · thinking off")

    // No model either: nothing at all.
    #expect(StatusLineFormat.line(SessionStatus(), isOnline: true) == "")

    // Queued breakdown: counts of steering and follow-ups get their own items.
    let queued = SessionStatus(modelName: "opus-5.5", queuedCount: 3, steeringCount: 1, followUpCount: 2)
    #expect(
        StatusLineFormat.line(queued, isOnline: true)
            == "opus-5.5 · 3 queued · 1 steering · 2 follow-ups"
    )
    #expect(StatusLineFormat.line(SessionStatus(followUpCount: 1), isOnline: true) == "1 follow-up")
}

@Test func statusLinePicksTheMostSpecificActivityDetail() {
    #expect(StatusLineFormat.activityDetail(SessionStatus(isStreaming: true)) == "streaming")
    #expect(StatusLineFormat.activityDetail(SessionStatus(isStreaming: true, isRunningTools: true)) == "running tools")
    #expect(
        StatusLineFormat.activityDetail(SessionStatus(isStreaming: true, isRunningTools: true, isBashRunning: true))
            == "running bash"
    )
    #expect(
        StatusLineFormat.activityDetail(SessionStatus(isBashRunning: true, isCompacting: true)) == "compacting"
    )
    #expect(
        StatusLineFormat.activityDetail(SessionStatus(isBashRunning: true, isQuotaParked: true)) == "quota parked"
    )
    #expect(StatusLineFormat.activityDetail(SessionStatus()) == nil)
}

@Test func statusLineOfflineShowsOnlyTheModel() {
    let status = SessionStatus(
        modelName: "opus-5.5",
        thinkingLevel: "off",
        isBashRunning: true,
        hasRunningSubagents: true,
        queuedCount: 2,
        inputTokens: 257_000,
        outputTokens: 2_400,
        cost: 0.29
    )
    #expect(StatusLineFormat.line(status, isOnline: false) == "opus-5.5")
    // Offline with no model: nothing at all.
    #expect(StatusLineFormat.line(SessionStatus(isBashRunning: true), isOnline: false) == "")
}

// MARK: - Demo daemon serves the status fields on the wire

@Test func demoDaemonListRowsCarryStatusFields() async throws {
    let server = try DemoDaemonServer(
        sessions: [
            DemoSession(
                activeSessionId: "fake-session-alpha",
                sessionName: "bot-alpha",
                status: SessionStatus(
                    modelName: "opus-5.5",
                    thinkingLevel: "off",
                    isBashRunning: true,
                    hasRunningSubagents: true,
                    queuedCount: 2,
                    steeringCount: 1,
                    inputTokens: 257_000,
                    outputTokens: 2_400,
                    cost: 0.29
                )
            ),
            DemoSession(activeSessionId: "fake-session-unnamed"),
        ]
    )
    defer { server.stop() }

    let lister = DaemonSessionLister(socketPath: server.socketPath)
    let sessions = try await lister.listSessions()
    let alpha = sessions.first { $0.activeSessionId == "fake-session-alpha" }
    #expect(alpha?.status?.modelName == "opus-5.5")
    #expect(alpha?.status?.isBashRunning == true)
    #expect(alpha?.status?.queuedCount == 2)
    #expect(alpha?.status?.steeringCount == 1)
    #expect(alpha?.status?.inputTokens == 257_000)
    #expect(sessions.first { $0.activeSessionId == "fake-session-unnamed" }?.status == nil)
}

@Test func demoFixturesIncludeStatusRows() {
    let sessions = DemoFixtures.defaultSessions()
    let alpha = sessions.first { $0.sessionName == "bot-alpha" }
    #expect(alpha?.status?.modelName == "demo-opus-5.5")
    #expect(alpha?.status?.hasRunningSubagents == true)
    let beta = sessions.first { $0.sessionName == "bot-beta" }
    #expect(beta?.status?.isBashRunning == true)
    #expect(beta?.status?.queuedCount == 2)
    // Offline fixture rows keep the status line minimal (model only).
    let gamma = sessions.first { $0.sessionName == "bot-gamma" }
    #expect(gamma?.status == nil)
}

@Test func statusLineCountLabelsDistinguishRunningIdleAndFinishedChildren() {
    let examples: [([SubagentOutcome], String)] = [
        ([.running, .running], "2"),
        ([.idle, .idle], "2 idle"),
        ([.running, .idle, .idle], "1"),
        ([.done, .cancelled], "0"),
        ([], "0"),
    ]
    for (outcomes, label) in examples {
        let children = outcomes.enumerated().map { index, outcome in
            SubagentNode(id: "child-\(index)", name: "worker-\(index)", depth: 1, outcome: outcome,
                         workerLoaded: outcome == .running || outcome == .idle)
        }
        let tree = SubagentNode(id: "root", name: "bot-alpha", depth: 0, outcome: .idle,
                                workerLoaded: true, childNodes: children)
        let info = SubagentLineInfo(tree: tree, seenFailedChildIDs: [])
        #expect(info.countLabel == label)
        #expect(StatusLineItem.subagents(info).text == "⑂ \(label)")
    }
}

@Test func statusLineSubagentTooltipShowsCountsAndCapsEachListAtFiveNames() {
    let info = SubagentLineInfo(
        runningCount: 6, runningNames: (1...6).map { "runner-\($0)" },
        idleNames: (1...29).map { "worker-\($0)" }, hasUnopenedFailure: true
    )
    #expect(StatusLineFormat.subagentTooltip(info) == """
        Running (6): runner-1, runner-2, runner-3, runner-4, runner-5, +1 more
        Idle (29): worker-1, worker-2, worker-3, worker-4, worker-5, +24 more
        A subagent failed
        Show the subagent tree (Cmd+Option+I)
        """)
    let idleOnly = SubagentLineInfo(runningCount: 0, runningNames: [], idleNames: ["worker-alpha"], hasUnopenedFailure: false)
    #expect(StatusLineFormat.subagentTooltip(idleOnly) == "Idle (1): worker-alpha\nShow the subagent tree (Cmd+Option+I)")
    #expect(StatusLineFormat.subagentTooltip(nil) == "Show the subagent tree (Cmd+Option+I)")
}


// MARK: - Heartbeat label (issue #421: the child status row reuses it)

@Test func heartbeatLabelFormatsOneJobSeveralJobsAndEmpty() {
    // One job: label and schedule when known (issue #111's convention).
    #expect(
        StatusLineFormat.heartbeatLabel([HeartbeatJob(label: "watch", scheduleExpression: "*/5 * * * *")])
            == "watch (*/5 * * * *)")
    // Label without a schedule, schedule without a label, and neither.
    #expect(StatusLineFormat.heartbeatLabel([HeartbeatJob(label: "watch")]) == "watch")
    #expect(StatusLineFormat.heartbeatLabel([HeartbeatJob(scheduleExpression: "*/5 * * * *")]) == "heartbeat (*/5 * * * *)")
    #expect(StatusLineFormat.heartbeatLabel([HeartbeatJob()]) == "heartbeat")
    // Several jobs collapse into a count; zero jobs never render an item
    // (the child status row hides the ⏱ readout entirely, issue #421).
    #expect(
        StatusLineFormat.heartbeatLabel([
            HeartbeatJob(label: "one", scheduleExpression: "*/4 * * * *"),
            HeartbeatJob(label: "two", scheduleExpression: "*/9 * * * *"),
        ]) == "2 heartbeats")
    #expect(StatusLineFormat.heartbeatLabel([]) == "0 heartbeats")
}
