import SwiftUI

/// The one-time sort control shared by all sidebar skins.
struct PinnedSortButton: View {
    let ink: Color
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(ink.opacity(isHovered ? 1 : 0.56))
                .frame(width: 14, height: 14)
                .background(ink.opacity(isHovered ? 0.10 : 0), in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Sort pinned by last activity")
        .accessibilityLabel("Sort pinned by last activity")
    }
}
