import SwiftUI

// `safeAreaBar` and `scrollEdgeEffectStyle` arrived in macOS 26. These use
// them there, and the nearest thing before.

extension View {
    /// A bar along the top or bottom that the content scrolls under.
    /// Before macOS 26 it's a plain safe area inset: the content still
    /// runs under it, without the edge treatment.
    @ViewBuilder
    public func benchSafeAreaBar(edge: VerticalEdge, spacing: CGFloat? = nil,
                                 @ViewBuilder content: () -> some View) -> some View {
        if #available(macOS 26, iOS 26, *) {
            safeAreaBar(edge: edge, spacing: spacing, content: content)
        } else {
            safeAreaInset(edge: edge, spacing: spacing, content: content)
        }
    }

    /// Fades scrolled content softly at these edges. Nothing before
    /// macOS 26, where there's no edge effect to soften.
    @ViewBuilder
    public func benchSoftScrollEdge(_ edges: Edge.Set) -> some View {
        if #available(macOS 26, iOS 26, *) {
            scrollEdgeEffectStyle(.soft, for: edges)
        } else {
            self
        }
    }
}
