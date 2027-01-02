import Foundation

enum PortfolioTransactionType: String, Codable, CaseIterable {
    case buy
    case sell
    /// KAS moved between your own addresses - sent away and brought back later, or between two
    /// wallets. A record only: it changes neither holdings nor cost basis nor profit, so marking
    /// both ends of a move as transfers keeps the portfolio right.
    case transfer
    /// Kaspa that came from, or went to, another address of the same seed phrase that the portfolio
    /// doesn't follow (owner, 2027-01-01: a move isn't a sale). It changes the holdings, and its cost
    /// goes with it: no proceeds, no profit. Written by an address import.
    case transferIn
    case transferOut

    /// Moved between your own addresses, whichever way.
    var isTransfer: Bool { self != .buy && self != .sell }

    /// Its money is part of what was paid or taken out. What moved out takes its cost along instead.
    var countsFiat: Bool { self == .buy || self == .sell || self == .transferIn }
}

/// A manually-entered investment ledger row. Deliberately not derived from on-chain address
/// activity — a wallet's tx history can't distinguish a real "buy" from an ordinary incoming
/// KaChat payment or protocol self-stash overhead. Wallet-scoped (see `PortfolioLedgerStore`) and,
/// within a wallet, further scoped to one of up to 5 user-created `Portfolio` ledgers via
/// `portfolioId`.
struct PortfolioTransaction: Identifiable, Codable, Equatable {
    let id: String
    var type: PortfolioTransactionType
    var amountSompi: Int64
    var fiatValue: Double
    var timestamp: Date
    var notes: String?
    var portfolioId: UUID
    /// The Kaspa address this row was auto-imported from via "Add Kaspa Address" — nil for manual
    /// or CSV-imported rows. Paired with `sourceTxId` purely to dedupe re-imports of the same
    /// address (re-entering it only adds transactions not already present for that address).
    var sourceAddress: String?
    /// The on-chain transaction id this row was derived from — nil for manual/CSV rows.
    var sourceTxId: String?
    /// Written for a Nextcloud portfolio sync this app no longer has; kept so saved rows
    /// round-trip unchanged. Nothing reads it.
    var updatedAt: Date? = nil
    /// The currency `fiatValue` is in (`AppCurrency.rawValue`, "usd"). Nil only on rows saved
    /// before it existed, which `PortfolioViewModel.setCurrentWallet` stamps once with the app's
    /// currency at that moment. Without it a switch from USD to EUR added dollars bought to euros
    /// held and called the sum EUR (audit 2026-11-29).
    var fiatCurrency: String? = nil

    var amountKas: Double { Double(amountSompi) / 100_000_000.0 }

    /// The Kaspa transaction this row is, shown on a row of its own (owner, 2027-01-01). Nil for one
    /// typed by hand, and for a ChangeNOW swap, whose id is the exchange's.
    var transactionId: String? { Self.transactionId(in: sourceTxId) }

    private static func transactionId(in sourceTxId: String?) -> String? {
        guard let id = sourceTxId?.split(separator: ":").last.map(String.init),
              id.count == 64, id.allSatisfy(\.isHexDigit) else { return nil }
        return id
    }

    /// `notes` without the transaction ID builds from 2026-12-04 to 2027-01-01 wrote there, alone,
    /// before the price marker, or after a kUSDT swap's words. What somebody typed stays.
    static func noteWithoutTransactionId(_ notes: String?, sourceTxId: String?) -> String? {
        guard let notes, let id = transactionId(in: sourceTxId) else { return notes }
        if notes == id { return nil }
        if notes.hasPrefix("\(id) · ") { return String(notes.dropFirst(id.count + 3)) }
        return notes == "kUSDT swap (Trestly) \(id)" ? "kUSDT swap (Trestly)" : notes
    }

    /// The currency `fiatValue` is in, nil when unknown (a legacy row not yet stamped).
    var fiatAppCurrency: AppCurrency? { fiatCurrency.flatMap(AppCurrency.init(rawValue:)) }

    /// True when `fiatValue` can be added to figures in `currency`: same currency, or not yet
    /// known (legacy rows are stamped on load, so that's only ever a moment).
    func fiatIsIn(_ currency: AppCurrency) -> Bool {
        fiatCurrency == nil || fiatCurrency == currency.rawValue
    }

    init(
        id: String,
        type: PortfolioTransactionType,
        amountSompi: Int64,
        fiatValue: Double,
        timestamp: Date,
        notes: String?,
        portfolioId: UUID,
        sourceAddress: String? = nil,
        sourceTxId: String? = nil,
        fiatCurrency: AppCurrency? = nil
    ) {
        self.id = id
        self.type = type
        self.amountSompi = amountSompi
        self.fiatValue = fiatValue
        self.timestamp = timestamp
        self.notes = notes
        self.portfolioId = portfolioId
        self.sourceAddress = sourceAddress
        self.sourceTxId = sourceTxId
        self.fiatCurrency = fiatCurrency?.rawValue
    }

    /// Rows persisted before multi-portfolio support won't have `portfolioId` in their JSON.
    /// Decode a placeholder here rather than failing the whole snapshot — `PortfolioLedgerStore`'s
    /// v1->v2 migration immediately overwrites it with the wallet's real default portfolio id.
    /// `sourceAddress`/`sourceTxId` are genuinely optional (not a migration placeholder) and
    /// simply decode to nil for any row persisted before "Add Kaspa Address" existed.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        type = try container.decode(PortfolioTransactionType.self, forKey: .type)
        amountSompi = try container.decode(Int64.self, forKey: .amountSompi)
        fiatValue = try container.decode(Double.self, forKey: .fiatValue)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        notes = try container.decodeIfPresent(String.self, forKey: .notes)
        portfolioId = try container.decodeIfPresent(UUID.self, forKey: .portfolioId) ?? UUID()
        sourceAddress = try container.decodeIfPresent(String.self, forKey: .sourceAddress)
        sourceTxId = try container.decodeIfPresent(String.self, forKey: .sourceTxId)
        notes = Self.noteWithoutTransactionId(notes, sourceTxId: sourceTxId)
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
        fiatCurrency = try container.decodeIfPresent(String.self, forKey: .fiatCurrency)
    }
}

/// One of up to 5 named, independent buy/sell ledgers a wallet can have — e.g. "Investing",
/// "Long Term" — all still tracking the same on-chain wallet/address. Only the manually-entered
/// transaction ledger and its derived P&L are separated per portfolio; nothing about the wallet
/// itself (balance, address, keys) changes based on which portfolio is active.
/// Reads a number the way a person pasted or typed it: "1,234.56" (grouping commas),
/// "1.234,56" or "1,5" (decimal-comma locales), "$ 9.60", " 12 " - all the shapes a copied
/// amount arrives in. `Double("1,234.56")` is nil, which made a pasted amount silently refuse
/// to add.
enum PortfolioNumber {
    static func parse(_ text: String) -> Double? {
        var cleaned = String(text.map(asciiCharacter))
            .filter { ($0.isASCII && $0.isNumber) || $0 == "," || $0 == "." || $0 == "-" }
        guard !cleaned.isEmpty else { return nil }
        let commas = cleaned.filter { $0 == "," }.count
        let dots = cleaned.filter { $0 == "." }.count
        if commas > 0 && dots > 0 {
            // Both present: whichever comes last is the decimal mark, the other is grouping.
            let lastComma = cleaned.lastIndex(of: ",")!
            let lastDot = cleaned.lastIndex(of: ".")!
            if lastComma > lastDot {
                cleaned = cleaned.replacingOccurrences(of: ".", with: "").replacingOccurrences(of: ",", with: ".")
            } else {
                cleaned = cleaned.replacingOccurrences(of: ",", with: "")
            }
        } else if commas > 0 {
            // Commas only: one comma followed by anything but exactly three digits is a
            // decimal comma ("1,5"); otherwise they are thousands separators ("1,234,567").
            let parts = cleaned.split(separator: ",", omittingEmptySubsequences: false)
            if commas == 1, parts.count == 2, parts[1].count != 3 {
                cleaned = cleaned.replacingOccurrences(of: ",", with: ".")
            } else {
                cleaned = cleaned.replacingOccurrences(of: ",", with: "")
            }
        } else if dots > 1 {
            // "1.234.567" - dots as grouping.
            cleaned = cleaned.replacingOccurrences(of: ".", with: "")
        }
        return Double(cleaned)
    }

    /// Digits of any script ("٣", "۳", "३") as ASCII, and the Arabic decimal and thousands marks
    /// ("٫", "٬") as "." and ",", so the rules above see one alphabet. `KaspaUnit`'s amount
    /// mapping turns every comma into a decimal point, which would break grouping here.
    private static func asciiCharacter(_ c: Character) -> Character {
        if c == "\u{066B}" { return "." }
        if c == "\u{066C}" { return "," }
        guard !c.isASCII, c.unicodeScalars.count == 1,
              c.unicodeScalars.first?.properties.numericType == .decimal,
              let value = c.wholeNumberValue else { return c }
        return Character(String(value))
    }
}

/// A network fee one of a portfolio's imported addresses paid on a transaction it sent -
/// payments and any other transaction alike. Recorded by `PortfolioAddressImporter` beside the
/// buy/sell rows and totalled on the Fees Spent card. `fiatValue` is the fee at that day's KAS
/// price, nil until that price is known (the background backfill fills it in like a row's).
struct PortfolioFeeRecord: Codable, Identifiable, Equatable {
    let txId: String
    let portfolioId: UUID
    let sourceAddress: String
    var amountSompi: Int64
    let timestamp: Date
    var fiatValue: Double?
    /// The currency `fiatValue` is in (`AppCurrency.rawValue`); nil on records saved before it
    /// existed, stamped on load like a row's (audit 2026-11-29).
    var fiatCurrency: String? = nil

    var id: String { "\(portfolioId.uuidString):\(txId):\(sourceAddress.lowercased())" }
    var amountKas: Double { Double(amountSompi) / 100_000_000.0 }
}

/// The Fees Spent card's numbers for one portfolio.
struct PortfolioFeeSummary: Equatable {
    var totalKas: Double = 0
    /// Only fees whose day's price is known; `unpricedCount` says how many are still missing.
    var totalFiat: Double = 0
    var count = 0
    var unpricedCount = 0
    /// Some priced fee is in another currency than the app's, so `totalFiat` isn't one figure
    /// and the card shows a dash instead (audit 2026-11-29).
    var fiatCurrencyMismatch = false
}

/// Realized profit and loss for one calendar year: every sell dated in that year, against the
/// cost of the KAS it sold, taken from the oldest buys first (FIFO). Buys from earlier years
/// still count as lots - only the sells are limited to the year.
struct RealizedPL: Equatable {
    var year: Int
    var proceeds: Double = 0
    var costBasis: Double = 0
    var sellCount = 0
    /// KAS those sells sold beyond every buy on record - counted at zero cost, so it adds to the
    /// gain. Usually KAS that came in from somewhere the portfolio doesn't track.
    var uncoveredKas: Double = 0
    /// Rows in the calculation whose price is still loading (they count as 0 until it lands).
    var pendingPriceCount = 0
    /// A buy or sell is recorded in another currency than the app's: the sums would mix the two,
    /// so the card shows a dash instead (audit 2026-11-29).
    var fiatCurrencyMismatch = false

    var amount: Double { proceeds - costBasis }
}

struct Portfolio: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var sortOrder: Int
    let createdAt: Date
    /// Last created, renamed or moved (`PortfolioManager.persist`); nil for the "Portfolio 1" a
    /// fresh wallet is seeded with until it is touched (`PortfolioLedgerStore.isPristineSeed`).
    var updatedAt: Date? = nil
}

/// All-time P&L, not per-lot realized/unrealized — money still held (valued at the current
/// price) plus money already taken out via sells, minus money originally put in. Correct
/// regardless of buy/sell ordering, no FIFO/average-cost lot tracking needed.
struct PortfolioSummary: Equatable {
    var holdingsKas: Double = 0
    var totalInvested: Double = 0
    var totalProceeds: Double = 0
    var currentValue: Double = 0
    var totalPL: Double = 0
    var totalPLPercent: Double = 0
    /// Lifetime cost basis per KAS across every buy (totalInvested / total KAS ever bought) —
    /// not divided by current holdings, so a sell doesn't change it. Nil with no buys yet.
    var averageBuyPriceUsd: Double?
    /// A buy or sell is recorded in another currency than the app's, so Invested, P&L, its
    /// percent and Avg. Buy Price would add two currencies together: shown as a dash instead.
    /// Holdings and Current Value don't depend on it (audit 2026-11-29).
    var fiatCurrencyMismatch = false
    /// Buys and sells whose price is still loading. They're in the holdings but not in
    /// Invested, the proceeds or Avg. Buy Price, so Invested and P&L read "—" until they land.
    var pendingPriceCount = 0
}

/// A single (timestamp, value) sample, used for both raw KAS/USD price history and the
/// derived portfolio-value-over-time series.
struct PricePoint: Equatable, Codable {
    let timestamp: Date
    let value: Double
}

/// What a chart's big number can be counted in instead, picked in the panel beside it.
/// Bitcoin is a currency CoinGecko quotes KAS in directly; the others
/// are USD-priced assets KAS is divided by (see `MarketPairService`).
enum ChartPair: String, CaseIterable, Codable {
    case bitcoin
    case voo
    case gold
    case silver

    var code: String {
        switch self {
        case .bitcoin: return "BTC"
        case .voo: return "VOO"
        case .gold: return "XAU"
        case .silver: return "XAG"
        }
    }

    /// Its row in the panel, localization keys. An app that counts in bitcoin compares against dollars.
    func name(in currency: AppCurrency) -> String {
        switch self {
        case .bitcoin: return (currency == .bitcoin ? AppCurrency.usDollar : .bitcoin).name
        case .voo: return "VOO"
        case .gold: return "Gold"
        case .silver: return "Silver"
        }
    }

    func hint(in currency: AppCurrency) -> String {
        switch self {
        case .bitcoin: return currency == .bitcoin ? "" : "Kaspa priced in bitcoin"
        case .voo: return "Shares of Vanguard's S&P 500 ETF"
        case .gold: return "Troy ounces of gold"
        case .silver: return "Troy ounces of silver"
        }
    }

    func icon(in currency: AppCurrency) -> String {
        switch self {
        case .bitcoin: return currency == .bitcoin ? "dollarsign" : "bitcoinsign"
        case .voo: return "chart.line.uptrend.xyaxis"
        case .gold, .silver: return "circle.hexagongrid.fill"
        }
    }

    var yahooSymbol: String? {
        switch self {
        case .bitcoin: return nil
        case .voo: return "VOO"
        case .gold: return "GC=F"
        case .silver: return "SI=F"
        }
    }

    /// Written after an amount: "0.0000203 oz".
    var unitSuffix: String {
        switch self {
        case .bitcoin: return ""
        case .voo: return " VOO"
        case .gold, .silver: return " oz"
        }
    }

    private static let storageKey = "kachat_chart_pair"

    /// What was last compared against, bitcoin to start with.
    static var stored: ChartPair {
        get { UserDefaults.standard.string(forKey: storageKey).flatMap(ChartPair.init) ?? .bitcoin }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: storageKey) }
    }
}

/// What a chart is counting in: the app currency (or bitcoin / US dollars when flipped to
/// the bitcoin pair), or a pair's own unit.
enum ChartUnit: Equatable {
    case currency(AppCurrency)
    case pair(ChartPair)

    var code: String {
        switch self {
        case .currency(let currency): return currency.code
        case .pair(let pair): return pair.code
        }
    }
}
