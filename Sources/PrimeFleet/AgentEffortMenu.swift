import FleetCore
import SwiftUI

struct AgentEffortMenu<MenuLabel: View>: View {
    let current: AgentEffort
    let onSelect: (AgentEffort) -> Void
    @ViewBuilder let menuLabel: () -> MenuLabel

    var body: some View {
        Menu {
            ForEach(AgentEffort.allCases, id: \.rawValue) { effort in
                Button {
                    onSelect(effort)
                } label: {
                    HStack {
                        Text(effort.label)
                        if effort == current {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            menuLabel()
        }
        .menuIndicator(.visible)
        .fixedSize()
        .help("Switch Agent Effort")
        .accessibilityLabel("Agent Effort: \(current.label)")
    }
}
