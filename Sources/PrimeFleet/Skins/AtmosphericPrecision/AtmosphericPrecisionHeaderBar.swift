import FleetCore
import SwiftUI

/// The Atmospheric Precision header band (issue #148): the bespoke top bar
/// of the conversation pane — the live status dot, the entry's name, its
/// kind capsule and the model's monospaced label on the left; the pin
/// toggle, the subagent-panel toggle and the in-window skin picker on the
/// right — closed by a crisp bottom hairline.
struct AtmosphericPrecisionHeaderBar: View {
    let context: SkinRootContext
    let entry: SidebarEntry

    @Environment(\.fleetSkin) private var skin

    private var viewModel: FleetViewModel { context.viewModel }

    private var kindLabel: String {
        entry.kind == .bots ? "FleetOS Bot" : "Root Session"
    }

    var body: some View {
        HStack(spacing: 10) {
            if !viewModel.isSidebarVisible {
                SidebarVisibilityButton(viewModel: viewModel)
            }
            AtmosphericPrecisionStatusDot(isOnline: entry.isOnline)
            Text(entry.displayName)
                .font(.system(size: 13, weight: .semibold))
                .italic(entry.isDisplayNameDerived)
                .foregroundStyle(AtmosphericPrecisionPalette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(kindLabel)
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(
                    Capsule().fill(AtmosphericPrecisionPalette.surfaceSubtle)
                )
                .overlay(
                    Capsule().strokeBorder(AtmosphericPrecisionPalette.hairline, lineWidth: 1)
                )
                .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
            if let modelName = entry.status?.modelName {
                Text(modelName)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(AtmosphericPrecisionPalette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if viewModel.isDemoMode {
                Text("Fixtures Demo")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(skin.accent.opacity(0.12)))
                    .foregroundStyle(skin.accent)
            }
            Spacer(minLength: 12)
            pinToggle
            subagentToggle
            AtmosphericPrecisionSkinPickerMenu()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(AtmosphericPrecisionPalette.headerBackground)
        .overlay(alignment: .bottom) {
            AtmosphericPrecisionHairline()
        }
    }

    /// The pin toggle: quiet at rest, cobalt-tinted while the entry is
    /// pinned (Cmd+Shift+X).
    private var pinToggle: some View {
        let isPinned = viewModel.isSelectedEntryPinned
        return Button {
            viewModel.togglePinSelected()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "pin")
                    .font(.system(size: 11, weight: .medium))
                Text(isPinned ? "Pinned" : "Pin")
                    .font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(
                isPinned
                    ? RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(skin.accent.opacity(0.11))
                    : nil
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        isPinned ? skin.accent : Color.clear,
                        lineWidth: 0.5
                    )
            )
            .contentShape(Rectangle())
            .modifier(AtmosphericPrecisionHoverFill(
                fill: AtmosphericPrecisionPalette.rowHover,
                resting: isPinned ? skin.accent : AtmosphericPrecisionPalette.textSecondary,
                hovered: AtmosphericPrecisionPalette.textPrimary,
                cornerRadius: 6
            ))
        }
        .buttonStyle(.plain)
        .help("Pin / Unpin (Cmd+Shift+X)")
    }

    /// The subagent-panel toggle: the design's ⑂ readout with the running
    /// descendant count, highlighted while any run, red while a failure is
    /// unopened (Cmd+Option+I).
    private var subagentToggle: some View {
        let info = viewModel.selectedSubagentLineInfo
        let hasFailure = info?.hasUnopenedFailure == true
        let running = info?.runningCount ?? 0
        let isActive = viewModel.isSubagentPanelVisible
        return Button {
            viewModel.toggleSubagentPanel()
        } label: {
            HStack(spacing: 5) {
                Text("⑂")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                Text("\(running)")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        hasFailure
                            ? AtmosphericPrecisionPalette.redSoft
                            : isActive || running > 0
                                ? skin.accent.opacity(0.11)
                                : Color.clear
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        hasFailure
                            ? skin.statusError.opacity(0.30)
                            : isActive || running > 0
                                ? skin.accent.opacity(0.28)
                                : Color.clear,
                        lineWidth: 0.5
                    )
            )
            .contentShape(Rectangle())
            .modifier(AtmosphericPrecisionHoverFill(
                fill: AtmosphericPrecisionPalette.rowHover,
                resting: hasFailure
                    ? skin.statusError
                    : isActive || running > 0
                        ? skin.accent
                        : AtmosphericPrecisionPalette.textSecondary,
                hovered: AtmosphericPrecisionPalette.textPrimary,
                cornerRadius: 6
            ))
        }
        .buttonStyle(.plain)
        .help(subagentsTooltip(info))
    }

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
}

/// The skin's in-window interface switcher (issue #148): a quiet palette
/// menu on the header's trailing edge listing every shipped skin with a
/// checkmark on the active one. Writes the same `UserDefaults` key as the
/// View › Interface menu, so the two never disagree and a switch repaints
/// live.
struct AtmosphericPrecisionSkinPickerMenu: View {
    @AppStorage("primeFleet.selectedSkinID") private var selectedSkinRaw = FleetSkinID.fieldIndex.rawValue

    private var selectedSkinID: FleetSkinID {
        FleetSkinID(rawValue: selectedSkinRaw) ?? .fieldIndex
    }

    var body: some View {
        Menu {
            ForEach(FleetSkinID.allCases) { skinID in
                Button {
                    selectedSkinRaw = skinID.rawValue
                } label: {
                    HStack {
                        Text(skinID.displayName)
                        if skinID == selectedSkinID {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "paintpalette")
                    .font(.system(size: 11, weight: .medium))
                Text(selectedSkinID.displayName)
                    .font(.system(size: 12))
                    .lineLimit(1)
            }
            .foregroundStyle(AtmosphericPrecisionPalette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .contentShape(Rectangle())
            .modifier(AtmosphericPrecisionHoverFill(
                fill: AtmosphericPrecisionPalette.rowHover,
                resting: AtmosphericPrecisionPalette.textSecondary,
                hovered: AtmosphericPrecisionPalette.textPrimary,
                cornerRadius: 6
            ))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Switch interface skin")
    }
}
