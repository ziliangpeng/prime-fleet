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
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .combine)
    }
}
