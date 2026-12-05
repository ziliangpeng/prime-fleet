import AppKit
import SwiftUI

/// The Quiet Instrument skin (issue #139): a serene neutral palette — stone
/// white over charcoal surfaces, calm iris-indigo accent, whisper-soft
/// pinned tint. User bubbles are quiet neutral stone with primary text and
/// 10 pt corners; semantic colors are the calm green/amber/red set. Every
/// color is a dynamic light/dark pair declared through `FleetSkin.hexColor`
/// as the palette's exact hex values, so the skin reads as itself and needs
/// no asset catalog. Tokens not listed keep the Classic defaults (bubble
/// padding, composer inset, composer radius).
extension FleetSkin {
    static let quietInstrument = FleetSkin(
        id: .quietInstrument,
        // Canvas: stone white (light) / soft charcoal (dark).
        windowBackground: FleetSkin.hexColor(light: "#FFFFFF", dark: "#1A1B20"),
        sidebarBackground: FleetSkin.hexColor(light: "#F4F4F7", dark: "#1E1F26"),
        conversationBackground: FleetSkin.hexColor(light: "#FFFFFF", dark: "#1A1B20"),
        // Composer: a white card with a stone border (Classic's 8 pt radius).
        composerBackground: FleetSkin.hexColor(light: "#FFFFFF", dark: "#202128"),
        composerBorder: FleetSkin.hexColor(light: "#DDDDE5", dark: "#323442"),
        subagentPanelBackground: FleetSkin.hexColor(light: "#F7F7F9", dark: "#18191E"),
        hairlineColor: FleetSkin.hexColor(light: "#E6E6EC", dark: "#2D2F39"),
        // Accent: calm iris-indigo in light mode, luminous periwinkle in dark.
        accent: FleetSkin.hexColor(light: "#5B5BD6", dark: "#8B8CF7"),
        // The whisper-soft iris tint of pinned rows.
        pinnedRowTint: FleetSkin.hexColor(light: "#F0F0FA", dark: "#25263A"),
        // User bubbles: quiet neutral stone with primary text, 10 pt corners.
        userBubbleFill: FleetSkin.hexColor(light: "#EDEDF2", dark: "#282934"),
        voiceClipFill: FleetSkin.hexColor(light: "#ECECF4", dark: "#2A2B38"),
        codeBlockBackground: FleetSkin.hexColor(light: "#F3F3F7", dark: "#202128"),
        // Semantic colors: calm green, amber and red that stay quiet on the
        // stone surfaces.
        statusOnline: FleetSkin.hexColor(light: "#30A46C", dark: "#3DD68C"),
        statusWarning: FleetSkin.hexColor(light: "#D97706", dark: "#F5A524"),
        statusError: FleetSkin.hexColor(light: "#E5484D", dark: "#FF6369"),
        // Geometry: a 52 pt timestamp gutter, a 236 pt sidebar, 10 pt bubbles
        // and clips.
        sidebarIdealWidth: 236,
        reservedLeadingWidth: 607,
        timestampGutterWidth: 52,
        messageCornerRadius: 10,
        voiceClipCornerRadius: 10
    )
}
