import SwiftUI

extension EnvironmentValues {
    /// Height of the bar across the foot of the window.
    @Entry var statusBarHeight: CGFloat = 0
}

extension View {
    /// Ends a split view column where the status bar begins.
    ///
    /// The bar is a bottom inset on the split view, and the split view does
    /// not hand that inset to its columns: each ran on beneath the bar, which
    /// covered the canvas controls and the last button of each sidebar.
    func aboveStatusBar() -> some View {
        modifier(StatusBarClearance())
    }
}

private struct StatusBarClearance: ViewModifier {
    @Environment(\.statusBarHeight) private var height

    func body(content: Content) -> some View {
        content.padding(.bottom, height)
    }
}
