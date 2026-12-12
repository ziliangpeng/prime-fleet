/// Runtime path resolution (requirements/system/platform.md).
///
/// No absolute or user-specific path is ever hard-coded: the agent directory
/// comes from the environment or the user's home directory.
import Foundation

public enum AgentPaths {
    /// The Prime Agent directory: `$PRIME_FLEET_ROOT` (tests and demos), else
    /// `$PRIME_AGENT_CODING_AGENT_DIR`, else `~/.prime/agent`.
    public static func agentDirectory() -> URL {
        let env = ProcessInfo.processInfo.environment
        if let root = env["PRIME_FLEET_ROOT"], !root.isEmpty {
            return URL(fileURLWithPath: root, isDirectory: true)
        }
        if let dir = env["PRIME_AGENT_CODING_AGENT_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".prime/agent", isDirectory: true)
    }

    /// A session's transcript file, `<agent dir>/sessions/<sessionId>.jsonl`.
    /// Only ever read, never written (requirements/invariants.md: all changes go through the daemon).
    public static func transcriptURL(sessionId: String, agentDirectory: URL = AgentPaths.agentDirectory()) -> URL {
        agentDirectory
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent("\(sessionId).jsonl")
    }
}
