import Foundation

/// Fetches a Kaspa address's on-chain transaction history and converts it into Portfolio ledger
/// rows — every received transaction becomes a buy, every sent transaction becomes a sell, and Kaspa
/// moved between addresses of one seed phrase a transfer (see `parts(of:for:followed:own:)`), priced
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
    /// alone or after what somebody wrote.
    static func isPricePending(_ notes: String?) -> Bool {
        guard let notes else { return false }
        return notes.hasSuffix(priceUnavailableNote) || notes.hasSuffix(legacyPriceUnavailableNote)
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
        /// Rows already in the portfolio that say something else now: recorded wrong by an older
        /// build, or the other end of a move between this address and one imported before it.
        var corrections: [Correction] = []
        /// Fees an older build gave whole to one of several addresses that paid: its own part.
        var feeCorrections: [FeeCorrection] = []
        /// False when the REST history pagination gave up partway (a page kept failing after
        /// retries) — everything fetched up to that point is still imported, and re-adding the
        /// same address later resumes via the existing txId dedupe.
        let historyComplete: Bool
    }

    struct Correction {
        let txId: String
        /// The address the row was imported from, lowercased.
        let address: String
        /// What the row says, and what it should.
        let held: HeldRow
        let right: HeldRow
        /// An older build's mistake. False for a move whose other end was just imported.
        let isMistake: Bool
    }

    struct FeeCorrection {
        let txId: String
        let address: String
        let held: Int64
        let right: Int64
    }

    /// A row the portfolio has of one address in one transaction.
    struct HeldRow: Equatable {
        let type: PortfolioTransactionType
        let sompi: Int64

        init(type: PortfolioTransactionType, sompi: Int64) {
            self.type = type
            self.sompi = sompi
        }

        fileprivate init(traded: Int64) { self.init(type: traded < 0 ? .sell : .buy, sompi: abs(traded)) }
        fileprivate init(moved: Int64) { self.init(type: moved < 0 ? .transferOut : .transferIn, sompi: abs(moved)) }

        /// As it counts in the holdings: what left is negative, a plain transfer nothing.
        fileprivate var signed: Int64 {
            switch type {
            case .buy, .transferIn: return sompi
            case .sell, .transferOut: return -sompi
            case .transfer: return 0
            }
        }
    }

    /// What the portfolio already has of one address in one transaction: its rows, none of them with
    /// only its fee recorded.
    typealias FollowedRows = [String: [String: [HeldRow]]]

    /// What one transaction did to one address, what left it negative.
    struct Parts: Equatable {
        /// Bought or sold: to or from somebody else.
        var traded: Int64 = 0
        /// To or from another address of its own seed phrase that the portfolio doesn't follow.
        var moved: Int64 = 0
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
    ///   - swapTxIds: on-chain tx ids the portfolio already has as a swap, which aren't bought or
    ///     sold a second time.
    ///   - existingFees: the fees the portfolio already has, by tx id, then address (lowercased).
    ///   - followedRows: what the portfolio already has, by tx id, then address (lowercased).
    ///     An address is followed in a transaction when it's in there.
    ///   - seeds: the addresses (lowercased) of each seed phrase this account knows: Kaspa moved
    ///     between two of one seed phrase is a transfer.
    static func importAddress(
        _ address: String,
        portfolioId: UUID,
        swapTxIds: Set<String>,
        existingFees: [String: [String: Int64]] = [:],
        followedRows: FollowedRows = [:],
        seeds: [Set<String>] = [],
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
            let address: String
            let row: HeldRow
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
        var corrections: [Correction] = []
        var feeCorrections: [FeeCorrection] = []
        let this = trimmed.lowercased()
        for tx in history.transactions {
            let held = followedRows[tx.transactionId] ?? [:]
            let followed = Set(held.keys).union([this])
            // Fees first and on their own terms: a message to yourself has no buy or sell in it
            // but it still paid a fee.
            let heldFees = existingFees[tx.transactionId] ?? [:]
            if heldFees[this] == nil,
               let blockTime = tx.blockTime,
               let fee = feeSompi(of: tx, paidBy: this) {
                let timestamp = Date(timeIntervalSince1970: Double(blockTime) / 1000)
                feeCandidates.append(FeeCandidate(txId: tx.transactionId, sompi: fee, timestamp: timestamp, day: utcDay(for: timestamp)))
            }
            // an older build gave the whole fee to one of several who paid it
            for (source, held) in heldFees {
                guard let share = feeSompi(of: tx, paidBy: source), Int64(share) != held,
                      held == Int64(feeShares(of: tx).values.reduce(0, +)) else { continue }
                feeCorrections.append(FeeCorrection(txId: tx.transactionId, address: source, held: held, right: Int64(share)))
            }
            for source in followed.sorted() {
                let rows = held[source] ?? []
                let own = seeds.first { $0.contains(source) } ?? []
                let right = parts(of: tx, for: source, followed: followed, own: own)
                // what of it has no row yet
                var missing = right
                var plainTransfer: UInt64?
                if rows.isEmpty {
                    if source == this {
                        // From an address this portfolio follows too: its cost is already in here.
                        // Recorded, but as a transfer that changes nothing, so it isn't counted twice.
                        if right == Parts(), !swapTxIds.contains(tx.transactionId) { plainTransfer = received(by: this, in: tx) }
                    } else if held[this] != nil || parts(of: tx, for: source, followed: Set(held.keys), own: own) != Parts() {
                        // its row was deleted by hand; else it had nothing of this until this address came in
                        missing = Parts()
                    }
                } else if rows.count == 1, rows[0].type == .transfer, right.traded == 0, right.moved != 0, abs(right.moved) == rows[0].sompi {
                    // Marked a transfer by hand, when that was the only kind there was: it says which way now.
                    corrections.append(Correction(txId: tx.transactionId, address: source, held: rows[0], right: HeldRow(moved: right.moved), isMistake: false))
                    missing = Parts()
                } else {
                    let trade = rows.first { !$0.type.isTransfer }
                    let move = rows.first { $0.type == .transferIn || $0.type == .transferOut }
                    let before = [parts(of: tx, for: source, followed: followed.subtracting([this]), own: own),
                                  parts(of: tx, for: source, followed: [], own: own)]
                    if trade != nil { missing.traded = 0 }
                    if move != nil { missing.moved = 0 }
                    var changedByHand = false
                    // older builds split a sale between its payers before the fee, and rounded
                    let slack = 1_000 + Int64(min(feeShares(of: tx).values.reduce(0, +), 1_000_000))
                    for row in [trade, move].compactMap({ $0 }) {
                        let isMove = row.type.isTransfer
                        let now = isMove ? right.moved : right.traded
                        guard row.signed != now else { continue }
                        // the same but for how an older build rounded it
                        let isRounding = now != 0 && abs(row.signed - now) <= slack
                        // as it was before this address came in, or with the address on its own
                        let wasRight = before.contains { row.signed == (isMove ? $0.moved : $0.traded) }
                        // everything that left it or came in, a move or not
                        let isWhole = ([right] + before).contains { row.signed == $0.traded + $0.moved }
                        guard wasRight || isWhole || isRounding
                                || olderEntries(of: tx, for: source, seeds: seeds).contains(where: { abs(row.signed - $0) <= slack }) else {
                            changedByHand = true
                            continue
                        }
                        var fixed = HeldRow(type: .transfer, sompi: row.sompi)
                        if isMove ? right.moved != 0 : right.traded != 0 {
                            fixed = isMove ? HeldRow(moved: right.moved) : HeldRow(traded: right.traded)
                        } else if isMove, missing.traded != 0 {
                            fixed = HeldRow(traded: missing.traded)
                            missing.traded = 0
                        } else if !isMove, missing.moved != 0 {
                            fixed = HeldRow(moved: missing.moved)
                            missing.moved = 0
                        }
                        corrections.append(Correction(txId: tx.transactionId, address: source, held: row, right: fixed, isMistake: !wasRight && !isRounding))
                    }
                    if changedByHand { missing = Parts() }
                    // with a transfer that counts for nothing there, only what this address coming in made of it
                    if rows.contains(where: { $0.type == .transfer }) {
                        if held[this] != nil || before[0].traded != 0 { missing.traded = 0 }
                        if held[this] != nil || before[0].moved != 0 { missing.moved = 0 }
                    }
                }
                if swapTxIds.contains(tx.transactionId) { missing.traded = 0 }
                // No usable block time means we can't date (and therefore can't price) the row.
                guard let blockTime = tx.blockTime else { continue }
                var new: [HeldRow] = []
                if missing.traded != 0 { new.append(HeldRow(traded: missing.traded)) }
                if missing.moved != 0 { new.append(HeldRow(moved: missing.moved)) }
                if let plainTransfer { new.append(HeldRow(type: .transfer, sompi: Int64(plainTransfer))) }
                let timestamp = Date(timeIntervalSince1970: Double(blockTime) / 1000)
                for row in new {
                    candidates.append(Candidate(txId: tx.transactionId, address: source == this ? trimmed : source,
                                                row: row, timestamp: timestamp, day: utcDay(for: timestamp)))
                }
            }
        }

        guard !candidates.isEmpty || !feeCandidates.isEmpty || !corrections.isEmpty || !feeCorrections.isEmpty else {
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
            let amountKas = Double(candidate.row.sompi) / 100_000_000.0
            imported.append(
                PortfolioTransaction(
                    id: UUID().uuidString,
                    type: candidate.row.type,
                    amountSompi: candidate.row.sompi,
                    fiatValue: amountKas * (price ?? 0),
                    timestamp: candidate.timestamp,
                    notes: price == nil ? priceUnavailableNote : nil,
                    portfolioId: portfolioId,
                    sourceAddress: candidate.address,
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
        result.corrections = corrections
        result.feeCorrections = feeCorrections
        return .success(result)
    }

    /// More Kaspa than there is: a server's nonsense, not a ledger row.
    private static let mostSompi: UInt64 = 3_000_000_000_000_000_000

    /// What `tx` did to `address`: what left it (negative, the network fee not in it) or what it
    /// gained, by whether the other side is an address of its own seed phrase (`own`, lowercased:
    /// a transfer, not a sale; owner, 2027-01-01) or somebody else. `followed` are the addresses the portfolio has in
    /// this transaction (lowercased): Kaspa moved between them never left the portfolio. Kaspa sent
    /// anywhere else did, one of the account's own addresses too, and comes back in when that address
    /// is imported. So what a portfolio holds is always what its addresses hold, and their fees
    /// (owner, 2027-01-01: 4,506 KAS moved to quantum-protected addresses nobody imported stayed in).
    ///
    /// It's what left, never an output's amount: a kUSDT swap spends Trestly's pool, whose first output
    /// is the whole pool going back to itself, and change can go to another address.
    ///
    /// When several of the followed addresses paid for it (Multi Send), each has its own part: by what
    /// it put in less what came back to it, so the parts always add up to the whole.
    static func parts(of tx: KaspaFullTransactionResponse, for address: String, followed: Set<String>, own: Set<String>) -> Parts {
        let this = address.lowercased()
        let ours = followed.union([this])
        var net: [String: Int64] = [:]
        var inputTotal: UInt64 = 0, outputTotal: UInt64 = 0, toOthers: UInt64 = 0, toOwn: UInt64 = 0
        // what the seed phrase's other addresses, not followed here, gained of it
        var ownNet: Int64 = 0
        var amountsKnown = true, othersPaidToo = false, isPayer = false, wePaid = false
        for input in tx.inputs ?? [] {
            let from = input.previousOutpointAddress?.lowercased() ?? ""
            if !from.isEmpty, !ours.contains(from) { othersPaidToo = true }
            if from.isEmpty || input.previousOutpointAmount == nil { amountsKnown = false }
            if from == this { isPayer = true }
            inputTotal = inputTotal.addingSaturated(input.previousOutpointAmount ?? 0)
            guard inputTotal <= mostSompi else { return Parts() }
            if ours.contains(from) {
                wePaid = true
                net[from, default: 0] -= Int64(input.previousOutpointAmount ?? 0)
            } else if own.contains(from) {
                ownNet -= Int64(input.previousOutpointAmount ?? 0)
            }
        }
        for output in tx.outputs {
            outputTotal = outputTotal.addingSaturated(output.amount)
            guard outputTotal <= mostSompi else { return Parts() }
            let to = output.scriptPublicKeyAddress?.lowercased() ?? ""
            if ours.contains(to) {
                net[to, default: 0] += Int64(output.amount)
            } else {
                toOthers += output.amount
                if own.contains(to) {
                    toOwn += output.amount
                    ownNet += Int64(output.amount)
                }
            }
        }
        if wePaid, !othersPaidToo, !amountsKnown {
            // What was put in isn't all known, but everyone who paid is ours as far as it says: what
            // was paid out, all of it for whoever paid.
            return isPayer ? Parts(traded: -Int64(toOthers - toOwn), moved: -Int64(toOwn)) : Parts()
        }
        // each payer's part of the fee is kept apart (`PortfolioFeeRecord`), not in the sale
        for (payer, fee) in feeShares(of: tx) {
            if ours.contains(payer) { net[payer, default: 0] += Int64(fee) } else if own.contains(payer) { ownNet += Int64(fee) }
        }

        let whole = net.values.reduce(0, +)
        guard whole != 0 else { return Parts() }
        let weights = net.filter { whole < 0 ? $0.value < 0 : $0.value > 0 }.mapValues(\.magnitude)
        // none of it is this address's
        guard let mine = weights[this] else { return Parts() }
        let total = weights.values.reduce(0, +)
        func share(_ weight: UInt64) -> UInt64 { total.dividingFullWidth(whole.magnitude.multipliedFullWidth(by: weight)).quotient }
        // what rounding down leaves over goes to one of them, the same one each time
        let part = weights.keys.min() == this
            ? whole.magnitude - weights.filter { $0.key != this }.values.reduce(0) { $0 + share($1) }
            : share(mine)
        // of the whole, what the seed phrase's other addresses took (or gave): theirs first, the rest is a trade
        let movedWhole = min(UInt64(max(whole < 0 ? ownNet : -ownNet, 0)), whole.magnitude)
        let moved = whole.magnitude.dividingFullWidth(part.multipliedFullWidth(by: movedWhole)).quotient
        let sign: Int64 = whole < 0 ? -1 : 1
        return Parts(traded: sign * Int64(part - moved), moved: sign * Int64(moved))
    }

    /// Everything `address` (lowercased) was paid in a transaction it paid nothing into.
    private static func received(by address: String, in tx: KaspaFullTransactionResponse) -> UInt64? {
        guard !(tx.inputs ?? []).contains(where: { $0.previousOutpointAddress?.lowercased() == address }) else { return nil }
        let sum = tx.outputs.filter { $0.scriptPublicKeyAddress?.lowercased() == address }
            .reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        return sum > 0 && sum <= mostSompi ? sum : nil
    }

    /// What older builds may have recorded for `address`: everything that left it or came in, a move
    /// or not; the same with all of the account's addresses taken for followed; or the first output to
    /// somebody else or the smallest, the account's own addresses left out or not.
    private static func olderEntries(of tx: KaspaFullTransactionResponse, for address: String, seeds: [Set<String>]) -> Set<Int64> {
        let this = address.lowercased()
        let ownAddresses = seeds.reduce(into: Set<String>()) { $0.formUnion($1) }
        var entries = Set([ownAddresses, []].map { parts(of: tx, for: this, followed: $0, own: []).traded })
        if let received = received(by: this, in: tx) {
            entries.insert(Int64(received))
            return entries
        }
        let outputs = tx.outputs.enumerated()
            .sorted { ($0.element.index ?? $0.offset) < ($1.element.index ?? $1.offset) }
            .map(\.element)
        for leftOut in [ownAddresses.union([this]), [this]] {
            let amounts = outputs.filter { !leftOut.contains($0.scriptPublicKeyAddress?.lowercased() ?? this) }.map(\.amount)
            entries.formUnion([amounts.first, amounts.min()].compactMap { $0.flatMap { Int64(exactly: $0) }.map { -$0 } })
        }
        return entries
    }

    /// The network fee of `tx`, everything put in less everything paid out, by who paid for it
    /// (lowercased): each its part by what it put in, adding up to all of it. Empty unless every
    /// input's amount is known (the REST API resolves them): a missing one would make it a guess.
    private static func feeShares(of tx: KaspaFullTransactionResponse) -> [String: UInt64] {
        var spent: [String: UInt64] = [:]
        var total: UInt64 = 0
        for input in tx.inputs ?? [] {
            guard let amount = input.previousOutpointAmount else { return [:] }
            total = total.addingSaturated(amount)
            // no fee is anywhere near this: a sum that ran over, or nonsense
            guard total <= mostSompi else { return [:] }
            spent[input.previousOutpointAddress?.lowercased() ?? "", default: 0] += amount
        }
        let paidOut = tx.outputs.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        guard total > paidOut else { return [:] }
        let fee = total - paidOut
        // At least 1 sompi each: its fee is how K knows an address paid for it when it has no row there.
        // The one that put in the most has the rest.
        guard let most = spent.max(by: { ($0.value, $1.key) < ($1.value, $0.key) })?.key, fee >= UInt64(spent.count) else { return [:] }
        var shares = spent.mapValues { max(1, total.dividingFullWidth(fee.multipliedFullWidth(by: $0)).quotient) }
        shares[most] = nil
        shares[most] = fee - shares.values.reduce(0, +)
        return shares
    }

    /// The network fee `address` (lowercased) paid on `tx`: its own part when others paid for it too, so a
    /// swap isn't charged for the pool's. Nil when it paid none.
    static func feeSompi(of tx: KaspaFullTransactionResponse, paidBy address: String) -> UInt64? {
        feeShares(of: tx)[address].flatMap { $0 > 0 ? $0 : nil }
    }
}
