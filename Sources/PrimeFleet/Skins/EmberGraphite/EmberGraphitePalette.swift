import AppKit
import SwiftUI

/// The Ember & Graphite palette (issue #150): the exact light/dark pairs of
/// the studio design — layered graphite surfaces, hairline separators, and
/// the restrained ember amber reserved for live activity — as dynamic
/// `NSColor` providers, so the skin needs no asset catalog. Colors the
/// shared `FleetSkin` tokens already carry (surfaces, accent, status colors)
/// are read from the environment; everything bespoke to this layout lives
/// here.
enum EmberGraphitePalette {
    // MARK: - Surfaces

    /// The conversation pane's paper: `--win`.
    static let window = FleetSkin.hexColor(light: "#F6F6F8", dark: "#1D1D22")
    /// The sidebar column: `--side`.
    static let sidebar = FleetSkin.hexColor(light: "#EDEDEF", dark: "#212127")
    /// The subagent tree panel: `--panel`.
    static let panel = FleetSkin.hexColor(light: "#F1F1F4", dark: "#191920")
    /// The composer's input well: `--panel` as well.
    static let composerField = panel
    /// Code blocks: `--codebg`.
    static let codeBackground = FleetSkin.hexColor(light: "#EDEDF1", dark: "#131317")

    // MARK: - Ink

    /// Primary text: `--text`.
    static let text = FleetSkin.hexColor(light: "#1F1F26", dark: "#E9E9EE")
    /// Secondary text: `--dim`.
    static let dim = FleetSkin.hexColor(light: "#6D6D78", dark: "#9B9BA6")
    /// Tertiary text: `--faint`.
    static let faint = FleetSkin.hexColor(light: "#9A9AA4", dark: "#66666F")

    // MARK: - Hairlines

    /// The quiet 1 pt separator: `--hair` (9% ink light, 8% light-dark).
    static let hairline = Color.primary.opacity(0.09)
    /// The stronger rule (borders, table grids): `--hair2`.
    static let hairlineStrong = Color.primary.opacity(0.16)
    /// A code block's border: `--codebr`.
    static let codeBorder = Color.primary.opacity(0.11)

    // MARK: - Ember accent family

    /// The ember amber: `--accent` (same pair as the skin token).
    static let accent = FleetSkin.hexColor(light: "#B9690E", dark: "#F0A63C")
    /// The hover ember: `--accent-hi`.
    static let accentHighlight = FleetSkin.hexColor(light: "#D07C14", dark: "#FFC061")
    /// Ink on a filled ember surface: `--accent-ink`.
    static let accentInk = FleetSkin.hexColor(light: "#FFFFFF", dark: "#241503")
    /// The selection wash: `--sel`.
    static let selection = ember(0.16, dark: 0.20)
    /// The pinned row's resting wash: `--accent-soft2`.
    static let pinnedWash = ember(0.07, dark: 0.07)
    /// The pinned row's hover wash: `--accent-soft`.
    static let pinnedHoverWash = ember(0.12, dark: 0.15)
    static let rowRunningTint = SidebarRowTintColor(
        light: "#3F9463", lightAlpha: 0.15, dark: "#5FD08E", darkAlpha: 0.13
    )
    static let rowAttentionTint = SidebarRowTintColor(
        light: "#CFA51A", lightAlpha: 0.24, dark: "#F2D25C", darkAlpha: 0.16
    )
    /// The user / voice bubble fill: `--userbub`.
    static let userBubble = ember(0.13, dark: 0.16)
    /// The user / voice bubble border: `--userbub-br`.
    static let userBubbleBorder = ember(0.25, dark: 0.30)
    /// The composer's focus ring glow: `--accent-soft2` around the field.
    static let focusGlow = ember(0.07, dark: 0.07)
    /// The mic button's focus ring glow: `--accent-soft`.
    static let micFocusGlow = ember(0.12, dark: 0.15)

    /// One ember wash at `alpha` over the light-family amber (`rgb(197,112,16)`)
    /// and `darkAlpha` over the dark-family amber (`rgb(240,166,60)`) — the
    /// exact rgba pairs the design declares for its soft states.
    private static func ember(_ alpha: CGFloat, dark darkAlpha: CGFloat) -> Color {
        FleetSkin.color(
            light: NSColor(srgbRed: 197 / 255, green: 112 / 255, blue: 16 / 255, alpha: alpha),
            dark: NSColor(srgbRed: 240 / 255, green: 166 / 255, blue: 60 / 255, alpha: darkAlpha)
        )
    }

    // MARK: - Semantic colors

    /// Online green: `--green`.
    static let green = FleetSkin.hexColor(light: "#1F9D55", dark: "#3DDC7F")
    /// Error red: `--red`.
    static let red = FleetSkin.hexColor(light: "#D93A2B", dark: "#FF5F56")
    /// The unread dot's blue: `--blue`.
    static let blue = FleetSkin.hexColor(light: "#2F6FD8", dark: "#6AA5FF")
    /// The activity split's thinking tint: `.t1`.
    static let thinkTint = FleetSkin.hexColor(light: "#1A6FB0", dark: "#7CC0FF")
    /// The activity split's tool tint: `.t2`.
    static let toolTint = FleetSkin.hexColor(light: "#A06308", dark: "#FFD479")

    // MARK: - Menu chrome

    /// The popover / toast surface: `--menu-bg`.
    static let menuBackground = FleetSkin.color(
        light: NSColor(srgbRed: 252 / 255, green: 252 / 255, blue: 253 / 255, alpha: 0.86),
        dark: NSColor(srgbRed: 38 / 255, green: 38 / 255, blue: 44 / 255, alpha: 0.92)
    )
    /// The popover / toast border: `--menu-br`.
    static let menuBorder = Color.primary.opacity(0.14)
    /// The segmented switcher's well: the mid-gray `rgba(120,120,130,.16)`,
    /// the same value in both appearances.
    static let segmentWell = Color(
        nsColor: NSColor(srgbRed: 120 / 255, green: 120 / 255, blue: 130 / 255, alpha: 0.16)
    )

    // MARK: - Typography

    /// A monospaced font at the design's many mono sizes.
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

/// A hairline rule in the skin's own chrome: a plain 1 pt rectangle, since
/// the design draws its own separators instead of the system `Divider`.
struct EmberGraphiteRule: View {
    var color: Color = EmberGraphitePalette.hairline

    var body: some View {
        Rectangle()
            .fill(color)
            .frame(height: 1)
    }
}

/// The design's tiny activity spinner: an 11 pt ember arc, rotating.
struct EmberGraphiteSpinner: View {
    var tint: Color = EmberGraphitePalette.accent
    var size: CGFloat = 11
    @State private var isSpinning = false

    var body: some View {
        Circle()
            .trim(from: 0, to: 0.28)
            .stroke(tint, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
            .frame(width: size, height: size)
            .rotationEffect(.degrees(isSpinning ? 360 : 0))
            .animation(.linear(duration: 0.8).repeatForever(autoreverses: false), value: isSpinning)
            .onAppear { isSpinning = true }
    }
}

/// The status dot of the sidebar and child rows: filled green with a soft
/// glow while online, a hollow faint ring while offline.
struct EmberGraphiteStatusDot: View {
    let isOnline: Bool

    var body: some View {
        if isOnline {
            Circle()
                .fill(EmberGraphitePalette.green)
                .frame(width: 8, height: 8)
                .shadow(color: EmberGraphitePalette.green.opacity(0.5), radius: 2.5)
                .accessibilityLabel("Online")
        } else {
            Circle()
                .strokeBorder(EmberGraphitePalette.faint, lineWidth: 1.5)
                .frame(width: 8, height: 8)
                .accessibilityLabel("Offline")
        }
    }
}
