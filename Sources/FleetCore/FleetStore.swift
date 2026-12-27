/// The fleet roster writer for Retire Bot and Reinstate. The original stays
/// readable while a verified temporary file and a separate backup are written.
import Darwin
import Foundation

public enum FleetStoreError: Error, CustomStringConvertible, Equatable, Sendable {
    /// The file exists but is not the expected JSON shape, or cannot be read.
    case unreadable(String)
    /// No roster entry was found in the required scope.
    case botNotFound(String)
    /// The roster no longer identifies the original target of the action.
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
        var readRoster: @Sendable (FileHandle) throws -> Data? = { try $0.readToEnd() }
        var stage: @Sendable (Data, FileHandle, URL) throws -> Void = { data, file, _ in
            try file.write(contentsOf: data)
        }
        var sync: @Sendable (Int32) throws -> Void = { fd in
            guard Darwin.fsync(fd) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        var replace: @Sendable (URL, URL) throws -> Void = { staged, roster in
            try FleetStore.rename(staged, to: roster)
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
        try mutate(named: name, sessionId: sessionId) { fields in
            fields["status"] = .string("retired")
            fields["retired"] = .string(Self.timestamp(date))
        }
    }

    /// Reinstate the original retired bot: set `status = "active"` and remove
    /// its `retired` timestamp (issues #99, #480).
    public func reinstateBot(named name: String, sessionId: String) throws {
        try mutate(named: name, sessionId: sessionId, expectedStatus: .retired) { fields in
            fields["status"] = .string("active")
            fields.removeValue(forKey: "retired")
        }
    }

    private func loadRoster(security: FileSecurity? = nil) throws -> (JSONValue, [JSONValue], Data) {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            if code == ELOOP, security != nil {
                throw FleetStoreError.writeFailed("the live roster is a symbolic link")
            }
            let reason = code == ENOENT ? "the file does not exist" : "cannot open the file"
            throw FleetStoreError.unreadable(reason)
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        // A writer can replace the path while this descriptor still identifies the original inode.
        guard fstatx_np(fd, &info, security?.descriptor) == 0 else {
            let reason = String(describing: NSError(domain: NSPOSIXErrorDomain, code: Int(errno)))
            if security != nil { throw FleetStoreError.writeFailed(reason) }
            throw FleetStoreError.unreadable(reason)
        }
        guard Self.isRegular(info.st_mode) else {
            throw FleetStoreError.unreadable("not a regular file")
        }
        do {
            try security?.prepareToCopy(mode: info.st_mode)
        } catch {
            throw FleetStoreError.writeFailed(String(describing: error))
        }
        guard let data = try? writeSteps.readRoster(file),
              let root = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw FleetStoreError.unreadable("cannot read or parse the file")
        }
        guard let bots = root["bots"]?.arrayValue else {
            throw FleetStoreError.unreadable("no \"bots\" array")
        }
        return (root, bots, data)
    }

    private static func isRegular(_ mode: mode_t) -> Bool {
        mode & mode_t(S_IFMT) == mode_t(S_IFREG)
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

    private func retiredBotIndex(in bots: [JSONValue], named name: String, sessionId: String) throws -> Int {
        let retired = bots.indices.filter { bots[$0]["status"]?.stringValue == "retired" }
        guard !retired.isEmpty else { throw FleetStoreError.botNotFound(name) }
        let matches = retired.filter { bots[$0]["sessionId"]?.stringValue == sessionId }
        guard !sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              matches.count == 1, let index = matches.first,
              bots[index]["name"]?.stringValue == name,
              // Reinstating must not mint a second active row with the same
              // durable ID (issue #480): an active row already carrying it is
              // a conflicting identity, mirroring the retire-side check.
              !bots.indices.contains(where: {
                  $0 != index && bots[$0]["status"]?.stringValue == "active"
                      && bots[$0]["sessionId"]?.stringValue == sessionId
              })
        else { throw FleetStoreError.botChanged(name) }
        return index
    }

    private enum BotStatus { case active, retired }

    /// Load the file, replace the matching bot entry, write back atomically.
    private func mutate(
        named name: String,
        sessionId: String,
        expectedStatus: BotStatus = .active,
        _ change: (inout [String: JSONValue]) -> Void
    ) throws {
        let security: FileSecurity
        do {
            security = try FileSecurity()
        } catch {
            throw FleetStoreError.writeFailed(String(describing: error))
        }
        let (root, originalBots, originalData) = try loadRoster(security: security)
        var bots = originalBots
        let index: Int
        switch expectedStatus {
        case .active:
            index = try activeBotIndex(in: bots, named: name, sessionId: sessionId)
        case .retired:
            index = try retiredBotIndex(in: bots, named: name, sessionId: sessionId)
        }
        guard var fields = bots[index].objectValue else {
            throw FleetStoreError.unreadable("bot \(name) is not a JSON object")
        }
        change(&fields)
        bots[index] = .object(fields)

        var rootFields = root.objectValue ?? [:]
        rootFields["bots"] = .array(bots)
        try writeAtomically(.object(rootFields), replacing: originalData, rosterSecurity: security)
    }

    private func writeAtomically(
        _ value: JSONValue, replacing originalData: Data, rosterSecurity: FileSecurity
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(value)
            let backupSecurity = try FileSecurity.read(at: backupURL) ?? rosterSecurity
            let creationSecurity = try FileSecurity.privateCreation()
            try withStagedFile(for: url, security: creationSecurity) { file, staged in
                try writeSteps.stage(data, file, staged)
                try file.seek(toOffset: 0)
                guard try file.readToEnd() == data else {
                    throw FleetStoreError.writeFailed("temporary file verification failed")
                }
                try withStagedFile(for: backupURL, security: creationSecurity) { backupFile, stagedBackup in
                    try writeSteps.stage(originalData, backupFile, stagedBackup)

                    try rosterSecurity.apply(to: file)
                    try writeSteps.sync(file.fileDescriptor)
                    try file.close()

                    try backupSecurity.apply(to: backupFile)
                    // The backup is fsynced before its rename too (issue
                    // #458): a power loss must not lose the pre-edit
                    // snapshot the rename is about to expose.
                    try writeSteps.sync(backupFile.fileDescriptor)
                    try backupFile.close()
                    try Self.rename(stagedBackup, to: backupURL)
                }
                // One same-directory rename replaces the live path without unlinking it first.
                try writeSteps.replace(staged, url)
            }
        } catch let error as FleetStoreError {
            throw error
        } catch {
            throw FleetStoreError.writeFailed(String(describing: error))
        }
    }

    private func withStagedFile(
        for destination: URL, security: FileSecurity, _ use: (FileHandle, URL) throws -> Void
    ) throws {
        let staged = destination.appendingPathExtension("\(UUID().uuidString).tmp")
        let fd = openx_np(staged.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, security.descriptor)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { try? FileManager.default.removeItem(at: staged) }
        try use(FileHandle(fileDescriptor: fd, closeOnDealloc: true), staged)
    }

    /// Darwin's security descriptor keeps the ACL and ownership together with the mode.
    private final class FileSecurity {
        let descriptor: filesec_t

        init() throws {
            guard let descriptor = filesec_init() else { throw Self.posixError() }
            self.descriptor = descriptor
        }

        deinit { filesec_free(descriptor) }

        static func privateCreation() throws -> FileSecurity {
            let security = try FileSecurity()
            try security.setMode(0o600)
            // A mode alone does not prevent inherited grants when open creates the inode.
            guard var acl = acl_init(0) else { throw posixError() }
            let rawACL = UnsafeMutableRawPointer(acl)
            defer { acl_free(rawACL) }
            var flags: acl_flagset_t?
            guard acl_get_flagset_np(rawACL, &flags) == 0,
                  acl_add_flag_np(flags, ACL_FLAG_NO_INHERIT) == 0,
                  acl_set_flagset_np(rawACL, flags) == 0,
                  filesec_set_property(security.descriptor, FILESEC_ACL, &acl) == 0 else {
                throw posixError()
            }
            return security
        }

        static func read(at url: URL) throws -> FileSecurity? {
            let security = try FileSecurity()
            var info = stat()
            guard lstatx_np(url.path, &info, security.descriptor) == 0 else {
                if errno == ENOENT { return nil }
                throw posixError()
            }
            guard FleetStore.isRegular(info.st_mode) else {
                throw FleetStoreError.writeFailed("\(url.lastPathComponent) is not a regular file")
            }
            try security.prepareToCopy(mode: info.st_mode)
            return security
        }

        func prepareToCopy(mode: mode_t) throws {
            try setMode(mode & 0o777)
        }

        func apply(to file: FileHandle) throws {
            guard fchmodx_np(file.fileDescriptor, descriptor) == 0 else { throw Self.posixError() }
        }

        private func setMode(_ mode: mode_t) throws {
            var mode = mode
            guard filesec_set_property(descriptor, FILESEC_MODE, &mode) == 0 else {
                throw Self.posixError()
            }
        }

        private static func posixError() -> NSError {
            NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private static func rename(_ staged: URL, to destination: URL) throws {
        guard Darwin.rename(staged.path, destination.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private static func timestamp(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}
