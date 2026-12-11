import SwiftUI

/// One on-chain transaction, ready to become a portfolio ledger row.
///
/// Built from a `KaspaFullTransactionResponse` plus the address it was viewed under, so the same
/// sheet serves cold-storage history, spending-address history and the chatting address without
/// any of them knowing what a portfolio row looks like.
struct PortfolioCandidateTransaction: Identifiable, Equatable {
    let txId: String
    let address: String
    let amountKas: Double
    let isOutgoing: Bool
    let timestamp: Date
    /// What the row is recorded under, so adding it again warns: the txid, or for a swap
    /// `PortfolioViewModel.swapSourceTxId(id)` (the same key the swap screens always used).
    var sourceTxId: String
    /// A swap from Buy/Sell History (owner, 2026-12-01: the same two steps as a transaction):
    /// its type, its price when the other coin was dollars in the app's currency, and its note.
    var isSwap = false
    var presetType: PortfolioTransactionType?
    var presetPricePerKas: Double?
    var presetPriceCurrency: AppCurrency?
    var presetNotes: String?
    /// Other keys the same money may already be recorded under, checked for duplicates too
    /// (audit 2026-12-01-2 M11): for a swap, its Kaspa transaction ids (a Trestly trade's id, a
    /// ChangeNOW sale's deposit K paid), which an add from the address's history records.
    var otherKeys: [String] = []

    var id: String { txId }

    /// Nil when the transaction has no side involving `address` we can price - a pure internal
    /// move, or a shape `direction(for:)` cannot read.
    init?(transaction: KaspaFullTransactionResponse, address: String) {
        guard let info = transaction.direction(for: address) else { return nil }
        self.init(transaction: transaction, address: address, isOutgoing: info.isOutgoing, amountSompi: info.amountSompi)
    }

    /// The amount and direction its history row shows: change to the wallet's other addresses left out.
    init(transaction: KaspaFullTransactionResponse, address: String, isOutgoing: Bool, amountSompi: UInt64) {
        txId = transaction.transactionId
        self.address = address
        amountKas = Double(amountSompi) / 100_000_000.0
        self.isOutgoing = isOutgoing
        // A transaction with no block time yet is still in the mempool; "now" is the honest
        // stand-in and the date is editable anyway.
        timestamp = transaction.blockTime.map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? Date()
        sourceTxId = transaction.transactionId
    }

    /// A ChangeNOW or Trestly swap. `shownId` is what the Transaction section shows (ChangeNOW's
    /// exchange id, or the Trestly trade's Kaspa txid).
    init(swapId: String, shownId: String, address: String, amountKas: Double, type: PortfolioTransactionType,
         timestamp: Date, pricePerKas: Double?, priceCurrency: AppCurrency?, notes: String, otherKeys: [String] = []) {
        txId = shownId
        self.address = address
        self.amountKas = amountKas
        isOutgoing = type == .sell
        self.timestamp = timestamp
        sourceTxId = PortfolioViewModel.swapSourceTxId(swapId)
        isSwap = true
        presetType = type
        presetPricePerKas = pricePerKas
        presetPriceCurrency = priceCurrency
        presetNotes = notes
        let ownKey = sourceTxId
        self.otherKeys = otherKeys.filter { $0 != ownKey }
    }
}

/// Adds an on-chain transaction to a portfolio: pick the portfolio, then check over what is
/// being recorded, then confirm.
///
/// Two steps rather than one long form. The portfolio is the decision that changes what
/// everything else means, and a medium detent cannot hold a picker AND five fields without
/// becoming a scroll. Presented as a full sheet (owner, 2026-12-01) from every history and Buy/Sell
/// History.
struct AddToPortfolioSheet: View {
    let candidate: PortfolioCandidateTransaction
    /// Called after a successful add, so the caller can show its own confirmation.
    var onAdded: ((Portfolio) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var settingsViewModel: SettingsViewModel
    @ObservedObject private var portfolioManager = PortfolioManager.shared
    @ObservedObject private var viewModel = PortfolioViewModel.shared

    private enum Step { case choosePortfolio, editDetails }
    @State private var step: Step = .choosePortfolio
    @State private var selected: Portfolio?
    /// With no portfolio (every one deleted, owner 2026-12-01) step 1 makes one first.
    @State private var newPortfolioName = PortfolioManager.defaultName(1)

    @State private var type: PortfolioTransactionType = .buy
    @State private var amountText = ""
    @State private var priceText = ""
    @State private var date = Date()
    @State private var notes = ""
    @State private var isLookingUpPrice = false
    @State private var alreadyInPortfolio = false
    /// Every key this transaction may already be in a portfolio under: its own, the swap's Kaspa
    /// transactions, and for a plain transaction the Buy/Sell History swap it belongs to (M11).
    /// Worked out once, as the sheet opens.
    @State private var duplicateKeys: [String] = []
    // Set on the first Add tap, so a second tap before the sheet closes adds nothing.
    @State private var isSaving = false
    /// The row couldn't be saved (Portfolio's file unreadable): said here, the sheet left open (audit 2026-12-10-7).
    @State private var saveError: String?

    private var currency: AppCurrency { settingsViewModel.settings.currency }

    private var amount: Double? { Self.number(from: amountText) }
    private var pricePerKas: Double? { Self.number(from: priceText) }
    private var totalValue: Double? {
        guard let amount, let pricePerKas else { return nil }
        return amount * pricePerKas
    }

    var body: some View {
        NavigationStack {
            Group {
                switch step {
                case .choosePortfolio: choosePortfolio
                case .editDetails: editDetails
                }
            }
            .navigationTitle(step == .choosePortfolio ? "Add to Portfolio" : "Transaction Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if step == .editDetails {
                        Button("Back") { withAnimation { step = .choosePortfolio } }
                    } else {
                        Button("Cancel") { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if step == .editDetails {
                        Button("Confirm") { confirm() }
                            .fontWeight(.semibold)
                            .disabled(amount == nil || amount == 0 || isSaving
                                      || amount.flatMap(PortfolioViewModel.sompi(fromKas:)) == nil)
                    }
                }
            }
        }
        .panelNotice("Not Saved", $saveError)
        // A full sheet everywhere it opens (owner, 2026-12-01): the details step is a whole form.
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .onAppear {
            duplicateKeys = allDuplicateKeys()
            prefill()
        }
    }

    // MARK: - Step 1

    private var choosePortfolio: some View {
        List {
            if portfolioManager.portfolios.isEmpty {
                createFirstPortfolio
            } else {
                portfolioChoices
            }
        }
    }

    /// No portfolio yet: name one, and the details step opens on it.
    private var createFirstPortfolio: some View {
        let trimmed = newPortfolioName.trimmingCharacters(in: .whitespacesAndNewlines)
        return Section {
            TextField("Portfolio Name", text: $newPortfolioName)
            Button {
                guard let made = portfolioManager.addPortfolio(name: trimmed) else { return }
                Haptics.impact(.light)
                selected = made
                checkForDuplicate(in: made)
                withAnimation { step = .editDetails }
            } label: {
                Text("Create Portfolio").fontWeight(.semibold)
            }
            .disabled(trimmed.isEmpty)
        } header: {
            Text("Create a Portfolio")
        } footer: {
            Text("You don't have a portfolio yet. Create one to add transactions to it.")
        }
    }

    private var portfolioChoices: some View {
            Section {
                ForEach(portfolioManager.portfolios) { portfolio in
                    Button {
                        Haptics.impact(.light)
                        selected = portfolio
                        checkForDuplicate(in: portfolio)
                        withAnimation { step = .editDetails }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(portfolio.name)
                                    .font(.body)
                                    .foregroundColor(.primary)
                                // Flagged here, not only after selecting: the point of the
                                // warning is to be seen while the choice is still being made.
                                if duplicatePortfolioIds.contains(portfolio.id) {
                                    Label("Already added", systemImage: "exclamationmark.triangle.fill")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundColor(.orange)
                                } else if portfolio.id == portfolioManager.activePortfolioId {
                                    Text("Current")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundColor(.accentColor)
                                }
                            }
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.secondary)
                        }
                        // Under `.buttonStyle(.plain)` only the DRAWN content is hit-testable, so
                        // the gap the Spacer opens up - most of the row - swallowed taps and only
                        // the name itself worked. This makes the whole row the target.
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("Which portfolio?")
            } footer: {
                Text(summaryLine)
            }
    }

    /// What is about to be recorded, so the choice is made with the transaction in view.
    private var summaryLine: String {
        let direction = candidate.isOutgoing ? "Sent" : "Received"
        return "\(direction) \(PortfolioFormat.kas(candidate.amountKas)) on "
            + candidate.timestamp.formatted(date: .abbreviated, time: .shortened)
    }

    // MARK: - Step 2

    private var editDetails: some View {
        Form {
            if alreadyInPortfolio {
                Section {
                    Label(
                        "This transaction is already in \(selected?.name ?? AppLocalization.string("this portfolio")). Adding it again will double-count it.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.footnote)
                    .foregroundColor(.orange)
                }
            }

            Section("Type") {
                Picker("Type", selection: $type) {
                    Text("Buy").tag(PortfolioTransactionType.buy)
                    Text("Sell").tag(PortfolioTransactionType.sell)
                    Text("Transfer").tag(PortfolioTransactionType.transfer)
                }
                .pickerStyle(.segmented)
            }

            Section("Amount and price") {
                LabeledContent("Amount") {
                    TextField("0", text: $amountText.groupedAmount)
                        .keyboardType(.decimalPad)
                        .numericKeyboardDoneButton()
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("Price per KAS") {
                    HStack(spacing: 6) {
                        if isLookingUpPrice { ProgressView().controlSize(.mini) }
                        TextField("0", text: $priceText.groupedAmount)
                            .keyboardType(.decimalPad)
                            .numericKeyboardDoneButton()
                            .multilineTextAlignment(.trailing)
                    }
                }
                if let totalValue {
                    LabeledContent("Total") {
                        Text(PortfolioFormat.currency(totalValue, currency))
                            .foregroundColor(.secondary)
                    }
                }
            }

            Section("Date") {
                DatePicker("Date", selection: $date, displayedComponents: [.date, .hourAndMinute])
            }

            Section("Note") {
                TextField("Optional", text: $notes, axis: .vertical)
                    .lineLimit(1...3)
            }

            Section {
                Text(candidate.txId)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } header: {
                Text(candidate.isSwap ? "Swap" : "Transaction")
            } footer: {
                // Recording the txid is what lets a later add of the same transaction warn
                // instead of silently double-counting it.
                Text("Recorded with the row, so this transaction is recognised if you add it again.")
            }
        }
    }

    // MARK: - Behaviour

    private func prefill() {
        guard amountText.isEmpty else { return }
        amountText = Self.trimmed(candidate.amountKas)
        // Money leaving the address is a sale, money arriving is a buy. Both are editable: a
        // move between your own addresses is a Transfer, and only you know which it was.
        type = candidate.presetType ?? (candidate.isOutgoing ? .sell : .buy)
        date = candidate.timestamp
        // a swap's own note, else the transaction ID, as Import Address writes it (owner, 2026-12-04)
        notes = candidate.presetNotes ?? candidate.txId
        selected = portfolioManager.portfolios.first { $0.id == portfolioManager.activePortfolioId }
            ?? portfolioManager.portfolios.first
        // Testnet Kaspa has no price: nothing is looked up or filled in (audit 2026-12-10-5 L4)
        guard AppSettings.activeNetwork == .mainnet else { return }
        // A swap paid in dollars carries its own price, used when the app counts in dollars too;
        // otherwise the day's price, as for any transaction.
        if let price = candidate.presetPricePerKas, price > 0, candidate.presetPriceCurrency == currency {
            priceText = Self.trimmed(price, maxDecimals: 6)
        } else {
            lookUpHistoricalPrice()
        }
    }

    /// The price on the day it happened, not today's - a transaction from last year priced at
    /// today's number would silently misstate every figure the portfolio derives from it.
    private func lookUpHistoricalPrice() {
        isLookingUpPrice = true
        let day = candidate.timestamp
        let currency = self.currency
        Task {
            let price = await CoinGeckoService.shared.getHistoricalPrice(date: day, currency: currency)
            await MainActor.run {
                isLookingUpPrice = false
                // Never overwrite something already typed - the lookup can land late.
                guard priceText.isEmpty, let price else { return }
                priceText = Self.trimmed(price, maxDecimals: 6)
            }
        }
    }

    /// Portfolios that already hold this transaction. Same question the ChangeNOW swap chooser
    /// asks, through the same view-model helper, so a duplicate reads the same either way.
    private var duplicatePortfolioIds: Set<UUID> {
        let keys = duplicateKeys.isEmpty ? [candidate.sourceTxId] : duplicateKeys
        return keys.reduce(into: Set<UUID>()) { $0.formUnion(viewModel.portfolioIdsContaining(sourceTxId: $1)) }
    }

    /// A swap: its key and its Kaspa transactions. A transaction from an address's history: its
    /// txid, and the swap it was part of (a Trestly trade, or a ChangeNOW sale K paid), whose
    /// add from Buy/Sell History recorded the swap's key instead (audit 2026-12-01-2 M11).
    private func allDuplicateKeys() -> [String] {
        var keys = [candidate.sourceTxId] + candidate.otherKeys
        if !candidate.isSwap {
            keys += SwapService.portfolioKeys(forKaspaTxId: candidate.txId)
        }
        var seen = Set<String>()
        return keys.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private func checkForDuplicate(in portfolio: Portfolio) {
        alreadyInPortfolio = duplicatePortfolioIds.contains(portfolio.id)
    }

    private func confirm() {
        guard !isSaving, let selected, let amount, amount > 0 else { return }
        isSaving = true
        Haptics.impact(.medium)
        // No price yet (the lookup still running, or it failed) and none typed: the row carries
        // the import's "price loading" marker, so it reads as pending, not as bought for nothing,
        // and the background backfill prices it by its date. A typed 0 is a price.
        let typedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        // never on testnet: the backfill would price it at mainnet's (audit 2026-12-10-5 L4)
        let priceMissing = AppSettings.activeNetwork == .mainnet && type != .transfer && totalValue == nil
            && priceText.trimmingCharacters(in: .whitespaces).isEmpty
        let savedNotes: String?
        if priceMissing {
            savedNotes = typedNotes.isEmpty
                ? PortfolioAddressImporter.priceUnavailableNote
                : "\(typedNotes) · \(PortfolioAddressImporter.priceUnavailableNote)"
        } else {
            savedNotes = typedNotes.isEmpty ? nil : notes
        }
        let saved = viewModel.addTransaction(
            type: type,
            amountKas: amount,
            fiatValue: totalValue ?? 0,
            timestamp: date,
            notes: savedNotes,
            portfolioId: selected.id,
            sourceAddress: candidate.address.isEmpty ? nil : candidate.address,
            sourceTxId: candidate.sourceTxId,
            // The price was looked up in it (audit 2026-11-29).
            currency: currency,
            keepsIfUnsaved: false
        )
        // never looks done when it isn't: said here, and Confirm works again (audit 2026-12-10-7)
        guard saved else {
            isSaving = false
            // the unreadable-file sentence only when that's why; else plainly not saved (audit 2026-12-10-7 review)
            saveError = viewModel.ledgerNotice ?? AppLocalization.string("Couldn't save the changes")
            return
        }
        if priceMissing { viewModel.startPriceBackfillIfNeeded() }
        onAdded?(selected)
        dismiss()
    }

    // MARK: - Formatting

    /// Accepts either separator: a decimal keypad emits the device locale's, and reading "1,5" as
    /// an integer would multiply the amount by ten.
    private static func number(from text: String) -> Double? {
        PortfolioNumber.parse(text)
    }

    private static func trimmed(_ value: Double, maxDecimals: Int = 8) -> String {
        var text = String(format: "%.\(maxDecimals)f", value)
        while text.hasSuffix("0"), text.split(separator: ".").last?.count ?? 0 > 2 {
            text.removeLast()
        }
        return text
    }
}

/// Brief confirmation that a transaction landed in a portfolio.
///
/// The sheet dismissing is not on its own proof that anything happened - it dismisses on Cancel
/// too - so this says which portfolio got the row, then takes itself away.
struct PortfolioAddedCapsule: View {
    let portfolioName: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
            Text("Added to \(portfolioName)")
                .font(.subheadline.weight(.medium))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(
            Capsule()
                .fill(.regularMaterial)
                .overlay(Capsule().stroke(KPalette.hairline, lineWidth: 0.8))
                .shadow(color: Color.black.opacity(0.15), radius: 10, y: 4)
        )
        .padding(.bottom, 24)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            withAnimation { onDismiss() }
        }
    }
}

extension Binding where Value == String {
    /// An amount field's text with thousands separators while shown ("12,345.5"), the plain number
    /// stored - the same rules as `KaspaAmountEntry`, for the amount fields that aren't one (KaPay's).
    var groupedAmount: Binding<String> {
        Binding(
            get: { KaspaAmountEntry.grouped(wrappedValue) },
            set: { wrappedValue = KaspaAmountEntry.ungrouped($0, previous: KaspaAmountEntry.grouped(wrappedValue)) }
        )
    }
}
