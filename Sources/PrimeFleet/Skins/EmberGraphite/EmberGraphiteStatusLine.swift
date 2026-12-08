import FleetCore
import SwiftUI

/// The Ember & Graphite status line (issue #150): the design's monospaced
/// footer bar — the model and thinking menus on the left, the live activity
/// centered, the cumulative token readout, the context meter and the
/// subagent tree toggle on the right. The menus and the tree toggle drive
/// the same view-model actions as the Classic status line, including the
/// context-window confirmation on a shrinking model switch.
struct EmberGraphiteStatusLine: View {
    let viewModel: FleetViewModel
    let entry: SidebarEntry

    private var items: [StatusLineItem] {
        if let status = entry.status {
            return StatusLineFormat.items(
                status,
                context: viewModel.contextStats,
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
        if entry.isOnline, let context = viewModel.contextStats {
            fallback.append(.context(context))
        }
        return fallback
    }

    /// The center activity text: the status line's activity detail, live
    /// while the row is working.
    private var activityText: String? {
        for item in items {
            if case let .activity(detail) = item {
                return detail
            }
        }
        return nil
    }

    /// The context item's tooltip: the cumulative usage.
    private func contextTooltip() -> String {
        if let usage = entry.status.flatMap(StatusLineFormat.usageTooltip) {
            return "Context usage · cumulative \(usage)"
        }
        return "Context usage against the model's context window"
    }

    /// The tokens item's tooltip: the cumulative cost.
    private func tokensTooltip() -> String {
        if let status = entry.status {
            return StatusLineFormat.tokensTooltip(status)
        }
        return "Cumulative input/output tokens"
    }

    /// The ⑂ item's tooltip: the running names plus how to open the panel.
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
    /// a model switch.
    private var modelConfirmationTitle: String {
        guard let pending = viewModel.pendingModelSwitch else { return "" }
        let from = pending.fromModelName ?? "current model"
        let tokens = pending.contextTokens.map { "\($0) tokens" } ?? "the current context"
        let window = pending.targetContextWindow.map { "\($0) tokens" } ?? "its context window"
        return "Switch \(pending.entryName) from \(from) to \(pending.toModel.displayName)? "
            + "\(tokens) exceeds \(pending.toModel.displayName)'s context window (\(window))."
    }

    /// Refetch the model list when the selected row or its live session changes.
    private var statusLoadKey: String {
        "\(entry.listID.list.rawValue)/\(entry.listID.key)/\(entry.activeSessionId ?? "-")"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let error = viewModel.statusActionError {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("✗")
                        .font(.system(size: 9, weight: .bold))
                    Text(error)
                        .font(.system(size: 10.5))
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Button("Dismiss") {
                        viewModel.clearStatusActionError()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5))
                    .foregroundStyle(EmberGraphitePalette.accent)
                }
                .foregroundStyle(EmberGraphitePalette.red)
            }
            HStack(spacing: 10) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    itemView(for: item)
                }
                Spacer(minLength: 0)
                activitySegment
                Spacer(minLength: 0)
                trailingSegment
            }
            .font(EmberGraphitePalette.mono(11))
            .foregroundStyle(EmberGraphitePalette.faint)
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
                    // dialog cancels `pendingModelSwitch` before a deferred
                    // Task could read it.
                    let pending = viewModel.pendingModelSwitch
                    Task { await viewModel.confirmModelSwitch(pending) }
                }
                Button("Cancel", role: .cancel) {
                    viewModel.cancelModelSwitch()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 5)
        .padding(.bottom, 7)
    }

    // MARK: - Items

    @ViewBuilder
    private func itemView(for item: StatusLineItem) -> some View {
        switch item {
        case let .model(name):
            if entry.isOnline {
                modelMenu(currentName: name)
            } else {
                Text(name)
            }
        case .thinking:
            let display = viewModel.thinkingDisplay
            if display.isInteractive && entry.isOnline {
                thinkingMenu(display)
            } else {
                thinkingLabel(display.valueText)
                    .help(display.tooltip ?? "")
            }
        case .subagents:
            // Rendered on the trailing edge with the tree toggle.
            EmptyView()
        case let .cron(label):
            Text("⏱ \(label)")
                .help(cronTooltip())
        case .queued, .steering, .followUps:
            Text(item.text)
        case .context:
            // Rendered on the trailing edge.
            EmptyView()
        case .tokens:
            // Rendered on the trailing edge.
            EmptyView()
        case .activity:
            // Rendered as the centered live segment.
            EmptyView()
        }
    }

    private func cronTooltip() -> String {
        guard !viewModel.heartbeatJobs.isEmpty else {
            return "Registered cron / heartbeat jobs"
        }
        return viewModel.heartbeatJobs
            .map { job in
                let label = job.label ?? "heartbeat"
                let schedule = job.scheduleExpression ?? ""
                return schedule.isEmpty ? label : "\(label) (\(schedule))"
            }
            .joined(separator: "\n")
    }

    // MARK: - Center segment

    /// The centered live activity: a green dot plus the activity detail
    /// while the row is working, the plain detail otherwise.
    private var activitySegment: some View {
        HStack(spacing: 6) {
            if viewModel.isSelectedEntryWorking {
                Circle()
                    .fill(EmberGraphitePalette.green)
                    .frame(width: 5, height: 5)
                Text(activityText ?? "working…")
                    .foregroundStyle(EmberGraphitePalette.dim)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else if let activityText {
                Text(activityText)
                    .foregroundStyle(EmberGraphitePalette.dim)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .frame(maxWidth: 220)
    }

    // MARK: - Trailing segment

    /// The right-edge cluster: the cumulative tokens, the context meter and
    /// the subagent tree toggle.
    private var trailingSegment: some View {
        HStack(spacing: 10) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                switch item {
                case let .tokens(input, output):
                    Text(StatusLineFormat.tokensText(input: input, output: output))
                        .monospacedDigit()
                        .help(tokensTooltip())
                case let .context(stats):
                    Text(item.text)
                        .monospacedDigit()
                        .foregroundStyle(stats.isWarning ? EmberGraphitePalette.red : EmberGraphitePalette.dim)
                        .help(contextTooltip())
                case let .subagents(info):
                    treeToggle(info: info)
                default:
                    EmptyView()
                }
            }
        }
    }

    /// The ⑂ tree toggle: the bordered pill, ember while the panel is open,
    /// red while a failed descendant is unopened.
    private func treeToggle(info: SubagentLineInfo?) -> some View {
        let isOn = viewModel.isSubagentPanelVisible
        let isFailed = info?.hasUnopenedFailure == true
        return Button {
            viewModel.toggleSubagentPanel()
        } label: {
            Text(treeLabel(info: info))
                .padding(.horizontal, 7)
                .padding(.vertical, 1)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(
                            isFailed
                                ? EmberGraphitePalette.red.opacity(0.14)
                                : isOn ? EmberGraphitePalette.pinnedHoverWash : Color.clear
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(
                            isFailed
                                ? EmberGraphitePalette.red
                                : isOn ? EmberGraphitePalette.accent : EmberGraphitePalette.hairlineStrong,
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
        .foregroundStyle(
            isFailed
                ? EmberGraphitePalette.red
                : isOn ? EmberGraphitePalette.accent : EmberGraphitePalette.dim
        )
        .font(.system(size: 11, weight: isOn ? .semibold : .regular))
        .help(subagentsTooltip(info))
    }

    private func treeLabel(info: SubagentLineInfo?) -> String {
        if let info {
            return "⑂ \(info.runningCount)"
        }
        return "⑂ subagents"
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
            HStack(spacing: 3) {
                if viewModel.isFetchingModels {
                    EmberGraphiteSpinner(tint: EmberGraphitePalette.dim, size: 8)
                }
                Text(currentName)
                    .fontWeight(.semibold)
                    .foregroundStyle(EmberGraphitePalette.dim)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .fixedSize()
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
        HStack(spacing: 3) {
            Text("thinking: ")
                .foregroundStyle(EmberGraphitePalette.faint)
            Text(valueText)
                .fontWeight(.semibold)
                .foregroundStyle(EmberGraphitePalette.dim)
        }
    }
}
