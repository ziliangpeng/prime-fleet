import FleetCore
import SwiftUI

struct BotLabelPillsView: View {
    enum SelectionStyle: Equatable {
        case normal
        case wash
        case monochrome
    }

    @Environment(\.colorScheme) private var colorScheme
    let labels: [BotLabel]
    let cornerRadius: CGFloat
    var borderless = false
    var selectionStyle: SelectionStyle = .normal

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if labels.count >= 3 {
                pills(count: 3)
            }
            if labels.count >= 2 {
                pills(count: 2)
            }
            pills(count: 1)
            // A bare EmptyView is omitted from SwiftUI's child list.
            ZStack { EmptyView() }.frame(width: 0, height: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: labelSummary(labels)))
        .help(labelSummary(labels))
        .transaction(value: selectionStyle) { $0.animation = nil }
        .layoutPriority(1)
    }

    private func pills(count: Int) -> some View {
        HStack(spacing: 3) {
            ForEach(labels.prefix(count)) { label in
                pill(label)
            }
        }
        .padding(.leading, 6)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func pill(_ label: BotLabel) -> some View {
        let dark = colorScheme == .dark
        let palette = Self.palette(for: label.color)
        let monochrome = selectionStyle == .monochrome
        let opacity = borderless ? (dark ? 0.26 : 0.18) : (dark ? 0.22 : 0.14)
        let fill = monochrome
            ? Color.black.opacity(0.18)
            : palette.base.opacity(opacity + (selectionStyle == .wash ? 0.06 : 0))
        let border = monochrome ? Color.white.opacity(0.35) : palette.base.opacity(dark ? 0.36 : 0.28)
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        return Text(verbatim: label.displayName)
            .font(.system(size: 10, weight: dark ? .semibold : .medium))
            .tracking(0.1)
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(monochrome ? Color.white : dark ? palette.dark : palette.light)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(fill, in: shape)
            .overlay {
                if !borderless {
                    shape.strokeBorder(border, lineWidth: 0.5)
                }
            }
    }

    private static func palette(for color: BotLabelColor) -> (base: Color, light: Color, dark: Color) {
        let tokens: (UInt32, UInt32, UInt32) = switch color {
        case .blue: (0x2F6FDE, 0x1E4FA8, 0x9CC2FF)
        case .amber: (0xC9861A, 0x7A4E00, 0xF2C46B)
        case .green: (0x2E9E5B, 0x1C6B3C, 0x86D9A6)
        case .purple: (0x7E57D6, 0x5335A6, 0xC3ADFA)
        case .gray: (0x7A7F87, 0x4A4F57, 0xC2C6CD)
        case .red: (0xD6453D, 0xA12A24, 0xFF9E97)
        }
        return (colorFromRGB(tokens.0), colorFromRGB(tokens.1), colorFromRGB(tokens.2))
    }

    private static func colorFromRGB(_ rgb: UInt32) -> Color {
        Color(
            .sRGB,
            red: Double((rgb >> 16) & 0xFF) / 255,
            green: Double((rgb >> 8) & 0xFF) / 255,
            blue: Double(rgb & 0xFF) / 255
        )
    }
}

extension View {
    /// Preserve access to every label even when the row has no room for a pill.
    func sidebarBotLabels(
        for entry: SidebarEntry,
        cornerRadius: CGFloat,
        borderless: Bool = false,
        selectionStyle: BotLabelPillsView.SelectionStyle = .normal
    ) -> some View {
        HStack(spacing: 0) {
            self
                .frame(minWidth: entry.labels.isEmpty ? 0 : 36)
                .layoutPriority(2)
            if !entry.labels.isEmpty {
                BotLabelPillsView(
                    labels: entry.labels,
                    cornerRadius: cornerRadius,
                    borderless: borderless,
                    selectionStyle: selectionStyle
                )
            }
        }
        .modifier(BotLabelSummary(entry: entry))
        .layoutPriority(2)
    }
}

private struct BotLabelSummary: ViewModifier {
    let entry: SidebarEntry

    func body(content: Content) -> some View {
        if entry.labels.isEmpty {
            content
        } else {
            let summary = labelSummary(entry.labels)
            content
                .help(sidebarBotLabelHelp(for: entry))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: "\(entry.displayName), \(summary)"))
        }
    }
}

func sidebarBotLabelHelp(for entry: SidebarEntry) -> String {
    entry.labels.isEmpty ? entry.displayName : "\(entry.displayName)\n\(labelSummary(entry.labels))"
}

private func labelSummary(_ labels: [BotLabel]) -> String {
    let details = labels.map { label in
        if let description = label.description, !description.isEmpty {
            return "\(label.displayName): \(description)"
        }
        return label.displayName
    }
    return "Labels: \(details.joined(separator: "; "))"
}
