import FleetCore
import SwiftUI

/// The subagent tree panel (issue #50, product.md P10): the trailing column
/// on the right of the main window showing the selected root's subagent
/// tree, built from roster rows only. Running and idle nodes come first,
/// error nodes always stay visible (red), finished nodes fold into
/// "+ N finished" (newest first, with a filter field above 20 finished
/// rows). The selected node is never folded away. Arrows move the tree
/// selection, Return selects, and the selected child shows in the main pane
/// (issue #51).
struct SubagentPanelView: View {
    @Environment(\.fleetSkin) private var skin
    let viewModel: FleetViewModel

    /// Parent ids whose "+ N finished" fold is expanded.
    @State private var expandedFolds: Set<String> = []
    /// Narrows the finished rows when the tree has more than
    /// `SubagentTreeLayout.filterThreshold` of them.
    @State private var filter = ""

    private var tree: SubagentNode? {
        viewModel.selectedSubagentTree
    }

    private var rows: [SubagentTreeRow] {
        guard let tree else { return [] }
        return SubagentTreeLayout.rows(
            tree: tree,
            expandedFolds: expandedFolds,
            selectedNodeID: viewModel.selectedSubagentNodeID,
            filter: filter
        )
    }

    private var selectionBinding: Binding<String?> {
        Binding(
            get: { viewModel.selectedSubagentNode?.id },
            set: { viewModel.selectSubagentNode($0) }
        )
    }

    var body: some View {
        Group {
            if let tree, tree.hasDescendants {
                panelBody(tree: tree)
            } else {
                // A root without children, or one the roster does not list:
                // "No subagents" (issue #50).
                ContentUnavailableView(
                    "No subagents",
                    systemImage: "circle.dashed",
                    description: Text("Spawned workers of this session appear here.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // The panel's surface (issue #133): Classic keeps it transparent
        // over the window chrome; a skin paints it here.
        .background(skin.subagentPanelBackground)
    }

    @ViewBuilder
    private func panelBody(tree: SubagentNode) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Subagents")
                    .font(.headline)
                Spacer(minLength: 4)
                if !tree.runningDescendants.isEmpty {
                    Text("\(tree.runningDescendants.count) running")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 6)

            // The filter field appears above 20 finished rows (issue #50).
            if tree.finishedDescendants.count > SubagentTreeLayout.filterThreshold {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .foregroundStyle(.secondary)
                    TextField("Filter finished", text: $filter)
                        .controlSize(.small)
                    if !filter.isEmpty {
                        Button {
                            filter = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Clear filter")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }

            SkinHairline()

            TimelineView(.periodic(from: .now, by: 5)) { context in
                List(selection: selectionBinding) {
                    ForEach(rows) { row in
                        treeRow(row, now: context.date)
                    }
                }
                .listStyle(.plain)
                // Issue #136: Classic keeps the plain list's own backing;
                // a skin hides it so the panel's painted surface (applied
                // below the whole panel) shows through the rows.
                .scrollContentBackground(skin.id == .classic ? .automatic : .hidden)
                // Issue #50: arrows move the tree selection (the List's
                // native behavior once it has focus); Return selects. The
                // selected child shows in the main pane (issue #51), so
                // Return keeps the current selection.
                .onKeyPress(.return) {
                    if let id = viewModel.selectedSubagentNode?.id {
                        viewModel.selectSubagentNode(id)
                    }
                    return .handled
                }
            }
        }
        // The panel records the open time exactly when it appears on screen
        // (issue #61): a window narrower than the minimum width never shows
        // it, so the flag flip alone must not clear the red dot.
        .onAppear {
            viewModel.markSubagentPanelOpened()
        }
    }

    private func toggleFold(_ parentID: String) {
        if expandedFolds.contains(parentID) {
            expandedFolds.remove(parentID)
        } else {
            expandedFolds.insert(parentID)
        }
    }

    /// One tree row (issue #70): the row view is built once; only node rows
    /// carry a selection tag. The tag must be the plain node id (String),
    /// not an optional: a List bound to `String?` matches row tags against
    /// the non-optional wrapped type, so optional tags never match and
    /// clicks select nothing (issue #67; the sidebar's rows tag the plain
    /// String key and work).
    @ViewBuilder
    private func treeRow(_ row: SubagentTreeRow, now: Date) -> some View {
        let content = SubagentTreeRowView(
            row: row,
            now: now,
            onToggleFold: toggleFold
        )
        if let node = row.node {
            content.tag(node.id)
        } else {
            content
        }
    }
}

/// One row of the panel (issue #50): a tree node (status dot — filled or
/// hollow for the worker axis, red for errors — name middle-truncated,
/// short model, duration) or the "+ N finished" fold.
private struct SubagentTreeRowView: View {
    let row: SubagentTreeRow
    let now: Date
    let onToggleFold: (String) -> Void

    var body: some View {
        switch row {
        case let .node(node):
            SubagentTreeNodeRow(node: node, now: now)
        case let .finishedFold(parentID, count):
            Button {
                onToggleFold(parentID)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("+ \(count) finished")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
            }
            // `.plain` buttons inside List rows never receive the click on
            // macOS (the row's cell view swallows it), so the fold could not
            // be toggled; `.borderless` works and is what the sidebar's
            // in-row buttons already use (issue #67, verified by probe).
            .buttonStyle(.borderless)
            .padding(.leading, 12)
            .help("Show the finished subagents, newest first")
        }
    }
}

private struct SubagentTreeNodeRow: View {
    @Environment(\.fleetSkin) private var skin
    let node: SubagentNode
    let now: Date

    var body: some View {
        HStack(spacing: 6) {
            SubagentStatusDotView(outcome: node.outcome, workerLoaded: node.workerLoaded)
            Text(node.name)
                .lineLimit(1)
                // Long worker names keep their head and tail (issue #50).
                .truncationMode(.middle)
                .foregroundStyle(node.outcome == .error ? skin.statusError : Color.primary)
            Spacer(minLength: 4)
            if let model = node.modelName {
                Text(model)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let duration = node.duration(at: now) {
                Text(DurationFormat.format(duration))
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.leading, CGFloat(node.depth) * 14)
        .padding(.vertical, 2)
    }
}

/// The two-axis status dot (issue #50): color carries the outcome (green
/// running, secondary idle/finished, red error), fill carries the worker
/// (filled = loaded, hollow = unloaded).
struct SubagentStatusDotView: View {
    @Environment(\.fleetSkin) private var skin
    let outcome: SubagentOutcome
    let workerLoaded: Bool

    private var color: Color {
        switch outcome {
        case .running: return skin.statusOnline
        case .idle: return .secondary
        case .done, .cancelled: return .secondary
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
