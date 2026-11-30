import Foundation

/// Where the Prime Agent daemon's public socket lives, and how to find it.
///
/// The socket path is machine-specific (it lives under the system temp dir),
/// so it is always discovered at runtime, never hard-coded: Prime Fleet runs
/// `prime-agent status --json` and reads `socketPath` from the report, the
/// same source the official clients use.
public enum DaemonDiscovery {
    public enum DiscoveryError: Error, CustomStringConvertible, Sendable {
        case cliFailed(String)
        case noDaemon
        case badReport(String)

        public var description: String {
            switch self {
            case let .cliFailed(output):
                return "prime-agent status --json failed: \(output)"
            case .noDaemon:
                return "no Prime Agent daemon is running"
            case let .badReport(reason):
                return "unexpected daemon status report: \(reason)"
            }
        }
    }

    /// The `prime-agent` executable to invoke. `$PRIME_FLEET_CLI` overrides
    /// it for tests and demos; default `prime-agent` from `PATH`.
    public static var cliPath: String {
        ProcessInfo.processInfo.environment["PRIME_FLEET_CLI"] ?? "prime-agent"
    }

    /// Run `prime-agent status --json` and return the default daemon's socket
    /// path (the entry with `isDefault`, else the first entry).
    public static func socketPath(cliPath: String = DaemonDiscovery.cliPath) throws -> String {
        let report = try statusReport(cliPath: cliPath)
        guard let first = report.first else {
            throw DiscoveryError.noDaemon
        }
        let preferred = report.first { entry in
            entry["isDefault"]?.boolValue == true
        } ?? first
        guard let path = preferred["socketPath"]?.stringValue, !path.isEmpty else {
            throw DiscoveryError.badReport("entry without socketPath")
        }
        return path
    }

    /// The parsed `status --json` report. Accepts either a JSON array (real CLI)
    /// or a single JSON object (simple fake CLIs).
    public static func statusReport(cliPath: String = DaemonDiscovery.cliPath) throws -> [JSONValue] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cliPath == "prime-agent"
            ? "/usr/bin/env" : cliPath)
        process.arguments = cliPath == "prime-agent"
            ? ["prime-agent", "status", "--json"] : ["status", "--json"]
        process.environment = ProcessInfo.processInfo.environment
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        try process.run()
        let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let combined = data.isEmpty ? errData : data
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
