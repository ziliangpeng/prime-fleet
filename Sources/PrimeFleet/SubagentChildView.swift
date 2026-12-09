import FleetCore
import SwiftUI

/// The main pane's subagent child view (issue #51, requirements/product.md
/// P10): shown instead of the root conversation while a tree node other
/// than the root is selected. A child whose worker is loaded renders its
/// live transcript read-only — attached only while it is viewed, detached
/// on leaving; the composer is replaced by "Read-only — talk to the
/// parent". An unloaded or finished child shows the summary page only
/// (task, status, model, duration, final answer preview; no wake, no load
/// button — fm-031). Both modes share the tinted header strip: clickable
/// breadcrumb (root › child › grandchild), status, model, duration, ctx and
/// the collapsible task prompt.
struct SubagentChildView: View {
    let viewModel: FleetViewModel
    /// The app-level shared single-clip voice player (issue #131): passed
    /// down to the child transcript, same instance as the root transcript.
    let voiceClipPlayer: VoiceClipPlayer
    /// The active skin's tokens (issue #133): status colors, accent and the
    /// header strip's tint.
    @Environment(\.fleetSkin) private var skin

    @State private var isTaskExpanded = false

    private var node: SubagentNode? {
        viewModel.viewedSubagentChild
    }

    private var path: [SubagentNode] {
        viewModel.viewedSubagentPath
    }

    var body: some View {
        if let node {
            VStack(spacing: 0) {
                ChildHeaderStrip(
                    viewModel: viewModel,
                    node: node,
                    path: path,
                    isTaskExpanded: $isTaskExpanded
                )
                Divider()
                if node.workerLoaded {
                    loadedBody(node: node)
                } else {
                    summaryBody(node: node)
                }
                Divider()
                ChildFooterBar(viewModel: viewModel, node: node)
            }
        } else {
            ContentUnavailableView("Nothing selected", systemImage: "message")
        }
    }

    // MARK: - Loaded child: live read-only transcript

    @ViewBuilder
    private func loadedBody(node: SubagentNode) -> some View {
        switch viewModel.childConnectionState {
        case .attaching:
            VStack(spacing: 10) {
                ProgressView()
                Text("Attaching to \(node.name)…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case let .error(reason):
            ContentUnavailableView {
                Label("Unable to attach", systemImage: "exclamationmark.triangle")
            } description: {
                Text(reason)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        default:
            ConversationTranscriptList(
                entryName: node.name,
                sessionId: node.id,
                items: viewModel.childConversation.items,
                itemsRevision: viewModel.childConversation.itemsRevision,
                pendingMessages: [],
                isWorking: viewModel.childConversation.isWorking,
                isWaking: false,
                voiceClipPlayer: voiceClipPlayer,
                // A child's own transcript can carry spawn lines for its
                // children (grandchildren of the root); the root's tree and
                // the same Open action serve them (issue #52).
                spawnLineStatus: viewModel.subagentOutcome(forSpawnLine:),
                onOpenSpawnLine: viewModel.openSpawnLine
            )
        }
    }

    // MARK: - Unloaded / finished child: summary page (fm-031)

    private func summaryBody(node: SubagentNode) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label(outcomeHeading(node), systemImage: outcomeIcon(node))
                    .font(.headline)
                    .foregroundStyle(node.outcome == .error ? skin.statusError : Color.primary)

                summarySection(
                    title: "Task",
                    text: node.taskText,
                    empty: "No task text reported by the daemon."
                )

                if let preview = viewModel.subagentAnswerPreview(for: node) {
                    summarySection(title: "Final answer", text: preview, empty: "")
                } else {
                    // fm-031: no wake, no load button — the missing preview
                    // just states itself.
                    Text("No final answer captured for this subagent.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func outcomeHeading(_ node: SubagentNode) -> String {
        switch node.outcome {
        case .running: return "Running"
        case .idle: return "Idle"
        case .done: return "Finished"
        case .cancelled: return "Cancelled"
        case .error: return "Failed"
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

    @ViewBuilder
    private func summarySection(title: String, text: String?, empty: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if let text, !text.isEmpty {
                Text(text)
                    .font(.callout)
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            } else {
                Text(empty)
                    .font(.callout)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

// MARK: - Header strip

/// The tinted header strip shared by both child-view modes (issue #51):
/// breadcrumb, status, model, duration, ctx, and the collapsible task
/// prompt.
private struct ChildHeaderStrip: View {
    @Environment(\.fleetSkin) private var skin
    let viewModel: FleetViewModel
    let node: SubagentNode
    let path: [SubagentNode]
    @Binding var isTaskExpanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            breadcrumb
            HStack(spacing: 12) {
                HStack(spacing: 5) {
                    SubagentStatusDotView(outcome: node.outcome, workerLoaded: node.workerLoaded)
                    Text(outcomeLabel)
                        .font(.caption)
                        .foregroundStyle(node.outcome == .error ? skin.statusError : Color.secondary)
                }
                if let model = node.modelName {
                    Text(model)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                TimelineView(.periodic(from: .now, by: 5)) { context in
                    if let duration = node.duration(at: context.date) {
                        Text(DurationFormat.format(duration))
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                if let stats = viewModel.childContextStats {
                    Text(StatusLineFormat.contextText(stats))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(stats.isWarning ? skin.statusWarning : Color.secondary)
                        .help("Context usage against the model's context window")
                }
                Spacer(minLength: 0)
            }
            taskDisclosure
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(skin.childHeaderTint)
    }

    /// root › child › grandchild; every earlier segment is clickable and
    /// selects that node (issue #51).
    private var breadcrumb: some View {
        HStack(spacing: 4) {
            if !viewModel.isSidebarVisible {
                SidebarVisibilityButton(viewModel: viewModel)
            }
            ForEach(Array(path.enumerated()), id: \.element.id) { index, segment in
                if index > 0 {
                    Text("›")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                if index == path.count - 1 {
                    Text(segment.name)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Button {
                        viewModel.selectSubagentNode(segment.id)
                    } label: {
                        Text(segment.name)
                            .font(.headline)
                            .foregroundStyle(skin.accent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.plain)
                    .help("Show \(segment.name)")
                }
            }
        }
    }

    private var outcomeLabel: String {
        switch node.outcome {
        case .running: return "running"
        case .idle: return "idle"
        case .done: return "finished"
        case .cancelled: return "cancelled"
        case .error: return "failed"
        }
    }

    /// The collapsible task prompt (issue #51): the spawn task as the roster
    /// row reports it (`firstMessage`).
    @ViewBuilder
    private var taskDisclosure: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                isTaskExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isTaskExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                    Text("task")
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            if isTaskExpanded {
                if let task = node.taskText, !task.isEmpty {
                    Text(task)
                        .font(.callout)
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                } else {
                    Text("No task text reported by the daemon.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }
}

// MARK: - Footer

/// The child view's bottom bar (issue #51): the read-only notice where the
/// composer would be, plus the child's status line — its model and ctx, and
/// the ⑂ item of the root's tree (opening the panel never takes focus).
private struct ChildFooterBar: View {
    @Environment(\.fleetSkin) private var skin
    let viewModel: FleetViewModel
    let node: SubagentNode

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Read-only — talk to the parent")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))

            HStack(spacing: 8) {
                if let model = node.modelName {
                    Text(model)
                }
                if let stats = viewModel.childContextStats {
                    Text(StatusLineFormat.contextText(stats))
                        .monospacedDigit()
                        .foregroundStyle(stats.isWarning ? skin.statusWarning : Color.secondary)
                        .help("Context usage against the model's context window")
                }
                if let info = viewModel.selectedSubagentLineInfo {
                    Button {
                        viewModel.toggleSubagentPanel()
                    } label: {
                        Text("⑂ \(info.runningCount)")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(
                        info.hasUnopenedFailure
                            ? skin.statusError
                            : info.runningCount > 0 ? skin.accent : Color.secondary
                    )
                    .help(subagentsTooltip(info))
                }
                Spacer(minLength: 0)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func subagentsTooltip(_ info: SubagentLineInfo) -> String {
        var lines: [String] = []
        if !info.runningNames.isEmpty {
            lines.append("Running: " + info.runningNames.joined(separator: ", "))
        }
        if info.hasUnopenedFailure {
            lines.append("A subagent failed")
        }
        lines.append("Show the subagent tree (Cmd+Option+I)")
        return lines.joined(separator: "\n")
    }
}

/// The one-line notice after a viewed child disappeared from the roster and
/// the view fell back to its parent (issue #51).
struct ChildFallbackNoticeView: View {
    @Environment(\.fleetSkin) private var skin
    let notice: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(skin.statusWarning)
                .font(.caption)
            Text(notice)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer()
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(skin.statusWarning.opacity(0.08))
    }
}
