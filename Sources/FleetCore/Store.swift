/// state.json persistence (requirements/system/persistence.md).
import CryptoKit
import Foundation

/// Reads and writes the app state file. Missing or corrupt file → empty state, never a crash.
/// Writes are atomic: the file is written to a temporary file next to the target, then renamed.
public struct StateStore: Sendable {
    public enum CorruptStateRecovery: Equatable, Sendable {
        case backedUp(URL)
        case backupFailed(URL)
    }

    public let url: URL
    private let onCorruptState: @Sendable (CorruptStateRecovery) -> Void

    /// Reports the outcome of attempting a backup. The caller owns presentation and deduplication.
    public init(url: URL, onCorruptState: @escaping @Sendable (CorruptStateRecovery) -> Void = { _ in }) {
        self.url = url
        self.onCorruptState = onCorruptState
    }

    /// Default location: `$PRIME_FLEET_STATE`, else `~/Library/Application Support/PrimeFleet/state.json`.
    public init() {
        self.init(url: StateStore.defaultURL())
    }

    public static func defaultURL() -> URL {
        let env = ProcessInfo.processInfo.environment
        if let override = env["PRIME_FLEET_STATE"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("PrimeFleet", isDirectory: true)
            .appendingPathComponent("state.json")
    }

    public func load() -> AppState {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return AppState()
        }
        do {
            let state = try StateStore.decoder.decode(AppState.self, from: data)
            // A file from a future version is not something we can interpret
            // safely; older versions (the legacy flat Bots fields of version 1)
            // are migrated on load and saved back in the current form (issue #11).
            return (1...AppState.currentVersion).contains(state.version) ? state : AppState()
        } catch {
            if Self.futureVersion(in: data) == nil {
                try? backUpCorruptFile(data)
            }
            return AppState()
        }
    }

    public func save(_ state: AppState) throws {
        if let existing = try? Data(contentsOf: url) {
            if let version = Self.futureVersion(in: existing) {
                preserveFutureVersionFile(version)
            } else if (try? Self.decoder.decode(AppState.self, from: existing)) == nil {
                // Also protect a corrupt file if save is called without a prior load,
                // or if the file has changed since that load.
                try backUpCorruptFile(existing)
            }
        }
        let data = try StateStore.encoder.encode(state)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private func backUpCorruptFile(_ data: Data) throws {
        // Repeated loads and saves of the same bytes reuse the backup. A later,
        // different corrupt file must not replace the earlier recovery copy.
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let backup = url.appendingPathExtension("corrupt-\(digest)")
        do {
            if FileManager.default.fileExists(atPath: backup.path) {
                guard try Data(contentsOf: backup) == data else {
                    throw CocoaError(.fileWriteFileExists)
                }
            } else {
                try data.write(to: backup, options: .atomic)
            }
        } catch {
            onCorruptState(.backupFailed(url))
            throw error
        }
        onCorruptState(.backedUp(backup))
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
    /// where the next save would overwrite it. A failed move never blocks the
    /// save.
    private func preserveFutureVersionFile(_ version: Int) {
        let backup = url.appendingPathExtension("v\(version)")
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.moveItem(at: url, to: backup)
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
