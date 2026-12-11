import FleetCore
import SwiftUI

/// The Atmospheric Precision subagent child view (issue #148): the
/// read-only main pane shown while a tree node below the root is selected
/// — the tinted breadcrumb header strip with the outcome pill, model,
/// duration and ctx, the collapsible task prompt, the live read-only
/// transcript (or the summary page for an unloaded / finished child), and
/// the read-only lock bar where the composer would be.
struct AtmosphericPrecisionChildView: View {
    let context: SkinRootContext

    @Environment(\.fleetSkin) private var skin

    private var viewModel: FleetViewModel { context.viewModel }

    private var node: SubagentNode? { viewModel.viewedSubagentChild }
    private var path: [SubagentNode] { viewModel.viewedSubagentPath }

    @State private var isTaskExpanded = false

    var body: some View {
        if let node {
            VStack(spacing: 0) {
                headerStrip(node: node, path: path)
                AtmosphericPrecisionHairline()
                bodyArea(node: node)
                AtmosphericPrecisionHairline()
                footerBar(node: node)
            }
        } else {
            ContentUnavailableView("Nothing selected", systemImage: "message")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Header strip

    private func headerStrip(node: SubagentNode, path: [SubagentNode]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if !viewModel.isSidebarVisible {
                    SidebarVisibilityButton(viewModel: viewModel)
                }
                breadcrumb(path: path)
                Spacer(minLength: 10)
                Button {
                    viewModel.selectSubagentNode(nil)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.left")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Return to root")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        AtmosphericPrecisionPalette.surfaceElevated,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(AtmosphericPrecisionPalette.hairlineStrong, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                    .modifier(AtmosphericPrecisionHoverFill(
                        fill: AtmosphericPrecisionPalette.surfaceHover,
                        resting: AtmosphericPrecisionPalette.textPrimary,
                        hovered: AtmosphericPrecisionPalette.textPrimary,
                        cornerRadius: 7
                    ))
                }
                .buttonStyle(.plain)
                .help("Back to the root conversation (Cmd+[)")
            }
            metaRow(node: node)
            taskDisclosure(node: node)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(AtmosphericPrecisionPalette.childBannerFill)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(AtmosphericPrecisionPalette.childBannerBorder)
                .frame(height: 1)
        }
    }

    /// `root › child › grandchild`; every earlier segment is clickable and
    /// selects that node (issue #51).
    private func breadcrumb(path: [SubagentNode]) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(path.enumerated()), id: \.element.id) { index, segment in
                if index > 0 {
                    Text("›")
                        .foregroundStyle(AtmosphericPrecisionPalette.textQuaternary)
                }
                if index == path.count - 1 {
                    Text(segment.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(AtmosphericPrecisionPalette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Button {
                        viewModel.selectSubagentNode(segment.id)
                    } label: {
                        Text(segment.name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                            .modifier(AtmosphericPrecisionHoverFill(
                                fill: AtmosphericPrecisionPalette.accentSoft,
                                resting: skin.accent,
                                hovered: skin.accent,
                                cornerRadius: 5
                            ))
                    }
                    .buttonStyle(.plain)
                    .help("Show \(segment.name)")
                }
            }
        }
    }

    private func metaRow(node: SubagentNode) -> some View {
        HStack(spacing: 8) {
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
            }
            TimelineView(.periodic(from: .now, by: 5)) { timeline in
                if let duration = node.duration(at: timeline.date) {
                    Text("duration \(DurationFormat.format(duration))")
                        .font(.system(size: 11, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
                }
            }
            if let stats = viewModel.childContextStats {
                Text(StatusLineFormat.contextText(stats))
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(
                        stats.isWarning
                            ? AtmosphericPrecisionPalette.amber
                            : AtmosphericPrecisionPalette.textSecondary
                    )
                    .help("Context usage against the model's context window")
            }
        }
    }

    /// The collapsible task prompt (issue #51): the spawn task as the
    /// roster row reports it.
    private func taskDisclosure(node: SubagentNode) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                isTaskExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isTaskExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
                    Text("task prompt")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    AtmosphericPrecisionPalette.surfaceSubtle,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(AtmosphericPrecisionPalette.hairline, lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isTaskExpanded {
                if let task = node.taskText, !task.isEmpty {
                    Text(task)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            AtmosphericPrecisionPalette.surfaceSubtle,
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(AtmosphericPrecisionPalette.hairline, lineWidth: 1)
                        )
                } else {
                    Text("No task text reported by the daemon.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(AtmosphericPrecisionPalette.textQuaternary)
                }
            }
        }
    }

    // MARK: - Body

    @ViewBuilder
    private func bodyArea(node: SubagentNode) -> some View {
        if node.workerLoaded {
            switch viewModel.childConnectionState {
            case .attaching:
                VStack(spacing: 10) {
                    AtmosphericPrecisionSpinner()
                    Text("Attaching to \(node.name)…")
                        .font(.system(size: 13))
                        .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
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
                AtmosphericPrecisionTranscript(
                    entryName: node.name,
                    sessionId: node.id,
                    items: viewModel.childConversation.items,
                    itemsRevision: viewModel.childConversation.itemsRevision,
                    pendingMessages: [],
                    isWorking: viewModel.childConversation.isWorking,
                    isWaking: false,
                    voiceClipPlayer: context.voiceClipPlayer,
                    spawnLineStatus: viewModel.subagentOutcome(forSpawnLine:),
                    onOpenSpawnLine: viewModel.openSpawnLine
                )
            }
        } else {
            summaryPage(node: node)
        }
    }

    /// The unloaded / finished child's summary page (fm-031): the outcome
    /// heading, the task text, and the final-answer preview — no wake, no
    /// load button.
    private func summaryPage(node: SubagentNode) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label(outcomeHeading(node), systemImage: outcomeIcon(node))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(
                        node.outcome == .error ? skin.statusError : AtmosphericPrecisionPalette.textPrimary
                    )

                summarySection(
                    title: "Task",
                    text: node.taskText,
                    empty: "No task text reported by the daemon."
                )

                if let preview = viewModel.subagentAnswerPreview(for: node) {
                    summarySection(title: "Final answer", text: preview, empty: "")
                } else {
                    Text("No final answer captured for this subagent.")
                        .font(.system(size: 13))
                        .foregroundStyle(AtmosphericPrecisionPalette.textQuaternary)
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
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
            if let text, !text.isEmpty {
                Text(text)
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        AtmosphericPrecisionPalette.surfaceSubtle,
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(AtmosphericPrecisionPalette.hairline, lineWidth: 1)
                    )
            } else {
                Text(empty)
                    .font(.system(size: 13))
                    .foregroundStyle(AtmosphericPrecisionPalette.textQuaternary)
            }
        }
    }

    // MARK: - Footer

    /// The read-only lock bar where the composer would be, plus the child's
    /// model / ctx readout and the root tree's ⑂ toggle.
    private func footerBar(node: SubagentNode) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "lock.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
                Text("Read-only — talk to the parent")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
                Spacer(minLength: 0)
                Button {
                    viewModel.selectSubagentNode(nil)
                } label: {
                    Text("Return to parent")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            AtmosphericPrecisionPalette.surfaceElevated,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(AtmosphericPrecisionPalette.hairlineStrong, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                        .modifier(AtmosphericPrecisionHoverFill(
                            fill: AtmosphericPrecisionPalette.surfaceHover,
                            resting: AtmosphericPrecisionPalette.textPrimary,
                            hovered: AtmosphericPrecisionPalette.textPrimary,
                            cornerRadius: 7
                        ))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(
                AtmosphericPrecisionPalette.surfaceSubtle,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(AtmosphericPrecisionPalette.hairline, lineWidth: 1)
            )

            HStack(spacing: 8) {
                if let model = node.modelName {
                    Text(model)
                }
                if let stats = viewModel.childContextStats {
                    Text(StatusLineFormat.contextText(stats))
                        .monospacedDigit()
                        .foregroundStyle(
                            stats.isWarning
                                ? AtmosphericPrecisionPalette.amber
                                : AtmosphericPrecisionPalette.textTertiary
                        )
                        .help("Context usage against the model's context window")
                }
                if let info = viewModel.selectedSubagentLineInfo {
                    Button {
                        viewModel.toggleSubagentPanel()
                    } label: {
                        Text("⑂ \(info.displayCount)")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(SubagentLinePresentation.tint(
                        info,
                        failure: skin.statusError,
                        running: skin.accent,
                        idle: AtmosphericPrecisionPalette.textSecondary,
                        empty: AtmosphericPrecisionPalette.textTertiary
                    ))
                    .help(SubagentLinePresentation.tooltip(info))
                }
                Spacer(minLength: 0)
            }
            .font(.system(size: 11.5))
            .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }
}
