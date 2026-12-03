/// The fleet roster file `fleet.json` as a *writer* (issue #99): retiring and
/// reinstating a bot edits the file in place, preserving every key the fleet
/// layer owns that Prime Fleet does not know about. All writes are atomic:
/// the previous file is kept as `<file>.prev`, the new content lands in
/// `<file>.tmp`, and a rename swaps it in — a crash never leaves a torn file.
import Foundation

public enum FleetStoreError: Error, CustomStringConvertible, Equatable, Sendable {
    /// The file exists but is not the expected JSON shape, or cannot be read.
    case unreadable(String)
    /// No `bots` entry with that name.
    case botNotFound(String)
    /// The write failed (permissions, disk full).
    case writeFailed(String)

    public var description: String {
        switch self {
        case let .unreadable(reason):
            return "fleet.json is unreadable: \(reason)"
        case let .botNotFound(name):
            return "no bot named \(name) in fleet.json"
        case let .writeFailed(reason):
            return "writing fleet.json failed: \(reason)"
        }
    }
}

/// Edits `fleet.json` for the Retire Bot / Reinstate actions (issue #99).
/// `FleetFile` stays the read side (the roster refresh); this is the write
/// side, and the two share the same URL. Unknown keys — at the top level and
/// on every bot entry — round-trip untouched, so a newer fleet layer keeps
/// working; only `status` and `retired` of the named bot change.
public struct FleetStore: Sendable {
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

    /// The backup path of the file as it was before the last write.
    public var backupURL: URL { url.appendingPathExtension("prev") }
    /// The staging path the atomic write renames into place.
    var temporaryURL: URL { url.appendingPathExtension("tmp") }

    /// Retire `name`: `status = "retired"` plus the `retired` timestamp
    /// (issue #99). Bot files and transcripts are never touched.
    public func retireBot(named name: String, at date: Date = Date()) throws {
        try mutate(named: name) { fields in
            fields["status"] = .string("retired")
            fields["retired"] = .string(Self.timestamp(date))
        }
    }

    /// Reinstate `name`: `status = "active"` and the `retired` timestamp
    /// removed (issue #99).
    public func reinstateBot(named name: String) throws {
        try mutate(named: name) { fields in
            fields["status"] = .string("active")
            fields.removeValue(forKey: "retired")
        }
    }

    /// Load the file, replace the named bot entry, write back atomically.
    /// The mutation edits the entry's fields in place; every other key of
    /// the file stays exactly as it was.
    private func mutate(
        named name: String,
        _ change: (inout [String: JSONValue]) -> Void
    ) throws {
        let root: JSONValue
        if FileManager.default.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url),
                let loaded = try? JSONDecoder().decode(JSONValue.self, from: data)
            else {
                throw FleetStoreError.unreadable("cannot read or parse the file")
            }
            root = loaded
        } else {
            // A missing file retires nothing; say so instead of creating one.
            throw FleetStoreError.unreadable("the file does not exist")
        }
        guard var bots = root["bots"]?.arrayValue else {
            throw FleetStoreError.unreadable("no \"bots\" array")
        }
        guard let index = bots.firstIndex(where: { $0["name"]?.stringValue == name }) else {
            throw FleetStoreError.botNotFound(name)
        }
        guard var fields = bots[index].objectValue else {
            throw FleetStoreError.unreadable("bot \(name) is not a JSON object")
        }
        change(&fields)
        bots[index] = .object(fields)

        var rootFields = root.objectValue ?? [:]
        rootFields["bots"] = .array(bots)
        try writeAtomically(.object(rootFields))
    }

    /// `.prev` backup, `.tmp` staging, rename into place (issue #99). A
    /// stale `.tmp` is removed first so the rename cannot fail on it.
    private func writeAtomically(_ value: JSONValue) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(value)
        } catch {
            throw FleetStoreError.writeFailed("encoding failed: \(error)")
        }
        let manager = FileManager.default
        do {
            try? manager.removeItem(at: backupURL)
            if manager.fileExists(atPath: url.path) {
                try manager.moveItem(at: url, to: backupURL)
            }
            try? manager.removeItem(at: temporaryURL)
            try data.write(to: temporaryURL)
            try manager.moveItem(at: temporaryURL, to: url)
        } catch {
            throw FleetStoreError.writeFailed(String(describing: error))
        }
    }

    private static func timestamp(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}
