import FleetCore
import SwiftUI

/// The Ember & Graphite subagent tree panel (issue #150): the design's fleet
/// gauge — the uppercase mono head with the live count and close button, the
/// nested tree rows with their guide rules, two-axis status dots, model
/// capsules and durations, the "+ N finished" folds, and the root row the
/// conversation returns to. Row clicks select a node; the selected child
/// shows in the conversation pane's read-only view (issue #51).
struct EmberGraphiteTreePanel: View {
    let viewModel: FleetViewModel

    /// Parent ids whose "+ N finished" fold is expanded.
    @State private var expandedFolds: Set<String> = []
    /// Narrows the finished rows above the filter threshold.
    @State private var filter = ""

    private var tree: SubagentNode? {
        viewModel.selectedSubagentTree
    }

    private var descendantCount: Int {
        tree.map { $0.runningDescendants.count + $0.finishedDescendants.count } ?? 0
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Subagents")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(0.7)
                    .foregroundStyle(EmberGraphitePalette.faint)
                Text("(\(descendantCount))")
                    .font(.system(size: 11))
                    .foregroundStyle(EmberGraphitePalette.faint)
                Spacer(minLength: 4)
                if let running = tree?.runningDescendants, !running.isEmpty {
                    Text("\(running.count) running")
                        .font(EmberGraphitePalette.mono(10))
                        .foregroundStyle(EmberGraphitePalette.green)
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

            if let tree, tree.finishedDescendants.count > SubagentTreeLayout.filterThreshold {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(EmberGraphitePalette.faint)
                    TextField("Filter finished", text: $filter)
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
                        EmberGraphiteTreeNodeColumn(
                            node: tree,
                            selectedID: viewModel.selectedSubagentNodeID,
                            expandedFolds: expandedFolds,
                            filter: filter,
                            now: timeline.date,
                            onSelect: { viewModel.selectSubagentNode($0) },
                            onToggleFold: toggleFold
                        )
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
}

/// One subtree of the panel: its node row, then the nested children column
/// with the guide rule, mirroring the shared layout's ordering (running and
/// idle children first, errors always visible, finished children folded,
/// newest first once expanded; the selected node never folded away).
private struct EmberGraphiteTreeNodeColumn: View {
    let node: SubagentNode
    let selectedID: String?
    let expandedFolds: Set<String>
    let filter: String
    let now: Date
    let onSelect: (String) -> Void
    let onToggleFold: (String) -> Void

    private var needle: String {
        filter.trimmingCharacters(in: .whitespaces).lowercased()
    }

    private var isFoldExpanded: Bool {
        !needle.isEmpty || expandedFolds.contains(node.id)
    }

    /// The children this subtree renders below its node row.
    private var visibleChildren: [SubagentNode] {
        let active = node.childNodes.filter { $0.outcome == .running || $0.outcome == .idle }
        let failed = node.childNodes.filter { $0.outcome == .error }
        let finished = node.childNodes
            .filter { $0.outcome == .done || $0.outcome == .cancelled }
            .sorted { lhs, rhs in
                switch (lhs.createdAt, rhs.createdAt) {
                case let (x?, y?): return x > y
                case (nil, _?): return false
                case (_?, nil): return true
                default: return lhs.id < rhs.id
                }
            }
        var children = active + failed
        if isFoldExpanded {
            for child in finished where needle.isEmpty || child.name.lowercased().contains(needle) {
                children.append(child)
            }
        }
        return children
    }

    private var hiddenFinishedCount: Int {
        let finished = node.childNodes.filter { $0.outcome == .done || $0.outcome == .cancelled }
        guard !isFoldExpanded else { return 0 }
        if needle.isEmpty { return finished.count }
        return finished.filter { $0.name.lowercased().contains(needle) }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            EmberGraphiteTreeNodeRow(
                node: node,
                isSelected: selectedID == node.id,
                isRoot: node.depth == 0,
                now: now,
                onSelect: onSelect
            )

            let children = visibleChildren
            let foldCount = hiddenFinishedCount
            if !children.isEmpty || foldCount > 0 {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(children) { child in
                        EmberGraphiteTreeNodeColumn(
                            node: child,
                            selectedID: selectedID,
                            expandedFolds: expandedFolds,
                            filter: filter,
                            now: now,
                            onSelect: onSelect,
                            onToggleFold: onToggleFold
                        )
                    }
                    if foldCount > 0 {
                        foldRow(count: foldCount)
                    }
                }
                .padding(.leading, 8)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(EmberGraphitePalette.hairlineStrong)
                        .frame(width: 1)
                        .padding(.vertical, 2)
                }
                .padding(.leading, 13)
            }
        }
    }

    /// The "+ N finished" fold row.
    private func foldRow(count: Int) -> some View {
        Button {
            onToggleFold(node.id)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8))
                    .foregroundStyle(EmberGraphitePalette.accent)
                    .rotationEffect(.degrees(isFoldExpanded ? 90 : 0))
                Text("+ \(count) finished")
                    .font(EmberGraphitePalette.mono(11.5))
                    .foregroundStyle(EmberGraphitePalette.faint)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show the finished subagents, newest first")
    }
}

/// One tree node row: the two-axis status dot, the name (the root's carries
/// a dim `· root` suffix), the loaded/unloaded marker, and the meta line
/// with the model capsule and the outcome / duration.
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
                statusDot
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
                if !isRoot {
                    loadedDot
                }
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

    /// The two-axis status dot: color carries the outcome, fill the worker.
    @ViewBuilder
    private var statusDot: some View {
        let color: Color = {
            switch node.outcome {
            case .running: return EmberGraphitePalette.green
            case .idle: return EmberGraphitePalette.faint
            case .done, .cancelled: return EmberGraphitePalette.accent
            case .error: return EmberGraphitePalette.red
            }
        }()
        if node.outcome == .running {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
                .shadow(color: color.opacity(0.5), radius: 2.5)
        } else if node.outcome == .idle {
            Circle()
                .strokeBorder(color, lineWidth: 1.5)
                .frame(width: 8, height: 8)
        } else {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
        }
    }

    /// The loaded / unloaded marker: a filled ember dot or a hollow ring.
    @ViewBuilder
    private var loadedDot: some View {
        if node.workerLoaded {
            Circle()
                .fill(EmberGraphitePalette.accent)
                .frame(width: 6, height: 6)
        } else {
            Circle()
                .strokeBorder(EmberGraphitePalette.faint, lineWidth: 1)
                .frame(width: 6, height: 6)
        }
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
                EmberGraphiteStatusDot(isOnline: node.outcome == .running)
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
