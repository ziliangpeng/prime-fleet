/// Open in Terminal command building and Terminal.app launcher
/// (requirements/product.md P4, P7; requirements/architecture.md A6).
import Foundation

/// Builds the shell command executed when the user chooses "Open in Terminal".
///
/// Supports a user-configured template from `state.json` (`terminalCommand`) with
/// `{name}`, `{sessionId}`, and `{activeSessionId}` placeholders (`{name}` is the
/// bot name, or the session's display name for the Sessions list, #24). When no
/// template is configured, the public default uses `prime-agent attach
/// {activeSessionId}` for online rows and `prime-agent -r {sessionId}` for
/// offline rows.
public enum TerminalCommandBuilder {
    public static func buildCommand(
        for entry: SidebarEntry,
        template: String?,
        cliPath: String = "prime-agent"
    ) -> String {
        let trimmedTemplate = template?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let custom = trimmedTemplate, !custom.isEmpty {
            return expand(template: custom, entry: entry)
        }

        let cli = shellQuote(cliPath.isEmpty ? "prime-agent" : cliPath)
        if let activeId = entry.activeSessionId, !activeId.isEmpty {
            return "\(cli) attach \(shellQuote(activeId))"
        }
        return "\(cli) -r \(shellQuote(entry.sessionId))"
    }

    /// Single-pass placeholder substitution so values that happen to contain
    /// another placeholder token are never expanded twice.
    public static func expand(template: String, entry: SidebarEntry) -> String {
        let replacements: [String: String] = [
            "{name}": shellQuote(entry.displayName),
            "{sessionId}": shellQuote(entry.sessionId),
            "{activeSessionId}": entry.activeSessionId.map(shellQuote) ?? "",
        ]

        var output = ""
        var index = template.startIndex
        while index < template.endIndex {
            var matched = false
            for (token, value) in replacements {
                if template[index...].hasPrefix(token) {
                    output.append(value)
                    index = template.index(index, offsetBy: token.count)
                    matched = true
                    break
                }
            }
            if !matched {
                output.append(template[index])
                index = template.index(after: index)
            }
        }
        return output
    }

    /// Quote a shell argument only when needed (keeps clean alphanumeric ids
    /// readable while protecting spaces and shell metacharacters).
    public static func shellQuote(_ value: String) -> String {
        if value.isEmpty {
            return "''"
        }
        let isSafe = value.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x30...0x39, // 0-9
                0x41...0x5A,  // A-Z
                0x61...0x7A,  // a-z
                0x2D,         // -
                0x5F,         // _
                0x2E,         // .
                0x2F,         // /
                0x3A,         // :
                0x40:         // @
                return true
            default:
                return false
            }
        }
        if isSafe {
            return value
        }
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }
}

public enum TerminalLaunchError: Error, CustomStringConvertible, Equatable, Sendable {
    case emptyCommand
    case osascriptFailed(Int32, String)
    case processError(String)

    public var description: String {
        switch self {
        case .emptyCommand:
            return "terminal command is empty"
        case let .osascriptFailed(code, detail):
            return detail.isEmpty
                ? "Terminal.app launch failed (exit \(code))"
                : "Terminal.app launch failed: \(detail)"
        case let .processError(reason):
            return "failed to run osascript: \(reason)"
        }
    }
}

/// Launches a shell command in a terminal window (injectable for tests).
public protocol TerminalLaunching: Sendable {
    func launch(command: String) async throws
}

/// Launches the command in macOS Terminal.app via `osascript`, passing the
/// shell command through `argv` so AppleScript source never needs string escaping.
public struct AppleScriptTerminalLauncher: TerminalLaunching {
    public init() {}

    public func launch(command: String) async throws {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw TerminalLaunchError.emptyCommand
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = [
                    "-e", "on run argv",
                    "-e", "tell application \"Terminal\"",
                    "-e", "activate",
                    "-e", "do script (item 1 of argv)",
                    "-e", "end tell",
                    "-e", "end run",
                    "--",
                    trimmed,
                ]
                let stderrPipe = Pipe()
                process.standardOutput = Pipe()
                process.standardError = stderrPipe
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: TerminalLaunchError.processError(String(describing: error)))
                    return
                }
                let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if process.terminationStatus == 0 {
                    continuation.resume(returning: ())
                } else {
                    let message = String(decoding: errData, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(
                        throwing: TerminalLaunchError.osascriptFailed(process.terminationStatus, message)
                    )
                }
            }
        }
    }
}
