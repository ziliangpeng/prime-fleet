/// The FleetOS roster file `<agent dir>/fleet/fleet.json` (requirements/system/roster.md).
import Foundation

public enum BotLabelColor: String, Equatable, Hashable, Sendable, CaseIterable {
    case blue, amber, green, purple, gray, red

    public init(parsing raw: String?) {
        self = raw.flatMap { Self(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
            ?? .gray
    }
}

public struct BotLabel: Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let displayName: String
    public let color: BotLabelColor
    public let description: String?

    public init(id: String, displayName: String, color: BotLabelColor, description: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.color = color
        self.description = description
    }
}

/// One `bots` entry of `fleet.json`, which is owned by the fleet layer.
public struct FleetEntry: Equatable, Sendable {
    public let name: String
    public let sessionId: String
    public let status: String
    public let previousNames: [String]
    public let previousSessionIds: [String]
    /// The `retired` timestamp the fleet layer writes when a bot is retired;
    /// `nil` while the bot is active (issue #99).
    public let retiredAt: Date?
    public let labels: [BotLabel]

    public init(
        name: String,
        sessionId: String,
        status: String,
        previousNames: [String] = [],
        previousSessionIds: [String] = [],
        retiredAt: Date? = nil,
        labels: [BotLabel] = []
    ) {
        self.name = name
        self.sessionId = sessionId
        self.status = status
        self.previousNames = previousNames
        self.previousSessionIds = previousSessionIds
        self.retiredAt = retiredAt
        self.labels = labels
    }

    /// Only `active` entries are shown (requirements/system/roster.md).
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

/// Reads `fleet.json`. The file is re-read on every roster refresh (requirements/system/roster.md);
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
    /// good roster instead of silently showing an empty fleet (requirements/system/roster.md).
    public func load() throws -> [FleetEntry] {
        try readRoster()?.entries ?? []
    }

    /// Preserve raw entries for strict identity checks before sidebar projection.
    /// Missing isn't authoritative; an explicitly empty `bots` array is.
    func readRoster() throws -> (rows: [JSONValue], entries: [FleetEntry])? {
        guard let value = try readValue(), let bots = value["bots"]?.arrayValue else { return nil }
        return (bots, Self.entries(bots, labels: value["labels"]?.objectValue ?? [:]))
    }

    /// The final admission needs the raw entries only, not the sidebar projection.
    func readRosterRows() throws -> [JSONValue]? {
        try readValue()?["bots"]?.arrayValue
    }

    private func readValue() throws -> JSONValue? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw FleetFileError.unreadable("cannot read the file (permissions?)")
        }
        let value: JSONValue
        do {
            value = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw FleetFileError.unreadable("not valid JSON")
        }
        guard value["bots"]?.arrayValue != nil else {
            throw FleetFileError.unreadable("no \"bots\" array")
        }
        return value
    }

    private static func entries(_ bots: [JSONValue], labels labelDefinitions: [String: JSONValue]) -> [FleetEntry] {
        bots.compactMap { bot in
            guard let name = bot["name"]?.stringValue, !name.isEmpty,
                let sessionId = bot["sessionId"]?.stringValue, !sessionId.isEmpty
            else { return nil }
            var seenLabels: Set<String> = []
            let labels: [BotLabel] = (bot["labels"]?.arrayValue ?? []).compactMap { value in
                guard let id = value.stringValue,
                    !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    seenLabels.insert(id).inserted
                else { return nil }
                let definition = labelDefinitions[id]
                let displayName = definition?["displayName"]?.stringValue
                return BotLabel(
                    id: id,
                    displayName: displayName.flatMap { $0.isEmpty ? nil : $0 } ?? id,
                    color: BotLabelColor(parsing: definition?["color"]?.stringValue),
                    description: definition?["description"]?.stringValue
                )
            }
            return FleetEntry(
                name: name,
                sessionId: sessionId,
                status: bot["status"]?.stringValue ?? "",
                previousNames: bot["previousNames"]?.arrayValue?.compactMap { $0.stringValue } ?? [],
                previousSessionIds: bot["previousSessionIds"]?.arrayValue?.compactMap { $0.stringValue } ?? [],
                retiredAt: bot["retired"]?.stringValue.flatMap(RosterDates.parse),
                labels: labels
            )
        }
    }
}
