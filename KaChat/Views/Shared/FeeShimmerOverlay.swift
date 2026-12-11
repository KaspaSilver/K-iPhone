import SwiftUI

/// Diagonal shimmer swept across a fee bubble while a fee estimate is loading - shared by the 1:1
/// and group compose bars so both fee bubbles look and animate identically.
///
/// Driven by a clock, not by `withAnimation(.repeatForever)` on a parent's state. A repeating
/// animation started from the chat screen's own state runs that whole screen's update inside the
/// repeating transaction, so the message list picked it up and slid up and down on a loop.
struct FeeShimmerOverlay: View {
    private static let sweepSeconds: TimeInterval = 1.2

    var body: some View {
        // 30 fps is plenty for a soft sweep; uncapped it ran at 120 Hz on ProMotion (audit
        // 2026-11-27).
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
            let elapsed = context.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: Self.sweepSeconds)
            let phase = CGFloat(elapsed / Self.sweepSeconds) * 2 - 1
            GeometryReader { geo in
                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [
                                // the text's colour, so it shows on white too (audit 2026-12-10-2 L14)
                                Color.primary.opacity(0.0),
                                Color.primary.opacity(0.12),
                                Color.primary.opacity(0.0)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .rotationEffect(.degrees(20))
                    .offset(x: phase * geo.size.width * 1.5)
            }
        }
    }
}
