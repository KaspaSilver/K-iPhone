import Foundation

/// Fetches a Kaspa address's on-chain transaction history and converts it into Portfolio ledger
/// rows — every received transaction becomes a buy, every sent transaction becomes a sell (change
/// to the account's own addresses left out, and Kaspa moved in from an address the portfolio
/// already follows a transfer: see `direction(of:for:ownAddresses:)`), priced
/// at that day's historical KAS price. Deliberately no filtering of "real trades" vs ordinary
/// KaChat payments/protocol overhead (see `PortfolioTransaction`'s doc comment on why manual entry
/// was originally chosen) — this is an explicit, simpler alternative the user opted into. Every
/// matching transaction is imported even if its day's price couldn't be fetched — it lands with
/// `fiatValue: 0` and its note flagging it, and `PortfolioViewModel.startPriceBackfillIfNeeded()`
/// keeps retrying those prices in the background until they land.
enum PortfolioAddressImporter {
    /// Marks a `PortfolioTransaction.notes` value as "auto-imported but not yet priced" —
    /// recognized via `isPricePending` by `PortfolioTransactionsView`'s row (warning icon) and by
    /// the background price backfill, which fills the price in and takes the marker off.
    static let priceUnavailableNote = "Price loading, will fill in automatically"
    /// Sentinel written by builds before the background backfill existed. Still recognized so
    /// rows imported by an older version keep their warning icon and get backfilled too.
    static let legacyPriceUnavailableNote = "Price unavailable — set manually"

    /// True when `notes` marks a row whose price is still pending (either sentinel generation),
    /// alone or after the row's transaction ID.
    static func isPricePending(_ notes: String?) -> Bool {
        guard let notes else { return false }
        return notes.hasSuffix(priceUnavailableNote) || notes.hasSuffix(legacyPriceUnavailableNote)
    }

    /// An imported row's note is its transaction ID (owner, 2026-12-04), followed by the marker
    /// while its price is still loading.
    static func note(txId: String, pricePending: Bool) -> String {
        pricePending ? "\(txId) · \(priceUnavailableNote)" : txId
    }

    /// `notes` once the price is in: the marker gone, what came before it kept.
    static func settledNote(_ notes: String?) -> String? {
        guard var text = notes else { return nil }
        for marker in [priceUnavailableNote, legacyPriceUnavailableNote] where text.hasSuffix(marker) {
            text.removeLast(marker.count)
        }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "·").union(.whitespacesAndNewlines))
        return text.isEmpty ? nil : text
    }

    struct ImportResult {
        /// Network fees this address paid on transactions it sent (see `feeSompi(of:paidBy:)`),
        /// for the Fees Spent card. Separate from `imported`, which are buy/sell rows.
        var fees: [PortfolioFeeRecord] = []
        let imported: [PortfolioTransaction]
        /// How many of `imported` couldn't be priced synchronously — still imported with
        /// `fiatValue: 0` rather than dropped, and picked up by the background price backfill
        /// (the user can also fill any price in manually via the normal edit sheet).
        let missingPriceCount: Int
        /// Transactions this address sent whose every input is one of the account's own
        /// addresses: what reached another of them is a move, not new money. A row a portfolio
        /// already has for one of these, from another of the account's addresses, is that move
        /// arriving (`PortfolioViewModel.importAddress` makes it a transfer).
        var ownMoveTxIds: Set<String> = []
        /// False when the REST history pagination gave up partway (a page kept failing after
        /// retries) — everything fetched up to that point is still imported, and re-adding the
        /// same address later resumes via the existing txId dedupe.
        let historyComplete: Bool
    }

    enum ImportError: LocalizedError {
        case invalidAddress
        case noTransactions
        case noActivePortfolio
        case historyFetchFailed

        var errorDescription: String? {
            switch self {
            case .invalidAddress: return AppLocalization.string("That doesn't look like a valid Kaspa address.")
            case .noTransactions: return AppLocalization.string("No new transactions found for this address.")
            case .noActivePortfolio: return AppLocalization.string("No active portfolio to import into.")
            case .historyFetchFailed: return AppLocalization.string("Couldn't fetch this address's transactions. Check your connection and try again.")
            }
        }
    }

    /// Caps the REST fetch (and, indirectly, the number of unique days a single import can need
    /// prices for).
    private static let maxTransactions = 10_000
    /// Spacing between per-day historical-price fallback requests — CoinGecko's free public API
    /// rate-limits aggressively; only the backfill's fallback path pays this, since the main
    /// pricing path is now a single batched range call.
    static let priceRequestSpacingNanoseconds: UInt64 = 1_200_000_000
    /// Backoff schedule for a failing history page: retry the SAME offset with growing pauses
    /// before declaring the fetch incomplete, instead of aborting the whole import on the first
    /// hiccup like `fetchFullTransactionsPaginated` does.
    private static let pageRetryDelaysSeconds: [Double] = [0, 1, 3, 8]

    // MARK: - UTC day bucketing

    /// CoinGecko's history endpoints are UTC-day granularity, so every day key in the pricing
    /// pipeline (candidate rows, cache keys, backfill matching) is a UTC start-of-day.
    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        return calendar
    }()

    static func utcDay(for date: Date) -> Date {
        utcCalendar.startOfDay(for: date)
    }

    // MARK: - Persistent daily price cache

    /// A past day's historical price never changes, so resolved days are cached forever (per
    /// currency) — re-imports and backfill passes never re-pay a network call for a day any
    /// earlier import already priced. Same philosophy as PortfolioViewModel's persisted range
    /// caches, just keyed per day instead of per chart range.
    private static let dayKeyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()

    private static func dayCacheDefaultsKey(_ currency: AppCurrency) -> String {
        "kachat_daily_price_cache_\(currency.rawValue)"
    }

    private static func cachedDailyPrices(for days: [Date], currency: AppCurrency) -> [Date: Double] {
        let stored = UserDefaults.standard.dictionary(forKey: dayCacheDefaultsKey(currency)) as? [String: Double] ?? [:]
        var result: [Date: Double] = [:]
        for day in days {
            if let price = stored[dayKeyFormatter.string(from: day)] {
                result[day] = price
            }
        }
        return result
    }

    /// The first day any source had a price for, per currency: learnt from the all-time series
    /// (CoinGecko's last year over Gate.io's daily candles since the listing). A day before it
    /// isn't asked for again for a week: a row from then otherwise sent a request on every
    /// backfill pass, each visit, for good. A week, not for good, in case that series came back
    /// short (a Gate page that failed).
    private static func firstPricedDayKey(_ currency: AppCurrency) -> String {
        "kachat_daily_price_first_day_\(currency.rawValue)"
    }

    private static let firstPricedDayLifetime: TimeInterval = 7 * 86_400

    private static func firstPricedDay(_ currency: AppCurrency) -> Date? {
        guard let stored = UserDefaults.standard.dictionary(forKey: firstPricedDayKey(currency)),
              let day = stored["day"] as? Date, let learnt = stored["at"] as? Date,
              Date().timeIntervalSince(learnt) < firstPricedDayLifetime else { return nil }
        return day
    }

    private static func storeFirstPricedDay(_ day: Date, currency: AppCurrency) {
        UserDefaults.standard.set(["day": day, "at": Date()], forKey: firstPricedDayKey(currency))
    }

    /// CoinGecko's keyless tier serves at most the last 365 days, by range or by day.
    private static let keylessWindowDays = 365

    /// A day CoinGecko's keyless `/history` refuses: older than its year.
    static func isOutsideKeylessWindow(_ day: Date) -> Bool {
        Date().timeIntervalSince(day) > Double(keylessWindowDays - 1) * 86_400
    }

    private static func storeDailyPrices(_ prices: [Date: Double], currency: AppCurrency) {
        guard !prices.isEmpty else { return }
        let key = dayCacheDefaultsKey(currency)
        var stored = UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]
        let today = utcDay(for: Date())
        // Today's "price" is still moving — never freeze it into the forever-cache.
        for (day, price) in prices where day < today {
            stored[dayKeyFormatter.string(from: day)] = price
        }
        UserDefaults.standard.set(stored, forKey: key)
    }

    // MARK: - Batched day pricing

    /// Resolves historical prices for a set of UTC days: persistent cache first, then ONE
    /// `market_chart` range call (through `CoinGeckoService.getPriceHistory`, which carries the
    /// Retry-After-honoring 429/5xx retry) covering every still-unpriced day within CoinGecko's
    /// keyless 365-day window (the all-time series once a day is older than that) — replacing
    /// the old one-request-per-day burst that tripped the rate limit on any import with more
    /// than a handful of trading days. Days it can't cover (before any price, or the range call
    /// failed) are left unresolved for the per-day fallback / background backfill.
    static func resolveDailyPrices(for days: [Date], currency: AppCurrency) async -> [Date: Double] {
        let unique = Array(Set(days)).sorted()
        guard !unique.isEmpty else { return [:] }

        var resolved = cachedDailyPrices(for: unique, currency: currency)
        // a day before any price there is stays unpriced, with no request
        let firstKnown = firstPricedDay(currency)
        let missing = unique.filter { day in resolved[day] == nil && (firstKnown.map { day >= $0 } ?? true) }
        guard let oldestMissing = missing.first else { return resolved }

        let daysBack = max(1, Int(ceil(Date().timeIntervalSince(oldestMissing) / 86_400)) + 1)
        // Past the keyless year, the all-time series (`days: 0`): CoinGecko's year over Gate.io's
        // daily candles since the listing. A 365-day range never reached those days, so they
        // stayed "Price loading" for good and every pass asked again.
        let reachesPastWindow = daysBack > keylessWindowDays
        let points = await CoinGeckoService.shared.getPriceHistory(days: reachesPastWindow ? 0 : daysBack, currency: currency)
        guard !points.isEmpty else { return resolved }

        // One sample per UTC day: its first, which is the day's 00:00 UTC price, as daily ranges
        // and `/coins/kaspa/history` give it. Hourly ranges (90 days or fewer) used to keep the
        // last, 23:00, so the same day priced differently by how far back the import reached.
        // Today keeps its latest: it's still moving and never cached.
        let today = utcDay(for: Date())
        var byDay: [Date: Double] = [:]
        for point in points {
            let day = utcDay(for: point.timestamp)
            if day == today || byDay[day] == nil {
                byDay[day] = point.value
            }
        }
        // only a series that reached past CoinGecko's year (Gate's part came back) says where
        // prices begin
        if reachesPastWindow, let first = byDay.keys.min(), isOutsideKeylessWindow(first) {
            storeFirstPricedDay(first, currency: currency)
        }
        // Cache the WHOLE fetched range, not just the days asked for — future imports and
        // backfill passes for other addresses then price those days without any network call.
        storeDailyPrices(byDay, currency: currency)
        for day in missing {
            if let price = byDay[day] {
                resolved[day] = price
            }
        }
        return resolved
    }

    /// Per-day fallback through `/coins/kaspa/history` for days the batched range couldn't
    /// cover. Cache-first; one paced retry on failure (plus the 429 Retry-After retry inside
    /// `getHistoricalPrice` itself); successful lookups join the forever-cache.
    static func resolveDailyPriceSingle(day: Date, currency: AppCurrency) async -> Double? {
        if let cached = cachedDailyPrices(for: [day], currency: currency)[day] {
            return cached
        }
        // CoinGecko's keyless tier refuses a day past its year (error 10012) every time: asking
        // only burnt the rate limit. Those days come from the all-time series in
        // `resolveDailyPrices`, or not at all.
        if isOutsideKeylessWindow(day) { return nil }
        var price = await CoinGeckoService.shared.getHistoricalPrice(date: day, currency: currency)
        if price == nil {
            try? await Task.sleep(nanoseconds: priceRequestSpacingNanoseconds)
            price = await CoinGeckoService.shared.getHistoricalPrice(date: day, currency: currency)
        }
        if let price {
            storeDailyPrices([day: price], currency: currency)
        }
        return price
    }

    // MARK: - Resumable history fetch

    private struct HistoryFetchResult {
        let transactions: [KaspaFullTransactionResponse]
        /// False when a page kept failing after every retry — `transactions` still holds
        /// everything fetched before the failure.
        let complete: Bool
    }

    /// Same endpoint and paging as `ChatService.fetchFullTransactionsPaginated`, but a failing
    /// page retries the SAME offset on a growing backoff instead of aborting — and when the
    /// retries are exhausted, whatever was fetched so far is returned (marked incomplete) so the
    /// import can still save the rows it has.
    private static func fetchTransactionsResumable(
        address: String,
        pageSize: Int,
        maxTransactions: Int,
        onProgress: @escaping (String) -> Void
    ) async -> HistoryFetchResult {
        var all: [KaspaFullTransactionResponse] = []
        // a new transaction landing between two pages moves the last one onto the next (audit 2026-12-28: it went in twice)
        var seen = Set<String>()
        var offset = 0

        while all.count < maxTransactions {
            guard let url = await ChatService.shared.kaspaRestURL(
                path: "/addresses/\(address)/full-transactions",
                queryItems: [
                    URLQueryItem(name: "limit", value: "\(pageSize)"),
                    URLQueryItem(name: "offset", value: "\(offset)"),
                    URLQueryItem(name: "resolve_previous_outpoints", value: "light")
                ]
            ) else {
                return HistoryFetchResult(transactions: all, complete: false)
            }

            var page: [KaspaFullTransactionResponse]?
            for (attempt, delaySeconds) in pageRetryDelaysSeconds.enumerated() {
                if delaySeconds > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                }
                if Task.isCancelled {
                    return HistoryFetchResult(transactions: all, complete: false)
                }
                do {
                    let (data, response) = try await URLSession.shared.data(from: url)
                    guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                        AppLog.log("[PortfolioImport] History page at offset %d returned non-2xx (attempt %d)", offset, attempt + 1)
                        continue
                    }
                    page = try JSONDecoder().decode([KaspaFullTransactionResponse].self, from: data)
                    break
                } catch {
                    AppLog.log("[PortfolioImport] History page at offset %d failed (attempt %d): %@", offset, attempt + 1, error.localizedDescription)
                }
            }

            guard let page else {
                AppLog.log("[PortfolioImport] Giving up on offset %d after %d attempts, importing the %d transactions fetched so far", offset, pageRetryDelaysSeconds.count, all.count)
                return HistoryFetchResult(transactions: all, complete: false)
            }
            if page.isEmpty { break }
            // a block reward the chain never accepted paid nothing, nor did a payment it didn't accept (audit 2026-12-31):
            // not a ledger row (the page's full count still decides whether there is another page)
            all.append(contentsOf: page.filter { $0.belongsInHistory && $0.isAccepted != false && seen.insert($0.transactionId).inserted })
            onProgress(String(format: AppLocalization.string("Fetching transactions… (%lld)"), locale: AppLocalization.locale, Int64(all.count)))
            if page.count < pageSize { break }
            offset += pageSize
            // more than this much history: what's here goes in, and it isn't called all of it
            if all.count >= maxTransactions { return HistoryFetchResult(transactions: all, complete: false) }
        }

        return HistoryFetchResult(transactions: all, complete: true)
    }

    // MARK: - Import

    /// - Parameters:
    ///   - existingTxIds: on-chain tx ids already present (for this address) in the active
    ///     portfolio's ledger — re-importing the same address only adds transactions not in here.
    ///   - ownAddresses: every address of the account (lowercased): spending ones, hidden and
    ///     quantum too, the chatting address, the Cold Storage account's. Change sent to one of
    ///     them isn't a sale.
    ///   - trackedOwnSources: those of `ownAddresses` this portfolio already follows. Kaspa
    ///     arriving only from them was counted when it first came in, so it's a transfer here.
    static func importAddress(
        _ address: String,
        portfolioId: UUID,
        existingTxIds: Set<String>,
        existingFeeTxIds: Set<String> = [],
        ownAddresses: Set<String> = [],
        trackedOwnSources: Set<String> = [],
        currency: AppCurrency,
        onProgress: @escaping (String) -> Void
    ) async -> Result<ImportResult, ImportError> {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard KaspaAddress.isValid(trimmed) else {
            return .failure(.invalidAddress)
        }

        onProgress(AppLocalization.string("Fetching transactions…"))
        let history = await fetchTransactionsResumable(
            address: trimmed,
            pageSize: 200,
            maxTransactions: maxTransactions,
            onProgress: onProgress
        )

        struct Candidate {
            let txId: String
            let type: PortfolioTransactionType
            let amountSompi: UInt64
            let timestamp: Date
            let day: Date
        }

        struct FeeCandidate {
            let txId: String
            let sompi: UInt64
            let timestamp: Date
            let day: Date
        }

        var candidates: [Candidate] = []
        var feeCandidates: [FeeCandidate] = []
        var ownMoveTxIds: Set<String> = []
        let this = trimmed.lowercased()
        for tx in history.transactions {
            let inputAddresses = (tx.inputs ?? []).map { $0.previousOutpointAddress?.lowercased() ?? "" }
            let allInputsOwn = !inputAddresses.isEmpty
                && inputAddresses.allSatisfy { $0 == this || ownAddresses.contains($0) }
            if allInputsOwn, inputAddresses.contains(this) {
                ownMoveTxIds.insert(tx.transactionId)
            }
            // Fees first and on their own terms: a message to yourself has no buy or sell in it
            // (`direction` is nil) but it still paid a fee.
            if !existingFeeTxIds.contains(tx.transactionId),
               let blockTime = tx.blockTime,
               let fee = feeSompi(of: tx, paidBy: trimmed) {
                let timestamp = Date(timeIntervalSince1970: Double(blockTime) / 1000)
                feeCandidates.append(FeeCandidate(txId: tx.transactionId, sompi: fee, timestamp: timestamp, day: utcDay(for: timestamp)))
            }
            // No usable block time means we can't date (and therefore can't price) the row —
            // and it's already excluded from re-import if its txId is in existingTxIds.
            guard !existingTxIds.contains(tx.transactionId),
                  let blockTime = tx.blockTime,
                  let direction = Self.direction(of: tx, for: trimmed, ownAddresses: ownAddresses),
                  // more Kaspa than there is: a server's nonsense, not a ledger row
                  direction.amountSompi <= 3_000_000_000_000_000_000 else { continue }
            let timestamp = Date(timeIntervalSince1970: Double(blockTime) / 1000)
            // Arriving only from the account's own addresses, one of which this portfolio
            // already follows: that address's row left it out as change, and its cost is
            // already in here. Recorded, but as a transfer, so it isn't counted twice.
            let type: PortfolioTransactionType
            if direction.isOutgoing {
                type = .sell
            } else if allInputsOwn, inputAddresses.contains(where: { trackedOwnSources.contains($0) }) {
                type = .transfer
            } else {
                type = .buy
            }
            candidates.append(
                Candidate(txId: tx.transactionId, type: type, amountSompi: direction.amountSompi, timestamp: timestamp, day: utcDay(for: timestamp))
            )
        }

        guard !candidates.isEmpty || !feeCandidates.isEmpty else {
            return .failure(history.complete ? .noTransactions : .historyFetchFailed)
        }

        // One BATCHED pricing pass: persistent day cache + a single market_chart range call
        // (see resolveDailyPrices) — not the old paced per-day burst. Anything still unpriced
        // is imported anyway and handed to the background backfill.
        onProgress(AppLocalization.string("Fetching prices…"))
        let uniqueDays = Array(Set(candidates.map { $0.day } + feeCandidates.map { $0.day }))
        let priceByDay = await resolveDailyPrices(for: uniqueDays, currency: currency)

        // Every candidate is imported regardless of whether its day's price could be fetched —
        // a row with no price is still real ledger data (type, amount, date, source tx) that
        // shows up immediately; its price fills in as the backfill lands it.
        var imported: [PortfolioTransaction] = []
        var missingPriceCount = 0
        for candidate in candidates {
            let price = priceByDay[candidate.day]
            if price == nil { missingPriceCount += 1 }
            let amountKas = Double(candidate.amountSompi) / 100_000_000.0
            imported.append(
                PortfolioTransaction(
                    id: UUID().uuidString,
                    type: candidate.type,
                    amountSompi: Int64(candidate.amountSompi),
                    fiatValue: amountKas * (price ?? 0),
                    timestamp: candidate.timestamp,
                    notes: Self.note(txId: candidate.txId, pricePending: price == nil),
                    portfolioId: portfolioId,
                    sourceAddress: trimmed,
                    sourceTxId: candidate.txId,
                    // The day prices above are in it (audit 2026-11-29).
                    fiatCurrency: currency
                )
            )
        }

        let fees = feeCandidates.map { candidate in
            PortfolioFeeRecord(
                txId: candidate.txId,
                portfolioId: portfolioId,
                sourceAddress: trimmed,
                amountSompi: Int64(candidate.sompi),
                timestamp: candidate.timestamp,
                fiatValue: priceByDay[candidate.day].map { Double(candidate.sompi) / 100_000_000.0 * $0 },
                fiatCurrency: currency.rawValue
            )
        }

        var result = ImportResult(imported: imported, missingPriceCount: missingPriceCount, historyComplete: history.complete)
        result.fees = fees
        result.ownMoveTxIds = ownMoveTxIds
        return .success(result)
    }

    /// `tx.direction(for:)` for a ledger row, with the account's own addresses counted as
    /// change: an output to one of `ownAddresses` (lowercased) is neither the payment nor a sale.
    /// A send whose only other outputs went to them is a move, and nil. Without this, a send that
    /// paid its change to a fresh address (a quantum source, or one it emptied) recorded that
    /// change, usually the smallest output, as the sale: 990 KAS sent, a sell of 9.99. Of the rest, the first output is
    /// the payment.
    static func direction(
        of tx: KaspaFullTransactionResponse,
        for address: String,
        ownAddresses: Set<String>
    ) -> (isOutgoing: Bool, amountSompi: UInt64)? {
        let this = address.lowercased()
        let weAreSender = (tx.inputs ?? []).contains { $0.previousOutpointAddress?.lowercased() == this }
        var totalToUs: UInt64 = 0
        var totalToOthers: UInt64 = 0
        var recipientAmount: UInt64?
        for output in tx.outputs.enumerated().sorted(by: { ($0.element.index ?? $0.offset) < ($1.element.index ?? $1.offset) }).map(\.element) {
            guard let to = output.scriptPublicKeyAddress?.lowercased(), !to.isEmpty else { continue }
            if to == this {
                let (sum, overflow) = totalToUs.addingReportingOverflow(output.amount)
                if overflow { return nil }
                totalToUs = sum
            } else if ownAddresses.contains(to) {
                continue
            } else {
                let (sum, overflow) = totalToOthers.addingReportingOverflow(output.amount)
                if overflow { return nil }
                totalToOthers = sum
                // the first one: wallets put the payment first and change last, so with change going to an address
                // this account doesn't know, the smaller output was often the change, taken for the sale (audit 2026-12-20)
                if recipientAmount == nil { recipientAmount = output.amount }
            }
        }
        if weAreSender {
            return totalToOthers > 0 ? (isOutgoing: true, amountSompi: recipientAmount ?? totalToOthers) : nil
        }
        return totalToUs > 0 ? (isOutgoing: false, amountSompi: totalToUs) : nil
    }

    /// The network fee `address` paid on `tx`: everything its inputs spent minus everything its
    /// outputs paid out. Only for a transaction `address` sent - one of its coins is an input -
    /// and only when every input's amount is known (the REST API resolves them), since a
    /// missing amount would make any difference a guess. Nil otherwise, or when nothing was
    /// paid. The whole fee goes to `address`: KaChat's sends spend one address's coins.
    static func feeSompi(of tx: KaspaFullTransactionResponse, paidBy address: String) -> UInt64? {
        let inputs = tx.inputs ?? []
        guard inputs.contains(where: { $0.previousOutpointAddress == address }) else { return nil }
        var spent: UInt64 = 0
        for input in inputs {
            guard let amount = input.previousOutpointAmount else { return nil }
            spent = spent.addingSaturated(amount)
        }
        let paidOut = tx.outputs.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        // no fee is anywhere near this: a sum that ran over, or nonsense
        guard spent > paidOut, spent - paidOut <= 3_000_000_000_000_000_000 else { return nil }
        return spent - paidOut
    }
}
