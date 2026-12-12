import FleetCore
import SwiftUI

/// The Quiet Instrument subagent child pane (issues #51, #149): the main
/// pane while a tree node other than the root is selected — the
/// accent-tinted breadcrumb header, the collapsible task card above the
/// read-only transcript, or the summary page of an unloaded child, and the
/// read-only footer where the composer would be. Nothing is ever sent to a
/// child.
struct QuietInstrumentChildPaneView: View {
    let context: SkinRootContext

    private var viewModel: FleetViewModel { context.viewModel }
    private var voiceClipPlayer: VoiceClipPlayer { context.voiceClipPlayer }

    private var node: SubagentNode? { viewModel.viewedSubagentChild }
    private var path: [SubagentNode] { viewModel.viewedSubagentPath }

    var body: some View {
        if let node {
            VStack(spacing: 0) {
                QuietChildHeaderStrip(context: context, node: node, path: path)
                body(node: node)
                QuietChildFooterBar(context: context, node: node)
            }
            .background(QuietInstrumentPalette.window)
        } else {
            Text("Nothing selected")
                .font(.callout)
                .foregroundStyle(QuietInstrumentPalette.ink3)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Loaded child: live read-only transcript

    @ViewBuilder
    private func body(node: SubagentNode) -> some View {
        if node.workerLoaded {
            switch viewModel.childConnectionState {
            case .attaching:
                VStack(spacing: 10) {
                    QuietSpinner(size: 14)
                    Text("Attaching to \(node.name)…")
                        .font(.callout)
                        .foregroundStyle(QuietInstrumentPalette.ink2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            case let .error(reason):
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 22))
                        .foregroundStyle(QuietInstrumentPalette.ink4)
                    Text("Unable to attach")
                        .font(.callout)
                        .foregroundStyle(QuietInstrumentPalette.ink2)
                    Text(reason)
                        .font(.system(size: 12))
                        .foregroundStyle(QuietInstrumentPalette.ink3)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(20)

            default:
                QuietInstrumentTranscriptView(
                    entryName: node.name,
                    sessionId: node.id,
                    items: viewModel.childConversation.items,
                    itemsRevision: viewModel.childConversation.itemsRevision,
                    pendingMessages: [],
                    isWorking: viewModel.childConversation.isWorking,
                    isWaking: false,
                    voiceClipPlayer: voiceClipPlayer,
                    spawnLineStatus: viewModel.subagentOutcome(forSpawnLine:),
                    onOpenSpawnLine: viewModel.openSpawnLine,
                    leadingCardText: node.taskText,
                    focusState: context.focusState
                )
            }
        } else {
            summaryBody(node: node)
        }
    }

    // MARK: - Unloaded / finished child: summary page (fm-031)

    private func summaryBody(node: SubagentNode) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let task = node.taskText, !task.isEmpty {
                    QuietTaskCard(text: task)
                }

                if let preview = viewModel.subagentAnswerPreview(for: node) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Final answer")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(QuietInstrumentPalette.ink3)
                        Text(preview)
                            .font(.system(size: 12.5))
                            .foregroundStyle(QuietInstrumentPalette.ink2)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(QuietInstrumentPalette.code)
                            )
                    }
                } else {
                    Text("No final answer captured for this subagent.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(QuietInstrumentPalette.ink4)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
        }
    }
}

/// The child pane's header strip (issues #51, #149): the accent-tinted bar —
/// the clickable breadcrumb back to the root, the status pill, the model
/// pill, the duration and ctx caption, the read-only note, and the
/// inspector toggle.
private struct QuietChildHeaderStrip: View {
    let context: SkinRootContext
    let node: SubagentNode
    let path: [SubagentNode]

    private var viewModel: FleetViewModel { context.viewModel }

    var body: some View {
        HStack(spacing: 10) {
            if !viewModel.isSidebarVisible {
                SidebarVisibilityButton(viewModel: viewModel)
            }
            HStack(spacing: 6) {
                ForEach(Array(path.enumerated()), id: \.element.id) { index, segment in
                    if index > 0 {
                        Text("›")
                            .foregroundStyle(QuietInstrumentPalette.ink3)
                    }
                    if index == path.count - 1 {
                        Text(segment.name)
                            .fontWeight(.semibold)
                            .foregroundStyle(QuietInstrumentPalette.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Button {
                            viewModel.selectSubagentNode(segment.id)
                        } label: {
                            HStack(spacing: 3) {
                                if index == 0 {
                                    Text("‹")
                                }
                                Text(segment.name)
                            }
                            .fontWeight(.semibold)
                            .foregroundStyle(QuietInstrumentPalette.accent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        }
                        .buttonStyle(.plain)
                        .help("Show \(segment.name)")
                    }
                }
            }
            .font(.system(size: 13))

            statusPill

            if let model = node.modelName, !model.isEmpty {
                QuietPill(text: model)
            }

            TimelineView(.periodic(from: .now, by: 5)) { timeline in
                if let duration = node.duration(at: timeline.date) {
                    Text(DurationFormat.format(duration))
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(QuietInstrumentPalette.ink3)
                }
            }

            if let stats = viewModel.childContextStats {
                Text(StatusLineFormat.contextText(stats))
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(
                        stats.isWarning
                            ? QuietInstrumentPalette.amber
                            : QuietInstrumentPalette.ink3
                    )
                    .help("Context usage against the model's context window")
            }

            Spacer(minLength: 12)

            Text("read-only")
                .font(.system(size: 12))
                .foregroundStyle(QuietInstrumentPalette.ink3)

            QuietIconButton(
                systemImage: "sidebar.right",
                action: { viewModel.toggleSubagentPanel() },
                isOn: viewModel.isSubagentPanelVisible,
                help: "Subagent panel (⌥⌘I)"
            )
        }
        .padding(.leading, 18)
        .padding(.trailing, 16)
        .frame(height: 52)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(QuietInstrumentPalette.accentLine)
                .frame(height: 1)
        }
        .background(QuietInstrumentPalette.accentSoft)
    }

    @ViewBuilder
    private var statusPill: some View {
        switch node.outcome {
        case .running: QuietPill(text: "running", tone: .accent)
        case .idle: QuietPill(text: "idle")
        case .done: QuietPill(text: "done")
        case .cancelled: QuietPill(text: "cancelled")
        case .error: QuietPill(text: "error", tone: .red)
        }
    }
}

/// The child pane's footer (issue #51): the read-only notice card where the
/// composer would be, plus the child's quiet status line — its model, ctx,
/// and the root's ⑂ item.
private struct QuietChildFooterBar: View {
    let context: SkinRootContext
    let node: SubagentNode

    private var viewModel: FleetViewModel { context.viewModel }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(QuietInstrumentPalette.ink3)
                Text("Read-only — talk to the parent")
                    .font(.system(size: 12.5))
                    .foregroundStyle(QuietInstrumentPalette.ink3)
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(QuietInstrumentPalette.panel)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(QuietInstrumentPalette.line, lineWidth: 1)
            )

            HStack(spacing: 8) {
                if let model = node.modelName, !model.isEmpty {
                    Text(model)
                }
                if let stats = viewModel.childContextStats {
                    Text(StatusLineFormat.contextText(stats))
                        .monospacedDigit()
                        .foregroundStyle(
                            stats.isWarning
                                ? QuietInstrumentPalette.amber
                                : QuietInstrumentPalette.ink3
                        )
                        .help("Context usage against the model's context window")
                }
                if let info = viewModel.selectedSubagentLineInfo {
                    Button {
                        viewModel.toggleSubagentPanel()
                    } label: {
                        Text("⑂ \(info.countLabel)")
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(SubagentLinePresentation.tint(
                        info,
                        failure: QuietInstrumentPalette.red,
                        running: QuietInstrumentPalette.accent,
                        idle: QuietInstrumentPalette.ink2,
                        empty: QuietInstrumentPalette.ink3
                    ))
                    .help(SubagentLinePresentation.tooltip(info))
                }
                Spacer(minLength: 0)
            }
            .font(.system(size: 11.5))
            .foregroundStyle(QuietInstrumentPalette.ink3)
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }
}

/// The child pane's collapsible task card (issue #149): the "task prompt"
/// disclosure and the pre-wrapped task text on the code card, rendered at
/// the head of the transcript aligned with the gutter column.
struct QuietTaskCard: View {
    let text: String

    @State private var isExpanded = false
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9))
                        .foregroundStyle(QuietInstrumentPalette.ink3)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    Text("task prompt")
                        .font(.system(size: 12.5))
                        .foregroundStyle(QuietInstrumentPalette.ink2)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                Text(text)
                    .font(.system(size: 12.5))
                    .foregroundStyle(QuietInstrumentPalette.ink2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(QuietInstrumentPalette.code)
                    )
                    .padding(.top, 2)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isHovered || isExpanded ? QuietInstrumentPalette.code : Color.clear)
        )
        .onHover { isHovered = $0 }
        .frame(maxWidth: 640, alignment: .leading)
    }
}
