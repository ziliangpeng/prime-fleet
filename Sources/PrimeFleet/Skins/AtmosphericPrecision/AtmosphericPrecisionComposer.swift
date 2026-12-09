import AppKit
import FleetCore
import SwiftUI

/// The Atmospheric Precision composer dock (issue #148): the bespoke
/// bottom bar — a floating composer card (white, hairline-bordered, cobalt
/// focus ring) holding the shared `ComposerTextEditor`, the key-cue line
/// with kbd chips, the Send button and the mic slot whose Stop state keeps
/// the exact same frame, the inline slash / mention popovers above the
/// card, and the read-only status line (model & thinking menus, live
/// activity, ctx pill, subagent toggle) below it. All key handling, voice
/// input and popover state machines are the shared ones, so every live
/// behavior of the Classic input bar keeps working unchanged.
struct AtmosphericPrecisionComposer: View {
    let context: SkinRootContext
    let entry: SidebarEntry

    @Environment(\.fleetSkin) private var skin

    private var viewModel: FleetViewModel { context.viewModel }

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
    private var sendError: String? { viewModel.sendError(for: entry.key) }
    private var canSend: Bool { viewModel.canSendDraft(for: entry.key) }
    private var isComposerFocused: Bool {
        context.composerFocus.wrappedValue == .composer
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            errorLines
            composerCard
            if let slashError = slashSession.inlineError {
                Text(slashError)
                    .font(.system(size: 11))
                    .foregroundStyle(skin.statusError)
            }
            AtmosphericPrecisionStatusLine(context: context, entry: entry)
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(AtmosphericPrecisionPalette.canvasBackground)
        .overlay(alignment: .top) {
            AtmosphericPrecisionHairline()
        }
        .onAppear {
            refreshSlashSession()
            refreshMentionSession()
            syncPopoverOpenFlag()
        }
        .onDisappear {
            context.focusState.isComposerPopoverOpen = false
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

    // MARK: - Error lines

    /// The inline error lines above the card: a failed send, a failed wake,
    /// or a voice-input failure, each with its dismiss action.
    @ViewBuilder
    private var errorLines: some View {
        if let error = sendError {
            inlineError(error, dismiss: { viewModel.clearSendError(for: entry.key) })
        }
        if let voiceError = viewModel.voiceInputError {
            inlineError(voiceError, dismiss: viewModel.clearVoiceInputError)
        }
    }

    private func inlineError(_ text: String, dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(skin.statusError)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(skin.statusError)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
            .help("Dismiss error")
        }
    }

    // MARK: - Composer card

    /// The floating composer card (issue #148): the editor area and the
    /// key-cue / action footer inside one card chrome — white surface,
    /// hairline border, soft shadow, and the cobalt focus ring while the
    /// composer is focused.
    private var composerCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            editorArea
            footerControls
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .padding(.top, 8)
        .padding(.bottom, 7)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(AtmosphericPrecisionPalette.composerBackground)
                .shadow(color: AtmosphericPrecisionPalette.composerShadow, radius: 8, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(
                    isComposerFocused ? skin.accent : AtmosphericPrecisionPalette.hairlineStrong,
                    lineWidth: 1
                )
        )
        .overlay {
            if isComposerFocused {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(skin.accent.opacity(0.30), lineWidth: 3)
            }
        }
        .overlay(alignment: .topLeading) {
            // The inline popovers sit directly above the card (issues #94,
            // #107): the mention popover wins while open.
            if mentionSession.isOpen {
                AtmosphericPrecisionMentionPopover(
                    items: mentionSession.items,
                    selectedIndex: mentionSession.selectedIndex,
                    onSelect: { index in
                        mentionSession.select(index)
                        acceptMention()
                    }
                )
                .offset(
                    y: -(AtmosphericPrecisionMentionPopover.totalHeight(rowCount: mentionSession.items.count) + 4)
                )
            } else if slashSession.isOpen {
                AtmosphericPrecisionSlashPopover(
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
                    y: -(AtmosphericPrecisionSlashPopover.totalHeight(
                        rowCount: slashSession.items.count,
                        mode: slashSession.mode
                    ) + 4)
                )
            }
        }
    }

    /// The editor area: the shared `ComposerTextEditor` with its floating
    /// placeholder.
    private var editorArea: some View {
        ZStack(alignment: .topLeading) {
            if viewModel.draft(for: entry.key).isEmpty && !isComposing {
                Text(placeholderText)
                    .font(.system(size: 13.5))
                    .foregroundStyle(AtmosphericPrecisionPalette.textQuaternary)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 11)
                    .allowsHitTesting(false)
            }

            ComposerTextEditor(
                text: draftBinding,
                dynamicHeight: $editorHeight,
                isComposing: $isComposing,
                isDisabled: isWaking || isSending,
                focusToken: viewModel.inputFocusRequestID,
                fontSize: 13.5,
                fontWeight: .regular,
                textColor: AtmosphericPrecisionPalette.textPrimary,
                inset: CGSize(width: 4, height: 9),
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
            .frame(height: editorHeight)
        }
    }

    // MARK: - Footer controls

    /// The card's footer: the key-cue line on the left; Send, the recording
    /// controls and the mic slot on the right. The mic and its Stop state
    /// share one 30×28 slot so the row's edge never shifts (issue #121).
    var footerControls: some View {
        HStack(spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    kbdCue("↩", "steer")
                    Text("·").foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
                    kbdCue("⌥↩", "follow-up")
                    Text("·").foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
                    kbdCue("⇧↩", "newline")
                    Text("|")
                        .foregroundStyle(AtmosphericPrecisionPalette.textTertiary.opacity(0.7))
                    Text("Tab → Mic → Sidebar")
                        .foregroundStyle(AtmosphericPrecisionPalette.textTertiary.opacity(0.7))
                }
                Text(ComposerHint.idle)
                    .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
            }
            .font(.system(size: 11))
            .lineLimit(1)
            Spacer(minLength: 8)
            switch viewModel.voiceInputState {
            case .idle:
                quickReplyButton
                sendButton
                micSlot
            case .recording:
                recordingControls
                stopSlot
            }
        }
    }

    private func kbdCue(_ key: String, _ meaning: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.system(size: 10.5))
                .padding(.horizontal, 4)
                .padding(.vertical, 0.5)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(0.07))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.13), lineWidth: 1)
                )
                .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
            Text(meaning)
                .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
        }
    }

    private var quickReplyButton: some View {
        let canReply = viewModel.canSendQuickReply(for: entry.key)
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button {
            Task { await viewModel.sendQuickReply("OK", for: entry.key) }
        } label: {
            Text("OK")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
                .frame(width: 30, height: 28)
                .background(canReply && isQuickReplyHovered ? AtmosphericPrecisionPalette.surfaceHover : AtmosphericPrecisionPalette.surfaceSubtle, in: shape)
                .overlay(shape.strokeBorder(AtmosphericPrecisionPalette.hairlineStrong, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canReply)
        .opacity(canReply ? 1 : 0.45)
        .onHover { isQuickReplyHovered = $0 }
        .help("Send \"OK\"")
        .accessibilityLabel("Send OK")
    }

    private var sendButton: some View {
        Button {
            submit(.steer)
        } label: {
            HStack(spacing: 5) {
                Text(isWaking ? "Waking…" : "Send")
                    .font(.system(size: 12, weight: .semibold))
                Image(systemName: "arrow.right")
                    .font(.system(size: 10, weight: .bold))
            }
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(skin.accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .foregroundStyle(.white)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .opacity(canSend ? 1 : 0.45)
        .help("Send as steer (Option+Return sends as follow-up)")
    }

    /// The mic slot (issues #115, #119): the record button at rest, with
    /// the accent focus ring while it owns the Tab cycle; disabled while
    /// waking or sending.
    private var micSlot: some View {
        Button {
            viewModel.startVoiceRecording(for: entry)
        } label: {
            Image(systemName: "mic")
                .font(.system(size: 13))
                .frame(width: 30, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(AtmosphericPrecisionPalette.surfaceSubtle)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(AtmosphericPrecisionPalette.hairlineStrong, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(AtmosphericPrecisionVoiceFocus(
            composerFocus: context.composerFocus,
            isVoiceButtonFocused: context.focusState.isVoiceButtonFocused
        ))
        .disabled(isWaking || isSending)
        .opacity(isWaking || isSending ? 0.45 : 1)
        .help("Record a voice message, transcribe it, and send it")
    }

    /// The stop slot: the exact same frame as the mic, filled crimson with
    /// the stop glyph while a recording runs (issue #121).
    private var stopSlot: some View {
        Button {
            Task { await viewModel.stopAndSendVoiceRecording() }
        } label: {
            Image(systemName: "stop.fill")
                .font(.system(size: 11, weight: .bold))
                .frame(width: 30, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(skin.statusError)
                )
                .foregroundStyle(.white)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(AtmosphericPrecisionVoiceFocus(
            composerFocus: context.composerFocus,
            isVoiceButtonFocused: context.focusState.isVoiceButtonFocused
        ))
        .help("Stop recording, keep the clip, and send its transcript")
    }

    /// The recording controls that sit left of the stop slot: the discard
    /// button and the pulsing timer pill.
    private var recordingControls: some View {
        HStack(spacing: 6) {
            Button {
                viewModel.cancelVoiceRecording()
            } label: {
                HStack(spacing: 4) {
                    Text("Cancel")
                        .font(.system(size: 11.5, weight: .medium))
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                }
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(AtmosphericPrecisionPalette.surfaceSubtle)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(AtmosphericPrecisionPalette.hairlineStrong, lineWidth: 1)
                )
                .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Discard the recording without sending")

            if case let .recording(_, startedAt) = viewModel.voiceInputState {
                TimelineView(.periodic(from: .now, by: 0.5)) { timeline in
                    HStack(spacing: 6) {
                        AtmosphericPrecisionPulseDot()
                        Text(Self.elapsedLabel(from: startedAt, at: timeline.date))
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(AtmosphericPrecisionPalette.redSoft)
                    )
                    .foregroundStyle(skin.statusError)
                }
            }
        }
    }

    // MARK: - Shared behavior (mirrors the Classic input bar)

    private func syncPopoverOpenFlag() {
        context.focusState.isComposerPopoverOpen = slashSession.isOpen || mentionSession.isOpen
    }

    private static func elapsedLabel(from start: Date, at now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start).rounded()))
        return "\(seconds / 60):\(String(format: "%02d", seconds % 60))"
    }

    private func refreshSlashSession() {
        slashSession.update(
            text: viewModel.draft(for: entry.key),
            catalog: SlashCommandCatalog(skills: viewModel.skillCommands),
            models: viewModel.availableModels,
            thinkingLevels: viewModel.thinkingDisplay.selectableLevels,
            isOnline: entry.isOnline
        )
    }

    private func refreshMentionSession() {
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
        let noun = entry.kind.rowNoun.lowercased()
        if entry.isOnline {
            return "Message \(entry.displayName)… Type / for commands or @ to mention a bot"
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

/// The mic/stop button's keyboard-focus treatment (issues #119, #123):
/// focusable and bound to `.voiceButton` in the window's Tab cycle, with
/// the accent ring whenever the cycle stops here — Space then records, or
/// stops and sends (handled by the window's key monitor). The ring follows
/// the live `WindowFocusState` flag, not just the `@FocusState`.
private struct AtmosphericPrecisionVoiceFocus: ViewModifier {
    let composerFocus: FocusState<AppFocusTarget?>.Binding
    let isVoiceButtonFocused: Bool
    @Environment(\.fleetSkin) private var skin

    func body(content: Content) -> some View {
        content
            .padding(2)
            .contentShape(Rectangle())
            .focusable(true)
            .focusEffectDisabled()
            .focused(composerFocus, equals: .voiceButton)
            .overlay {
                if isVoiceButtonFocused || composerFocus.wrappedValue == .voiceButton {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(skin.accent, lineWidth: 2)
                }
            }
    }
}

/// The pulsing crimson dot of the recording timer pill (issue #148).
private struct AtmosphericPrecisionPulseDot: View {
    @Environment(\.fleetSkin) private var skin

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20.0)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.0)
            let scale = 0.8 + 0.2 * abs(cos(phase * .pi))
            Circle()
                .fill(skin.statusError)
                .frame(width: 7, height: 7)
                .scaleEffect(phase < 0.5 ? 1.0 : scale)
                .opacity(phase < 0.5 ? 1.0 : 0.7)
        }
        .frame(width: 7, height: 7)
    }
}
