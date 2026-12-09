import FleetCore
import SwiftUI

/// The sidebar toggle uses the same symbol and labels in every skin.
struct SidebarVisibilityButton: View {
    let viewModel: FleetViewModel
    @Environment(\.fleetSkin) private var skin

    private var title: String { viewModel.isSidebarVisible ? "Hide Sidebar" : "Show Sidebar" }

    var body: some View {
        Group {
            switch skin.id {
            case .classic:
                Button(action: viewModel.toggleSidebar) {
                    symbol(width: 22, height: 22)
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            case .fieldIndex:
                outlined(
                    width: 26, height: 27, radius: 5,
                    ink: FieldIndexInk.ink, border: skin.hairlineColor,
                    fill: skin.windowBackground
                )
            case .atmosphericPrecision:
                outlined(
                    width: 28, height: 28, radius: 7,
                    ink: AtmosphericPrecisionPalette.textPrimary,
                    border: AtmosphericPrecisionPalette.hairlineStrong,
                    fill: AtmosphericPrecisionPalette.surfaceElevated
                )
            case .quietInstrument:
                QuietIconButton(systemImage: "sidebar.left", action: viewModel.toggleSidebar, help: helpText)
            case .emberGraphite:
                outlined(
                    width: 26, height: 26, radius: 7,
                    ink: EmberGraphitePalette.dim, border: EmberGraphitePalette.hairlineStrong,
                    fill: .clear
                )
            }
        }
        .help(helpText)
        .accessibilityLabel(title)
    }

    private var helpText: String { "\(title) (⌘D)" }

    private func outlined(
        width: CGFloat, height: CGFloat, radius: CGFloat, ink: Color, border: Color, fill: Color
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return Button(action: viewModel.toggleSidebar) {
            symbol(width: width, height: height)
                .foregroundStyle(ink)
                .background(fill, in: shape)
                .overlay(shape.strokeBorder(border, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func symbol(width: CGFloat, height: CGFloat) -> some View {
        Image(systemName: "sidebar.left")
            .font(.system(size: 13, weight: .medium))
            .frame(width: width, height: height)
            .contentShape(Rectangle())
    }
}

/// A minimal conversation header when there isn't a selection to supply one.
/// It stays within the window content area, below the native title bar.
struct EmptyConversationSidebarHeader: View {
    let viewModel: FleetViewModel
    @Environment(\.fleetSkin) private var skin

    var body: some View {
        if !viewModel.isSidebarVisible {
            SidebarVisibilityButton(viewModel: viewModel)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(skin.sidebarBackground)
            SkinHairline()
        }
    }
}
