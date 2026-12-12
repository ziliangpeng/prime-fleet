import AppKit
import FleetCore
import SwiftUI

/// The Ember & Graphite composer (issue #150): the design's input well —
/// the panel-surface editor with its ember focus ring, the square mic and
/// send buttons, and the red recording bar that replaces the editor while
/// a voice clip is captured. The editor itself is the shared
/// IME-safe `ComposerTextEditor`, and the slash / mention popovers are the
/// shared pure state machines rendered in the design's popover chrome, so
/// every keyboard behaviour matches the Classic composer.
struct EmberGraphiteComposer: View {
    let viewModel: FleetViewModel
    let entry: SidebarEntry
    /// The window's shared keyboard-focus binding: the editor registers as
    /// `.composer`, the mic/stop button as `.voiceButton`.
    var composerFocus: FocusState<AppFocusTarget?>.Binding
    /// The window's live focus state: the popover-open flag the Tab-cycle
    /// key monitor reads, and the mic button's focus flag.
    let focusState: WindowFocusState

    /// The active skin's tokens, injected by the window shell.
    @Environment(\.fleetSkin) private var skin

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

    private var isWaking: Bool { viewModel.isWaking(entry.key) }
    private var isSending: Bool { viewModel.isSending(entry.key) }
    private var canSend: Bool { viewModel.canSendDraft(for: entry.key) }

    private var isRecording: Bool {
        if case .recording = viewModel.voiceInputState { return true }
        return false
    }

    private var isEditorFocused: Bool {
        composerFocus.wrappedValue == .composer
    }

    private var draftBinding: Binding<String> {
        Binding(
            get: { viewModel.draft(for: entry.key) },
            set: { viewModel.setDraft($0, for: entry.key) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            errorLines

            SideQuestionInlineCard(viewModel: viewModel)
            SideQuestionComposerContext(viewModel: viewModel)
            if isRecording {
                recordingBar
            } else {
                inputRow
            }

            if let slashError = slashSession.inlineError {
                Text(slashError)
                    .font(.system(size: 10.5))
                    .foregroundStyle(EmberGraphitePalette.red)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .onAppear {
            refreshSlashSession()
            refreshMentionSession()
            syncPopoverOpenFlag()
        }
        .onDisappear {
            focusState.isComposerPopoverOpen = false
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

    // MARK: - Error / wake lines

    /// The inline send / voice error lines above the input row.
    @ViewBuilder
    private var errorLines: some View {
        if let error = viewModel.sendError(for: entry.key) {
            inlineError(error) {
                viewModel.clearSendError(for: entry.key)
            }
        }
        if let voiceError = viewModel.voiceInputError {
            inlineError(voiceError) {
                viewModel.clearVoiceInputError()
            }
        }
        if isWaking {
            HStack(spacing: 6) {
                EmberGraphiteSpinner(size: 9)
                Text("waking…")
                    .font(EmberGraphitePalette.mono(10.5))
                    .foregroundStyle(EmberGraphitePalette.faint)
            }
        }
    }

    private func inlineError(_ text: String, onDismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("✗")
                .font(.system(size: 10, weight: .bold))
            Text(text)
                .font(.system(size: 11))
                .textSelection(.enabled)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .help("Dismiss error")
        }
        .foregroundStyle(EmberGraphitePalette.red)
    }

    // MARK: - Input row

    private var inputRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            editorBox
            micButton
            if !viewModel.isInlineSideQuestionComposerActive {
                quickReplyButton
            }
            sendButton
        }
    }

    /// The editor well: the panel surface, the 1 pt border that takes the
    /// ember accent while focused, and the popover chrome above it.
    private var editorBox: some View {
        ZStack(alignment: .topLeading) {
            if viewModel.draft(for: entry.key).isEmpty && !isComposing {
                Text(placeholderText)
                    .font(skin.composerFont)
                    .foregroundStyle(EmberGraphitePalette.faint)
                    .padding(.horizontal, skin.composerPlaceholderPadding.width)
                    .padding(.vertical, skin.composerPlaceholderPadding.height)
                    .allowsHitTesting(false)
            }

            ComposerTextEditor(
                text: draftBinding,
                dynamicHeight: $editorHeight,
                isComposing: $isComposing,
                isDisabled: !viewModel.isInlineSideQuestionComposerActive && (isWaking || isSending),
                focusToken: viewModel.pendingInputFocusRequestID,
                consumeFocusToken: viewModel.consumeInputFocusRequest,
                fontSize: skin.composerFontSize,
                fontWeight: skin.composerFontWeight,
                textColor: EmberGraphitePalette.text,
                inset: skin.composerInset,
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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(EmberGraphitePalette.composerField)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    viewModel.isInlineSideQuestionComposerActive ? SideQuestionPalette.accent
                        : (isEditorFocused ? EmberGraphitePalette.accent : EmberGraphitePalette.hairlineStrong),
                    lineWidth: 1
                )
        )
        .shadow(
            color: isEditorFocused
                ? (viewModel.isInlineSideQuestionComposerActive ? SideQuestionPalette.accent.opacity(0.20) : EmberGraphitePalette.focusGlow)
                : .clear,
            radius: 4
        )
        .overlay(alignment: .topLeading) {
            // The mention popover wins while open; its `@` token and the
            // slash popover's leading `/` can never be live at once.
            if mentionSession.isOpen {
                EmberGraphiteMentionPopover(
                    items: mentionSession.items,
                    selectedIndex: mentionSession.selectedIndex,
                    onSelect: { index in
                        mentionSession.select(index)
                        acceptMention()
                    }
                )
                .offset(
                    y: -(EmberGraphiteMentionPopover.totalHeight(rowCount: mentionSession.items.count) + 8)
                )
            } else if slashSession.isOpen {
                EmberGraphiteSlashPopover(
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
                    y: -(EmberGraphiteSlashPopover.totalHeight(
                        rowCount: slashSession.items.count,
                        mode: slashSession.mode
                    ) + 8)
                )
            }
        }
    }

    private var placeholderText: String {
        if viewModel.isInlineSideQuestionComposerActive { return "Ask a side question…" }
        let noun = entry.kind.rowNoun.lowercased()
        if entry.isOnline {
            return "Message \(entry.displayName)…  ( / commands · @ mentions )"
        }
        return "Message \(entry.displayName) (wakes offline \(noun))…"
    }

    // MARK: - Buttons

    /// The mic button: the square graphite button with the ember focus ring
    /// while it owns the Tab cycle (Space then records, issue #119).
    private var micButton: some View {
        let isFocused = focusState.isVoiceButtonFocused || composerFocus.wrappedValue == .voiceButton
        return voiceFocus(
            Button {
                viewModel.startVoiceRecording(for: entry)
            } label: {
                Image(systemName: "mic")
                    .font(.system(size: 13))
                    .foregroundStyle(EmberGraphitePalette.dim)
                    .frame(width: 34, height: 34)
                    .background(
                        RoundedRectangle(cornerRadius: 9)
                            .strokeBorder(EmberGraphitePalette.hairlineStrong, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .disabled(isWaking || isSending)
            .help("Record a voice message, transcribe it, and send it")
        )
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(EmberGraphitePalette.micFocusGlow)
                .opacity(isFocused ? 1 : 0)
        )
    }

    private var quickReplyButton: some View {
        let canReply = viewModel.canSendQuickReply(for: entry.key)
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return Button {
            Task { await viewModel.sendQuickReply("OK", for: entry.key) }
        } label: {
            Text("OK")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(EmberGraphitePalette.dim)
                .frame(width: 34, height: 34)
                .background(canReply && isQuickReplyHovered ? EmberGraphitePalette.pinnedHoverWash : Color.clear, in: shape)
                .overlay(shape.strokeBorder(EmberGraphitePalette.hairlineStrong, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canReply)
        .opacity(canReply ? 1 : 0.45)
        .onHover { isQuickReplyHovered = $0 }
        .help("Send \"OK\"")
        .accessibilityLabel("Send OK")
    }

    /// The send button: the filled ember square with the ink arrow.
    private var sendButton: some View {
        Button {
            submit(.steer)
        } label: {
            Image(systemName: "arrow.up")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(viewModel.isInlineSideQuestionComposerActive ? SideQuestionPalette.onAccent : EmberGraphitePalette.accentInk)
                .frame(width: 34, height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 9)
                        .fill(viewModel.isInlineSideQuestionComposerActive
                              ? SideQuestionPalette.accent.opacity(canSend ? 1 : 0.42)
                              : (canSend ? EmberGraphitePalette.accent : EmberGraphitePalette.hairline))
                )
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .help(isWaking ? "Waking…" : "Send (↩)")
    }

    /// The mic/stop button's keyboard-focus treatment (issues #119, #123):
    /// focusable and bound to `.voiceButton`, with the ember ring whenever
    /// the cycle stops here.
    private func voiceFocus<Button: View>(_ button: Button) -> some View {
        button
            .contentShape(Rectangle())
            .focusable(true)
            .focused(composerFocus, equals: .voiceButton)
            .overlay {
                if focusState.isVoiceButtonFocused || composerFocus.wrappedValue == .voiceButton {
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(EmberGraphitePalette.accent, lineWidth: 2)
                }
            }
    }

    // MARK: - Recording bar

    /// The red recording bar that replaces the editor while a clip is
    /// captured: the pulsing dot, Cancel, the live timer, and the stop-and-
    /// send button in the mic button's slot.
    private var recordingBar: some View {
        HStack(spacing: 10) {
            if case let .recording(_, startedAt) = viewModel.voiceInputState {
                EmberGraphitePulseDot()
                Button {
                    viewModel.cancelVoiceRecording()
                } label: {
                    Text("Cancel ×")
                        .font(.system(size: 11.5))
                        .foregroundStyle(EmberGraphitePalette.red)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .strokeBorder(EmberGraphitePalette.red, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help("Discard the recording without sending")
                TimelineView(.periodic(from: .now, by: 0.5)) { timeline in
                    let seconds = max(0, Int(timeline.date.timeIntervalSince(startedAt).rounded()))
                    Text("\(seconds / 60):\(String(format: "%02d", seconds % 60))")
                        .font(EmberGraphitePalette.mono(12))
                        .foregroundStyle(EmberGraphitePalette.red)
                        .monospacedDigit()
                        .frame(minWidth: 38, alignment: .leading)
                }
                Spacer(minLength: 0)
                voiceFocus(
                    Button {
                        Task { await viewModel.stopAndSendVoiceRecording() }
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(
                                RoundedRectangle(cornerRadius: 9)
                                    .fill(EmberGraphitePalette.red)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Stop recording, keep the clip, and send its transcript")
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Popover wiring

    /// Reports the popover-open flag to the window (issue #119).
    private func syncPopoverOpenFlag() {
        focusState.isComposerPopoverOpen = slashSession.isOpen || mentionSession.isOpen
    }

    /// Recompute the slash popover's pure state from the current draft and
    /// sources (issue #94).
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

    /// Recompute the mention popover's pure state (issue #107): the roster's
    /// active bots minus the row itself when chatting with a bot.
    private func refreshMentionSession() {
        guard !isEditingSideQuestion else {
            mentionSession = BotMentionSession()
            return
        }
        guard !isRecording else { return }
        let bots = viewModel.activeBots
            .filter { entry.kind != .bots || $0.key != entry.key }
            .map { BotMentionCandidate(name: $0.key, isOnline: $0.isOnline) }
        mentionSession.update(
            text: viewModel.draft(for: entry.key),
            cursorUTF16: cursorUTF16,
            bots: bots
        )
    }

    /// Accept the mention popover's selected row (issue #107): replaces the
    /// `@<query>` token with `@<bot-name> ` and places the caret after it.
    private func acceptMention() {
        guard let replacement = mentionSession.accept(in: viewModel.draft(for: entry.key)) else {
            return
        }
        cursorUTF16 = replacement.cursorUTF16
        pendingCursorUTF16 = replacement.cursorUTF16
        viewModel.setDraft(replacement.text, for: entry.key)
    }

    /// Apply an accepted slash popover row (issue #94).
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

    private func submit(_ mode: SendMode) {
        guard canSend else { return }
        let targetKey = entry.key
        Task {
            await viewModel.sendMessage(for: targetKey, mode: mode)
        }
    }
}

/// The recording dot's pulse.
private struct EmberGraphitePulseDot: View {
    @State private var isPulsing = false

    var body: some View {
        Circle()
            .fill(EmberGraphitePalette.red)
            .frame(width: 8, height: 8)
            .opacity(isPulsing ? 0.35 : 1)
            .animation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true), value: isPulsing)
            .onAppear { isPulsing = true }
    }
}

/// The slash-command popover in the design's chrome (issue #94): the
/// `--menu-bg` surface, the uppercase mono head, and the `pc / pd` rows with
/// the ember selection wash.
struct EmberGraphiteSlashPopover: View {
    let items: [SlashCommandItem]
    let mode: SlashCommandMode
    let selectedIndex: Int
    let isOnline: Bool
    let onSelect: (Int) -> Void

    static let rowHeight: CGFloat = 26
    static let maxVisibleRows = 8
    static let verticalPadding: CGFloat = 5
    static let headerHeight: CGFloat = 20
    static let headerTopPadding: CGFloat = 8
    static let headerSpacing: CGFloat = 2
    static let popoverWidth: CGFloat = 290

    static func listHeight(rowCount: Int) -> CGFloat {
        CGFloat(min(max(rowCount, 1), maxVisibleRows)) * rowHeight + verticalPadding * 2
    }

    static func totalHeight(rowCount: Int, mode: SlashCommandMode) -> CGFloat {
        let list = listHeight(rowCount: rowCount)
        guard mode == .model || mode == .thinking else { return list }
        return headerTopPadding + headerHeight + headerSpacing + list
    }

    private var header: String? {
        switch mode {
        case .model: return "Switch model"
        case .thinking: return "Set thinking level"
        case .commands, .closed: return nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.headerSpacing) {
            if let header {
                popHead(header)
            }
            if items.isEmpty {
                Text(emptyText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(EmberGraphitePalette.faint)
                    .padding(.horizontal, 12)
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
        .frame(width: Self.popoverWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(EmberGraphitePalette.menuBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(EmberGraphitePalette.menuBorder, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
    }

    private var emptyText: String {
        switch mode {
        case .model: return "No matching models"
        case .thinking: return "No matching levels"
        case .commands, .closed: return "No matching commands"
        }
    }

    private func popHead(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10.5, weight: .bold))
            .tracking(0.7)
            .foregroundStyle(EmberGraphitePalette.faint)
            .padding(.horizontal, 12)
            .frame(height: Self.headerHeight, alignment: .leading)
            .padding(.top, Self.headerTopPadding)
    }

    private func scrollToSelection(_ proxy: ScrollViewProxy) {
        guard items.indices.contains(selectedIndex) else { return }
        proxy.scrollTo(items[selectedIndex].id, anchor: .center)
    }

    @ViewBuilder
    private func row(_ item: SlashCommandItem, index: Int) -> some View {
        let isSelected = index == selectedIndex
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label(for: item))
                .font(EmberGraphitePalette.mono(12))
                .foregroundStyle(EmberGraphitePalette.accent)
                .frame(minWidth: 74, alignment: .leading)
            Text(detail(for: item) ?? "")
                .font(.system(size: 11))
                .foregroundStyle(EmberGraphitePalette.faint)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(height: Self.rowHeight, alignment: .center)
        .contentShape(Rectangle())
        .background(
            isSelected
                ? RoundedRectangle(cornerRadius: 5).fill(EmberGraphitePalette.selection)
                : nil
        )
        .onTapGesture { onSelect(index) }
    }

    private func label(for item: SlashCommandItem) -> String {
        switch item.kind {
        case .modelCommand, .thinkingCommand, .skill: return "/\(item.title)"
        case .model, .thinking: return item.title
        }
    }

    private func detail(for item: SlashCommandItem) -> String? {
        var parts: [String] = []
        switch item.kind {
        case .modelCommand, .thinkingCommand:
            parts.append(item.detail ?? "")
            if !isOnline {
                parts.append("offline")
            }
        case .skill:
            parts.append(item.detail ?? "")
        case .model:
            parts.append(item.detail ?? "")
        case .thinking:
            return nil
        }
        let joined = parts.filter { !$0.isEmpty }.joined(separator: " — ")
        return joined.isEmpty ? nil : joined
    }
}

/// The `@` bot-mention popover in the same chrome (issue #107): the
/// uppercase mono head and one row per candidate bot with its status dot.
struct EmberGraphiteMentionPopover: View {
    let items: [BotMentionCandidate]
    let selectedIndex: Int
    let onSelect: (Int) -> Void

    static let rowHeight: CGFloat = 26
    static let maxVisibleRows = 8
    static let verticalPadding: CGFloat = 5
    static let headerHeight: CGFloat = 20
    static let headerTopPadding: CGFloat = 8
    static let headerSpacing: CGFloat = 2
    static let popoverWidth: CGFloat = 290

    static func listHeight(rowCount: Int) -> CGFloat {
        CGFloat(min(max(rowCount, 1), maxVisibleRows)) * rowHeight + verticalPadding * 2
    }

    static func totalHeight(rowCount: Int) -> CGFloat {
        headerTopPadding + headerHeight + headerSpacing + listHeight(rowCount: rowCount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.headerSpacing) {
            Text("Mention a bot".uppercased())
                .font(.system(size: 10.5, weight: .bold))
                .tracking(0.7)
                .foregroundStyle(EmberGraphitePalette.faint)
                .padding(.horizontal, 12)
                .frame(height: Self.headerHeight, alignment: .leading)
                .padding(.top, Self.headerTopPadding)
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
        .frame(width: Self.popoverWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(EmberGraphitePalette.menuBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(EmberGraphitePalette.menuBorder, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
    }

    private func scrollToSelection(_ proxy: ScrollViewProxy) {
        guard items.indices.contains(selectedIndex) else { return }
        proxy.scrollTo(items[selectedIndex].id, anchor: .center)
    }

    @ViewBuilder
    private func row(_ item: BotMentionCandidate, index: Int) -> some View {
        let isSelected = index == selectedIndex
        HStack(spacing: 8) {
            EmberGraphiteStatusDot(isOnline: item.isOnline)
            Text("@\(item.name)")
                .font(EmberGraphitePalette.mono(12))
                .foregroundStyle(EmberGraphitePalette.accent)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(height: Self.rowHeight)
        .contentShape(Rectangle())
        .background(
            isSelected
                ? RoundedRectangle(cornerRadius: 5).fill(EmberGraphitePalette.selection)
                : nil
        )
        .onTapGesture { onSelect(index) }
    }
}
