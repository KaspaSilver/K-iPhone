import Foundation
import StoreKit

/// Which exchange features K offers, by the App Store country of the Apple ID (owner, 2026-12-15; App Review
/// 3.1.5(iii) for 5.5.1: exchange services only where the provider can legally operate). Read with StoreKit's
/// `Storefront`, which needs no purchase or permission; remembered, so screens draw at once.
///
/// - ChangeNOW (Other Cryptos, Buy Kaspa with Crypto's coins): not in the US, UK, India or Russia (its terms,
///   section 11, 2026-09-18), nor Belarus.
/// - Debit card buy (Stripe's onramp, through Trestly's page): US and EU only (Stripe's onramp availability).
/// - The kUSDT pool (Swap's kUSDT, Trestly's site): not in the UK, Russia or Belarus (Trestly's terms, section 5).
///
/// The UK has none (FCA crypto promotion rules). No answer (no Apple ID) offers nothing. Hidden, never greyed out.
///
/// **Since App Review's second 3.1.5(iii) round (owner, 2026-12-17) K offers no exchange of its own**: ChangeNOW is off
/// everywhere, and so are the native kUSDT pool swap and the debit card buy (`nativeExchanges`). What's left is Trestly's
/// own website, a Kaspa Hub section, with one address connected (`trestlySite`, where Trestly's terms let it operate).
/// An order already under way can still be followed (`DebitCardBuy.isOffered`); history always shows.
/// Debug builds launched with `KACHAT_STOREFRONT=GBR` (any ISO alpha-3 code) act as that country.
@MainActor
final class ExchangeAvailability: ObservableObject {
    static let shared = ExchangeAvailability()

    enum Feature {
        case changeNow
        case cardBuy
        /// The native kUSDT ⇄ KAS swap and the screens that open Trestly from inside K's own flows.
        case kusdtPool
        /// Trestly's website in Kaspa Hub.
        case trestlySite
    }

    /// ChangeNOW, the native kUSDT swap and card buying (owner, 2026-12-17): off for every country.
    static let nativeExchanges = false

    /// ISO 3166-1 alpha-3, as StoreKit gives it ("USA", "GBR").
    @Published private(set) var country: String?

    private static let savedKey = "kachat_storefront_country_v1"
    private var started = false

    private static let changeNowBlocked: Set<String> = ["USA", "GBR", "IND", "RUS", "BLR"]
    private static let kusdtPoolBlocked: Set<String> = ["GBR", "RUS", "BLR"]
    private static let cardBuyAllowed: Set<String> = [
        "USA",
        // the EU's 27
        "AUT", "BEL", "BGR", "HRV", "CYP", "CZE", "DNK", "EST", "FIN", "FRA", "DEU", "GRC", "HUN", "IRL",
        "ITA", "LVA", "LTU", "LUX", "MLT", "NLD", "POL", "PRT", "ROU", "SVK", "SVN", "ESP", "SWE",
    ]

    private init() {
        country = Self.debugOverride ?? UserDefaults.standard.string(forKey: Self.savedKey)
        start()
    }

    static func allows(_ feature: Feature) -> Bool { shared.allows(feature) }

    func allows(_ feature: Feature) -> Bool {
        guard let country else { return false }
        switch feature {
        case .changeNow: return Self.nativeExchanges && !Self.changeNowBlocked.contains(country)
        case .cardBuy: return Self.nativeExchanges && Self.cardBuyAllowed.contains(country)
        case .kusdtPool: return Self.nativeExchanges && !Self.kusdtPoolBlocked.contains(country)
        case .trestlySite: return !Self.kusdtPoolBlocked.contains(country)
        }
    }

    /// Reads the country now and follows it while K runs, from the first use on (K's launch touches it).
    private func start() {
        guard !started else { return }
        started = true
        guard Self.debugOverride == nil else { return }
        Task { @MainActor in
            if let current = await Storefront.current { self.set(current.countryCode) }
            #if DEBUG
            // the simulator often has no Apple ID: act as the US, where App Review usually tests
            if self.country == nil { self.country = "USA"; DockLayout.shared.accountKindChanged() }
            #endif
            for await update in Storefront.updates { self.set(update.countryCode) }
        }
    }

    private func set(_ code: String) {
        let code = code.uppercased()
        guard !code.isEmpty, code != country else { return }
        country = code
        UserDefaults.standard.set(code, forKey: Self.savedKey)
        // Kaspa Hub may have a section to show now, or none
        DockLayout.shared.accountKindChanged()
    }

    private static var debugOverride: String? {
        #if DEBUG
        let value = ProcessInfo.processInfo.environment["KACHAT_STOREFRONT"]?.uppercased()
        return value?.isEmpty == false ? value : nil
        #else
        return nil
        #endif
    }
}
