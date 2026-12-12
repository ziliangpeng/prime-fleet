import FleetCore
import SwiftUI

/// The Field Index tree uses the shared layout with ruled branch guides,
/// node cards, and an outcome legend.
struct FieldIndexTreePanel: View {
    let viewModel: FleetViewModel
    @Environment(\.fleetSkin) private var skin

    @State private var expandedFolds: Set<String> = []
    @State private var filter = ""

    private var tree: SubagentNode? { viewModel.selectedSubagentTree }

    private var rows: [SubagentTreeRow] {
        guard let tree else { return [] }
        return SubagentTreeLayout.rows(
            tree: tree,
            expandedFolds: expandedFolds,
            selectedNodeID: viewModel.selectedSubagentNodeID,
            filter: SubagentTreeLayout.activeFilter(filter, in: tree)
        )
    }

    private var needsFilter: Bool {
        tree.map { SubagentTreeLayout.showsFilter(in: $0) } ?? false
    }

    var body: some View {
        VStack(spacing: 0) {
            titleStrip
            Rectangle().fill(skin.hairlineColor).frame(height: 1)
            if needsFilter {
                filterRow
                Rectangle().fill(skin.hairlineColor).frame(height: 1)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let tree, tree.hasDescendants {
                        FieldIndexEyebrow(text: "Execution lineage")
                            .padding(.bottom, 13)
                        ForEach(rows) { row in
                            rowView(row)
                        }
                    } else {
                        FieldIndexEyebrow(text: "Execution lineage")
                            .padding(.bottom, 13)
                        Text("No subagents in this run.")
                            .font(.system(size: 11))
                            .foregroundStyle(FieldIndexInk.hint)
                    }
                }
                .padding(.horizontal, 13)
                .padding(.top, 14)
                .padding(.bottom, 14)
            }
            legend
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(FieldIndexInk.treePanel)
        .overlay(alignment: .leading) {
            Rectangle().fill(skin.hairlineColor).frame(width: 1)
        }
        .onAppear {
            viewModel.markSubagentPanelOpened()
        }
    }

    /// The study's `.treeTitle`: the tree mark and "Subagent tree" at left,
    /// the › collapse at right.
    private var titleStrip: some View {
        HStack {
            HStack(spacing: 7) {
                FieldIndexIconView(icon: .tree, size: 14)
                Text("Subagent tree")
                    .fontWeight(.semibold)
            }
            .font(.system(size: 13))
            .foregroundStyle(FieldIndexInk.ink)
            Spacer(minLength: 4)
            if let tree {
                SubagentPanelCounts(tree: tree, running: FieldIndexInk.ink, idle: .secondary)
                    .font(.system(size: 10, design: .monospaced))
            }
            Button {
                viewModel.setSubagentPanelVisible(false)
            } label: {
                Text("›")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(FieldIndexPalette.mutedSage)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help("Collapse subagent tree")
        }
        .padding(.horizontal, 14)
        .frame(height: FieldIndexMetrics.chromeHeight)
    }

    /// The quiet-rows filter (issue #50, above `filterThreshold` rows) in
    /// the study's quiet mono voice.
    private var filterRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.system(size: 10))
                .foregroundStyle(FieldIndexPalette.mutedSage)
            TextField("Filter idle or finished", text: $filter)
                .font(.system(size: 10, design: .monospaced))
                .textFieldStyle(.plain)
            if !filter.isEmpty {
                Button {
                    filter = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(FieldIndexPalette.mutedSage)
                }
                .buttonStyle(.plain)
                .help("Clear filter")
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 7)
    }

    @ViewBuilder
    private func rowView(_ row: SubagentTreeRow) -> some View {
        switch row {
        case let .node(node):
            FieldIndexTreeNodeRow(
                node: node,
                isActive: viewModel.selectedSubagentNode?.id == node.id,
                onSelect: { viewModel.selectSubagentNode(node.id) }
            )
        case let .quietFold(parentID, depth, _, _):
            FieldIndexTreeFoldRow(
                label: row.foldLabel ?? "",
                depth: depth,
                isExpanded: expandedFolds.contains(parentID)
            ) {
                if expandedFolds.contains(parentID) {
                    expandedFolds.remove(parentID)
                } else {
                    expandedFolds.insert(parentID)
                }
            }
        }
    }

    /// Status dot legend.
    private var legend: some View {
        HStack(spacing: 9) {
            HStack(spacing: 4) {
                Circle().fill(FieldIndexInk.live).frame(width: 7, height: 7)
                Text("running")
            }
            HStack(spacing: 4) {
                Circle().strokeBorder(Color.secondary, lineWidth: 1.5)
                    .frame(width: 7, height: 7)
                Text("idle")
            }
            HStack(spacing: 4) {
                Circle().strokeBorder(Color.secondary.opacity(0.45), lineWidth: 1.5)
                    .frame(width: 7, height: 7)
                Text("finished")
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 9, design: .monospaced))
        .foregroundStyle(FieldIndexPalette.mutedSage)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .overlay(alignment: .top) {
            Rectangle().fill(skin.hairlineColor).frame(height: 1)
        }
    }
}

/// The ruled branch indent (the study's `.branch`): one 17 pt slot per
/// ancestor level, each with its vertical hairline rail; the deepest slot
/// carries the little horizontal tick that reaches the node.
private struct FieldIndexTreeIndent: View {
    let depth: Int
    @Environment(\.fleetSkin) private var skin

    var body: some View {
        HStack(spacing: 0) {
            ForEach(0..<max(depth, 0), id: \.self) { level in
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(skin.hairlineColor)
                        .frame(width: 1)
                        .padding(.leading, 8)
                    if level == depth - 1 {
                        Rectangle()
                            .fill(skin.hairlineColor)
                            .frame(width: 7, height: 1)
                            .padding(.leading, 9)
                    }
                }
                .frame(width: 17)
                .frame(maxHeight: .infinity)
            }
        }
    }
}

/// One tree node card (`.node`): the status dot, the 12 pt semibold name,
/// the state pill; beneath, the model pill and the duration. Selected and
/// hovered rows take the moss wash.
private struct FieldIndexTreeNodeRow: View {
    let node: SubagentNode
    let isActive: Bool
    let onSelect: () -> Void
    @Environment(\.fleetSkin) private var skin
    @State private var isHovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(alignment: .center, spacing: 0) {
                FieldIndexTreeIndent(depth: node.depth)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        dot
                        Text(node.name)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(
                                node.outcome == .error
                                    ? skin.statusError
                                    : FieldIndexInk.ink
                            )
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 2)
                        statePill
                    }
                    HStack(spacing: 5) {
                        if let model = node.modelName {
                            Text(model)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(FieldIndexPalette.mutedSage)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(skin.sidebarBackground)
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        }
                        TimelineView(.periodic(from: .now, by: 5)) { context in
                            if let duration = node.duration(at: context.date) {
                                Text(DurationFormat.format(duration))
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(FieldIndexPalette.mutedSage)
                                    .monospacedDigit()
                            }
                        }
                    }
                    .padding(.leading, 13)
                }
                .padding(.vertical, 3)
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                (isActive || isHovered) ? AnyShapeStyle(skin.pinnedRowTint) : AnyShapeStyle(.clear),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(node.name)
    }

    private var dot: some View {
        let color: Color
        switch node.outcome {
        case .running: color = FieldIndexInk.live
        case .idle: color = .secondary
        case .done, .cancelled: color = Color.secondary.opacity(0.45)
        case .error: color = skin.statusError
        }
        return Group {
            if node.outcome == .running || node.outcome == .error {
                Circle().fill(color)
            } else {
                Circle().strokeBorder(color, lineWidth: 1.5)
            }
        }
        .frame(width: 7, height: 7)
        .accessibilityLabel(node.outcome.statusAccessibilityLabel)
    }

    /// The state pill (`.state`): mono 9 pt — moss on wash while running,
    /// red on a faint red ground on failure, weak on sage at rest.
    private var statePill: some View {
        let (label, foreground, background): (String, Color, Color) = {
            switch node.outcome {
            case .running:
                return ("running", skin.accent, skin.pinnedRowTint)
            case .idle:
                return ("idle", FieldIndexPalette.mutedSage, skin.sidebarBackground)
            case .done:
                return ("done", FieldIndexPalette.mutedSage, skin.sidebarBackground)
            case .cancelled:
                return ("cancelled", FieldIndexPalette.mutedSage, skin.sidebarBackground)
            case .error:
                return ("error", skin.statusError, skin.statusError.opacity(0.1))
            }
        }()
        return Text(label)
            .font(.system(size: 9, design: .monospaced))
            .foregroundStyle(foreground)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(background)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

/// The quiet fold (`.foldNode`) in the study's mono voice.
private struct FieldIndexTreeFoldRow: View {
    let label: String
    let depth: Int
    let isExpanded: Bool
    let onToggle: () -> Void
    @Environment(\.fleetSkin) private var skin

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Text(label)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(FieldIndexPalette.mutedSage)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(FieldIndexPalette.mutedSage)
        .padding(.leading, CGFloat(depth) * 17)
        .help("Show or hide idle and finished subagents")
    }
}
