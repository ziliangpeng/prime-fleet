import FleetCore
import SwiftUI

/// The Atmospheric Precision status line (issue #148): the read-only strip
/// below the composer — the model and thinking menus, the live activity
/// readout, and on the right the ctx pill (amber at 80%+) and the subagent
/// panel toggle — in the design's caption typography. The items and the
/// write actions behind the menus are the shared `StatusLineFormat` /
/// view-model ones, so behavior matches the Classic bar exactly.
struct AtmosphericPrecisionStatusLine: View {
    let context: SkinRootContext
    let entry: SidebarEntry

    @Environment(\.fleetSkin) private var skin

    private var viewModel: FleetViewModel { context.viewModel }

    /// The selected entry's context stats, whichever source reported them
    /// (the shared items already fall back the same way).
    private var contextStats: ContextStats? {
        viewModel.contextStats
    }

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
        if entry.isOnline, let contextStats = viewModel.contextStats {
            fallback.append(.context(contextStats))
        }
        return fallback
    }

    @State private var isHeartbeatPopoverShown = false

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                itemView(for: item)
                if item != items.last {
                    Text("·")
                        .foregroundStyle(AtmosphericPrecisionPalette.textQuaternary)
                }
            }
            Spacer(minLength: 0)
            rightSide
        }
        .font(.system(size: 11.5))
        .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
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
                // Capture synchronously at tap time: dismissing the dialog
                // cancels `pendingModelSwitch` before a deferred Task could
                // read it.
                let pending = viewModel.pendingModelSwitch
                Task { await viewModel.confirmModelSwitch(pending) }
            }
            Button("Cancel", role: .cancel) {
                viewModel.cancelModelSwitch()
            }
        }
        .popover(isPresented: $isHeartbeatPopoverShown, arrowEdge: .top) {
            AtmosphericPrecisionHeartbeatsPopover(viewModel: viewModel)
        }
    }

    /// Refetch the model list when the selected row or its live session
    /// changes (mirrors the Classic status line).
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

        case let .effort(effort):
            AgentEffortMenu(current: effort, onSelect: { choice in
                Task { await viewModel.setAgentEffort(choice, for: entry) }
            }) {
                Text(effort.compactLabel)
                    .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
                    .contentShape(Rectangle())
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

        case let .activity(detail):
            // The live activity readout: the cobalt spinner while the
            // session works, the detail text beside it.
            HStack(spacing: 5) {
                if viewModel.isSelectedEntryWorking {
                    AtmosphericPrecisionSpinner()
                }
                Text(detail)
            }
            .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)

        case let .subagents(info):
            // The subagent readout renders as the trailing toggle chip (see
            // `rightSide`), keeping the design's left / right split; nothing
            // flows here.
            let _ = info
            EmptyView()

        case .cron:
            Button {
                isHeartbeatPopoverShown = true
            } label: {
                Text(item.text)
            }
            .buttonStyle(.plain)
            .foregroundStyle(
                viewModel.heartbeatJobs.isEmpty
                    ? AtmosphericPrecisionPalette.textSecondary
                    : skin.accent
            )
            .help("Active heartbeats — click for details")

        case .context:
            // The ctx pill renders on the strip's trailing side (see
            // `rightSide`); nothing flows here.
            EmptyView()

        case .tokens:
            Text(item.text)
                .monospacedDigit()
                .help(tokensTooltip())

        default:
            Text(item.text)
        }
    }

    // MARK: - Right side

    /// The right side keeps its own affordances even when the shared items
    /// already cover them, so the strip's trailing edge never jumps: the
    /// subagent toggle chip with the running count, highlighted while any
    /// run or a failure is unopened.
    @ViewBuilder
    private var rightSide: some View {
        if let stats = contextStats {
            // The ctx pill: the monospaced readout in a subtle chip, amber
            // and semibold at 80%+ (issue #42), with the cumulative usage
            // tooltip.
            Text("ctx \(StatusLineFormat.contextText(stats))")
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(
                            stats.isWarning
                                ? AtmosphericPrecisionPalette.amberSoft
                                : AtmosphericPrecisionPalette.surfaceSubtle
                        )
                )
                .foregroundStyle(
                    stats.isWarning
                        ? AtmosphericPrecisionPalette.amber
                        : AtmosphericPrecisionPalette.textSecondary
                )
                .fontWeight(stats.isWarning ? .semibold : .regular)
                .help(contextTooltip())
        }
        if let info = viewModel.selectedSubagentLineInfo {
            Button {
                viewModel.toggleSubagentPanel()
            } label: {
                HStack(spacing: 5) {
                    Text("⑂")
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                    Text("\(info.displayCount)")
                        .monospacedDigit()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(info.hasUnopenedFailure
                            ? AtmosphericPrecisionPalette.redSoft
                            : (viewModel.isSubagentPanelVisible || info.runningCount > 0
                                ? skin.accent.opacity(0.11)
                                : AtmosphericPrecisionPalette.surfaceSubtle)
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            info.hasUnopenedFailure
                                ? skin.statusError.opacity(0.30)
                                : (viewModel.isSubagentPanelVisible || info.runningCount > 0
                                    ? skin.accent.opacity(0.28)
                                    : AtmosphericPrecisionPalette.hairline),
                            lineWidth: 1
                        )
                )
                .foregroundStyle(SubagentLinePresentation.tint(
                    info,
                    failure: skin.statusError,
                    running: skin.accent,
                    idle: AtmosphericPrecisionPalette.textSecondary,
                    empty: AtmosphericPrecisionPalette.textTertiary
                ))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(SubagentLinePresentation.tooltip(info))
        }
    }

    // MARK: - Menus & tooltips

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
            HStack(spacing: 4) {
                if viewModel.isFetchingModels {
                    AtmosphericPrecisionSpinner()
                }
                Text(currentName)
            }
            .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
            .contentShape(Rectangle())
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
        HStack(spacing: 4) {
            Text("thinking:")
            Text(valueText)
        }
        .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
        .contentShape(Rectangle())
    }

    private func contextTooltip() -> String {
        if let usage = entry.status.flatMap(StatusLineFormat.usageTooltip) {
            return "Context usage · cumulative \(usage)"
        }
        return "Context usage against the model's context window"
    }

    private func tokensTooltip() -> String {
        if let statusText = entry.status {
            return StatusLineFormat.tokensTooltip(statusText)
        }
        return "Cumulative input/output tokens"
    }
}

/// The slash-command popover (issue #94) in the design's elevated style.
struct AtmosphericPrecisionSlashPopover: View {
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
        VStack(alignment: .leading, spacing: header == nil ? 0 : Self.headerSpacing) {
            if let header {
                Text(header)
                    .font(.system(size: 10.5, weight: .semibold))
                    .textCase(.uppercase)
                    .tracking(0.5)
                    .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
                    .padding(.horizontal, 8)
                    .frame(height: Self.headerHeight, alignment: .leading)
                    .padding(.top, Self.headerTopPadding)
            }
            if items.isEmpty {
                Text(emptyText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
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
        .padding(.horizontal, 5)
        .frame(width: 420, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(AtmosphericPrecisionPalette.surfaceElevated)
                .shadow(color: .black.opacity(0.25), radius: 14, y: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(AtmosphericPrecisionPalette.hairlineStrong, lineWidth: 1)
        )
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
        HStack {
            Text(label(for: item))
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(skin.accent)
            Spacer(minLength: 10)
            if let detail = detail(for: item) {
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 9)
        .frame(height: Self.rowHeight)
        .contentShape(Rectangle())
        .background(
            isSelected
                ? RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(skin.accent.opacity(0.11))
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

/// The `@` bot-mention popover (issue #107) in the same elevated style.
struct AtmosphericPrecisionMentionPopover: View {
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

    static func listHeight(rowCount: Int) -> CGFloat {
        CGFloat(min(max(rowCount, 1), maxVisibleRows)) * rowHeight + verticalPadding * 2
    }

    static func totalHeight(rowCount: Int) -> CGFloat {
        headerTopPadding + headerHeight + headerSpacing + listHeight(rowCount: rowCount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.headerSpacing) {
            Text("Mention Bot")
                .font(.system(size: 10.5, weight: .semibold))
                .textCase(.uppercase)
                .tracking(0.5)
                .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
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
        .padding(.horizontal, 5)
        .frame(width: 420, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(AtmosphericPrecisionPalette.surfaceElevated)
                .shadow(color: .black.opacity(0.25), radius: 14, y: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(AtmosphericPrecisionPalette.hairlineStrong, lineWidth: 1)
        )
    }

    private func scrollToSelection(_ proxy: ScrollViewProxy) {
        guard items.indices.contains(selectedIndex) else { return }
        proxy.scrollTo(items[selectedIndex].id, anchor: .center)
    }

    @ViewBuilder
    private func row(_ item: BotMentionCandidate, index: Int) -> some View {
        let isSelected = index == selectedIndex
        HStack(spacing: 7) {
            AtmosphericPrecisionStatusDot(isOnline: item.isOnline)
            Text("@\(item.name)")
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(skin.accent)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9)
        .frame(height: Self.rowHeight)
        .contentShape(Rectangle())
        .background(
            isSelected
                ? RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(skin.accent.opacity(0.11))
                : nil
        )
        .onTapGesture { onSelect(index) }
    }
}


/// The heartbeats popover (issue #38) in the design's elevated style: the
/// selected session's registered `cron_list` jobs, refetched on open and
/// whenever the daemon broadcasts `heartbeats_changed` while open.
private struct AtmosphericPrecisionHeartbeatsPopover: View {
    let viewModel: FleetViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Heartbeats")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AtmosphericPrecisionPalette.textPrimary)
                if viewModel.isFetchingHeartbeats {
                    AtmosphericPrecisionSpinner()
                }
                Spacer()
            }
            if let error = viewModel.heartbeatError {
                Text(error)
                    .font(.system(size: 11.5))
                    .foregroundStyle(AtmosphericPrecisionPalette.red)
                    .lineLimit(3)
            } else if viewModel.heartbeatJobs.isEmpty && !viewModel.isFetchingHeartbeats {
                Text("No active heartbeats.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
            } else {
                ForEach(Array(viewModel.heartbeatJobs.enumerated()), id: \.offset) { index, job in
                    AtmosphericPrecisionHeartbeatRow(job: job)
                    if index < viewModel.heartbeatJobs.count - 1 {
                        AtmosphericPrecisionHairline()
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

private struct AtmosphericPrecisionHeartbeatRow: View {
    let job: HeartbeatJob

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(job.label ?? "heartbeat")
                    .font(.system(size: 12.5))
                    .foregroundStyle(AtmosphericPrecisionPalette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(job.scheduleExpression ?? "")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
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
            .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
            if let prompt = job.prompt {
                Text(prompt)
                    .font(.system(size: 11))
                    .foregroundStyle(AtmosphericPrecisionPalette.textQuaternary)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
        }
        .padding(.vertical, 3)
    }
}
