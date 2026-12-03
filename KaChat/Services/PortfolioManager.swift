import Foundation

/// Manages the current wallet's list of up to 5 named `Portfolio` ledgers and which one is
/// active. A portfolio is purely a bookkeeping split of the manually-entered buy/sell ledger —
/// it never changes the wallet's real address, keys, or on-chain balance (see `Portfolio` doc
/// comment). Mirrors ColdStorageManager's per-wallet singleton/key pattern, plus a cap and an
/// "active" selector that ColdStorageManager doesn't need.
@MainActor
final class PortfolioManager: ObservableObject {
    static let shared = PortfolioManager()
    static let maxPortfolios = 5

    @Published private(set) var portfolios: [Portfolio] = []
    @Published private(set) var activePortfolioId: UUID?

    private var activeWalletAddress: String?
    /// The list as last saved, so a save can tell what changed (stamped) and what went (deleted).
    private var savedPortfolios: [Portfolio] = []

    private init() {}

    /// A portfolio's default name ("Portfolio 2"), in the in-app language (audit 2026-12-01 M9).
    nonisolated static func defaultName(_ number: Int) -> String {
        String(format: AppLocalization.string("Portfolio %lld"), Int64(number))
    }

    /// Whether `name` is the seed's name, "Portfolio 1", in any of K's languages (it's saved in
    /// the language K spoke when it was made) or as saved before it was translated.
    nonisolated static func isSeedName(_ name: String) -> Bool { seedNames.contains(name) }

    nonisolated private static let seedNames: Set<String> = {
        var names: Set<String> = ["Portfolio 1"]
        for language in Bundle.main.localizations {
            guard let path = Bundle.main.path(forResource: language, ofType: "lproj"),
                  let bundle = Bundle(path: path) else { continue }
            let format = bundle.localizedString(forKey: "Portfolio %lld", value: nil, table: nil)
            names.insert(String(format: format, Int64(1)))
        }
        return names
    }()

    /// Portfolios are scoped per wallet, same as the ledger itself. Seeds "Portfolio 1" on a
    /// wallet's first load (never after the person deleted every portfolio, owner 2026-12-01:
    /// then the list stays empty until they create one) — this is also the default portfolio pre-existing transactions get back-filled into
    /// (see `PortfolioLedgerStore`'s v1->v2 migration), so it must be resolved *before*
    /// `PortfolioViewModel.shared.setCurrentWallet` runs for the same wallet.
    func setCurrentWallet(_ walletAddress: String?) {
        let normalizedAddress = normalizeWalletAddress(walletAddress)
        guard activeWalletAddress != normalizedAddress else { return }
        activeWalletAddress = normalizedAddress

        guard let normalizedAddress else {
            portfolios = []
            activePortfolioId = nil
            return
        }

        var loaded = PortfolioLedgerStore.loadPortfolios(walletAddress: normalizedAddress)
        if loaded.isEmpty, !PortfolioLedgerStore.hasSavedPortfolioList(walletAddress: normalizedAddress) {
            let seeded = Portfolio(id: UUID(), name: Self.defaultName(1), sortOrder: 0, createdAt: Date())
            loaded = [seeded]
            PortfolioLedgerStore.savePortfolios(loaded, walletAddress: normalizedAddress)
        }
        // Tie-broken by createdAt: `sortOrder` was never renumbered after a delete, so older
        // installs can hold duplicates (delete the middle of three, add another, and the new one
        // is handed a sortOrder the survivor already has). Swift's sort is not stable, so equal
        // keys alone let two cards swap places between launches.
        portfolios = Self.normalizingSortOrder(loaded.sorted {
            $0.sortOrder == $1.sortOrder ? $0.createdAt < $1.createdAt : $0.sortOrder < $1.sortOrder
        })
        savedPortfolios = portfolios

        let storedActiveId = PortfolioLedgerStore.loadActivePortfolioId(walletAddress: normalizedAddress)
        activePortfolioId = (storedActiveId.flatMap { id in portfolios.contains { $0.id == id } ? id : nil })
            ?? portfolios.first?.id
    }

    private func normalizeWalletAddress(_ walletAddress: String?) -> String? {
        guard let walletAddress = walletAddress?.trimmingCharacters(in: .whitespacesAndNewlines),
              !walletAddress.isEmpty else {
            return nil
        }
        return walletAddress.lowercased()
    }

    // MARK: - CRUD

    /// Rewrites `sortOrder` to match array position. Called after every mutation so the stored
    /// order is always 0..<count with no gaps and no duplicates.
    private static func normalizingSortOrder(_ list: [Portfolio]) -> [Portfolio] {
        list.enumerated().map { index, portfolio in
            var updated = portfolio
            updated.sortOrder = index
            return updated
        }
    }

    /// `makeActive: false` adds it without switching to it (a CSV import naming a new portfolio).
    @discardableResult
    /// The untouched "Portfolio 1" a wallet starts with, when it has none - saved unstamped like
    /// the seed in `setCurrentWallet`, so it still counts as pristine and a CSV that names its
    /// portfolio renames it instead of adding a second one beside it.
    func seedDefaultPortfolioIfEmpty() {
        guard portfolios.isEmpty, let wallet = activeWalletAddress else { return }
        let seeded = Portfolio(id: UUID(), name: Self.defaultName(1), sortOrder: 0, createdAt: Date())
        portfolios = [seeded]
        savedPortfolios = portfolios
        PortfolioLedgerStore.savePortfolios(portfolios, walletAddress: wallet)
        setActivePortfolio(seeded.id)
    }

    func addPortfolio(name: String, makeActive: Bool = true) -> Portfolio? {
        guard portfolios.count < Self.maxPortfolios else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? Self.defaultName(portfolios.count + 1) : trimmed
        let portfolio = Portfolio(id: UUID(), name: resolved, sortOrder: portfolios.count, createdAt: Date())
        portfolios = Self.normalizingSortOrder(portfolios + [portfolio])
        persist()
        if makeActive { setActivePortfolio(portfolio.id) }
        return portfolio
    }

    /// Moves cards to match a drag-and-drop reorder. `orderedIds` must be a permutation of the
    /// current list; anything else is ignored rather than partially applied.
    func reorderPortfolios(_ orderedIds: [UUID]) {
        guard Set(orderedIds) == Set(portfolios.map(\.id)), orderedIds.count == portfolios.count else { return }
        let byId = Dictionary(portfolios.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        portfolios = Self.normalizingSortOrder(orderedIds.compactMap { byId[$0] })
        persist()
    }

    func renamePortfolio(_ id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = portfolios.firstIndex(where: { $0.id == id }) else { return }
        portfolios[idx].name = trimmed
        persist()
    }

    /// Deletes a portfolio and its own ledger rows. The last one can go too (owner, 2026-12-01):
    /// the list is then empty, and Portfolio's + asks for a new one first.
    func deletePortfolio(_ id: UUID) {
        guard portfolios.contains(where: { $0.id == id }) else { return }
        portfolios = Self.normalizingSortOrder(portfolios.filter { $0.id != id })
        persist()
        PortfolioLedgerStore.deleteTransactions(portfolioId: id, walletAddress: activeWalletAddress)
        // The view model holds every portfolio's rows (and fees) in memory and saves them all;
        // without this its next save restored the deleted portfolio's.
        PortfolioViewModel.shared.forgetPortfolio(id)
        if activePortfolioId == id {
            setActivePortfolio(portfolios.first?.id)
        }
    }

    func setActivePortfolio(_ id: UUID?) {
        guard id == nil || portfolios.contains(where: { $0.id == id }) else { return }
        activePortfolioId = id
        PortfolioLedgerStore.saveActivePortfolioId(id, walletAddress: activeWalletAddress)
    }

    /// Saves the list: anything added, renamed or moved is stamped (so a touched "Portfolio 1"
    /// is no longer the untouched seed, `PortfolioLedgerStore.isPristineSeed`). Portfolios stay on
    /// the phone: KaChat's Nextcloud backs up contacts only (NEXTCLOUD_SYNC.md).
    private func persist() {
        let stamped = PortfolioLedgerStore.stamped(previous: savedPortfolios, current: portfolios, now: Date()) { $0.updatedAt = $1 }
        if stamped != portfolios { portfolios = stamped }
        PortfolioLedgerStore.savePortfolios(portfolios, walletAddress: activeWalletAddress)
        savedPortfolios = portfolios
    }

    /// Permanently deletes this wallet's portfolio list (and, via the ledger store, every
    /// portfolio's transactions), used when a saved account is removed from the device entirely.
    /// Mirrors ColdStorageManager.clearAllLocalData.
    func clearAllLocalData() {
        PortfolioLedgerStore.clearAllLocalData(walletAddress: activeWalletAddress)
        portfolios = []
        savedPortfolios = []
        activePortfolioId = nil
    }
}
