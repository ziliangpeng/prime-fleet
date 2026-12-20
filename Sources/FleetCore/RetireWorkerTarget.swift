import Foundation

/// Retire uses wire identity, never the sidebar's display fallbacks.
enum RetireWorkerTarget: Equatable {
    case live(String)
    case offline
    case unverified

    static func resolve(sessionId: String, rows: [JSONValue]) -> Self {
        // Check both selector namespaces. A row with malformed or missing IDs
        // cannot be ruled out as a collision.
        var identities: [(row: JSONValue, durable: String?, active: String?)] = []
        for row in rows {
            let durable = exactID(row["sessionId"])
            let active = exactID(row["activeSessionId"])
            guard durable != nil || active != nil,
                  durable != nil || isAbsent(row["sessionId"]),
                  active != nil || isAbsent(row["activeSessionId"])
            else { return .unverified }
            identities.append((row, durable, active))
        }
        let matches = identities.filter { $0.durable == sessionId || $0.active == sessionId }
        guard !matches.isEmpty,
              matches.allSatisfy({ $0.durable == sessionId && isRoot($0.row) })
        else { return .unverified }

        let live = matches.filter { $0.row["workerState"] != nil }
        if live.isEmpty { return matches.count == 1 ? .offline : .unverified }
        guard live.count == 1, let match = live.first, let liveID = match.active,
              match.row["lifecycle"] == .string("live"),
              (match.row["workerState"] == .string("ready") || match.row["workerState"] == .string("running")),
              identities.filter({ $0.active == liveID || $0.durable == liveID }).count == 1
        else { return .unverified }
        return .live(liveID)
    }

    private static func isRoot(_ row: JSONValue) -> Bool {
        let kind = row["runtimeKind"]
        return row["rlmDepth"] == .int(0) && (isAbsent(kind) || kind == .string("top-level"))
            && ["parentSessionPath", "parentActiveSessionId", "parentSessionId", "rlmChildId"]
                .allSatisfy { isAbsent(row[$0]) }
    }

    private static func isAbsent(_ value: JSONValue?) -> Bool { value == nil || value == .null }

    private static func exactID(_ value: JSONValue?) -> String? {
        guard let id = value?.stringValue, !id.isEmpty,
              id == id.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return id
    }
}
