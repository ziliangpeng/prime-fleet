import Foundation
import Testing
@testable import FleetCore

@Suite struct RebirthEvidenceTests {
    @Test func stoppedWorkerProofRejectsConflictingOrMalformedCandidates() {
        let successor = wireRoot(["workerInstanceId": .string("fake-instance-2")])
        let saved = wireRoot(["workerState": nil, "activeSessionId": .string("fake-saved")])
        let invalid: [[JSONValue]] = [
            [successor, wireRoot(["activeSessionId": .string("other-live")])],
            [successor, child("fake-child", depth: 1, parent: wireRootFile,
                              ["workerState": nil, "sessionId": .string(wireDurableID)])],
            [successor, wireRoot(["workerState": nil])],
            [saved, wireRoot(["workerState": nil, "activeSessionId": .string("other-saved")])],
            [wireRoot(["workerInstanceId": .string("fake-instance-2"), "workerState": .string("unknown")])],
            [wireRoot(["workerInstanceId": .string("fake-instance-2"), "rlmDepth": nil])],
        ]
        for rows in invalid {
            #expect(!evidence(rows).provesWorkerStopped(durableID: wireDurableID, liveID: wireLiveID,
                                                       instanceID: "fake-instance-1"))
        }
        #expect(evidence([successor, saved]).provesWorkerStopped(durableID: wireDurableID, liveID: wireLiveID,
                                                                instanceID: "fake-instance-1"))
    }

    @Test func exactIdleWorkerAndSeparateSavedAlias() {
        let saved = wireRoot(["activeSessionId": .string("fake-saved"), "workerState": nil])
        let proof = evidence([saved, wireRoot()])
        #expect(proof.activeDurableIDs == [wireDurableID])
        #expect(idleRoot(proof)?.activeSessionId == wireLiveID)
        #expect(proof.idleRoot(name: "bot-other", sessionId: wireDurableID, activeSessionId: wireLiveID) == nil)
        #expect(proof.idleRoot(name: wireBotName, sessionId: wireLiveID, activeSessionId: wireDurableID) == nil)
    }

    @Test func malformedOrConflictingFleetRowsNeverProveIdentityOrGuardRemoval() {
        let broken: [JSONValue] = [
            .object(["name": .string(wireBotName), "status": .string("active")]),
            .object(["name": .bool(false), "sessionId": .string(wireDurableID), "status": .string("active")]),
            .object(["name": .string("bot-other"), "sessionId": .string(wireDurableID), "status": .string("active")]),
            .object(["name": .string(wireBotName), "sessionId": .string("fake-other"), "status": .string("active")]),
            .object(["name": .string(wireBotName), "sessionId": .string(wireDurableID), "status": .string("retired")]),
            .null,
        ]
        for row in broken {
            let proof = RebirthEvidence(fleetRows: [wireFleetRow, row], daemonRows: [wireRoot()])
            #expect(proof.activeDurableIDs == nil)
            #expect(idleRoot(proof) == nil)
        }
        #expect(RebirthEvidence(fleetRows: [], daemonRows: [wireRoot()]).activeDurableIDs == [])
    }

    @Test func projectedDefaultsAndAmbiguousListRowsAreNotProof() {
        let invalid: [[String: JSONValue?]] = [
            ["activeSessionId": nil], ["sessionId": nil], ["rlmDepth": nil], ["rlmDepth": .string("0")],
            ["activeSessionId": .string(" ")], ["sessionId": .string("")], ["workerState": .bool(true)],
            ["workerState": nil], ["workerState": .null], ["lifecycle": .string("draft")],
            ["parentSessionPath": .string("/tmp/fake-parent.jsonl")], ["rlmChildId": .string("fake-child")],
            ["runtimeKind": .string("subagent")], ["runtimeKind": .string("unknown")], ["sessionFile": nil],
            ["workerState": .string("starting")], ["workerState": .string("unknown")],
            ["statusLabel": .string("queued")], ["taskState": .string("running")],
        ]
        for change in invalid { #expect(idleRoot(evidence([wireRoot(change)])) == nil) }
        let conflicts: [JSONValue] = [
            wireRoot(),
            wireRoot(["activeSessionId": .string("fake-other-live")]),
            wireRoot(["sessionId": .string("fake-other-durable")]),
            wireRoot(["activeSessionId": .string(wireDurableID), "sessionId": .string("fake-other-durable")]),
            child("fake-child", depth: 1, parent: wireRootFile, ["sessionId": .string(wireDurableID)]),
            child("fake-child", depth: 1, parent: wireRootFile, ["workerState": nil, "sessionId": .string(wireDurableID)]),
            wireRoot(["workerState": nil]), // same live ID, not a distinct saved alias
            .object(["workerState": .string("ready")]),
            .null,
        ]
        for row in conflicts { #expect(idleRoot(evidence([wireRoot(), row])) == nil) }
        let permissive = wireRoot(["rlmDepth": nil, "activeSessionId": nil])
        #expect(DaemonSessionInfo(value: permissive)?.activeSessionId == wireDurableID)
        #expect(DaemonSessionInfo(value: permissive)?.rlmDepth == 0)
    }

    @Test func candidateChosenByExactIDsMustCarryTheCapturedFleetName() {
        // Exact live and durable IDs, but the worker was renamed before the
        // roster published the captured name: the candidate is vetoed.
        #expect(idleRoot(evidence([wireRoot(["sessionName": .string("bot-renamed")])])) == nil)
        // The present name must be canonical and exact: missing, null, blank,
        // or padded all fail the strict match.
        for sessionName: JSONValue? in [nil, .null, .string(""), .string(" "),
                                         .string(" \(wireBotName)"), .string("\(wireBotName) ")] {
            #expect(idleRoot(evidence([wireRoot(["sessionName": sessionName])])) == nil)
        }
        // The exact captured name on the ID-matching candidate still proves.
        #expect(idleRoot(evidence([wireRoot()])) != nil)
        // A saved alias sharing the durable ID is not the candidate; its name
        // is never checked, so a differently named alias does not veto.
        let alias = wireRoot([
            "activeSessionId": .string("fake-saved-alias"), "workerState": nil,
            "sessionName": .string("bot-renamed"),
        ])
        #expect(idleRoot(evidence([alias, wireRoot()])) != nil)
    }

    @Test func unrelatedLoadedDraftAndDistinguishableMalformedRowsDoNotVetoRoot() {
        let draft = wireRoot([
            "activeSessionId": .string("fake-draft-live"), "sessionId": .string("fake-draft-saved"),
            "sessionName": nil, "sessionFile": .string("/tmp/fake-draft.jsonl"), "lifecycle": .string("draft"),
        ])
        #expect(idleRoot(evidence([draft, wireRoot()])) != nil)
        let otherRoot = wireRoot([
            "activeSessionId": .string("fake-other-live"), "sessionId": .string("fake-other-saved"),
            "sessionName": .string("bot-other"), "workerState": .bool(false),
        ])
        let unrelatedChild = child("fake-child", depth: 1, parent: "/tmp/fake-other-root.jsonl", [
            "sessionName": .string("fake-child"), "sessionFile": nil,
        ])
        #expect(idleRoot(evidence([otherRoot, unrelatedChild, wireRoot()])) != nil)
    }

    @Test func malformedRowsThatMayIdentifyTheRootOrHideDescendantWorkVetoRoot() {
        let conflicts: [JSONValue] = [
            wireRoot([
                "activeSessionId": .string("fake-other-live"), "sessionId": .string("fake-other-saved"),
                "workerState": .bool(false),
            ]), // same name, malformed, with nonmatching IDs
            .object(["sessionName": .string(wireBotName)]), // same name, no IDs
            wireRoot([
                "activeSessionId": .string(" \(wireLiveID) "), "sessionId": .string("fake-other-saved"),
                "sessionName": .string("bot-other"),
            ]),
            child("fake-child", depth: 1, parent: wireRootFile, ["sessionFile": nil]),
            child("fake-child", depth: 1, parent: wireRootFile, ["parentSessionPath": nil]),
        ]
        for row in conflicts { #expect(idleRoot(evidence([wireRoot(), row])) == nil) }
    }

    @Test func workAndUnknownIdleEvidenceFailClosed() {
        let flags = ["isStreaming", "isRunningTools", "isBashRunning", "isCompacting", "isQuotaParked",
                     "hasRunningSubagents"]
        for flag in flags {
            #expect(idleRoot(evidence([wireRoot([flag: .bool(true)])])) == nil)
            #expect(idleRoot(evidence([wireRoot([flag: nil])])) == nil)
            #expect(idleRoot(evidence([wireRoot([flag: .string("false")])])) == nil)
        }
        #expect(idleRoot(evidence([wireRoot(["hasRegisteredCronJob": .bool(true)])])) != nil)
        for activity: JSONValue? in [nil, .string("working"), .string("unknown"), .int(0)] {
            #expect(idleRoot(evidence([wireRoot(["activity": activity])])) == nil)
        }
        let actions: [JSONValue?] = [
            nil, .null, .object([:]),
            .object(["queuedCount": .int(1), "steering": .array([]), "followUps": .array([])]),
            .object(["queuedCount": .int(-1), "steering": .array([]), "followUps": .array([])]),
            .object(["queuedCount": .double(1e100), "steering": .array([]), "followUps": .array([])]),
            .object(["queuedCount": .int(0), "steering": .array([.string("fake-steer")]), "followUps": .array([])]),
            .object(["queuedCount": .int(0), "steering": .array([]), "followUps": .array([.string("fake-follow-up")])]),
            .object(["queuedCount": .int(0), "steering": .object([:]), "followUps": .array([])]),
            .object(["queuedCount": .int(0), "steering": .array([])]),
        ]
        for value in actions { #expect(idleRoot(evidence([wireRoot(["sessionActions": value])])) == nil) }
    }

    @Test func finalListDescendantsCannotHideWork() {
        let parent = child("fake-child", depth: 1, parent: wireRootFile)
        let grandchild = child("fake-grandchild", depth: 2, parent: "/tmp/fake-child.jsonl")
        #expect(idleRoot(evidence([wireRoot(), parent, grandchild])) != nil)
        let activeGrandchild = child("fake-grandchild", depth: 2, parent: "/tmp/fake-child.jsonl", ["isBashRunning": .bool(true)])
        #expect(idleRoot(evidence([wireRoot(), parent, activeGrandchild])) == nil)
        let offlineParent = child("fake-child", depth: 1, parent: wireRootFile, ["workerState": nil])
        #expect(idleRoot(evidence([wireRoot(), offlineParent, activeGrandchild])) == nil)
        let malformed = child("fake-child", depth: 1, parent: wireRootFile, ["isStreaming": nil])
        #expect(idleRoot(evidence([wireRoot(), malformed])) == nil)
        let unknown = child("fake-child", depth: 1, parent: wireRootFile, ["workerState": .string("starting")])
        #expect(idleRoot(evidence([wireRoot(), unknown])) == nil)
        let skippedDepth = child("fake-child", depth: 2, parent: wireRootFile)
        #expect(idleRoot(evidence([wireRoot(), skippedDepth])) == nil)
        let unrelated = child("fake-child", depth: 1, parent: "/tmp/fake-other-root.jsonl", ["isBashRunning": .bool(true)])
        #expect(idleRoot(evidence([wireRoot(), unrelated])) != nil)
    }

    @Test func liveRefreshRetainsRawProofWithoutChangingOrdinaryProjection() async throws {
        let ambiguousRow: JSONValue = .object(["name": .string(wireBotName), "status": .string("active")])
        let url = try RebirthWireFixture.temporaryRoster(rows: [wireFleetRow, ambiguousRow])
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FleetFile(url: url)
        #expect(try file.load().map(\.name) == [wireBotName])
        let daemon = try RebirthWireFixture(daemonRows: [wireRoot()])
        defer { daemon.stop() }
        let service = RosterService(fleetFile: file, lister: DaemonSessionLister(socketPath: daemon.socketPath))
        let snapshot = await service.refresh()
        #expect(snapshot.failure == nil)
        #expect(snapshot.bots.first?.activeSessionId == wireLiveID)
        let proof = try #require(snapshot.rebirthEvidence)
        #expect(idleRoot(proof) == nil)
        #expect(proof.activeDurableIDs == nil)
        #expect(daemon.commands.compactMap { $0["type"]?.stringValue } == ["list"])
    }
}

private func evidence(_ rows: [JSONValue]) -> RebirthEvidence {
    RebirthEvidence(fleetRows: [wireFleetRow], daemonRows: rows)
}

private func child(_ id: String, depth: Int64, parent: String, _ overrides: [String: JSONValue?] = [:]) -> JSONValue {
    var change: [String: JSONValue?] = [
        "activeSessionId": .string(id), "sessionId": .string("\(id)-durable"),
        "sessionFile": .string("/tmp/\(id).jsonl"), "parentSessionPath": .string(parent),
        "rlmDepth": .int(depth), "rlmChildId": .string("\(id)-within-parent"),
    ]
    for (key, value) in overrides { change.updateValue(value, forKey: key) }
    return wireRoot(change)
}
