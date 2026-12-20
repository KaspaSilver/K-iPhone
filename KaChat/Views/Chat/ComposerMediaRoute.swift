import AVFoundation
import SwiftUI
import PhotosUI
import UIKit
import UniformTypeIdentifiers

enum ComposerMediaLimits {
    /// The longest voice note K plays: a Nextcloud one someone else sends (K Android, K Desktop), up to 5 minutes.
    /// K itself sends voice notes on chain only since 5.6: 2:50 in 1:1 and 1:50 in groups (`VoiceNotePolicy`).
    static let nextcloudVoiceSeconds: TimeInterval = 300
}

/// Send-time quality for an on-chain photo, 1:1 and groups: High (up to 1 KAS), Medium (up to
/// 0.5 KAS), Low (up to 0.1 KAS) - `PhotoTier`, MESSAGING.md "Photos: quality tiers and
/// multi-part photos". Each row shows its budget until the photo has been compressed for it,
/// then the fee that photo will cost.
struct PhotoQualitySheet: View {
    /// "Photo Quality", or "GIF Quality" for an animated GIF (`GIFPrep`).
    var title: LocalizedStringKey = "Photo Quality"
    /// The fee of each tier's compressed photo, once known.
    let fees: [PhotoTier: UInt64]
    let onChoose: (PhotoTier) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Text(title)
                .font(.headline)
                .padding(.top, 20)
                .padding(.bottom, 4)

            ForEach(PhotoTier.allCases) { tier in
                ActionSheetRow(title: tier.title, subtitle: subtitle(for: tier), systemImage: icon(for: tier)) {
                    onChoose(tier)
                }
            }

            Button("Cancel", action: onCancel)
                .font(.subheadline.weight(.semibold))
                .padding(.top, 4)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, alignment: .top)
    }

    /// The same choices in the app's panel (owner, 2026-12-05: it was a half sheet), Cancel last.
    static func choices(fees: [PhotoTier: UInt64], choose: @escaping (PhotoTier) -> Void) -> [FloatingActionMenu.Item] {
        let sheet = PhotoQualitySheet(fees: fees, onChoose: choose, onCancel: {})
        return PhotoTier.allCases.map { tier in
            FloatingActionMenu.Item(title: tier.title, hint: sheet.subtitle(for: tier), icon: sheet.icon(for: tier), showsHint: true) { choose(tier) }
        } + [FloatingActionMenu.Item(title: "Cancel", icon: "xmark", startsGroup: true)]
    }

    private func icon(for tier: PhotoTier) -> String {
        switch tier {
        case .high: return "photo.fill"
        case .medium: return "photo"
        case .low: return SystemSymbol.name("photo.badge.arrow.down", else: "photo.on.rectangle")
        }
    }

    /// "(~1 KAS)": the tier's budget until this photo's own fee is worked out, then that fee,
    /// rounded the same way. Language-neutral, so not a localized string.
    private func subtitle(for tier: PhotoTier) -> String {
        let sompi = fees[tier] ?? tier.budgetSompi
        return KaspaUnit.label("(~\(Self.amount(sompi)) KAS)")
    }

    /// Two decimals (0.9912 -> 0.99, 0.4975 -> 0.5, 0.0977 -> 0.1); below 0.01, two significant
    /// digits, so a tiny fee never reads as 0.
    private static func amount(_ sompi: UInt64) -> String {
        let kas = Double(sompi) / 100_000_000
        let formatter = NumberFormatter()
        formatter.locale = AppLocalization.locale
        formatter.numberStyle = .decimal
        if kas > 0, kas < 0.01 {
            formatter.usesSignificantDigits = true
            formatter.maximumSignificantDigits = 2
        } else {
            formatter.minimumFractionDigits = 0
            formatter.maximumFractionDigits = 2
        }
        return formatter.string(from: NSNumber(value: kas)) ?? "\(kas)"
    }
}

/// "GIF" on a pending GIF's composer thumbnail.
struct GIFBadge: View {
    var body: some View {
        Text(verbatim: "GIF")
            .font(.system(size: 10, weight: .heavy, design: .rounded))
            .foregroundColor(.white)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}
