import FleetCore
import SwiftUI

/// Keeps Rebirth and context together without duplicating a button or changing
/// its view identity as the inspector narrows the composer.
struct QuietRebirthStatusLayout: Layout {
    static let itemSpacing: CGFloat = 4
    static let rowSpacing: CGFloat = 3

    private func measure(_ subviews: Subviews, width: CGFloat?) -> (metadata: CGSize, group: CGSize, wraps: Bool) {
        let metadata = subviews[0].sizeThatFits(.unspecified)
        let group = subviews[1].sizeThatFits(.unspecified)
        if let width, metadata.width + Self.itemSpacing + group.width > width {
            let row = ProposedViewSize(width: width, height: nil)
            return (subviews[0].sizeThatFits(row), subviews[1].sizeThatFits(row), true)
        }
        return (metadata, group, false)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (metadata, group, wraps) = measure(subviews, width: proposal.width)
        return CGSize(
            width: proposal.width ?? (metadata.width + Self.itemSpacing + group.width),
            height: wraps ? metadata.height + Self.rowSpacing + group.height : max(metadata.height, group.height)
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (metadata, group, wraps) = measure(subviews, width: bounds.width)
        subviews[0].place(
            at: CGPoint(x: bounds.minX, y: wraps ? bounds.minY : bounds.midY - metadata.height / 2),
            anchor: .topLeading,
            proposal: ProposedViewSize(metadata)
        )
        subviews[1].place(
            at: CGPoint(
                x: wraps ? bounds.minX : bounds.minX + metadata.width + Self.itemSpacing,
                y: wraps ? bounds.minY + metadata.height + Self.rowSpacing : bounds.midY - group.height / 2
            ),
            anchor: .topLeading,
            proposal: ProposedViewSize(group)
        )
    }
}

struct QuietRebirthStatusGroup: View {
    let item: RebirthStatusItem
    let stats: ContextStats?
    let usageTip: String
    let onRebirth: () -> Void
    let onDismiss: (RebirthDismissal) -> Void

    var body: some View {
        HStack(spacing: QuietRebirthStatusLayout.itemSpacing) {
            switch item {
            case let .available(name):
                Button(action: onRebirth) {
                    Text("Rebirth")
                        .fixedSize()
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(QuietContextStatusReadout.tint(stats))
                .accessibilityLabel("Rebirth \(name)")
                .accessibilityHint("Opens a confirmation dialog")
            case .requesting:
                status("Requesting rebirth…")
            case let .requested(dismissal):
                status("Rebirth requested…")
                dismissButton(dismissal)
            case let .deliveryUnknown(dismissal):
                status("Delivery not confirmed; check this conversation.")
                dismissButton(dismissal)
            }
            if let stats {
                QuietContextStatusReadout(stats: stats, usageTip: usageTip)
                    .fixedSize()
            }
        }
    }

    private func dismissButton(_ dismissal: RebirthDismissal?) -> some View {
        Button("Dismiss") {
            if let dismissal { onDismiss(dismissal) }
        }
        .fixedSize()
        .disabled(dismissal == nil)
        .accessibilityLabel("Dismiss rebirth request")
    }

    private func status(_ message: String) -> some View {
        Text(message)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
    }
}

struct QuietContextStatusReadout: View {
    let stats: ContextStats
    let usageTip: String

    static func tint(_ stats: ContextStats?) -> Color {
        stats?.isWarning == true ? QuietInstrumentPalette.amber : QuietInstrumentPalette.ink3
    }

    var body: some View {
        Text(StatusLineFormat.contextText(stats))
            .monospacedDigit()
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(stats.isWarning ? QuietInstrumentPalette.amber.opacity(0.12) : Color.clear)
            )
            .foregroundStyle(Self.tint(stats))
            .statusLineHoverTooltip(usageTip)
    }
}
