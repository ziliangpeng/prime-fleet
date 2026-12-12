import AppKit
import FleetCore
import SwiftUI

/// The Field Index composer dock (issue #147): the study's `.shellBottom` —
/// the bordered compose card (moss focus ring), the toolsbar with the mic
/// and `Send ↑` chip, and the mono stats line with model / thinking
/// switchers, live activity, token and context
/// readouts, and the ⑂ tree switch. The editor itself is the shared
/// `ComposerTextEditor` (IME-safe Return keys, slash and mention popovers,
/// issue #94/#107 wiring), so every live behavior matches Classic.
struct FieldIndexComposerDock: View {
    let viewModel: FleetViewModel
    let entry: SidebarEntry
    var composerFocus: FocusState<AppFocusTarget?>.Binding
    var composerPopoverOpen: Binding<Bool>
    var isVoiceButtonFocused: Bool
    @Environment(\.fleetSkin) private var skin

    @State private var editorHeight: CGFloat = ComposerTextEditor.minHeight
    @State private var isComposing: Bool = false
    @State private var isQuickReplyHovered = false
    @State private var slashSession = SlashCommandSession()
    @State private var mentionSession = BotMentionSession()
    @State private var cursorUTF16: Int = 0
    @State private var pendingCursorUTF16: Int? = nil

    private var draftBinding: Binding<String> {
        Binding(
            get: { viewModel.draft(for: entry.key) },
            set: { viewModel.setDraft($0, for: entry.key) }
        )
    }

    private var isWaking: Bool { viewModel.isWaking(entry.key) }
    private var isSending: Bool { viewModel.isSending(entry.key) }
    private var canSend: Bool { viewModel.canSendDraft(for: entry.key) }
    private var isComposerFocused: Bool { composerFocus.wrappedValue == .composer }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            errorLines
            SideQuestionInlineCard(viewModel: viewModel)
            SideQuestionComposerContext(viewModel: viewModel)
            composeCard
            FieldIndexStatsLine(viewModel: viewModel, entry: entry)
                .padding(.vertical, 6)
        }
        .padding(.horizontal, 13)
        .padding(.top, 8)
        .overlay(alignment: .top) {
            Rectangle().fill(skin.hairlineColor).frame(height: 1)
        }
        .background(skin.windowBackground)
        .onAppear {
            refreshSlashSession()
            refreshMentionSession()
            syncPopoverOpenFlag()
        }
        .onDisappear {
            composerPopoverOpen.wrappedValue = false
        }
        .onChange(of: viewModel.isInlineSideQuestionComposerActive) { _, active in
            refreshSlashSession()
            refreshMentionSession()
            syncPopoverOpenFlag()
            if active, case .idle = viewModel.voiceInputState {
                viewModel.requestInputFocus()
            }
        }
        .onChange(of: viewModel.draft(for: entry.key)) { _, _ in
            refreshSlashSession()
            refreshMentionSession()
        }
        .onChange(of: entry) { _, _ in
            refreshSlashSession()
            refreshMentionSession()
            syncPopoverOpenFlag()
        }
        .onChange(of: slashSession.isOpen) { _, _ in syncPopoverOpenFlag() }
        .onChange(of: mentionSession.isOpen) { _, _ in syncPopoverOpenFlag() }
        .onChange(of: viewModel.availableModels) { _, _ in refreshSlashSession() }
        .onChange(of: viewModel.supportedThinkingLevels) { _, _ in refreshSlashSession() }
        .onChange(of: viewModel.skillCommands) { _, _ in refreshSlashSession() }
        .onChange(of: cursorUTF16) { _, _ in refreshMentionSession() }
        .onChange(of: viewModel.activeBots) { _, _ in refreshMentionSession() }
        .onChange(of: slashSession.isOpen) { _, open in
            if open {
                Task { await viewModel.loadSkillCommands() }
            }
        }
    }

    // MARK: - Errors

    /// The send / voice error lines above the compose card, quiet and red.
    @ViewBuilder
    private var errorLines: some View {
        if let error = viewModel.sendError(for: entry.key) {
            errorLine(error) {
                viewModel.clearSendError(for: entry.key)
            }
        }
        if let error = viewModel.statusActionError {
            errorLine(error) {
                viewModel.clearStatusActionError()
            }
        }
        if let voiceError = viewModel.voiceInputError {
            errorLine(voiceError) {
                viewModel.clearVoiceInputError()
            }
        }
        if isWaking {
            HStack(spacing: 6) {
                FieldIndexSpin()
                Text("waking…")
                    .font(.system(size: 11))
                    .foregroundStyle(FieldIndexPalette.mutedSage)
            }
            .padding(.bottom, 6)
        }
    }

    private func errorLine(_ text: String, onDismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 10))
            Text(text)
                .font(.system(size: 11))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9))
            }
            .buttonStyle(.plain)
            .help("Dismiss error")
        }
        .foregroundStyle(skin.statusError)
        .padding(.bottom, 6)
    }

    // MARK: - Compose card

    /// The study's `.compose`: the paper card with the 9 pt radius and the
    /// hairline border that takes the moss accent while focused, holding the
    /// shared editor and its inline popovers.
    private var composeCard: some View {
        ZStack(alignment: .topLeading) {
            if viewModel.draft(for: entry.key).isEmpty && !isComposing {
                Text(placeholderText)
                    .font(.system(size: 13))
                    .foregroundStyle(FieldIndexInk.hint)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .allowsHitTesting(false)
            }

            ComposerTextEditor(
                text: draftBinding,
                dynamicHeight: $editorHeight,
                isComposing: $isComposing,
                isDisabled: !viewModel.isInlineSideQuestionComposerActive && (isWaking || isSending),
                focusToken: viewModel.pendingInputFocusRequestID,
                consumeFocusToken: viewModel.consumeInputFocusRequest,
                fontSize: 13,
                fontWeight: .regular,
                textColor: FieldIndexInk.ink,
                inset: CGSize(width: 5, height: 4),
                slashSession: $slashSession,
                mentionSession: $mentionSession,
                cursorUTF16: $cursorUTF16,
                pendingCursorUTF16: $pendingCursorUTF16,
                onMentionAccept: acceptMention,
                onSubmit: submit,
                onSlashOutcome: applySlashOutcome,
                onEscapeUnfocus: {
                    composerFocus.wrappedValue = viewModel.isSidebarVisible ? .sidebar : nil
                }
            )
            .focused(composerFocus, equals: .composer)
            .frame(height: editorHeight)

            toolsbar
        }
        .padding(6)
        .padding(.horizontal, 2)
        .background(
            skin.composerBackground,
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    viewModel.isInlineSideQuestionComposerActive ? SideQuestionPalette.accent
                         : (isComposerFocused ? skin.accent : skin.composerBorder),
                    lineWidth: isComposerFocused ? 1.25 : 1
                )
        )
        .overlay(alignment: .topLeading) {
            // The slash / mention popovers, inline above the card (issues
            // #94, #107) through the shared popover views.
            if mentionSession.isOpen {
                BotMentionPopoverView(
                    items: mentionSession.items,
                    selectedIndex: mentionSession.selectedIndex,
                    onSelect: { index in
                        mentionSession.select(index)
                        acceptMention()
                    }
                )
                .offset(
                    y: -(BotMentionPopoverView.totalHeight(rowCount: mentionSession.items.count) + 8)
                )
            } else if slashSession.isOpen {
                SlashCommandPopoverView(
                    items: slashSession.items,
                    mode: slashSession.mode,
                    selectedIndex: slashSession.selectedIndex,
                    isOnline: slashSession.isOnline,
                    onSelect: { index in
                        slashSession.select(index)
                        applySlashOutcome(slashSession.accept())
                    }
                )
                .offset(
                    y: -(SlashCommandPopoverView.totalHeight(
                        rowCount: slashSession.items.count,
                        mode: slashSession.mode
                    ) + 8)
                )
            }
        }
    }

    // MARK: - Toolsbar

    /// The recording controls, the mic and the `Send ↑` chip.
    private var toolsbar: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 8)
            voiceControls
            if case .idle = viewModel.voiceInputState, !viewModel.isInlineSideQuestionComposerActive {
                quickReplyButton
            }
            sendButton
        }
        .padding(.top, 4)
    }

    private var quickReplyButton: some View {
        let canReply = viewModel.canSendQuickReply(for: entry.key)
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        return Button {
            Task { await viewModel.sendQuickReply("OK", for: entry.key) }
        } label: {
            Text("OK")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(FieldIndexPalette.mutedSage)
                .frame(width: 28, height: 24)
                .background(canReply && isQuickReplyHovered ? FieldIndexPalette.sidebarSelectionWash : Color.clear, in: shape)
                .overlay(shape.strokeBorder(skin.composerBorder, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canReply)
        .opacity(canReply ? 1 : 0.45)
        .onHover { isQuickReplyHovered = $0 }
        .help("Send \"OK\"")
        .accessibilityLabel("Send OK")
    }

    /// The moss `Send ↑` chip (`.send`): acid ground, paper text, 600
    /// weight; the hover darkens to ink.
    private var sendButton: some View {
        Button {
            submit(.steer)
        } label: {
            Text(isWaking ? "Waking…" : "Send ↑")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(viewModel.isInlineSideQuestionComposerActive ? SideQuestionPalette.onAccent : skin.windowBackground)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    (viewModel.isInlineSideQuestionComposerActive ? SideQuestionPalette.accent : skin.accent)
                        .opacity(canSend ? 1 : 0.4),
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .opacity(canSend || isWaking ? 1 : 0.55)
        .help(isWaking ? "Waking…" : "Send (↩)")
    }

    /// The mic / stop controls (issues #115, #127): the stroke mic at rest;
    /// while a recording runs, the filled red stop chip, the mono timer and
    /// the discard action. The button owns the Tab-cycle's voice stop with
    /// the accent focus ring (issues #119, #123).
    @ViewBuilder
    private var voiceControls: some View {
        switch viewModel.voiceInputState {
        case .idle:
            voiceFocus(
                Button {
                    viewModel.startVoiceRecording(for: entry)
                } label: {
                    FieldIndexIconView(icon: .mic, size: 15, color: FieldIndexPalette.mutedSage)
                        .frame(width: 28, height: 24)
                }
                .buttonStyle(.plain)
                .disabled(isWaking || isSending)
                .help("Record a voice message, transcribe it, and send it")
            )

        case let .recording(_, startedAt):
            HStack(spacing: 6) {
                Button {
                    viewModel.cancelVoiceRecording()
                } label: {
                    Text("Cancel ×")
                        .font(.system(size: 10))
                        .foregroundStyle(FieldIndexPalette.mutedSage)
                }
                .buttonStyle(.plain)
                .help("Discard the recording without sending")
                TimelineView(.periodic(from: .now, by: 0.5)) { context in
                    Text(Self.elapsedLabel(from: startedAt, at: context.date))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(skin.statusError)
                }
                voiceFocus(
                    Button {
                        Task { await viewModel.stopAndSendVoiceRecording() }
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(skin.statusError)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Stop recording, keep the clip, and send its transcript")
                )
            }
        }
    }

    private func voiceFocus<Button: View>(_ button: Button) -> some View {
        button
            .padding(2)
            .contentShape(Rectangle())
            .focusable(true)
            .focused(composerFocus, equals: .voiceButton)
            .overlay {
                if isVoiceButtonFocused || composerFocus.wrappedValue == .voiceButton {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(skin.accent, lineWidth: 2)
                }
            }
    }

    // MARK: - Session wiring (issues #94, #107)

    private func syncPopoverOpenFlag() {
        composerPopoverOpen.wrappedValue = slashSession.isOpen || mentionSession.isOpen
    }

    private static func elapsedLabel(from start: Date, at now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start).rounded()))
        return "\(seconds / 60):\(String(format: "%02d", seconds % 60))"
    }

    private var isEditingSideQuestion: Bool {
        viewModel.isInlineSideQuestionComposerActive || isSideQuestionCommand(viewModel.draft(for: entry.key))
    }

    private func refreshSlashSession() {
        guard !isEditingSideQuestion else {
            slashSession = SlashCommandSession()
            return
        }
        slashSession.update(
            text: viewModel.draft(for: entry.key),
            catalog: SlashCommandCatalog(skills: viewModel.skillCommands),
            models: viewModel.availableModels,
            thinkingLevels: viewModel.thinkingDisplay.selectableLevels,
            isOnline: entry.isOnline
        )
    }

    private func refreshMentionSession() {
        guard !isEditingSideQuestion else {
            mentionSession = BotMentionSession()
            return
        }
        let bots = viewModel.activeBots
            .filter { entry.kind != .bots || $0.key != entry.key }
            .map { BotMentionCandidate(name: $0.key, isOnline: $0.isOnline) }
        mentionSession.update(
            text: viewModel.draft(for: entry.key),
            cursorUTF16: cursorUTF16,
            bots: bots
        )
    }

    private func acceptMention() {
        guard let replacement = mentionSession.accept(in: viewModel.draft(for: entry.key)) else {
            return
        }
        cursorUTF16 = replacement.cursorUTF16
        pendingCursorUTF16 = replacement.cursorUTF16
        viewModel.setDraft(replacement.text, for: entry.key)
    }

    private func applySlashOutcome(_ outcome: SlashCommandOutcome) {
        switch outcome {
        case .none:
            break
        case let .draft(text):
            viewModel.setDraft(text, for: entry.key)
        case let .switchModel(model):
            viewModel.setDraft("", for: entry.key)
            Task { await viewModel.switchModel(to: model) }
        case let .setThinking(level):
            viewModel.setDraft("", for: entry.key)
            Task { await viewModel.setThinkingLevel(to: level) }
        case .offline:
            break
        }
    }

    private var placeholderText: String {
        if viewModel.isInlineSideQuestionComposerActive { return "Ask a side question…" }
        let noun = entry.kind.rowNoun.lowercased()
        if entry.isOnline {
            return "Message \(entry.displayName)…"
        }
        return "Message \(entry.displayName) (wakes offline \(noun))…"
    }

    private func submit(_ mode: SendMode) {
        guard canSend else { return }
        let targetKey = entry.key
        Task {
            await viewModel.sendMessage(for: targetKey, mode: mode)
        }
    }
}

/// The study's `.stats` line (issue #147): 9 pt mono in the weak tone — the
/// model and thinking switchers, the live activity word, the token counts,
/// the context readout (amber under pressure) and the ⑂ tree switch.
struct FieldIndexStatsLine: View {
    @Environment(\.fleetSkin) private var skin
    let viewModel: FleetViewModel
    let entry: SidebarEntry

    @State private var isHeartbeatPopoverShown = false

    private var hasContextItem: Bool { entry.isOnline && viewModel.contextStats != nil }

    private var items: [StatusLineItem] {
        let effort = viewModel.agentEffort(for: entry)
        if let status = entry.status {
            return StatusLineFormat.items(
                status,
                context: viewModel.contextStats,
                subagents: viewModel.selectedSubagentLineInfo,
                heartbeats: viewModel.heartbeatJobs,
                thinkingDisplay: viewModel.thinkingDisplay,
                agentEffort: effort,
                isOnline: entry.isOnline
            )
        }
        var fallback: [StatusLineItem] = [.effort(effort)]
        if let subagents = viewModel.selectedSubagentLineInfo {
            fallback.append(.subagents(subagents))
        }
        if entry.isOnline, let context = viewModel.contextStats {
            fallback.append(.context(context))
        }
        return fallback
    }

    var body: some View {
        HStack(spacing: 6) {
            SideQuestionToggle(viewModel: viewModel)
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                if !isTrailingItem(item) {
                    itemView(for: item)
                }
            }
            Spacer(minLength: 0)
            // The study parks the context readout and the ⑂ tree switch on
            // the line's trailing edge (`.stats .ctx{margin-left:auto}`).
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                if isTrailingItem(item) {
                    itemView(for: item)
                }
            }
        }
        .font(.system(size: 9, design: .monospaced))
        .foregroundStyle(FieldIndexPalette.mutedSage)
        .statusLineHoverTooltipHost()
        .help(hasContextItem ? "" : StatusLineFormat.lineUsageTooltip(entry.status))
        .task(id: statusLoadKey) {
            if entry.isOnline {
                await viewModel.loadAvailableModels()
            }
        }
        .confirmationDialog(
            modelConfirmationTitle,
            isPresented: Binding(
                get: { viewModel.pendingModelSwitch != nil },
                set: { if !$0 { viewModel.cancelModelSwitch() } }
            ),
            titleVisibility: .visible
        ) {
            Button("Switch model") {
                let pending = viewModel.pendingModelSwitch
                Task { await viewModel.confirmModelSwitch(pending) }
            }
            Button("Cancel", role: .cancel) {
                viewModel.cancelModelSwitch()
            }
        }
    }

    private func isTrailingItem(_ item: StatusLineItem) -> Bool {
        switch item {
        case .context, .subagents: return true
        default: return false
        }
    }

    @ViewBuilder
    private func itemView(for item: StatusLineItem) -> some View {
        switch item {
        case let .model(name):
            if entry.isOnline {
                modelMenu(currentName: name)
            } else {
                Text(name)
            }

        case let .effort(effort):
            AgentEffortMenu(current: effort, onSelect: { choice in
                Task { await viewModel.setAgentEffort(choice, for: entry) }
            }) {
                Text(effort.compactLabel)
            }
            .menuStyle(.borderlessButton)

        case .thinking:
            let display = viewModel.thinkingDisplay
            if display.isInteractive && entry.isOnline {
                thinkingMenu(display)
            } else {
                thinkingLabel(display.valueText)
                    .help(display.tooltip ?? "")
            }

        case .subagents(let info):
            treeSwitch(info: info)

        case .cron:
            Button {
                isHeartbeatPopoverShown = true
            } label: {
                Text(item.text)
            }
            .buttonStyle(.plain)
            .foregroundStyle(
                viewModel.heartbeatJobs.isEmpty
                    ? FieldIndexPalette.mutedSage
                    : skin.accent
            )
            .help("Active heartbeats — click for details")
            .popover(isPresented: $isHeartbeatPopoverShown, arrowEdge: .top) {
                FieldIndexHeartbeatsPopover(viewModel: viewModel)
            }

        case let .context(stats):
            Text(item.text)
                .monospacedDigit()
                .foregroundStyle(stats.isWarning ? skin.statusWarning : FieldIndexPalette.mutedSage)
                .statusLineHoverTooltip(StatusLineFormat.contextTooltip(entry.status))

        default:
            Text(item.text)
        }
    }

    /// The study's tree switch (`.treeSwitch`): the ⑂ count in the 650
    /// weight, toggling the subagent panel.
    private func treeSwitch(info: SubagentLineInfo?) -> some View {
        Button {
            viewModel.toggleSubagentPanel()
        } label: {
            Text(StatusLineItem.subagents(info).text)
        }
        .buttonStyle(.plain)
        .font(.system(size: 9, weight: .semibold, design: .monospaced))
        .foregroundStyle(SubagentLinePresentation.tint(
            info,
            failure: skin.statusError,
            running: skin.accent,
            idle: .secondary,
            empty: Color.secondary.opacity(0.65)
        ))
        .help(SubagentLinePresentation.tooltip(info))
    }

    // MARK: - Menus

    private func modelMenu(currentName: String) -> some View {
        Menu {
            if viewModel.availableModels.isEmpty {
                Section(viewModel.isFetchingModels ? "Loading models…" : "No models reported") {}
            }
            ForEach(viewModel.availableModels, id: \.modelID) { model in
                Button {
                    Task { await viewModel.switchModel(to: model) }
                } label: {
                    HStack {
                        Text(model.displayName)
                        if viewModel.isCurrentModel(model) {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 2) {
                if viewModel.isFetchingModels {
                    FieldIndexSpin()
                }
                Text(currentName)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .fixedSize()
        .frame(maxWidth: 110)
        .disabled(!entry.isOnline)
        .help("Switch model")
    }

    private func thinkingMenu(_ display: ThinkingLevelDisplay) -> some View {
        Menu {
            ForEach(display.selectableLevels, id: \.rawValue) { level in
                Button {
                    Task { await viewModel.setThinkingLevel(to: level) }
                } label: {
                    HStack {
                        Text(level.label)
                        if level.rawValue == entry.status?.thinkingLevel {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            thinkingLabel(display.valueText)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .fixedSize()
        .help("Switch thinking level")
    }

    private func thinkingLabel(_ valueText: String) -> some View {
        Text("thinking \(valueText)")
    }

    // MARK: - Tooltips & titles

    private var statusLoadKey: String {
        "\(entry.listID.list.rawValue)/\(entry.listID.key)/\(entry.activeSessionId ?? "-")"
    }

    private var modelConfirmationTitle: String {
        guard let pending = viewModel.pendingModelSwitch else { return "" }
        let from = pending.fromModelName ?? "current model"
        let tokens = pending.contextTokens.map { "\($0) tokens" } ?? "the current context"
        let window = pending.targetContextWindow.map { "\($0) tokens" } ?? "its context window"
        return "Switch \(pending.entryName) from \(from) to \(pending.toModel.displayName)? "
            + "\(tokens) exceeds \(pending.toModel.displayName)'s context window (\(window))."
    }
}

/// The heartbeats popover (issue #38) in the study's quiet mono voice: the
/// selected session's registered `rlm_heartbeat` jobs.
private struct FieldIndexHeartbeatsPopover: View {
    let viewModel: FleetViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Heartbeats")
                    .font(.system(size: 13, weight: .semibold))
                if viewModel.isFetchingHeartbeats {
                    FieldIndexSpin()
                }
                Spacer()
            }
            if let error = viewModel.heartbeatError {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .lineLimit(3)
            } else if viewModel.heartbeatJobs.isEmpty && !viewModel.isFetchingHeartbeats {
                Text("No active heartbeats.")
                    .font(.system(size: 11))
                    .foregroundStyle(FieldIndexPalette.mutedSage)
            } else {
                ForEach(Array(viewModel.heartbeatJobs.enumerated()), id: \.offset) { index, job in
                    FieldIndexHeartbeatRow(job: job)
                    if index < viewModel.heartbeatJobs.count - 1 {
                        Divider()
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 340, alignment: .leading)
        .onAppear {
            viewModel.setHeartbeatPopoverOpen(true)
        }
        .onDisappear {
            viewModel.setHeartbeatPopoverOpen(false)
        }
    }
}

private struct FieldIndexHeartbeatRow: View {
    let job: HeartbeatJob

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(job.label ?? "heartbeat")
                    .font(.system(size: 12))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(job.scheduleExpression ?? "")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(FieldIndexPalette.mutedSage)
            }
            HStack(spacing: 8) {
                if let status = job.status {
                    Text(status)
                }
                if let mode = job.deliveryMode {
                    Text(mode)
                }
                if job.runCount > 0 {
                    Text("\(job.runCount) runs")
                }
                if let next = job.nextRunAt {
                    Text("next \(RelativeTime.format(next))")
                }
                if let last = job.lastRunAt {
                    Text("last \(RelativeTime.format(last))")
                }
            }
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(FieldIndexPalette.mutedSage)
            if let prompt = job.prompt {
                Text(prompt)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(FieldIndexInk.hint)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
        }
        .padding(.vertical, 3)
    }
}
