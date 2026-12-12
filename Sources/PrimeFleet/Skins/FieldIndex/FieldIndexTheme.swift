import SwiftUI

/// The Field Index design study's own palette (issue #147): the exact
/// light/dark hex pairs the study's CSS carries for elements that have no
/// slot in the shared `FleetSkin` token set or `FieldIndexPalette` (which
/// live in `FieldIndexSkin.swift` and stay untouched). Every color is a
/// dynamic `NSColor` provider through `FleetSkin.hexColor` — no asset
/// catalog, per issue #147's zero-`.xcassets` rule.
enum FieldIndexInk {
    /// The ledger's primary text (`--ink`): near-black pine on paper, pale
    /// sage on the dark pine ground.
    static let ink = FleetSkin.hexColor(light: "#202920", dark: "#E4ECE3")
    /// The quietest label tone (`--hint`): section counts, dividers, legend.
    static let hint = FleetSkin.hexColor(light: "#65725F", dark: "#97A491")
    /// The segmented control's sunk track (`#DCE1D5` / `#121913`).
    static let segmentTrack = FleetSkin.hexColor(light: "#DCE1D5", dark: "#121913")
    /// The sidebar live dot (`#529254` / `#92C780`).
    static let live = FleetSkin.hexColor(light: "#529254", dark: "#92C780")
    static let rowRunningTint = SidebarRowTintColor(
        light: "#2E8B62", lightAlpha: 0.17, dark: "#6CC79A", darkAlpha: 0.17
    )
    static let rowAttentionTint = SidebarRowTintColor(
        light: "#C28A1E", lightAlpha: 0.20, dark: "#E4B568", darkAlpha: 0.17
    )
    /// The subagent tree panel's blended ground: the study mixes the sage
    /// sidebar 55% into the paper canvas (`color-mix(in srgb, var(--side)
    /// 55%, var(--paper))`), precomputed here as the resulting hex pair.
    static let treePanel = FleetSkin.hexColor(light: "#F2F5EE", dark: "#1A221D")
    /// The assistant code block's fixed archival ground (`#232D24` in both
    /// appearances — the study's `pre` is always the dark ledger plate).
    static let codeGround = FleetSkin.hexColor(light: "#232D24", dark: "#232D24")
    /// Code text on the archival plate (`#DDE8D2`, both appearances).
    static let codeText = FleetSkin.hexColor(light: "#DDE8D2", dark: "#DDE8D2")

    /// The window chrome's decorative traffic dots (fixed, not adaptive):
    /// the study paints them `#F57369`, `#EFBC50`, `#66C55B` with a 12%
    /// black ring in both modes.
    static let trafficLights: [Color] = [
        FleetSkin.hexColor(light: "#F57369", dark: "#F57369"),
        FleetSkin.hexColor(light: "#EFBC50", dark: "#EFBC50"),
        FleetSkin.hexColor(light: "#66C55B", dark: "#66C55B"),
    ]
}

/// The study's structural geometry (issue #147): the chrome bar height, the
/// transcript's minute gutter, the sidebar's responsive clamp and the small
/// radii, exactly as the study's CSS declares them (px read as pt).
enum FieldIndexMetrics {
    /// The sidebar / tree chrome strips' height (`height: 45px`).
    static let chromeHeight: CGFloat = 45
    /// The transcript event grid's minute column (`grid-template-columns:
    /// 61px …`), right-aligned mono minute marks.
    static let minuteGutter: CGFloat = 61
    /// The event grid's gap between the minute mark and the content.
    static let eventGap: CGFloat = 8
    /// The vertical rhythm between events (`margin: 9px 0`).
    static let eventSpacing: CGFloat = 18
    /// The log's padding: `padding: 10px 20px 18px 12px`.
    static let logInset = EdgeInsets(top: 10, leading: 12, bottom: 18, trailing: 20)
    /// A sidebar row's height (`height: 33px`).
    static let rowHeight: CGFloat = 33
    /// The sidebar width clamp: `clamp(180px, 17vw, 224px)`.
    static func sidebarWidth(forWindowWidth width: CGFloat) -> CGFloat {
        min(224, max(180, width * 0.17))
    }
    /// The bookplate banner's minimum height (`min-height: 96px`).
    static let bannerMinHeight: CGFloat = 96
    /// The banner's decorative trace drawing takes 35% of the banner width.
    static let traceWidthFraction: CGFloat = 0.35
}

/// The study's small stroke icon set (16 pt, 1.6 pt stroke, round joins):
/// the exact SVG path data the study ships, drawn as SwiftUI shapes so the
/// icons keep the design's hand rather than nearest SF Symbols.
enum FieldIndexIcon {
    case shape
    case pin
    case panel
    case mic
    case archive
    case tree

    /// The icon's path data on the study's 24×24 grid.
    var d: String {
        switch self {
        case .shape:
            return "M3 16h5l5-8h8 M3 20h7l5-8h6 M3 12h3l5-8h10"
        case .pin:
            return "m7 4 10 0-2 3v4l3 3H6l3-3V7z M12 14v7"
        case .panel:
            return "M3 4h18v16H3z M15 4v16"
        case .mic:
            return "M9 5a3 3 0 0 1 6 0v7a3 3 0 0 1-6 0z M5 11v1a7 7 0 0 0 14 0v-1 M12 19v3 M8 22h8"
        case .archive:
            return "M3 4h18v4H3z M5 8v12h14V8 M10 12h4"
        case .tree:
            return "M6 3v15h11 M6 8h11 M16 6h4v4h-4z M16 16h4v4h-4z"
        }
    }
}

/// One stroke icon (issue #147): the study's SVG paths — `M`/`m`, `L`/`l`,
/// `H`/`h`, `V`/`v`, `Q`/`q`, `Z` — parsed onto a 24×24 grid and scaled into
/// the frame, stroked at 1.6 pt with round caps and joins like the study's
/// `.svg.ico` (stroke: currentColor).
struct FieldIndexIconShape: Shape {
    let icon: FieldIndexIcon

    func path(in rect: CGRect) -> Path {
        FieldIndexPathParser.path(from: icon.d)
            .applying(
                CGAffineTransform(
                    scaleX: rect.width / 24,
                    y: rect.height / 24
                )
            )
    }
}

/// Minimal SVG path-data parser for the icon set's commands (`M m L l H h
/// V v Q q Z z` on a 24×24 grid, absolute or relative, with SVG's implicit
/// command repeats — extra `M` pairs continue as lines). The icons are a
/// dozen commands each, so parsing per draw is cheaper than a cache.
enum FieldIndexPathParser {
    static func path(from d: String) -> Path {
        var path = Path()
        var current = CGPoint.zero
        var subpathStart = CGPoint.zero
        var tokens: [String] = []
        var number = ""

        func flushNumber() {
            if !number.isEmpty {
                tokens.append(number)
                number = ""
            }
        }

        for character in d {
            switch character {
            case " ", "\t", "\n", "\r", ",":
                flushNumber()
            case "M", "m", "L", "l", "H", "h", "V", "v", "Q", "q", "Z", "z":
                flushNumber()
                tokens.append(String(character))
            case "-", "+":
                // A sign always begins a new number.
                flushNumber()
                number.append(character)
            case ".", "0"..."9":
                number.append(character)
            default:
                break
            }
        }
        flushNumber()

        var index = 0
        func nextDouble() -> CGFloat? {
            guard index < tokens.count, let value = Double(tokens[index]) else { return nil }
            index += 1
            return CGFloat(value)
        }
        func nextPoint() -> CGPoint? {
            guard let x = nextDouble(), let y = nextDouble() else { return nil }
            return CGPoint(x: x, y: y)
        }

        var command: Character = " "
        while index < tokens.count {
            let token = tokens[index]
            if let first = token.first, first.isLetter {
                command = first
                index += 1
                continue
            }
            switch command {
            case "M", "m":
                guard var point = nextPoint() else { return path }
                if command == "m" { point.x += current.x; point.y += current.y }
                path.move(to: point)
                current = point
                subpathStart = point
                // SVG: further coordinate pairs after a moveto are linetos.
                command = command == "M" ? "L" : "l"
            case "L", "l":
                guard var point = nextPoint() else { return path }
                if command == "l" { point.x += current.x; point.y += current.y }
                path.addLine(to: point)
                current = point
            case "H", "h":
                guard let x = nextDouble() else { return path }
                let point = CGPoint(x: command == "h" ? current.x + x : x, y: current.y)
                path.addLine(to: point)
                current = point
            case "V", "v":
                guard let y = nextDouble() else { return path }
                let point = CGPoint(x: current.x, y: command == "v" ? current.y + y : y)
                path.addLine(to: point)
                current = point
            case "Q", "q":
                guard var control = nextPoint(), var end = nextPoint() else { return path }
                if command == "q" {
                    control.x += current.x
                    control.y += current.y
                    end.x += current.x
                    end.y += current.y
                }
                path.addQuadCurve(to: end, control: control)
                current = end
            case "Z", "z":
                path.closeSubpath()
                current = subpathStart
            default:
                index += 1
            }
        }
        return path
    }
}

/// One of the study's stroke icons at its standard 16 pt size.
struct FieldIndexIconView: View {
    let icon: FieldIndexIcon
    var size: CGFloat = 16
    var color: Color?

    var body: some View {
        FieldIndexIconShape(icon: icon)
            .stroke(
                color ?? FieldIndexInk.ink,
                style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)
            )
            .frame(width: size, height: size)
    }
}

/// The study's dotted working spinner (`border: 1.5px dotted var(--acid)`,
/// one 2 s turn): a 10 pt acid circle whose dots rotate.
struct FieldIndexSpin: View {
    @Environment(\.fleetSkin) private var skin

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { context in
            Circle()
                .stroke(
                    skin.accent,
                    style: StrokeStyle(lineWidth: 1.5, dash: [1.6, 2.4])
                )
                .frame(width: 10, height: 10)
                .rotationEffect(
                    .degrees(context.date.timeIntervalSinceReferenceDate * 180)
                )
        }
        .accessibilityLabel("Working")
    }
}

/// The bookplate banner's decorative routing diagram (issue #147): the
/// study's `.trace` SVG — a dotted hash field, four curved routing paths,
/// three node dots — drawn in a 225×100 user space, cover-scaled and
/// right-center aligned like the study's `preserveAspectRatio="xMaxYMid
/// slice"` placement. Purely decorative; the study's brief calls it a
/// routing drawing, not telemetry.
struct FieldIndexTraceView: View {
    /// The hash field's dot color with the study's 0.45 opacity.
    private static let hash = Color(
        nsColor: FleetSkin.nsColor(hex: "#B4C397") ?? .black
    ).opacity(0.45)
    /// The routing strokes' color (the study's `currentColor` on the trace).
    private static let stroke = Color(
        nsColor: FleetSkin.nsColor(hex: "#C0DB8B") ?? .black
    )
    /// The node dots' fill: the banner's own ground, so the nodes punch
    /// holes in the strokes.
    private static let node = Color(
        nsColor: FleetSkin.nsColor(hex: "#263329") ?? .black
    )

    var body: some View {
        Canvas { context, size in
            // Cover scale ("slice"): fill the area, anchored right-center.
            let scale = max(size.width / 225, size.height / 100)
            let offsetX = size.width - 225 * scale
            let offsetY = (size.height - 100 * scale) / 2
            var transform = CGAffineTransform(translationX: offsetX, y: offsetY)
            transform = transform.scaledBy(x: scale, y: scale)

            // The hash field: one r=0.65 dot per 8×8 tile.
            var hashPath = Path()
            var x = 0.0
            while x < 225 {
                var y = 0.0
                while y < 100 {
                    hashPath.addEllipse(
                        in: CGRect(x: x + 1 - 0.65, y: y + 1 - 0.65, width: 1.3, height: 1.3)
                    )
                    y += 8
                }
                x += 8
            }
            context.stroke(hashPath.applying(transform), with: .color(Self.hash), lineWidth: 1.3)

            // The four routing paths, exactly the study's path data.
            for d in Self.routePaths {
                let route = FieldIndexPathParser.path(from: d)
                context.stroke(
                    route.applying(transform),
                    with: .color(Self.stroke),
                    style: StrokeStyle(lineWidth: 1.15, lineCap: .round)
                )
            }

            // The three node dots: banner-ground fill, routing stroke.
            for center in [(174.0, 30.0), (147.0, 40.0), (121.0, 50.0)] {
                let rect = CGRect(
                    x: center.0 - 3.5,
                    y: center.1 - 3.5,
                    width: 7,
                    height: 7
                )
                context.fill(
                    Path(ellipseIn: rect).applying(transform),
                    with: .color(Self.node)
                )
                context.stroke(
                    Path(ellipseIn: rect).applying(transform),
                    with: .color(Self.stroke),
                    lineWidth: 1.15
                )
            }
        }
        .accessibilityHidden(true)
    }

    /// The study's four routing paths (absolute commands, 225×100 grid).
    private static let routePaths: [String] = [
        "M-12 68h44q9 0 15-7l23-25q5-6 14-6h124",
        "M-12 73h50q9 0 15-7l18-20q5-6 14-6h123",
        "M-12 78h55q9 0 15-7l13-15q5-6 14-6h123",
        "M-12 83h59q9 0 15-7l9-9q5-6 14-6h80q9 0 15 6l28 28",
    ]
}

/// The study's monospaced uppercase eyebrow (`letter-spacing: .12em`,
/// 600 weight): section heads, the banner's running head, tree headers.
struct FieldIndexEyebrow: View {
    let text: String
    var color: Color?
    var size: CGFloat = 9.5

    var body: some View {
        Text(text.uppercased())
            .font(.system(size: size, weight: .semibold, design: .monospaced))
            .tracking(1.2)
            .foregroundStyle(color ?? FieldIndexPalette.mutedSage)
            .lineLimit(1)
    }
}

/// The Field Index banner's in-window interface switcher (issue #147): the
/// study has no picker of its own, so this follows the shared header slot's
/// Field Index treatment (issue #141) — a palette icon and the active skin's
/// name on a translucent white capsule that stays crisp on the dark
/// bookplate — writing the same `UserDefaults` key as the View › Interface
/// menu, so the two never disagree.
struct FieldIndexSkinPicker: View {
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
                Text(selectedSkinID.displayName)
            }
            .font(.caption)
            .foregroundStyle(FieldIndexPalette.headerTitle)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.white.opacity(0.08)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Switch interface skin")
    }
}
