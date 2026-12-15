import FleetCore
import SwiftUI

/// The Quiet Instrument inspector with a shared tree layout, compact
/// status glyphs, and an outcome legend.
struct QuietInstrumentInspectorView: View {
    let context: SkinRootContext
    let placement: InspectorPlacement
    let maxTopHeight: CGFloat

    private var viewModel: FleetViewModel { context.viewModel }

    /// Parent ids whose quiet fold is expanded.
    @State private var expandedFolds: Set<String> = []
    /// Narrows the quiet rows above the layout's threshold (issue #50).
    @State private var filter = ""
    /// The row currently highlighted by keyboard cursor navigation (requirements/ui/inspector/subagent-tree.md).
    @State private var focusedRowID: String?
    /// Measured panel width for responsive row indentation and narrow-width model deferral.
    @State private var panelWidth: CGFloat = 260
    /// Measured intrinsic height of the tree rows inside the scroll view for content-adaptive top placement.
    @State private var rowsContentHeight: CGFloat = 0

    private var tree: SubagentNode? { viewModel.selectedSubagentTree }

    private var isTreeFocused: Bool {
        context.subagentTreeFocus.wrappedValue == .subagentTree
    }

    private var rows: [SubagentTreeRow] {
        guard let tree else { return [] }
        return SubagentTreeLayout.rows(
            tree: tree,
            expandedFolds: expandedFolds,
            selectedNodeID: viewModel.selectedSubagentNodeID,
            filter: SubagentTreeLayout.activeFilter(filter, in: tree)
        )
    }

    private var resolvedCursorRowID: String? {
        SubagentTreeNavigation.resolvedCursor(
            currentRowID: focusedRowID,
            selectedNodeID: viewModel.selectedSubagentNode?.id,
            in: rows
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
                    .frame(
                        maxWidth: .infinity,
                        maxHeight: placement == .top ? nil : .infinity
                    )
                    .frame(height: placement == .top ? InspectorPlacement.topEmptyHeight : nil)
                    .help("Spawned workers of this session appear here")
            }
        }
        .frame(
            maxWidth: .infinity,
            maxHeight: placement == .top ? nil : .infinity,
            alignment: .top
        )
        .background {
            GeometryReader { geo in
                QuietInstrumentPalette.panel
                    .onAppear { panelWidth = geo.size.width }
                    .onChange(of: geo.size.width) { _, newWidth in
                        panelWidth = newWidth
                    }
            }
        }
        // The panel records the open time exactly when it appears on screen
        // (issue #61), so the red failure dot clears only on a real look.
        .onAppear {
            viewModel.markSubagentPanelOpened()
        }
    }

    @ViewBuilder
    private func panelBody(tree: SubagentNode) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("⑂")
                    .foregroundStyle(QuietInstrumentPalette.accent)
                    .fontWeight(.semibold)
                Text("Subagents")
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(QuietInstrumentPalette.ink)
                Spacer(minLength: 4)
                SubagentPanelCounts(tree: tree, running: QuietInstrumentPalette.ink, idle: QuietInstrumentPalette.ink2)
                    .font(.system(size: 11))
                    .layoutPriority(1)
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

            if SubagentTreeLayout.showsFilter(in: tree) {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(QuietInstrumentPalette.ink3)
                    TextField("Filter idle or finished", text: $filter)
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
                .fixedSize(horizontal: false, vertical: true)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in
                            rowView(row)
                                .id(row.id)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 8)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                        rowsContentHeight = newHeight
                    }
                }
                .frame(maxHeight: placement == .top && rowsContentHeight > 0 ? rowsContentHeight : nil)
                .focusable(true)
                .focused(context.subagentTreeFocus, equals: .subagentTree)
                .focusEffectDisabled()
                .onKeyPress(keys: [.upArrow, .downArrow, .return]) { press in
                    let choiceModifiers: EventModifiers = [.shift, .control, .option, .command]
                    guard press.modifiers.intersection(choiceModifiers).isEmpty else { return .ignored }
                    switch press.key {
                    case .upArrow: return moveCursor(-1, proxy: proxy)
                    case .downArrow: return moveCursor(1, proxy: proxy)
                    case .return: return activateFocusedRow()
                    default: return .ignored
                    }
                }
                .onChange(of: isTreeFocused) { _, focused in
                    guard focused else { return }
                    let target = SubagentTreeNavigation.resolvedCursor(
                        currentRowID: focusedRowID,
                        selectedNodeID: viewModel.selectedSubagentNode?.id,
                        in: rows
                    )
                    focusedRowID = target
                    if let target {
                        proxy.scrollTo(target)
                    }
                }
                .onChange(of: placement) { _, _ in
                    DispatchQueue.main.async {
                        scrollActiveRowIntoView(proxy: proxy)
                    }
                }
                .onChange(of: maxTopHeight) { oldMax, newMax in
                    if placement == .top, isTreeFocused, newMax < oldMax {
                        DispatchQueue.main.async {
                            scrollActiveRowIntoView(proxy: proxy)
                        }
                    }
                }
                .onChange(of: tree.id) { _, _ in
                    focusedRowID = nil
                }
                .onChange(of: viewModel.selectedSubagentNode?.id) { _, newID in
                    focusedRowID = newID.map { "node:\($0)" }
                }
            }

            QuietHairline()

            // The same outcome vocabulary as the rows, wrapping cleanly to two rows
            // on narrow inspector widths so all five labels stay readable without truncation.
            SubagentLegendFlowLayout(horizontalSpacing: 8, verticalSpacing: 4) {
                legendItem(mark: "●", markColor: QuietInstrumentPalette.green, label: "running", outcome: .running)
                legendItem(mark: "○", markColor: QuietInstrumentPalette.ink3, label: "idle", outcome: .idle)
                legendItem(mark: "✓", markColor: QuietInstrumentPalette.ink3, label: "done", outcome: .done)
                legendItem(mark: "–", markColor: QuietInstrumentPalette.ink3, label: "cancelled", outcome: .cancelled)
                legendItem(mark: "●", markColor: QuietInstrumentPalette.red, label: "failed", outcome: .error)
            }
            .font(.system(size: 11))
            .foregroundStyle(QuietInstrumentPalette.ink3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func legendItem(
        mark: String,
        markColor: Color,
        label: String,
        outcome: SubagentOutcome
    ) -> some View {
        HStack(spacing: 3) {
            Text(mark).foregroundStyle(markColor)
            Text(label)
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .help(outcome.statusDescription)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(outcome.statusDescription)
    }

    @ViewBuilder
    private func rowView(_ row: SubagentTreeRow) -> some View {
        let isCursorFocused = isTreeFocused && resolvedCursorRowID == row.id
        switch row {
        case let .node(node, depth):
            QuietTreeNodeRow(
                node: node,
                depth: depth,
                panelWidth: panelWidth,
                isSelected: viewModel.selectedSubagentNode?.id == node.id,
                isCursorFocused: isCursorFocused,
                onSelect: {
                    focusedRowID = row.id
                    context.subagentTreeFocus.wrappedValue = .subagentTree
                    viewModel.selectSubagentNode(node.id)
                }
            )
        case let .quietFold(parentID, _, depth, _, _, isExpanded):
            QuietFoldRow(
                label: row.foldLabel ?? "",
                depth: depth,
                panelWidth: panelWidth,
                isExpanded: isExpanded,
                isCursorFocused: isCursorFocused,
                accessibilityLabel: row.foldAccessibilityLabel ?? (row.foldLabel ?? ""),
                accessibilityValue: row.foldAccessibilityValue ?? (isExpanded ? "Expanded" : "Collapsed"),
                helpText: row.foldHelp ?? "Direct idle and finished subagents.",
                onToggle: {
                    focusedRowID = row.id
                    context.subagentTreeFocus.wrappedValue = .subagentTree
                    toggleFold(parentID)
                }
            )
        }
    }

    private func moveCursor(_ delta: Int, proxy: ScrollViewProxy) -> KeyPress.Result {
        guard let next = SubagentTreeNavigation.move(
            from: focusedRowID,
            delta: delta,
            selectedNodeID: viewModel.selectedSubagentNode?.id,
            in: rows
        ) else {
            return .ignored
        }
        focusedRowID = next
        proxy.scrollTo(next)
        return .handled
    }

    private func activateFocusedRow() -> KeyPress.Result {
        guard let activation = SubagentTreeNavigation.activate(
            currentRowID: focusedRowID,
            selectedNodeID: viewModel.selectedSubagentNode?.id,
            in: rows
        ) else {
            return .ignored
        }
        switch activation {
        case let .selectNode(nodeID):
            focusedRowID = "node:\(nodeID)"
            viewModel.selectSubagentNode(nodeID)
        case let .toggleFold(parentID):
            focusedRowID = "fold:\(parentID)"
            toggleFold(parentID)
        }
        return .handled
    }

    private func scrollActiveRowIntoView(proxy: ScrollViewProxy) {
        let target: String?
        if isTreeFocused {
            target = resolvedCursorRowID
        } else {
            target = viewModel.selectedSubagentNode.map { "node:\($0.id)" }
        }
        if let target {
            proxy.scrollTo(target)
        }
    }

    private func toggleFold(_ parentID: String) {
        if expandedFolds.contains(parentID) {
            expandedFolds.remove(parentID)
        } else {
            expandedFolds.insert(parentID)
        }
    }
}

/// One tree node row with its outcome, name, model and duration.
private struct QuietTreeNodeRow: View {
    let node: SubagentNode
    let depth: Int
    let panelWidth: CGFloat
    let isSelected: Bool
    let isCursorFocused: Bool
    let onSelect: () -> Void

    @State private var isHovered = false

    private var indentWidth: CGFloat {
        let step: CGFloat = panelWidth < 230 ? 10 : 14
        return CGFloat(min(depth, 4)) * step
    }

    /// Defer the visual model chip only when remaining horizontal space after
    /// indent, padding, status mark and an unbroken >1h duration is genuinely
    /// insufficient to show both a readable name and a model chip.
    private var showsModelChip: Bool {
        guard let model = node.modelName, !model.isEmpty else { return false }
        let reserved: CGFloat = 12 + 16 + indentWidth + 14 + 66 + 15
        return (panelWidth - reserved) >= 68
    }

    var body: some View {
        HStack(spacing: 5) {
            statusMark

            nameText
                .frame(minWidth: 0, alignment: .leading)

            Spacer(minLength: 2)

            if showsModelChip, let model = node.modelName, !model.isEmpty {
                modelChip(model)
            }

            SubagentDurationLabel(node: node, fontSize: 11)
                .layoutPriority(2)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .padding(.leading, indentWidth)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(rowBackground)
        )
        .overlay {
            if isCursorFocused {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(QuietInstrumentPalette.accentLine, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .onTapGesture { onSelect() }
        .onHover { isHovered = $0 }
    }

    private var nameText: some View {
        let modelSuffix: String
        if !showsModelChip, let model = node.modelName, !model.isEmpty {
            modelSuffix = " (\(model))"
        } else {
            modelSuffix = ""
        }
        return Text(node.name)
            .font(.system(size: 12.5))
            .lineLimit(1)
            .truncationMode(.middle)
            .foregroundStyle(
                node.outcome == .error
                    ? QuietInstrumentPalette.red
                    : QuietInstrumentPalette.ink
            )
            .help("\(node.name)\(modelSuffix) — \(node.outcome.statusDescription)")
    }

    private func modelChip(_ model: String) -> some View {
        Text(model)
            .font(.system(size: 10))
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 5)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(QuietInstrumentPalette.chip)
            )
            .foregroundStyle(QuietInstrumentPalette.ink3)
            .help("Model: \(model)")
            .accessibilityLabel("Model \(model)")
    }

    private var rowBackground: Color {
        if isSelected { return QuietInstrumentPalette.selection }
        if isHovered || isCursorFocused { return QuietInstrumentPalette.hover }
        return .clear
    }

    private var statusMark: some View {
        Group {
            switch node.outcome {
            case .running:
                Circle().fill(QuietInstrumentPalette.green).frame(width: 7, height: 7)
            case .idle:
                Circle().strokeBorder(QuietInstrumentPalette.ink4, lineWidth: 1.5).frame(width: 7, height: 7)
            case .done:
                Text("✓").foregroundStyle(QuietInstrumentPalette.ink3)
            case .cancelled:
                Text("–").foregroundStyle(QuietInstrumentPalette.ink3)
            case .error:
                Circle().fill(QuietInstrumentPalette.red).frame(width: 7, height: 7)
            }
        }
        .font(.system(size: 10))
        .frame(width: 14)
        .help(node.outcome.statusDescription)
        .accessibilityLabel(node.outcome.statusAccessibilityLabel)
    }
}

private struct QuietFoldRow: View {
    let label: String
    let depth: Int
    let panelWidth: CGFloat
    let isExpanded: Bool
    let isCursorFocused: Bool
    let accessibilityLabel: String
    let accessibilityValue: String
    let helpText: String
    let onToggle: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9))
                    .foregroundStyle(QuietInstrumentPalette.ink3)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .accessibilityHidden(true)
                Text(label)
                    .font(.system(size: 11.5))
                    .foregroundStyle((isHovered || isCursorFocused) ? QuietInstrumentPalette.ink : QuietInstrumentPalette.ink3)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .padding(.leading, CGFloat(min(depth, 4)) * (panelWidth < 230 ? 10 : 14))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isCursorFocused ? QuietInstrumentPalette.hover : Color.clear)
        )
        .overlay {
            if isCursorFocused {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(QuietInstrumentPalette.accentLine, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .onHover { isHovered = $0 }
        .help(helpText)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue)
        .accessibilityHint("Expand or collapse direct idle and finished subagents")
    }
}

/// Simple left-aligned flow layout for the inspector status legend so all five
/// status labels stay unbroken on one row when wide and wrap cleanly to two
/// rows on narrow widths (200–260 pt).
private struct SubagentLegendFlowLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + horizontalSpacing + size.width > maxWidth {
                maxRowWidth = max(maxRowWidth, x)
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            if x > 0 { x += horizontalSpacing }
            x += size.width
            rowHeight = max(rowHeight, size.height)
        }
        maxRowWidth = max(maxRowWidth, x)
        let width = maxWidth.isFinite ? maxWidth : maxRowWidth
        return CGSize(width: width, height: y + rowHeight)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + horizontalSpacing + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            if x > bounds.minX { x += horizontalSpacing }
            subview.place(
                at: CGPoint(x: x, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
            x += size.width
            rowHeight = max(rowHeight, size.height)
        }
    }
}
