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
                if let notice = viewModel.botLinkNotice {
                    ChildFallbackNoticeView(notice: notice, onDismiss: viewModel.clearBotLinkNotice)
                    QuietHairline()
                }
                if let notice = viewModel.childViewNotice {
                    ChildFallbackNoticeView(notice: notice, onDismiss: viewModel.clearChildViewNotice)
                    QuietHairline()
                }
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
            switch ChildConnectionPresentation.presenting(
                state: viewModel.childConnectionState,
                itemsEmpty: viewModel.childConversation.items.isEmpty
            ) {
            case .attaching:
                VStack(spacing: 10) {
                    QuietSpinner(size: 14)
                    Text("Attaching to \(node.name)…")
                        .font(.callout)
                        .foregroundStyle(QuietInstrumentPalette.ink2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            case let .errorEmpty(reason):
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
                    Button("Retry") { viewModel.retryChildAttach() }
                        .buttonStyle(.plain)
                        .foregroundStyle(QuietInstrumentPalette.accent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(20)

            case .transcript, .reconnectingBanner, .errorBanner:
                // One arm keeps a single identity for the transcript across
                // attached ↔ reconnecting ↔ error-with-items transitions
                // (the banner is a sibling above it, like the root's
                // statusBanner): separate arms would rebuild the view and
                // lose its window, follow and disclosure state (#344).
                VStack(spacing: 0) {
                    childStatusBanner()
                    childTranscript(node: node)
                }
            }
        } else {
            summaryBody(node: node)
        }
    }

    /// The live read-only transcript of the viewed loaded child (issue #51).
    private func childTranscript(node: SubagentNode) -> some View {
        QuietInstrumentTranscriptView(
            entryName: node.name,
            sessionId: node.id,
            items: viewModel.childConversation.items,
            itemsRevision: viewModel.childConversation.itemsRevision,
            pendingMessages: [],
            isWorking: viewModel.childConversation.isWorking,
            isWaking: false,
            voiceClipPlayer: voiceClipPlayer,
            spawnLineStatus: { viewModel.subagentOutcome(forSpawnLine: $0, under: node) },
            onOpenSpawnLine: { viewModel.openSpawnLine($0, under: node) },
            leadingCardText: node.taskText,
            focusState: context.focusState,
            rebirthDialog: context.rebirthDialog
        )
    }

    /// The connection banner above the kept transcript, if any (#344):
    /// the reconnecting strip, or the attach-failure strip with Retry.
    /// No banner while attached — EmptyView keeps the transcript's place.
    @ViewBuilder
    private func childStatusBanner() -> some View {
        switch ChildConnectionPresentation.presenting(
            state: viewModel.childConnectionState,
            itemsEmpty: viewModel.childConversation.items.isEmpty
        ) {
        case let .reconnectingBanner(reason):
            childReconnectingBanner(reason)
        case let .errorBanner(reason):
            childErrorBanner(reason)
        default:
            EmptyView()
        }
    }

    /// The slim amber reconnecting banner above the kept transcript (#344),
    /// the same form as the root conversation's status banner.
    @ViewBuilder
    private func childReconnectingBanner(_ reason: String) -> some View {
        HStack(spacing: 8) {
            QuietSpinner()
            Text(reason)
                .font(.system(size: 12))
                .foregroundStyle(QuietInstrumentPalette.ink2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 6)
        .background(QuietInstrumentPalette.amberSoft)
        QuietHairline()
    }

    /// The slim amber attach-failure banner with a Retry button above the
    /// kept transcript (#344), the same form as the root's error banner.
    @ViewBuilder
    private func childErrorBanner(_ reason: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(QuietInstrumentPalette.amber)
            Text(reason)
                .font(.system(size: 12))
                .foregroundStyle(QuietInstrumentPalette.ink2)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button("Retry") {
                viewModel.retryChildAttach()
            }
            .buttonStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(QuietInstrumentPalette.accent)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 6)
        .background(QuietInstrumentPalette.amberSoft)
        QuietHairline()
    }

    // MARK: - Unloaded / finished child: summary page (fm-031)

    private func summaryBody(node: SubagentNode) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let task = node.taskText, !task.isEmpty {
                    // The summary page shows the full task card (issue
                    // #457); the loaded-child transcript keeps the
                    // collapsed default. The card's disclosure state is
                    // keyed per child: without the id, SwiftUI keeps the
                    // card's @State across a switch between two unloaded
                    // children, so collapsing one would carry into the
                    // next (issue #457).
                    QuietTaskCard(text: task, initiallyExpanded: true)
                        .id(node.id)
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

    @State private var headerWidth: CGFloat = 0

    private var viewModel: FleetViewModel { context.viewModel }

    /// Minimum width where a single-row header still leaves genuine room for a
    /// clickable root/leaf breadcrumb alongside all present metadata (sidebar
    /// toggle, model pill, >1h duration, optional context stats, and read-only).
    private var requiredSingleRowWidth: CGFloat {
        var needed: CGFloat = 30 + 210 + 54 + 68 + 58 + 26 + 56
        if !viewModel.isSidebarVisible { needed += 36 }
        if let model = node.modelName, !model.isEmpty {
            needed += min(130, CGFloat(model.count) * 7 + 20)
        }
        if viewModel.childContextStats != nil {
            needed += 145
        }
        return needed
    }

    var body: some View {
        Group {
            if headerWidth < requiredSingleRowWidth {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        if !viewModel.isSidebarVisible {
                            SidebarVisibilityButton(viewModel: viewModel)
                        }
                        breadcrumbView
                            .layoutPriority(1)
                        Spacer(minLength: 6)
                        statusPill
                        inspectorToggleButton
                    }
                    HStack(spacing: 8) {
                        SubagentDurationLabel(node: node, fontSize: 12)
                            .layoutPriority(2)
                        if let model = node.modelName, !model.isEmpty {
                            modelPill(model)
                        }
                        if let stats = viewModel.childContextStats {
                            contextStatsView(stats)
                        }
                        Spacer(minLength: 4)
                        readOnlyLabel
                    }
                }
                .padding(.vertical, 6)
            } else {
                HStack(spacing: 8) {
                    if !viewModel.isSidebarVisible {
                        SidebarVisibilityButton(viewModel: viewModel)
                    }
                    breadcrumbView
                        .layoutPriority(1)
                    statusPill
                    if let model = node.modelName, !model.isEmpty {
                        modelPill(model)
                            .layoutPriority(2)
                    }
                    SubagentDurationLabel(node: node, fontSize: 12)
                        .layoutPriority(3)
                    if let stats = viewModel.childContextStats {
                        contextStatsView(stats)
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(2)
                    }
                    Spacer(minLength: 4)
                    readOnlyLabel
                    inspectorToggleButton
                }
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 14)
        .frame(minHeight: 52)
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { headerWidth = geo.size.width }
                    .onChange(of: geo.size.width) { _, newWidth in
                        headerWidth = newWidth
                    }
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(QuietInstrumentPalette.accentLine)
                .frame(height: 1)
        }
        .background(QuietInstrumentPalette.accentSoft)
    }

    private var breadcrumbView: some View {
        HStack(spacing: 6) {
            ForEach(Array(path.enumerated()), id: \.element.id) { index, segment in
                if index > 0 {
                    Text("›")
                        .foregroundStyle(QuietInstrumentPalette.ink3)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if index == path.count - 1 {
                    Text(segment.name)
                        .fontWeight(.semibold)
                        .foregroundStyle(QuietInstrumentPalette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(1)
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
                    .layoutPriority(index == 0 ? 1 : 0)
                }
            }
        }
        .font(.system(size: 13))
    }

    private func modelPill(_ model: String) -> some View {
        QuietPill(text: model)
            .truncationMode(.tail)
            .help("Model: \(model)")
            .accessibilityLabel("Model \(model)")
    }

    private func contextStatsView(_ stats: ContextStats) -> some View {
        Text(StatusLineFormat.contextText(stats))
            .font(.system(size: 12))
            .monospacedDigit()
            .lineLimit(1)
            .truncationMode(.tail)
            .foregroundStyle(
                stats.isWarning
                    ? QuietInstrumentPalette.amber
                    : QuietInstrumentPalette.ink3
            )
            .help("Context usage against the model's context window")
    }

    private var readOnlyLabel: some View {
        Text("read-only")
            .font(.system(size: 12))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(QuietInstrumentPalette.ink3)
    }

    private var inspectorToggleButton: some View {
        QuietIconButton(
            systemImage: "sidebar.right",
            action: { viewModel.toggleSubagentPanel() },
            isOn: viewModel.isSubagentPanelVisible,
            help: "Subagent panel (⌥⌘I)"
        )
    }

    private var statusPill: some View {
        Group {
            switch node.outcome {
            case .running: QuietPill(text: "running", tone: .accent)
            case .idle: QuietPill(text: "idle")
            case .done: QuietPill(text: "done")
            case .cancelled: QuietPill(text: "cancelled")
            case .error: QuietPill(text: "failed", tone: .red)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .help(node.outcome.statusDescription)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(node.outcome.statusAccessibilityLabel)
    }
}

/// The child pane's footer (issue #51): the read-only notice card where the
/// composer would be, plus the child's quiet status line — its model, ctx,
/// the root's ⑂ item, and, when it has active jobs, its own ⏱ heartbeats
/// readout (issue #421).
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
                if !viewModel.childHeartbeatJobs.isEmpty {
                    // The viewed child's own heartbeats (issue #421),
                    // read-only: same label convention as the root's ⏱
                    // item, no popover.
                    Text("⏱ \(StatusLineFormat.heartbeatLabel(viewModel.childHeartbeatJobs))")
                        .foregroundStyle(QuietInstrumentPalette.accent)
                        .help("Active heartbeats — read-only")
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
    /// Whether the card starts expanded (issue #457): true on the
    /// unloaded-child summary page, whose requirement shows the full task
    /// card; the transcript card keeps the collapsed default.
    var initiallyExpanded: Bool = false

    @State private var isExpanded: Bool
    @State private var isHovered = false

    init(text: String, initiallyExpanded: Bool = false) {
        self.text = text
        self.initiallyExpanded = initiallyExpanded
        _isExpanded = State(initialValue: initiallyExpanded)
    }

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
