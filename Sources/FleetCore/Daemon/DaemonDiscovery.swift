import Foundation

/// Where the Prime Agent daemon's public socket lives, and how to find it.
///
/// The socket path is machine-specific (it lives under the system temp dir),
/// so it is always discovered at runtime, never hard-coded: Prime Fleet runs
/// `prime-agent status --json` and reads `socketPath` from the report, the
/// same source the official clients use.
///
/// The `prime-agent` CLI itself must also be found at runtime (#34): an app
/// launched from Finder or the Dock inherits the GUI environment, whose PATH
/// is only `/usr/bin:/bin:/usr/sbin:/sbin`, so relying on the process PATH
/// alone fails. The CLI is resolved against an extended PATH that also covers
/// the usual install locations, and the child process receives that extended
/// PATH too.
public enum DaemonDiscovery {
    public enum DiscoveryError: Error, CustomStringConvertible, Sendable {
        /// The `prime-agent` CLI was not executable anywhere (extended PATH
        /// plus the fallback install directories).
        case cliNotFound(String)
        case cliFailed(String)
        case noDaemon
        case timedOut
        case badReport(String)

        public var description: String {
            switch self {
            case let .cliNotFound(requested):
                return "prime-agent CLI not found (\(requested)) — set PRIME_FLEET_CLI to its absolute path"
            case let .cliFailed(output):
                return "prime-agent status --json failed: \(output)"
            case .timedOut:
                return "prime-agent status --json did not finish within \(ChildProcessRunner.limitSeconds) s"
            case .noDaemon:
                return "no Prime Agent daemon is running"
            case let .badReport(reason):
                return "unexpected daemon status report: \(reason)"
            }
        }
    }

    /// The `prime-agent` executable to invoke. `$PRIME_FLEET_CLI` overrides
    /// it for tests and demos; default the `prime-agent` name, which
    /// `resolveCLI` maps to an absolute path at run time.
    public static var cliPath: String {
        ProcessInfo.processInfo.environment["PRIME_FLEET_CLI"] ?? "prime-agent"
    }

    /// Install directories searched in addition to the process PATH: the
    /// per-user `~/.local/bin` plus the two common Homebrew prefixes. Derived
    /// from the home directory, never hard-coded per machine.
    public static func fallbackDirectories(homeDirectory: URL) -> [String] {
        [
            homeDirectory.appendingPathComponent(".local/bin").path,
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ]
    }

    /// The process PATH entries plus the fallback directories, in search
    /// order, de-duplicated. Also the PATH handed to the CLI child process,
    /// so the CLI (and anything it spawns) survives a GUI launch.
    public static func searchDirectories(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        let pathEntries = (environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        var seen = Set<String>()
        var directories: [String] = []
        for directory in pathEntries + fallbackDirectories(homeDirectory: homeDirectory)
        where seen.insert(directory).inserted {
            directories.append(directory)
        }
        return directories
    }

    /// Resolve the CLI to an absolute executable path. A `cliPath` containing
    /// a path separator (`$PRIME_FLEET_CLI` overrides, fake CLIs) is used
    /// verbatim when it is executable — a relative such path is resolved
    /// against the home directory, not the process working directory, which
    /// is arbitrary for an app launched from Finder or the Dock; a bare name
    /// is searched in the extended PATH. Nil when nothing executable is found.
    public static func resolveCLI(
        cliPath: String = DaemonDiscovery.cliPath,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if cliPath.contains("/") {
            let candidate = cliPath.hasPrefix("/")
                ? cliPath
                : homeDirectory.appendingPathComponent(cliPath).path
            return FileManager.default.isExecutableFile(atPath: candidate) ? candidate : nil
        }
        for directory in searchDirectories(homeDirectory: homeDirectory, environment: environment) {
            let candidate = directory + "/" + cliPath
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Run `prime-agent status --json` and return the default daemon's socket
    /// path (the entry with `isDefault`, else the first entry).
    ///
    /// Uncached: every call spawns the CLI subprocess. Callers that connect
    /// repeatedly should go through `cachedSocketPath` or `connect` instead
    /// (issue #183).
    public static func socketPath(
        cliPath: String = DaemonDiscovery.cliPath,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        metrics: DaemonRPCMetrics? = nil
    ) throws -> String {
        let started = ContinuousClock.now
        do {
            let report = try runStatusReport(
                cliPath: cliPath,
                homeDirectory: homeDirectory,
                environment: environment
            )
            guard let first = report.first else {
                throw DiscoveryError.noDaemon
            }
            let preferred = report.first { entry in
                entry["isDefault"]?.boolValue == true
            } ?? first
            guard let path = preferred["socketPath"]?.stringValue, !path.isEmpty else {
                throw DiscoveryError.badReport("entry without socketPath")
            }
            metrics?.record(
                operation: .discover,
                phase: .discovery,
                outcome: .ok,
                started: started
            )
            return path
        } catch let error as DiscoveryError {
            metrics?.record(
                operation: .discover,
                phase: .discovery,
                outcome: outcome(for: error),
                started: started
            )
            throw error
        }
    }

    // MARK: - Socket path cache (issue #183)

    /// The process-wide cache of discovered socket paths, keyed by the
    /// resolved CLI executable path. Held in a lock-guarded object because
    /// `DaemonDiscovery` is a namespace enum and the dictionary is mutated
    /// from any queue.
    private static let socketPathCache = SocketPathCacheHolder()

    /// The daemon's socket path behind `cliPath`, discovered once and reused
    /// while the socket file still exists (issue #183). Discovery is a full
    /// `status --json` subprocess round-trip (~1.5 s with hundreds of
    /// sessions), which every roster poll and every attach/send/create/
    /// status action used to pay on each call.
    ///
    /// An entry is keyed by the resolved CLI executable path, so parallel
    /// callers with different CLIs (tests with different fake CLIs) never
    /// share an entry, and it is served only while `FileManager` still sees
    /// the socket file — a daemon that died and cleaned up its socket forces
    /// a fresh discovery. A daemon that died *leaving* a stale socket file is
    /// handled by `connect`, which invalidates and re-discovers when an
    /// actual connection fails.
    public static func cachedSocketPath(
        cliPath: String = DaemonDiscovery.cliPath,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        metrics: DaemonRPCMetrics? = nil
    ) throws -> String {
        try cachedSocketPath(
            cliPath: cliPath, homeDirectory: homeDirectory, environment: environment,
            metrics: metrics, trace: nil, round: .first
        )
    }

    private static func cachedSocketPath(
        cliPath: String,
        homeDirectory: URL,
        environment: [String: String],
        metrics: DaemonRPCMetrics?,
        trace: AttachTrace?,
        round: ConnectRound
    ) throws -> String {
        let keyStarted = ContinuousClock.now
        let key: String
        do {
            key = try cacheKey(
                cliPath: cliPath,
                homeDirectory: homeDirectory,
                environment: environment
            )
        } catch let error as DiscoveryError {
            metrics?.record(
                operation: .discover,
                phase: .discovery,
                outcome: outcome(for: error),
                started: keyStarted
            )
            trace?.begin(.discovery, round: round, at: keyStarted)
            trace?.fail(outcome(for: error))
            throw error
        }
        if let cached = socketPathCache.path(forKey: key),
            FileManager.default.fileExists(atPath: cached)
        {
            return cached
        }
        trace?.begin(.discovery, round: round)
        do {
            let fresh = try socketPath(
                cliPath: cliPath,
                homeDirectory: homeDirectory,
                environment: environment,
                metrics: metrics
            )
            trace?.end(.discovery, round: round)
            socketPathCache.setPath(fresh, forKey: key)
            return fresh
        } catch {
            trace?.fail(AttachTrace.outcome(for: error))
            throw error
        }
    }

    /// Drop the cached socket path for `cliPath`: the next
    /// `cachedSocketPath` runs a fresh `status --json` discovery. Called by
    /// `connect` after a failed connection (the daemon restarted and moved
    /// its socket); safe to call when nothing is cached.
    public static func invalidateCachedSocketPath(
        cliPath: String = DaemonDiscovery.cliPath,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard let key = try? cacheKey(
            cliPath: cliPath,
            homeDirectory: homeDirectory,
            environment: environment
        ) else { return }
        socketPathCache.removeValue(forKey: key)
    }

    /// Drop every cached socket path. Tests call this to isolate themselves
    /// from other tests' fake CLIs.
    public static func clearSocketPathCache() {
        socketPathCache.removeAll()
    }

    /// The resolved CLI executable path that keys the cache. Throws the same
    /// `cliNotFound` discovery would, before any subprocess is spawned.
    private static func cacheKey(
        cliPath: String,
        homeDirectory: URL,
        environment: [String: String]
    ) throws -> String {
        guard let resolved = resolveCLI(
            cliPath: cliPath,
            homeDirectory: homeDirectory,
            environment: environment
        ) else {
            throw DiscoveryError.cliNotFound(cliPath)
        }
        return resolved
    }

    /// Connect a `DaemonClient` to the daemon behind `cliPath`, sharing one
    /// discovery cache and one stale-socket recovery policy across every
    /// production caller (attacher, roster lister, sender, creator, status
    /// controller, killer — issue #183).
    ///
    /// - An `explicitSocketPath` (tests) is used verbatim; the cache is
    ///   neither consulted nor seeded, preserving test isolation.
    /// - Otherwise the path comes from `cachedSocketPath`. If the connection
    ///   fails — typically a daemon restart — the cache is invalidated, a
    ///   fresh discovery runs, and the connect is retried once on the
    ///   discovered path, even when it is unchanged: a daemon with a fixed
    ///   per-user socket re-creates the same path on restart, and the
    ///   discovery round-trip is that restart window.
    ///
    /// Blocking (subprocess discovery + socket handshake): call it from a
    /// background queue, never the main actor.
    public static func connect(
        cliPath: String = DaemonDiscovery.cliPath,
        explicitSocketPath: String? = nil,
        clientId: String = "prime-fleet",
        timeout: TimeInterval = DaemonClient.handshakeTimeout,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        metrics: DaemonRPCMetrics? = nil,
        trace: AttachTrace? = nil,
        onEvent: ((DaemonEventFrame) -> Void)? = nil,
        onDisconnect: (() -> Void)? = nil
    ) throws -> DaemonClient {
        var failureOutcome: DaemonRPCMetrics.Outcome?
        func attempt(_ path: String, round: ConnectRound) throws -> DaemonClient {
            let client = DaemonClient(socketPath: path, clientId: clientId, metrics: metrics)
            try client.connect(
                timeout: timeout, trace: trace, round: round, onEvent: onEvent, onDisconnect: onDisconnect,
                onFailure: { failureOutcome = $0 }
            )
            return client
        }

        do {
            if let explicitSocketPath {
                return try attempt(explicitSocketPath, round: .first)
            }
            let stalePath = try cachedSocketPath(
                cliPath: cliPath, homeDirectory: homeDirectory, environment: environment,
                metrics: metrics, trace: trace, round: .first
            )
            do {
                return try attempt(stalePath, round: .first)
            } catch {
                invalidateCachedSocketPath(
                    cliPath: cliPath,
                    homeDirectory: homeDirectory,
                    environment: environment
                )
                let freshPath = try cachedSocketPath(
                    cliPath: cliPath, homeDirectory: homeDirectory, environment: environment,
                    metrics: metrics, trace: trace, round: .second
                )
                // A fixed per-user socket path re-appears unchanged after a
                // daemon restart; the discovery round-trip above was the
                // restart window, so the same path is retried once instead of
                // surfacing the first failure.
                return try attempt(freshPath, round: .second)
            }
        } catch {
            trace?.fail(failureOutcome ?? AttachTrace.outcome(for: error))
            throw error
        }
    }

    /// The parsed `status --json` report. Accepts either a JSON array (real CLI)
    /// or a single JSON object (simple fake CLIs). `homeDirectory` and
    /// `environment` are injectable so tests can simulate a GUI launch
    /// (minimal PATH, temp home) without touching the real CLI.
    public static func statusReport(
        cliPath: String = DaemonDiscovery.cliPath,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        metrics: DaemonRPCMetrics? = nil
    ) throws -> [JSONValue] {
        let started = ContinuousClock.now
        do {
            let report = try runStatusReport(
                cliPath: cliPath,
                homeDirectory: homeDirectory,
                environment: environment
            )
            metrics?.record(
                operation: .discover,
                phase: .discovery,
                outcome: .ok,
                started: started
            )
            return report
        } catch let error as DiscoveryError {
            metrics?.record(
                operation: .discover,
                phase: .discovery,
                outcome: outcome(for: error),
                started: started
            )
            throw error
        }
    }

    static func outcome(for error: DiscoveryError) -> DaemonRPCMetrics.Outcome {
        switch error {
        case .cliNotFound: return .cliNotFound
        case .cliFailed: return .cliFailed
        case .noDaemon: return .noDaemon
        case .timedOut: return .timeout
        case .badReport: return .badReport
        }
    }

    static func runStatusReport(
        cliPath: String,
        homeDirectory: URL,
        environment: [String: String],
        runner: ChildProcessRunner = ChildProcessRunner()
    ) throws -> [JSONValue] {
        guard let executable = resolveCLI(
            cliPath: cliPath,
            homeDirectory: homeDirectory,
            environment: environment
        ) else {
            throw DiscoveryError.cliNotFound(cliPath)
        }
        var childEnvironment = environment
        childEnvironment["PATH"] = searchDirectories(
            homeDirectory: homeDirectory,
            environment: environment
        ).joined(separator: ":")
        let result: ChildProcessRunner.Output
        do {
            result = try runner.run(.init(executable: executable, arguments: ["status", "--json"], environment: childEnvironment))
        } catch ChildProcessRunner.Failure.timedOut {
            throw DiscoveryError.timedOut
        } catch ChildProcessRunner.Failure.outputLimit {
            throw DiscoveryError.badReport("combined output exceeded 1 MB")
        } catch ChildProcessRunner.Failure.system(let code) {
            throw DiscoveryError.cliFailed(String(cString: strerror(code)))
        }
        let data = result.stdout
        guard result.status == 0 else {
            let combined = data.isEmpty ? result.stderr : data
            throw DiscoveryError.cliFailed(
                String(decoding: combined, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        do {
            let value = try JSONDecoder().decode(JSONValue.self, from: data)
            if let entries = value.arrayValue {
                return entries
            }
            if value.objectValue != nil {
                return [value]
            }
            throw DiscoveryError.badReport("not a JSON array or object")
        } catch let error as DiscoveryError {
            throw error
        } catch {
            throw DiscoveryError.badReport("not valid JSON")
        }
    }
}

/// The discovered-socket-path cache behind `DaemonDiscovery` (issue #183):
/// a dictionary keyed by resolved CLI executable path, every access behind
/// one lock because callers reach it from any dispatch queue.
private final class SocketPathCacheHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String: String] = [:]

    func path(forKey key: String) -> String? {
        lock.withLock { paths[key] }
    }

    func setPath(_ path: String, forKey key: String) {
        lock.withLock { paths[key] = path }
    }

    func removeValue(forKey key: String) {
        lock.withLock { _ = paths.removeValue(forKey: key) }
    }

    func removeAll() {
        lock.withLock { paths.removeAll() }
    }
}
