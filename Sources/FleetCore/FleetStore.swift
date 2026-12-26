/// The fleet roster writer for Retire Bot and Reinstate. The original stays
/// readable while a verified temporary file and a separate backup are written.
import Darwin
import Foundation

public enum FleetStoreError: Error, CustomStringConvertible, Equatable, Sendable {
    /// The file exists but is not the expected JSON shape, or cannot be read.
    case unreadable(String)
    /// No `bots` entry with that name.
    case botNotFound(String)
    /// The active roster no longer identifies the bot from the confirmation.
    case botChanged(String)
    /// The write failed (permissions, disk full).
    case writeFailed(String)

    public var description: String {
        switch self {
        case let .unreadable(reason):
            return "fleet.json is unreadable: \(reason)"
        case let .botNotFound(name):
            return "no bot named \(name) in fleet.json"
        case let .botChanged(name):
            return "the active roster identity for \(name) changed; retirement cancelled"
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
    struct WriteSteps: Sendable {
        var stage: @Sendable (Data, URL) throws -> Void = {
            try $0.write(to: $1, options: .withoutOverwriting)
        }
        var replace: @Sendable (URL, URL) throws -> Void = { staged, roster in
            guard Darwin.rename(staged.path, roster.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
    }

    public let url: URL
    private let writeSteps: WriteSteps

    public init(url: URL) {
        self.init(url: url, writeSteps: WriteSteps())
    }

    init(url: URL, writeSteps: WriteSteps) {
        self.url = url
        self.writeSteps = writeSteps
    }

    /// Default location: `<agent dir>/fleet/fleet.json`.
    public init(agentDirectory: URL = AgentPaths.agentDirectory()) {
        self.init(
            url: agentDirectory
                .appendingPathComponent("fleet", isDirectory: true)
                .appendingPathComponent("fleet.json")
        )
    }

    /// The separate backup of the roster snapshot prepared for replacement.
    public var backupURL: URL { url.appendingPathExtension("prev") }

    /// Refuse stale confirmations before the live worker is stopped.
    func verifyRetireTarget(named name: String, sessionId: String) throws {
        let (_, bots, _) = try loadRoster()
        _ = try activeBotIndex(in: bots, named: name, sessionId: sessionId)
    }

    /// Retire the original active bot, checking the same file snapshot that
    /// will be edited. Bot files and transcripts are never touched.
    public func retireBot(named name: String, sessionId: String, at date: Date = Date()) throws {
        try mutate(named: name, expectedDurableID: sessionId) { fields in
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

    private func loadRoster() throws -> (JSONValue, [JSONValue], Data) {
        // A missing file retires nothing; say so instead of creating one.
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw FleetStoreError.unreadable("the file does not exist")
        }
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw FleetStoreError.unreadable("cannot read or parse the file")
        }
        guard let bots = root["bots"]?.arrayValue else {
            throw FleetStoreError.unreadable("no \"bots\" array")
        }
        return (root, bots, data)
    }

    private func activeBotIndex(in bots: [JSONValue], named name: String, sessionId: String) throws -> Int {
        let named = bots.indices.filter { bots[$0]["name"]?.stringValue == name }
        guard !named.isEmpty else { throw FleetStoreError.botNotFound(name) }
        guard !sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              named.count == 1, let index = named.first,
              bots[index]["status"]?.stringValue == "active",
              bots[index]["sessionId"]?.stringValue == sessionId,
              !bots.indices.contains(where: {
                  $0 != index && bots[$0]["status"]?.stringValue == "active"
                      && bots[$0]["sessionId"]?.stringValue == sessionId
              }) else { throw FleetStoreError.botChanged(name) }
        return index
    }

    /// Load the file, replace the matching bot entry, write back atomically.
    private func mutate(
        named name: String,
        expectedDurableID: String? = nil,
        _ change: (inout [String: JSONValue]) -> Void
    ) throws {
        let (root, originalBots, originalData) = try loadRoster()
        var bots = originalBots
        let index: Int
        if let sessionId = expectedDurableID {
            index = try activeBotIndex(in: bots, named: name, sessionId: sessionId)
        } else if let named = bots.firstIndex(where: { $0["name"]?.stringValue == name }) {
            index = named
        } else {
            throw FleetStoreError.botNotFound(name)
        }
        guard var fields = bots[index].objectValue else {
            throw FleetStoreError.unreadable("bot \(name) is not a JSON object")
        }
        change(&fields)
        bots[index] = .object(fields)

        var rootFields = root.objectValue ?? [:]
        rootFields["bots"] = .array(bots)
        try writeAtomically(.object(rootFields), replacing: originalData)
    }

    private func writeAtomically(_ value: JSONValue, replacing originalData: Data) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let staged = url.appendingPathExtension("\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: staged) }
        do {
            let data = try encoder.encode(value)
            try writeSteps.stage(data, staged)
            guard try Data(contentsOf: staged) == data else {
                throw FleetStoreError.writeFailed("temporary file verification failed")
            }
            try originalData.write(to: backupURL, options: .atomic)
            // One same-directory rename replaces the live path without unlinking it first.
            try writeSteps.replace(staged, url)
        } catch let error as FleetStoreError {
            throw error
        } catch {
            throw FleetStoreError.writeFailed(String(describing: error))
        }
    }

    private static func timestamp(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}
