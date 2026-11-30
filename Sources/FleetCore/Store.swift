/// state.json persistence (requirements/architecture.md A6).
import Foundation

/// Reads and writes the app state file. Missing or corrupt file → empty state, never a crash.
/// Writes are atomic: the file is written to a temporary file next to the target, then renamed.
public struct StateStore: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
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
            // A file from a future version is not something we can interpret safely.
            return state.version == AppState.currentVersion ? state : AppState()
        } catch {
            return AppState()
        }
    }

    public func save(_ state: AppState) throws {
        let data = try StateStore.encoder.encode(state)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
