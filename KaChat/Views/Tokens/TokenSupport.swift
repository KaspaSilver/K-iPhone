import SwiftUI

// Small shared pieces the kUSDT screens use, as KaPay has them (ported 2026-11-19).

/// A bare `kaspa:` / `kaspatest:` address in upper case ("KASPA:QR…", what a compact QR code
/// carries) in lower case: bech32 is case-insensitive, but only in one case, so mixed case stays
/// as typed and fails the check. Anything else (a name, a link with a query) is returned as is.
func lowercasedKaspaAddress(_ text: String) -> String {
    let lower = text.lowercased()
    guard lower.hasPrefix("kaspa:") || lower.hasPrefix("kaspatest:"), !text.contains("?"),
          let colon = text.firstIndex(of: ":") else { return text }
    let payload = text[text.index(after: colon)...]
    return payload == payload.uppercased() || payload == payload.lowercased() ? lower : text
}

extension SwipeUpLabels {
    /// A swipe-up that confirms a transaction other than a Kaspa send (Combine Coins).
    static func transaction(done: LocalizedStringKey) -> SwipeUpLabels {
        SwipeUpLabels(
            release: "Release to Confirm",
            working: "Sending",
            workingDetail: "Broadcasting to the Kaspa BlockDAG...",
            done: done,
            recipientWord: "for",
            failedFallback: "The transaction didn't go out."
        )
    }
}

// MARK: - Half sheets that follow the user's text size

extension View {
    /// A half sheet as tall as its content (`height` is only the first frame's guess), and at the
    /// accessibility sizes a full, scrolling sheet, so its rows are never cut off. `scrolls: false`
    /// measures without a scroll view around it: the content must size itself (never a Form or
    /// List, which have no height of their own) (audit 2026-12-10-6 L9: it was a fixed height).
    func fittedSheetDetents(_ height: CGFloat, scrolls: Bool = true) -> some View {
        modifier(FittedSheetDetents(height: height, scrolls: scrolls))
    }
}

private struct FittedSheetDetents: ViewModifier {
    let height: CGFloat
    let scrolls: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    /// `scrolls: false`'s measured height, 0 until the first layout (L9).
    @State private var measured: CGFloat = 0

    /// Roughly how much taller the rows get above the default size.
    private var scale: CGFloat {
        switch typeSize {
        case .xLarge: return 1.1
        case .xxLarge: return 1.2
        case .xxxLarge: return 1.3
        default: return 1
        }
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if typeSize.isAccessibilitySize, scrolls {
            ScrollView { content }
                .presentationDetents([.large])
        } else if typeSize.isAccessibilitySize {
            content
                .presentationDetents([.large])
        } else if scrolls {
            // Measured, so a row's explanation that wraps to a second line is never cut off
            // (owner, 2026-11-28); the estimate is only the first frame.
            content
                .fittedSheetDetent(estimate: height * scale)
        } else {
            // measured in place, no scroll view: its own ideal height (L9)
            content
                .fixedSize(horizontal: false, vertical: true)
                .background(GeometryReader { proxy in
                    Color.clear.preference(key: MeasuredSheetHeightKey.self, value: proxy.size.height)
                })
                .frame(maxHeight: .infinity, alignment: .top)
                .onPreferenceChange(MeasuredSheetHeightKey.self) { value in
                    if value > 0, abs(value - measured) > 0.5 { measured = value }
                }
                .presentationDetents([.height(measured > 0 ? measured : height * scale)])
        }
    }
}

/// The height `FittedSheetDetents(scrolls: false)` measured its content at.
private struct MeasuredSheetHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
