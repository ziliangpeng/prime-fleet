import FleetCore
import SwiftUI

/// The Ember & Graphite tree shows the shared row layout with nested guide
/// rules, model capsules and durations.
struct EmberGraphiteTreePanel: View {
    let viewModel: FleetViewModel

    /// Parent ids whose quiet fold is expanded.
    @State private var expandedFolds: Set<String> = []
    /// Narrows the quiet rows above the filter threshold.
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
            filter: SubagentTreeLayout.activeFilter(filter, in: tree)
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Subagents")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(0.7)
                    .foregroundStyle(EmberGraphitePalette.faint)
                Spacer(minLength: 4)
                if let tree {
                    SubagentPanelCounts(tree: tree, running: EmberGraphitePalette.green, idle: EmberGraphitePalette.dim)
                        .font(EmberGraphitePalette.mono(10))
                }
                Button {
                    viewModel.setSubagentPanelVisible(false)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10))
                        .foregroundStyle(EmberGraphitePalette.faint)
                        .frame(width: 20, height: 20)
                        .background(
                            RoundedRectangle(cornerRadius: 5).fill(Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .help("Collapse (Cmd+Option+I)")
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 6)

            if let tree, SubagentTreeLayout.showsFilter(in: tree) {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(EmberGraphitePalette.faint)
                    TextField("Filter idle or finished", text: $filter)
                        .font(.system(size: 11.5))
                        .foregroundStyle(EmberGraphitePalette.dim)
                        .textFieldStyle(.plain)
                    if !filter.isEmpty {
                        Button {
                            filter = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(EmberGraphitePalette.faint)
                        }
                        .buttonStyle(.plain)
                        .help("Clear filter")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }

            if let tree, tree.hasDescendants {
                TimelineView(.periodic(from: .now, by: 5)) { timeline in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(rows) { row in
                                treeRow(row, now: timeline.date)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.top, 2)
                        .padding(.bottom, 10)
                    }
                }
            } else {
                VStack(spacing: 6) {
                    Text("No subagents")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(EmberGraphitePalette.dim)
                    Text("Spawned workers of this session appear here.")
                        .font(.system(size: 11))
                        .foregroundStyle(EmberGraphitePalette.faint)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, 40)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(EmberGraphitePalette.panel)
        .overlay(alignment: .leading) {
            EmberGraphiteRule()
        }
        // The panel records the open time exactly when it appears on screen
        // (issue #61): the flag flip alone must not clear the red dot.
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

    private func treeRow(_ row: SubagentTreeRow, now: Date) -> some View {
        HStack(spacing: 0) {
            ForEach(0..<row.depth, id: \.self) { _ in
                Rectangle()
                    .fill(EmberGraphitePalette.hairlineStrong)
                    .frame(width: 1)
                    .frame(width: 13, alignment: .leading)
                    .accessibilityHidden(true)
            }
            switch row {
            case let .node(node):
                EmberGraphiteTreeNodeRow(
                    node: node,
                    isSelected: viewModel.selectedSubagentNodeID == node.id,
                    isRoot: node.depth == 0,
                    now: now,
                    onSelect: { viewModel.selectSubagentNode($0) }
                )
            case let .quietFold(parentID, _, _, _):
                foldRow(parentID: parentID, label: row.foldLabel ?? "")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func foldRow(parentID: String, label: String) -> some View {
        Button {
            toggleFold(parentID)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8))
                    .foregroundStyle(EmberGraphitePalette.accent)
                    .rotationEffect(.degrees(expandedFolds.contains(parentID) ? 90 : 0))
                Text(label)
                    .font(EmberGraphitePalette.mono(11.5))
                    .foregroundStyle(EmberGraphitePalette.faint)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show or hide idle and finished subagents")
    }
}

/// One tree node row: outcome, name, model and duration.
private struct EmberGraphiteTreeNodeRow: View {
    let node: SubagentNode
    let isSelected: Bool
    let isRoot: Bool
    let now: Date
    let onSelect: (String) -> Void

    @State private var isHovered = false

    private var rowBackground: Color {
        if isSelected { return EmberGraphitePalette.selection }
        if isHovered { return EmberGraphitePalette.hairline }
        return .clear
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                EmberGraphiteSubagentDot(outcome: node.outcome)
                Text(isRoot ? "\(node.name) · root" : node.name)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(
                        node.outcome == .error
                            ? EmberGraphitePalette.red
                            : (isRoot || isSelected)
                                ? EmberGraphitePalette.text
                                : EmberGraphitePalette.dim
                    )
                Spacer(minLength: 2)
            }
            HStack(spacing: 6) {
                if let model = node.modelName {
                    Text(model)
                        .font(EmberGraphitePalette.mono(9.5))
                        .foregroundStyle(EmberGraphitePalette.faint)
                        .padding(.horizontal, 4)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .strokeBorder(EmberGraphitePalette.hairlineStrong, lineWidth: 1)
                        )
                }
                Text(metaLabel)
                    .font(EmberGraphitePalette.mono(10))
                    .foregroundStyle(metaColor)
            }
            .padding(.leading, 14)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7).fill(rowBackground))
        .contentShape(Rectangle())
        .onTapGesture { onSelect(node.id) }
        .onHover { isHovered = $0 }
        .help(isRoot ? "Return to the root conversation" : "Open \(node.name)")
    }

    private var outcomeLabel: String {
        switch node.outcome {
        case .running: return "running"
        case .idle: return "idle"
        case .done: return "done"
        case .cancelled: return "cancelled"
        case .error: return "error"
        }
    }

    private var metaLabel: String {
        if let duration = node.duration(at: now) {
            let text = DurationFormat.format(duration)
            switch node.outcome {
            case .done, .cancelled, .error:
                return "\(outcomeLabel) · \(text)"
            default:
                return text
            }
        }
        return outcomeLabel
    }

    private var metaColor: Color {
        node.outcome == .error ? EmberGraphitePalette.red : EmberGraphitePalette.faint
    }
}

private struct EmberGraphiteSubagentDot: View {
    let outcome: SubagentOutcome

    var body: some View {
        Group {
            switch outcome {
            case .running:
                Circle()
                    .fill(EmberGraphitePalette.green)
                    .shadow(color: EmberGraphitePalette.green.opacity(0.5), radius: 2.5)
            case .idle:
                Circle().strokeBorder(EmberGraphitePalette.faint, lineWidth: 1.5)
            case .done, .cancelled:
                Circle().strokeBorder(EmberGraphitePalette.faint.opacity(0.45), lineWidth: 1.5)
            case .error:
                Circle().fill(EmberGraphitePalette.red)
            }
        }
        .frame(width: 8, height: 8)
        .accessibilityLabel(outcome.statusAccessibilityLabel)
    }
}

/// The Ember & Graphite subagent child view (issue #51 in this skin's
/// geometry, issue #150): the read-only pane that replaces the conversation
/// while a tree node other than the root is selected — the ember-washed
/// breadcrumb strip, the meta chips (status, model, duration, ctx), the
/// collapsible task card, the child's live transcript (a loaded worker) or
/// its summary (an unloaded or finished child), and the read-only footer.
struct EmberGraphiteChildView: View {
    let viewModel: FleetViewModel
    /// The app-level shared single-clip voice player, for the child
    /// transcript's clip bubbles.
    let voiceClipPlayer: VoiceClipPlayer

    @State private var isTaskExpanded = false

    private var node: SubagentNode? {
        viewModel.viewedSubagentChild
    }

    private var path: [SubagentNode] {
        viewModel.viewedSubagentPath
    }

    var body: some View {
        if let node {
            GeometryReader { geo in
                VStack(spacing: 0) {
                    if let notice = viewModel.childViewNotice {
                        noticeBanner(notice)
                    }
                    breadcrumbStrip
                    metaStrip(node)
                    bodyPane(node, paneWidth: geo.size.width)
                    EmberGraphiteRule()
                    Text("Read-only — talk to the parent")
                        .font(.system(size: 11.5))
                        .italic()
                        .foregroundStyle(EmberGraphitePalette.faint)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(EmberGraphitePalette.hairline)
                }
            }
        } else {
            Text("Nothing selected")
                .font(.system(size: 12))
                .foregroundStyle(EmberGraphitePalette.faint)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Strips

    /// The inline fallback notice (issue #51): a dismissible amber strip.
    @ViewBuilder
    private func noticeBanner(_ notice: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(EmberGraphitePalette.accent)
            Text(notice)
                .font(.system(size: 11))
                .foregroundStyle(EmberGraphitePalette.dim)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button("Dismiss") {
                viewModel.clearChildViewNotice()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11))
            .foregroundStyle(EmberGraphitePalette.accent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(EmberGraphitePalette.pinnedWash)
        EmberGraphiteRule()
    }

    /// `root › child › grandchild`: every earlier segment is clickable and
    /// selects that node; the last is the bold ember leaf.
    @ViewBuilder
    private var breadcrumbStrip: some View {
        HStack(spacing: 8) {
            if !viewModel.isSidebarVisible {
                SidebarVisibilityButton(viewModel: viewModel)
            }
            HStack(spacing: 4) {
                ForEach(Array(path.enumerated()), id: \.element.id) { index, segment in
                    if index > 0 {
                        Text("›")
                            .font(.system(size: 12))
                            .foregroundStyle(EmberGraphitePalette.faint)
                    }
                    if index == path.count - 1 {
                        Text(segment.name)
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(EmberGraphitePalette.accent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Button {
                            viewModel.selectSubagentNode(segment.id)
                        } label: {
                            Text(segment.name)
                                .font(.system(size: 12, weight: index == 0 ? .regular : .semibold))
                                .foregroundStyle(EmberGraphitePalette.faint)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .buttonStyle(.plain)
                        .help("Show \(segment.name)")
                    }
                }
            }
            Text("read-only subagent view")
                .font(EmberGraphitePalette.mono(10.5))
                .foregroundStyle(EmberGraphitePalette.faint)
            Spacer(minLength: 8)
            Button {
                if let rootID = path.first?.id {
                    viewModel.selectSubagentNode(rootID)
                }
            } label: {
                Text("⌫ Return to root")
                    .font(.system(size: 11.5))
                    .foregroundStyle(EmberGraphitePalette.blue)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(EmberGraphitePalette.window)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(EmberGraphitePalette.hairlineStrong, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .help("Show the root conversation (Cmd+[ walks one level up)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(EmberGraphitePalette.pinnedWash)
        EmberGraphiteRule()
    }

    /// The meta chips: status, model, duration, context.
    private func metaStrip(_ node: SubagentNode) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                EmberGraphiteSubagentDot(outcome: node.outcome)
                Text(outcomeLabel(node))
                    .foregroundStyle(node.outcome == .error ? EmberGraphitePalette.red : EmberGraphitePalette.dim)
            }
            if let model = node.modelName {
                chip("model \(model)")
            }
            TimelineView(.periodic(from: .now, by: 5)) { timeline in
                if let duration = node.duration(at: timeline.date) {
                    chip(DurationFormat.format(duration))
                }
            }
            if let stats = viewModel.childContextStats {
                chip(StatusLineFormat.contextText(stats))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func chip(_ text: String) -> some View {
        Text(text)
            .font(EmberGraphitePalette.mono(11))
            .foregroundStyle(EmberGraphitePalette.dim)
            .padding(.horizontal, 9)
            .padding(.vertical, 2)
            .background(
                Capsule().strokeBorder(EmberGraphitePalette.hairlineStrong, lineWidth: 1)
            )
    }

    private func outcomeLabel(_ node: SubagentNode) -> String {
        switch node.outcome {
        case .running: return "running"
        case .idle: return "idle"
        case .done: return "finished"
        case .cancelled: return "cancelled"
        case .error: return "failed"
        }
    }

    // MARK: - Body

    @ViewBuilder
    private func bodyPane(_ node: SubagentNode, paneWidth: CGFloat) -> some View {
        if node.workerLoaded {
            switch viewModel.childConnectionState {
            case .attaching:
                VStack(spacing: 12) {
                    EmberGraphiteSpinner()
                    Text("Attaching to \(node.name)…")
                        .font(.system(size: 12))
                        .foregroundStyle(EmberGraphitePalette.dim)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case let .error(reason):
                VStack(spacing: 10) {
                    Text("Unable to attach")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(EmberGraphitePalette.red)
                    Text(reason)
                        .font(.system(size: 12))
                        .foregroundStyle(EmberGraphitePalette.dim)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            default:
                VStack(spacing: 0) {
                    taskCard(node)
                    EmberGraphiteTranscriptList(
                        paneWidth: paneWidth,
                        sessionId: node.id,
                        items: viewModel.childConversation.items,
                        itemsRevision: viewModel.childConversation.itemsRevision,
                        pendingMessages: [],
                        isWorking: viewModel.childConversation.isWorking,
                        isWaking: false,
                        voiceClipPlayer: voiceClipPlayer,
                        spawnLineStatus: viewModel.subagentOutcome(forSpawnLine:),
                        onOpenSpawnLine: viewModel.openSpawnLine
                    )
                }
            }
        } else {
            summaryPane(node)
        }
    }

    /// The collapsible spawn-task card above the child transcript.
    @ViewBuilder
    private func taskCard(_ node: SubagentNode) -> some View {
        if let taskText = node.taskText, !taskText.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    isTaskExpanded.toggle()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9))
                            .foregroundStyle(EmberGraphitePalette.accent)
                            .rotationEffect(.degrees(isTaskExpanded ? 90 : 0))
                        Text("task prompt")
                            .font(EmberGraphitePalette.mono(11.5))
                            .foregroundStyle(EmberGraphitePalette.dim)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if isTaskExpanded {
                    Text(taskText)
                        .font(.system(size: 12))
                        .foregroundStyle(EmberGraphitePalette.dim)
                        .textSelection(.enabled)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .background(EmberGraphitePalette.hairline.opacity(0.5))
            .overlay(alignment: .bottom) {
                EmberGraphiteRule()
            }
        }
    }

    /// The unloaded / finished child's summary page: outcome heading, the
    /// task text, and the final answer preview (fm-031: no wake, no load).
    private func summaryPane(_ node: SubagentNode) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 6) {
                    Image(systemName: outcomeIcon(node))
                        .font(.system(size: 14))
                    Text(outcomeLabel(node))
                        .font(.system(size: 14, weight: .semibold))
                }
                .foregroundStyle(node.outcome == .error ? EmberGraphitePalette.red : EmberGraphitePalette.text)

                summarySection(title: "Task", text: node.taskText) {
                    "No task text reported by the daemon."
                }
                if let preview = viewModel.subagentAnswerPreview(for: node) {
                    summarySection(title: "Final answer", text: preview) { "" }
                } else {
                    Text("No final answer captured for this subagent.")
                        .font(.system(size: 12))
                        .foregroundStyle(EmberGraphitePalette.faint)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func summarySection(
        title: String,
        text: String?,
        empty emptyText: @escaping () -> String
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.system(size: 10.5, weight: .bold))
                .tracking(0.7)
                .foregroundStyle(EmberGraphitePalette.faint)
            if let text, !text.isEmpty {
                Text(text)
                    .font(.system(size: 12))
                    .foregroundStyle(EmberGraphitePalette.dim)
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(EmberGraphitePalette.hairline)
                    )
            } else {
                Text(emptyText())
                    .font(.system(size: 12))
                    .foregroundStyle(EmberGraphitePalette.faint)
            }
        }
    }

    private func outcomeIcon(_ node: SubagentNode) -> String {
        switch node.outcome {
        case .running: return "play.circle"
        case .idle: return "moon.circle"
        case .done: return "checkmark.circle"
        case .cancelled: return "minus.circle"
        case .error: return "exclamationmark.triangle"
        }
    }
}
