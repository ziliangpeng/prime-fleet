/// The FleetOS roster file `<agent dir>/fleet/fleet.json` (architecture.md A2, A4).
import Foundation

/// One `bots` entry of `fleet.json`. Fields beyond identity and status are
/// ignored; the file is owned by the fleet layer, not by Prime Fleet.
public struct FleetEntry: Equatable, Sendable {
    public let name: String
    public let sessionId: String
    public let status: String
    public let previousNames: [String]
    public let previousSessionIds: [String]
    /// The `retired` timestamp the fleet layer writes when a bot is retired;
    /// `nil` while the bot is active (issue #99).
    public let retiredAt: Date?

    public init(
        name: String,
        sessionId: String,
        status: String,
        previousNames: [String] = [],
        previousSessionIds: [String] = [],
        retiredAt: Date? = nil
    ) {
        self.name = name
        self.sessionId = sessionId
        self.status = status
        self.previousNames = previousNames
        self.previousSessionIds = previousSessionIds
        self.retiredAt = retiredAt
    }

    /// P2: only `active` entries are shown.
    public var isActive: Bool { status == "active" }

    /// Retired entries feed the sidebar's Retired footer (issue #99).
    public var isRetired: Bool { status == "retired" }
}

public enum FleetFileError: Error, CustomStringConvertible, Sendable {
    /// The file exists but is not the expected JSON shape.
    case unreadable(String)

    public var description: String {
        switch self {
        case let .unreadable(reason):
            return "fleet.json is unreadable: \(reason)"
        }
    }
}

/// Reads `fleet.json`. The file is re-read on every roster refresh (P2);
/// this loader is therefore cheap and stateless.
public struct FleetFile: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// Default location: `<agent dir>/fleet/fleet.json`.
    public init(agentDirectory: URL = AgentPaths.agentDirectory()) {
        self.init(
            url: agentDirectory
                .appendingPathComponent("fleet", isDirectory: true)
                .appendingPathComponent("fleet.json")
        )
    }

    /// The parsed entries, in file order. A missing file is an empty fleet
    /// (no bots configured); a file that exists but cannot be read or parsed
    /// throws `FleetFileError.unreadable` so the caller can keep its last
    /// good roster instead of silently showing an empty fleet (A4).
    public func load() throws -> [FleetEntry] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let data = try? Data(contentsOf: url) else {
            throw FleetFileError.unreadable("cannot read the file (permissions?)")
        }
        let value: JSONValue
        do {
            value = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw FleetFileError.unreadable("not valid JSON")
        }
        guard let bots = value["bots"]?.arrayValue else {
            throw FleetFileError.unreadable("no \"bots\" array")
        }
        return bots.compactMap { bot in
            guard let name = bot["name"]?.stringValue, !name.isEmpty,
                let sessionId = bot["sessionId"]?.stringValue, !sessionId.isEmpty
            else { return nil }
            return FleetEntry(
                name: name,
                sessionId: sessionId,
                status: bot["status"]?.stringValue ?? "",
                previousNames: bot["previousNames"]?.arrayValue?.compactMap { $0.stringValue } ?? [],
                previousSessionIds: bot["previousSessionIds"]?.arrayValue?.compactMap { $0.stringValue } ?? [],
                retiredAt: bot["retired"]?.stringValue.flatMap(RosterDates.parse)
            )
        }
    }
}
