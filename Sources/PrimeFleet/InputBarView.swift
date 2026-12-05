import AppKit
import FleetCore
import SwiftUI

/// Bottom input bar for the conversation pane (requirements/product.md P6, #43):
/// - Multi-line composer: Return sends as steer, Option+Return sends as
///   follow-up, Shift+Return inserts a newline, and Return while an input
///   method (e.g. Chinese IME) is composing never sends.
/// - A key cue under the composer (`↩ steer · ⌥↩ follow-up`, longer while the
///   row is busy) shows which key does what.
/// - Shows `waking…` while waking an offline row (bot or session) and a red
///   error line on failure.
struct InputBarView: View {
    let viewModel: FleetViewModel
    let entry: SidebarEntry
    /// The window's shared keyboard-focus binding (issue #94): the composer
    /// registers as `.composer`, the mic/stop button as `.voiceButton`
    /// (issue #119), so `Esc` can hand focus back to the sidebar.
    let composerFocus: FocusState<AppFocusTarget?>.Binding
    /// Whether one of the composer's inline popovers (slash #94 or mention
    /// #107) is open, reported up to the window: its Tab-cycle key monitor
    /// leaves the Tab to the popover's completion (issue #119).
    var composerPopoverOpen: Binding<Bool>
    /// Whether the mic/stop button owns the Tab-cycle focus, from the
    /// window's live `WindowFocusState` (issue #123): the accent focus ring
    /// shows on `isVoiceButtonFocused || composerFocus == .voiceButton`, so
    /// the ring matches the key monitor even when the `@FocusState` binding
    /// itself has not caught up.
    var isVoiceButtonFocused: Bool
    /// The active skin's tokens (issue #133): the composer's surface, font,
    /// inset and colors.
    @Environment(\.fleetSkin) private var skin

    @State private var editorHeight: CGFloat = ComposerTextEditor.minHeight
    @State private var isComposing: Bool = false
    /// The slash-command popover's pure state machine (issue #94).
    @State private var slashSession = SlashCommandSession()
    /// The `@` bot-mention popover's pure state machine (issue #107).
    @State private var mentionSession = BotMentionSession()
    /// The composer's caret as a UTF-16 offset into the draft, tracked for
    /// the mention popover's token parser (issue #107).
    @State private var cursorUTF16: Int = 0
    /// A caret position to apply with the next programmatic draft update
    /// (issue #107): accepting a mention places the caret itself instead of
    /// jumping to the end of the text.
    @State private var pendingCursorUTF16: Int? = nil

    /// Whether the composer's editor currently owns keyboard focus — the
    /// studio focus cues read it (issues #141, #143).
    private var isComposerFocused: Bool {
        composerFocus.wrappedValue == .composer
    }

    private var draftBinding: Binding<String> {
        Binding(
            get: { viewModel.draft(for: entry.key) },
            set: { viewModel.setDraft($0, for: entry.key) }
        )
    }

    private var isWaking: Bool {
        viewModel.isWaking(entry.key)
    }

    private var isSending: Bool {
        viewModel.isSending(entry.key)
    }

    private var sendError: String? {
        viewModel.sendError(for: entry.key)
    }

    private var canSend: Bool {
        // The view model owns the condition (shared with
        // `canSendCurrentDraft`, #62).
        viewModel.canSendDraft(for: entry.key)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = sendError {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption)
                    Text(error)
                        .font(.caption)
                        .textSelection(.enabled)
                    Spacer(minLength: 8)
                    Button {
                        viewModel.clearSendError(for: entry.key)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss error")
                }
                .foregroundStyle(skin.statusError)
            }

            if isWaking {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("waking…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let voiceError = viewModel.voiceInputError {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "waveform.circle.fill")
                        .font(.caption)
                    Text(voiceError)
                        .font(.caption)
                        .textSelection(.enabled)
                    Spacer(minLength: 8)
                    Button {
                        viewModel.clearVoiceInputError()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss voice input error")
                }
                .foregroundStyle(skin.statusError)
            }

            ZStack(alignment: .topLeading) {
                if viewModel.draft(for: entry.key).isEmpty && !isComposing {
                    Text(placeholderText)
                        // The placeholder renders with the skin's composer
                        // font and inset-derived padding (issue #133), so it
                        // stays on the typed text's baseline in every skin.
                        .font(skin.composerFont)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, skin.composerPlaceholderPadding.width)
                        .padding(.vertical, skin.composerPlaceholderPadding.height)
                        .allowsHitTesting(false)
                }

                ComposerTextEditor(
                    text: draftBinding,
                    dynamicHeight: $editorHeight,
                    isComposing: $isComposing,
                    isDisabled: isWaking || isSending,
                    focusToken: viewModel.inputFocusRequestID,
                    fontSize: skin.composerFontSize,
                    fontWeight: skin.composerFontWeight,
                    textColor: skin.composerTextColor,
                    inset: skin.composerInset,
                    slashSession: $slashSession,
                    mentionSession: $mentionSession,
                    cursorUTF16: $cursorUTF16,
                    pendingCursorUTF16: $pendingCursorUTF16,
                    onMentionAccept: acceptMention,
                    onSubmit: submit,
                    onSlashOutcome: applySlashOutcome,
                    onEscapeUnfocus: { composerFocus.wrappedValue = .sidebar }
                )
                .focused(composerFocus, equals: .composer)
                .frame(height: editorHeight)
            }
            // Issue #143: the editor box's chrome is a structural slot —
            // Classic and Field Index keep their boxes (issues #133, #141),
            // Atmospheric Precision draws none (the outer floating card is
            // the input surface), Quiet Instrument takes the hairline frame
            // with the calm iris focus stroke, and Ember & Graphite the
            // sharp console box with the ember focus border and `>` prompt
            // glyph.
            .modifier(ComposerEditorBoxChrome(isFocused: isComposerFocused))
            // The slash popover (issue #94): an inline list directly above
            // the input box, never an anchored system popover.
            .overlay(alignment: .topLeading) {
                // The bot-mention popover (issue #107) wins while it is open;
                // its `@` token and the slash popover's leading `/` can never
                // be live at the same time, so a plain else-if suffices.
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

            if let slashError = slashSession.inlineError {
                Text(slashError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack(spacing: 10) {
                Text(ComposerHint.hint(isBusy: viewModel.isSelectedEntryWorking))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(
                        "Return sends as steer (delivered into the running turn); "
                            + "Option+Return sends as follow-up (queued behind it). "
                            + "Shift+Return inserts a newline."
                    )

                Spacer(minLength: 8)

                voiceControls

                Button {
                    submit(.steer)
                } label: {
                    Label(isWaking ? "Waking…" : "Send", systemImage: "arrow.up.circle.fill")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canSend)
                .help("Send as steer (Option+Return sends as follow-up)")
            }

            StatusLineView(viewModel: viewModel, entry: entry)
        }
        // Issue #143: the input bar's dock is a structural slot — Classic
        // keeps the system bar material and Field Index its archival sage
        // dock (issue #141); Atmospheric Precision floats the composer in a
        // rounded card over the canvas, Quiet Instrument centers a calm
        // 680 pt column on the canvas, and Ember & Graphite docks it in the
        // graphite console.
        .modifier(ComposerDockChrome(isFocused: isComposerFocused))
        // The slash session follows the draft and its sources (issue #94):
        // every text change re-parses; model, thinking and skill lists arrive
        // asynchronously; the row itself (online state) changes with the
        // roster.
        .onAppear {
            refreshSlashSession()
            refreshMentionSession()
            syncPopoverOpenFlag()
        }
        .onDisappear {
            composerPopoverOpen.wrappedValue = false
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
        // The popover flag follows the sessions themselves (issue #119): the
        // window's key monitor reads it on every Tab to decide whether the
        // popover still owns the key.
        .onChange(of: slashSession.isOpen) { _, _ in syncPopoverOpenFlag() }
        .onChange(of: mentionSession.isOpen) { _, _ in syncPopoverOpenFlag() }
        .onChange(of: viewModel.availableModels) { _, _ in refreshSlashSession() }
        .onChange(of: viewModel.availableThinkingLevels) { _, _ in refreshSlashSession() }
        .onChange(of: viewModel.skillCommands) { _, _ in refreshSlashSession() }
        // The mention popover also follows the caret and the roster (issue
        // #107): every caret move re-parses the `@` token, and the active-bot
        // list changes with the roster.
        .onChange(of: cursorUTF16) { _, _ in refreshMentionSession() }
        .onChange(of: viewModel.activeBots) { _, _ in refreshMentionSession() }
        // Opening the popover fetches the session's skill commands once per
        // live session (issue #94).
        .onChange(of: slashSession.isOpen) { _, open in
            if open {
                Task { await viewModel.loadSkillCommands() }
            }
        }
    }

    /// The mic / stop controls of voice input (issues #115, #127). A
    /// recording belongs to one row at a time, so while one is in flight
    /// its controls replace the mic button on every row's input bar — the
    /// clip and its transcript still go to the row the mic was pressed on.
    /// Stopping returns straight to the idle mic button: transcription runs
    /// silently in the background (issue #127), with no "Transcribing…"
    /// state here.
    @ViewBuilder
    private var voiceControls: some View {
        switch viewModel.voiceInputState {
        case .idle:
            voiceFocus(
                Button {
                    viewModel.startVoiceRecording(for: entry)
                } label: {
                    Image(systemName: "mic")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .disabled(isWaking || isSending)
                .help("Record a voice message, transcribe it, and send it")
            )

        case let .recording(_, startedAt):
            HStack(spacing: 6) {
                Button {
                    viewModel.cancelVoiceRecording()
                } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.borderless)
                .help("Discard the recording without sending")
                TimelineView(.periodic(from: .now, by: 0.5)) { context in
                    Text(Self.elapsedLabel(from: startedAt, at: context.date))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(skin.statusError)
                }
                // The stop button stays in the mic button's rightmost slot
                // (just left of Send, issue #121), so the row's right edge
                // does not shift when a recording starts or stops.
                voiceFocus(
                    Button {
                        Task { await viewModel.stopAndSendVoiceRecording() }
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .foregroundStyle(skin.statusError)
                    }
                    .buttonStyle(.borderless)
                    .help("Stop recording, keep the clip, and send its transcript")
                )
            }
        }
    }

    /// The mic/stop button's keyboard-focus treatment (issues #119, #123):
    /// focusable and bound to `.voiceButton` in the window's Tab cycle,
    /// with a clearly visible accent ring whenever the cycle stops here —
    /// Space then records, or stops and sends (handled by the window's key
    /// monitor). A mouse click keeps working exactly as before. The ring is
    /// driven by the live `WindowFocusState` flag as well as the
    /// `@FocusState` (issue #123), so it shows even when the binding has
    /// not caught up after `makeFirstResponder(nil)`.
    private func voiceFocus<Button: View>(_ button: Button) -> some View {
        button
            .padding(4)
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

    /// Reports the popover-open flag to the window (issue #119).
    private func syncPopoverOpenFlag() {
        composerPopoverOpen.wrappedValue = slashSession.isOpen || mentionSession.isOpen
    }

    /// `0:07`-style elapsed label for the recording timer (issue #115).
    private static func elapsedLabel(from start: Date, at now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start).rounded()))
        return "\(seconds / 60):\(String(format: "%02d", seconds % 60))"
    }

    /// Recompute the slash popover's pure state from the current draft and
    /// sources (issue #94).
    private func refreshSlashSession() {
        slashSession.update(
            text: viewModel.draft(for: entry.key),
            catalog: SlashCommandCatalog(skills: viewModel.skillCommands),
            models: viewModel.availableModels,
            thinkingLevels: viewModel.supportedThinkingLevels,
            isOnline: entry.isOnline
        )
    }

    /// Recompute the mention popover's pure state (issue #107): the roster's
    /// active bots minus the row itself when chatting with a bot (a bot
    /// never mentions itself), all of them in any other session.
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

    /// Accept the mention popover's selected row (issue #107): Tab, Return
    /// or a row click replaces the `@<query>` token with `@<bot-name> ` and
    /// places the caret right after the space (via `pendingCursorUTF16`, so
    /// the programmatic draft update does not jump to the end of the text).
    private func acceptMention() {
        guard let replacement = mentionSession.accept(in: viewModel.draft(for: entry.key)) else {
            return
        }
        cursorUTF16 = replacement.cursorUTF16
        pendingCursorUTF16 = replacement.cursorUTF16
        viewModel.setDraft(replacement.text, for: entry.key)
    }

    /// Apply an accepted popover row (issue #94): a draft replacement lands
    /// in the composer; a model or thinking pick goes straight to the view
    /// model's existing switch actions (reusing their immediate-switch and
    /// context-window warning logic) and clears the composer; an offline
    /// pick only surfaces the session's inline error.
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
            return "Message \(entry.displayName)…"
        }
        return "Message \(entry.displayName) (wakes offline \(noun))…"
    }

    /// Submit with the mode the key press picked (#43): Return → steer,
    /// Option+Return → follow-up. The Send button submits as steer.
    private func submit(_ mode: SendMode) {
        guard canSend else { return }
        let targetKey = entry.key
        Task {
            await viewModel.sendMessage(for: targetKey, mode: mode)
        }
    }
}

/// The input bar's outer dock chrome (issue #143): Classic keeps the system
/// bar material; Field Index keeps its soft sage archival footer (issue
/// #141); Atmospheric Precision floats the whole composer in a rounded card
/// over the canvas (16 pt radius, 16 pt horizontal inset, 10 pt bottom
/// margin, subtle drop shadow, cobalt focus ring); Quiet Instrument centers
/// a calm 680 pt column straight on the canvas; Ember & Graphite docks the
/// composer in its graphite console.
private struct ComposerDockChrome: ViewModifier {
    @Environment(\.fleetSkin) private var skin
    /// Whether the composer's editor owns keyboard focus — the studio focus
    /// rings read it.
    let isFocused: Bool

    func body(content: Content) -> some View {
        switch skin.id {
        case .classic:
            content
                .padding(.horizontal, skin.composerPadding.width)
                .padding(.vertical, skin.composerPadding.height)
                .background(.bar)
        case .fieldIndex:
            content
                .padding(.horizontal, skin.composerPadding.width)
                .padding(.vertical, skin.composerPadding.height)
                .background(FieldIndexPalette.dockBackground)
        case .atmosphericPrecision:
            content
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(
                    skin.composerBackground,
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(
                            isFocused ? AnyShapeStyle(skin.accent) : AnyShapeStyle(skin.composerBorder),
                            lineWidth: isFocused ? 1.5 : 1
                        )
                )
                .shadow(color: Color.black.opacity(0.16), radius: 10, y: 4)
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 10)
        case .quietInstrument:
            content
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        case .emberGraphite:
            content
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(EmberGraphitePalette.consoleDock)
        }
    }
}

/// The composer editor box's chrome (issues #141, #143): Classic keeps its
/// constant 1 pt border; Field Index takes the moss accent at 1.25 pt while
/// focused; Atmospheric Precision draws no box at all (the outer floating
/// card is the input surface); Quiet Instrument takes the hairline frame
/// with the calm iris focus stroke; Ember & Graphite takes the sharp console
/// box with the 2 pt ember focus border and the monospaced `>` prompt glyph
/// on its leading edge.
private struct ComposerEditorBoxChrome: ViewModifier {
    @Environment(\.fleetSkin) private var skin
    let isFocused: Bool

    func body(content: Content) -> some View {
        switch skin.id {
        case .classic:
            content
                .background(
                    skin.composerBackground,
                    in: RoundedRectangle(cornerRadius: skin.composerCornerRadius)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: skin.composerCornerRadius)
                        .stroke(skin.composerBorder, lineWidth: 1)
                )
        case .fieldIndex:
            content
                .background(
                    skin.composerBackground,
                    in: RoundedRectangle(cornerRadius: skin.composerCornerRadius)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: skin.composerCornerRadius)
                        .stroke(
                            isFocused ? AnyShapeStyle(skin.accent) : AnyShapeStyle(skin.composerBorder),
                            lineWidth: isFocused ? 1.25 : 1
                        )
                )
        case .atmosphericPrecision:
            content
        case .quietInstrument:
            content
                .background(
                    skin.composerBackground,
                    in: RoundedRectangle(cornerRadius: skin.composerCornerRadius, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: skin.composerCornerRadius, style: .continuous)
                        .stroke(
                            isFocused ? AnyShapeStyle(skin.accent) : AnyShapeStyle(skin.composerBorder),
                            lineWidth: isFocused ? 1.25 : 1
                        )
                )
        case .emberGraphite:
            content
                .padding(.leading, 16)
                .background(
                    skin.composerBackground,
                    in: RoundedRectangle(cornerRadius: skin.composerCornerRadius, style: .continuous)
                )
                .overlay(alignment: .leading) {
                    // The monospaced `>` prompt glyph on the console box's
                    // leading edge (issue #143).
                    Text(">")
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(skin.accent)
                        .padding(.leading, 5)
                        .padding(.top, 8)
                        .allowsHitTesting(false)
                }
                .overlay(
                    RoundedRectangle(cornerRadius: skin.composerCornerRadius, style: .continuous)
                        .stroke(
                            isFocused ? AnyShapeStyle(skin.accent) : AnyShapeStyle(skin.composerBorder),
                            lineWidth: isFocused ? 2 : 1
                        )
                )
        }
    }
}

/// The status line under the input bar (product.md P5). Issue #32 renders it
/// read-only from the daemon `list` row; issue #38 makes it interactive: the
/// model and thinking level become switch menus (each behind a confirmation
/// dialog — nothing is sent until the user confirms) and the subagents / cron
/// items open read-only popovers. Issue #42 adds the read-only context item
/// (`ctx 103k / 300k (34%)`, orange at >= 80%) and issue #135 adds the
/// cumulative token counts (`257k in / 2.4k out`); the cost stays in their
/// tooltips. Offline entries show only what is known (the model) and their
/// menus are disabled.
struct StatusLineView: View {
    @Environment(\.fleetSkin) private var skin
    let viewModel: FleetViewModel
    let entry: SidebarEntry

    @State private var isHeartbeatPopoverShown = false

    private var items: [StatusLineItem] {
        if let status = entry.status {
            return StatusLineFormat.items(
                status,
                context: viewModel.contextStats,
                subagents: viewModel.selectedSubagentLineInfo,
                heartbeats: viewModel.heartbeatJobs,
                isOnline: entry.isOnline
            )
        }
        // A row without list-row status fields can still carry a context
        // item, and the subagent tree readout is roster-driven, not
        // status-driven (issue #50). `entry.status` is nil here, so there is
        // no legacy `hasRunningSubagents` fallback either (issue #61).
        var fallback: [StatusLineItem] = []
        if let subagents = viewModel.selectedSubagentLineInfo {
            fallback.append(.subagents(subagents))
        }
        if entry.isOnline, let context = viewModel.contextStats {
            fallback.append(.context(context))
        }
        return fallback
    }

    /// The context item's tooltip: the cumulative usage (issue #42). Built
    /// only where the context item renders (issue #61).
    private func contextTooltip() -> String {
        if let usage = entry.status.flatMap(StatusLineFormat.usageTooltip) {
            return "Context usage · cumulative \(usage)"
        }
        return "Context usage against the model's context window"
    }

    /// The tokens item's tooltip (issue #135): the cumulative cost, or a
    /// plain label when the entry reported no cost.
    private func tokensTooltip() -> String {
        if let status = entry.status {
            return StatusLineFormat.tokensTooltip(status)
        }
        return "Cumulative input/output tokens"
    }

    /// Line-level fallback tooltip holding cumulative usage when hovering the
    /// status line itself (including on older daemons without `contextUsage`).
    var lineUsageTooltip: String {
        if let usage = entry.status.flatMap(StatusLineFormat.usageTooltip) {
            return "Cumulative usage: \(usage)"
        }
        return ""
    }

    /// The ⑂ item's tooltip (issue #50): the running names, plus how to open
    /// the panel.
    private func subagentsTooltip(_ info: SubagentLineInfo?) -> String {
        var lines: [String] = []
        if let info, !info.runningNames.isEmpty {
            lines.append("Running: " + info.runningNames.joined(separator: ", "))
        }
        if info?.hasUnopenedFailure == true {
            lines.append("A subagent failed")
        }
        lines.append("Show the subagent tree (Cmd+Option+I)")
        return lines.joined(separator: "\n")
    }

    /// The context-window warning (issue #89): only this case still confirms
    /// a model switch — every other pick sends `set_model` immediately.
    private var modelConfirmationTitle: String {
        guard let pending = viewModel.pendingModelSwitch else { return "" }
        let from = pending.fromModelName ?? "current model"
        let tokens = pending.contextTokens.map { "\($0) tokens" } ?? "the current context"
        let window = pending.targetContextWindow.map { "\($0) tokens" } ?? "its context window"
        return "Switch \(pending.entryName) from \(from) to \(pending.toModel.displayName)? "
            + "\(tokens) exceeds \(pending.toModel.displayName)'s context window (\(window))."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let error = viewModel.statusActionError {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption2)
                    Text(error)
                        .font(.caption2)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Button {
                        viewModel.clearStatusActionError()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                    }
                    .buttonStyle(.plain)
                }
                .foregroundStyle(.red)
            }

            HStack(spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    itemView(for: item)
                }
                Spacer(minLength: 0)
            }
            // Issues #141, #143: Field Index reads the status line in its
            // crisp monospaced ledger typography and Ember & Graphite in its
            // monospaced console line; the other skins keep the system
            // caption.
            .font(
                skin.id == .fieldIndex || skin.id == .emberGraphite
                    ? .system(.caption2, design: .monospaced)
                    : .caption2
            )
            .foregroundStyle(.secondary)
            .help(lineUsageTooltip)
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
                    // Capture synchronously at tap time: dismissing the
                    // dialog runs the isPresented binding's set(false),
                    // which cancels `pendingModelSwitch` before a deferred
                    // Task could read it (the switch silently did nothing).
                    let pending = viewModel.pendingModelSwitch
                    Task { await viewModel.confirmModelSwitch(pending) }
                }
                Button("Cancel", role: .cancel) {
                    viewModel.cancelModelSwitch()
                }
            }
        }
    }

    /// Refetch the model list when the selected row or its live session changes.
    private var statusLoadKey: String {
        "\(entry.listID.list.rawValue)/\(entry.listID.key)/\(entry.activeSessionId ?? "-")"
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

        case let .thinking(level):
            if entry.isOnline {
                thinkingMenu(currentLevel: level)
            } else {
                Text(item.text)
            }

        case let .subagents(info):
            // Issue #50: the ⑂ item toggles the subagent tree panel
            // (replacing the issue #38 popover). Highlighted with running
            // descendants, dim without, red while a failed descendant is
            // unopened.
            Button {
                viewModel.toggleSubagentPanel()
            } label: {
                Text(item.text)
            }
            .buttonStyle(.plain)
            .foregroundStyle(
                info?.hasUnopenedFailure == true
                    ? skin.statusError
                    : (info?.runningCount ?? 0) > 0 ? skin.accent : Color.secondary
            )
            .help(subagentsTooltip(info))

        case .cron(_):
            // Issue #111: active heartbeats (fetched proactively) render in
            // accent color so they stand out like active subagents; the bare
            // `⏱ cron` of a roster-only flag stays secondary.
            Button {
                isHeartbeatPopoverShown = true
            } label: {
                Text(item.text)
            }
            .buttonStyle(.plain)
            .foregroundStyle(viewModel.heartbeatJobs.isEmpty ? Color.secondary : skin.accent)
            .help("Active heartbeats — click for details")
            .popover(isPresented: $isHeartbeatPopoverShown, arrowEdge: .top) {
                HeartbeatsPopoverView(viewModel: viewModel)
            }

        case let .context(stats):
            Text(item.text)
                .foregroundStyle(stats.isWarning ? skin.statusWarning : Color.secondary)
                .help(contextTooltip())

        case .tokens:
            // Issue #135: cumulative token counts with monospaced digits;
            // the cost stays in the tooltip.
            Text(item.text)
                .monospacedDigit()
                .help(tokensTooltip())

        default:
            Text(item.text)
        }
    }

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
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(currentName)
            }
        }
        .menuIndicator(.visible)
        .fixedSize()
        .disabled(!entry.isOnline)
        .help("Switch model")
    }

    private func thinkingMenu(currentLevel: String) -> some View {
        Menu {
            ForEach(viewModel.supportedThinkingLevels, id: \.rawValue) { level in
                Button {
                    Task { await viewModel.setThinkingLevel(to: level) }
                } label: {
                    HStack {
                        Text(level.label)
                        if level.rawValue == currentLevel {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Text("thinking \(currentLevel)")
        }
        .menuIndicator(.visible)
        .fixedSize()
        .disabled(!entry.isOnline)
        .help("Switch thinking level")
    }
}

/// The ⏱ popover: the selected session's registered heartbeats
/// (`cron_list`), refetched on open and whenever the daemon broadcasts
/// `heartbeats_changed` while open (issue #38).
private struct HeartbeatsPopoverView: View {
    let viewModel: FleetViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Heartbeats")
                    .font(.headline)
                if viewModel.isFetchingHeartbeats {
                    ProgressView()
                        .controlSize(.mini)
                }
                Spacer()
            }
            if let error = viewModel.heartbeatError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            } else if viewModel.heartbeatJobs.isEmpty && !viewModel.isFetchingHeartbeats {
                Text("No active heartbeats.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                // Dividers between rows only — none after the last one (#62).
                ForEach(Array(viewModel.heartbeatJobs.enumerated()), id: \.offset) { index, job in
                    HeartbeatRow(job: job)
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

private struct HeartbeatRow: View {
    let job: HeartbeatJob

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(job.label ?? "heartbeat")
                    .font(.callout)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(job.scheduleExpression ?? "")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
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
            .font(.caption2)
            .foregroundStyle(.secondary)
            if let prompt = job.prompt {
                Text(prompt)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
        }
        .padding(.vertical, 3)
    }
}

/// Custom `NSTextView` capturing marked-text and modifier state at `keyDown`
/// before AppKit's input manager runs, so Return during IME composition never
/// triggers send (even for third-party IMEs that emit `insertNewline:` on
/// commit). Return commands reach the coordinator through several selectors
/// (`insertNewline:`, `insertNewlineIgnoringFieldEditor:` for Option+Return,
/// `insertLineBreak:` for Control+Return, `noop:` for Command+Return);
/// `ComposerKeyLogic.actionForReturnSelector` decides each one.
final class ComposerTextView: NSTextView {
    private(set) var hadMarkedTextOnKeyDown = false
    private(set) var lastKeyEventModifiers: NSEvent.ModifierFlags = []

    override func keyDown(with event: NSEvent) {
        hadMarkedTextOnKeyDown = hasMarkedText()
        lastKeyEventModifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        super.keyDown(with: event)
    }
}

/// AppKit-backed multi-line text input with IME-safe Return-key handling
/// (Return = steer, Option+Return = follow-up, Shift+Return = newline) and
/// smooth dynamic height up to ~6 lines. `focusToken` focuses the editor
/// whenever it changes (the New Session flow asks for input focus, issue #27;
/// Cmd+K does too, issue #94). While a popover is open it owns the Tab,
/// arrow, Return and Esc keys (issues #94, #107): ↑/↓ move the popover's
/// selection, Tab completes (slash) or accepts (mention), Return accepts
/// (never sends the half-typed command or mention), Esc closes the popover —
/// and with both closed, Esc unfocuses the composer back to the sidebar.
/// The caret's UTF-16 offset is tracked for the mention popover's token
/// parser, and a pending caret position overrides the programmatic update's
/// end-of-text jump (issue #107).
struct ComposerTextEditor: NSViewRepresentable {
    static let minHeight: CGFloat = 34
    static let maxHeight: CGFloat = 132

    @Binding var text: String
    @Binding var dynamicHeight: CGFloat
    @Binding var isComposing: Bool
    var isDisabled: Bool
    var focusToken: UInt64
    /// The composer's skin style (issue #133): font size and weight, text
    /// color and text-container inset, from `FleetSkin`. Applied in
    /// `makeNSView` and again in `updateNSView` — but only when a value
    /// actually changed, so a skin switch reflows the height while a normal
    /// update pass never does.
    var fontSize: CGFloat
    var fontWeight: NSFont.Weight
    var textColor: Color
    var inset: CGSize
    /// The slash popover's state (issue #94); the coordinator drives it from
    /// the key events and the view renders it.
    @Binding var slashSession: SlashCommandSession
    /// The `@` bot-mention popover's state (issue #107), driven the same way.
    @Binding var mentionSession: BotMentionSession
    /// The caret's UTF-16 offset into the draft, tracked for the mention
    /// popover's token parser (issue #107).
    @Binding var cursorUTF16: Int
    /// A caret position to apply with the next programmatic draft update
    /// (issue #107) — accepting a mention sets its own caret instead of the
    /// default end-of-text jump.
    @Binding var pendingCursorUTF16: Int?
    /// Accept the mention popover's selected row (issue #107): Tab, Return
    /// or a row click.
    var onMentionAccept: () -> Void
    /// Called with the send mode the Return key picked (#43).
    var onSubmit: (SendMode) -> Void
    /// Apply an accepted slash popover row (issue #94).
    var onSlashOutcome: (SlashCommandOutcome) -> Void
    /// Esc with the popover closed: hand focus back to the sidebar (issue #94).
    var onEscapeUnfocus: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true

        let textView = ComposerTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.drawsBackground = false
        applyStyle(to: textView)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: 0,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.string = text
        textView.isEditable = !isDisabled

        scrollView.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.appliedStyle = currentStyle
        DispatchQueue.main.async {
            context.coordinator.recalculateHeight()
        }
        return scrollView
    }

    /// The style values currently requested by the skin, as the snapshot
    /// `updateNSView` compares against what was last applied.
    private var currentStyle: AppliedStyle {
        AppliedStyle(fontSize: fontSize, fontWeight: fontWeight, textColor: textColor, inset: inset)
    }

    /// Applies the skin style to the backing text view. The `NSFont` is
    /// built here on the main actor from the skin's scalar tokens (`NSFont`
    /// itself is not `Sendable`, so `FleetSkin` carries only descriptors).
    private func applyStyle(to textView: ComposerTextView) {
        textView.font = NSFont.systemFont(ofSize: fontSize, weight: fontWeight)
        let color = NSColor(textColor)
        textView.textColor = color
        textView.insertionPointColor = color
        textView.textContainerInset = NSSize(width: inset.width, height: inset.height)
    }

    /// The style snapshot compared between updates (issue #133): plain
    /// `Equatable`, `Sendable` values, so a change — a skin switch — is
    /// detected exactly and nothing else reflows the height.
    struct AppliedStyle: Equatable {
        var fontSize: CGFloat
        var fontWeight: NSFont.Weight
        var textColor: Color
        var inset: CGSize
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }

        let shouldBeEditable = !isDisabled
        if textView.isEditable != shouldBeEditable {
            textView.isEditable = shouldBeEditable
        }

        // Issue #133: a style change (a skin switch) re-applies the font,
        // colors and inset and reflows the height; equal styles never touch
        // the text view, so the normal update pass cannot loop the layout.
        if context.coordinator.appliedStyle != currentStyle {
            context.coordinator.appliedStyle = currentStyle
            applyStyle(to: textView)
            DispatchQueue.main.async {
                context.coordinator.recalculateHeight()
            }
        }

        if context.coordinator.lastFocusToken != focusToken {
            let token = focusToken
            DispatchQueue.main.async {
                guard context.coordinator.lastFocusToken != token else { return }
                context.coordinator.lastFocusToken = token
                if let window = textView.window {
                    window.makeFirstResponder(textView)
                }
            }
        }

        // Never overwrite while an input method has active marked text.
        if !textView.hasMarkedText(), textView.string != text {
            context.coordinator.isProgrammaticUpdate = true
            textView.string = text
            // A mention replacement (issue #107) places the caret itself;
            // any other programmatic update keeps the end-of-text jump.
            let nsLength = (text as NSString).length
            let location = pendingCursorUTF16.map { min($0, nsLength) } ?? nsLength
            textView.setSelectedRange(NSRange(location: location, length: 0))
            context.coordinator.isProgrammaticUpdate = false
            if let pending = pendingCursorUTF16 {
                // Consumed: clear it off the main update pass so a later
                // render does not reuse it (a newer pending value wins).
                DispatchQueue.main.async {
                    guard context.coordinator.parent.pendingCursorUTF16 == pending else { return }
                    context.coordinator.parent.pendingCursorUTF16 = nil
                }
            }
            DispatchQueue.main.async {
                context.coordinator.recalculateHeight()
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextEditor
        weak var textView: ComposerTextView?
        var isProgrammaticUpdate = false
        var lastFocusToken: UInt64 = 0
        /// The style last applied to the text view (issue #133); `nil` until
        /// `makeNSView` records its initial application.
        var appliedStyle: AppliedStyle?

        init(parent: ComposerTextEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard !isProgrammaticUpdate, let textView else { return }
            let marked = textView.hasMarkedText()
            if parent.isComposing != marked {
                parent.isComposing = marked
            }
            if !marked {
                parent.text = textView.string
                parent.cursorUTF16 = textView.selectedRange().location
            }
            recalculateHeight()
        }

        /// Track the caret for the mention popover (issue #107): every caret
        /// move — typing, arrows, clicks — re-parses the `@` token. Skipped
        /// while an input method has active marked text (its inline session
        /// moves the caret constantly) and while the coordinator itself
        /// rewrote the draft.
        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isProgrammaticUpdate, let textView, !textView.hasMarkedText() else { return }
            parent.cursorUTF16 = textView.selectedRange().location
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            let composerView = textView as? ComposerTextView
            let modifiers = composerView?.lastKeyEventModifiers
                ?? NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask)
                ?? []
            let selectorName = NSStringFromSelector(commandSelector)
            let action = ComposerKeyLogic.actionForReturnSelector(
                selectorName: selectorName,
                hasMarkedText: textView.hasMarkedText(),
                hadMarkedTextOnKeyDown: composerView?.hadMarkedTextOnKeyDown ?? false,
                shiftPressed: modifiers.contains(.shift),
                optionPressed: modifiers.contains(.option),
                controlOrCommandPressed: !modifiers.intersection([.control, .command]).isEmpty
            )

            // The popovers own their keys while they are open (issues #94,
            // #107); an input method composing always wins over everything
            // else.
            let composing = textView.hasMarkedText()
                || (composerView?.hadMarkedTextOnKeyDown ?? false)
            // The mention popover goes first (issue #107): it shares its keys
            // with the slash popover and must never fall through to the slash
            // handling or the composer's own Esc unfocus below.
            if !composing, parent.mentionSession.isOpen {
                switch selectorName {
                case "moveUp:", "moveDown:":
                    parent.mentionSession.moveSelection(selectorName == "moveUp:" ? -1 : 1)
                    return true
                case "insertTab:", "insertTabIgnoringFieldEditor:":
                    parent.onMentionAccept()
                    return true
                case ComposerKeyLogic.insertNewlineSelector,
                    ComposerKeyLogic.insertNewlineIgnoringFieldEditorSelector,
                    ComposerKeyLogic.insertLineBreakSelector,
                    ComposerKeyLogic.noopSelector:
                    // While the popover is open a Return accepts the selected
                    // row instead of sending the half-typed mention — but
                    // only for the keys that would send or no-op; a plain
                    // newline (Shift/Control+Return) keeps its own meaning.
                    switch action {
                    case .send, .appkitDefault, nil:
                        parent.onMentionAccept()
                        return true
                    case .insertNewline:
                        return false
                    case .ignoreForIME:
                        return true
                    }
                case "cancelOperation:", "cancel:":
                    // Esc closes the popover for this token without
                    // unfocusing the composer.
                    _ = parent.mentionSession.escape()
                    return true
                default:
                    break
                }
            } else if !composing, parent.slashSession.isOpen {
                switch selectorName {
                case "moveUp:", "moveDown:":
                    parent.slashSession.moveSelection(selectorName == "moveUp:" ? -1 : 1)
                    return true
                case "insertTab:", "insertTabIgnoringFieldEditor:":
                    if let completed = parent.slashSession.tabCompletion() {
                        parent.onSlashOutcome(.draft(completed))
                    }
                    return true
                case ComposerKeyLogic.insertNewlineSelector,
                    ComposerKeyLogic.insertNewlineIgnoringFieldEditorSelector,
                    ComposerKeyLogic.insertLineBreakSelector,
                    ComposerKeyLogic.noopSelector:
                    // While the popover is open a Return accepts the selected
                    // row instead of sending the half-typed command — but
                    // only for the keys that would send or no-op; a plain
                    // newline (Shift/Control+Return) keeps its own meaning.
                    switch action {
                    case .send, .appkitDefault, nil:
                        parent.onSlashOutcome(parent.slashSession.accept())
                        return true
                    case .insertNewline:
                        // Shift/Control+Return keeps its own meaning: the
                        // newline ends the command phase and closes the
                        // popover on the next draft update.
                        return false
                    case .ignoreForIME:
                        return true
                    }
                case "cancelOperation:", "cancel:":
                    _ = parent.slashSession.escape()
                    return true
                default:
                    break
                }
            } else if !composing, selectorName == "cancelOperation:" || selectorName == "cancel:" {
                // Esc with the popover closed: unfocus back to the sidebar
                // (issue #94), so the arrow keys navigate the list again.
                parent.onEscapeUnfocus()
                return true
            }

            guard let action else { return false }

            switch action {
            case let .send(mode):
                // Sync the final committed string before submitting.
                if parent.text != textView.string {
                    parent.text = textView.string
                }
                parent.onSubmit(mode)
                return true
            case .insertNewline, .appkitDefault:
                return false
            case .ignoreForIME:
                return true
            }
        }

        func recalculateHeight() {
            guard let textView,
                let layoutManager = textView.layoutManager,
                let textContainer = textView.textContainer
            else { return }
            layoutManager.ensureLayout(for: textContainer)
            let usedRect = layoutManager.usedRect(for: textContainer)
            let insetHeight = textView.textContainerInset.height * 2
            let target = min(
                max(ceil(usedRect.height + insetHeight), ComposerTextEditor.minHeight),
                ComposerTextEditor.maxHeight
            )
            if abs(parent.dynamicHeight - target) > 0.5 {
                parent.dynamicHeight = target
            }
        }
    }
}

/// The slash-command popover (issue #94): an inline list directly above the
/// input box. At most `maxVisibleRows` rows with vertical scrolling; the
/// selected row stays scrolled into view; a click accepts the row. Level-1
/// rows of online-only commands carry an offline note while the entry is
/// offline.
struct SlashCommandPopoverView: View {
    @Environment(\.fleetSkin) private var skin
    let items: [SlashCommandItem]
    let mode: SlashCommandMode
    let selectedIndex: Int
    let isOnline: Bool
    let onSelect: (Int) -> Void

    static let rowHeight: CGFloat = 28
    static let maxVisibleRows = 8
    static let verticalPadding: CGFloat = 6
    static let headerHeight: CGFloat = 20
    static let headerTopPadding: CGFloat = 6
    static let headerSpacing: CGFloat = 2

    /// The list's height for `rowCount` rows (capped at the visible
    /// maximum), so the popover can size the `ScrollView` exactly.
    static func listHeight(rowCount: Int) -> CGFloat {
        CGFloat(min(max(rowCount, 1), maxVisibleRows)) * rowHeight + verticalPadding * 2
    }

    /// The popover's total rendered height, so the caller can offset it
    /// cleanly above the input box. A header is shown in the model and
    /// thinking modes; an empty list renders like a single row, which
    /// `listHeight`'s floor already covers.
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
        VStack(alignment: .leading, spacing: header == nil ? 0 : Self.headerSpacing) {
            if let header {
                Text(header)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .frame(height: Self.headerHeight, alignment: .leading)
                    .padding(.top, Self.headerTopPadding)
            }
            if items.isEmpty {
                Text(emptyText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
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
        .padding(.horizontal, 4)
        .frame(width: 320, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.primary.opacity(0.2), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
    }

    private var emptyText: String {
        switch mode {
        case .model: return "No matching models"
        case .thinking: return "No matching levels"
        case .commands, .closed: return "No matching commands"
        }
    }

    private func scrollToSelection(_ proxy: ScrollViewProxy) {
        guard items.indices.contains(selectedIndex) else { return }
        proxy.scrollTo(items[selectedIndex].id, anchor: .center)
    }

    @ViewBuilder
    private func row(_ item: SlashCommandItem, index: Int) -> some View {
        let isSelected = index == selectedIndex
        HStack(spacing: 6) {
            Text(label(for: item))
                .font(.callout)
                .foregroundStyle(Color.primary)
            if let detail = detail(for: item) {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(height: Self.rowHeight)
        .contentShape(Rectangle())
        .background(
            isSelected
                ? RoundedRectangle(cornerRadius: 5).fill(skin.accent.opacity(0.18))
                : nil
        )
        .onTapGesture { onSelect(index) }
    }

    /// Level-1 rows show the command with its leading `/`; level-2 rows show
    /// the item title as typed.
    private func label(for item: SlashCommandItem) -> String {
        switch item.kind {
        case .modelCommand, .thinkingCommand, .skill: return "/\(item.title)"
        case .model, .thinking: return item.title
        }
    }

    /// The row's secondary text: the description at level 1 (plus the
    /// offline note for online-only commands), the model id at level 2.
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

/// The `@` bot-mention popover (issue #107): an inline list directly above
/// the input box, mirroring `SlashCommandPopoverView`'s frame, material,
/// border, shadow and scroll-to-selection behaviour. Each row shows the
/// bot's online status dot and `@<name>`; a click accepts the row. The
/// session only opens with a non-empty list, so there is no empty state.
struct BotMentionPopoverView: View {
    @Environment(\.fleetSkin) private var skin
    let items: [BotMentionCandidate]
    let selectedIndex: Int
    let onSelect: (Int) -> Void

    static let rowHeight: CGFloat = 28
    static let maxVisibleRows = 8
    static let verticalPadding: CGFloat = 6
    static let headerHeight: CGFloat = 20
    static let headerTopPadding: CGFloat = 6
    static let headerSpacing: CGFloat = 2

    /// The list's height for `rowCount` rows (capped at the visible
    /// maximum), so the popover can size the `ScrollView` exactly.
    static func listHeight(rowCount: Int) -> CGFloat {
        CGFloat(min(max(rowCount, 1), maxVisibleRows)) * rowHeight + verticalPadding * 2
    }

    /// The popover's total rendered height, so the caller can offset it
    /// cleanly above the input box. The "Mention a bot" header is always
    /// shown, so `hasHeader` defaults to true.
    static func totalHeight(rowCount: Int, hasHeader: Bool = true) -> CGFloat {
        let list = listHeight(rowCount: rowCount)
        guard hasHeader else { return list }
        return headerTopPadding + headerHeight + headerSpacing + list
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.headerSpacing) {
            Text("Mention a bot")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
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
        .padding(.horizontal, 4)
        .frame(width: 320, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.primary.opacity(0.2), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
    }

    private func scrollToSelection(_ proxy: ScrollViewProxy) {
        guard items.indices.contains(selectedIndex) else { return }
        proxy.scrollTo(items[selectedIndex].id, anchor: .center)
    }

    @ViewBuilder
    private func row(_ item: BotMentionCandidate, index: Int) -> some View {
        let isSelected = index == selectedIndex
        HStack(spacing: 6) {
            StatusDotView(isOnline: item.isOnline)
            Text("@\(item.name)")
                .font(.callout)
                .foregroundStyle(Color.primary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(height: Self.rowHeight)
        .contentShape(Rectangle())
        .background(
            isSelected
                ? RoundedRectangle(cornerRadius: 5).fill(skin.accent.opacity(0.18))
                : nil
        )
        .onTapGesture { onSelect(index) }
    }
}
