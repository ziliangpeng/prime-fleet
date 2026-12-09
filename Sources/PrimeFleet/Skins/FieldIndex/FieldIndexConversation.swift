import FleetCore
import SwiftUI

/// The Field Index conversation pane (issue #147): the study's `.center`
/// column — the topline strip (kind › root name, pin and panel actions),
/// the deep-forest bookplate banner with its routing drawing, the wake and
/// connection strips, the ledger transcript, and the composer dock. The
/// subagent child view replaces the pane's middle while a child is viewed.
struct FieldIndexConversationPane: View {
    let context: SkinRootContext
    var composerPopoverOpen: Binding<Bool>
    var isVoiceButtonFocused: Bool
    @Environment(\.fleetSkin) private var skin

    private var viewModel: FleetViewModel { context.viewModel }

    var body: some View {
        VStack(spacing: 0) {
            topline
            if viewModel.isViewingSubagentChild {
                FieldIndexChildView(viewModel: viewModel, voiceClipPlayer: context.voiceClipPlayer)
            } else if let entry = viewModel.selectedEntry {
                rootBody(for: entry)
            } else {
                emptyRootBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(skin.conversationBackground)
    }

    // MARK: - Root conversation

    private func rootBody(for entry: SidebarEntry) -> some View {
        VStack(spacing: 0) {
            if let notice = viewModel.childViewNotice {
                FieldIndexNoticeStrip(notice: notice) {
                    viewModel.clearChildViewNotice()
                }
            }
            railHead(for: entry)
            wakeStrip(for: entry)
            connectionBanner
            contentBody(for: entry)
            FieldIndexComposerDock(
                viewModel: viewModel,
                entry: entry,
                composerFocus: context.composerFocus,
                composerPopoverOpen: composerPopoverOpen,
                isVoiceButtonFocused: isVoiceButtonFocused
            )
        }
    }

    private var emptyRootBody: some View {
        VStack(spacing: 0) {
            emptyRailHead
            VStack(spacing: 10) {
                Text("Create a session to begin.")
                    .font(.system(size: 13))
                    .foregroundStyle(FieldIndexPalette.mutedSage)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Topline

    /// The study's `.topline`: 45 pt strip — the shape mark, the list kind
    /// and the strong root name at left; the pin (⌘⇧X) and subagent-panel
    /// (⌘⌥I) icon actions at right.
    private var topline: some View {
        HStack(spacing: 8) {
            if !viewModel.isSidebarVisible {
                SidebarVisibilityButton(viewModel: viewModel)
            }
            HStack(spacing: 7) {
                FieldIndexIconView(icon: .shape, size: 16, color: FieldIndexPalette.mutedSage)
                Text(viewModel.visibleList.title)
                Text("/")
                    .foregroundStyle(FieldIndexInk.hint)
                Text(viewModel.selectedEntry?.displayName ?? "No selection")
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .font(.system(size: 12))
            .foregroundStyle(FieldIndexPalette.mutedSage)
            Spacer(minLength: 8)
            Button {
                viewModel.togglePinSelected()
            } label: {
                FieldIndexIconView(
                    icon: .pin,
                    size: 15,
                    color: viewModel.isSelectedEntryPinned ? skin.accent : FieldIndexPalette.mutedSage
                )
                    .frame(width: 28, height: 24)
            }
            .buttonStyle(.plain)
            .disabled(viewModel.selectedEntry == nil)
            .help("Pin or unpin (Cmd+Shift+X)")
            .accessibilityLabel("Pin or unpin")
            Button {
                viewModel.toggleSubagentPanel()
            } label: {
                FieldIndexIconView(icon: .panel, size: 15, color: FieldIndexPalette.mutedSage)
                    .frame(width: 28, height: 24)
            }
            .buttonStyle(.plain)
            .help("Subagent tree (Cmd+Option+I)")
            .accessibilityLabel("Toggle subagent tree")
        }
        .padding(.horizontal, 16)
        .frame(height: FieldIndexMetrics.chromeHeight)
        .overlay(alignment: .bottom) {
            Rectangle().fill(skin.hairlineColor).frame(height: 1)
        }
    }

    // MARK: - Bookplate banner

    /// The study's `.railHead`: the deep forest bookplate — the monospaced
    /// running head (`FIELD INDEX / RUN 003`), the display title, the mono
    /// deck line — with the decorative routing drawing bleeding off the
    /// right edge. The banner is intentionally dark in both appearances.
    private func railHead(for entry: SidebarEntry) -> some View {
        ZStack(alignment: .trailing) {
            FieldIndexPalette.headerBackground
            GeometryReader { geo in
                HStack {
                    Spacer(minLength: 0)
                    FieldIndexTraceView()
                        .frame(width: geo.size.width * FieldIndexMetrics.traceWidthFraction)
                        .opacity(0.86)
                }
            }
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 7) {
                    FieldIndexEyebrow(
                        text: "Field Index / Run \(runNumber(entry))",
                        color: FieldIndexPalette.headerEyebrow,
                        size: 9
                    )
                    Text(entry.displayName)
                        .font(.system(size: 26, weight: .semibold))
                        .tracking(-1.2)
                        .foregroundStyle(FieldIndexPalette.headerTitle)
                        .italic(entry.isDisplayNameDerived)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(deckLine(for: entry))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(FieldIndexPalette.headerDeck)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 12)
                if viewModel.isDemoMode {
                    Text("FIXTURES DEMO")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .tracking(1.2)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
                        .foregroundStyle(FieldIndexPalette.headerTitle)
                }
                FieldIndexSkinPicker()
            }
            .padding(.horizontal, 21)
            .padding(.top, 16)
            .padding(.bottom, 17)
        }
        .frame(minHeight: FieldIndexMetrics.bannerMinHeight, alignment: .topLeading)
        .overlay(alignment: .bottom) {
            Rectangle().fill(FieldIndexPalette.headerHairline).frame(height: 1)
        }
    }

    /// The empty selection's bookplate: the study's "Empty workspace".
    private var emptyRailHead: some View {
        ZStack(alignment: .trailing) {
            FieldIndexPalette.headerBackground
            GeometryReader { geo in
                HStack {
                    Spacer(minLength: 0)
                    FieldIndexTraceView()
                        .frame(width: geo.size.width * FieldIndexMetrics.traceWidthFraction)
                        .opacity(0.86)
                }
            }
            VStack(alignment: .leading, spacing: 7) {
                FieldIndexEyebrow(
                    text: "Field Index / Run 000",
                    color: FieldIndexPalette.headerEyebrow,
                    size: 9
                )
                Text("Empty workspace")
                    .font(.system(size: 26, weight: .semibold))
                    .tracking(-1.2)
                    .foregroundStyle(FieldIndexPalette.headerTitle)
                Text("Local workspace · Session notebook")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(FieldIndexPalette.headerDeck)
            }
            .padding(.horizontal, 21)
            .padding(.top, 16)
            .padding(.bottom, 17)
        }
        .frame(minHeight: FieldIndexMetrics.bannerMinHeight, alignment: .topLeading)
        .overlay(alignment: .bottom) {
            Rectangle().fill(FieldIndexPalette.headerHairline).frame(height: 1)
        }
    }

    /// The run number in the running head: the entry's 1-based position in
    /// the visible list, zero-padded to three digits.
    private func runNumber(_ entry: SidebarEntry) -> String {
        let index = viewModel.visibleEntries.firstIndex { $0.key == entry.key }
            .map { $0 + 1 } ?? 0
        return String(format: "%03d", index)
    }

    /// The deck line: the model name and the live status caption.
    private func deckLine(for entry: SidebarEntry) -> String {
        let status = ConversationStatusCaption.label(
            isWorking: viewModel.isSelectedEntryWorking,
            isWaking: viewModel.isWaking(entry.key),
            isOnline: entry.isOnline,
            connectionState: viewModel.connectionState
        )
        if let modelName = entry.status?.modelName, !modelName.isEmpty {
            return "\(modelName) · \(status)"
        }
        return status
    }

    // MARK: - Wake strip & connection banner

    /// The study's `.wake` strip: the moss wash with the acid word while a
    /// selected offline row dwells toward its wake or the wake is running
    /// (issues #83, #97).
    @ViewBuilder
    private func wakeStrip(for entry: SidebarEntry) -> some View {
        if viewModel.isWaking(entry.key) {
            wakeStripLabel("Waking…")
        } else if viewModel.isDwellingWake(entry.key) {
            let remaining = viewModel.dwellRemainingSeconds(for: entry.key)
                ?? Int(WakeCoordinator.dwellDuration)
            wakeStripLabel("Waking in \(remaining) s…")
        }
    }

    private func wakeStripLabel(_ text: String) -> some View {
        HStack(spacing: 8) {
            FieldIndexSpin()
            Text(text)
                .font(.system(size: 12))
            Spacer(minLength: 0)
        }
        .foregroundStyle(skin.accent)
        .padding(.horizontal, 17)
        .padding(.vertical, 10)
        .background(skin.pinnedRowTint)
    }

    /// The reconnecting / attach-error banner while the transcript holds
    /// content (mirrors the Classic pane's banner, in the study's voice).
    @ViewBuilder
    private var connectionBanner: some View {
        switch viewModel.connectionState {
        case let .reconnecting(message):
            HStack(spacing: 8) {
                FieldIndexSpin()
                Text(message)
                    .font(.system(size: 11))
                    .lineLimit(1)
                Spacer(minLength: 8)
            }
            .foregroundStyle(FieldIndexPalette.mutedSage)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(skin.statusWarning.opacity(0.08))
            .overlay(alignment: .bottom) {
                Rectangle().fill(skin.hairlineColor).frame(height: 1)
            }
        case let .error(reason):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(skin.statusWarning)
                Text(reason)
                    .font(.system(size: 11))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("Retry") {
                    viewModel.retryAttach()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(skin.accent)
            }
            .foregroundStyle(FieldIndexPalette.mutedSage)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(skin.statusWarning.opacity(0.08))
            .overlay(alignment: .bottom) {
                Rectangle().fill(skin.hairlineColor).frame(height: 1)
            }
        default:
            EmptyView()
        }
    }

    // MARK: - Content body

    @ViewBuilder
    private func contentBody(for entry: SidebarEntry) -> some View {
        let items = viewModel.conversationItems
        let pending = viewModel.pendingMessages(for: entry.key)
        let isWaking = viewModel.isWaking(entry.key)
        let isDwelling = viewModel.isDwellingWake(entry.key)

        switch viewModel.connectionState {
        case .none:
            quietState("Nothing selected")

        case .offline where items.isEmpty && pending.isEmpty && isWaking:
            quietState("Waking \(entry.displayName)…")

        case .offline where items.isEmpty && pending.isEmpty && isDwelling:
            // The wake strip above already carries the live countdown.
            quietState(
                "Staying on this row wakes it through the daemon — select another row to cancel"
            )

        case .offline where items.isEmpty && pending.isEmpty:
            if let wakeError = viewModel.wakeError(for: entry.key) {
                VStack(spacing: 10) {
                    quietState("Wake failed — \(wakeError)")
                    Button("Retry") {
                        Task { await viewModel.wake(entry.key) }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(skin.accent)
                }
            } else {
                quietState(
                    "\(entry.displayName) is offline — stay on this row for a few seconds or send a message to wake it"
                )
            }

        case .attaching where items.isEmpty && pending.isEmpty && !isWaking:
            quietState("Attaching to \(entry.displayName)…")

        case let .error(reason) where items.isEmpty && pending.isEmpty:
            VStack(spacing: 10) {
                quietState("Unable to attach — \(reason)")
                Button("Retry") {
                    viewModel.retryAttach()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(skin.accent)
            }

        default:
            FieldIndexTranscript(
                entryName: entry.displayName,
                sessionId: entry.sessionId,
                items: items,
                itemsRevision: viewModel.conversationItemsRevision,
                pendingMessages: pending,
                isWorking: viewModel.isSelectedEntryWorking,
                isWaking: isWaking,
                voiceClipPlayer: context.voiceClipPlayer,
                onRetryVoiceClip: { viewModel.retryVoiceClip($0.id) },
                spawnLineStatus: viewModel.subagentOutcome(forSpawnLine:),
                onOpenSpawnLine: viewModel.openSpawnLine
            )
        }
    }

    /// The study's quiet centered state word.
    private func quietState(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, design: .monospaced))
            .foregroundStyle(FieldIndexPalette.mutedSage)
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The deleted-child fallback notice (issue #51) in the study's voice.
struct FieldIndexNoticeStrip: View {
    @Environment(\.fleetSkin) private var skin
    let notice: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(skin.statusWarning)
            Text(notice)
                .font(.system(size: 11))
                .foregroundStyle(FieldIndexPalette.mutedSage)
                .lineLimit(2)
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9))
            }
            .buttonStyle(.plain)
            .help("Dismiss notice")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(skin.statusWarning.opacity(0.08))
        .overlay(alignment: .bottom) {
            Rectangle().fill(skin.hairlineColor).frame(height: 1)
        }
    }
}

/// The Field Index subagent child view (issue #147): the study's `.childhead`
/// moss strip with the clickable breadcrumb, the read-only child transcript
/// (or the task / final-answer summary for an unloaded child), and the
/// `.ro` read-only bar where the composer would sit.
struct FieldIndexChildView: View {
    let viewModel: FleetViewModel
    let voiceClipPlayer: VoiceClipPlayer
    @Environment(\.fleetSkin) private var skin

    @State private var isTaskExpanded = false

    private var node: SubagentNode? { viewModel.viewedSubagentChild }
    private var path: [SubagentNode] { viewModel.viewedSubagentPath }

    var body: some View {
        if let node {
            VStack(spacing: 0) {
                childHead(node: node)
                Rectangle().fill(skin.hairlineColor).frame(height: 1)
                contentBody(node: node)
                readOnlyBar
            }
        } else {
            Text("Nothing selected")
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(FieldIndexPalette.mutedSage)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Header

    /// The study's `.childhead`: the moss strip — breadcrumb, name, and the
    /// mono status / model / duration / context line.
    private func childHead(node: SubagentNode) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                ForEach(Array(path.enumerated()), id: \.element.id) { index, segment in
                    if index > 0 {
                        Text("›")
                            .foregroundStyle(FieldIndexPalette.mutedSage)
                    }
                    if index == path.count - 1 {
                        Text(segment.name)
                            .foregroundStyle(FieldIndexInk.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Button {
                            viewModel.selectSubagentNode(segment.id)
                        } label: {
                            Text(segment.name)
                                .fontWeight(.semibold)
                                .foregroundStyle(skin.accent)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .buttonStyle(.plain)
                        .help("Show \(segment.name)")
                    }
                }
            }
            .font(.system(size: 13))
            Text(node.name)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(FieldIndexInk.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 8) {
                Text(outcomeLabel(node))
                if let model = node.modelName {
                    Text("· \(model)")
                }
                TimelineView(.periodic(from: .now, by: 5)) { context in
                    if let duration = node.duration(at: context.date) {
                        Text("· \(DurationFormat.format(duration))")
                    }
                }
                if let stats = viewModel.childContextStats {
                    Text("· \(StatusLineFormat.contextText(stats))")
                        .monospacedDigit()
                }
            }
            .font(.system(size: 9.5, design: .monospaced))
            .foregroundStyle(FieldIndexPalette.mutedSage)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(skin.pinnedRowTint)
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
    private func contentBody(node: SubagentNode) -> some View {
        if node.workerLoaded {
            switch viewModel.childConnectionState {
            case .attaching:
                quietCenter("Attaching to \(node.name)…")
            case let .error(reason):
                quietCenter("Unable to attach — \(reason)")
            default:
                FieldIndexTranscript(
                    entryName: node.name,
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
        } else {
            summaryBody(node: node)
        }
    }

    /// The unloaded / finished child's summary (fm-031): the collapsible
    /// task prompt and the final-answer preview — no wake, no load button.
    private func summaryBody(node: SubagentNode) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Button {
                        isTaskExpanded.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            Text(isTaskExpanded ? "▾" : "▸")
                                .font(.system(size: 9))
                            Text("task prompt")
                                .font(.system(size: 11))
                        }
                        .foregroundStyle(FieldIndexPalette.mutedSage)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if isTaskExpanded {
                        if let task = node.taskText, !task.isEmpty {
                            FieldIndexSummaryNote(text: task)
                        } else {
                            Text("No task text reported by the daemon.")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(FieldIndexInk.hint)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    FieldIndexEyebrow(text: node.name)
                    if let preview = viewModel.subagentAnswerPreview(for: node) {
                        Text(preview)
                            .font(.system(size: 13))
                            .foregroundStyle(FieldIndexInk.ink)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("No final answer captured for this subagent.")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(FieldIndexInk.hint)
                    }
                }
            }
            .padding(FieldIndexMetrics.logInset)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The study's `.ro` bar: the read-only notice where the composer sits,
    /// with the Return to root action.
    private var readOnlyBar: some View {
        HStack(spacing: 8) {
            Text("Read-only — talk to the parent")
            Spacer(minLength: 0)
            Button("Return to root ↩") {
                viewModel.selectSubagentNode(nil)
            }
            .fontWeight(.semibold)
        }
        .font(.system(size: 12))
        .foregroundStyle(skin.accent)
        .padding(.horizontal, 17)
        .padding(.vertical, 10)
        .overlay(alignment: .top) {
            Rectangle().fill(skin.hairlineColor).frame(height: 1)
        }
        .background(skin.pinnedRowTint)
    }

    private func quietCenter(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, design: .monospaced))
            .foregroundStyle(FieldIndexPalette.mutedSage)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The note card the child summary uses (the transcript's `.note`).
private struct FieldIndexSummaryNote: View {
    @Environment(\.fleetSkin) private var skin
    let text: String

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Text(text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(FieldIndexPalette.mutedSage)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(skin.hairlineColor, lineWidth: 1)
        )
    }
}
