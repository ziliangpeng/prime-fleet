import FleetCore
import SwiftUI

enum SubagentLinePresentation {
    static func tint(
        _ info: SubagentLineInfo?,
        failure: Color,
        running: Color,
        idle: Color,
        empty: Color
    ) -> Color {
        guard let info else { return empty }
        if info.hasUnopenedFailure { return failure }
        if info.runningCount > 0 { return running }
        return info.liveCount > 0 ? idle : empty
    }

    static func tooltip(_ info: SubagentLineInfo?, shortcut: String = "Cmd+Option+I") -> String {
        var lines: [String] = []
        if let info {
            if !info.runningNames.isEmpty {
                lines.append("Running: " + info.runningNames.joined(separator: ", "))
            }
            if !info.idleNames.isEmpty {
                lines.append("Active (idle): " + info.idleNames.joined(separator: ", "))
            }
            if info.hasUnopenedFailure {
                lines.append("A subagent failed")
            }
        }
        lines.append("Show the subagent tree (\(shortcut))")
        return lines.joined(separator: "\n")
    }
}
