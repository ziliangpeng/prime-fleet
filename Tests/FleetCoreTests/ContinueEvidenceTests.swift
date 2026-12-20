import Foundation
import Testing
@testable import FleetCore

@Suite struct ContinueEvidenceTests {
    @Test(arguments: [429, 502]) func needsOrderedLiveFailureAndRetryEnd(_ code: Int64) throws {
        var run = try Rig()
        let assistant = Rig.assistant(.int(code))
        run.start()
        run.send("message_end", ["message": assistant])
        #expect(run.episode.failure == nil)
        run.end(assistant)
        #expect(run.episode.failure == nil)
        let terminal = run.retryEnd(0)
        let failure = try #require(run.episode.failure)
        #expect(failure.settledAt == terminal.receivedAt)
        run.episode.observe(terminal)
        #expect(run.episode.failure == failure)
        #expect(run.episode.root.idleRow(in: [Rig.idle], scope: .roster) == Rig.idle)
        run.start()
        run.end(assistant)
        run.retryEnd(0)
        #expect(run.episode.failure?.id != failure.id)
        #expect(run.episode.failure != nil)
    }

    @Test(arguments: [JSONValue.string("429"), .double(429), .int(401), .int(500), .int(503), .null])
    func malformedOrOtherStatusCannotQualify(_ status: JSONValue) throws {
        var run = try Rig()
        run.start()
        run.end(Rig.assistant(status))
        run.retryEnd(0)
        #expect(run.episode.failure == nil)
    }

    @Test func retryCountsDoNotIdentifyAttempts() throws {
        var run = try Rig()
        for (index, attempt) in [1, 2, 1].enumerated() {
            run.start()
            run.end(Rig.assistant(.int(index == 0 ? 500 : 429)))
            run.send("auto_retry_start", ["attempt": .int(Int64(attempt)), "maxAttempts": .int(8),
                                          "delayMs": .int(5), "errorMessage": .string("Fake error.")])
            #expect(run.episode.failure == nil)
        }
        run.start()
        run.end(Rig.assistant(.int(502)))
        run.retryEnd(4)
        #expect(run.episode.failure != nil)
    }

    @Test(arguments: [1, 2]) func missingRetryStartDoesNotQualify(_ attempt: Int64) throws {
        var run = try Rig()
        run.start()
        run.end(Rig.assistant(.int(429)))
        run.retryEnd(attempt)
        run.retryEnd(0)
        #expect(run.episode.failure == nil)
    }

    @Test func admittedAndRemoteEchoDuringInitialTurnDoNotEraseTheirRun() throws {
        for admitted in [false, true] {
            var run = try Rig()
            run.start()
            let user: JSONValue = .object(["role": .string("user"), "content": .string("Fake prompt.")])
            run.send("message_start", ["message": user], admittedEcho: admitted)
            run.send("message_end", ["message": user])
            run.end(Rig.assistant(.int(429)))
            run.retryEnd(0)
            #expect(run.episode.failure != nil)
            run.send("message_end", ["message": user], admittedEcho: admitted)
            #expect(run.episode.failure == nil)
        }
    }

    @Test func followOnToolTurnReplacesEarlierTurnWithoutReplacingRun() throws {
        var run = try Rig()
        run.start()
        let tool = Rig.assistant(.null, reason: "toolUse")
        let failed = Rig.assistant(.int(429))
        run.send("turn_end", ["message": tool, "toolResults": .array([])])
        run.send("turn_start")
        run.send("turn_end", ["message": failed, "toolResults": .array([])])
        run.send("agent_end", ["messages": .array([tool, failed])])
        run.retryEnd(0)
        #expect(run.episode.failure != nil)
    }

    @Test func knownVetoesSurviveIdleAndRepeatedEnds() throws {
        for signal in ["local-stop", "aborted-assistant", "fallback-settle", "cancellation", "compaction"] {
            var run = try Rig()
            run.start()
            run.end(Rig.assistant(.int(429)))
            if signal != "cancellation" { run.retryEnd(0) }
            switch signal {
            case "local-stop": run.episode.invalidate()
            case "aborted-assistant": run.send("message_end", ["message": Rig.assistant(.int(429), reason: "aborted")])
            case "fallback-settle": run.send("turn_end", ["error": .string("Fake fallback.")])
            case "cancellation": run.retryEnd(0, error: "Retry cancelled")
            default: run.send("compaction_start")
            }
            run.retryEnd(0)
            #expect(run.episode.root.idleRow(in: [Rig.idle], scope: .roster) == Rig.idle)
            #expect(run.episode.failure == nil)
        }
    }

    @Test func laterActiveActionOrToolWorkVetoesButIdleClearDoesNot() throws {
        for signal in ["session_action_update", "tool_execution_start"] {
            var run = try Rig()
            run.start()
            run.end(Rig.assistant(.int(429)))
            run.retryEnd(0)
            let failure = try #require(run.episode.failure)
            run.send("session_action_update", ["actions": Rig.actions])
            #expect(run.episode.failure == failure)
            let active = Rig.changed(Rig.actions, "active", .object(["kind": .string("turn"), "phase": .string("preparing")]))
            run.send(signal, ["actions": active])
            #expect(run.episode.failure == nil)
        }
    }

    @Test func aLaterAbortOrSuccessDoesNotDonateEarlierRetryStatus() throws {
        for reason in ["stop", "aborted", "error"] {
            var run = try Rig()
            run.start()
            run.end(Rig.assistant(.int(429)))
            run.send("auto_retry_start", ["attempt": .int(1), "maxAttempts": .int(8),
                                          "delayMs": .int(5), "errorMessage": .string("Fake error.")])
            run.start()
            run.end(Rig.assistant(.int(500), reason: reason))
            run.retryEnd(1, success: reason == "stop")
            #expect(run.episode.failure == nil)
        }
    }

    @Test func turnAndLatestAssistantMustAgree() throws {
        for tail in [Rig.assistant(.int(502)), Rig.assistant(.int(429), reason: "stop"),
                     Rig.changed(Rig.assistant(.int(429)), "diagnostics", .array([Rig.diagnostic(.int(429)), Rig.diagnostic(.int(429))])),
                     Rig.changed(Rig.assistant(.int(429)), "diagnostics", .array([Rig.diagnostic(.int(429), type: "other")])),
                     Rig.changed(Rig.assistant(.int(429)), "diagnostics", nil)] {
            var run = try Rig()
            run.start()
            let failed = Rig.assistant(.int(429))
            run.send("turn_end", ["message": failed, "toolResults": .array([])])
            run.send("agent_end", ["messages": .array([failed, tail])])
            run.retryEnd(0)
            #expect(run.episode.failure == nil)
        }
    }

    @Test func attachDoesNotSeedAnAlreadyRunningOrHistoricalEpisode() throws {
        let working = Rig.changed(Rig.idle, "activity", .string("working"))
        var run = try Rig(snapshot: Rig.snapshot(summary: working))
        let failure = Rig.assistant(.int(429))
        run.end(failure)
        run.retryEnd(0)
        #expect(run.episode.failure == nil)
        run.start()
        run.end(failure)
        run.retryEnd(0)
        #expect(run.episode.failure != nil)
    }

    @Test func malformedAttachProofIsNotRestoredByConvenienceFields() {
        let valid = Rig.snapshot()
        let reject: (DaemonSnapshot) -> Bool = { ContinueRoot(snapshot: $0, durableID: Rig.durable, liveID: Rig.live) == nil }
        var bad = valid
        bad.hasVerifiedAttachIdentity = false
        #expect(reject(bad))
        bad = valid
        bad.snapshot = Rig.changed(bad.snapshot, "state", .object(["sessionId": .string("different-store"), "activeSessionId": .string(Rig.live)]))
        #expect(reject(bad))
        bad = valid
        bad.snapshot = Rig.changed(bad.snapshot, "lastEventCursor", .object(["generation": .string(Rig.generation), "sequence": .int(4)]))
        #expect(reject(bad))
        bad = Rig.snapshot(summary: Rig.changed(Rig.idle, "rlmDepth", .int(1)))
        #expect(reject(bad))
    }

    @Test func strictIdleChecksExactReadyRootAndBothIDAxes() throws {
        let root = try Rig().episode.root
        #expect(root.idleRow(in: [Rig.idle], scope: .roster) == Rig.idle)
        let successor = Rig.changed(Rig.idle, "workerInstanceId", .string("next-worker"))
        #expect(root.hasDifferentWorker(in: [successor], scope: .roster))
        #expect(root.idleRow(in: [successor], scope: .roster) == nil)
        #expect(!root.hasDifferentWorker(in: [Rig.idle, successor], scope: .roster))
        for (key, bad) in [("activity", JSONValue.string("working")), ("workerState", nil), ("isQuotaParked", .bool(true)),
                           ("isRunningTools", .bool(true)), ("hasRunningSubagents", .bool(true)),
                           ("isBashRunning", .bool(true)), ("isCompacting", .bool(true)), ("isSessionActive", nil),
                           ("unfinishedActionCount", .int(1)), ("sessionActions", nil), ("parentSessionId", .string("fake-parent"))] {
            #expect(root.idleRow(in: [Rig.changed(Rig.idle, key, bad)], scope: .roster) == nil)
        }
        for actions in [Rig.changed(Rig.actions, "active", .object([:])), Rig.changed(Rig.actions, "queuedCount", .int(1)),
                        Rig.changed(Rig.actions, "followUps", .array([.string("Fake prompt.")]))] {
            #expect(root.idleRow(in: [Rig.changed(Rig.idle, "sessionActions", actions)], scope: .roster) == nil)
        }
        let saved = Rig.changed(Rig.changed(Rig.changed(Rig.idle, "activeSessionId", .string(Rig.durable)),
                                            "workerState", nil), "workerInstanceId", nil)
        #expect(root.idleRow(in: [saved], scope: .roster) == nil)
        #expect(root.idleRow(in: [saved, Rig.idle], scope: .roster) == Rig.idle)
        #expect(root.idleRow(in: [saved, Rig.idle], scope: .liveOnly) == nil)
        #expect(root.idleRow(in: [Rig.idle, Rig.idle], scope: .roster) == nil)
        #expect(root.idleRow(in: [Rig.idle, .object(["sessionId": .string(" " + Rig.durable)])], scope: .roster) == nil)
        #expect(root.idleRow(in: [Rig.idle, .object(["sessionId": .string(Rig.live)])], scope: .roster) == nil)
    }

    @Test func liveWatermarkRouteReplayAndConflictingDuplicate() throws {
        for problem in ["wrong-route", "mismatched-meta", "new-generation", "replay", "missing", "negative", "conflicting-repeat"] {
            var run = try Rig()
            run.start()
            let attempt = run.end(Rig.assistant(.int(429)))
            let valid = Rig.frame("message_update", at: run.sequence + 1)
            let meta = valid.value["meta"]
            let ignored: DaemonEventFrame
            switch problem {
            case "wrong-route": ignored = Rig.replacing(valid, "activeSessionId", .string("other-live"))
            case "mismatched-meta": ignored = Rig.replacing(valid, "meta", Rig.changed(meta, "activeSessionId", .string("other-live")))
            case "new-generation": ignored = Rig.frame("message_update", at: run.sequence + 1, generation: "other-generation")
            case "replay": ignored = Rig.replacing(valid, "meta", Rig.changed(meta, "replayed", .bool(true)))
            case "missing": ignored = Rig.replacing(valid, "meta", nil)
            case "negative": ignored = Rig.frame("message_update", at: -1)
            default: ignored = Rig.replacing(attempt, "event", .object(["type": .string("agent_end"), "messages": .array([Rig.assistant(.int(502))])]))
            }
            #expect(!run.episode.acceptsLiveFrame(ignored))
            run.episode.observe(ignored)
            run.sequence += 1
            run.retryEnd(0)
            #expect(run.episode.failure == nil)
        }
    }

    @Test func coalescedGapsAreAllowedButOnlyKnownAssistantDeltasCollapse() throws {
        var run = try Rig()
        run.start()
        let first = Rig.frame("message_update", at: run.sequence + 3, ["message": Rig.assistant(.null)])
        let last = Rig.frame("message_update", at: run.sequence + 8, ["message": Rig.assistant(.null)])
        #expect(ContinueEpisode.canCollapse(first, last))
        #expect(!ContinueEpisode.canCollapse(last, first))
        #expect(!ContinueEpisode.canCollapse(first, Rig.replacing(last, "meta", nil)))
        #expect(!ContinueEpisode.canCollapse(first, Rig.frame("agent_end", at: run.sequence + 8)))
        var validCollapse = last
        validCollapse.firstCollapsedSequence = UInt64(run.sequence + 3)
        run.episode.observe(validCollapse)
        run.sequence += 8
        run.end(Rig.assistant(.int(429)))
        run.retryEnd(0)
        #expect(run.episode.failure != nil)

        var overlappingCollapse = Rig.frame("message_update", at: run.sequence + 7)
        overlappingCollapse.firstCollapsedSequence = UInt64(run.sequence - 1)
        #expect(!run.episode.acceptsLiveFrame(overlappingCollapse))
        run.episode.observe(overlappingCollapse)
        #expect(run.episode.failure == nil)
        #expect(!run.episode.acceptsLiveFrame(Rig.frame("agent_start", at: run.sequence + 5)))
    }
}

private struct Rig {
    static let live = "fake-active-alpha"
    static let durable = "fake-store-alpha"
    static let worker = "fake-worker-alpha"
    static let generation = "fake-generation-alpha"
    static let actions: JSONValue = .object(["queuedCount": .int(0), "steering": .array([]), "followUps": .array([])])
    static let idle: JSONValue = .object([
        "activeSessionId": .string(live), "sessionId": .string(durable), "workerInstanceId": .string(worker),
        "workerState": .string("ready"), "lifecycle": .string("live"), "activity": .string("idle"),
        "rlmDepth": .int(0), "runtimeKind": .string("top-level"), "isSessionActive": .bool(false),
        "isStreaming": .bool(false), "isRunningTools": .bool(false), "isBashRunning": .bool(false),
        "isCompacting": .bool(false), "isQuotaParked": .bool(false), "hasRunningSubagents": .bool(false),
        "unfinishedActionCount": .int(0), "sessionActions": actions, "sessionFile": .string("/tmp/fake.jsonl")
    ])

    var sequence: Int64 = 5
    var episode: ContinueEpisode

    init(snapshot: DaemonSnapshot = Rig.snapshot()) throws {
        episode = ContinueEpisode(root: try #require(ContinueRoot(snapshot: snapshot, durableID: Self.durable, liveID: Self.live)))
    }

    static func snapshot(summary: JSONValue = idle) -> DaemonSnapshot {
        var result = DaemonSnapshot(activeSessionId: live, sessionFile: nil, snapshot: .object([
            "activeSessionId": .string(live), "summary": summary,
            "state": .object(["activeSessionId": .string(live), "sessionId": .string(durable)]),
            "lastEventCursor": .object(["generation": .string(generation), "sequence": .int(5)]),
            "lastEventSequence": .int(5)
        ]), messages: [assistant(.int(429))], lastEventSequence: 5, lastEventGeneration: generation, chunkCount: 0)
        result.hasVerifiedAttachIdentity = true
        return result
    }

    static func diagnostic(_ status: JSONValue, type: String = "provider_stream_failure") -> JSONValue {
        .object(["type": .string(type), "details": .object(["status": status])])
    }

    static func assistant(_ status: JSONValue, reason: String = "error") -> JSONValue {
        .object(["role": .string("assistant"), "stopReason": .string(reason),
                 "errorMessage": .string("Fake provider HTTP 429/502 text."), "diagnostics": .array([diagnostic(status)])])
    }

    static func changed(_ raw: JSONValue?, _ key: String, _ value: JSONValue?) -> JSONValue {
        var copy = raw?.objectValue ?? [:]
        copy[key] = value
        return .object(copy)
    }

    static func replacing(_ frame: DaemonEventFrame, _ key: String, _ value: JSONValue?) -> DaemonEventFrame {
        DaemonEventFrame(type: frame.type, value: changed(frame.value, key, value))
    }

    static func frame(_ type: String, at sequence: Int64, _ fields: [String: JSONValue] = [:],
                      generation: String = generation) -> DaemonEventFrame {
        DaemonEventFrame(type: "session_event", value: .object([
            "type": .string("session_event"), "activeSessionId": .string(live),
            "meta": .object(["activeSessionId": .string(live), "sequence": .int(sequence), "cursor": .object([
                "generation": .string(generation), "sequence": .int(sequence)
            ])]), "event": changed(.object(fields), "type", .string(type))
        ]))
    }

    @discardableResult mutating func send(_ type: String, _ fields: [String: JSONValue] = [:],
                                          admittedEcho: Bool = false) -> DaemonEventFrame {
        sequence += 1
        let frame = Self.frame(type, at: sequence, fields)
        episode.observe(frame, admittedEcho: admittedEcho)
        return frame
    }

    mutating func start() {
        send("agent_start")
        send("turn_start")
    }

    @discardableResult mutating func end(_ assistant: JSONValue) -> DaemonEventFrame {
        send("turn_end", ["message": assistant, "toolResults": .array([])])
        return send("agent_end", ["messages": .array([assistant])])
    }

    @discardableResult mutating func retryEnd(_ attempt: Int64, success: Bool = false,
                                              error: String = "Fake final error.") -> DaemonEventFrame {
        send("auto_retry_end", ["attempt": .int(attempt), "success": .bool(success), "finalError": .string(error)])
    }
}
