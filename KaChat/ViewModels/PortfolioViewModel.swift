import Combine
import Foundation
import UIKit
import SwiftUI

@MainActor
final class PortfolioViewModel: ObservableObject {
    /// Shared instance so writes from outside Portfolio itself (e.g. SwapService's "Add to
    /// Portfolio" after a finished swap) update the same `@Published transactions` array
    /// PortfolioView is observing, instead of writing straight to PortfolioLedgerStore behind
    /// its back - that used to leave Portfolio showing stale data until the app was relaunched
    /// (the view model only ever loaded from disk once, in its own init).
    ///
    /// Made the first time something reads it (Portfolio, Add to Portfolio, a Cold Storage
    /// send), never at launch: its init starts the CoinGecko burst (price, stats, chart, 7-day),
    /// which every launch sent even when Portfolio was never opened, competing with the price
    /// tips use. The signed-in wallet is handed to it then (`walletDidChange`).
    static var shared: PortfolioViewModel {
        if let instance = sharedInstance { return instance }
        let instance = PortfolioViewModel()
        sharedInstance = instance
        instance.setCurrentWallet(signedInWalletAddress)
        return instance
    }
    private static var sharedInstance: PortfolioViewModel?
    /// The signed-in wallet as `WalletManager` last reported it, for the instance to load once
    /// it is made.
    private static var signedInWalletAddress: String?

    /// `WalletManager`'s account changes (after `PortfolioManager.setCurrentWallet` for the same
    /// wallet): kept for when the view model is made, and passed on now if it already exists.
    /// Never makes it.
    static func walletDidChange(_ walletAddress: String?) {
        signedInWalletAddress = walletAddress
        sharedInstance?.setCurrentWallet(walletAddress)
    }

    @Published private(set) var transactions: [PortfolioTransaction] = []
    /// Network fees imported addresses paid, every portfolio's (see `PortfolioFeeRecord`).
    @Published private(set) var fees: [PortfolioFeeRecord] = []
    /// Current KAS price in whatever `AppSettings.currency` is selected (not necessarily USD
    /// despite the name - kept as-is to minimize churn across the many call sites already reading
    /// it; see `currentCurrency` for the currency it's actually denominated in).
    @Published private(set) var currentPriceUsd: Double?
    /// KAS price's percent change over the last 24 hours, from CoinGecko's own rolling 24h
    /// figure (not derived from `priceHistory`, which is a chart-range the user can toggle) —
    /// shown next to the price in `summaryCard`. Nil while unavailable rather than 0, so the UI
    /// can distinguish "no data yet" from "flat".
    @Published private(set) var priceChange24h: Double?
    /// When `currentPriceUsd` was fetched, and whether that's over 15 minutes ago: the Wallet's
    /// price card then shows it dimmed "as of" its time, with no 24 h figure (audit 2026-12-10-5 M8).
    @Published private(set) var priceFetchedAt: Date?
    @Published private(set) var priceIsStale = false
    private var priceStaleTimer: Task<Void, Never>?
    /// What Kaspa holds is worth something only on mainnet: off it, every fiat value is "—", never
    /// testnet coins at mainnet's price (audit 2026-12-10-5 L4). The price itself still shows.
    var valuesOnMainnet: Bool { AppSettings.activeNetwork == .mainnet }
    /// Market cap and market-cap rank, shown under the price chart's converter. Nil until the
    /// first successful fetch, and left at its last good value on a later failure - a rank that
    /// blinks out because one request timed out is worse than a slightly stale one.
    @Published private(set) var marketCap: Double?
    @Published private(set) var marketCapRank: Int?
    @Published private(set) var priceHistory: [PricePoint] = []
    @Published private(set) var priceRangeDays: Int = 1
    /// Portfolio's eye button: every amount on the screen reads as dots - the KAS price stays.
    /// Persisted, so a hidden portfolio stays hidden across launches.
    @Published var valuesHidden: Bool = UserDefaults.standard.bool(forKey: "kachat_portfolio_values_hidden") {
        didSet { UserDefaults.standard.set(valuesHidden, forKey: "kachat_portfolio_values_hidden") }
    }
    /// A 7-day price history kept independent of `priceHistory`'s user-selected chart range
    /// (1/7/30d) — the portfolio picker header's "today's change" per-card figures need a
    /// stable window that doesn't shift just because the user toggled the visible chart.
    @Published private(set) var sevenDayPriceHistory: [PricePoint] = []
    /// The currency `sevenDayPriceHistory` is in: the 24h figure uses it only when it's the app's
    /// currency now, so a switch never sets one currency against another (audit 2026-12-06 M1).
    private var sevenDayCurrency: AppCurrency?

    /// The currency `currentPriceUsd`/`priceHistory` are actually denominated in - re-read from
    /// `AppSettings` on every `.settingsDidChange` notification, refetching both if it changed.
    private(set) var currentCurrency: AppCurrency = SettingsViewModel.loadSettings().currency
    private var settingsObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    /// The spot-price retry (see `ensurePriceLoaded`); one at a time.
    private var priceRetryTask: Task<Void, Never>?
    private var lastPriceFetchAt: Date?
    /// Forwards `PortfolioManager.shared.activePortfolioId` changes into this object's own
    /// `objectWillChange` — `scopedTransactions`/`summary`/`valueHistory` are plain computed
    /// properties with no `@Published` of their own, so without this, any view that observes
    /// only `PortfolioViewModel` (not also `PortfolioManager`, e.g. `PortfolioTransactionsView`
    /// embedded in the swipeable tab) never re-renders when the active portfolio switches —
    /// confirmed via on-device repro: the Transactions tab kept showing the previous portfolio's
    /// ledger after tapping a different portfolio card.
    private var portfolioSwitchCancellable: AnyCancellable?

    /// Per-range (days -> history) cache. Re-selecting an already-fetched range applies
    /// instantly with no network call, and (more importantly) avoids hitting CoinGecko's
    /// public-API rate limit from repeated taps of the range cycle. Cleared only by
    /// refreshPrice() (an explicit "get me current data" action) — selecting a range merely
    /// serves from cache or fetches once per range per session.
    private var priceHistoryCache: [Int: [PricePoint]] = [:]
    /// One in-flight fetch per range (days). A range switch does NOT cancel the previous
    /// range's fetch - it completes into its own cache so tapping back is instant, and its
    /// completion only paints `priceHistory` if its range is still the selected one. Tapping
    /// a range whose fetch is already in flight is a no-op (dedup), so rapid cycling through
    /// all five ranges costs at most one request per range instead of a 429-triggering burst.
    private var priceHistoryTasks: [Int: Task<Void, Never>] = [:]
    /// Bumped by `cancelPriceHistoryTasks()` (explicit refresh). Each fetch task captures the
    /// epoch at start and refuses to write results or clean up `priceHistoryTasks` once it's
    /// stale.
    private var priceHistoryEpoch = 0
    /// The one in-flight refresh of `sevenDayPriceHistory` (dedup, like `priceHistoryTasks`).
    private var sevenDayHistoryTask: Task<Void, Never>?
    private let coinGecko: CoinGeckoService
    private var activeWalletAddress: String?
    /// Set while Portfolio's saved file can't be read (data protection before the first unlock, an I/O error) and a change
    /// couldn't be saved: a sentence for Portfolio to show. Cleared once a read works (audit 2026-12-10-6 R2).
    @Published private(set) var ledgerNotice: String?
    /// The one background price-backfill loop (see `startPriceBackfillIfNeeded`) — nil when
    /// idle. Cancelled on wallet switch/clear so a pass never writes into the wrong ledger.
    private var priceBackfillTask: Task<Void, Never>?

    // MARK: - Derived from the ledger, cached

    /// The figures below are worked out once per change of what they come from (the ledger, the
    /// active portfolio, the price series, the range, the price) and then served as they are. A
    /// chart scrub redraws its screen on every step, and each draw asked for the summary and the
    /// value series - a replay of the whole ledger against the price series - more than once,
    /// and the transactions list sorted the ledger up to five times (audit 2026-11-21 #33).
    /// Inputs are compared rather than versioned by hand: an unchanged array shares its storage,
    /// so the compare is one pointer check, and no write site can forget to invalidate.
    private var scopedKey: (transactions: [PortfolioTransaction], fees: [PortfolioFeeRecord], activeId: UUID?)?
    private var scopedValue: [PortfolioTransaction] = []
    private var scopedFees: [PortfolioFeeRecord] = []
    /// Bumped whenever `scopedValue` is worked out again; everything cached below keys on it.
    private var scopedVersion = 0
    private var descendingCache: (version: Int, value: [PortfolioTransaction])?
    private var summaryCache: (version: Int, price: Double, currency: AppCurrency, value: PortfolioSummary)?
    private var realizedCache: (version: Int, year: Int, currency: AppCurrency, value: RealizedPL)?
    /// The last few value series (the app currency's and a flipped pair's), each with what it
    /// was built from.
    private var valueHistoryCache: [(version: Int, rangeDays: Int, prices: [PricePoint], value: [PricePoint])] = []
    /// Each portfolio card's value and today's change, for the ledger, price and 7-day series
    /// they were worked out from.
    private var cardCacheKey: (transactions: [PortfolioTransaction], fees: [PortfolioFeeRecord], price: Double, sevenDay: [PricePoint])?
    private var cardValueCache: [UUID: Double] = [:]
    private var cardChangeCache: [UUID: (amount: Double, percent: Double)?] = [:]
    private var combinedValueCache: (ids: [UUID], value: Double)?

    /// This wallet's transactions belonging to whichever portfolio is currently active. `transactions`
    /// itself holds every portfolio's rows for the wallet (filtering here is free and avoids a
    /// disk round-trip on every portfolio switch — see `PortfolioManager`).
    var scopedTransactions: [PortfolioTransaction] {
        let activeId = PortfolioManager.shared.activePortfolioId
        if let key = scopedKey, key.activeId == activeId, key.transactions == transactions, key.fees == fees {
            return scopedValue
        }
        if let activeId {
            scopedValue = transactions.filter { $0.portfolioId == activeId }
        } else {
            scopedValue = []
        }
        scopedFees = Self.countedFees(fees, with: scopedValue)
        scopedKey = (transactions, fees, activeId)
        scopedVersion &+= 1
        return scopedValue
    }

    /// The fees that come out of what `rows` hold: those their addresses paid, each once. An
    /// address with no row left in the portfolio has none.
    private static func countedFees(_ fees: [PortfolioFeeRecord], with rows: [PortfolioTransaction]) -> [PortfolioFeeRecord] {
        guard !fees.isEmpty else { return [] }
        let followed = Set(rows.compactMap { row in row.sourceAddress.map { "\(row.portfolioId)|\($0.lowercased())" } })
        var seen = Set<String>()
        return fees.filter {
            let address = $0.sourceAddress.lowercased()
            return followed.contains("\($0.portfolioId)|\(address)") && seen.insert("\(address)|\($0.txId)").inserted
        }
    }

    /// The active portfolio's fees, for the Fees Spent card.
    var feeSummary: PortfolioFeeSummary {
        guard let activeId = PortfolioManager.shared.activePortfolioId else { return PortfolioFeeSummary() }
        var summary = PortfolioFeeSummary()
        let currency = currentCurrency
        // several addresses can have paid for one transaction
        summary.count = Set(fees.filter { $0.portfolioId == activeId }.map(\.txId)).count
        for fee in fees where fee.portfolioId == activeId {
            summary.totalKas += fee.amountKas
            if let fiat = fee.fiatValue {
                summary.totalFiat += fiat
                if let feeCurrency = fee.fiatCurrency, feeCurrency != currency.rawValue {
                    summary.fiatCurrencyMismatch = true
                }
            } else {
                summary.unpricedCount += 1
            }
        }
        return summary
    }

    /// The active portfolio's realized profit and loss for the current calendar year.
    var realizedPLThisYear: RealizedPL {
        let scoped = scopedTransactions
        let year = Calendar.current.component(.year, from: Date())
        let currency = currentCurrency
        if let cached = realizedCache, cached.version == scopedVersion, cached.year == year,
           cached.currency == currency { return cached.value }
        var value = Self.computeRealizedPL(transactions: scoped, year: year)
        value.fiatCurrencyMismatch = Self.hasFiatCurrencyMismatch(scoped, currency: currency)
        realizedCache = (scopedVersion, year, currency, value)
        return value
    }

    var transactionsDescending: [PortfolioTransaction] {
        let scoped = scopedTransactions
        if let cached = descendingCache, cached.version == scopedVersion { return cached.value }
        let value = scoped.sorted { $0.timestamp > $1.timestamp }
        descendingCache = (scopedVersion, value)
        return value
    }

    var summary: PortfolioSummary {
        let scoped = scopedTransactions
        let price = currentPriceUsd ?? 0
        let currency = currentCurrency
        if let cached = summaryCache, cached.version == scopedVersion, cached.price == price,
           cached.currency == currency { return cached.value }
        let value = Self.computeSummary(transactions: scoped, fees: scopedFees, currentPriceUsd: price, currency: currency)
        summaryCache = (scopedVersion, price, currency, value)
        return value
    }

    /// None with nothing bought yet: not a flat line of zeros.
    var valueHistory: [PricePoint] { scopedTransactions.isEmpty ? [] : valueHistory(from: priceHistory) }

    /// Holdings over time priced by the given series - the app-currency one, or bitcoin's
    /// when a chart is flipped to it.
    private func valueHistory(from priceSeries: [PricePoint]) -> [PricePoint] {
        let scoped = scopedTransactions
        let version = scopedVersion
        let rangeDays = priceRangeDays
        if let cached = valueHistoryCache.first(where: {
            $0.version == version && $0.rangeDays == rangeDays && $0.prices == priceSeries
        }) {
            return cached.value
        }
        let value = Self.trimmedValueHistory(transactions: scoped, fees: scopedFees, priceSeries: priceSeries, rangeDays: rangeDays)
        // The app currency's series and a flipped pair's, with room for one more in passing.
        valueHistoryCache.removeAll { $0.version != version || $0.rangeDays != rangeDays }
        if valueHistoryCache.count >= 3 { valueHistoryCache.removeFirst() }
        valueHistoryCache.append((version, rangeDays, priceSeries, value))
        return value
    }

    private static func trimmedValueHistory(transactions: [PortfolioTransaction], fees: [PortfolioFeeRecord], priceSeries: [PricePoint], rangeDays: Int) -> [PricePoint] {
        let series = computeValueHistory(transactions: transactions, fees: fees, priceHistory: priceSeries)
        // All: from the first transaction to today. The price history reaches back to 2023,
        // and before anything was bought the value is a flat zero - not the portfolio's story.
        guard rangeDays == 0, let firstTransaction = transactions.map(\.timestamp).min() else { return series }
        let start = firstTransaction.addingTimeInterval(-86_400)
        let trimmed = series.filter { $0.timestamp >= start }
        return trimmed.count >= 2 ? trimmed : series
    }

    /// Current holdings value for a specific portfolio (not necessarily the active one) — used
    /// by the picker header to show every portfolio's card simultaneously.
    func currentValue(for portfolioId: UUID) -> Double {
        refreshCardCacheKey()
        if let cached = cardValueCache[portfolioId] { return cached }
        let scoped = transactions.filter { $0.portfolioId == portfolioId }
        let value = Self.computeSummary(transactions: scoped, fees: Self.countedFees(fees, with: scoped), currentPriceUsd: currentPriceUsd ?? 0).currentValue
        cardValueCache[portfolioId] = value
        return value
    }

    /// Empties the cards' cache when the ledger, the price or the 7-day series moved.
    private func refreshCardCacheKey() {
        let price = currentPriceUsd ?? 0
        if let key = cardCacheKey, key.price == price, key.transactions == transactions, key.fees == fees,
           key.sevenDay == sevenDayPriceHistory {
            return
        }
        cardCacheKey = (transactions, fees, price, sevenDayPriceHistory)
        cardValueCache = [:]
        cardChangeCache = [:]
        combinedValueCache = nil
    }

    /// What the given portfolios hold together, now, for Wallet's Portfolio row. A row from the
    /// same address and transaction, of the same type, counts once however many portfolios hold
    /// it: one address imported into two portfolios is the same Kaspa, which the plain sum of
    /// each portfolio's value counted twice. Rows typed by hand always count.
    func combinedCurrentValue(of portfolioIds: [UUID]) -> Double {
        refreshCardCacheKey()
        if let cached = combinedValueCache, cached.ids == portfolioIds { return cached.value }
        let ids = Set(portfolioIds)
        var seen = Set<String>()
        let rows = transactions.filter { tx in
            guard ids.contains(tx.portfolioId) else { return false }
            guard let txId = tx.sourceTxId else { return true }
            return seen.insert("\(tx.type.rawValue)|\((tx.sourceAddress ?? "").lowercased())|\(txId)").inserted
        }
        let value = Self.computeSummary(transactions: rows, fees: Self.countedFees(fees, with: rows), currentPriceUsd: currentPriceUsd ?? 0).currentValue
        combinedValueCache = (portfolioIds, value)
        return value
    }

    /// Today's $ and % change for a specific portfolio, derived from `sevenDayPriceHistory` so
    /// it's stable regardless of the visible chart's selected range. `nil` when there isn't yet
    /// a value-history sample at least 24h old (e.g. a portfolio created today) — callers should
    /// show a neutral/no-data state rather than a misleading number.
    func todayChange(for portfolioId: UUID) -> (amount: Double, percent: Double)? {
        // the 7-day series in another currency than the live value: no figure (audit 2026-12-06 M1)
        guard sevenDayCurrency == currentCurrency else { return nil }
        refreshCardCacheKey()
        if let cached = cardChangeCache[portfolioId] { return cached }
        let scoped = transactions.filter { $0.portfolioId == portfolioId }
        let history = Self.computeValueHistory(transactions: scoped, fees: Self.countedFees(fees, with: scoped), priceHistory: sevenDayPriceHistory)
        // against the value shown now, at the live price (owner, 2026-12-05: the card and the Value chart disagreed)
        let change = Self.computeTodayChange(valueHistory: history, currentValue: currentPriceUsd == nil ? nil : currentValue(for: portfolioId))
        cardChangeCache[portfolioId] = .some(change)
        return change
    }

    // MARK: - Charts against a pair

    /// Tap the big number on either chart and the chart, its readout and its change figure
    /// switch to the pair last picked in the panel beside it: bitcoin (or US dollars when the app already
    /// counts in bitcoin), VOO, gold or silver. The series is built in that unit for the
    /// selected range, so the percent is the move against the pair across that range, not a
    /// fiat figure re-labelled. Nothing else on the portfolio moves - the cards, the stats and
    /// the converter stay in the app currency.
    @Published private(set) var chartPair = ChartPair.stored
    @Published private(set) var chartFlipped = false
    @Published private(set) var alternatePrice: Double?
    @Published private(set) var alternatePriceHistory: [PricePoint] = []
    /// Keyed by base days (see `baseDays(for:)`), raw - cut and thinned per range like the
    /// app-currency series.
    private var alternateHistoryCache: [Int: [PricePoint]] = [:]
    private var alternateTask: Task<Void, Never>?
    private var alternatePriceFetchedAt: Date?

    /// What a flip shows, given the pick and the app currency.
    private var alternateUnit: ChartUnit {
        if chartPair == .bitcoin {
            return .currency(currentCurrency == .bitcoin ? .usDollar : .bitcoin)
        }
        return .pair(chartPair)
    }

    var chartUnit: ChartUnit { chartFlipped ? alternateUnit : .currency(currentCurrency) }
    var chartPriceHistory: [PricePoint] { chartFlipped ? alternatePriceHistory : priceHistory }
    /// The pair's live price, else the newest point of its series: the chart could be drawn while the price read kept
    /// failing (CoinGecko's rate limit), and the big number sat on "—" above it (owner, 2026-12-07).
    var chartCurrentPrice: Double? { chartFlipped ? (alternatePrice ?? alternatePriceHistory.last?.value) : currentPriceUsd }
    var chartPriceRangeChange: (amount: Double, percent: Double)? { Self.computeRangeChange(chartPriceHistory) }
    var chartValueHistory: [PricePoint] { valueHistory(from: chartPriceHistory) }
    var chartValueRangeChange: (amount: Double, percent: Double)? { Self.computeRangeChange(chartValueHistory) }
    /// Nil while the pair's price is still on its way.
    var chartCurrentValue: Double? {
        guard chartFlipped else { return summary.currentValue }
        return (alternatePrice ?? alternatePriceHistory.last?.value).map { summary.holdingsKas * $0 }
    }

    func flipChart() {
        if chartFlipped {
            chartFlipped = false
            alternateTask?.cancel()
            alternateTask = nil
            return
        }
        chartFlipped = true
        loadAlternateChart()
    }

    /// Picked in the panel: the chart in that pair, or nil for the app's own currency.
    func showChart(in pair: ChartPair?) {
        guard let pair else {
            if chartFlipped { flipChart() }
            return
        }
        chartFlipped = true
        guard pair != chartPair else { return loadAlternateChart() }
        chartPair = pair
        ChartPair.stored = pair
        alternateTask?.cancel()
        alternateTask = nil
        alternatePrice = nil
        alternatePriceFetchedAt = nil
        alternatePriceHistory = []
        alternateHistoryCache.removeAll()
        loadAlternateChart()
    }

    private func alternateHistoryKey(base: Int, unit: ChartUnit) -> String {
        switch unit {
        case .currency(let currency): return historyCacheKey(days: base, currency: currency)
        case .pair(let pair): return "kachat_pair_history_\(pair.rawValue)_\(base)"
        }
    }

    /// Same stale-while-refresh as the app-currency chart: whatever is on hand for the range
    /// paints at once, a fetch runs behind it unless the copy is fresh, and it retries on a
    /// growing pause while the range and the flip are still what is on screen.
    private func loadAlternateChart(force: Bool = false) {
        guard chartFlipped else { return }
        let unit = alternateUnit
        let days = priceRangeDays
        let base = Self.baseDays(for: days)
        let key = alternateHistoryKey(base: base, unit: unit)
        if let cached = alternateHistoryCache[base] {
            alternatePriceHistory = Self.downsample(Self.cut(cached, toDays: days))
        } else if let persisted = readPersistedHistory(key: key) {
            alternatePriceHistory = Self.downsample(Self.cut(persisted.points, toDays: days))
            if Date().timeIntervalSince(persisted.fetchedAt) < Self.historyCacheTTL {
                alternateHistoryCache[base] = persisted.points
            }
        } else {
            alternatePriceHistory = []
        }
        let needsHistory = force || alternateHistoryCache[base] == nil
        let priceAge = alternatePriceFetchedAt.map { Date().timeIntervalSince($0) } ?? .infinity
        let needsPrice = force || alternatePrice == nil || priceAge > 5 * 60
        guard needsHistory || needsPrice else { return }
        alternateTask?.cancel()
        alternateTask = Task { [weak self] in
            guard let self else { return }
            var history: [PricePoint] = []
            var latest: Double?
            for delaySeconds in [0.0, 4.0, 12.0, 30.0] {
                if delaySeconds > 0 { try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000)) }
                guard !Task.isCancelled, self.chartFlipped, self.alternateUnit == unit, self.priceRangeDays == days else { return }
                (history, latest) = await self.fetchAlternate(unit: unit, base: base, wantHistory: needsHistory)
                if (!needsHistory || !history.isEmpty) && latest != nil { break }
            }
            guard !Task.isCancelled, self.chartFlipped, self.alternateUnit == unit else { return }
            if let latest {
                self.alternatePrice = latest
                self.alternatePriceFetchedAt = Date()
            }
            guard needsHistory, !history.isEmpty else { return }
            self.persistHistory(history, key: key)
            self.alternateHistoryCache[base] = history
            if self.priceRangeDays == days {
                self.alternatePriceHistory = Self.downsample(Self.cut(history, toDays: days))
            }
        }
    }

    /// One round for the flipped series: the base range in the unit, and the latest price
    /// in it. Bitcoin comes from CoinGecko like any currency; the other pairs are KAS/USD over
    /// the pair's USD price, with the app's own dollar series reused when it already is one.
    private func fetchAlternate(unit: ChartUnit, base: Int, wantHistory: Bool) async -> ([PricePoint], Double?) {
        let coinGecko = self.coinGecko
        switch unit {
        case .currency(let currency):
            async let priceTask = coinGecko.getCurrentPrice(currency: currency)
            let history = wantHistory ? await coinGecko.getPriceHistory(days: base, currency: currency) : []
            return (history, await priceTask?.price)
        case .pair(let pair):
            let dollars = currentCurrency == .usDollar
            async let spotTask = dollarSpot()
            async let pairTask = MarketPairService.shared.history(pair, baseDays: base)
            var kasHistory: [PricePoint] = []
            if wantHistory {
                if dollars, let own = priceHistoryCache[base] {
                    kasHistory = own
                } else {
                    kasHistory = await coinGecko.getPriceHistory(days: base, currency: .usDollar)
                }
            }
            let pairSeries = await pairTask
            let spot = await spotTask
            let latest: Double? = {
                guard let spot, let pairLatest = pairSeries.latest, pairLatest > 0 else { return nil }
                return spot / pairLatest
            }()
            let history = wantHistory ? MarketPairService.divide(kasHistory, by: pairSeries.points) : []
            return (history, latest)
        }
    }

    /// KAS in US dollars right now: the app's own figure when it counts in dollars, else asked.
    private func dollarSpot() async -> Double? {
        if currentCurrency == .usDollar, let price = currentPriceUsd { return price }
        return await coinGecko.getCurrentPrice(currency: .usDollar)?.price
    }

    private func resetAlternateChart() {
        alternateTask?.cancel()
        alternateTask = nil
        chartFlipped = false
        alternatePrice = nil
        alternatePriceFetchedAt = nil
        alternatePriceHistory = []
        alternateHistoryCache.removeAll()
    }

    /// Year to date, as a day count: days since 1 January (at least two, so a chart has a
    /// line to draw on New Year's Day). One value for both charts, recomputed each time it is
    /// read so it is right after midnight too.
    static var yearToDateDays: Int {
        let calendar = Calendar.current
        let now = Date()
        let start = calendar.date(from: calendar.dateComponents([.year], from: now)) ?? now
        return max(2, calendar.dateComponents([.day], from: start, to: now).day ?? 2)
    }

    /// How to name the selected range in a label beside the change figure.
    var priceRangeLabel: String {
        if priceRangeDays == Self.yearToDateDays { return "YTD" }
        switch priceRangeDays {
        case 0: return "All"
        case 1: return "24h"
        case 7: return "1W"
        case 30: return "1M"
        case 90: return "3M"
        case 365: return "1Y"
        default: return "\(priceRangeDays)d"
        }
    }

    init(coinGecko: CoinGeckoService = .shared) {
        self.coinGecko = coinGecko
        Self.purgeLegacyHistoryDefaults()
        // The last price this device saw paints at once - a dash is never the right first
        // frame when a number from a moment ago is on disk.
        restorePersistedPrice()
        refreshPrice()
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                // the line too, once the Wallet card has drawn one: yesterday's stayed beside today's price
                // (audit 2026-12-03 M20)
                if self?.lastChartRefreshAt != nil { self?.refreshChartIfStale() } else { self?.refreshSpotPriceIfStale() }
                // a file that couldn't be read is read again once K is back (audit 2026-12-10-6 R2)
                self?.retryUnreadableLedger()
            }
        }
        portfolioSwitchCancellable = PortfolioManager.shared.$activePortfolioId
            .dropFirst()
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
        settingsObserver = NotificationCenter.default.addObserver(
            forName: .settingsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // `queue: .main` guarantees this runs on the main thread at runtime, but the
            // closure's type isn't provably `@MainActor` to the compiler - hop explicitly rather
            // than calling the isolated `handleSettingsChanged()` directly from here.
            Task { @MainActor in
                self?.handleSettingsChanged()
            }
        }
    }

    deinit {
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
        }
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
    }

    // MARK: - Spot price: persisted, retried, refreshed on return

    private struct PersistedPrice: Codable {
        let price: Double
        let change24h: Double?
        let fetchedAt: Date
    }

    private func priceKey(_ currency: AppCurrency) -> String { "kachat_kas_price_\(currency.rawValue)" }

    private func restorePersistedPrice() {
        guard let data = UserDefaults.standard.data(forKey: priceKey(currentCurrency)),
              let saved = try? JSONDecoder().decode(PersistedPrice.self, from: data) else { return }
        currentPriceUsd = saved.price
        priceChange24h = saved.change24h
        // a saved price keeps its age: an old one shows as stale, never as current (audit 2026-12-10-5 M8)
        notePriceFetched(at: min(saved.fetchedAt, Date()))
    }

    /// Sets `priceFetchedAt` and `priceIsStale`, and arms the moment it goes stale (one timer).
    private func notePriceFetched(at date: Date?) {
        priceStaleTimer?.cancel()
        priceStaleTimer = nil
        priceFetchedAt = date
        guard let date else {
            priceIsStale = false
            return
        }
        let age = Date().timeIntervalSince(date)
        priceIsStale = age >= KasPriceModel.staleAfter
        guard !priceIsStale else { return }
        let wait = max(1, KasPriceModel.staleAfter - age)
        priceStaleTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, let self, self.priceFetchedAt == date else { return }
            self.priceIsStale = true
        }
    }

    private func persistPrice(_ price: Double, change24h: Double?, currency: AppCurrency) {
        let saved = PersistedPrice(price: price, change24h: change24h, fetchedAt: Date())
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: priceKey(currency))
        }
    }

    /// Records a fetched price: the published figure, the persisted copy, the retry cleared.
    private func applyPrice(_ result: (price: Double, change24hPercent: Double?), currency: AppCurrency) {
        // A fetch started before a currency switch answers in the old currency.
        guard currency == currentCurrency else { return }
        currentPriceUsd = result.price
        priceChange24h = result.change24hPercent
        lastPriceFetchAt = Date()
        notePriceFetched(at: Date())
        persistPrice(result.price, change24h: result.change24hPercent, currency: currency)
        priceRetryTask?.cancel()
        priceRetryTask = nil
    }

    /// The spot price failed (CoinGecko's keyless tier 429s a launch burst for a while): keep
    /// asking on a growing pause until it answers. The history fetch has always done this;
    /// the price itself did not, so a throttled launch left a dash until pull-to-refresh.
    private func ensurePriceLoaded() {
        guard priceRetryTask == nil else { return }
        let currency = currentCurrency
        priceRetryTask = Task { [weak self] in
            for delay in [3.0, 8.0, 20.0, 45.0, 90.0, 180.0] {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard let self, !Task.isCancelled, self.currentCurrency == currency else { return }
                if let result = await self.coinGecko.getCurrentPrice(currency: currency) {
                    self.applyPrice(result, currency: currency)
                    return
                }
            }
            self?.priceRetryTask = nil
        }
    }

    /// Coming back to the app, or onto the Portfolio: a price older than five minutes (or
    /// none at all) is fetched again - just the price, not the whole launch burst.
    func refreshSpotPriceIfStale() {
        if let last = lastPriceFetchAt, Date().timeIntervalSince(last) < 5 * 60, currentPriceUsd != nil { return }
        let currency = currentCurrency
        Task { [weak self] in
            guard let self else { return }
            if let result = await self.coinGecko.getCurrentPrice(currency: currency) {
                self.applyPrice(result, currency: currency)
            } else {
                self.ensurePriceLoaded()
            }
        }
    }

    private var lastChartRefreshAt: Date?

    /// The Wallet tab's price card coming on screen: the price as above, and the line again when
    /// it's a quarter of an hour old (it's on the main screen now, not behind Portfolio). What's
    /// drawn stays until the new one lands.
    func refreshChartIfStale() {
        refreshSpotPriceIfStale()
        // the launch's own load counts as the first, but not one that failed: the card spun until K was left
        // (audit 2026-12-03 L20)
        let failed = priceHistory.isEmpty && priceHistoryTasks[Self.baseDays(for: priceRangeDays)] == nil
        if !failed {
            guard let last = lastChartRefreshAt else { lastChartRefreshAt = Date(); return }
            guard Date().timeIntervalSince(last) > 15 * 60 else { return }
        }
        lastChartRefreshAt = Date()
        fetchPriceHistory(days: priceRangeDays, force: true)
    }

    /// Re-fetches price/history in the new currency whenever it changes - a currency switch
    /// while Portfolio is open must not just reformat the existing (wrong-currency) numbers.
    private func handleSettingsChanged() {
        let newCurrency = SettingsViewModel.loadSettings().currency
        guard newCurrency != currentCurrency else { return }
        currentCurrency = newCurrency
        // the old currency's 7-day series goes with it (audit 2026-12-06 M1)
        sevenDayPriceHistory = []
        sevenDayCurrency = nil
        resetAlternateChart()
        priceRetryTask?.cancel()
        priceRetryTask = nil
        currentPriceUsd = nil
        notePriceFetched(at: nil)
        restorePersistedPrice()
        refreshPrice()
    }

    /// Portfolio entries are scoped per wallet — otherwise switching wallets on this
    /// device would leak one wallet's buy/sell ledger into another's view. Mirrors
    /// ColdStorageManager.setCurrentWallet's key-per-wallet pattern. Requires
    /// `PortfolioManager.shared.setCurrentWallet` to have already run for this same wallet (see
    /// the 8 paired call sites in WalletManager.swift) so its resolved default portfolio id is
    /// ready for `PortfolioLedgerStore`'s legacy-ledger back-fill.
    func setCurrentWallet(_ walletAddress: String?) {
        let normalizedAddress = normalizeWalletAddress(walletAddress)
        guard activeWalletAddress != normalizedAddress else { return }
        activeWalletAddress = normalizedAddress
        ledgerNotice = nil
        // A backfill pass in flight belongs to the previous wallet's ledger — stop it before
        // swapping `transactions` out from under it.
        priceBackfillTask?.cancel()
        priceBackfillTask = nil
        guard let normalizedAddress else {
            transactions = []
            fees = []
            return
        }
        guard let defaultPortfolioId = PortfolioManager.shared.portfolios.first?.id else {
            // Nothing in the list, or a list this build can't read: rows still saved are kept, or the next portfolio's
            // first entry was saved over them (audit 2026-12-26)
            transactions = PortfolioLedgerStore.load(walletAddress: normalizedAddress, defaultPortfolioId: UUID())
            fees = PortfolioLedgerStore.loadFees(walletAddress: normalizedAddress)
            return
        }
        transactions = PortfolioLedgerStore.load(walletAddress: normalizedAddress, defaultPortfolioId: defaultPortfolioId)
        fees = PortfolioLedgerStore.loadFees(walletAddress: normalizedAddress)
        stampLegacyCurrencies()
        // Rows left unpriced by an import the app was killed/backgrounded during (or by an older
        // build with no backfill at all) resume pricing here.
        startPriceBackfillIfNeeded()
    }

    /// Rows and fees saved before they carried their currency get one, once, and are saved: the
    /// app's currency now, the best guess there is for what they were entered in (every amount
    /// was always taken in the app currency). From then on a currency switch can't quietly add
    /// one currency to another (audit 2026-11-29).
    private func stampLegacyCurrencies() {
        let currency = SettingsViewModel.loadSettings().currency
        // a local copy, assigned once: each write to the @Published array copied it and redrew (audit 2026-12-10-2 M5)
        if transactions.contains(where: { $0.fiatCurrency == nil }) {
            var rows = transactions
            for index in rows.indices where rows[index].fiatCurrency == nil {
                rows[index].fiatCurrency = currency.rawValue
            }
            transactions = rows
            persist()
        }
        if fees.contains(where: { $0.fiatValue != nil && $0.fiatCurrency == nil }) {
            var records = fees
            for index in records.indices where records[index].fiatValue != nil && records[index].fiatCurrency == nil {
                records[index].fiatCurrency = currency.rawValue
            }
            fees = records
            persistFees()
        }
    }

    /// True when a buy or sell's fiat amount is in another currency than `currency`, so its sums
    /// can't be shown as one figure. Rows whose price is still loading are left out: they count
    /// 0 and the backfill prices them in the app currency (audit 2026-11-29).
    static func hasFiatCurrencyMismatch(_ transactions: [PortfolioTransaction], currency: AppCurrency) -> Bool {
        transactions.contains { tx in
            tx.type.countsFiat && !PortfolioAddressImporter.isPricePending(tx.notes) && !tx.fiatIsIn(currency)
        }
    }

    private func normalizeWalletAddress(_ walletAddress: String?) -> String? {
        guard let walletAddress = walletAddress?.trimmingCharacters(in: .whitespacesAndNewlines),
              !walletAddress.isEmpty else {
            return nil
        }
        return walletAddress.lowercased()
    }

    /// Explicit "get current data" action: refetches the live price and clears the price
    /// history cache so every range gets refetched fresh (bypassing whatever's cached).
    func refreshPrice() {
        let currency = currentCurrency
        Task { [weak self] in
            guard let self else { return }
            if let result = await self.coinGecko.getCurrentPrice(currency: currency) {
                self.applyPrice(result, currency: currency)
            } else {
                self.ensurePriceLoaded()
            }
            if let stats = await self.coinGecko.getMarketStats(currency: currency), currency == self.currentCurrency {
                self.marketCap = stats.marketCap
                self.marketCapRank = stats.rank
            }
        }
        cancelPriceHistoryTasks()
        priceHistoryCache.removeAll()
        fetchPriceHistory(days: priceRangeDays, force: true)
        fetchSevenDayPriceHistoryForCards()
        alternateHistoryCache.removeAll()
        loadAlternateChart(force: true)
    }

    /// Abandons every in-flight range fetch (explicit-refresh paths only - a mere range
    /// switch lets fetches complete into their caches instead). Epoch bump + removeAll means
    /// an abandoned task can neither write results nor evict a successor from the dictionary.
    private func cancelPriceHistoryTasks() {
        priceHistoryEpoch += 1
        for task in priceHistoryTasks.values { task.cancel() }
        priceHistoryTasks.removeAll()
        sevenDayHistoryTask?.cancel()
        sevenDayHistoryTask = nil
    }

    /// Fetches (or refetches, on a currency change) the fixed 7-day window `sevenDayPriceHistory`
    /// relies on — independent of whatever range the visible chart is currently toggled to.
    ///
    /// Stale-while-refresh, same as the chart: whatever 7-day curve is already persisted paints
    /// at once, however old (the Value card's 24h figure from an hour-old curve is still the
    /// right figure, and it beats "not available yet"), and a network refresh runs behind it
    /// unless the copy is inside the 10-minute TTL. The refresh is staggered behind the launch
    /// burst (price + stats + chart), which is exactly the burst that trips CoinGecko's
    /// keyless-tier 429, and it retries on a growing backoff rather than giving up on the first
    /// empty answer - one throttled reply used to leave the card blank until the next launch.
    /// `force` (pull-to-refresh) skips the TTL early-out but still paints the stale copy first.
    private func fetchSevenDayPriceHistoryForCards(force: Bool = false) {
        let currency = currentCurrency
        if let base = priceHistoryCache[90] {
            let sevenDays = Self.downsample(Self.cut(base, toDays: 7))
            if sevenDays.count >= 2 {
                sevenDayPriceHistory = sevenDays
                sevenDayCurrency = currency
                return
            }
        }
        if let persisted = readPersistedHistory(days: 7, currency: currency) {
            sevenDayPriceHistory = persisted.points
            sevenDayCurrency = currency
            if !force, Date().timeIntervalSince(persisted.fetchedAt) < Self.historyCacheTTL {
                return
            }
        }
        guard sevenDayHistoryTask == nil else { return }
        // Same epoch ownership as the chart fetches: a refresh or currency switch bumps it, so
        // a cancelled task can neither write results nor clear the slot from under its successor.
        let epoch = priceHistoryEpoch
        sevenDayHistoryTask = Task { [weak self] in
            defer {
                if let self, self.priceHistoryEpoch == epoch { self.sevenDayHistoryTask = nil }
            }
            var result: [PricePoint] = []
            for delaySeconds in [1.5, 6.0, 15.0, 40.0] {
                try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                guard let self, !Task.isCancelled, self.priceHistoryEpoch == epoch else { return }
                result = await self.coinGecko.getPriceHistory(days: 7, currency: currency)
                if !result.isEmpty { break }
            }
            guard let self, !Task.isCancelled, self.priceHistoryEpoch == epoch, !result.isEmpty else { return }
            self.persistHistory(result, days: 7, currency: currency)
            // a fetch started before a currency switch answers in the old one (audit 2026-12-06 M1)
            guard currency == self.currentCurrency else { return }
            self.sevenDayPriceHistory = result
            self.sevenDayCurrency = currency
        }
    }

    /// Same refresh as refreshPrice(), but awaits both fetches — for pull-to-refresh, whose
    /// spinner needs to stay up until the data has actually arrived rather than returning the
    /// instant the underlying fire-and-forget Tasks are merely kicked off.
    func refreshPriceAsync() async {
        cancelPriceHistoryTasks()
        priceHistoryCache.removeAll()
        fetchSevenDayPriceHistoryForCards(force: true)
        alternateHistoryCache.removeAll()
        loadAlternateChart(force: true)
        let currency = currentCurrency
        let coinGecko = self.coinGecko
        // Capture the range this refresh is fetching - a range tap mid-refresh must not
        // mis-key the cache write or repaint the new range with the old range's data.
        let days = priceRangeDays
        async let price = coinGecko.getCurrentPrice(currency: currency)
        async let stats = coinGecko.getMarketStats(currency: currency)
        let base = Self.baseDays(for: days)
        async let history = coinGecko.getPriceHistory(days: base, currency: currency, spotHint: currentPriceUsd)
        if let result = await stats, currency == currentCurrency {
            marketCap = result.marketCap
            marketCapRank = result.rank
        }
        if let result = await price {
            applyPrice(result, currency: currency)
        } else {
            ensurePriceLoaded()
        }
        let result = await history
        if !result.isEmpty {
            applyBaseHistory(result, base: base, currency: currency)
        }
    }

    /// Switches the price chart's window (1D/1W/1M/3M/1Y) and paints/refetches history for it.
    /// Re-tapping the already-selected range retries a range that never managed to load
    /// (harmless no-op when its data is cached or its fetch is still in flight).
    func setPriceRangeDays(_ days: Int) {
        guard priceRangeDays != days else {
            if priceHistoryCache[Self.baseDays(for: days)] == nil { fetchPriceHistory(days: days) }
            return
        }
        priceRangeDays = days
        fetchPriceHistory(days: days)
        loadAlternateChart()
    }

    /// The fetched series a range button is cut from. CoinGecko's keyless tier throttles
    /// bursts, and one request per button meant a few taps parked the rest on retries. Three
    /// fetches cover every button instead: a day of 5-minute points (1D), 90 days of hourly
    /// points (1W, 1M and 3M are cuts of it) and 365 days of daily points (YTD and 1Y). All
    /// is its own build. Cuts are local, so those taps never touch the network.
    static func baseDays(for days: Int) -> Int {
        switch days {
        case 0: return 0
        case ...1: return 1
        case ...90: return 90
        default: return 365
        }
    }

    /// The last `days` of a base series, with the one point before the edge kept so the line
    /// starts at the edge rather than a step inside it. Zero days is everything.
    nonisolated static func cut(_ base: [PricePoint], toDays days: Int) -> [PricePoint] {
        guard days > 0, !base.isEmpty else { return base }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        guard let firstInside = base.firstIndex(where: { $0.timestamp >= cutoff }) else { return base }
        return Array(base[max(0, firstInside - 1)...])
    }

    // MARK: - Persistent price-history cache (10-minute TTL)

    /// CoinGecko's keyless tier throttles bursts aggressively — a cold launch already costs a
    /// few calls, so cycling chart ranges could exhaust the limit and leave every new range's
    /// fetch returning empty, with the chart stuck showing the first range's ~1-day curve no
    /// matter which range was selected. Persisting each (currency, days) history for 10 minutes
    /// makes range cycling free after the first fetch (and across relaunches), and on a failed
    /// fetch the stale copy for the *requested* range still beats showing the wrong range.
    private struct CachedPriceHistory: Codable {
        let fetchedAt: Date
        let points: [PricePoint]
    }

    private static let historyCacheTTL: TimeInterval = 10 * 60

    private func historyCacheKey(days: Int, currency: AppCurrency) -> String {
        "kachat_price_history_\(currency.rawValue)_\(days)"
    }

    private func readPersistedHistory(days: Int, currency: AppCurrency) -> CachedPriceHistory? {
        readPersistedHistory(key: historyCacheKey(days: days, currency: currency))
    }

    /// One file per series under Application Support, excluded from backup. These used to be
    /// UserDefaults entries - up to 6000 points per range per currency per pair, in the one
    /// plist that is rewritten whole on every write and read whole at launch.
    private static let historyDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("PriceHistory", isDirectory: true)
    }()

    private static let legacyHistoryMovedKey = "kachat_price_history_moved_to_files"

    /// The old UserDefaults entries, removed once.
    private static func purgeLegacyHistoryDefaults() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: legacyHistoryMovedKey) else { return }
        for key in defaults.dictionaryRepresentation().keys
            where key.hasPrefix("kachat_price_history_") || key.hasPrefix("kachat_pair_history_") {
            defaults.removeObject(forKey: key)
        }
        defaults.set(true, forKey: legacyHistoryMovedKey)
    }

    private func readPersistedHistory(key: String) -> CachedPriceHistory? {
        let url = Self.historyDirectory.appendingPathComponent(key + ".json")
        guard let data = try? Data(contentsOf: url),
              let cached = try? JSONDecoder().decode(CachedPriceHistory.self, from: data),
              !cached.points.isEmpty else { return nil }
        return cached
    }

    private func persistHistory(_ points: [PricePoint], days: Int, currency: AppCurrency) {
        persistHistory(points, key: historyCacheKey(days: days, currency: currency))
    }

    private func persistHistory(_ points: [PricePoint], key: String) {
        guard let data = try? JSONEncoder().encode(CachedPriceHistory(fetchedAt: Date(), points: points)) else { return }
        var directory = Self.historyDirectory
        if !FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
        }
        try? data.write(to: directory.appendingPathComponent(key + ".json"), options: .atomic)
    }

    /// Stale-while-refresh per range. On every tap the best data already on hand for the
    /// TAPPED range paints synchronously - session cache first, else the persisted copy even
    /// when older than the 10-minute TTL (a 3-month curve from an hour ago is still the right
    /// shape) - so switching ranges never blocks on the network. Only when this range has no
    /// data at all is `priceHistory` cleared, showing the chart card's spinner instead of the
    /// previous range's curve mislabeled as the new one. A refresh then runs behind unless the
    /// persisted copy is TTL-fresh.
    ///
    /// The refresh task is per-range and deduped: one in flight per range, never cancelled by
    /// a range switch (it completes into its own cache; see `priceHistoryTasks`). While its
    /// range stays selected it keeps retrying on a growing backoff, so a range parked by
    /// CoinGecko's keyless-tier 429 throttling loads by itself once the window clears rather
    /// than never. Completion repaints only if the range is still the one on screen.
    /// `force` (explicit refresh) skips the fresh-cache early-outs but still paints stale
    /// data first.
    /// Cache and persistence are by BASE range (`baseDays(for:)`), raw; what the chart gets is
    /// the range's cut of it, thinned. Gate.io stands behind CoinGecko inside the fetch, so a
    /// throttled CoinGecko no longer leaves a range blank for the length of its ban.
    private func fetchPriceHistory(days: Int, force: Bool = false) {
        let currency = currentCurrency
        let base = Self.baseDays(for: days)
        if let cached = priceHistoryCache[base] {
            priceHistory = Self.downsample(Self.cut(cached, toDays: days))
            if !force { return }
        } else if let persisted = readPersistedHistory(days: base, currency: currency) {
            priceHistory = Self.downsample(Self.cut(persisted.points, toDays: days))
            if !force, Date().timeIntervalSince(persisted.fetchedAt) < Self.historyCacheTTL {
                priceHistoryCache[base] = persisted.points
                return
            }
        } else if priceRangeDays == days {
            priceHistory = []
        }

        guard priceHistoryTasks[base] == nil else { return }
        let epoch = priceHistoryEpoch
        priceHistoryTasks[base] = Task { [weak self] in
            guard let self else { return }
            let coinGecko = self.coinGecko
            var result: [PricePoint] = []
            // Growing pauses between attempts: both sources can be down for a moment, so a
            // parked range needs patient retries, not a single quick one. Only the base the
            // user is still looking at earns the later retries; one tapped past gets one shot
            // (into its cache) and stops.
            for delaySeconds in [0.0, 4.0, 12.0, 30.0] {
                if delaySeconds > 0 {
                    guard Self.baseDays(for: self.priceRangeDays) == base else { break }
                    try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                }
                guard !Task.isCancelled, self.priceHistoryEpoch == epoch else { return }
                result = await coinGecko.getPriceHistory(days: base, currency: currency, spotHint: self.currentPriceUsd)
                if !result.isEmpty { break }
            }
            guard !Task.isCancelled, self.priceHistoryEpoch == epoch else { return }
            if !result.isEmpty {
                self.applyBaseHistory(result, base: base, currency: currency)
            }
            self.priceHistoryTasks[base] = nil
        }
    }

    /// A base series arrived: cache it, persist it, repaint the chart if its range is a cut of
    /// this base, and refresh the cards' seven-day window when the 90-day base is what came.
    private func applyBaseHistory(_ result: [PricePoint], base: Int, currency: AppCurrency) {
        // A fetch started before a currency switch answers in the old currency.
        guard currency == currentCurrency else { return }
        persistHistory(result, days: base, currency: currency)
        priceHistoryCache[base] = result
        if Self.baseDays(for: priceRangeDays) == base {
            priceHistory = Self.downsample(Self.cut(result, toDays: priceRangeDays))
        }
        if base == 90 {
            let sevenDays = Self.downsample(Self.cut(result, toDays: 7))
            if sevenDays.count >= 2 {
                persistHistory(sevenDays, days: 7, currency: currency)
                sevenDayPriceHistory = sevenDays
                sevenDayCurrency = currency
            }
        }
    }

    /// Caps a series at ~`maxCount` points for the chart, keeping each time-bucket's min AND
    /// max samples (in order) so spikes and dips survive. Without this, the 3M range's ~2160
    /// hourly points become ~4300 catmullRom Swift Charts marks and the switch visibly hitches.
    /// 288 keeps the 1D range (5-minutely, 288 points) untouched.
    nonisolated static func downsample(_ points: [PricePoint], maxCount: Int = 288) -> [PricePoint] {
        guard maxCount >= 4, points.count > maxCount else { return points }
        let bucketCount = maxCount / 2
        let bucketSize = Double(points.count) / Double(bucketCount)
        var result: [PricePoint] = []
        result.reserveCapacity(maxCount + 2)
        for bucket in 0..<bucketCount {
            let start = Int(Double(bucket) * bucketSize)
            let end = min(Int(Double(bucket + 1) * bucketSize), points.count)
            guard start < end else { continue }
            var minPoint = points[start]
            var maxPoint = points[start]
            for point in points[start..<end] {
                if point.value < minPoint.value { minPoint = point }
                if point.value > maxPoint.value { maxPoint = point }
            }
            let pair = minPoint.timestamp <= maxPoint.timestamp ? (minPoint, maxPoint) : (maxPoint, minPoint)
            result.append(pair.0)
            if pair.1.timestamp != pair.0.timestamp { result.append(pair.1) }
        }
        // Preserve the true endpoints so the plotted latest price matches the header readout.
        if let first = points.first, result.first != first, result.first?.timestamp != first.timestamp {
            result.insert(first, at: 0)
        }
        if let last = points.last, result.last != last, result.last?.timestamp != last.timestamp {
            result.append(last)
        }
        return result
    }

    // MARK: - Ledger CRUD

    /// Which portfolios already hold a row for this source.
    ///
    /// One question asked by every "Add to Portfolio" path - the address histories and ChangeNOW
    /// swaps - so a duplicate reads the same wherever it is about to happen. Swaps namespace
    /// their key (`changenow:<id>`) so it can never collide with a Kaspa txid.
    func portfolioIdsContaining(sourceTxId: String) -> Set<UUID> {
        guard !sourceTxId.isEmpty else { return [] }
        return Set(transactions.filter { $0.sourceTxId == sourceTxId }.map(\.portfolioId))
    }

    /// The key a ChangeNOW swap is recorded under.
    nonisolated static func swapSourceTxId(_ swapId: String) -> String { "changenow:\(swapId)" }

    /// `sourceAddress`/`sourceTxId` are set when the row came from a real on-chain transaction
    /// (see `AddToPortfolioSheet`), so a later add of the same transaction can be recognised
    /// instead of silently double-counting it.
    ///
    /// Returns whether the row was saved. `keepsIfUnsaved: false` (Add to Portfolio's sheet) takes a row that couldn't
    /// be saved back out, so the sheet can say so and be tried again rather than look done (audit 2026-12-10-7).
    @discardableResult
    func addTransaction(
        type: PortfolioTransactionType,
        amountKas: Double,
        fiatValue: Double,
        timestamp: Date,
        notes: String?,
        portfolioId: UUID? = nil,
        sourceAddress: String? = nil,
        sourceTxId: String? = nil,
        currency: AppCurrency? = nil,
        keepsIfUnsaved: Bool = true
    ) -> Bool {
        guard let activePortfolioId = portfolioId ?? PortfolioManager.shared.activePortfolioId,
              let amountSompi = Self.sompi(fromKas: amountKas) else { return false }
        let tx = PortfolioTransaction(
            id: UUID().uuidString,
            type: type,
            amountSompi: amountSompi,
            fiatValue: fiatValue,
            timestamp: timestamp,
            notes: notes,
            portfolioId: activePortfolioId,
            sourceAddress: sourceAddress,
            sourceTxId: sourceTxId,
            // What `fiatValue` was typed or priced in; callers that don't say mean the app's.
            fiatCurrency: currency ?? currentCurrency
        )
        transactions.append(tx)
        if persist() { return true }
        if !keepsIfUnsaved { transactions.removeAll { $0.id == tx.id } }
        return false
    }

    /// KAS to sompi, or nil for an amount no wallet can hold. `Int64(Double)` traps on NaN,
    /// infinity or anything past ~92 billion KAS, and both a pasted figure and a CSV cell
    /// (`Double("inf")`, `"1e20"`) reach here. Capped at `KaspaUnit.maxTypedSompi` (a little
    /// above the supply), so no number of rows can overflow a sum.
    nonisolated static func sompi(fromKas kas: Double) -> Int64? {
        let sompi = (kas * 100_000_000).rounded()
        guard sompi.isFinite, abs(sompi) <= Double(KaspaUnit.maxTypedSompi) else { return nil }
        return Int64(sompi)
    }

    /// `a + b` pinned at Int64's ends instead of trapping: rows saved before the cap can be huge.
    private static func saturatingAdd(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        guard overflow else { return sum }
        return b > 0 ? .max : .min
    }

    /// `a - b`, pinned the same way.
    private static func saturatingSubtract(_ a: Int64, _ b: Int64) -> Int64 {
        let (difference, overflow) = a.subtractingReportingOverflow(b)
        guard overflow else { return difference }
        return b < 0 ? .max : .min
    }

    /// Preserves the existing row's `portfolioId` (a transaction being edited never moves to a
    /// different portfolio) rather than re-stamping with whatever's active — editing shouldn't
    /// silently reassign a row if the user switched portfolios mid-edit.
    func updateTransaction(
        id: String,
        type: PortfolioTransactionType,
        amountKas: Double,
        fiatValue: Double,
        timestamp: Date,
        notes: String?,
        currency: AppCurrency? = nil
    ) {
        guard let index = transactions.firstIndex(where: { $0.id == id }),
              let amountSompi = Self.sompi(fromKas: amountKas) else { return }
        transactions[index] = PortfolioTransaction(
            id: id,
            type: type,
            amountSompi: amountSompi,
            fiatValue: fiatValue,
            timestamp: timestamp,
            // a price typed while it was loading is the price: the marker goes, so the backfill
            // leaves it alone, and a note before it stays
            notes: fiatValue > 0 && PortfolioAddressImporter.isPricePending(notes) ? PortfolioAddressImporter.settledNote(notes) : notes,
            portfolioId: transactions[index].portfolioId,
            // Kept through an edit: they are how a re-import of the address recognises this
            // row. Dropping them made the next import add the same transaction a second time -
            // as a sell again, undoing a sell the user had just marked a transfer.
            sourceAddress: transactions[index].sourceAddress,
            sourceTxId: transactions[index].sourceTxId,
            // The editor shows a row in its own currency, so the amount saved is in it too.
            fiatCurrency: currency ?? transactions[index].fiatAppCurrency ?? currentCurrency
        )
        persist()
    }

    /// Moves one row to another of this wallet's portfolios - the same record, keeping its id
    /// and source, so a later "Add to Portfolio" of the same transaction still recognises it
    /// wherever it now lives.
    func moveTransaction(id: String, to portfolioId: UUID) {
        guard let index = transactions.firstIndex(where: { $0.id == id }),
              transactions[index].portfolioId != portfolioId else { return }
        transactions[index].portfolioId = portfolioId
        persist()
    }

    func deleteTransaction(id: String) {
        transactions.removeAll { $0.id == id }
        persist()
    }

    /// Saves the ledger. Portfolios stay on the phone: nothing backs them up but an export.
    /// Refused because the file couldn't be read, it reads again, keeping what was added here, and
    /// says so if it still can't (audit 2026-12-10-6 R2).
    /// Returns whether it was saved (audit 2026-12-10-7: Add to Portfolio checks it).
    @discardableResult
    private func persist() -> Bool {
        guard let wallet = activeWalletAddress else { return false }
        if PortfolioLedgerStore.save(transactions, walletAddress: wallet) { return true }
        if rereadLedger(wallet: wallet), PortfolioLedgerStore.save(transactions, walletAddress: wallet) { return true }
        ledgerNotice = Self.unreadableNotice
        return false
    }

    private func persistFees() {
        guard let wallet = activeWalletAddress else { return }
        if PortfolioLedgerStore.saveFees(fees, walletAddress: wallet) { return }
        if rereadFees(wallet: wallet) {
            PortfolioLedgerStore.saveFees(fees, walletAddress: wallet)
        } else {
            ledgerNotice = Self.unreadableNotice
        }
    }

    static var unreadableNotice: String {
        AppLocalization.string("Portfolio couldn't read its saved entries, so your change isn't saved yet. Unlock your phone and try again.")
    }

    /// Reads the ledger file again: true once it reads, its rows then shown with any added here
    /// since (by id) after them (audit 2026-12-10-6 R2).
    private func rereadLedger(wallet: String) -> Bool {
        guard let defaultPortfolioId = PortfolioManager.shared.portfolios.first?.id else { return false }
        let stored = PortfolioLedgerStore.load(walletAddress: wallet, defaultPortfolioId: defaultPortfolioId)
        guard !PortfolioLedgerStore.ledgerUnreadable(walletAddress: wallet) else { return false }
        let have = Set(stored.map(\.id))
        transactions = stored + transactions.filter { !have.contains($0.id) }
        return true
    }

    private func rereadFees(wallet: String) -> Bool {
        let stored = PortfolioLedgerStore.loadFees(walletAddress: wallet)
        guard !PortfolioLedgerStore.feesUnreadable(walletAddress: wallet) else { return false }
        let have = Set(stored.map(\.id))
        fees = stored + fees.filter { !have.contains($0.id) }
        return true
    }

    /// A ledger or fees file that couldn't be read is read again (K back in front), and what was
    /// added meanwhile is saved with it (audit 2026-12-10-6 R2).
    func retryUnreadableLedger() {
        guard let wallet = activeWalletAddress else { return }
        let ledgerWasUnreadable = PortfolioLedgerStore.ledgerUnreadable(walletAddress: wallet)
        let feesWereUnreadable = PortfolioLedgerStore.feesUnreadable(walletAddress: wallet)
        guard ledgerWasUnreadable || feesWereUnreadable else { return }
        var stillUnreadable = false
        if ledgerWasUnreadable {
            if rereadLedger(wallet: wallet) {
                PortfolioLedgerStore.save(transactions, walletAddress: wallet)
                stampLegacyCurrencies()
                startPriceBackfillIfNeeded()
            } else {
                stillUnreadable = true
            }
        }
        if feesWereUnreadable {
            if rereadFees(wallet: wallet) {
                PortfolioLedgerStore.saveFees(fees, walletAddress: wallet)
            } else {
                stillUnreadable = true
            }
        }
        if !stillUnreadable { ledgerNotice = nil }
    }

    /// A deleted portfolio's rows and fees, out of memory as well as off disk - otherwise the
    /// next save of everything else wrote them straight back, under a portfolio that no longer
    /// exists.
    func forgetPortfolio(_ portfolioId: UUID) {
        transactions.removeAll { $0.portfolioId == portfolioId }
        fees.removeAll { $0.portfolioId == portfolioId }
        persist()
        persistFees()
    }

    // MARK: - CSV (CoinMarketCap "Transaction History" format)

    /// Column order matches CoinMarketCap's portfolio Transaction History export exactly:
    /// `Date (UTC±H:MM),Token,Type,Price (USD),Amount,Total value (USD),Fee,Fee Currency,Notes`
    /// — so a file exported from CoinMarketCap imports here unmodified. An export from here adds
    /// one last column, `Portfolio`, with the portfolio's name on every row, so an import puts the
    /// rows back into the portfolio of that name (`importCsv`).
    private static let trackedToken = "KAS"
    private static let portfolioColumn = "Portfolio"
    /// The last column of an export from here: each row's currency code ("EUR"), so rows keep
    /// their currency through a re-import even when a portfolio holds more than one. Read by
    /// name (audit 2026-11-29).
    private static let currencyColumn = "Currency"
    /// After it, where an imported row came from: the address and its transaction. Read by name,
    /// and optional: without them a restored file's rows lost their source, and Add Kaspa Address
    /// then imported every one of those transactions a second time.
    private static let sourceAddressColumn = "Source Address"
    private static let sourceTxIdColumn = "Source Transaction"

    /// The currency a CSV header's money columns name - "Total value (EUR)", as CoinMarketCap
    /// writes it - when it's one the app has.
    private static func headerCurrency(_ headerFields: [String]) -> AppCurrency? {
        for field in headerFields where field.localizedCaseInsensitiveContains("value") || field.localizedCaseInsensitiveContains("price") {
            guard let open = field.lastIndex(of: "("), let close = field.lastIndex(of: ")"), open < close else { continue }
            let code = field[field.index(after: open)..<close].trimmingCharacters(in: .whitespaces).lowercased()
            if let currency = AppCurrency(rawValue: code) { return currency }
        }
        return nil
    }

    /// CoinMarketCap formats numeric columns with thousands-separator commas above 999 (e.g.
    /// "10,597.25", "6,093,184.09"), which plain `Double(_:)` rejects outright — parsing every
    /// such row would otherwise silently fail and get skipped. Strips those before parsing.
    /// Only a real number: one that isn't can't be saved, and nothing in the portfolio was after it (audit 2026-12-31).
    private static func parseLenientDouble(_ raw: String) -> Double? {
        Double(raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "")).flatMap { $0.isFinite ? $0 : nil }
    }

    private static func makeDateFormatter(timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        return formatter
    }

    /// CoinMarketCap bakes the exporting user's local UTC offset into the date column's own
    /// header name (e.g. "Date (UTC-4:00)") rather than into each row, so the offset has to be
    /// parsed once from the header before any row's timestamp can be interpreted correctly.
    /// Falls back to UTC if the header doesn't look like CoinMarketCap's (or is missing).
    private static func parseHeaderUTCOffset(_ header: String) -> TimeZone {
        let utcTimeZone = TimeZone(identifier: "UTC") ?? .current
        guard let utcRange = header.range(of: "UTC", options: .caseInsensitive),
              let closeParen = header[utcRange.upperBound...].firstIndex(of: ")") else {
            return utcTimeZone
        }
        let offsetString = header[utcRange.upperBound..<closeParen]
        let parts = offsetString.split(separator: ":")
        guard parts.count == 2, let hours = Int(parts[0]), let minutes = Int(parts[1]),
              (-18...18).contains(hours), (0...59).contains(minutes) else {
            return utcTimeZone
        }
        let sign = offsetString.hasPrefix("-") ? -1 : 1
        return TimeZone(secondsFromGMT: sign * (abs(hours) * 3600 + minutes * 60)) ?? utcTimeZone
    }

    /// Writes a CoinMarketCap-compatible CSV to a temp file and returns its URL for a share
    /// sheet. Rows are exported in ascending timestamp order, always in UTC (spelled out in the
    /// header) so re-importing never depends on the exporting device's local timezone. Fee /
    /// Fee Currency are written as zero and the row's currency — the ledger doesn't keep fee as a
    /// separate line item; any fee captured at import time is already folded into Total value.
    /// The export's file name: the name you gave the portfolio in the app ("Long Term.csv"), so each
    /// portfolio has its own file, recognizable in Files; "Portfolio" if it has no name.
    /// Characters a file name can't hold are dropped.
    static func exportBaseName() -> String {
        let manager = PortfolioManager.shared
        let name = manager.portfolios.first { $0.id == manager.activePortfolioId }?.name ?? ""
        let banned = CharacterSet(charactersIn: "/\\:?*\"<>|").union(.controlCharacters)
        let cleaned = name.unicodeScalars.filter { !banned.contains($0) }
            .map(String.init).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Portfolio" : String(cleaned.prefix(60))
    }

    func exportCsvURL() -> URL? {
        let dateFormatter = Self.makeDateFormatter(timeZone: TimeZone(identifier: "UTC") ?? .current)
        let manager = PortfolioManager.shared
        let portfolioName = (manager.portfolios.first { $0.id == manager.activePortfolioId }?.name ?? "")
            .replacingOccurrences(of: "\"", with: "\"\"")
        // The header names the rows' currency when they share one (it always said USD, whatever
        // they were in), else the app's; each row's own is in the last column (audit 2026-11-29).
        let rows = scopedTransactions.sorted(by: { $0.timestamp < $1.timestamp })
        let rowCurrencies = Set(rows.map { $0.fiatAppCurrency ?? currentCurrency })
        let headerCode = ((rowCurrencies.count == 1 ? rowCurrencies.first : nil) ?? currentCurrency).code
        var csv = "Date (UTC+0:00),Token,Type,Price (\(headerCode)),Amount,Total value (\(headerCode)),Fee,Fee Currency,Notes,\(Self.portfolioColumn),\(Self.currencyColumn),\(Self.sourceAddressColumn),\(Self.sourceTxIdColumn)\n"
        func quoted(_ text: String?) -> String { (text ?? "").replacingOccurrences(of: "\"", with: "\"\"") }
        for tx in rows {
            let date = dateFormatter.string(from: tx.timestamp)
            let amount = tx.amountKas
            let price = amount != 0 ? tx.fiatValue / amount : 0
            let notes = quoted(tx.notes)
            let code = (tx.fiatAppCurrency ?? currentCurrency).code
            csv += "\"\(date)\",\"\(Self.trackedToken)\",\"\(tx.type.rawValue)\",\"\(price)\",\"\(amount)\",\"\(tx.fiatValue)\",\"0.00\",\"\(code)\",\"\(notes)\",\"\(portfolioName)\",\"\(code)\",\"\(quoted(tx.sourceAddress))\",\"\(quoted(tx.sourceTxId))\"\n"
        }

        let exportDir = FileManager.default.temporaryDirectory.appendingPathComponent("portfolio_exports", isDirectory: true)
        try? FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)

        let fileURL = exportDir.appendingPathComponent("\(Self.exportBaseName()).csv")

        do {
            try csv.write(to: fileURL, atomically: true, encoding: .utf8)
            return fileURL
        } catch {
            return nil
        }
    }

    /// Parses a CoinMarketCap "Transaction History" CSV — same column order exportCsvURL
    /// writes, so real CoinMarketCap exports import here directly too. Only rows for the
    /// tracked token (KAS) are imported; other tokens in a mixed-portfolio CMC export are
    /// silently skipped, as are malformed rows and unsupported Type values (only buy/sell are
    /// tracked). Fee is folded into Total value when the fee is in the row's own currency
    /// — added for buys, subtracted for sells — since the ledger doesn't track fee as a
    /// separate line item. A row whose timestamp exactly matches an existing transaction
    /// replaces it in place (same id, new data) rather than adding a duplicate — re-importing
    /// a corrected or re-exported CSV updates the ledger instead of piling up copies.
    ///
    /// Which portfolio: a row's `Portfolio` column (an export from here) names it. The portfolio
    /// of that name is used (any case), else this wallet's untouched "Portfolio 1" takes the name,
    /// else a new one is made - unless the wallet is at its limit, when the active portfolio gets
    /// the rows. A row with no name (a CoinMarketCap file) goes into the active portfolio. The
    /// portfolio imported into becomes the active one. Timestamp-match-and-replace only considers
    /// the target portfolio's own rows - otherwise a row could get silently reassigned or
    /// overwritten across portfolios just because two unrelated ledgers share a timestamp.
    /// The active portfolio, made if there is none: importing (or opening Portfolio) must never
    /// fail for want of one. Ties Portfolio to the signed-in account if that was missed, picks
    /// the first portfolio if none is active, and otherwise seeds an untouched "Portfolio 1" - which
    /// a CSV that names its portfolio then renames to that name (`resolveImportPortfolio`).
    /// `seedIfNone: false` (opening Portfolio) leaves a wallet with no portfolios empty: the
    /// person deleted them all (owner, 2026-12-01). An import still makes one.
    @discardableResult
    func ensureActivePortfolio(seedIfNone: Bool = true) -> UUID? {
        let manager = PortfolioManager.shared
        if manager.activePortfolioId == nil, let wallet = WalletManager.shared.currentWallet?.publicAddress {
            manager.setCurrentWallet(wallet)
            setCurrentWallet(wallet)
        }
        if manager.activePortfolioId == nil, let first = manager.portfolios.first {
            manager.setActivePortfolio(first.id)
        }
        if seedIfNone, manager.activePortfolioId == nil {
            manager.seedDefaultPortfolioIfEmpty()
        }
        return manager.activePortfolioId
    }

    func importCsv(from url: URL) -> CsvImportResult {
        guard let activePortfolioId = ensureActivePortfolio() else { return CsvImportResult() }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        guard let data = try? Data(contentsOf: url),
              let content = String(data: data, encoding: .utf8) else {
            return CsvImportResult()
        }

        // Whole records, not lines: a note can hold line breaks, which the export writes inside
        // its quotes. Splitting the file on every newline first cut such a row in two.
        var records = Self.parseCsvRecords(content)
        guard !records.isEmpty else { return CsvImportResult() }
        let headerFields = records.removeFirst()
        let header = headerFields.joined(separator: ",")
        let dateFormatter = Self.makeDateFormatter(timeZone: Self.parseHeaderUTCOffset(header))
        let nameColumn = headerFields.firstIndex {
            $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(Self.portfolioColumn) == .orderedSame
        }
        // Which currency the money columns are in: a row's Currency column (exports from here),
        // else what the header names ("Total value (USD)"), else the app's (audit 2026-11-29).
        let currencyColumnIndex = headerFields.firstIndex {
            $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(Self.currencyColumn) == .orderedSame
        }
        let fileCurrency = Self.headerCurrency(headerFields) ?? currentCurrency
        func column(_ name: String) -> Int? {
            headerFields.firstIndex { $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(name) == .orderedSame }
        }
        let sourceAddressIndex = column(Self.sourceAddressColumn)
        let sourceTxIdIndex = column(Self.sourceTxIdColumn)
        func field(_ fields: [String], _ index: Int?) -> String? {
            guard let index, fields.count > index else { return nil }
            let value = fields[index].trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        func rowCurrency(_ fields: [String]) -> AppCurrency {
            guard let currencyColumnIndex, fields.count > currencyColumnIndex,
                  let currency = AppCurrency(rawValue: fields[currencyColumnIndex].trimmingCharacters(in: .whitespaces).lowercased())
            else { return fileCurrency }
            return currency
        }

        // Per named portfolio, where its rows go; resolved once per name.
        var targetByName: [String: UUID] = [:]
        func target(for fields: [String]) -> UUID {
            guard let nameColumn, fields.count > nameColumn else { return activePortfolioId }
            let name = fields[nameColumn].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return activePortfolioId }
            if let id = targetByName[name.lowercased()] { return id }
            let id = resolveImportPortfolio(named: name) ?? activePortfolioId
            targetByName[name.lowercased()] = id
            return id
        }

        // A row in the file replaces a row this portfolio already had at that time - on the
        // second, since the export writes whole seconds and rows from an address import or Add to
        // Portfolio carry milliseconds - of the same type and amount: another transaction in the
        // same second (an on-chain row) is left alone, and keeps its source. A row naming its
        // source transaction replaces the row from that address and transaction instead. Only
        // rows from before this import, each at most once: two rows of the same second in the
        // file are two transactions.
        var indexesBySecond: [UUID: [Int64: [Int]]] = [:]
        var indexBySource: [UUID: [String: Int]] = [:]
        // one transaction can be part sale, part transfer: a row of each
        func sourceKey(_ address: String?, _ txId: String, _ isTransfer: Bool) -> String { "\((address ?? "").lowercased())|\(txId)|\(isTransfer)" }
        for (index, tx) in transactions.enumerated() {
            indexesBySecond[tx.portfolioId, default: [:]][Self.wholeSecond(tx.timestamp), default: []].append(index)
            if let txId = tx.sourceTxId {
                indexBySource[tx.portfolioId, default: [:]][sourceKey(tx.sourceAddress, txId, tx.type.isTransfer)] = index
            }
        }
        var replaced = Set<Int>()

        var imported = 0
        var targets: [UUID] = []
        for fields in records {
            guard fields.count >= 6 else { continue }

            let token = fields[1].trimmingCharacters(in: .whitespaces)
            guard token.caseInsensitiveCompare(Self.trackedToken) == .orderedSame else { continue }

            let typeRaw = fields[2].trimmingCharacters(in: .whitespaces).lowercased()
            // CoinMarketCap writes "Transfer In" / "Transfer Out"; both are a transfer here.
            guard let type = PortfolioTransactionType.allCases.first(where: { $0.rawValue.lowercased() == typeRaw })
                ?? (typeRaw.hasPrefix("transfer") ? .transfer : nil) else { continue }
            guard let timestamp = dateFormatter.date(from: fields[0].trimmingCharacters(in: .whitespaces)) else { continue }
            guard let kas = Self.parseLenientDouble(fields[4]),
                  let amountSompi = Self.sompi(fromKas: kas) else { continue }
            guard let totalValue = Self.parseLenientDouble(fields[5]) else { continue }

            var fiatValue = totalValue
            let currency = rowCurrency(fields)
            if fields.count > 7 {
                let feeCurrency = fields[7].trimmingCharacters(in: .whitespaces)
                // A fee in the row's own currency folds in; any other can't be added to it.
                if feeCurrency.caseInsensitiveCompare(currency.code) == .orderedSame,
                   let fee = Self.parseLenientDouble(fields[6]) {
                    switch type {
                    case .buy: fiatValue += fee
                    case .sell: fiatValue = max(fiatValue - fee, 0)
                    case .transfer, .transferIn, .transferOut: break
                    }
                }
            }

            guard fiatValue.isFinite else { continue }

            let fileNotes = fields.count > 8 && !fields[8].isEmpty && nameColumn != 8 && currencyColumnIndex != 8 ? fields[8] : nil
            let portfolioId = target(for: fields)
            if !targets.contains(portfolioId) { targets.append(portfolioId) }

            let second = Self.wholeSecond(timestamp)
            let fileSourceAddress = field(fields, sourceAddressIndex)
            let fileSourceTxId = field(fields, sourceTxIdIndex)
            // an export from before the transaction ID left the note (owner, 2027-01-01)
            let notes = PortfolioTransaction.noteWithoutTransactionId(fileNotes, sourceTxId: fileSourceTxId)
            var match: Int?
            if let fileSourceTxId, let index = [type.isTransfer, !type.isTransfer].lazy
                .compactMap({ indexBySource[portfolioId]?[sourceKey(fileSourceAddress, fileSourceTxId, $0)] })
                .first(where: { !replaced.contains($0) }) {
                match = index
            } else if let position = indexesBySecond[portfolioId]?[second]?.firstIndex(where: { index in
                !replaced.contains(index)
                    && transactions[index].type == type
                    && transactions[index].amountSompi == amountSompi
            }) {
                match = indexesBySecond[portfolioId]?[second]?[position]
            }
            if let existingIndex = match {
                replaced.insert(existingIndex)
                transactions[existingIndex] = PortfolioTransaction(
                    id: transactions[existingIndex].id,
                    type: type,
                    amountSompi: amountSompi,
                    fiatValue: fiatValue,
                    timestamp: transactions[existingIndex].timestamp,
                    notes: notes,
                    portfolioId: portfolioId,
                    sourceAddress: transactions[existingIndex].sourceAddress ?? fileSourceAddress,
                    sourceTxId: transactions[existingIndex].sourceTxId ?? fileSourceTxId,
                    fiatCurrency: currency
                )
            } else {
                transactions.append(
                    PortfolioTransaction(
                        id: UUID().uuidString,
                        type: type,
                        amountSompi: amountSompi,
                        fiatValue: fiatValue,
                        timestamp: timestamp,
                        notes: notes,
                        portfolioId: portfolioId,
                        sourceAddress: fileSourceAddress,
                        sourceTxId: fileSourceTxId,
                        fiatCurrency: currency
                    )
                )
            }
            imported += 1
        }

        if imported > 0 {
            persist()
            // A re-imported export can carry rows whose price was still loading when it was
            // written - price them by their date like any other.
            startPriceBackfillIfNeeded()
            // Show where the rows went.
            if let first = targets.first { PortfolioManager.shared.setActivePortfolio(first) }
        }
        let names = targets.compactMap { id in PortfolioManager.shared.portfolios.first { $0.id == id }?.name }
        return CsvImportResult(count: imported, portfolioNames: names)
    }

    private static func wholeSecond(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970.rounded(.down))
    }

    struct CsvImportResult {
        var count = 0
        /// The portfolios the rows went into, in file order.
        var portfolioNames: [String] = []
    }

    /// The portfolio a CSV row naming `name` goes into: the one of that name (any case), else
    /// the wallet's untouched "Portfolio 1" renamed to it, else a new one. Nil at the portfolio
    /// limit (the caller uses the active portfolio).
    private func resolveImportPortfolio(named name: String) -> UUID? {
        let manager = PortfolioManager.shared
        if let existing = manager.portfolios.first(where: {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(name) == .orderedSame
        }) {
            return existing.id
        }
        if manager.portfolios.count == 1, let only = manager.portfolios.first,
           PortfolioLedgerStore.isPristineSeed(only, transactions: transactions, fees: fees) {
            manager.renamePortfolio(only.id, to: name)
            return only.id
        }
        return manager.addPortfolio(name: name, makeActive: false)?.id
    }

    /// Fetches `address`'s on-chain transaction history and adds new buy/sell rows (see
    /// `PortfolioAddressImporter`) into the active portfolio. Re-entering the same address later
    /// only adds transactions not already present for it (deduped by on-chain tx id) — same
    /// "re-run to pick up new activity" shape `importCsv` already has for a re-imported file.
    func importAddress(
        _ address: String,
        onProgress: @escaping (String) -> Void
    ) async -> Result<PortfolioAddressImporter.ImportResult, PortfolioAddressImporter.ImportError> {
        guard let activePortfolioId = PortfolioManager.shared.activePortfolioId else {
            return .failure(.noActivePortfolio)
        }
        let normalizedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        // A swap added from Buy/Sell History is in the portfolio under its swap key, not its
        // Kaspa txid: its Kaspa transaction (a Trestly trade, a ChangeNOW sale K paid) isn't
        // imported again as a plain buy or sell (audit 2026-12-01-3 W2), as Add to Portfolio
        // already checks (`SwapService.portfolioKeys(forKaspaTxId:)`).
        let activeKeys = Set(transactions.filter { $0.portfolioId == activePortfolioId }.compactMap(\.sourceTxId))
        let swapTxIds = Set(SwapService.kaspaTxIdsHeldAsSwaps(keys: activeKeys))
        // The import reads the address's whole history and prices it, which can outlast a
        // sign-out or account switch: its rows are the account that started it, so they never
        // land in the next one's ledger.
        let wallet = activeWalletAddress
        // What the portfolio has of each transaction, by address: Kaspa moved between two addresses it
        // follows never left it. By transaction, so a payment to an address imported before that
        // payment counts as gone until that address is imported again.
        var followedRows: PortfolioAddressImporter.FollowedRows = [:]
        var existingFees: [String: [String: Int64]] = [:]
        for fee in fees where fee.portfolioId == activePortfolioId {
            existingFees[fee.txId, default: [:]][fee.sourceAddress.lowercased()] = fee.amountSompi
            followedRows[fee.txId, default: [:]][fee.sourceAddress.lowercased()] = []
        }
        for row in transactions where row.portfolioId == activePortfolioId {
            guard let txId = row.sourceTxId, let source = row.sourceAddress?.lowercased() else { continue }
            followedRows[txId, default: [:]][source, default: []].append(.init(type: row.type, sompi: row.amountSompi))
        }
        // The addresses of this account's seed phrase (spending, hidden, quantum, chatting), and of each
        // Cold Storage account the portfolio follows: Kaspa moved within one is a transfer.
        var seeds = [WalletManager.shared.ownAddressSetLowercased()]
        let sources = Set(transactions.filter { $0.portfolioId == activePortfolioId }.compactMap { $0.sourceAddress?.lowercased() })
        for source in sources.union([normalizedAddress.lowercased()]) where !seeds.contains(where: { $0.contains(source) }) {
            seeds.append(await ColdStorageManager.shared.accountAddresses(containing: source))
        }
        guard wallet != nil, activeWalletAddress == wallet else {
            return .failure(.noActivePortfolio)
        }
        let result = await PortfolioAddressImporter.importAddress(
            address,
            portfolioId: activePortfolioId,
            swapTxIds: swapTxIds,
            existingFees: existingFees,
            followedRows: followedRows,
            seeds: seeds,
            currency: currentCurrency,
            onProgress: onProgress
        )
        guard wallet != nil, activeWalletAddress == wallet else {
            return .failure(.noActivePortfolio)
        }
        if case .success(let importResult) = result {
            // one assignment for the corrections and the new rows (audit 2026-12-10-2 M5)
            var rows = transactions
            // The other ends of moves this address was part of, and what an older build got wrong: at
            // the price the row already had. One somebody changed since is left as it is.
            func key(_ txId: String, _ address: String, _ row: PortfolioAddressImporter.HeldRow) -> String {
                "\(txId)|\(address)|\(row.type.rawValue)|\(row.sompi)"
            }
            let fixes = Dictionary(importResult.corrections.map { (key($0.txId, $0.address, $0.held), $0.right) }, uniquingKeysWith: { first, _ in first })
            for index in rows.indices where !fixes.isEmpty {
                let row = rows[index]
                guard row.portfolioId == activePortfolioId, let txId = row.sourceTxId, let source = row.sourceAddress?.lowercased(),
                      let right = fixes[key(txId, source, .init(type: row.type, sompi: row.amountSompi))], row.amountSompi > 0 else { continue }
                rows[index].type = right.type
                rows[index].amountSompi = right.sompi
                rows[index].fiatValue = row.fiatValue * (Double(right.sompi) / Double(row.amountSompi))
            }
            rows.append(contentsOf: importResult.imported)
            transactions = rows
            persist()
            if !importResult.fees.isEmpty || !importResult.feeCorrections.isEmpty {
                var records = fees
                for fix in importResult.feeCorrections {
                    guard fix.held > 0, let index = records.firstIndex(where: {
                        $0.portfolioId == activePortfolioId && $0.txId == fix.txId && $0.sourceAddress.lowercased() == fix.address && $0.amountSompi == fix.held
                    }) else { continue }
                    records[index].fiatValue = records[index].fiatValue.map { $0 * Double(fix.right) / Double(fix.held) }
                    records[index].amountSompi = fix.right
                }
                fees = records + importResult.fees
                persistFees()
            }
            // Rows the synchronous batched pricing couldn't cover land immediately with the
            // right balance and a "price loading" note — the backfill fills their prices in
            // behind, so the import never blocks (or fails) on CoinGecko's rate limit.
            startPriceBackfillIfNeeded()
        }
        return result
    }

    /// A row's Kaspa as it counts: what left is negative, a transfer within the portfolio 0.
    private static func signedSompi(_ row: PortfolioTransaction) -> Int64 {
        switch row.type {
        case .buy, .transferIn: return row.amountSompi
        case .sell, .transferOut: return -row.amountSompi
        case .transfer: return 0
        }
    }

    // MARK: - Background price backfill

    private var hasPendingPriceRows: Bool {
        transactions.contains { PortfolioAddressImporter.isPricePending($0.notes) }
            || fees.contains { $0.fiatValue == nil }
    }

    /// Prices auto-imported rows the import itself couldn't price (batch range call failed, or
    /// the day is older than CoinGecko's keyless 365-day window). Runs a few passes on a growing
    /// backoff — each pass retries the batched range call first (cheap: cache + at most one
    /// request) and then walks the leftover days through the paced per-day fallback, saving
    /// every price the moment it lands so rows fill in incrementally rather than all-or-nothing.
    /// One loop at a time; re-triggering while it runs is a no-op (the running loop picks up any
    /// newly imported rows on its next pass).
    func startPriceBackfillIfNeeded() {
        guard priceBackfillTask == nil, hasPendingPriceRows else { return }
        let wallet = activeWalletAddress
        priceBackfillTask = Task { [weak self] in
            for delaySeconds in [0.0, 30.0, 120.0, 300.0] {
                if delaySeconds > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                }
                guard let self, !Task.isCancelled, self.activeWalletAddress == wallet,
                      self.hasPendingPriceRows else { break }
                await self.runPriceBackfillPass(wallet: wallet)
            }
            // A cancelled task must not clear the slot — wallet switch/clear already reset it,
            // possibly to a NEW task this stale one would otherwise clobber.
            guard let self, !Task.isCancelled else { return }
            self.priceBackfillTask = nil
        }
    }

    private func runPriceBackfillPass(wallet: String?) async {
        let currency = currentCurrency
        // Any row still waiting on its price - from an address import, or a CSV re-import of
        // one (which carries the marker but not the on-chain source). Only the date is needed.
        let pending = transactions.filter { PortfolioAddressImporter.isPricePending($0.notes) }
        let pendingFees = fees.filter { $0.fiatValue == nil }
        guard !pending.isEmpty || !pendingFees.isEmpty else { return }
        let days = Array(Set(
            pending.map { PortfolioAddressImporter.utcDay(for: $0.timestamp) }
                + pendingFees.map { PortfolioAddressImporter.utcDay(for: $0.timestamp) }
        ))

        var prices = await PortfolioAddressImporter.resolveDailyPrices(for: days, currency: currency)
        // Days the batched range couldn't cover: paced per-day fallback, newest first, capped
        // per pass so one pass stays bounded (~1 minute) — the rest wait for the next pass.
        // A day past CoinGecko's keyless year is refused there every time: only the batched
        // all-time series above can price it, so it isn't asked for (or slept on) one by one.
        let missing = days.sorted(by: >).filter { prices[$0] == nil && !PortfolioAddressImporter.isOutsideKeylessWindow($0) }
        for day in missing.prefix(30) {
            guard !Task.isCancelled, activeWalletAddress == wallet else { break }
            if let price = await PortfolioAddressImporter.resolveDailyPriceSingle(day: day, currency: currency) {
                prices[day] = price
            }
            try? await Task.sleep(nanoseconds: PortfolioAddressImporter.priceRequestSpacingNanoseconds)
        }

        guard !prices.isEmpty, !Task.isCancelled, activeWalletAddress == wallet else { return }
        // A local copy, assigned once: each write to the @Published array copied all of it and
        // redrew, O(n²) for a big import (audit 2026-12-10-2 M5).
        var changed = false
        var rows = transactions
        for index in rows.indices {
            let tx = rows[index]
            guard PortfolioAddressImporter.isPricePending(tx.notes),
                  let price = prices[PortfolioAddressImporter.utcDay(for: tx.timestamp)] else { continue }
            rows[index].fiatValue = tx.amountKas * price
            // Priced in today's app currency, whatever the row was stamped with at import.
            rows[index].fiatCurrency = currency.rawValue
            rows[index].notes = PortfolioAddressImporter.settledNote(tx.notes)
            changed = true
        }
        if changed {
            transactions = rows
            persist()
        }
        var feesChanged = false
        var records = fees
        for index in records.indices where records[index].fiatValue == nil {
            guard let price = prices[PortfolioAddressImporter.utcDay(for: records[index].timestamp)] else { continue }
            records[index].fiatValue = records[index].amountKas * price
            records[index].fiatCurrency = currency.rawValue
            feesChanged = true
        }
        if feesChanged {
            fees = records
            persistFees()
        }
    }

    /// Splits a CSV document into records of fields (RFC 4180): commas and line breaks inside
    /// double quotes belong to the field, "" inside quotes is one literal quote, and a line break
    /// outside quotes - LF, CRLF or CR - ends the record. Blank lines yield no record.
    static func parseCsvRecords(_ content: String) -> [[String]] {
        var records: [[String]] = []
        var fields: [String] = []
        var current = ""
        var inQuotes = false
        let chars = Array(content)
        var i = 0
        func endRecord() {
            fields.append(current)
            if !(fields.count == 1 && fields[0].trimmingCharacters(in: .whitespaces).isEmpty) {
                records.append(fields)
            }
            fields = []
            current = ""
        }
        while i < chars.count {
            let c = chars[i]
            if inQuotes {
                if c == "\"" {
                    if i + 1 < chars.count, chars[i + 1] == "\"" {
                        current.append("\"")
                        i += 1
                    } else {
                        inQuotes = false
                    }
                } else {
                    current.append(c)
                }
            } else if c == "\"" {
                inQuotes = true
            } else if c == "," {
                fields.append(current)
                current = ""
            } else if c == "\n" || c == "\r\n" || c == "\r" {
                // "\r\n" is a single Character in Swift, so all three line endings land here.
                endRecord()
            } else {
                current.append(c)
            }
            i += 1
        }
        if !current.isEmpty || !fields.isEmpty { endRecord() }
        return records
    }

    // MARK: - Pure functions

    /// Time order; at the same moment what came in goes before what went out.
    private static func countsBefore(_ a: PortfolioTransaction, _ b: PortfolioTransaction) -> Bool {
        a.timestamp == b.timestamp ? signedSompi(a) > 0 && signedSompi(b) < 0 : a.timestamp < b.timestamp
    }

    /// What the Kaspa a portfolio holds cost, oldest first. Kaspa moved to another address of the same
    /// seed phrase takes its cost along, and brings it back if it returns.
    private struct CostLots {
        private typealias Lot = (sompi: Int64, costPerSompi: Double)
        private var held: [Lot] = []
        private var away: [Lot] = []
        private var heldStart = 0
        private var awayStart = 0

        private static func take(_ sompi: Int64, from lots: inout [Lot], start: inout Int) -> (taken: [Lot], uncovered: Int64) {
            var remaining = max(sompi, 0)
            var taken: [Lot] = []
            while remaining > 0, start < lots.count {
                let part = min(remaining, lots[start].sompi)
                taken.append((part, lots[start].costPerSompi))
                lots[start].sompi -= part
                remaining -= part
                if lots[start].sompi == 0 { start += 1 }
            }
            return (taken, remaining)
        }

        private static func cost(of lots: [Lot]) -> Double { lots.reduce(0) { $0 + Double($1.sompi) * $1.costPerSompi } }

        /// Returns what was added.
        mutating func add(_ sompi: Int64, costing cost: Double) -> Int64 {
            guard sompi > 0 else { return 0 }
            held.append((sompi, cost / Double(sompi)))
            return sompi
        }

        /// Sold: what it had cost, and how much of it no buy on record covers.
        mutating func take(_ sompi: Int64) -> (cost: Double, uncovered: Int64) {
            let (taken, uncovered) = Self.take(sompi, from: &held, start: &heldStart)
            return (Self.cost(of: taken), uncovered)
        }

        /// Moved to another address of the seed phrase: the cost that goes with it. What no buy covers goes at none.
        mutating func moveOut(_ sompi: Int64) -> Double {
            let (taken, uncovered) = Self.take(sompi, from: &held, start: &heldStart)
            away.append(contentsOf: taken)
            if uncovered > 0 { away.append((uncovered, 0)) }
            return Self.cost(of: taken)
        }

        private(set) var returnedCost = 0.0

        /// Came from one: first what had moved out, at what it cost (`returnedCost`, all of it so far), then
        /// the rest at what it was worth that day, as nobody here knows what was paid. Returns how much that was.
        mutating func moveIn(_ sompi: Int64, worth value: Double) -> Int64 {
            guard sompi > 0 else { return 0 }
            let (back, new) = Self.take(sompi, from: &away, start: &awayStart)
            returnedCost += Self.cost(of: back)
            // the oldest again, as if it had never left
            held.insert(contentsOf: back, at: heldStart)
            if new > 0 { held.append((new, value / Double(sompi))) }
            return new
        }
    }

    /// FIFO realized profit and loss for the sells dated in `year`. Every buy, from any year,
    /// is a lot; each sell, from any year, takes from the oldest lots first - so a sale this year
    /// is matched against whatever was still held - but only this year's sells add to the
    /// result. Same timestamp: the buy goes first. A sell larger than the lots left counts the
    /// rest at zero cost (`uncoveredKas`).
    static func computeRealizedPL(
        transactions: [PortfolioTransaction],
        year: Int,
        calendar: Calendar = .current
    ) -> RealizedPL {
        var result = RealizedPL(year: year)
        var lots = CostLots()
        var uncoveredSompi: Int64 = 0
        for tx in transactions.sorted(by: countsBefore) {
            switch tx.type {
            case .buy, .transferIn:
                guard tx.amountSompi > 0 else { continue }
                let isNew = tx.type == .buy
                    ? lots.add(tx.amountSompi, costing: tx.fiatValue) > 0
                    : lots.moveIn(tx.amountSompi, worth: tx.fiatValue) > 0
                if isNew, PortfolioAddressImporter.isPricePending(tx.notes) { result.pendingPriceCount += 1 }
            case .sell:
                let (cost, uncovered) = lots.take(tx.amountSompi)
                guard calendar.component(.year, from: tx.timestamp) == year else { continue }
                result.proceeds += tx.fiatValue
                result.costBasis += cost
                result.sellCount += 1
                uncoveredSompi = saturatingAdd(uncoveredSompi, uncovered)
                if PortfolioAddressImporter.isPricePending(tx.notes) { result.pendingPriceCount += 1 }
            case .transferOut:
                _ = lots.moveOut(tx.amountSompi)
            case .transfer:
                // Your own KAS changing address: not a sale, and its cost stays with it.
                continue
            }
        }
        result.uncoveredKas = Double(uncoveredSompi) / 100_000_000.0
        return result
    }

    /// `currency` is what `currentPriceUsd` is in; given, the summary says when a buy or sell is
    /// recorded in another (`fiatCurrencyMismatch`), whose sums then mean nothing.
    static func computeSummary(transactions: [PortfolioTransaction], fees: [PortfolioFeeRecord] = [], currentPriceUsd: Double, currency: AppCurrency? = nil) -> PortfolioSummary {
        var holdingsSompi: Int64 = 0
        // every buy's cost, and the part of it that moved to other addresses of the seed phrase
        var totalCost: Double = 0
        var costAway: Double = 0
        var lots = CostLots()
        var totalProceeds: Double = 0
        var totalBoughtSompi: Int64 = 0
        var pendingPriceCount = 0
        // only a move needs them in order
        let ordered = transactions.contains { $0.type == .transferOut || $0.type == .transferIn } ? transactions.sorted(by: countsBefore) : transactions
        for tx in ordered {
            // A row whose price is still loading holds 0 for its money: it's in the holdings,
            // but not in what was paid or the average, and the figures built on them read "—"
            // until it lands (`pendingPriceCount`). Counted at $0, an import under CoinGecko's
            // rate limit showed its whole value as profit.
            let pending = PortfolioAddressImporter.isPricePending(tx.notes)
            holdingsSompi = saturatingAdd(holdingsSompi, signedSompi(tx))
            switch tx.type {
            case .buy, .transferIn:
                // Kaspa coming back from another address of the seed phrase brings its cost back; any
                // other from one counts at what it was worth that day.
                let new = tx.type == .buy
                    ? lots.add(tx.amountSompi, costing: tx.fiatValue)
                    : lots.moveIn(tx.amountSompi, worth: tx.fiatValue)
                guard new > 0 else { continue }
                if pending { pendingPriceCount += 1; continue }
                totalCost += tx.fiatValue * (Double(new) / Double(tx.amountSompi))
                totalBoughtSompi = saturatingAdd(totalBoughtSompi, new)
            case .sell:
                _ = lots.take(tx.amountSompi)
                if pending { pendingPriceCount += 1; continue }
                totalProceeds += tx.fiatValue
            case .transferOut:
                costAway += lots.moveOut(tx.amountSompi)
            case .transfer:
                break
            }
        }
        // the network took these: what's held is what the addresses hold (owner, 2027-01-01)
        for fee in fees { holdingsSompi = saturatingSubtract(holdingsSompi, fee.amountSompi) }
        let holdingsKas = Double(holdingsSompi) / 100_000_000.0
        let currentValue = holdingsKas * currentPriceUsd
        let totalInvested = totalCost - (costAway - lots.returnedCost)
        let totalPL = (currentValue + totalProceeds) - totalInvested
        let totalPLPercent = totalInvested > 0 ? (totalPL / totalInvested) * 100.0 : 0.0
        let totalBoughtKas = Double(totalBoughtSompi) / 100_000_000.0
        let averageBuyPriceUsd = totalBoughtKas > 0 ? totalCost / totalBoughtKas : nil
        return PortfolioSummary(
            holdingsKas: holdingsKas,
            totalInvested: totalInvested,
            totalProceeds: totalProceeds,
            currentValue: currentValue,
            totalPL: totalPL,
            totalPLPercent: totalPLPercent,
            averageBuyPriceUsd: averageBuyPriceUsd,
            fiatCurrencyMismatch: currency.map { hasFiatCurrencyMismatch(transactions, currency: $0) } ?? false,
            pendingPriceCount: pendingPriceCount
        )
    }

    /// Replays the transaction ledger against each price-history point to get holdings *as of
    /// that moment* (not current holdings) — a buy/sell made partway through the window
    /// changes the value curve's shape from that point on, not retroactively. A transaction
    /// exactly at a price point's timestamp counts as included (strictly-greater is the break
    /// condition, matching Android).
    static func computeValueHistory(transactions: [PortfolioTransaction], fees: [PortfolioFeeRecord] = [], priceHistory: [PricePoint]) -> [PricePoint] {
        guard !priceHistory.isEmpty else { return [] }
        let sortedTx = (transactions.map { (timestamp: $0.timestamp, sompi: signedSompi($0)) }
            + fees.map { (timestamp: $0.timestamp, sompi: -$0.amountSompi) }).sorted { $0.timestamp < $1.timestamp }
        // Price points in time order (the usual case): one running pass over the ledger instead
        // of replaying it from the start for every point - points x transactions on every redraw.
        let ascending = zip(priceHistory, priceHistory.dropFirst()).allSatisfy { $0.timestamp <= $1.timestamp }
        guard ascending else {
            return priceHistory.map { point in
                var holdingsSompi: Int64 = 0
                for tx in sortedTx {
                    if tx.timestamp > point.timestamp { break }
                    holdingsSompi = saturatingAdd(holdingsSompi, tx.sompi)
                }
                return PricePoint(timestamp: point.timestamp, value: Double(holdingsSompi) / 100_000_000.0 * point.value)
            }
        }
        var holdingsSompi: Int64 = 0
        var next = 0
        return priceHistory.map { point in
            while next < sortedTx.count, sortedTx[next].timestamp <= point.timestamp {
                holdingsSompi = saturatingAdd(holdingsSompi, sortedTx[next].sompi)
                next += 1
            }
            let holdingsKas = Double(holdingsSompi) / 100_000_000.0
            return PricePoint(timestamp: point.timestamp, value: holdingsKas * point.value)
        }
    }

    /// Real today-only $ and % change (not all-time P&L) for the portfolio picker header's
    /// cards — the latest value-history sample minus whichever sample is closest to (but not
    /// after) 24h before it. `nil` when no sample exists that far back yet (e.g. a portfolio
    /// created today), so callers can show a neutral/no-data state instead of a wrong number.
    /// First-to-last change across a series, which for a range-scoped history IS that range's
    /// move. Used by both full-chart headers so the figure beside the big number always answers
    /// the range button the user just pressed, rather than always answering "24h".
    static func computeRangeChange(_ series: [PricePoint]) -> (amount: Double, percent: Double)? {
        // from nothing there is no percentage: "0.00%" with an up arrow said nothing had changed
        guard let first = series.first, let last = series.last, series.count >= 2, first.value > 0 else { return nil }
        let amount = last.value - first.value
        let percent = (amount / first.value) * 100.0
        return (amount, percent)
    }

    /// The last 24 hours: what it's worth now (`currentValue`, at the live price; else the history's last point) against
    /// what it was worth 24 hours ago. The one figure for the portfolio cards and the Value chart at 24 hours, so they agree.
    static func computeTodayChange(valueHistory: [PricePoint], currentValue: Double? = nil, now: Date = Date()) -> (amount: Double, percent: Double)? {
        guard let latest = currentValue ?? valueHistory.last?.value else { return nil }
        let dayAgo = now.addingTimeInterval(-86400)
        guard let basePoint = valueHistory.last(where: { $0.timestamp <= dayAgo }), basePoint.value > 0 else { return nil }
        // a series that stops well before 24 hours ago (an old saved copy) has no 24h base (audit 2026-12-06 M1)
        guard dayAgo.timeIntervalSince(basePoint.timestamp) <= 2 * 3600 else { return nil }
        let amount = latest - basePoint.value
        let percent = (amount / basePoint.value) * 100.0
        return (amount, percent)
    }
}
