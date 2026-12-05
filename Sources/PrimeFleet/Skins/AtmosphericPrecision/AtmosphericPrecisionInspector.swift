import FleetCore
import SwiftUI

/// The Atmospheric Precision subagent tree panel (issue #148): the bespoke
/// trailing inspector — the ⑂ header with the descendant count badge and a
/// close button, then the tree rendered as indented two-line cards (the
/// two-axis status dot, name, live duration; the outcome pill and model
/// pill below), with elbow connectors on the nested rows, the dashed
/// "+ N finished" fold, and the filter field above 20 finished rows. Row
/// layout and fold logic are the shared `SubagentTreeLayout`.
struct AtmosphericPrecisionInspector: View {
    let context: SkinRootContext

    @Environment(\.fleetSkin) private var skin

    private var viewModel: FleetViewModel { context.viewModel }

    private var tree: SubagentNode? { viewModel.selectedSubagentTree }

    @State private var expandedFolds: Set<String> = []
    @State private var filter = ""
    @State private var hoveredNodeID: String?

    private var rows: [SubagentTreeRow] {
        guard let tree else { return [] }
        return SubagentTreeLayout.rows(
            tree: tree,
            expandedFolds: expandedFolds,
            selectedNodeID: viewModel.selectedSubagentNodeID,
            filter: filter
        )
    }

    var body: some View {
        Group {
            if let tree, tree.hasDescendants {
                VStack(spacing: 0) {
                    header(tree: tree)
                    if tree.finishedDescendants.count > SubagentTreeLayout.filterThreshold {
                        filterField
                    }
                    AtmosphericPrecisionHairline()
                    TimelineView(.periodic(from: .now, by: 5)) { timeline in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(rows) { row in
                                    rowView(row, now: timeline.date)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 10)
                        }
                    }
                }
            } else {
                ContentUnavailableView(
                    "No subagents",
                    systemImage: "circle.dashed",
                    description: Text("Spawned workers of this session appear here.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(AtmosphericPrecisionPalette.inspectorBackground)
        .onAppear {
            viewModel.markSubagentPanelOpened()
        }
    }

    // MARK: - Header

    private func header(tree: SubagentNode) -> some View {
        HStack {
            HStack(spacing: 6) {
                Text("⑂")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(skin.accent)
                Text("Subagent Tree")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(AtmosphericPrecisionPalette.textPrimary)
                Text("\(tree.descendants.count)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .monospacedDigit()
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(AtmosphericPrecisionPalette.surfaceSubtle))
                    .overlay(Capsule().strokeBorder(AtmosphericPrecisionPalette.hairline, lineWidth: 1))
                    .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
            }
            Spacer(minLength: 4)
            Button {
                viewModel.setSubagentPanelVisible(false)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .modifier(AtmosphericPrecisionHoverFill(
                        fill: AtmosphericPrecisionPalette.rowHover,
                        resting: AtmosphericPrecisionPalette.textSecondary,
                        hovered: AtmosphericPrecisionPalette.textPrimary,
                        cornerRadius: 5
                    ))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Hide panel (Cmd+Option+I)")
        }
        .padding(.horizontal, 12)
        .padding(.top, 11)
        .padding(.bottom, 9)
    }

    // MARK: - Filter field

    private var filterField: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.system(size: 11))
                .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
            TextField("Filter finished", text: $filter)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
            if !filter.isEmpty {
                Button {
                    filter = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
                .help("Clear filter")
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

    // MARK: - Rows

    @ViewBuilder
    private func rowView(_ row: SubagentTreeRow, now: Date) -> some View {
        switch row {
        case let .node(node):
            nodeCard(node, now: now)
        case let .finishedFold(parentID, count):
            foldButton(parentID: parentID, count: count)
        }
    }

    /// One tree node card: the depth indent and elbow connector, the
    /// two-axis dot, the name (crimson on errors), the live duration, and
    /// the outcome + model pills below. A tap selects the node — the same
    /// action as the Classic panel's list row.
    private func nodeCard(_ node: SubagentNode, now: Date) -> some View {
        let isSelected = viewModel.selectedSubagentNode?.id == node.id
        return Button {
            viewModel.selectSubagentNode(node.id)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    AtmosphericPrecisionTreeDot(outcome: node.outcome, workerLoaded: node.workerLoaded)
                    Text(node.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(
                            node.outcome == .error
                                ? skin.statusError
                                : AtmosphericPrecisionPalette.textPrimary
                        )
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                    if let duration = node.duration(at: now) {
                        Text(DurationFormat.format(duration))
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
                    }
                }
                HStack(spacing: 6) {
                    AtmosphericPrecisionOutcomePill(outcome: node.outcome)
                    if let model = node.modelName {
                        Text(model)
                            .font(.system(size: 10, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(
                                AtmosphericPrecisionPalette.surfaceSubtle,
                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(AtmosphericPrecisionPalette.hairline, lineWidth: 1)
                            )
                            .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
                            .lineLimit(1)
                    }
                }
                .padding(.leading, 14)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, CGFloat(node.depth) * 14)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(nodeFill(node: node, isSelected: isSelected))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    isSelected
                        ? AtmosphericPrecisionPalette.childBannerBorder
                        : Color.clear,
                    lineWidth: 1
                )
        )
        .overlay(alignment: .topLeading) {
            // The elbow connector of a nested row: a small L joining the
            // row to its parent's column (depth 0 = the root, no elbow).
            if node.depth > 0 {
                AtmosphericPrecisionElbowConnector()
                    .padding(.leading, -9)
            }
        }
        .onHover { hovering in hoveredNodeID = hovering ? node.id : nil }
        .help("Open \(node.name)")
    }

    private func nodeFill(node: SubagentNode, isSelected: Bool) -> Color {
        if isSelected { return AtmosphericPrecisionPalette.rowSelected }
        if hoveredNodeID == node.id { return AtmosphericPrecisionPalette.rowHover }
        return .clear
    }

    /// The dashed "+ N finished" fold (issue #50): toggles one parent's
    /// finished children, newest first once expanded.
    private func foldButton(parentID: String, count: Int) -> some View {
        let isExpanded = expandedFolds.contains(parentID)
        return Button {
            if expandedFolds.contains(parentID) {
                expandedFolds.remove(parentID)
            } else {
                expandedFolds.insert(parentID)
            }
        } label: {
            HStack {
                Text("\(isExpanded ? "▾" : "+") \(count) finished")
                    .font(.system(size: 11.5, weight: .medium))
                Spacer(minLength: 4)
                Text(isExpanded ? "hide" : "show")
                    .font(.system(size: 10.5))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .modifier(AtmosphericPrecisionHoverFill(
                fill: AtmosphericPrecisionPalette.rowHover,
                resting: AtmosphericPrecisionPalette.textTertiary,
                hovered: AtmosphericPrecisionPalette.textPrimary,
                cornerRadius: 8
            ))
        }
        .buttonStyle(.plain)
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    AtmosphericPrecisionPalette.hairlineStrong,
                    style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                )
        )
        .padding(.leading, 14)
        .padding(.top, 3)
        .help("Show the finished subagents, newest first")
    }
}

/// The tree's two-axis status dot (issue #50): color carries the outcome
/// (emerald running, slate idle / finished, crimson error), fill carries
/// the worker (filled = loaded, hollow = unloaded).
struct AtmosphericPrecisionTreeDot: View {
    @Environment(\.fleetSkin) private var skin
    let outcome: SubagentOutcome
    let workerLoaded: Bool

    private var color: Color {
        switch outcome {
        case .running: return AtmosphericPrecisionPalette.green
        case .idle: return AtmosphericPrecisionPalette.textTertiary
        case .done, .cancelled: return AtmosphericPrecisionPalette.textTertiary
        case .error: return skin.statusError
        }
    }

    var body: some View {
        Circle()
            .stroke(color, lineWidth: 1.5)
            .background(Circle().fill(workerLoaded ? color : Color.clear))
            .frame(width: 8, height: 8)
            .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        let worker = workerLoaded ? "loaded" : "unloaded"
        switch outcome {
        case .running: return "Running, \(worker)"
        case .idle: return "Idle, \(worker)"
        case .done: return "Done"
        case .cancelled: return "Cancelled"
        case .error: return "Failed, \(worker)"
        }
    }
}

/// The elbow connector of a nested tree row: an L-shaped hairline joining
/// the row's leading edge to its parent's column.
private struct AtmosphericPrecisionElbowConnector: View {
    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 0, y: 0))
            path.addLine(to: CGPoint(x: 0, y: 11))
            path.addLine(to: CGPoint(x: 8, y: 11))
        }
        .stroke(
            AtmosphericPrecisionPalette.hairlineStrong,
            style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round)
        )
        .frame(width: 8, height: 11)
    }
}
