import SwiftUI

/// The floating controls at the bottom of the library and the viewer:
/// Liquid Glass on iOS 26, plain material before it.
struct GlassGroup<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: 12) { content }
        } else {
            content
        }
    }
}

extension View {
    // The whole glass shape takes the tap: a plain-style button otherwise
    // answers only where its label draws something, so the ring around the
    // icon (most of the button) did nothing.
    @ViewBuilder func glassCircle() -> some View {
        if #available(iOS 26, *) {
            contentShape(.circle).buttonStyle(.plain).glassEffect(.regular.interactive(), in: .circle)
        } else {
            contentShape(.circle).buttonStyle(.plain).background(.ultraThinMaterial, in: .circle)
        }
    }

    @ViewBuilder func glassCapsule(tint: Color = .accentColor) -> some View {
        if #available(iOS 26, *) {
            contentShape(.capsule).buttonStyle(.plain).glassEffect(.regular.tint(tint.opacity(0.35)).interactive(), in: .capsule)
        } else {
            contentShape(.capsule).buttonStyle(.plain).background(.ultraThinMaterial, in: .capsule)
        }
    }

    /// Glass behind something that isn't a button, like the level meter.
    @ViewBuilder func glassPanel() -> some View {
        if #available(iOS 26, *) {
            glassEffect(.regular, in: .capsule)
        } else {
            background(.ultraThinMaterial, in: .capsule)
        }
    }
}
