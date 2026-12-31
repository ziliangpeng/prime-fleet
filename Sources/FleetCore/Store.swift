/// state.json persistence (requirements/system/persistence.md).
import CryptoKit
import Darwin
import Foundation
import os

/// Reads and writes the app state file. Missing, corrupt or unreadable state loads as empty.
/// Writes are atomic: the file is written to a temporary file next to the target, then renamed.
public struct StateStore: Sendable {
    public enum CorruptStateRecovery: Equatable, Sendable {
        case backedUp(URL)
        case backupFailed(URL)
    }

    public let url: URL
    private let openOriginal: @Sendable (URL) throws -> FileHandle?
    private let onCorruptState: @Sendable (CorruptStateRecovery) -> Void
    // Copies of this store share the pending recovery, just as they share the recovery callback.
    private let pendingUnreadableOriginal = OSAllocatedUnfairLock(initialState: false)

    /// Reports the outcome of attempting a backup. The caller owns presentation and deduplication.
    public init(url: URL, onCorruptState: @escaping @Sendable (CorruptStateRecovery) -> Void = { _ in }) {
        self.init(url: url, openOriginal: Self.openRegularFile, onCorruptState: onCorruptState)
    }

    init(
        url: URL,
        openOriginal: @escaping @Sendable (URL) throws -> FileHandle?,
        onCorruptState: @escaping @Sendable (CorruptStateRecovery) -> Void
    ) {
        self.url = url
        self.openOriginal = openOriginal
        self.onCorruptState = onCorruptState
    }

    /// Default location: `$PRIME_FLEET_STATE`, else `~/Library/Application Support/PrimeFleet/state.json`.
    public init() {
        self.init(url: StateStore.defaultURL())
    }

    public static func defaultURL() -> URL {
        defaultURL(environment: ProcessInfo.processInfo.environment)
    }

    static func defaultURL(environment: [String: String]) -> URL {
        if let override = environment["PRIME_FLEET_STATE"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        // Match fleetctl without using HOME or Foundation's CFFIXED_USER_HOME override.
        guard let account = getpwuid(geteuid()), let directory = account.pointee.pw_dir,
              let home = String(validatingCString: directory), home.hasPrefix("/") else {
            preconditionFailure("No home directory for the effective user")
        }
        return URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("Library/Application Support/PrimeFleet/state.json")
    }

    public func load() -> AppState {
        switch try? inspect() {
        case .supported(let state):
            return state
        case .needsBackup(let data, let security):
            try? backUpForRecovery(data, security: security)
        default:
            break
        }
        return AppState()
    }

    public func save(_ state: AppState) throws {
        let recoveryPending = pendingUnreadableOriginal.withLock { $0 }
        switch try inspect(recoverReadableState: recoveryPending) {
        case .future(let version):
            if recoveryPending {
                do {
                    let backup = url.appendingPathExtension("v\(version)")
                    if renamex_np(url.path, backup.path, UInt32(RENAME_EXCL)) != 0 {
                        let error = Self.posixError()
                        guard error.code == Int(EEXIST) else { throw error }
                        // A same-version backup is the normal output of version
                        // ping-pong between two installs; throwing on it here would
                        // brick every save until the file is removed by hand (#422).
                        // The live file is the newest data of that version — the same
                        // tradeoff preserveFutureVersionFile makes — so a backup that
                        // already holds its exact bytes and access settings is reused
                        // as the verified copy, and any other one is replaced.
                        if try !Self.versionBackupMatchesLive(backup: backup, source: url) {
                            try? FileManager.default.removeItem(at: backup)
                            guard renamex_np(url.path, backup.path, UInt32(RENAME_EXCL)) == 0 else {
                                throw Self.posixError()
                            }
                        }
                    }
                    didBackUp(backup)
                } catch {
                    onCorruptState(.backupFailed(url))
                    throw error
                }
            } else {
                try preserveFutureVersionFile(version)
            }
        case .needsBackup(let data, let security):
            try backUpForRecovery(data, security: security)
        case .missing, .supported:
            break
        }
        let data = try Self.encoder.encode(state)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private enum ExistingState {
        case missing
        case supported(AppState)
        case future(Int)
        case needsBackup(Data, FileSecurity)
    }

    private func inspect(recoverReadableState: Bool = false) throws -> ExistingState {
        do {
            let existing = try (try? inspectOnce(recoverReadableState: recoverReadableState))
                ?? inspectOnce(recoverReadableState: recoverReadableState)
            if case .missing = existing {
                pendingUnreadableOriginal.withLock { $0 = false }
            }
            return existing
        } catch {
            pendingUnreadableOriginal.withLock { $0 = true }
            onCorruptState(.backupFailed(url))
            throw error
        }
    }

    private func inspectOnce(recoverReadableState: Bool) throws -> ExistingState {
        guard let file = try openOriginal(url) else { return .missing }
        defer { try? file.close() }
        let data = try file.readToEnd() ?? Data()
        if !recoverReadableState, let state = try? Self.decoder.decode(AppState.self, from: data),
           (1...AppState.currentVersion).contains(state.version) {
            return .supported(state)
        }
        if let version = Self.futureVersion(in: data) { return .future(version) }
        // Permission may have been restored after the app loaded defaults. Even valid bytes need a copy then.
        return .needsBackup(data, try FileSecurity(reading: file.fileDescriptor))
    }

    private static func openRegularFile(at url: URL) throws -> FileHandle? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            // Unlike Foundation's read errors, this does not report a dangling final symlink as missing.
            if errno == ENOENT { return nil }
            throw posixError()
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw CocoaError(.fileReadUnknown)
        }
        return file
    }

    /// Whether an existing same-version backup already holds the live file's
    /// exact bytes and access settings, so it can serve as the verified copy
    /// without a rename. Reading the live file is a precondition: if it is
    /// already missing at this check the answer is an error, so the caller
    /// fails the save without removing the existing backup. The backup side
    /// has no such precondition: a backup that cannot be opened — missing,
    /// not a regular file, or unreadable — simply does not match and is
    /// replaced. (A backup that opens but persistently fails to read blocks
    /// the save instead; nothing is deleted, so that fails safe.)
    private static func versionBackupMatchesLive(backup: URL, source: URL) throws -> Bool {
        guard let live = try openRegularFile(at: source) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        defer { try? live.close() }
        guard let existing = try? openRegularFile(at: backup) else { return false }
        defer { try? existing.close() }
        guard try (existing.readToEnd() ?? Data()) == (live.readToEnd() ?? Data()),
            try FileSecurity(reading: existing.fileDescriptor).matches(live.fileDescriptor)
        else { return false }
        return true
    }

    private func backUpForRecovery(_ data: Data, security: FileSecurity) throws {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let backup = url.appendingPathExtension("corrupt-\(digest)")
        do {
            if try !Self.matchingBackup(at: backup, data: data, security: security) {
                try Self.publishBackup(at: backup, data: data, security: security)
            }
        } catch {
            onCorruptState(.backupFailed(url))
            throw error
        }
        didBackUp(backup)
    }

    private func didBackUp(_ backup: URL) {
        pendingUnreadableOriginal.withLock { $0 = false }
        onCorruptState(.backedUp(backup))
    }

    // A same-digest path is not enough: an old or externally made copy may have looser access.
    private static func matchingBackup(at url: URL, data: Data, security: FileSecurity) throws -> Bool {
        guard let file = try openRegularFile(at: url) else { return false }
        defer { try? file.close() }
        guard try (file.readToEnd() ?? Data()) == data,
              try security.matches(file.fileDescriptor) else {
            throw CocoaError(.fileWriteFileExists)
        }
        return true
    }

    private static func publishBackup(at backup: URL, data: Data, security: FileSecurity) throws {
        let staging = backup.deletingLastPathComponent()
            .appendingPathComponent(".state-backup-\(UUID().uuidString)", isDirectory: true)
        let creation = try FileSecurity.privateDirectory()
        guard mkdirx_np(staging.path, creation.descriptor) == 0 else { throw posixError() }
        defer { _ = Darwin.rmdir(staging.path) }
        let directory = Darwin.open(staging.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw posixError() }
        defer { _ = Darwin.close(directory) }
        try FileSecurity(reading: directory).requirePrivateDirectory()

        // The verified directory stays private even after the file gets its final policy.
        let entry = "backup"
        let fd = Darwin.openat(directory, entry, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var published = false
        defer {
            if !published, Darwin.unlinkat(directory, entry, 0) != 0 {
                // The copied ACL can deny deletion. Only relax it on our still-private, unpublished inode.
                try? FileSecurity.removeACL(from: fd)
                _ = Darwin.unlinkat(directory, entry, 0)
            }
            try? file.close()
        }
        try file.write(contentsOf: data)
        try security.apply(to: fd)
        try file.synchronize()
        // Moving this inode preserves the policy checked above; never replace a conflicting name.
        guard renameatx_np(directory, entry, AT_FDCWD, backup.path, UInt32(RENAME_EXCL)) == 0 else {
            let error = posixError()
            // If another recovery published this digest first, only reuse an exact match.
            if error.code == Int(EEXIST), try matchingBackup(at: backup, data: data, security: security) {
                return
            }
            throw error
        }
        published = true
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    /// The bytes, mode, ownership and extended ACL all come from the same open inode.
    private final class FileSecurity {
        // Darwin's _FILESEC_REMOVE_ACL sentinel is not imported by Swift.
        private static let removeACLSentinel: UInt = 1

        let descriptor: filesec_t
        private var info = stat()
        private var acl: Data?

        private init() throws {
            guard let value = filesec_init() else { throw StateStore.posixError() }
            descriptor = value
        }

        deinit { filesec_free(descriptor) }

        convenience init(reading fd: Int32) throws {
            try self.init()
            guard fstatx_np(fd, &info, descriptor) == 0 else { throw StateStore.posixError() }
            acl = try readACL()
            if acl == nil {
                // An unset ACL property leaves the destination ACL alone.
                try setACLRemoval()
            }
            try setMode(info.st_mode & 0o7777)
        }

        static func privateDirectory() throws -> FileSecurity {
            let security = try FileSecurity()
            try security.setMode(0o700)
            guard var acl = acl_init(0) else { throw StateStore.posixError() }
            let raw = UnsafeMutableRawPointer(acl)
            defer { acl_free(raw) }
            var flags: acl_flagset_t?
            guard acl_get_flagset_np(raw, &flags) == 0,
                  acl_add_flag_np(flags, ACL_FLAG_NO_INHERIT) == 0,
                  acl_set_flagset_np(raw, flags) == 0,
                  filesec_set_property(security.descriptor, FILESEC_ACL, &acl) == 0 else {
                throw StateStore.posixError()
            }
            return security
        }

        func requirePrivateDirectory() throws {
            guard info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700, acl == nil else {
                throw CocoaError(.fileWriteNoPermission)
            }
        }

        func apply(to fd: Int32) throws {
            guard fchmodx_np(fd, descriptor) == 0 else { throw StateStore.posixError() }
            guard try matches(fd) else { throw CocoaError(.fileWriteNoPermission) }
        }

        func matches(_ fd: Int32) throws -> Bool {
            let other = try FileSecurity(reading: fd)
            return info.st_mode == other.info.st_mode && info.st_uid == other.info.st_uid &&
                info.st_gid == other.info.st_gid && acl == other.acl
        }

        private func readACL() throws -> Data? {
            var hasACL: Int32 = 0
            guard filesec_query_property(descriptor, FILESEC_ACL, &hasACL) == 0 else {
                throw StateStore.posixError()
            }
            guard hasACL != 0 else { return nil }
            var value: acl_t?
            guard filesec_get_property(descriptor, FILESEC_ACL, &value) == 0 else {
                throw StateStore.posixError()
            }
            guard let value, UInt(bitPattern: value) != Self.removeACLSentinel else { return nil }
            defer { acl_free(UnsafeMutableRawPointer(value)) }
            let size = acl_size(value)
            guard size > 0 else { throw StateStore.posixError() }
            var bytes = Data(count: size)
            let copied = bytes.withUnsafeMutableBytes { acl_copy_ext($0.baseAddress, value, size) }
            guard copied == size else { throw StateStore.posixError() }
            return bytes
        }

        static func removeACL(from fd: Int32) throws {
            let security = try FileSecurity()
            try security.setACLRemoval()
            guard fchmodx_np(fd, security.descriptor) == 0 else { throw StateStore.posixError() }
        }

        private func setACLRemoval() throws {
            var removeACL = UnsafeMutableRawPointer(bitPattern: Self.removeACLSentinel)
            guard filesec_set_property(descriptor, FILESEC_ACL, &removeACL) == 0 else {
                throw StateStore.posixError()
            }
        }

        private func setMode(_ mode: mode_t) throws {
            var mode = mode
            guard filesec_set_property(descriptor, FILESEC_MODE, &mode) == 0 else {
                throw StateStore.posixError()
            }
        }
    }

    private static func futureVersion(in data: Data) -> Int? {
        struct VersionProbe: Decodable {
            let version: Int
        }
        guard let probe = try? JSONDecoder().decode(VersionProbe.self, from: data),
              probe.version > AppState.currentVersion else { return nil }
        return probe.version
    }

    /// A state file written by a newer Prime Fleet loads as empty state; this
    /// version must not then silently overwrite it. Before saving, an existing
    /// future-version file is moved aside (next to the target) so the newer
    /// app (or the user) still has it. A stale backup of the same version is
    /// replaced first, so a future version that runs again (version ping-pong
    /// between two installs) never leaves its newest data stuck in state.json
    /// where the next save would overwrite it. A failed move blocks the save
    /// and is reported, like a failed recovery backup.
    private func preserveFutureVersionFile(_ version: Int) throws {
        let backup = url.appendingPathExtension("v\(version)")
        try? FileManager.default.removeItem(at: backup)
        do {
            try FileManager.default.moveItem(at: url, to: backup)
        } catch {
            onCorruptState(.backupFailed(url))
            throw error
        }
    }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        // Plain ISO 8601 rejects fractional seconds, which a hand-edited file
        // (or another tool) may carry; accept both instead of resetting to empty.
        d.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            guard let date = RosterDates.parse(raw) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "expected an ISO 8601 date, got \(raw)"
                )
            }
            return date
        }
        return d
    }
}
