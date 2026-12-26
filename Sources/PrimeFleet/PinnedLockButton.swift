import SwiftUI

/// The Pinned header's order control.
struct PinnedLockButton: View {
    let ink: Color
    let isLocked: Bool
    let action: () -> Void
    @State private var isHovered = false

    private var label: String {
        isLocked
            ? "Pinned order locked. Unlock to sort by last activity."
            : "Pinned order unlocked. Lock to keep the current order."
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: isLocked ? "lock" : "lock.open")
                .accessibilityHidden(true)
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(ink.opacity(isHovered ? 1 : 0.56))
                .frame(width: 14, height: 14)
                .background(ink.opacity(isHovered ? 0.10 : 0), in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}
