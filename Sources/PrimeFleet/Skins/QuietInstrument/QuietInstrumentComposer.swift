import AppKit
import FleetCore
import SwiftUI

/// The Quiet Instrument composer (issue #149): the 12 pt corner-radius card
/// with the hairline border and the accent focus halo, the AppKit-backed
/// `ComposerTextEditor`, the mic and send buttons, the recording state
/// with its live wave, and the quiet status line of
/// clickable segments underneath — model menu, thinking menu, activity, the
/// cumulative token counts, `ctx`, and the subagent toggle.
struct QuietInstrumentComposerView: View {
    let context: SkinRootContext
    let entry: SidebarEntry
    var composerPopoverOpen: Binding<Bool>

    private var viewModel: FleetViewModel { context.viewModel }

    @State private var editorHeight: CGFloat = ComposerTextEditor.minHeight
    @State private var isComposing: Bool = false
    @State private var isQuickReplyHovered = false
    /// The slash-command popover's pure state machine (issue #94).
    @State private var slashSession = SlashCommandSession()
    /// The `@` bot-mention popover's pure state machine (issue #107).
    @State private var mentionSession = BotMentionSession()
    /// The composer's caret as a UTF-16 offset, for the mention parser.
    @State private var cursorUTF16: Int = 0
    /// A caret position to apply with the next programmatic draft update.
    @State private var pendingCursorUTF16: Int? = nil
    /// The recording's live wave bars (issue #149): one random-height bar
    /// per 0.1 s, capped like the design's scrolling strip.
    @State private var liveWave: [CGFloat] = []
    /// Whether the mic button is hovered (its hover wash).
    @State private var isMicHovered = false
    /// Whether the multi-clip voice toggle is hovered.
    @State private var isMultiClipHovered = false

    private var draftBinding: Binding<String> {
        Binding(
            get: { viewModel.draft(for: entry.key) },
            set: { viewModel.setDraft($0, for: entry.key) }
        )
    }

    /// A stable identity of the draft the binding currently reads: the row's
    /// draft identity plus the composer mode. The identity survives row
    /// rekeys (a provisional row gaining its durable key, a verified bot
    /// rename, a tab reclassification) because the view model rekeys it with
    /// the draft itself (issue #534), so a rekey mid-composition is not
    /// mistaken for a draft switch and the in-flight segment is preserved.
    /// The inline BTW toggle swaps the draft source for the same row, and
    /// the two drafts can carry equal text (both empty), so the editor's
    /// deferral logic (issue #476) keys on this id as well as on the text.
    private var draftID: String {
        viewModel.draftIdentity(for: entry.key)
            + (viewModel.isInlineSideQuestionComposerActive ? ":btw" : ":main")
    }

    private var isWaking: Bool { viewModel.isWaking(entry.key) }
    private var isSending: Bool { viewModel.isSending(entry.key) }
    private var unsentVoiceClips: [VoiceClipItem] {
        guard !viewModel.isInlineSideQuestionComposerActive else { return [] }
        return viewModel.unsentVoiceClips(for: entry.key)
    }
    private var composerSubmitAction: ComposerSubmitAction {
        viewModel.composerSubmitAction(for: entry.key)
    }
    private var canSubmitComposer: Bool { composerSubmitAction != .none }

    private var isRecording: Bool {
        if case .recording = viewModel.voiceInputState { return true }
        return false
    }

    /// Whether a recording is running for a main destination (not BTW);
    /// the Multi toggle decides that recording's disposition at Stop.
    private var isRecordingMainVoice: Bool {
        isRecording && !viewModel.isRecordingSideQuestion
    }

    private var recordingStartedAt: Date? {
        if case let .recording(_, startedAt) = viewModel.voiceInputState { return startedAt }
        return nil
    }

    private var isComposerFocused: Bool {
        context.composerFocus.wrappedValue == .composer
    }

    private var composerStack: some View {
        let clips = unsentVoiceClips
        return VStack(alignment: .leading, spacing: 0) {
            if let error = viewModel.sendError(for: entry.key) {
                errorRow(error) { viewModel.clearSendError(for: entry.key) }
            }

            if isWaking {
                HStack(spacing: 6) {
                    QuietSpinner()
                    Text("waking…")
                        .font(.system(size: 12))
                        .foregroundStyle(QuietInstrumentPalette.ink3)
                }
                .padding(.bottom, 6)
            }

            if let voiceError = viewModel.voiceInputError {
                errorRow(voiceError) { viewModel.clearVoiceInputError() }
            }

            if let slashError = slashSession.inlineError {
                Text(slashError)
                    .font(.system(size: 11.5))
                    .foregroundStyle(QuietInstrumentPalette.red)
                    .padding(.bottom, 4)
            }

            SideQuestionInlineCard(viewModel: viewModel)
            SideQuestionComposerContext(viewModel: viewModel)
            if !clips.isEmpty {
                QuietUnsentVoiceClipsBar(context: context, entry: entry, clips: clips)
                    .id(UnsentVoiceClipsBarID(list: viewModel.visibleList, row: entry.listID, session: entry.sessionId))
                    .layoutPriority(1)
            }
            composerCard(showsUnsentClips: !clips.isEmpty)

            QuietInstrumentStatusLine(context: context, entry: entry)
                .padding(.top, 6)
        }
    }

    private var composerWithLifecycle: some View {
        composerStack
            .padding(.horizontal, 18)
            .padding(.top, 6)
            .padding(.bottom, 10)
            .onAppear {
                refreshSlashSession()
                refreshMentionSession()
                syncPopoverOpenFlag()
            }
            .onDisappear {
                composerPopoverOpen.wrappedValue = false
            }
            .onChange(of: isRecording) { _, recording in
                if recording {
                    // The editor is replaced by the recording view.
                    _ = slashSession.escape()
                    _ = mentionSession.escape()
                } else {
                    refreshSlashSession()
                    refreshMentionSession()
                }
                syncPopoverOpenFlag()
            }
            .onChange(of: unsentVoiceClips.isEmpty) { _, cleared in
                // The unsent-clips bar sends and clears (issue #428): the
                // surface hosting the playing clip's controls goes away
                // with it, so playback stops. A batch that stays non-empty
                // (one more clip, one discard) never stops playback.
                if cleared { context.voiceClipPlayer.stop() }
            }
            .onChange(of: viewModel.isInlineSideQuestionComposerActive) { _, active in
                refreshSlashSession()
                refreshMentionSession()
                syncPopoverOpenFlag()
                if active, case .idle = viewModel.voiceInputState {
                    viewModel.requestInputFocus()
                }
            }
    }

    private var composerWithDraftObservers: some View {
        composerWithLifecycle
            .onChange(of: viewModel.draft(for: entry.key)) { _, _ in
                refreshSlashSession()
                refreshMentionSession()
            }
            .onChange(of: entry) { _, _ in
                refreshSlashSession()
                refreshMentionSession()
                syncPopoverOpenFlag()
            }
            .onChange(of: slashSession.isOpen) { _, open in
                syncPopoverOpenFlag()
                if open {
                    Task { await viewModel.loadSkillCommands() }
                }
            }
            .onChange(of: mentionSession.isOpen) { _, _ in syncPopoverOpenFlag() }
    }

    var body: some View {
        composerWithDraftObservers
            .onChange(of: viewModel.availableModels) { _, _ in refreshSlashSession() }
            .onChange(of: viewModel.supportedThinkingLevels) { _, _ in refreshSlashSession() }
            .onChange(of: viewModel.skillCommands) { _, _ in refreshSlashSession() }
            .onChange(of: cursorUTF16) { _, _ in refreshMentionSession() }
            .onChange(of: viewModel.activeBots) { _, _ in refreshMentionSession() }
            // The live wave follows the recording (issue #115's timer, restyled):
            // bars accumulate while the recording runs, then the strip resets.
            .task(id: recordingStartedAt) {
                guard recordingStartedAt != nil else {
                    liveWave = []
                    return
                }
                liveWave = []
                while !Task.isCancelled {
                    liveWave.append(4 + CGFloat.random(in: 0...18))
                    if liveWave.count > 70 { liveWave.removeFirst() }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
    }

    // MARK: - Composer card

    private func composerCard(showsUnsentClips: Bool) -> some View {
        HStack(alignment: .bottom, spacing: 6) {
            if isRecording {
                recordingRow
                    .frame(maxWidth: .infinity)
            } else {
                ZStack(alignment: .topLeading) {
                    if viewModel.draft(for: entry.key).isEmpty && !isComposing {
                        Text(placeholderText)
                            .font(.system(size: 13.5))
                            .foregroundStyle(QuietInstrumentPalette.ink3)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 7)
                            .allowsHitTesting(false)
                    }

                    ComposerTextEditor(
                        text: draftBinding,
                        draftID: draftID,
                        dynamicHeight: $editorHeight,
                        isComposing: $isComposing,
                        isDisabled: !viewModel.isInlineSideQuestionComposerActive && (isWaking || isSending)
                            && !viewModel.isPreparingSavedSend(entry.key),
                        focusToken: context.rebirthDialog.blocksMainWindow ? nil : viewModel.pendingInputFocusRequestID,
                        consumeFocusToken: viewModel.consumeInputFocusRequest,
                        // Keep the token pending while quick search owns focus (issue #448).
                        canActivate: { !context.rebirthDialog.blocksMainWindow && !context.focusState.isQuickSearchOpen },
                        fontSize: 13.5,
                        fontWeight: .regular,
                        textColor: QuietInstrumentPalette.ink,
                        inset: CGSize(width: 4, height: 7),
                        slashSession: $slashSession,
                        mentionSession: $mentionSession,
                        cursorUTF16: $cursorUTF16,
                        pendingCursorUTF16: $pendingCursorUTF16,
                        onMentionAccept: acceptMention,
                        onSubmit: submit,
                        onSlashOutcome: applySlashOutcome,
                        onEscapeUnfocus: {
                            context.composerFocus.wrappedValue = viewModel.isSidebarVisible ? .sidebar : nil
                        }
                    )
                    .focused(context.composerFocus, equals: .composer)
                    .frame(
                        minHeight: showsUnsentClips ? ComposerTextEditor.minHeight : editorHeight,
                        idealHeight: editorHeight,
                        maxHeight: editorHeight
                    )
                }
                .frame(minWidth: 120, maxWidth: .infinity, alignment: .leading)
            }

            // The Multi toggle stays visible and usable during a main
            // recording: switching it mid-recording decides whether the
            // clip in flight is kept as an unsent draft or auto-sent when
            // Stop is pressed. It stays hidden while recording to BTW and
            // in the inline BTW composer, which never produce main clips.
            if !viewModel.isInlineSideQuestionComposerActive && !viewModel.isRecordingSideQuestion {
                multiClipToggleButton
            }

            // The mic / stop button keeps this trailing slot in both states
            // (issue #155): while a recording runs it stays visible as the
            // red stop control right next to the recording row.
            micButton

            if !isRecording {
                if !viewModel.isInlineSideQuestionComposerActive {
                    quickReplyButton
                }
                sendButton
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(QuietInstrumentPalette.window)
        )
        // The resting hairline and the focused halo: 1 pt accent line with a
        // 4 pt accent-soft ring around it (the design's focus shadow).
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    viewModel.isInlineSideQuestionComposerActive ? SideQuestionPalette.accent
                        : (isComposerFocused ? QuietInstrumentPalette.accentLine : QuietInstrumentPalette.line),
                    lineWidth: 1
                )
        )
        .background(
            Group {
                if isComposerFocused {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            viewModel.isInlineSideQuestionComposerActive ? SideQuestionPalette.accent.opacity(0.12) : QuietInstrumentPalette.accentSoft,
                            lineWidth: 4
                        )
                        .padding(-3)
                }
            }
        )
        // The inline popovers sit above the card's top-left corner (issues
        // #94, #107): the mention popover wins while it is open.
        .overlay(alignment: .bottomLeading) {
            if mentionSession.isOpen {
                QuietComposerPopover(
                    header: "Mention a bot",
                    items: mentionPopoverItems,
                    selectedIndex: mentionSession.selectedIndex,
                    onSelect: { index in
                        mentionSession.select(index)
                        acceptMention()
                    },
                    onHoverSelect: { index in
                        mentionSession.select(index)
                    }
                )
                .offset(
                    y: -(QuietComposerPopover.totalHeight(rowCount: mentionPopoverItems.count) + 8)
                )
            } else if slashSession.isOpen {
                QuietComposerPopover(
                    header: slashPopoverHeader,
                    items: slashPopoverItems,
                    selectedIndex: slashSession.selectedIndex,
                    onSelect: { index in
                        slashSession.select(index)
                        applySlashOutcome(slashSession.accept())
                    },
                    onHoverSelect: { index in
                        slashSession.select(index)
                    }
                )
                .offset(
                    y: -(QuietComposerPopover.totalHeight(rowCount: slashPopoverItems.count) + 8)
                )
            }
        }
        .animation(.easeOut(duration: 0.15), value: isComposerFocused)
    }

    /// The mic / stop button (issues #115, #119, #149): 30×30 pt, 8 pt
    /// corners; the accent-red stop treatment while a recording runs. It is
    /// the Tab cycle's `.voiceButton` stop, so Space records and stops, and
    /// the accent ring follows the live `WindowFocusState` flag (issue #123).
    private var micButton: some View {
        Button {
            guard !context.rebirthDialog.blocksMainWindow else { return }
            if isRecording {
                viewModel.beginStopVoiceRecording()
            } else {
                viewModel.startVoiceRecording(for: entry)
            }
        } label: {
            Image(systemName: isRecording ? "stop.fill" : "mic")
                .font(.system(size: 13, weight: .medium))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(micBackground)
        )
        .foregroundStyle(isRecording ? Color.white : QuietInstrumentPalette.ink2)
        .disabled(!isRecording && (isWaking || isSending))
        .help(micHelpText)
        .onHover { isMicHovered = $0 }
        .padding(1)
        .contentShape(Rectangle())
        .focusable(true)
        .focused(context.composerFocus, equals: .voiceButton)
        .overlay {
            if context.focusState.isVoiceButtonFocused
                || context.composerFocus.wrappedValue == .voiceButton
            {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(QuietInstrumentPalette.accent, lineWidth: 2)
                    .padding(-2)
            }
        }
    }

    private var micHelpText: String {
        if isRecording {
            if viewModel.isRecordingSideQuestion {
                return "Stop recording and send to side question"
            }
            if viewModel.isMultiClipVoiceMode {
                return "Stop recording and keep clip as an unsent draft"
            }
            return "Stop recording, keep the clip, and send its transcript"
        }
        if viewModel.isMultiClipVoiceMode {
            return "Record a voice clip to add to unsent drafts (Tab, then Space)"
        }
        return "Record a voice message, transcribe it, and send it (Tab, then Space)"
    }

    private var micBackground: Color {
        if isRecording { return QuietInstrumentPalette.red }
        if isMicHovered { return QuietInstrumentPalette.hover }
        return .clear
    }

    private var multiClipHelpText: String {
        let isOn = viewModel.isMultiClipVoiceMode
        if isRecordingMainVoice {
            return isOn
                ? "Multi-clip voice mode on: this recording will be kept as an unsent draft when stopped"
                : "Multi-clip voice mode off: turn on to keep this recording as an unsent draft instead of auto-sending it"
        }
        return isOn
            ? "Multi-clip voice mode on: record multiple clips as unsent drafts, then click Send"
            : "Multi-clip voice mode off: click to record multiple clips before sending"
    }

    private var multiClipToggleButton: some View {
        let isOn = viewModel.isMultiClipVoiceMode
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button {
            guard !context.rebirthDialog.blocksMainWindow else { return }
            viewModel.toggleMultiClipVoiceMode()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "square.stack")
                    .font(.system(size: 10.5, weight: .medium))
                Text("Multi")
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .foregroundStyle(isOn ? QuietInstrumentPalette.accent : QuietInstrumentPalette.ink3)
            .padding(.horizontal, 7)
            .frame(height: 30)
            .background(
                isOn
                    ? QuietInstrumentPalette.accentSoft
                    : (isMultiClipHovered ? QuietInstrumentPalette.hover : Color.clear),
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    isOn ? QuietInstrumentPalette.accentLine : QuietInstrumentPalette.line,
                    lineWidth: 1
                )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isMultiClipHovered = $0 }
        .help(multiClipHelpText)
        .accessibilityLabel(isOn ? "Disable multi-clip voice mode" : "Enable multi-clip voice mode")
    }

    /// The OK quick-reply button (issue #187): sends `OK` as steer without
    /// touching the draft. It is the Tab cycle's `.quickReplyButton` stop
    /// right after the mic button while shown and enabled (issue #268);
    /// focusing it never sends — only a click or a native button press does.
    private var quickReplyButton: some View {
        let canReply = viewModel.canSendQuickReply(for: entry.key)
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button {
            guard !context.rebirthDialog.blocksMainWindow else { return }
            viewModel.beginQuickReply("OK", for: entry.key)
        } label: {
            Text("OK")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(QuietInstrumentPalette.ink2)
                .frame(width: 30, height: 30)
                .background(canReply && isQuickReplyHovered ? QuietInstrumentPalette.hover : Color.clear, in: shape)
                .overlay(shape.strokeBorder(QuietInstrumentPalette.line, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canReply)
        .opacity(canReply ? 1 : 0.45)
        .onHover { isQuickReplyHovered = $0 }
        .help("Send \"OK\"")
        .accessibilityLabel("Send OK")
        .padding(1)
        .contentShape(Rectangle())
        .focusable(true)
        .focused(context.composerFocus, equals: .quickReplyButton)
        .overlay {
            if context.composerFocus.wrappedValue == .quickReplyButton {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(QuietInstrumentPalette.accent, lineWidth: 2)
                    .padding(-2)
            }
        }
    }

    /// The send button: the accent square with the up arrow.
    private var sendButton: some View {
        Button {
            submit(.steer)
        } label: {
            Image(systemName: "arrow.up")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(viewModel.isInlineSideQuestionComposerActive ? SideQuestionPalette.onAccent : .white)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(viewModel.isInlineSideQuestionComposerActive ? SideQuestionPalette.accent : QuietInstrumentPalette.accent)
        )
        .opacity(canSubmitComposer ? 1 : 0.4)
        .disabled(!canSubmitComposer)
        .help(
            isWaking
                ? "Waking…"
                : (composerSubmitAction == .sendUnsentVoiceClips ? "Send unsent voice clips (↩)" : "Send (↩)")
        )
    }

    // MARK: - Recording row

    /// The recording state (issue #115, restyled): the cancel chip, the red
    /// elapsed clock with its pulsing dot, and the scrolling live wave —
    /// the editor and its send controls hide while it runs.
    private var recordingRow: some View {
        HStack(spacing: 8) {
            Button {
                viewModel.cancelVoiceRecording()
            } label: {
                Text("Cancel ×")
                    .font(.system(size: 12))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(QuietInstrumentPalette.chip)
                    )
                    .foregroundStyle(QuietInstrumentPalette.ink2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Discard the recording without sending")

            if let startedAt = recordingStartedAt {
                TimelineView(.periodic(from: .now, by: 0.5)) { timeline in
                    HStack(spacing: 6) {
                        QuietPulsingDot(color: QuietInstrumentPalette.red)
                        Text(Self.elapsedLabel(from: startedAt, at: timeline.date))
                            .font(.system(size: 13))
                            .monospacedDigit()
                    }
                    .foregroundStyle(QuietInstrumentPalette.red)
                }
            }

            HStack(alignment: .center, spacing: 2) {
                ForEach(Array(liveWave.enumerated()), id: \.offset) { _, height in
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(QuietInstrumentPalette.red.opacity(0.6))
                        .frame(width: 3, height: height)
                }
            }
            .frame(height: 22)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .clipped()
        }
    }

    /// `0:07`-style elapsed label (issue #115's format).
    private static func elapsedLabel(from start: Date, at now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start).rounded()))
        return "\(seconds / 60):\(String(format: "%02d", seconds % 60))"
    }

    // MARK: - Popover sessions

    private var slashPopoverHeader: String {
        switch slashSession.mode {
        case .model: return "Switch model"
        case .thinking: return "Set thinking level"
        default: return "Commands"
        }
    }

    private var slashPopoverItems: [QuietComposerPopover.Item] {
        slashSession.items.map { item in
            QuietComposerPopover.Item(
                id: item.id,
                mono: popoverLabel(for: item),
                detail: popoverDetail(for: item)
            )
        }
    }

    /// Level-1 rows show the command with its leading `/`; level-2 rows show
    /// the item title as typed (Classic's #94 labels).
    private func popoverLabel(for item: SlashCommandItem) -> String {
        switch item.kind {
        case .modelCommand, .thinkingCommand, .skill: return "/\(item.title)"
        case .model, .thinking: return item.title
        }
    }

    private func popoverDetail(for item: SlashCommandItem) -> String? {
        var parts: [String] = []
        switch item.kind {
        case .modelCommand, .thinkingCommand:
            parts.append(item.detail ?? "")
            if !slashSession.isOnline {
                parts.append("offline")
            }
        case .skill, .model:
            parts.append(item.detail ?? "")
        case .thinking:
            return nil
        }
        let joined = parts.filter { !$0.isEmpty }.joined(separator: " — ")
        return joined.isEmpty ? nil : joined
    }

    private var mentionPopoverItems: [QuietComposerPopover.Item] {
        mentionSession.items.map { candidate in
            QuietComposerPopover.Item(
                id: candidate.id,
                mono: "@\(candidate.name)",
                detail: candidate.isOnline ? "online" : "offline",
                isOnline: candidate.isOnline
            )
        }
    }

    private func syncPopoverOpenFlag() {
        composerPopoverOpen.wrappedValue = slashSession.isOpen || mentionSession.isOpen
    }

    private var isEditingSideQuestion: Bool {
        viewModel.isInlineSideQuestionComposerActive || isSideQuestionCommand(viewModel.draft(for: entry.key))
    }

    private func refreshSlashSession() {
        guard !isEditingSideQuestion else {
            slashSession = SlashCommandSession()
            return
        }
        guard !isRecording else { return }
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
        guard !isRecording else { return }
        let bots = viewModel.activeBots
            .filter { !entry.kind.isBotList || $0.key != entry.key }
            .map { BotMentionCandidate(name: $0.key, isOnline: $0.isOnline) }
        mentionSession.update(
            text: viewModel.draft(for: entry.key),
            cursorUTF16: cursorUTF16,
            bots: bots
        )
    }

    private func acceptMention() {
        guard let replacement = mentionSession.accept(
            in: viewModel.draft(for: entry.key),
            cursorUTF16: cursorUTF16
        ) else {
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
            viewModel.beginModelSwitch(to: model)
        case let .setThinking(level):
            viewModel.setDraft("", for: entry.key)
            viewModel.beginThinkingChange(to: level)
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
        guard !context.rebirthDialog.blocksMainWindow else { return }
        let targetKey = entry.key
        guard viewModel.composerSubmitAction(for: targetKey) != .none else { return }
        viewModel.beginSendAction(for: targetKey, mode: mode)
    }

    /// One inline error line above the composer with its dismiss button.
    @ViewBuilder
    private func errorRow(_ text: String, onDismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 11))
            Text(text)
                .font(.system(size: 11.5))
                .textSelection(.enabled)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .help("Dismiss error")
        }
        .foregroundStyle(QuietInstrumentPalette.red)
        .padding(.bottom, 6)
    }
}

private struct UnsentVoiceClipsBarID: Hashable {
    let list: SidebarListKind
    let row: SidebarEntryID
    let session: String
}

private struct QuietUnsentVoiceClipsBar: View {
    let context: SkinRootContext
    let entry: SidebarEntry
    let clips: [VoiceClipItem]
    @State private var isExpanded = false
    /// Per-mount identity for the disclosure registration (issue #311), so
    /// an outgoing bar's `.onDisappear` never wipes an incoming bar's
    /// registration (the activity-trace owner pattern).
    @State private var mountID = UUID()

    private static let rowHeight: CGFloat = 34
    private var viewModel: FleetViewModel { context.viewModel }

    var body: some View {
        let presentation = UnsentVoiceClipsPresentation(clips: clips, isExpanded: isExpanded)
        let discardActions = context.rebirthDialog.blocksMainWindow ? [] : presentation.visibleClips
            .filter { viewModel.canDiscardVoiceClip($0.id) }
            .map { VoiceClipAction.discard($0.id) }
        let enabledDiscards = Set(discardActions)
        let viewportHeight = CGFloat(presentation.viewportRowCount) * Self.rowHeight
        VStack(alignment: .leading, spacing: 4) {
            header(presentation)
                .fixedSize(horizontal: false, vertical: true)
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(presentation.visibleClips) { clip in
                            QuietUnsentVoiceClipRow(
                                clip: clip,
                                player: context.voiceClipPlayer,
                                canPlay: { !context.rebirthDialog.blocksMainWindow },
                                onRetry: retry,
                                canDiscard: enabledDiscards.contains(.discard(clip.id)),
                                isDiscardFocused: context.focusState.focusedVoiceClipAction == .discard(clip.id),
                                onDiscard: discard
                            )
                            .frame(height: Self.rowHeight)
                            .id(clip.id)
                        }
                    }
                }
                .frame(minHeight: Self.rowHeight, idealHeight: viewportHeight, maxHeight: viewportHeight)
                .onChange(of: context.focusState.focusedVoiceClipAction) { _, action in
                    if case let .discard(id)? = action, enabledDiscards.contains(.discard(id)) {
                        proxy.scrollTo(id)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(QuietInstrumentPalette.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(QuietInstrumentPalette.cardLine, lineWidth: 1)
        )
        .padding(.bottom, 6)
        .preference(key: VoiceClipActionFocusPreference.self, value: .init(discards: discardActions))
        .onAppear { registerDisclosure() }
        .onChange(of: clips.count) { _, total in
            if total <= UnsentVoiceClipsPresentation.collapsedLimit {
                isExpanded = false
            }
            registerDisclosure()
        }
        .onDisappear {
            context.focusState.unregisterVoiceClipDisclosure(owner: mountID)
        }
    }

    /// Registers the Show-all disclosure with the window focus state
    /// (issue #311): a Tab-cycle stop only while the batch is larger than
    /// the collapsed limit, activated by the same toggle the click uses.
    /// The captured `@State` storage is reference-backed, so the escaping
    /// closure keeps writing this mount's `isExpanded`.
    private func registerDisclosure() {
        context.focusState.registerVoiceClipDisclosure(
            owner: mountID,
            available: clips.count > UnsentVoiceClipsPresentation.collapsedLimit
        ) {
            toggleExpanded()
        }
    }

    /// One toggle for the click handler and keyboard activation (issue #311);
    /// the rebirth guard matches the click rule (the key monitor is already
    /// inert while the rebirth sheet blocks the main window).
    private func toggleExpanded() {
        guard !context.rebirthDialog.blocksMainWindow else { return }
        isExpanded.toggle()
    }

    private func header(_ presentation: UnsentVoiceClipsPresentation) -> some View {
        let canSend = !viewModel.isInlineSideQuestionComposerActive
            && viewModel.canSendUnsentVoiceClips(for: entry.key)
        return HStack(spacing: 6) {
            QuietPill(text: UnsentVoiceClipsPresentation.badgeText, tone: .accent)
                .fixedSize()
            Text(presentation.statusText)
                .font(.system(size: 11.5))
                .foregroundStyle(QuietInstrumentPalette.ink2)
                .lineLimit(1)
                .help(presentation.statusText)
                .accessibilityLabel(presentation.statusText)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let title = presentation.disclosureTitle {
                Button(title) {
                    toggleExpanded()
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(QuietInstrumentPalette.accent)
                .fixedSize()
                .overlay {
                    if context.focusState.isVoiceClipDisclosureFocused {
                        VoiceClipActionFocusRing()
                    }
                }
            }
            Button {
                guard !context.rebirthDialog.blocksMainWindow else { return }
                let targetKey = entry.key
                viewModel.beginUnsentVoiceClipsSend(for: targetKey)
            } label: {
                Text(presentation.sendButtonTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .fixedSize()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(QuietInstrumentPalette.accent)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(canSend ? 1 : 0.4)
            .disabled(!canSend)
            .help("Join unsent voice transcripts in recording order and send as one message")
            .accessibilityLabel("Send unsent voice clips")
        }
    }

    private func retry(_ clip: VoiceClipItem) {
        guard !context.rebirthDialog.blocksMainWindow,
            !viewModel.isInlineSideQuestionComposerActive,
            viewModel.selectedEntry?.listID == entry.listID,
            viewModel.selectedEntry?.sessionId == entry.sessionId
        else { return }
        viewModel.retryVoiceClip(clip.id, for: entry.key)
    }

    private func discard(_ clip: VoiceClipItem) {
        guard !context.rebirthDialog.blocksMainWindow else { return }
        viewModel.discardVoiceClip(clip.id)
    }
}

private struct QuietUnsentVoiceClipRow: View {
    let clip: VoiceClipItem
    let player: VoiceClipPlayer
    let canPlay: () -> Bool
    let onRetry: (VoiceClipItem) -> Void
    let canDiscard: Bool
    let isDiscardFocused: Bool
    let onDiscard: (VoiceClipItem) -> Void

    var body: some View {
        let isPlaying = player.playingClipID == clip.id && player.isPlaying
        let playbackAction = isPlaying ? "Pause voice clip" : "Play voice clip"
        HStack(spacing: 6) {
            Button {
                guard canPlay() else { return }
                player.toggle(clip: clip)
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .foregroundStyle(QuietInstrumentPalette.accent)
                    .frame(width: 24, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(playbackAction)
            .help(playbackAction)

            Text(VoiceClipDurationFormat.format(clip.duration))
                .monospacedDigit()
                .fixedSize()
                .accessibilityLabel(Text("Duration, \(Duration.seconds(max(0, clip.duration)).formatted(.units(allowed: [.minutes, .seconds], width: .wide)))"))
            TimelineView(.everyMinute) { timeline in
                Text(RelativeTime.format(clip.timestamp, relativeTo: timeline.date))
                    .monospacedDigit()
                    .fixedSize()
                    .accessibilityLabel(Text("Recorded \(clip.timestamp, format: .relative(presentation: .numeric))"))
            }

            Group {
                if clip.isReadyToSend, let transcript = clip.transcript {
                    Text(verbatim: transcript)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .help(transcript)
                } else {
                    VoiceClipTranscriptionStatus(clip: clip, retryColor: QuietInstrumentPalette.accent, onRetry: onRetry)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button("Discard") { onDiscard(clip) }
                .buttonStyle(.borderless)
                .fixedSize()
                .disabled(!canDiscard)
                .overlay {
                    if canDiscard && isDiscardFocused {
                        VoiceClipActionFocusRing()
                    }
                }
                .help("Remove from Unsent without deleting the recording")
                .accessibilityLabel("Discard unsent voice clip")
        }
        .font(.system(size: 11.5))
        .foregroundStyle(QuietInstrumentPalette.ink2)
        .accessibilityElement(children: .contain)
    }
}

struct VoiceClipActionFocusRing: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 4)
            .strokeBorder(QuietInstrumentPalette.accent, lineWidth: 2)
            .padding(-3)
            .allowsHitTesting(false)
    }
}

/// The pulsing status dot (issue #149): the recording clock's red dot that
/// breathes at 1 Hz.
struct QuietPulsingDot: View {
    var color: Color = QuietInstrumentPalette.red

    @State private var isDimmed = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .opacity(isDimmed ? 0.3 : 1)
            .animation(.easeInOut(duration: 0.5).repeatForever(autoreverses: true), value: isDimmed)
            .onAppear { isDimmed = true }
    }
}

/// The composer's inline popover (issues #94, #107, #149): the 360 pt
/// chrome card above the composer's top-left corner — a small header, then
/// the rows with their monospaced command column and secondary detail; the
/// selected row takes the accent with white text, and hovering a row moves
/// the selection so Return always accepts what is under the pointer.
struct QuietComposerPopover: View {
    struct Item: Identifiable {
        let id: String
        let mono: String
        let detail: String?
        var isOnline: Bool? = nil
    }

    let header: String
    let items: [Item]
    let selectedIndex: Int
    /// Accepts the row (click or Return): completes the command or mention.
    let onSelect: (Int) -> Void
    /// Moves the selection without accepting (hover), so Return always
    /// accepts the row under the pointer.
    var onHoverSelect: (Int) -> Void = { _ in }

    static let rowHeight: CGFloat = 28
    static let maxVisibleRows = 8
    static let verticalPadding: CGFloat = 6
    static let headerHeight: CGFloat = 20

    static func listHeight(rowCount: Int) -> CGFloat {
        CGFloat(min(max(rowCount, 1), maxVisibleRows)) * rowHeight + verticalPadding * 2
    }

    /// The popover's total rendered height, so the caller can offset it
    /// cleanly above the composer card.
    static func totalHeight(rowCount: Int) -> CGFloat {
        headerHeight + 2 + listHeight(rowCount: rowCount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(header)
                .font(.system(size: 11))
                .foregroundStyle(QuietInstrumentPalette.ink3)
                .padding(.horizontal, 8)
                .frame(height: Self.headerHeight, alignment: .leading)

            if items.isEmpty {
                Text("No matches")
                    .font(.system(size: 12.5))
                    .foregroundStyle(QuietInstrumentPalette.ink3)
                    .padding(.horizontal, 8)
                    .frame(height: Self.rowHeight, alignment: .leading)
                    .padding(.vertical, Self.verticalPadding)
            } else {
                ScrollView {
                    ScrollViewReader { proxy in
                        VStack(spacing: 0) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                row(item, index: index)
                                    .id(item.id)
                            }
                        }
                        .padding(.vertical, Self.verticalPadding)
                        .onAppear { scrollToSelection(proxy) }
                        .onChange(of: selectedIndex) { _, _ in scrollToSelection(proxy) }
                    }
                }
                .frame(height: Self.listHeight(rowCount: items.count))
            }
        }
        .padding(5)
        .frame(width: 360, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(QuietInstrumentPalette.chrome)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(QuietInstrumentPalette.line, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
    }

    @ViewBuilder
    private func row(_ item: Item, index: Int) -> some View {
        let isSelected = index == selectedIndex
        HStack(spacing: 10) {
            if let isOnline = item.isOnline {
                QuietStatusDot(isOnline: isOnline)
            }
            Text(item.mono)
                .font(.system(size: 12, design: .monospaced))
                .frame(minWidth: 90, alignment: .leading)
            if let detail = item.detail {
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(isSelected ? Color.white.opacity(0.8) : QuietInstrumentPalette.ink3)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(height: Self.rowHeight)
        .contentShape(Rectangle())
        .background(
            Group {
                if isSelected {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(QuietInstrumentPalette.accent)
                }
            }
        )
        .foregroundStyle(isSelected ? Color.white : QuietInstrumentPalette.ink)
        // Hovering moves the selection (the design's behavior), so Return
        // accepts the row under the pointer; the click accepts immediately.
        .onHover { hovering in
            if hovering, index != selectedIndex { onHoverSelect(index) }
        }
        .onTapGesture { onSelect(index) }
    }

    private func scrollToSelection(_ proxy: ScrollViewProxy) {
        guard items.indices.contains(selectedIndex) else { return }
        proxy.scrollTo(items[selectedIndex].id, anchor: .center)
    }
}

// MARK: - Status line

/// The status line (issue #149): one row of quiet, clickable segments — the
/// model and thinking menus, the activity detail, the cumulative token
/// counts, the `ctx` readout (amber at 80%+), and the subagent toggle. Only
/// state earns color; the rest stays ink-3.
struct QuietInstrumentStatusLine: View {
    let context: SkinRootContext
    let entry: SidebarEntry

    private var viewModel: FleetViewModel { context.viewModel }

    @State private var isHeartbeatPopoverShown = false

    private var contextStats: ContextStats? { entry.isOnline ? viewModel.contextStats : nil }

    private var metadataItems: [StatusLineItem] {
        if let status = entry.status {
            return StatusLineFormat.items(
                status,
                subagents: viewModel.selectedSubagentLineInfo,
                heartbeats: viewModel.heartbeatJobs,
                thinkingDisplay: viewModel.thinkingDisplay,
                isOnline: entry.isOnline
            )
        }
        var fallback: [StatusLineItem] = []
        if let subagents = viewModel.selectedSubagentLineInfo {
            fallback.append(.subagents(subagents))
        }
        return fallback
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let error = viewModel.statusActionError {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 10))
                    Text(error)
                        .font(.system(size: 11.5))
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Button {
                        viewModel.clearStatusActionError()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss error")
                }
                .foregroundStyle(QuietInstrumentPalette.red)
            }

            if let notice = viewModel.selectedRebirthNotice {
                Text(notice.text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(QuietInstrumentPalette.ink3)
                    .padding(.horizontal, 7)
            }

            statusControls
                .font(.system(size: 11.5))
                .foregroundStyle(QuietInstrumentPalette.ink3)
                .statusLineHoverTooltipHost()
                .help(contextStats == nil ? StatusLineFormat.lineUsageTooltip(entry.status) : "")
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
                        // Capture synchronously at tap time (Classic's #87
                        // pattern): the dismissal cancels the pending switch
                        // before a deferred Task could read it.
                        let pending = viewModel.pendingModelSwitch
                        viewModel.beginConfirmedModelSwitch(pending)
                    }
                    Button("Cancel", role: .cancel) {
                        viewModel.cancelModelSwitch()
                    }
                }
        }
    }

    @ViewBuilder
    private var statusControls: some View {
        if let rebirthItem = viewModel.selectedRebirthItem {
            QuietRebirthStatusLayout {
                HStack(spacing: 4) { metadata(allowsCompression: true) }
                    .lineLimit(1)
                QuietRebirthStatusGroup(
                    item: rebirthItem,
                    stats: contextStats,
                    usageTip: StatusLineFormat.contextTooltip(entry.status),
                    onRebirth: context.showRebirthConfirmation,
                    onDismiss: viewModel.dismissRebirthRequest
                )
            }
        } else {
            HStack(spacing: 4) {
                metadata(allowsCompression: false)
                if let contextStats {
                    QuietContextStatusReadout(stats: contextStats, usageTip: StatusLineFormat.contextTooltip(entry.status))
                }
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private func metadata(allowsCompression: Bool) -> some View {
        SideQuestionToggle(viewModel: viewModel)
        ForEach(Array(metadataItems.enumerated()), id: \.offset) { _, item in
            itemView(for: item, allowsCompression: allowsCompression)
        }
    }

    /// Refetch the model list when the selected row or its live session
    /// changes (Classic's load key).
    private var statusLoadKey: String {
        "\(entry.listID.list.rawValue)/\(entry.listID.key)/\(entry.activeSessionId ?? "-")"
    }

    /// The context-window warning (issue #89): only this case still
    /// confirms a model switch.
    private var modelConfirmationTitle: String {
        guard let pending = viewModel.pendingModelSwitch else { return "" }
        let from = pending.fromModelName ?? "current model"
        let tokens = pending.contextTokens.map { "\($0) tokens" } ?? "the current context"
        let window = pending.targetContextWindow.map { "\($0) tokens" } ?? "its context window"
        return "Switch \(pending.entryName) from \(from) to \(pending.toModel.displayName)? "
            + "\(tokens) exceeds \(pending.toModel.displayName)'s context window (\(window))."
    }

    @ViewBuilder
    private func itemView(for item: StatusLineItem, allowsCompression: Bool) -> some View {
        switch item {
        case let .model(name):
            if entry.isOnline {
                modelMenu(currentName: name, allowsCompression: allowsCompression)
            } else {
                segmentText(name)
            }

        case .thinking:
            let display = viewModel.thinkingDisplay
            if display.isInteractive && entry.isOnline {
                thinkingMenu(display, allowsCompression: allowsCompression)
            } else {
                thinkingLabel(display.valueText)
                    .help(display.tooltip ?? "")
            }

        case .subagents(let info):
            Button {
                viewModel.toggleSubagentPanel()
            } label: {
                Text(item.text)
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
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(
                        info?.hasUnopenedFailure == true
                            ? QuietInstrumentPalette.red.opacity(0.12)
                            : (info?.runningCount ?? 0) > 0
                                ? QuietInstrumentPalette.accentSoft
                                : Color.clear
                    )
            )
            .help(SubagentLinePresentation.tooltip(info))

        case .cron:
            Button {
                isHeartbeatPopoverShown = true
            } label: {
                Text(item.text)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(
                viewModel.heartbeatJobs.isEmpty
                    ? QuietInstrumentPalette.ink3
                    : QuietInstrumentPalette.accent
            )
            .help("Active heartbeats — click for details")
            .popover(isPresented: $isHeartbeatPopoverShown, arrowEdge: .top) {
                QuietHeartbeatsPopover(viewModel: viewModel)
            }

        case let .context(stats):
            QuietContextStatusReadout(stats: stats, usageTip: StatusLineFormat.contextTooltip(entry.status))

        case .activity, .queued, .steering, .followUps:
            segmentText(item.text)
        }
    }

    /// One non-interactive segment: quiet text on the 5 pt chip shape.
    private func segmentText(_ text: String) -> some View {
        Text(text)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .lineLimit(1)
    }

    private func modelMenu(currentName: String, allowsCompression: Bool) -> some View {
        Menu {
            if viewModel.availableModels.isEmpty {
                Section(viewModel.isFetchingModels ? "Loading models…" : "No models reported") {}
            }
            ForEach(viewModel.availableModels, id: \.modelID) { model in
                Button {
                    viewModel.beginModelSwitch(to: model)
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
            HStack(spacing: 4) {
                if viewModel.isFetchingModels {
                    QuietSpinner(size: 9)
                }
                Text(currentName)
                    .lineLimit(1)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .fixedSize(horizontal: !allowsCompression, vertical: true)
        .disabled(!entry.isOnline)
        .help("Switch model")
    }

    private func thinkingMenu(_ display: ThinkingLevelDisplay, allowsCompression: Bool) -> some View {
        Menu {
            ForEach(display.selectableLevels, id: \.rawValue) { level in
                Button {
                    viewModel.beginThinkingChange(to: level)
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
        .fixedSize(horizontal: !allowsCompression, vertical: true)
        .help("Switch thinking level")
    }

    private func thinkingLabel(_ valueText: String) -> some View {
        Text("thinking \(valueText)")
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
    }
}

/// The heartbeats popover (issue #38, restyled): the selected session's
/// registered `rlm_heartbeat` jobs on the design's chrome card.
private struct QuietHeartbeatsPopover: View {
    let viewModel: FleetViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Heartbeats")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(QuietInstrumentPalette.ink)
                if viewModel.isFetchingHeartbeats {
                    QuietSpinner(size: 9)
                }
                Spacer(minLength: 0)
            }
            if let error = viewModel.heartbeatError {
                Text(error)
                    .font(.system(size: 11.5))
                    .foregroundStyle(QuietInstrumentPalette.red)
                    .lineLimit(3)
            } else if viewModel.heartbeatJobs.isEmpty && !viewModel.isFetchingHeartbeats {
                Text("No active heartbeats.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(QuietInstrumentPalette.ink3)
            } else {
                ForEach(Array(viewModel.heartbeatJobs.enumerated()), id: \.offset) { index, job in
                    QuietHeartbeatRow(job: job)
                    if index < viewModel.heartbeatJobs.count - 1 {
                        QuietHairline()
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

private struct QuietHeartbeatRow: View {
    let job: HeartbeatJob

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(job.label ?? "heartbeat")
                    .font(.system(size: 12.5))
                    .foregroundStyle(QuietInstrumentPalette.ink)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(job.scheduleExpression ?? "")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(QuietInstrumentPalette.ink3)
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
            .font(.system(size: 11))
            .foregroundStyle(QuietInstrumentPalette.ink3)
            if let prompt = job.prompt {
                Text(prompt)
                    .font(.system(size: 11))
                    .foregroundStyle(QuietInstrumentPalette.ink4)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
        }
        .padding(.vertical, 3)
    }
}
