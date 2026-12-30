/// The staff roster `<agent dir>/fleet/staff.json` and the reporting tree the
/// sidebar's Staff section draws from it (requirements/system/staff-roster.md).
import Foundation

/// One `staff` entry of `staff.json`. Everything else about the bot
/// (session, status, labels) stays in `fleet.json`, joined by `name`.
public struct StaffMember: Equatable, Sendable {
    public let name: String
    public let title: String?
    public let badge: String?
    /// The manager's name; `nil` reports to the owner.
    public let reportsTo: String?

    public init(name: String, title: String? = nil, reportsTo: String? = nil, badge: String? = nil) {
        self.name = name
        self.title = title
        self.reportsTo = reportsTo
        self.badge = badge
    }
}

/// Staff members in file order, which is also the sibling order.
public struct StaffRoster: Equatable, Sendable {
    public let members: [StaffMember]

    public init(members: [StaffMember]) {
        var seen: Set<String> = []
        self.members = members.filter { !$0.name.isEmpty && seen.insert($0.name).inserted }
    }

    /// A roster without reporting lines, in the given order.
    init(flat names: [String]) {
        self.init(members: names.map { StaffMember(name: $0) })
    }

    public static let empty = StaffRoster(members: [])

    public func contains(_ name: String) -> Bool {
        members.contains { $0.name == name }
    }
}

public struct StaffFileError: Error, Equatable, CustomStringConvertible, Sendable {
    public let reason: String
    public var description: String { "staff.json is unreadable: \(reason)" }
}

/// Reads `staff.json`. The app never writes this file.
public struct StaffFile: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// `staff.json` sits next to `fleet.json`.
    public init(nextTo fleetFile: FleetFile) {
        self.init(url: fleetFile.url.deletingLastPathComponent().appendingPathComponent("staff.json"))
    }

    /// `nil` when the file does not exist.
    public func load() throws -> StaffRoster? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw StaffFileError(reason: "cannot read the file (permissions?)")
        }
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw StaffFileError(reason: "not valid JSON")
        }
        guard value["version"]?.intValue == 1 else {
            throw StaffFileError(reason: "missing or unsupported \"version\"")
        }
        guard let staff = value["staff"]?.arrayValue else {
            throw StaffFileError(reason: "no \"staff\" array")
        }
        return StaffRoster(members: staff.compactMap { member in
            guard let name = member["name"]?.stringValue else { return nil }
            return StaffMember(
                name: name,
                title: member["title"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 },
                reportsTo: member["reportsTo"]?.stringValue,
                badge: member["badge"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            )
        })
    }
}

/// One Staff section row, in top-to-bottom order.
public struct StaffTreeRow: Equatable, Sendable {
    public let entry: SidebarEntry
    /// 0 for the top level.
    public let depth: Int
    public let title: String?
    public let badge: String?
    /// The manager this row is drawn under; `nil` at the top level.
    public let managerName: String?
    public let directReportCount: Int

    /// Spoken after the name, and shown in the name's tooltip.
    public var details: [String] {
        var parts: [String] = []
        if let title { parts.append(title) }
        if let managerName { parts.append("Reports to \(managerName)") }
        if directReportCount > 0 {
            parts.append(directReportCount == 1 ? "1 direct report" : "\(directReportCount) direct reports")
        }
        return parts
    }
}

/// Depth-first staff tree. Only members with a Bots row get a row. A member
/// whose manager has no row, or who is on a reporting loop, is top level.
func staffTreeRows(_ roster: StaffRoster, entriesByKey: [String: SidebarEntry]) -> [StaffTreeRow] {
    let members = roster.members.filter { entriesByKey[$0.name]?.kind == .bots }
    let names = Set(members.map(\.name))
    var managers: [String: String] = [:]
    for member in members {
        if let manager = member.reportsTo, names.contains(manager) { managers[member.name] = manager }
    }
    let looped = members.map(\.name).filter { isOnReportingLoop($0, managers: managers) }
    for name in looped { managers[name] = nil }

    let reports = Dictionary(grouping: members.filter { managers[$0.name] != nil }) { managers[$0.name]! }
    var rows: [StaffTreeRow] = []
    func append(_ member: StaffMember, depth: Int) {
        guard let entry = entriesByKey[member.name] else { return }
        let children = reports[member.name] ?? []
        rows.append(StaffTreeRow(
            entry: entry, depth: depth, title: member.title, badge: member.badge,
            managerName: managers[member.name], directReportCount: children.count
        ))
        for child in children { append(child, depth: depth + 1) }
    }
    for member in members where managers[member.name] == nil { append(member, depth: 0) }
    return rows
}

private func isOnReportingLoop(_ name: String, managers: [String: String]) -> Bool {
    var current = managers[name]
    for _ in managers {
        guard let manager = current else { return false }
        if manager == name { return true }
        current = managers[manager]
    }
    return false
}
