// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import SwiftUI

extension View {
    /// Dims the view, with a band of full brightness sweeping across it every couple of seconds, as chat kit draws a
    /// running step. With Reduce Motion it stays dimmed.
    func glimmering(_ isActive: Bool) -> some View { modifier(Glimmer(isActive: isActive)) }
}

private struct Glimmer: ViewModifier {
    let isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let cycle = 2.2
    private static let sweep = 1.1
    private static let dim = 0.4
    /// Half the band's width, as a part of the view's.
    private static let reach = 0.15

    func body(content: Content) -> some View {
        content.mask {
            if !isActive {
                Rectangle()
            } else if reduceMotion {
                Rectangle().opacity(Self.dim)
            } else {
                // Smooth enough, at half the work.
                TimelineView(.animation(minimumInterval: 1 / 30)) { timeline in
                    let time = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.cycle)
                    let progress = UnitCurve.easeInOut.value(at: min(time / Self.sweep, 1))
                    let center = -Self.reach + progress * (1 + 2 * Self.reach)
                    LinearGradient(
                        colors: [.white.opacity(Self.dim), .white, .white.opacity(Self.dim)],
                        startPoint: UnitPoint(x: center - Self.reach, y: 0.5), endPoint: UnitPoint(x: center + Self.reach, y: 0.5)
                    )
                }
            }
        }
    }
}
#endif
