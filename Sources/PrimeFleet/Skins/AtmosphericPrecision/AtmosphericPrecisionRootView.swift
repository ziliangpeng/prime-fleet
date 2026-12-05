import SwiftUI

/// Atmospheric Precision's dedicated root view (issue #144): the seam for the full
/// bespoke studio layout. This file — and only this file — is Atmospheric Precision's
/// view tree to own; the follow-up mockup implementation replaces this body
/// with the full design (sidebar, header, transcript, activity blocks,
/// composer) while reading the shared window state, focus bindings and
/// helpers from `context`. Until then it delegates to the Classic
/// split-view shell, so routing through it today changes nothing visually.
struct AtmosphericPrecisionRootView: View {
    let context: SkinRootContext

    var body: some View {
        ClassicRootView(context: context)
    }
}
