import AppKit
import SwiftUI

/// The Quiet Instrument palette (issue #149): the exact light/dark hex pairs
/// of the design mockup, declared as dynamic `NSColor` providers so the
/// single indigo accent, the alive green, the failure red and the attention
/// amber resolve per appearance at draw time — no asset catalog (Command
/// Line Tools ship no `actool`). Everything else stays greyscale ink over
/// stone surfaces with hairline separators, per the design's "quiet by
/// default, loud only on state change" rule.
enum QuietInstrumentPalette {
    /// A light/dark-adaptive color from exact hex values and alphas.
    private static func rgba(
        lightHex: UInt32,
        lightAlpha: CGFloat,
        darkHex: UInt32,
        darkAlpha: CGFloat
    ) -> Color {
        func color(_ hex: UInt32, _ alpha: CGFloat) -> NSColor {
            NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: alpha
            )
        }
        let light = color(lightHex, lightAlpha)
        let dark = color(darkHex, darkAlpha)
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    private static func hex(_ lightHex: UInt32, _ darkHex: UInt32) -> Color {
        rgba(lightHex: lightHex, lightAlpha: 1, darkHex: darkHex, darkAlpha: 1)
    }

    // MARK: - Accent & semantic colors

    /// The one accent: iris-indigo in light mode, luminous periwinkle in dark.
    static let accent = hex(0x5B5BD6, 0x8B8CF7)
    /// The accent's soft wash (selected pills, focused composer halo).
    static let accentSoft = rgba(lightHex: 0x5B5BD6, lightAlpha: 0.12, darkHex: 0x8B8CF7, darkAlpha: 0.16)
    /// The accent's line strength (focus borders, hover outlines).
    static let accentLine = rgba(lightHex: 0x5B5BD6, lightAlpha: 0.35, darkHex: 0x8B8CF7, darkAlpha: 0.45)
    /// Alive: an online worker, a passing test, a finished child.
    static let green = hex(0x30A46C, 0x3DD68C)
    /// Failed: an error line, a failed subagent, the recording state.
    static let red = hex(0xE5484D, 0xFF6369)
    /// Attention: context pressure, degraded connections, the wake strip.
    static let amber = hex(0xD97706, 0xF5A524)
    /// The wake strip's amber wash.
    static let amberSoft = rgba(lightHex: 0xD97706, lightAlpha: 0.12, darkHex: 0xF5A524, darkAlpha: 0.12)

    // MARK: - Surfaces

    /// The window's canvas and the composer card.
    static let window = hex(0xFFFFFF, 0x1A1B20)
    /// The sidebar column's stone surface.
    static let sidebar = hex(0xF4F4F7, 0x1E1F26)
    /// The subagent inspector's panel surface.
    static let panel = hex(0xF7F7F9, 0x1D1E24)
    /// Floating chrome (popovers, menus): a touch brighter than the window
    /// in dark mode so they read as layers.
    static let chrome = hex(0xFFFFFF, 0x24252C)

    // MARK: - Ink scale

    static let ink = hex(0x1B1B1F, 0xECECF1)
    static let ink2 = hex(0x55565E, 0xA9ABB6)
    static let ink3 = hex(0x8B8D96, 0x767884)
    static let ink4 = hex(0xB6B8C0, 0x4D4F59)

    // MARK: - Lines, fills and washes

    /// A hairline separator.
    static let line = rgba(lightHex: 0x000000, lightAlpha: 0.08, darkHex: 0xFFFFFF, darkAlpha: 0.08)
    /// A fainter inner hairline (code-block headers).
    static let line2 = rgba(lightHex: 0x000000, lightAlpha: 0.05, darkHex: 0xFFFFFF, darkAlpha: 0.045)
    /// A row's hover wash.
    static let hover = rgba(lightHex: 0x000000, lightAlpha: 0.045, darkHex: 0xFFFFFF, darkAlpha: 0.05)
    /// The selected row's accent wash.
    static let selection = rgba(lightHex: 0x5B5BD6, lightAlpha: 0.14, darkHex: 0x8B8CF7, darkAlpha: 0.2)
    static let rowRunningTint = SidebarRowTintColor(
        light: "#30A46C", lightAlpha: 0.13, dark: "#3DD68C", darkAlpha: 0.13
    )
    static let rowAttentionTint = SidebarRowTintColor(
        light: "#D48F0B", lightAlpha: 0.16, dark: "#F5B13D", darkAlpha: 0.13
    )
    /// The pinned block's whisper-soft accent wash.
    static let pinWash = rgba(lightHex: 0x5B5BD6, lightAlpha: 0.055, darkHex: 0x8B8CF7, darkAlpha: 0.07)
    /// The user message bubble.
    static let bubble = hex(0xEDEDF2, 0x2A2B33)
    /// Code blocks and quiet cards.
    static let code = hex(0xF6F6F9, 0x141519)
    /// Chips: the segmented control's track, small pills, kbd-style badges.
    static let chip = hex(0xEFEFF3, 0x272830)
}

/// A hairline horizontal separator in the palette's line color.
struct QuietHairline: View {
    var body: some View {
        Rectangle()
            .fill(QuietInstrumentPalette.line)
            .frame(height: 1)
    }
}

/// A hairline vertical separator (the sidebar's and the inspector's edges).
struct QuietVerticalHairline: View {
    var body: some View {
        Rectangle()
            .fill(QuietInstrumentPalette.line)
            .frame(width: 1)
    }
}

/// A small pill label (issue #149): 11 pt text on the chip surface, with the
/// accent / green / red / amber tone washes the design uses for state.
struct QuietPill: View {
    enum Tone {
        case neutral
        case accent
        case green
        case red
        case amber
    }

    let text: String
    var tone: Tone = .neutral

    private var foreground: Color {
        switch tone {
        case .neutral: return QuietInstrumentPalette.ink2
        case .accent: return QuietInstrumentPalette.accent
        case .green: return QuietInstrumentPalette.green
        case .red: return QuietInstrumentPalette.red
        case .amber: return QuietInstrumentPalette.amber
        }
    }

    private var background: Color {
        switch tone {
        case .neutral: return QuietInstrumentPalette.chip
        case .accent: return QuietInstrumentPalette.accentSoft
        case .green: return QuietInstrumentPalette.green.opacity(0.15)
        case .red: return QuietInstrumentPalette.red.opacity(0.15)
        case .amber: return QuietInstrumentPalette.amber.opacity(0.12)
        }
    }

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 1)
            .background(Capsule().fill(background))
            .foregroundStyle(foreground)
    }
}

/// The design's compact icon button (issue #149): a 28×26 pt hit area with a
/// 6 pt corner radius, the ink-2 glyph, a hover wash, and an "on" state that
/// flips to the accent on the accent's soft wash.
struct QuietIconButton: View {
    let systemImage: String
    let action: () -> Void
    var isOn = false
    var help: String? = nil
    var size: CGFloat = 13

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: size, weight: .medium))
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(backgroundFill)
        )
        .foregroundStyle(isOn ? QuietInstrumentPalette.accent : QuietInstrumentPalette.ink2)
        .help(help ?? "")
        .onHover { isHovered = $0 }
    }

    private var backgroundFill: Color {
        if isOn { return QuietInstrumentPalette.accentSoft }
        if isHovered { return QuietInstrumentPalette.hover }
        return .clear
    }
}

/// The design's thin spinner (issue #149): an 11 pt circle with a quarter
/// arc in the accent over the faint ink-4 ring, rotating continuously —
/// the "working" signal inside rows and the wake strip.
struct QuietSpinner: View {
    var size: CGFloat = 11

    @State private var isSpinning = false

    var body: some View {
        Circle()
            .trim(from: 0, to: 0.25)
            .stroke(QuietInstrumentPalette.accent, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            .background(
                Circle().stroke(QuietInstrumentPalette.ink4, lineWidth: 1.5)
            )
            .frame(width: size, height: size)
            .rotationEffect(.degrees(isSpinning ? 360 : 0))
            .animation(
                .linear(duration: 0.8).repeatForever(autoreverses: false),
                value: isSpinning
            )
            .onAppear { isSpinning = true }
            .accessibilityLabel("Working")
    }
}

/// The in-window interface switcher (issue #149): the same `UserDefaults`
/// key as the View › Interface menu (`primeFleet.selectedSkinID`), rendered
/// as the design's quiet caption-styled menu on the header's trailing edge,
/// so switching between the shipped skins works from inside this skin.
struct QuietSkinPickerMenu: View {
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
                    .font(.system(size: 10))
                Text(selectedSkinID.displayName)
            }
            .font(.system(size: 11.5))
            .foregroundStyle(QuietInstrumentPalette.ink2)
            .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .fixedSize()
        .help("Switch interface skin")
    }
}
