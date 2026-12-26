import SwiftUI

/// Shared accessibility semantics for the sidebar icon and quick-search result controls.
struct SidebarActionAccessibility: ViewModifier {
    let label: String
    var isSelected = false
    let activate: () -> Void

    var traits: AccessibilityTraits {
        isSelected ? [.isButton, .isSelected] : .isButton
    }

    func body(content: Content) -> some View {
        content
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: label))
            .accessibilityAddTraits(traits)
            .accessibilityAction(.default, activate)
    }
}
