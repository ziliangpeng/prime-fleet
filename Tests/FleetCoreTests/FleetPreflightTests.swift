import Testing
@testable import FleetCore

@Suite struct FleetPreflightTests {
    @Test func currentShapeAcceptsOrdinaryLineageAndVerifiedSavedRoots() {
        let creator = live("fake-creator")
        let lineage = live("fake-lineage", ["parentSessionPath": creator["sessionFile"]])
        let saved = live("fake-saved", ["activeSessionId": nil, "id": .string("fake-saved"),
                                      "workerState": nil, "workerInstanceId": nil,
                                      "unfinishedActionCount": nil, "sessionActions": nil, "lifecycle": .string("draft")])
        let fleet = [bot("fake-creator"), bot("fake-lineage"), bot("fake-saved")]
        let report = evaluate(fleet, [creator, lineage, saved], expected: 3)
        #expect(report.exitCode == 0)
        #expect(report.output.contains("Rebirth contextual shape: 3; list-side now: 2"))
        #expect(report.output.contains("Retire contextual shape: 3; list-side now: 3"))
        #expect(report.output.contains("Continue contextual shape: 3; list-side now: 2"))
        #expect(report.output.contains("Rebirth row shape (diagnostic only): 3"))
        #expect(evaluate(fleet, [creator, lineage, saved], expected: 2).exitCode == 1)
    }

    @Test func currentShapeAcceptsLiveLineageWithItsSavedAlias() {
        let id = "fake-lineage"
        let target = live(id, ["parentSessionPath": .string("/tmp/fake-creator.jsonl")])
        let alias = live(id, ["parentSessionPath": target["parentSessionPath"], "activeSessionId": .string(id),
                              "id": .string(id), "workerState": nil, "workerInstanceId": nil])
        let report = evaluate([bot(id)], [target, alias], expected: 1)
        #expect(report.exitCode == 0)
        #expect(report.output.contains("Rebirth contextual shape: 1; list-side now: 1"))
        #expect(report.output.contains("Retire contextual shape: 1; list-side now: 1"))
        #expect(report.output.contains("Continue contextual shape: 1; list-side now: 1"))
    }

    @Test func nullLiveSelectorDoesNotExplainASavedNameMismatch() {
        let id = "fake-saved"
        let row = live(id, ["sessionName": .string("fake-other-name"), "activeSessionId": .null, "id": .string(id),
                            "workerState": nil, "workerInstanceId": nil])
        let report = evaluate([bot(id)], [row], expected: 0)
        #expect(report.exitCode == 3)
        #expect(report.output.contains("shape rejected: native list-side proof unavailable"))
        #expect(!report.output.contains("missing or ambiguous target identity"))
    }

    @Test func shapeUsesAnIndependentCounterfactualWithoutChangingNow() {
        let a = live("fake-a", ["activity": .string("working"), "isBashRunning": .bool(true)])
        let actions: JSONValue = .object(["queuedCount": .int(0), "steering": .array([]), "followUps": .array([]),
                                         "active": .object(["kind": .string("turn"), "phase": .string("running"),
                                                            "label": .string("Fake turn")])])
        let b = live("fake-b", ["workerState": .string("running"), "isQuotaParked": .bool(true), "sessionActions": actions])
        let child = live("fake-child", ["rlmDepth": .int(1), "runtimeKind": .string("subagent"),
            "parentSessionPath": a["sessionFile"], "rlmChildId": .string("fake-child"), "isStreaming": .bool(true)])
        let rows = [a, b, child]
        let report = evaluate([bot("fake-a"), bot("fake-b")], rows, expected: 2)
        #expect(report.exitCode == 0)
        #expect(report.output.contains("Rebirth contextual shape: 2; list-side now: 0"))
        #expect(report.output.contains("Continue contextual shape: 2; list-side now: 0"))
        let justDescendantBusy = evaluate([bot("fake-a")], [live("fake-a"), b, child], expected: 1)
        #expect(justDescendantBusy.exitCode == 0)
        #expect(justDescendantBusy.output.contains("Rebirth contextual shape: 1; list-side now: 0"))
        #expect(justDescendantBusy.output.contains("Continue contextual shape: 1; list-side now: 1"))
    }

    @Test func liveRowsDoNotGainMissingOrMalformedReadinessEvidence() {
        let id = "fake-a"
        for changes: [String: JSONValue?] in [
            ["isBashRunning": .string("true")], ["isStreaming": nil],
            ["unfinishedActionCount": .int(-1)], ["workerState": .string("unknown")],
            ["sessionActions": .object(["queuedCount": .int(0), "steering": .array([.bool(true)]), "followUps": .array([])])],
            ["statusLabel": .string("fake-unknown-status")], ["taskState": .bool(false)],
            ["sessionActions": .object(["queuedCount": .int(0), "steering": .array([]), "followUps": .array([]),
                                        "active": .object(["kind": .string("fake-kind"), "phase": .string("fake-phase"),
                                                           "label": .string("Fake turn")])])],
            ["streamingMessage": .object(["role": .string("assistant"), "content": .array([.bool(true)])])],
        ] {
            let report = evaluate([bot(id)], [live(id, changes)], expected: 1)
            #expect(report.exitCode == 3)
            #expect(report.output.contains("shape rejected: native list-side proof unavailable"))
        }
    }

    @Test func collidingSelectorsAndActualChildrenAreNotRepairedOrOmitted() {
        let id = "fake-a"
        let root = live(id)
        let duplicate = live("fake-b", ["activeSessionId": root["activeSessionId"], "id": root["id"],
                                       "parentSessionPath": root["sessionFile"]])
        let ambiguous = evaluate([bot(id)], [root, duplicate], expected: 1)
        #expect(ambiguous.exitCode == 1)
        #expect(ambiguous.output.contains("Rebirth row shape (diagnostic only): 0"))
        #expect(ambiguous.output.contains("shape rejected: missing or ambiguous target identity"))
        let marked = live(id, ["rlmChildId": .string("fake-child"), "parentSessionPath": .string("/tmp/fake-parent.jsonl")])
        let childMarked = evaluate([bot(id)], [marked], expected: 1)
        #expect(childMarked.exitCode == 1)
        #expect(childMarked.output.contains("shape rejected: child-marked target"))
        let malformedChild = live("fake-child", ["rlmDepth": .int(1), "parentSessionPath": root["sessionFile"],
                                                 "sessionFile": nil, "activity": .string("working")])
        let unresolved = evaluate([bot(id)], [root, malformedChild], expected: 1)
        #expect(unresolved.exitCode == 3)
        #expect(unresolved.output.contains("Rebirth row shape (diagnostic only): 0"))
    }

    @Test func idOnlyCollisionDoesNotExplainMalformedWorker() {
        let id = "fake-a"
        let target = live(id, ["workerState": .bool(false)])
        let other = live("fake-b", ["id": target["activeSessionId"]])
        let report = evaluate([bot(id)], [target, other], expected: 0)
        #expect(report.exitCode == 3)
        #expect(!report.output.contains("missing or ambiguous target identity"))
    }

    @Test func recoveringPlaceholdersAreNotSavedOrDefinitivelyMissing() {
        let id = "fake-recovery"
        let placeholder = JSONValue.object(["id": .string(id), "sessionId": .string(""), "lifecycle": .string("recovering")])
        #expect(evaluate([bot(id)], [placeholder], expected: 0).exitCode == 3)

        let root = live(id)
        let livePlaceholder = JSONValue.object([
            "id": .string("live-fake-recovery"), "sessionId": .string(""), "lifecycle": .string("recovering"),
        ])
        let report = evaluate([bot(id)], [root, livePlaceholder], expected: 0)
        #expect(report.exitCode == 3)
        #expect(!report.output.contains("missing or ambiguous target identity"))
    }

    @Test func dataAndDiagnosticsStaySeparate() {
        let id = "fake-private-id"
        let name = "fake-private-name"
        let path = "/tmp/fake-private-path.jsonl"
        let raw = "fake-private-daemon-note"
        let row = live(id, ["sessionName": .string(name), "sessionFile": .string(path), "statusLabel": .string(raw)])
        let fleet = [bot(id, name: name)]
        let accepted = evaluate(fleet, [live(id, ["sessionName": .string(name), "sessionFile": .string(path)])], expected: 1)
        let rejected = evaluate(fleet, [row], expected: 1)
        #expect(accepted.exitCode == 0)
        #expect(rejected.exitCode == 3)
        for report in [accepted, rejected, evaluate(fleet + fleet, [row], expected: 1)] {
            for value in [id, name, path, raw] { #expect(!report.output.contains(value)) }
        }
        #expect(evaluate(fleet + fleet, [row], expected: 1).exitCode == 2)
        #expect(evaluate([], [.null], expected: 0).exitCode == 2)
        #expect(evaluate([], [], expected: 0).exitCode == 0)
        #expect(evaluate([], [], expected: -1).exitCode == 2)
    }

    private func evaluate(_ fleet: [JSONValue], _ rows: [JSONValue], expected: Int) -> FleetPreflight.Report {
        FleetPreflight.evaluate(fleet: fleet, list: rows, expectedShapeCount: expected)
    }

    private func bot(_ id: String, name: String? = nil) -> JSONValue {
        .object(["name": .string(name ?? id), "sessionId": .string(id), "status": .string("active")])
    }

    private func live(_ id: String, _ changes: [String: JSONValue?] = [:]) -> JSONValue {
        var row: [String: JSONValue] = [
            "sessionId": .string(id), "activeSessionId": .string("live-\(id)"), "id": .string("live-\(id)"),
            "sessionFile": .string("/tmp/\(id).jsonl"), "sessionName": .string(id), "rlmDepth": .int(0),
            "runtimeKind": .string("top-level"), "lifecycle": .string("live"), "workerInstanceId": .string("worker-\(id)"),
            "workerState": .string("ready"), "activity": .string("idle"), "unfinishedActionCount": .int(0),
            "sessionActions": .object(["queuedCount": .int(0), "steering": .array([]), "followUps": .array([])]),
        ]
        for key in ["isSessionActive", "isStreaming", "isRunningTools", "isBashRunning", "isCompacting", "isQuotaParked",
                    "hasRunningSubagents"] { row[key] = .bool(false) }
        for (key, value) in changes { row[key] = value }
        return .object(row)
    }
}
