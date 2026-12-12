import AppKit
import FleetCore
import SwiftUI

/// The same appearance-adaptive color at its resting and hovered strengths.
struct SidebarRowTintColor {
    let resting: Color
    let hovered: Color

    init(light: String, lightAlpha: CGFloat, dark: String, darkAlpha: CGFloat) {
        let lightColor = AdaptiveColor.nsColor(hex: light) ?? .black
        let darkColor = AdaptiveColor.nsColor(hex: dark) ?? .black
        resting = AdaptiveColor.color(
            light: lightColor.withAlphaComponent(lightAlpha),
            dark: darkColor.withAlphaComponent(darkAlpha)
        )
        hovered = AdaptiveColor.color(
            light: lightColor.withAlphaComponent(lightAlpha * 1.35),
            dark: darkColor.withAlphaComponent(darkAlpha * 1.35)
        )
    }

    func color(hovered isHovered: Bool) -> Color { isHovered ? hovered : resting }
}

/// Paints status separately from selection so only the background crossfades.
/// A nil outline leaves the selected row to the native list highlight.
struct SidebarRowTintBackground: View {
    let cornerRadius: CGFloat
    let status: SidebarRowStatusTint
    let isSelected: Bool
    let isHovered: Bool
    let restingFill: Color
    var tintedGround: Color = .clear
    let runningTint: SidebarRowTintColor
    let attentionTint: SidebarRowTintColor
    var selectionOutline: Color? = nil

    private var shownStatus: SidebarRowStatusTint {
        if isSelected, status != .running || selectionOutline == nil { return .idle }
        return status
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let hovering = isHovered && !isSelected
        ZStack {
            shape.fill(restingFill)
                .opacity(shownStatus == .idle ? 1 : 0)
            shape.fill(tintedGround)
                .opacity(shownStatus == .idle ? 0 : 1)
            shape.fill(runningTint.color(hovered: hovering))
                .opacity(shownStatus == .running ? 1 : 0)
            shape.fill(attentionTint.color(hovered: hovering))
                .opacity(shownStatus == .needsAttention ? 1 : 0)
            if let selectionOutline {
                shape.strokeBorder(selectionOutline, lineWidth: 1)
                    .opacity(isSelected && shownStatus == .running ? 1 : 0)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: shownStatus)
    }
}
