import FleetCore
import SwiftUI

extension View {
    func statusLineHoverTooltip(_ text: String) -> some View {
        modifier(StatusLineHoverTooltip(text: text))
    }

    func statusLineHoverTooltipHost() -> some View {
        modifier(StatusLineHoverTooltipHost())
    }
}

private struct HoverTooltipRequest {
    let text: String
    let anchor: Anchor<CGRect>
}

private struct HoverTooltipPreference: PreferenceKey {
    static let defaultValue: HoverTooltipRequest? = nil

    static func reduce(value: inout HoverTooltipRequest?, nextValue: () -> HoverTooltipRequest?) {
        value = value ?? nextValue()
    }
}

private struct StatusLineHoverTooltip: ViewModifier {
    let text: String
    @State private var state = HoverTooltipState()

    func body(content: Content) -> some View {
        let generation = state.pendingGeneration
        content
            .contentShape(Rectangle())
            .onHover { state.hoverChanged(isHovering: $0) }
            .task(id: generation) {
                guard let generation else { return }
                do {
                    try await Task.sleep(for: HoverTooltipTiming.showDelay)
                } catch {
                    return
                }
                state.delayElapsed(generation: generation)
            }
            .accessibilityHint(text)
            .anchorPreference(key: HoverTooltipPreference.self, value: .bounds) { anchor in
                state.isVisible && !text.isEmpty ? HoverTooltipRequest(text: text, anchor: anchor) : nil
            }
    }
}

private struct StatusLineHoverTooltipHost: ViewModifier {
    @Environment(\.fleetSkin) private var skin
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.overlayPreferenceValue(HoverTooltipPreference.self) { request in
            GeometryReader { geometry in
                if let request {
                    HoverTooltipLayout(item: geometry[request.anchor]) {
                        bubble(request.text)
                    }
                    .transition(.asymmetric(
                        insertion: reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 2)),
                        removal: .opacity
                    ))
                }
            }
            .animation(request == nil ? .easeIn(duration: 0.08) : .easeOut(duration: 0.12),
                       value: request != nil)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func bubble(_ text: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return Text(text)
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundStyle(skin.composerTextColor)
            .lineLimit(1)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(skin.composerBackground, in: shape)
            .overlay(shape.strokeBorder(skin.hairlineColor, lineWidth: 1))
            .shadow(color: .black.opacity(0.18), radius: 6, x: 0, y: 2)
    }
}

/// Measures and places the bubble in one layout pass, without resizing the line.
private struct HoverTooltipLayout: Layout {
    let item: CGRect

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let bubble = subviews.first else { return }
        let size = bubble.sizeThatFits(ProposedViewSize(width: min(320, bounds.width), height: nil))
        let edge = HoverTooltipAlignment.resolve(itemMidX: item.midX, containerWidth: bounds.width)
        let idealX = edge == .trailing ? item.maxX - size.width : item.minX
        let x = max(0, min(idealX, bounds.width - size.width))
        bubble.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + item.minY - 6),
                     anchor: .bottomLeading, proposal: ProposedViewSize(size))
    }
}
