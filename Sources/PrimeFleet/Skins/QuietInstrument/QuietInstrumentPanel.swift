import FleetCore
import SwiftUI

/// The Quiet Instrument subagent inspector (issue #149): the panel column —
/// the 52 pt header with the ⑂ mark and the live count pill, the bespoke
/// tree rows (status glyph, loaded dot, name, model chip, duration), the
/// "+ N finished" folds, the filter field above 20 finished rows (issue
/// #50), and the legend footer. Row selection drives the main pane's child
/// view (issue #51); opening the panel clears the red failure dot (issue
/// #61).
struct QuietInstrumentInspectorView: View {
    let context: SkinRootContext

    private var viewModel: FleetViewModel { context.viewModel }

    /// Parent ids whose "+ N finished" fold is expanded.
    @State private var expandedFolds: Set<String> = []
    /// Narrows the finished rows above the layout's threshold (issue #50).
    @State private var filter = ""

    private var tree: SubagentNode? { viewModel.selectedSubagentTree }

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
                panelBody(tree: tree)
            } else {
                Text("No subagents")
                    .font(.system(size: 12.5))
                    .foregroundStyle(QuietInstrumentPalette.ink3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .help("Spawned workers of this session appear here")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(QuietInstrumentPalette.panel)
        // The panel records the open time exactly when it appears on screen
        // (issue #61), so the red failure dot clears only on a real look.
        .onAppear {
            viewModel.markSubagentPanelOpened()
        }
    }

    @ViewBuilder
    private func panelBody(tree: SubagentNode) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("⑂")
                    .foregroundStyle(QuietInstrumentPalette.accent)
                    .fontWeight(.semibold)
                Text("Subagents")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(QuietInstrumentPalette.ink)
                Spacer(minLength: 4)
                QuietPill(text: countLabel(tree))
                QuietIconButton(
                    systemImage: "xmark",
                    action: { viewModel.toggleSubagentPanel() },
                    help: "Hide (⌥⌘I)",
                    size: 11
                )
            }
            .padding(.horizontal, 10)
            .frame(height: 52)
            .overlay(alignment: .bottom) { QuietHairline() }

            if tree.finishedDescendants.count > SubagentTreeLayout.filterThreshold {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(QuietInstrumentPalette.ink3)
                    TextField("Filter finished", text: $filter)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(QuietInstrumentPalette.ink)
                    if !filter.isEmpty {
                        Button {
                            filter = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(QuietInstrumentPalette.ink3)
                        }
                        .buttonStyle(.plain)
                        .help("Clear filter")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }

            TimelineView(.periodic(from: .now, by: 5)) { timeline in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in
                            rowView(row, now: timeline.date)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 8)
                }
            }

            QuietHairline()

            // The legend footer (issue #149): the two axes the tree's dots
            // and glyphs encode.
            HStack(spacing: 5) {
                Text("● loaded  ○ unloaded · ◐ running ◌ idle ✓ done ✕ error")
                    .font(.system(size: 11))
                    .foregroundStyle(QuietInstrumentPalette.ink3)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    /// The header's count pill: the live readout — running first, failures
    /// flagged, otherwise the finished total.
    private func countLabel(_ tree: SubagentNode) -> String {
        let running = tree.runningDescendants.count
        let failed = tree.errorDescendants.count
        if running > 0 || failed > 0 {
            var parts = [String]()
            if running > 0 { parts.append("\(running) running") }
            if failed > 0 { parts.append("\(failed) failed") }
            return parts.joined(separator: " · ")
        }
        return "\(tree.finishedDescendants.count)"
    }

    @ViewBuilder
    private func rowView(_ row: SubagentTreeRow, now: Date) -> some View {
        switch row {
        case let .node(node):
            QuietTreeNodeRow(
                node: node,
                isSelected: viewModel.selectedSubagentNode?.id == node.id,
                now: now,
                onSelect: { viewModel.selectSubagentNode(node.id) }
            )
        case let .finishedFold(parentID, count):
            QuietFinishedFoldRow(
                parentID: parentID,
                count: count,
                depth: foldDepth(row),
                isExpanded: expandedFolds.contains(parentID),
                onToggle: { toggleFold(parentID) }
            )
        }
    }

    private func foldDepth(_ row: SubagentTreeRow) -> Int {
        // The fold sits one level under its parent; the layout's rows do not
        // carry the fold's depth, so it is derived from the selected tree's
        // shape via the parent's own depth.
        guard case let .finishedFold(parentID, _) = row,
            let tree,
            let parent = tree.descendants.first(where: { $0.id == parentID })
        else { return 0 }
        return parent.depth + 1
    }

    private func toggleFold(_ parentID: String) {
        if expandedFolds.contains(parentID) {
            expandedFolds.remove(parentID)
        } else {
            expandedFolds.insert(parentID)
        }
    }
}

/// One tree node row (issues #50, #149): the status glyph (◐ running in the
/// accent, ◌ idle, ✓ done in green, ✕ error in red), the worker-loaded dot,
/// the middle-truncated name, the model chip and the duration, on a 7 pt
/// hover-washed row with the accent-soft selection wash.
private struct QuietTreeNodeRow: View {
    let node: SubagentNode
    let isSelected: Bool
    let now: Date
    let onSelect: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            Text(Self.statusGlyph(node.outcome))
                .font(.system(size: 10))
                .frame(width: 14)
                .foregroundStyle(Self.statusColor(node.outcome))

            loadedDot

            Text(node.name)
                .font(.system(size: 12.5))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(
                    node.outcome == .error
                        ? QuietInstrumentPalette.red
                        : QuietInstrumentPalette.ink
                )

            Spacer(minLength: 4)

            if let model = node.modelName, !model.isEmpty {
                Text(model)
                    .font(.system(size: 10))
                    .lineLimit(1)
                    .padding(.horizontal, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(QuietInstrumentPalette.chip)
                    )
                    .foregroundStyle(QuietInstrumentPalette.ink3)
            }

            if let duration = node.duration(at: now) {
                Text(DurationFormat.format(duration))
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(QuietInstrumentPalette.ink3)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .padding(.leading, CGFloat(node.depth) * 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(rowBackground)
        )
        .onTapGesture { onSelect() }
        .onHover { isHovered = $0 }
        .help(node.name)
    }

    private var rowBackground: Color {
        if isSelected { return QuietInstrumentPalette.selection }
        if isHovered { return QuietInstrumentPalette.hover }
        return .clear
    }

    /// The worker axis: a filled green dot while the row has a live worker,
    /// a hollow ink-4 ring otherwise.
    @ViewBuilder
    private var loadedDot: some View {
        if node.workerLoaded {
            Circle()
                .fill(QuietInstrumentPalette.green)
                .frame(width: 6, height: 6)
                .help("loaded")
        } else {
            Circle()
                .stroke(QuietInstrumentPalette.ink4, lineWidth: 1.2)
                .frame(width: 6, height: 6)
                .help("unloaded")
        }
    }

    private static func statusGlyph(_ outcome: SubagentOutcome) -> String {
        switch outcome {
        case .running: return "◐"
        case .idle: return "◌"
        case .done: return "✓"
        case .cancelled: return "–"
        case .error: return "✕"
        }
    }

    private static func statusColor(_ outcome: SubagentOutcome) -> Color {
        switch outcome {
        case .running: return QuietInstrumentPalette.accent
        case .idle, .cancelled: return QuietInstrumentPalette.ink3
        case .done: return QuietInstrumentPalette.green
        case .error: return QuietInstrumentPalette.red
        }
    }
}

/// The "+ N finished" fold row (issues #50, #149).
private struct QuietFinishedFoldRow: View {
    let parentID: String
    let count: Int
    let depth: Int
    let isExpanded: Bool
    let onToggle: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9))
                    .foregroundStyle(QuietInstrumentPalette.ink3)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Text("+ \(count) finished")
                    .font(.system(size: 11.5))
                    .foregroundStyle(isHovered ? QuietInstrumentPalette.ink : QuietInstrumentPalette.ink3)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .padding(.leading, CGFloat(depth) * 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Show the finished subagents, newest first")
    }
}
