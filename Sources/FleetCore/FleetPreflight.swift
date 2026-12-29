import Foundation

/// A one-shot, list-side deployment check. No app runtime state is built or changed.
public enum FleetPreflight {
    public struct Report: Equatable, Sendable {
        public let exitCode: Int32
        public let output: String
    }

    public static func run(expectedShapeCount: Int) async -> Report {
        let file = FleetFile()
        guard expectedShapeCount >= 0, let fleet = try? file.readRosterRows(), activeIDs(fleet) != nil else {
            return invalidInput
        }
        let list: [JSONValue]?
        do {
            list = try await DaemonSessionLister().listSessionRows().raw
        } catch {
            return Report(exitCode: 3, output: "Inconclusive: could not obtain a fresh daemon list.")
        }
        guard let list else { return invalidInput }
        guard (try? file.readRosterRows()) == fleet else {
            return Report(exitCode: 3, output: "Inconclusive: the roster changed during the sample.")
        }
        return evaluate(fleet: fleet, list: list, expectedShapeCount: expectedShapeCount)
    }

    private enum Check: String, CaseIterable { case rebirth = "Rebirth", retire = "Retire", resume = "Continue" }

    private enum Reason: String, CaseIterable {
        case identity = "missing or ambiguous target identity"
        case child = "child-marked target"
        case archived = "archived target"
        case lineage = "native lineage veto"
        case runtime = "runtime or status veto"
        case saved = "no loaded worker"
        case unproven = "native list-side proof unavailable"
    }

    private struct Tally {
        var shape = 0
        var now = 0
        var shapeRejections: [Reason: Int] = [:]
        var nowRejections: [Reason: Int] = [:]

        mutating func record(shapeRejection: Reason?, nowRejection: Reason?) {
            if let shapeRejection { shapeRejections[shapeRejection, default: 0] += 1 } else { shape += 1 }
            if let nowRejection { nowRejections[nowRejection, default: 0] += 1 } else { now += 1 }
        }

        func reasons(_ rejections: [Reason: Int], label: String) -> [String] {
            Reason.allCases.compactMap { reason in
                rejections[reason].map { "  \(label) rejected: \(reason.rawValue): \($0)" }
            }
        }
    }

    private static let invalidInput = Report(exitCode: 2, output: "Invalid preflight input.")
    private static let selectors = ["sessionId", "activeSessionId", "id"]
    private static let workFlags = ["isSessionActive", "isStreaming", "isRunningTools", "isBashRunning",
                                    "isCompacting", "isQuotaParked", "hasRunningSubagents"]
    private static let idleActions = JSONValue.object(["queuedCount": .int(0), "steering": .array([]), "followUps": .array([])])

    static func evaluate(fleet: [JSONValue], list: [JSONValue], expectedShapeCount: Int) -> Report {
        guard expectedShapeCount >= 0, let ids = activeIDs(fleet), list.allSatisfy({ $0.objectValue != nil }) else {
            return invalidInput
        }
        var totals: [Check: Tally] = [:]
        var rowShape = 0
        for bot in fleet where bot["status"] == .string("active") {
            guard let durable = bot["sessionId"]?.stringValue, let name = bot["name"]?.stringValue else { continue }
            let matches = list.indices.filter { list[$0]["sessionId"] == .string(durable) }
            let routes = Set(matches.compactMap { identifier(list[$0]["activeSessionId"]) }).union([durable])
            let isRecovering = list.contains { row in
                row["lifecycle"] == .string("recovering")
                    && selectors.contains { identifier(row[$0]).map(routes.contains) == true }
            }
            let live = matches.filter { list[$0]["workerState"] != nil }
            // Select a candidate, not a verdict. Native checks see competing rows and saved aliases.
            let index = live.count == 1 ? live.first : (live.isEmpty && matches.count == 1 ? matches.first : nil)
            let original = index.map { list[$0] }
            let saved = original != nil && original?["workerState"] == nil
            let normalized = original.flatMap { target in
                saved ? syntheticSaved(target, durable: durable, name: name, rows: list) : normalizeRuntime(target)
            }
            for check in Check.allCases {
                let now = accepts(check, original, rows: list, fleet: fleet, name: name, durable: durable)
                var shapeRows = check == .rebirth ? list.map { row in
                    if case let .int(depth) = row["rlmDepth"], depth > 0 { return normalizeRuntime(row) }
                    return row
                } : list
                let useOriginal = check == .retire && saved
                let target = useOriginal ? original : normalized
                if let index, let target { shapeRows[index] = target }
                let archived = original?["lifecycle"] == .string("archived")
                let excluded = archived || original?["lifecycle"] == .string("recovering")
                let shape = !excluded && accepts(check, target, rows: shapeRows, fleet: fleet, name: name, durable: durable)
                var scopedRows = shapeRows
                if check == .rebirth, let target, !excluded, !shape {
                    scopedRows = shapeRows.filter { !unrelatedLineage($0, target: target, name: name, durable: durable) }
                }
                let passesRowShape = check == .rebirth && !excluded && (shape || accepts(check, target, rows: scopedRows,
                                                                                         fleet: fleet, name: name, durable: durable))
                if passesRowShape { rowShape += 1 }
                let whyShape: Reason? = if shape { nil }
                    else if archived { .archived }
                    else if excluded || isRecovering { .unproven }
                    else if let original, isChildMarked(original) { .child }
                    else if original == nil { .identity }
                    else if passesRowShape || lineageVeto(check, target, rows: scopedRows, fleet: fleet,
                                                         name: name, durable: durable) { .lineage }
                    else if provenIdentityConflict(check, at: index, rows: shapeRows, fleet: fleet,
                                                   name: name, durable: durable) { .identity }
                    else { .unproven }
                let whyNow: Reason? = if now { nil }
                    else if let whyShape { whyShape }
                    else if saved { .saved }
                    else { .runtime }
                totals[check, default: Tally()].record(shapeRejection: whyShape, nowRejection: whyNow)
            }
        }

        let unknown = totals.values.contains { $0.shapeRejections[.unproven] != nil }
        let mismatch = Check.allCases.contains { totals[$0, default: Tally()].shape != expectedShapeCount }
        let code: Int32 = unknown ? 3 : (mismatch ? 1 : 0)
        var lines = ["Active roster rows: \(ids.count)", "Expected shape count: \(expectedShapeCount)"]
        for check in Check.allCases {
            let tally = totals[check, default: Tally()]
            lines.append("\(check.rawValue) contextual shape: \(tally.shape); list-side now: \(tally.now)")
            if check == .rebirth { lines.append("  Rebirth row shape (diagnostic only): \(rowShape)") }
            lines += tally.reasons(tally.shapeRejections, label: "shape")
            lines += tally.reasons(tally.nowRejections, label: "now")
        }
        lines.append(unknown ? "Inconclusive." : (mismatch ? "Shape count mismatch." : "Shape counts match."))
        return Report(exitCode: code, output: lines.joined(separator: "\n"))
    }

    private static func activeIDs(_ fleet: [JSONValue]) -> Set<String>? {
        RebirthEvidence(fleetRows: fleet, daemonRows: []).activeDurableIDs
    }

    private static func accepts(_ check: Check, _ target: JSONValue?, rows: [JSONValue], fleet: [JSONValue],
                                name: String, durable: String) -> Bool {
        if check == .retire { return RetireWorkerTarget.resolve(sessionId: durable, rows: rows) != .unverified }
        guard let target, let live = identifier(target["activeSessionId"]) else { return false }
        if check == .rebirth {
            return RebirthEvidence(fleetRows: fleet, daemonRows: rows)
                .idleRoot(name: name, sessionId: durable, activeSessionId: live) != nil
        }
        // Supply only the container needed to exercise the list-side proof. This
        // synthetic cursor and snapshot are not an attachment or failure episode.
        let generation = "fleet-preflight"
        var snapshot = DaemonSnapshot(activeSessionId: live, sessionFile: nil, snapshot: .object([
            "activeSessionId": .string(live), "summary": target,
            "state": .object(["activeSessionId": .string(live), "sessionId": .string(durable)]),
            "lastEventCursor": .object(["generation": .string(generation), "sequence": .int(0)]),
            "lastEventSequence": .int(0),
        ]), messages: [], lastEventSequence: 0, lastEventGeneration: generation, chunkCount: 0)
        snapshot.hasVerifiedAttachIdentity = true
        return ContinueRoot(snapshot: snapshot, durableID: durable, liveID: live)?.idleRow(in: rows, scope: .roster) != nil
    }

    private static func normalizeRuntime(_ row: JSONValue) -> JSONValue {
        guard var fields = row.objectValue else { return row }
        if fields["workerState"] == .string("running") { fields["workerState"] = .string("ready") }
        if fields["activity"] == .string("working") { fields["activity"] = .string("idle") }
        for key in workFlags where fields[key] == .bool(true) { fields[key] = .bool(false) }
        if case let .int(count) = fields["unfinishedActionCount"], count > 0 { fields["unfinishedActionCount"] = .int(0) }
        if let actions = fields["sessionActions"], var lanes = actions.objectValue,
           RebirthEvidence.knownQueuedActions(actions) != nil,
           actions["active"] == nil || isKnownActiveTurn(actions["active"]),
           actions["rlmChildStatus"] == nil, actions["injectedPrompts"] == nil {
            for key in ["queuedCount", "steering", "followUps"] { lanes[key] = idleActions[key] }
            lanes.removeValue(forKey: "active")
            fields["sessionActions"] = .object(lanes)
        }
        if ["failed", "queued", "recovering"].contains(fields["statusLabel"]?.stringValue ?? "") {
            fields.removeValue(forKey: "statusLabel")
        }
        if ["running", "completed", "cancelled", "error"].contains(fields["taskState"]?.stringValue ?? "") {
            fields.removeValue(forKey: "taskState")
        }
        return .object(fields)
    }

    // The daemon worker emits these phases for a visible turn and supplies a string label.
    private static func isKnownActiveTurn(_ action: JSONValue?) -> Bool {
        guard let fields = action?.objectValue, fields.count == 3 else { return false }
        return fields["kind"] == .string("turn") && fields["label"]?.stringValue != nil
            && ["preparing", "committing", "running"].contains(fields["phase"]?.stringValue ?? "")
    }

    private static func syntheticSaved(_ row: JSONValue, durable: String, name: String, rows: [JSONValue]) -> JSONValue? {
        guard var fields = row.objectValue, fields["sessionName"] == .string(name), identifier(fields["sessionFile"]) != nil,
              [.string("live"), .string("draft")].contains(fields["lifecycle"]), absent(fields["workerInstanceId"]),
              ["activeSessionId", "id"].allSatisfy({ absent(fields[$0]) || fields[$0] == .string(durable) }) else { return nil }
        let used = Set(rows.compactMap { identifier($0["workerInstanceId"]) })
        var suffix = 0
        while used.contains("fleet-preflight-worker-\(suffix)") { suffix += 1 }
        fields["activeSessionId"] = .string(durable)
        fields["id"] = .string(durable)
        fields["workerInstanceId"] = .string("fleet-preflight-worker-\(suffix)")
        fields["lifecycle"] = .string("live")
        fields["workerState"] = .string("ready")
        fields["activity"] = .string("idle")
        fields["unfinishedActionCount"] = .int(0)
        fields["sessionActions"] = idleActions
        for key in workFlags { fields[key] = .bool(false) }
        for key in ["statusLabel", "taskState", "streamingMessage"] { fields.removeValue(forKey: key) }
        return .object(fields)
    }

    // Only remove a clearly unrelated lineage root from the diagnostic scope.
    // Strip its path in a private proof input to recognize its other markers on
    // either build; never drop a possible child, name match, or selector collision.
    private static func unrelatedLineage(_ row: JSONValue, target: JSONValue, name: String, durable: String) -> Bool {
        let ids = Set(selectors.compactMap { identifier(target[$0]) }).union([durable])
        guard let unparented = withoutLineage(row), let rowID = identifier(row["sessionId"]),
              selectors.allSatisfy({ key in absent(row[key]) || identifier(row[key]).map { !ids.contains($0) } == true }),
              absent(row["sessionName"]) || identifier(row["sessionName"]).map({ $0 != name }) == true,
              identifier(row["sessionFile"]) != nil, row["sessionFile"] != target["sessionFile"],
              row["workerState"] == nil || identifier(row["activeSessionId"]) != nil
        else { return false }
        return RetireWorkerTarget.resolve(sessionId: rowID, rows: [unparented]) != .unverified
    }

    private static func lineageVeto(_ check: Check, _ target: JSONValue?, rows: [JSONValue], fleet: [JSONValue],
                                    name: String, durable: String) -> Bool {
        guard let target, let replacement = withoutLineage(target),
              let index = rows.firstIndex(of: target) else { return false }
        let retry = rows.enumerated().map { offset, row in
            if offset == index { return replacement }
            // A distinct, recognizable saved alias is part of the same proof.
            // Leave it listed so the native check can still reject ambiguity.
            guard let live = identifier(target["activeSessionId"]), live != durable,
                  row["sessionId"] == .string(durable), row["activeSessionId"] == .string(durable),
                  row["id"] == nil || row["id"] == .string(durable), row["workerState"] == nil,
                  row["workerInstanceId"] == nil, identifier(row["sessionFile"]) != nil,
                  [.string("live"), .string("draft"), .string("archived")].contains(row["lifecycle"])
            else { return row }
            return withoutLineage(row) ?? row
        }
        return accepts(check, replacement, rows: retry, fleet: fleet, name: name, durable: durable)
    }

    private static func withoutLineage(_ row: JSONValue) -> JSONValue? {
        guard row["rlmDepth"] == .int(0), identifier(row["parentSessionPath"]) != nil,
              var fields = row.objectValue else { return nil }
        fields.removeValue(forKey: "parentSessionPath")
        return .object(fields)
    }

    private static func isChildMarked(_ row: JSONValue) -> Bool {
        if case let .int(depth) = row["rlmDepth"], depth > 0 { return true }
        return row["runtimeKind"] == .string("subagent") || ["rlmChildId", "parentActiveSessionId", "parentSessionId"]
            .contains { identifier(row[$0]) != nil }
    }

    private static func provenIdentityConflict(_ check: Check, at index: Int?, rows: [JSONValue],
                                               fleet: [JSONValue], name: String, durable: String) -> Bool {
        guard let index else { return false }
        let target = rows[index]
        let live = identifier(target["activeSessionId"])
        let routes = Set([live, durable].compactMap { $0 })
        let axes = check == .resume ? selectors : ["sessionId", "activeSessionId"]
        let retry = rows.enumerated().compactMap { offset, row -> JSONValue? in
            guard offset != index else { return row }
            let collision = axes.contains { key in
                let selector = check == .retire ? identifier(row[key])
                    : row[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                return selector.map(routes.contains) == true
            }
            return collision ? nil : row
        }
        if retry.count != rows.count, accepts(check, target, rows: retry, fleet: fleet, name: name, durable: durable) {
            return true
        }
        // Only Continue checks the target's secondary id against the live route.
        guard check == .resume, let live, let id = identifier(target["id"]), id != live,
              var fields = target.objectValue else { return false }
        fields["id"] = .string(live)
        var corrected = rows
        corrected[index] = .object(fields)
        return accepts(check, corrected[index], rows: corrected, fleet: fleet, name: name, durable: durable)
    }

    private static func absent(_ value: JSONValue?) -> Bool { value == nil || value == .null }

    private static func identifier(_ value: JSONValue?) -> String? {
        guard let text = value?.stringValue, !text.isEmpty,
              text == text.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return text
    }
}
