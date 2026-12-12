import AppKit
import SwiftUI

/// The Atmospheric Precision palette (issue #148): the exact light/dark hex
/// pairs of the studio design — porcelain sidebar, calm white canvas,
/// hairline-connected inspector — with Cobalt Indigo as the single
/// authoritative accent and Emerald / Amber / Crimson reserved for live
/// semantic signals. Every color is a dynamic `NSColor` provider (no asset
/// catalog; Command Line Tools ship no `actool`), resolved per appearance
/// at draw time. Alpha-tinted colors carry their alpha inside the dynamic
/// provider, so light and dark keep their own calibrated translucency.
enum AtmosphericPrecisionPalette {
    // MARK: - Surfaces

    static let sidebarBackground = hex("#F4F5F8", "#181B21")
    static let canvasBackground = hex("#FFFFFF", "#131519")
    static let inspectorBackground = hex("#F7F8FB", "#171A20")
    static let headerBackground = hex("#F8F9FC", "#181B21")
    static let surfaceElevated = hex("#FFFFFF", "#1D2129")
    static let surfaceSubtle = hex("#F3F5F9", "#1B1F27")
    static let surfaceHover = hex("#EBEEF5", "#252A35")
    static let codeBackground = hex("#F6F7FA", "#1A1E26")
    static let composerBackground = hex("#FFFFFF", "#1A1E25")

    // MARK: - Hairlines

    static let hairline = rgba(15, 23, 42, 0.085, 255, 255, 255, 0.08)
    static let hairlineStrong = rgba(15, 23, 42, 0.15, 255, 255, 255, 0.15)

    // MARK: - Text

    static let textPrimary = hex("#111827", "#F3F4F6")
    static let textSecondary = hex("#4B5563", "#B4BCC8")
    static let textTertiary = hex("#6B7280", "#848D9C")
    static let textQuaternary = hex("#9CA3AF", "#5B6472")

    // MARK: - Accent & selection

    static let accent = hex("#4F6EF7", "#6E8BFF")
    static let accentHover = hex("#3D5CE8", "#819BFF")
    static let accentSoft = rgba(79, 110, 247, 0.11, 110, 139, 255, 0.16)
    static let accentRing = rgba(79, 110, 247, 0.36, 110, 139, 255, 0.42)
    static let rowHover = rgba(15, 23, 42, 0.045, 255, 255, 255, 0.055)
    static let rowSelected = rgba(79, 110, 247, 0.12, 110, 139, 255, 0.18)
    static let rowRunningTint = SidebarRowTintColor(
        light: "#2F9E73", lightAlpha: 0.13, dark: "#4FD1A1", darkAlpha: 0.14
    )
    static let rowAttentionTint = SidebarRowTintColor(
        light: "#D99A1F", lightAlpha: 0.16, dark: "#F2C14E", darkAlpha: 0.14
    )
    static let pinnedCardFill = rgba(79, 110, 247, 0.052, 110, 139, 255, 0.075)
    static let pinnedCardBorder = rgba(79, 110, 247, 0.13, 110, 139, 255, 0.18)
    static let childBannerFill = rgba(79, 110, 247, 0.065, 110, 139, 255, 0.10)
    static let childBannerBorder = rgba(79, 110, 247, 0.18, 110, 139, 255, 0.24)
    static let segmentTrack = rgba(128, 134, 148, 0.13, 128, 134, 148, 0.16)
    static let recoveryFooterFill = rgba(128, 134, 148, 0.04, 128, 134, 148, 0.05)

    // MARK: - User bubbles & voice clips

    static let userBubbleFill = hex("#4F6EF7", "#4664E8")
    static let userBubbleText = hex("#FFFFFF", "#FFFFFF")
    static let voiceWaveIdle = rgba(255, 255, 255, 0.32, 255, 255, 255, 0.30)
    static let voiceWavePlayed = hex("#FFFFFF", "#FFFFFF")
    static let voicePlayTint = rgba(255, 255, 255, 0.22, 255, 255, 255, 0.22)
    static let voicePlayHover = rgba(255, 255, 255, 0.32, 255, 255, 255, 0.32)
    static let voiceMetaText = rgba(255, 255, 255, 0.78, 255, 255, 255, 0.78)

    // MARK: - Semantic signals

    static let green = hex("#16A34A", "#34D399")
    static let greenSoft = rgba(22, 163, 74, 0.12, 52, 211, 153, 0.15)
    static let amber = hex("#D97706", "#FBBF24")
    static let amberSoft = rgba(217, 119, 6, 0.12, 251, 191, 36, 0.15)
    static let red = hex("#DC2626", "#F87171")
    static let redSoft = rgba(220, 38, 38, 0.11, 248, 113, 113, 0.15)
    static let violet = hex("#7C3AED", "#A78BFA")
    static let violetSoft = rgba(124, 58, 237, 0.10, 167, 139, 250, 0.14)
    static let teal = hex("#0D9488", "#2DD4BF")
    static let tealSoft = rgba(13, 148, 136, 0.10, 45, 212, 191, 0.14)

    // MARK: - Shadows

    /// The composer card's resting shadow.
    static let composerShadow = rgba(15, 23, 42, 0.06, 0, 0, 0, 0.38)
    /// The user bubble's soft cobalt lift.
    static let bubbleShadow = rgba(79, 110, 247, 0.18, 79, 110, 247, 0.22)
    /// The voice bubble's slightly stronger lift.
    static let voiceShadow = rgba(79, 110, 247, 0.22, 79, 110, 247, 0.26)

    // MARK: - Builders

    /// A light/dark pair of opaque hex colors (`#RRGGBB`).
    private static func hex(_ light: String, _ dark: String) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return FleetSkin.nsColor(hex: isDark ? dark : light) ?? .black
        })
    }

    /// A light/dark pair of translucent colors, each an RGB triple plus its
    /// own calibrated alpha.
    private static func rgba(
        _ lr: Int, _ lg: Int, _ lb: Int, _ la: Double,
        _ dr: Int, _ dg: Int, _ db: Int, _ da: Double
    ) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor(srgbRed: Double(dr) / 255, green: Double(dg) / 255, blue: Double(db) / 255, alpha: da)
                : NSColor(srgbRed: Double(lr) / 255, green: Double(lg) / 255, blue: Double(lb) / 255, alpha: la)
        })
    }
}

/// The design's monospaced label font (timestamps, code, durations, chips).
private func atmosphericMono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
    .system(size: size, weight: weight, design: .monospaced)
}

/// The crisp cobalt spinner (issue #148): a hairline ring with an accent
/// arc rotating once per 0.75 s, matching the design's spinner instead of
/// the system progress indicator.
struct AtmosphericPrecisionSpinner: View {
    @Environment(\.fleetSkin) private var skin
    var tint: Color? = nil

    private var color: Color { tint ?? skin.accent }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: false)) { context in
            let progress = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.75) / 0.75
            Circle()
                .trim(from: 0, to: 0.28)
                .stroke(color, style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
                .rotationEffect(.degrees(progress * 360))
                .frame(width: 12, height: 12)
        }
        .frame(width: 12, height: 12)
        .accessibilityLabel("Working")
    }
}

/// A vertical hairline of the design's calibrated tint.
private struct AtmosphericPrecisionVerticalHairline: View {
    var body: some View {
        Rectangle()
            .fill(AtmosphericPrecisionPalette.hairline)
            .frame(width: 1)
    }
}

/// A horizontal hairline of the design's calibrated tint.
struct AtmosphericPrecisionHairline: View {
    var body: some View {
        Rectangle()
            .fill(AtmosphericPrecisionPalette.hairline)
            .frame(height: 1)
    }
}

/// The two-axis status dot used across the sidebar and the tree (issue
/// #148): a solid dot with a soft halo while online, a hollow ring while
/// offline. The tree's worker axis reuses the same look through
/// `AtmosphericPrecisionTreeDot`.
struct AtmosphericPrecisionStatusDot: View {
    var isOnline: Bool

    var body: some View {
        if isOnline {
            Circle()
                .fill(AtmosphericPrecisionPalette.green)
                .frame(width: 8, height: 8)
                .overlay(
                    Circle().stroke(AtmosphericPrecisionPalette.greenSoft, lineWidth: 4)
                )
                .frame(width: 16, height: 16)
                .accessibilityLabel("Online")
        } else {
            Circle()
                .stroke(AtmosphericPrecisionPalette.textQuaternary, lineWidth: 1.5)
                .frame(width: 8, height: 8)
                .accessibilityLabel("Offline")
        }
    }
}
