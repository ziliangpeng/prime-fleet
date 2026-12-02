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

    @State private var editorHeight: CGFloat = ComposerTextEditor.minHeight
    @State private var isComposing: Bool = false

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
                .foregroundStyle(.red)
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

            ZStack(alignment: .topLeading) {
                if viewModel.draft(for: entry.key).isEmpty && !isComposing {
                    Text(placeholderText)
                        .font(.body)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                }

                ComposerTextEditor(
                    text: draftBinding,
                    dynamicHeight: $editorHeight,
                    isComposing: $isComposing,
                    isDisabled: isWaking || isSending,
                    focusToken: viewModel.inputFocusRequestID,
                    onSubmit: submit
                )
                .frame(height: editorHeight)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.primary.opacity(0.14), lineWidth: 1)
            )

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
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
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

/// The status line under the input bar (product.md P5). Issue #32 renders it
/// read-only from the daemon `list` row; issue #38 makes it interactive: the
/// model and thinking level become switch menus (each behind a confirmation
/// dialog — nothing is sent until the user confirms) and the subagents / cron
/// items open read-only popovers. Issue #42 adds the read-only context item
/// (`ctx 103k / 300k (34%)`, orange at >= 80%) whose tooltip holds the
/// cumulative usage that used to be a line item. Offline entries show only
/// what is known (the model) and their menus are disabled.
struct StatusLineView: View {
    let viewModel: FleetViewModel
    let entry: SidebarEntry

    @State private var isHeartbeatPopoverShown = false

    private var items: [StatusLineItem] {
        if let status = entry.status {
            return StatusLineFormat.items(
                status,
                context: viewModel.contextStats,
                subagents: viewModel.selectedSubagentLineInfo,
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

    private var modelConfirmationTitle: String {
        guard let pending = viewModel.pendingModelSwitch else { return "" }
        let from = pending.fromModelName ?? "current model"
        return "Switch \(pending.entryName) from \(from) to \(pending.toModel.displayName)?"
    }

    private var thinkingConfirmationTitle: String {
        guard let pending = viewModel.pendingThinkingChange else { return "" }
        let from = pending.fromLevel ?? "current level"
        return "Switch \(pending.entryName) thinking from \(from) to \(pending.toLevel)?"
    }

    var body: some View {
        // Issue #76: the line always renders now — the clock menu at its end
        // switches the transcript's timestamp display and must stay reachable
        // even when an entry has no status items at all (offline rows).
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
                timestampModeMenu
            }
            .font(.caption2)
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
            .confirmationDialog(
                thinkingConfirmationTitle,
                isPresented: Binding(
                    get: { viewModel.pendingThinkingChange != nil },
                    set: { if !$0 { viewModel.cancelThinkingChange() } }
                ),
                titleVisibility: .visible
            ) {
                Button("Switch thinking level") {
                    // Same capture-at-tap rule as the model dialog above.
                    let pending = viewModel.pendingThinkingChange
                    Task { await viewModel.confirmThinkingChange(pending) }
                }
                Button("Cancel", role: .cancel) {
                    viewModel.cancelThinkingChange()
                }
            }
        }
    }

    /// The tiny clock menu at the end of the status line (issue #76): picks
    /// how the transcript shows timestamps — Gaps (default) or Every item —
    /// with a checkmark on the current mode; persisted in `state.json`.
    private var timestampModeMenu: some View {
        Menu {
            ForEach(TranscriptTimestampMode.allCases, id: \.self) { mode in
                Button {
                    viewModel.setTimestampMode(mode)
                } label: {
                    if mode == viewModel.timestampMode {
                        Label(mode.title, systemImage: "checkmark")
                    } else {
                        Text(mode.title)
                    }
                }
            }
        } label: {
            Image(systemName: "clock")
                .font(.caption2)
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(.secondary)
        .help("Timestamp display: \(viewModel.timestampMode.title) — \(viewModel.timestampMode.summary)")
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
                    ? Color.red
                    : (info?.runningCount ?? 0) > 0 ? Color.accentColor : Color.secondary
            )
            .help(subagentsTooltip(info))

        case .cron:
            Button {
                isHeartbeatPopoverShown = true
            } label: {
                Text(item.text)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Registered heartbeats (cron)")
            .popover(isPresented: $isHeartbeatPopoverShown, arrowEdge: .top) {
                HeartbeatsPopoverView(viewModel: viewModel)
            }

        case let .context(stats):
            Text(item.text)
                .foregroundStyle(stats.isWarning ? Color.orange : Color.secondary)
                .help(contextTooltip())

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
                    viewModel.requestModelSwitch(to: model)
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
                    viewModel.requestThinkingChange(to: level)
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
/// whenever it changes (the New Session flow asks for input focus, issue #27).
struct ComposerTextEditor: NSViewRepresentable {
    static let minHeight: CGFloat = 34
    static let maxHeight: CGFloat = 132

    @Binding var text: String
    @Binding var dynamicHeight: CGFloat
    @Binding var isComposing: Bool
    var isDisabled: Bool
    var focusToken: UInt64
    /// Called with the send mode the Return key picked (#43).
    var onSubmit: (SendMode) -> Void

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
        textView.font = NSFont.preferredFont(forTextStyle: .body)
        textView.textColor = NSColor.labelColor
        textView.insertionPointColor = NSColor.labelColor
        textView.textContainerInset = NSSize(width: 6, height: 7)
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
        DispatchQueue.main.async {
            context.coordinator.recalculateHeight()
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }

        let shouldBeEditable = !isDisabled
        if textView.isEditable != shouldBeEditable {
            textView.isEditable = shouldBeEditable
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
            textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            context.coordinator.isProgrammaticUpdate = false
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
            }
            recalculateHeight()
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            let composerView = textView as? ComposerTextView
            let modifiers = composerView?.lastKeyEventModifiers
                ?? NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask)
                ?? []
            let action = ComposerKeyLogic.actionForReturnSelector(
                selectorName: NSStringFromSelector(commandSelector),
                hasMarkedText: textView.hasMarkedText(),
                hadMarkedTextOnKeyDown: composerView?.hadMarkedTextOnKeyDown ?? false,
                shiftPressed: modifiers.contains(.shift),
                optionPressed: modifiers.contains(.option),
                controlOrCommandPressed: !modifiers.intersection([.control, .command]).isEmpty
            )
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
