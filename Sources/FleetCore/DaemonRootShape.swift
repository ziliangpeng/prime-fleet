import Foundation

/// The shared root shape for root proofs (#536): `rlmDepth` 0, `runtimeKind`
/// absent or `top-level`, and none of the child markers (`rlmChildId`,
/// `parentActiveSessionId`, `parentSessionId`). A `parentSessionPath` alone
/// does not disqualify a root — the daemon records it on roots created by
/// another session (`rlm.create_session`) — and is not inspected here;
/// callers that parse the path field reject blank or padded values as
/// malformed rows.
enum DaemonRootShape {
    static func isRoot(_ row: JSONValue) -> Bool {
        let kind = row["runtimeKind"]
        return row["rlmDepth"] == .int(0)
            && (kind == nil || kind == .null || kind == .string("top-level"))
            && ["rlmChildId", "parentActiveSessionId", "parentSessionId"].allSatisfy {
                row[$0] == nil || row[$0] == .null
            }
    }
}
