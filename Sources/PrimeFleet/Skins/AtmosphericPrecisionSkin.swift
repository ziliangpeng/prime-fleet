import AppKit
import SwiftUI

/// The Atmospheric Precision skin (issue #139): a clean, high-clarity
/// studio palette — a white canvas with a cool slate sidebar and inspector
/// panel, slate hairlines, and a vivid cobalt accent. User bubbles are solid
/// cobalt with white text (crystal-clear legibility), geometry is generous
/// (14 pt bubbles and clips, 12 pt composer), and the timestamp gutter and
/// sidebar sit at 50 / 238 pt. Every color is a dynamic light/dark pair
/// declared through `FleetSkin.hexColor` as the palette's exact hex values,
/// so the skin reads as itself and needs no asset catalog. Tokens not listed
/// keep the Classic defaults where they are already skin-neutral (status
/// colors, bubble padding, composer inset).
extension FleetSkin {
    static let atmosphericPrecision = FleetSkin(
        id: .atmosphericPrecision,
        // Canvas: a clean white (light) / deep ink (dark) surface for the
        // window and the conversation pane.
        windowBackground: FleetSkin.hexColor(light: "#FFFFFF", dark: "#111318"),
        sidebarBackground: FleetSkin.hexColor(light: "#F4F5F8", dark: "#171A21"),
        conversationBackground: FleetSkin.hexColor(light: "#FFFFFF", dark: "#111318"),
        // Composer: a white card with a slate border at the 12 pt radius.
        composerBackground: FleetSkin.hexColor(light: "#FFFFFF", dark: "#191D26"),
        composerBorder: FleetSkin.hexColor(light: "#D7DCE6", dark: "#2D3546"),
        subagentPanelBackground: FleetSkin.hexColor(light: "#F7F8FB", dark: "#14171D"),
        hairlineColor: FleetSkin.hexColor(light: "#E2E6EE", dark: "#282E3A"),
        // Accent: vivid cobalt in light mode, luminous periwinkle in dark.
        accent: FleetSkin.hexColor(light: "#4F6EF7", dark: "#6B85FF"),
        // The soft cobalt tint of pinned rows.
        pinnedRowTint: FleetSkin.hexColor(light: "#EEF1FE", dark: "#1E2540"),
        // User bubbles: solid cobalt with white text — high contrast in both
        // modes.
        userBubbleFill: FleetSkin.hexColor(light: "#4F6EF7", dark: "#3D5CE8"),
        userBubbleText: FleetSkin.hexColor(light: "#FFFFFF", dark: "#FFFFFF"),
        voiceClipFill: FleetSkin.hexColor(light: "#E8EEFE", dark: "#232D4F"),
        codeBlockBackground: FleetSkin.hexColor(light: "#F6F7FA", dark: "#181C24"),
        // Geometry: a 50 pt timestamp gutter, a 238 pt sidebar, generous 14 pt
        // bubbles and clips, a 12 pt composer.
        sidebarIdealWidth: 238,
        reservedLeadingWidth: 609,
        timestampGutterWidth: 50,
        messageCornerRadius: 14,
        voiceClipCornerRadius: 14,
        composerCornerRadius: 12
    )
}
