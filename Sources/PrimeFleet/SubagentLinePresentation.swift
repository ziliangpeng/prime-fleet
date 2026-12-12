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
        return info.idleCount > 0 ? idle : empty
    }

    static func tooltip(_ info: SubagentLineInfo?) -> String {
        StatusLineFormat.subagentTooltip(info)
    }
}

struct SubagentPanelCounts: View {
    let tree: SubagentNode
    let running: Color
    let idle: Color

    static let scopeHelp = "Counts all running and idle subagents under this session, including nested ones."

    var body: some View {
        HStack(spacing: 0) {
            let runningCount = tree.runningDescendants.count
            let idleCount = tree.idleDescendants.count
            Text("\(runningCount) running")
                .foregroundStyle(runningCount > 0 ? running : idle)
            if idleCount > 0 {
                Text(" · \(idleCount) idle")
                    .foregroundStyle(idle)
            }
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .help(Self.scopeHelp)
        .accessibilityElement(children: .combine)
        .accessibilityHint(Self.scopeHelp)
    }
}

/// Compact tabular-digit elapsed/span label for subagent rows and child headers
/// (issue #244, requirements/ui/inspector/subagent-tree.md). Uses a local 1-second `TimelineView` only for live nodes
/// so ticking never rebuilds the tree hierarchy, counts, or terminal rows, and
/// stops automatically when the view is hidden or removed.
struct SubagentDurationLabel: View {
    let node: SubagentNode
    let fontSize: CGFloat
    var color: Color = QuietInstrumentPalette.ink3

    var body: some View {
        if node.hasLiveDuration {
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                if let display = node.durationDisplay(at: timeline.date) {
                    durationText(display)
                }
            }
        } else if let display = node.durationDisplay(at: .now) {
            durationText(display)
        }
    }

    private func durationText(_ display: SubagentDurationDisplay) -> some View {
        Text(display.text)
            .font(.system(size: fontSize))
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(color)
            .help(display.helpText)
            .accessibilityLabel(display.accessibilityLabel)
            .accessibilityValue(display.text)
    }
}
