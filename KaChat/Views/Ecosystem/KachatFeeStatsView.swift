import Combine
import SwiftUI

/// Usernames > the stats button (top left): what usernames have paid the network over the last
/// 24 hours (owner, 2026-12-02), the last 7 days, the last 30 days and all time (`KachatNamesRegistry.feeStats`), in KAS and the app's
/// currency. A name's price goes to Kaspa miners as the transaction fee; K takes nothing.
struct KachatFeeStatsView: View {
    @EnvironmentObject private var settingsViewModel: SettingsViewModel
    @ObservedObject private var priceService = KasPriceModel.shared
    @State private var stats: KachatNamesRegistry.FeeStats?
    @State private var failed = false
    @State private var loading = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if let stats {
                    allTimeCard(stats.total)
                    periodCard("Last 24 Hours", stats.last24h)
                    HStack(spacing: 12) {
                        periodCard("Last 7 Days", stats.last7d)
                        periodCard("Last 30 Days", stats.last30d)
                    }
                    Text("A username's price is paid to Kaspa miners as the network fee. K takes nothing.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .padding(.top, 4)
                } else if failed {
                    VStack(spacing: 12) {
                        Text("Couldn't load username fees.")
                            .foregroundStyle(.secondary)
                        Button("Try Again") { Task { await load() } }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding(.top, 80)
                } else {
                    ProgressView()
                        .padding(.top, 80)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 20)
        }
        .refreshable { await load() }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Username Fees")
        .navigationBarTitleDisplayMode(.inline)
        .task { if stats == nil { await load() } }
        // All Time counted from the genesis for an old chain copy (L25): shown once it's in
        .onReceive(KachatNamesRegistry.shared.$feeTotalsRevision.dropFirst()) { _ in
            Task { await load() }
        }
    }

    /// nil: the source can't tell (the chain copy's oldest events were trimmed), shown as "–".
    private func allTimeCard(_ sompi: UInt64?) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "chart.bar.xaxis")
                .font(.title2)
                .foregroundStyle(Color.accentColor)
            Text("All Time")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(verbatim: sompi.map(kasText) ?? "\u{2013}")
                .font(.system(size: 34, weight: .bold, design: .rounded))
                .minimumScaleFactor(0.5)
                .lineLimit(1)
            if let fiat = sompi.flatMap(fiatText) {
                Text(verbatim: fiat)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .padding(.horizontal, 16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private func periodCard(_ title: LocalizedStringKey, _ sompi: UInt64?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(verbatim: sompi.map(kasText) ?? "\u{2013}")
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .minimumScaleFactor(0.5)
                .lineLimit(1)
            Text(verbatim: sompi.flatMap(fiatText) ?? " ")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    /// Whole KAS, grouped ("37,222 KAS"); under 100 KAS, two decimals.
    private func kasText(_ sompi: UInt64) -> String {
        let kas = Double(sompi) / 100_000_000
        let number = Self.kasFormatter(digits: kas < 100 ? 2 : 0).string(from: NSNumber(value: kas)) ?? KaspaUnit.plain(sompi)
        return "\(number) \(KaspaUnit.symbol)"
    }

    /// One formatter per language and digit count, not one per call (audit 2026-12-10-2 L16).
    private static var kasFormatters: [String: NumberFormatter] = [:]

    private static func kasFormatter(digits: Int) -> NumberFormatter {
        let locale = AppLocalization.locale
        let key = "\(locale.identifier)|\(digits)"
        if let cached = kasFormatters[key] { return cached }
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.maximumFractionDigits = digits
        kasFormatters[key] = formatter
        return formatter
    }

    private func fiatText(_ sompi: UInt64) -> String? {
        let currency = settingsViewModel.settings.currency
        guard let price = priceService.price(in: currency), price > 0 else { return nil }
        return "\u{2248} " + formatFiatAmount(Double(sompi) / 100_000_000 * price, currency: currency)
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            stats = try await KachatNamesRegistry.shared.feeStats()
            failed = false
        } catch {
            if stats == nil { failed = true }
        }
    }
}
