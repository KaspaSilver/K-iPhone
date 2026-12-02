import SwiftUI
import UniformTypeIdentifiers

/// Shared formatter at file scope - the view is generic now (header slot), and generic types
/// can't carry static stored properties.
private let kasAmountFormatter: NumberFormatter = {
    let formatter = NumberFormatter()
    formatter.numberStyle = .decimal
    formatter.usesGroupingSeparator = true
    formatter.groupingSeparator = ","
    formatter.minimumFractionDigits = 0
    formatter.maximumFractionDigits = 4
    formatter.locale = Locale(identifier: "en_US")
    return formatter
}()

/// Identifiable wrapper so the CSV share sheet can be presented with `.sheet(item:)`. The old
/// code paired a `Bool` with a separate `URL?` state and read that URL back inside the sheet's
/// content closure, which SwiftUI evaluates against the view value from before the tap - the URL
/// was still nil there, the `if let` fell through to an empty body, and the user got a blank
/// sheet. Carrying the URL as the presentation item makes that impossible.
private struct PortfolioCsvExport: Identifiable {
    let id = UUID()
    let url: URL
}

struct PortfolioTransactionsView<Header: View>: View {
    @ObservedObject var viewModel: PortfolioViewModel
    /// Rendered above the Transactions section - PortfolioView passes the picker cards and
    /// data cards here so the whole page is ONE list (continuous scroll, native large-title
    /// collapse, transactions reachable by just scrolling).
    @ViewBuilder let header: () -> Header
    @EnvironmentObject private var settingsViewModel: SettingsViewModel

    @State private var editingTransaction: PortfolioTransaction?
    @State private var showAddSheet = false
    /// The + with no portfolio (every one deleted, owner 2026-12-01): name one first, then the
    /// actions sheet opens on it.
    @State private var showCreateFirst = false
    @State private var firstPortfolioName = ""
    @State private var showAddAddressSheet = false
    /// The floating +'s half sheet: every way to add to, import into or export this portfolio.
    @State private var showActions = false
    @State private var showCsvImporter = false
    /// Set for "Add Chatting Address": the address sheet imports this one straight away.
    @State private var addAddressPreset: String?
    /// The transaction a long press is moving to another portfolio, while its sheet is up.
    @State private var movingTransaction: PortfolioTransaction?
    @ObservedObject private var portfolioManager = PortfolioManager.shared
    /// Export to / Import from Nextcloud - offered only while an account is connected.
    @ObservedObject private var nextcloud = NextcloudService.shared
    @State private var showNextcloudImporter = false
    @State private var csvExport: PortfolioCsvExport?
    @State private var toastMessage: String?
    @State private var toastStyle: ToastStyle = .success
    @State private var toastToken = UUID()
    @State private var editMode: EditMode = .inactive
    @State private var selectedIDs = Set<String>()
    @State private var showDeleteSelectedConfirm = false

    private var isSelecting: Bool { editMode == .active }

    var body: some View {
        List(selection: $selectedIDs) {
            header()

            Section {
                if viewModel.transactionsDescending.isEmpty {
                    emptyState
                } else {
                    ForEach(viewModel.transactionsDescending) { tx in
                        // Not a Button: a button in a selectable List row swallowed the tap in
                        // Select mode (the edit sheet opened instead of the checkmark toggling),
                        // and out of it only the content, not the whole row, answered to a tap.
                        // The row is plain content; in Select mode the List owns taps for
                        // selection, otherwise a full-width tap opens the editor.
                        transactionRow(tx)
                            .contentShape(Rectangle())
                            .modifier(TapToEdit(enabled: !isSelecting, onLongPress: { movingTransaction = tx }) { editingTransaction = tx })
                            .tag(tx.id)
                            .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                viewModel.deleteTransaction(id: tx.id)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .tint(.red)
                        }
                    }
                }
            } header: {
                // Select lives here; adding, importing and exporting are under the floating +.
                HStack(spacing: 16) {
                    Text("Transactions")
                        .font(.headline)
                        .foregroundColor(.primary)
                        .textCase(nil)
                    Spacer()
                    if isSelecting {
                        selectAllButton
                        deleteSelectedButton
                        selectToggleButton
                    } else {
                        selectToggleButton
                    }
                }
                .padding(.bottom, 2)
            }
        }
        .listStyle(.insetGrouped)
        // Room to scroll the last row out from under the floating +: its 56 pt circle, its 16 pt
        // margin and a 16 pt gap for its shadow. 72 was the button's footprint exactly, so the
        // row above it still ran into the shadow (audit 2026-12-01-3 U2).
        .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: 88) }
        .overlay(alignment: .bottomTrailing) {
            if !isSelecting { actionsButton }
        }
        .refreshable {
            await viewModel.refreshPriceAsync()
        }
        .environment(\.editMode, $editMode)
        .toolbar {
            // The eye: every amount on the Portfolio reads as dots while it is on (the KAS price
            // stays). Select moved down beside the + in the Transactions header.
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Haptics.impact(.light)
                    withAnimation(.easeInOut(duration: 0.15)) { viewModel.valuesHidden.toggle() }
                } label: {
                    Image(systemName: viewModel.valuesHidden ? "eye.slash" : "eye")
                }
                .accessibilityLabel(viewModel.valuesHidden ? "Show amounts" : "Hide amounts")
            }
        }
        .sheet(isPresented: $showAddSheet) {
            PortfolioTransactionEditor(viewModel: viewModel, existing: nil)
        }
        .sheet(item: $editingTransaction) { tx in
            PortfolioTransactionEditor(viewModel: viewModel, existing: tx)
        }
        .sheet(isPresented: $showActions) { actionsSheet }
        .sheet(isPresented: $showCreateFirst) { createFirstPortfolioSheet }
        .sheet(item: $movingTransaction) { tx in moveSheet(tx) }
        .sheet(isPresented: $showAddAddressSheet) {
            AddPortfolioAddressSheet(viewModel: viewModel, presetAddress: addAddressPreset) { result in
                switch result {
                case .success(let importResult):
                    var message = importResult.imported.count == 1
                        ? AppLocalization.string("Imported 1 transaction")
                        : localizedFormat("Imported %lld transactions", importResult.imported.count)
                    if !importResult.fees.isEmpty {
                        message += localizedFormat(". Network fees counted: %lld", importResult.fees.count)
                    }
                    if importResult.missingPriceCount > 0 {
                        message += localizedFormat(". Prices for %lld are still loading and will fill in automatically", importResult.missingPriceCount)
                    }
                    if !importResult.historyComplete {
                        message += AppLocalization.string(". Some history couldn't be fetched, re-add this address later to import the rest")
                    }
                    showToast(message)
                case .failure(let error):
                    showToast(error.errorDescription ?? "Import failed.", style: .error)
                }
            }
        }
        .sheet(item: $csvExport) { export in
            PortfolioCsvShareSheet(fileURL: export.url)
        }
        .sheet(isPresented: $showNextcloudImporter) {
            NextcloudFileSelectView(allowedExtensions: ["csv", "txt"]) { file in
                importFromNextcloud(file)
            }
        }
        .fileImporter(isPresented: $showCsvImporter, allowedContentTypes: [.commaSeparatedText, .plainText]) { result in
            switch result {
            case .success(let url):
                let result = viewModel.importCsv(from: url)
                toastStyle = result.count > 0 ? .success : .error
                showToast(importMessage(result), style: result.count > 0 ? .success : .error)
            case .failure:
                toastStyle = .error
                showToast("Import failed. Check the CSV format", style: .error)
            }
        }
        .toast(message: toastMessage, style: toastStyle)
        .alert(
            selectedIDs.count == 1 ? LocalizedStringKey("Delete 1 Transaction?") : "Delete \(selectedIDs.count) Transactions?",
            isPresented: $showDeleteSelectedConfirm
        ) {
            Button("Delete", role: .destructive) {
                deleteSelected()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This can't be undone.")
        }
    }

    private func showToast(_ message: String, style: ToastStyle = .success) {
        let token = UUID()
        toastToken = token
        toastStyle = style
        withAnimation(.easeOut(duration: 0.2)) { toastMessage = message }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastToken == token {
                withAnimation(.easeIn(duration: 0.2)) { toastMessage = nil }
            }
        }
    }

    private func toggleSelectAll() {
        if selectedIDs.count == viewModel.transactionsDescending.count {
            selectedIDs.removeAll()
        } else {
            selectedIDs = Set(viewModel.transactionsDescending.map { $0.id })
        }
    }

    private func deleteSelected() {
        for id in selectedIDs {
            viewModel.deleteTransaction(id: id)
        }
        selectedIDs.removeAll()
        editMode = .inactive
    }

    /// Builds the CSV first and only presents once there is a real file on disk. A header-only
    /// export (no transactions in this portfolio) and a failed write both surface as a toast
    /// instead of an empty share sheet.
    private func exportCsv() {
        guard !viewModel.scopedTransactions.isEmpty else {
            showToast("Nothing to export yet. Add a transaction first", style: .error)
            return
        }
        guard let url = viewModel.exportCsvURL(),
              FileManager.default.fileExists(atPath: url.path) else {
            showToast("Export failed. Couldn't write the CSV file", style: .error)
            return
        }
        csvExport = PortfolioCsvExport(url: url)
    }

    /// The toast after a CSV import: how many rows, and into which portfolio.
    private func importMessage(_ result: PortfolioViewModel.CsvImportResult) -> String {
        guard result.count > 0 else { return AppLocalization.string("Import failed. Check the CSV format") }
        guard !result.portfolioNames.isEmpty else {
            return result.count == 1
                ? AppLocalization.string("Imported 1 transaction")
                : localizedFormat("Imported %lld transactions", result.count)
        }
        let names = result.portfolioNames.joined(separator: ", ")
        return result.count == 1
            ? localizedFormat("Imported 1 transaction into %@", names)
            : localizedFormat("Imported %lld transactions into %@", result.count, names)
    }

    private func localizedFormat(_ key: String, _ args: CVarArg...) -> String {
        String(format: AppLocalization.string(key), locale: AppLocalization.locale, arguments: args)
    }

    /// Same CSV as Export CSV, uploaded into the K folder of the connected Nextcloud
    /// instead of handed to a share sheet.
    private func exportToNextcloud() {
        guard !viewModel.scopedTransactions.isEmpty else {
            showToast("Nothing to export yet. Add a transaction first", style: .error)
            return
        }
        guard let url = viewModel.exportCsvURL(), let data = try? Data(contentsOf: url) else {
            showToast("Export failed. Couldn't write the CSV file", style: .error)
            return
        }
        Task {
            do {
                let path = try await NextcloudService.shared.uploadToKaChatFolder(
                    data: data,
                    filename: url.lastPathComponent,
                    contentType: "text/csv",
                    keepSpaces: true
                )
                showToast(localizedFormat("Saved to %@ in Nextcloud.", path))
            } catch {
                showToast(localizedFormat("Export to Nextcloud failed: %@", UserFacingError.message(for: error)), style: .error)
            }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Downloads the picked file to a temporary copy and runs it through the same CSV import as
    /// a file from the Files app.
    private func importFromNextcloud(_ file: NextcloudFile) {
        Task {
            do {
                let data = try await NextcloudService.shared.downloadFile(file.path)
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("portfolio_imports", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let local = dir.appendingPathComponent(UUID().uuidString + "-" + file.name)
                try data.write(to: local, options: .atomic)
                defer { try? FileManager.default.removeItem(at: local) }
                let result = viewModel.importCsv(from: local)
                showToast(importMessage(result), style: result.count > 0 ? .success : .error)
            } catch {
                showToast(localizedFormat("Import from Nextcloud failed: %@", UserFacingError.message(for: error)), style: .error)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "chart.line.uptrend.xyaxis")
                .font(.scaled(size: 44))
                .foregroundColor(.secondary)
            Text("No Transactions Yet")
                .font(.title3)
                .fontWeight(.semibold)
            Text("Add a buy or sell to start tracking your portfolio")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    static func icon(for type: PortfolioTransactionType) -> String {
        switch type {
        case .buy: return "arrow.down.circle.fill"
        case .sell: return "arrow.up.circle.fill"
        case .transfer: return "arrow.left.arrow.right.circle.fill"
        }
    }

    static func color(for type: PortfolioTransactionType) -> Color {
        switch type {
        case .buy: return .green
        case .sell: return .red
        case .transfer: return .accentColor
        }
    }

    static func title(for type: PortfolioTransactionType) -> LocalizedStringKey {
        switch type {
        case .buy: return "Buy"
        case .sell: return "Sell"
        case .transfer: return "Transfer"
        }
    }

    private func transactionRow(_ tx: PortfolioTransaction) -> some View {
        let needsPrice = PortfolioAddressImporter.isPricePending(tx.notes)
        return HStack(spacing: 12) {
            Image(systemName: Self.icon(for: tx.type))
                .font(.title2)
                .foregroundColor(Self.color(for: tx.type))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(Self.title(for: tx.type))
                        .fontWeight(.medium)
                    if needsPrice {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundColor(.yellow)
                            .accessibilityLabel("Price still loading, tap to set manually")
                    }
                }
                Text(tx.timestamp.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundColor(.secondary)
                if let notes = tx.notes, !notes.isEmpty {
                    Text(notes)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Text(viewModel.valuesHidden ? "\(PortfolioFormat.masked) \(KaspaUnit.symbol)" : "\(Self.formatKasAmount(tx.amountKas)) \(KaspaUnit.symbol)")
                    .fontWeight(.medium)
                // In the currency it was recorded in, not today's app currency (audit 2026-11-29).
                Text(viewModel.valuesHidden ? PortfolioFormat.masked : formatCurrency(tx.fiatValue, tx.fiatAppCurrency))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 4)
    }


    /// Comma-grouped for display only (e.g. "12,345.6789 KAS") — never used for a value that
    /// gets parsed back, unlike the plain, non-grouped formatting the editable quantity field uses.
    private static func formatKasAmount(_ value: Double) -> String {
        kasAmountFormatter.string(from: NSNumber(value: value)) ?? String(format: "%.4f", value)
    }

    /// Select / Done, beside the + - selection is a thing you do to the transactions list, so
    /// its switch lives on that list's header rather than up in the navigation bar.
    private var selectToggleButton: some View {
        Button(isSelecting ? "Done" : "Select") {
            withAnimation {
                if isSelecting {
                    editMode = .inactive
                    selectedIDs.removeAll()
                } else {
                    editMode = .active
                }
            }
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.plain)
        .foregroundColor(.accentColor)
        .disabled(viewModel.transactionsDescending.isEmpty && !isSelecting)
    }

    private var selectAllButton: some View {
        Button {
            toggleSelectAll()
        } label: {
            Image(systemName: selectedIDs.count == viewModel.transactionsDescending.count ? "checkmark.circle.fill" : "checkmark.circle")
                .font(.scaled(size: 22))
                .foregroundColor(.accentColor)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(selectedIDs.count == viewModel.transactionsDescending.count ? "Deselect all" : "Select all")
    }

    private var deleteSelectedButton: some View {
        Button {
            showDeleteSelectedConfirm = true
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "trash")
                if !selectedIDs.isEmpty {
                    Text("\(selectedIDs.count)").font(.subheadline.weight(.semibold))
                }
            }
            .font(.scaled(size: 18))
            .foregroundColor(selectedIDs.isEmpty ? .secondary : .red)
        }
        .buttonStyle(.plain)
        .disabled(selectedIDs.isEmpty)
        .accessibilityLabel("Delete selected")
    }

    /// The floating glass + in the bottom-right corner (the same button as the Wallet tab's send
    /// arrow), opening the actions sheet.
    private var actionsButton: some View {
        Button {
            Haptics.impact(.light)
            if portfolioManager.portfolios.isEmpty {
                firstPortfolioName = PortfolioManager.defaultName(1)
                showCreateFirst = true
            } else {
                showActions = true
            }
        } label: {
            Image(systemName: "plus")
                .font(.scaled(size: 22, weight: .semibold))
                .foregroundColor(.accentColor)
                .frame(width: 56, height: 56)
                .background(
                    Circle()
                        .fill(.regularMaterial)
                        .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.8))
                        .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 5)
                )
        }
        .padding(.trailing, 20)
        .padding(.bottom, 16)
        .accessibilityLabel("Add, import or export")
    }

    /// Hold a transaction: move it to another portfolio. The row itself sits on top so it's clear
    /// what is moving; a portfolio that already holds the same on-chain transaction is offered
    /// but disabled, since moving it there would count it twice.
    private func moveSheet(_ tx: PortfolioTransaction) -> some View {
        let others = portfolioManager.portfolios.filter { $0.id != tx.portfolioId }
        let alreadyHolding = viewModel.portfolioIdsContaining(sourceTxId: tx.sourceTxId ?? "")
        return VStack(spacing: 12) {
            Text("Move to Portfolio")
                .font(.headline)
                .padding(.top, 20)
                .padding(.bottom, 4)
            // The app's frosted card, as on the option rows below.
            transactionRow(tx)
                .padding(14)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(.regularMaterial)
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(Color.white.opacity(0.18), lineWidth: 0.8)
                        )
                )
            if others.isEmpty {
                Text("Create another portfolio first, then you can move transactions into it.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 8)
            } else {
                ScrollView {
                    VStack(spacing: 12) {
                        ForEach(others) { portfolio in
                            let duplicate = alreadyHolding.contains(portfolio.id)
                            ActionSheetRow(
                                title: portfolio.name,
                                subtitle: duplicate ? "Already has this transaction." : "Move this transaction here.",
                                systemImage: "folder",
                                isDisabled: duplicate
                            ) {
                                viewModel.moveTransaction(id: tx.id, to: portfolio.id)
                                movingTransaction = nil
                                Haptics.success()
                                showToast(localizedFormat("Moved to %@.", portfolio.name))
                            }
                            .opacity(duplicate ? 0.5 : 1)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    /// The floating +'s half sheet: adding to this portfolio, then importing and exporting it. A
    /// sheet rather than a popup menu so each row can say what it does - "Add Kaspa Address"
    /// reads as a contact until you learn otherwise.
    private var actionsSheet: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Portfolio")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 20)
                    .padding(.bottom, 4)

                actionsSectionTitle("Add")
                ActionSheetRow(
                    title: "Add Transaction",
                    subtitle: "Record a buy or a sell by hand.",
                    systemImage: "pencil"
                ) {
                    openFromActions { showAddSheet = true }
                }
                ActionSheetRow(
                    title: "Add Kaspa Address",
                    subtitle: "Track an address's balance as part of this portfolio.",
                    systemImage: "arrow.left.arrow.right"
                ) {
                    addAddressPreset = nil
                    openFromActions { showAddAddressSheet = true }
                }
                // One tap for the address the wallet itself spends from: its buys and sells, and
                // every network fee it paid for the Fees Spent card.
                if let chattingAddress = WalletManager.shared.currentWallet?.publicAddress {
                    ActionSheetRow(
                        title: "Add Chatting Address",
                        subtitle: "Your chatting address's buys and sells, and every network fee it has paid.",
                        systemImage: "bubble.left.and.bubble.right"
                    ) {
                        addAddressPreset = chattingAddress
                        openFromActions { showAddAddressSheet = true }
                    }
                }

                actionsSectionTitle("Import & Export")
                    .padding(.top, 8)
                ActionSheetRow(
                    title: "Import CSV",
                    subtitle: "Read transactions in from a file.",
                    systemImage: "square.and.arrow.down"
                ) {
                    openFromActions { showCsvImporter = true }
                }
                ActionSheetRow(
                    title: "Export CSV",
                    subtitle: "Write this portfolio's transactions out to a file.",
                    systemImage: "square.and.arrow.up"
                ) {
                    showActions = false
                    exportCsv()
                }
                if nextcloud.isConnected {
                    ActionSheetRow(
                        title: "Import from Nextcloud",
                        subtitle: "Pick a CSV file from your Nextcloud.",
                        systemImage: "icloud.and.arrow.down"
                    ) {
                        openFromActions { showNextcloudImporter = true }
                    }
                    ActionSheetRow(
                        title: "Export to Nextcloud",
                        subtitle: "Save the CSV to the K folder in your Nextcloud.",
                        systemImage: "icloud.and.arrow.up"
                    ) {
                        showActions = false
                        exportToNextcloud()
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
        // Full height from the start: every option shows without dragging the sheet up.
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private func actionsSectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundColor(.secondary)
            .textCase(.uppercase)
            .padding(.leading, 4)
    }

    /// No portfolio yet: name one, then the + sheet opens on it.
    private var createFirstPortfolioSheet: some View {
        let trimmed = firstPortfolioName.trimmingCharacters(in: .whitespacesAndNewlines)
        return NavigationStack {
            Form {
                Section {
                    TextField("Portfolio Name", text: $firstPortfolioName)
                } footer: {
                    Text("You don't have a portfolio yet. Create one to add transactions to it.")
                }
            }
            .navigationTitle("Create a Portfolio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showCreateFirst = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        guard portfolioManager.addPortfolio(name: trimmed) != nil else {
                            showCreateFirst = false
                            return
                        }
                        Haptics.success()
                        showCreateFirst = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { showActions = true }
                    }
                    .fontWeight(.semibold)
                    .disabled(trimmed.isEmpty)
                }
            }
        }
        .fittedSheetDetents(220, scrolls: false)
    }

    /// Closes the actions sheet, then presents what a row opens - one sheet at a time.
    private func openFromActions(_ present: @escaping () -> Void) {
        showActions = false
        DispatchQueue.main.async { present() }
    }

    /// The Portfolio tab's own formatting (`PortfolioFormat.currency`), so a row reads the same
    /// as the totals above it: the in-app language's separators, bitcoin in full.
    private func formatCurrency(_ value: Double, _ currency: AppCurrency? = nil) -> String {
        PortfolioFormat.currency(value, currency ?? settingsViewModel.settings.currency)
    }
}

private struct PortfolioCsvShareSheet: UIViewControllerRepresentable {
    let fileURL: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - Add Kaspa Address

/// Address entry -> fetch/classify/price progress, all in one sheet. Every received transaction
/// on the address becomes a buy, every sent transaction becomes a sell (see
/// `PortfolioAddressImporter`) — deliberately no attempt to filter out ordinary KaChat payments
/// or protocol overhead, a simplification the user explicitly chose over building a "real trade"
/// classifier.
///
/// The field accepts a raw kaspa:/kaspatest: address OR a KNS domain (e.g. alice.kas), with
/// paste/scan helpers — the KNS live-resolve + Paste/Scan QR row mirrors the withdraw flow in
/// `ManageAddressesView` (same debounce, same `QRScannerView`). A valid domain imports its
/// RESOLVED address; portfolio rows have no display-label field, so the domain itself isn't
/// stored (rows dedupe/group purely by `sourceAddress`).
private struct AddPortfolioAddressSheet: View {
    @ObservedObject var viewModel: PortfolioViewModel
    /// "Add Chatting Address": no field to fill - the import of this address starts as the
    /// sheet opens, and the sheet shows only its progress.
    var presetAddress: String? = nil
    let onCompletion: (Result<PortfolioAddressImporter.ImportResult, PortfolioAddressImporter.ImportError>) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var addressText = ""
    @State private var isImporting = false
    @State private var progressText = "Starting…"
    @State private var showQRScanner = false

    @State private var isResolvingKNS = false
    @State private var resolvedAddress: String?
    @State private var resolvedDomain: String?
    /// Every service's answer for a typed name and the one in use (`OtherDomainsDropdown`).
    @State private var nameResolutions: [NameResolution] = []
    @State private var notFoundText = ""
    @State private var selectedTLD: NameServiceTLD?
    @State private var knsNotFound = false

    private var trimmedInput: String {
        addressText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var looksLikeRawAddress: Bool {
        trimmedInput.hasPrefix("kaspa:") || trimmedInput.hasPrefix("kaspatest:")
    }

    private var isValidRawAddress: Bool {
        KaspaAddress.isValid(trimmedInput)
    }

    /// The address the import actually runs on — resolved from a KNS domain when one was
    /// entered, otherwise the raw input. Same precedence as ManageAddressesView's withdraw flow.
    private var effectiveAddress: String {
        resolvedAddress ?? trimmedInput
    }

    private var canImport: Bool {
        resolvedAddress != nil || isValidRawAddress
    }

    var body: some View {
        NavigationStack {
            Form {
                if isImporting || presetAddress != nil {
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(progressText)
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                } else {
                    Section {
                        TextField("kaspa:qr... or username", text: $addressText)
                            .font(.system(.body, design: .monospaced))
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .onChange(of: addressText) { handleInputChange($0) }

                            AddressResolutionCard(address: resolvedAddress ?? (KaspaAddress.isValid(trimmedInput) ? trimmedInput : nil), domain: resolvedDomain)

                        validationStatus

                        HStack {
                            Button {
                                if let pasted = UIPasteboard.general.string {
                                    addressText = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                                }
                            } label: {
                                Label("Paste", systemImage: "doc.on.clipboard")
                            }
                            Spacer()
                            Button {
                                showQRScanner = true
                            } label: {
                                Label("Scan QR", systemImage: "qrcode.viewfinder")
                            }
                        }
                        .buttonStyle(.borderless)
                    } footer: {
                        Text("Enter a Kaspa address or a username like @name. Every received transaction on this address becomes a buy, every sent transaction becomes a sell, priced at that day's historical KAS price. Re-adding the same address later only imports transactions found since the last import.")
                    }
                }
            }
            .navigationTitle(presetAddress == nil ? "Add Kaspa Address" : "Add Chatting Address")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isImporting)
                }
                if presetAddress == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Import") {
                            startImport()
                        }
                        .disabled(!canImport || isImporting)
                    }
                }
            }
            .task {
                guard let presetAddress, !isImporting else { return }
                startImport(address: presetAddress)
            }
            // A half sheet, and it STAYS one while the import runs - the progress replaces the
            // field in place rather than handing off to another screen. Expandable because the
            // KNS resolution line and the footer both grow.
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .sheet(isPresented: $showQRScanner) {
                QRScannerView { code in
                    handleScannedQRCode(code)
                }
            }
        }
        .interactiveDismissDisabled(isImporting)
    }

    /// Under-field status line: nothing while empty or mid-debounce, "Resolves to" + green
    /// check for a resolved domain, a quiet "Domain not found", or the raw address's
    /// valid/invalid affordance (same shape as ManageAddressesView's withdraw flow).
    @ViewBuilder
    private var validationStatus: some View {
        if trimmedInput.isEmpty {
            EmptyView()
        } else if isResolvingKNS {
            HStack(spacing: 6) {
                ProgressView().scaleEffect(0.8)
                Text("Looking up username...")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        } else if let resolvedAddress {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                Text("Resolved: \(resolvedDomain ?? "")")
                    .font(.caption)
                    .foregroundColor(.green)
                    .lineLimit(1)
                Text(verbatim: Self.shortened(resolvedAddress))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        } else if knsNotFound {
            Text(verbatim: notFoundText)
                .font(.caption)
                .foregroundColor(.secondary)
        } else if looksLikeRawAddress {
            HStack(spacing: 6) {
                Image(systemName: isValidRawAddress ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundColor(isValidRawAddress ? .green : .red)
                Text(isValidRawAddress ? "Valid address" : "Invalid address format")
                    .font(.caption)
                    .foregroundColor(isValidRawAddress ? .green : .red)
            }
        }
    }

    private static func shortened(_ address: String) -> String {
        guard address.count > 26 else { return address }
        return "\(address.prefix(16))...\(address.suffix(8))"
    }

    private func handleInputChange(_ input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)

        resolvedAddress = nil
        resolvedDomain = nil
        knsNotFound = false
        isResolvingKNS = false
        nameResolutions = []
        selectedTLD = nil

        guard !trimmed.isEmpty else { return }
        if trimmed.hasPrefix("kaspa:") || trimmed.hasPrefix("kaspatest:") { return }
        if NameServicesClient.looksLikeName(trimmed) {
            resolveKNSDomain(trimmed)
        }
    }

    /// Debounced forward resolution — same 300ms wait-then-check-input-unchanged pattern the
    /// contacts/withdraw flows use, so mid-typing keystrokes never each fire a KNS request.
    private func resolveKNSDomain(_ domain: String) {
        isResolvingKNS = true
        // On the main actor: the check below must read the field as it is now. Read from a
        // background task while typing fast, it could see an older value, take this lookup for a
        // stale one and stop - leaving "Looking up domain..." up for good.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard addressText.trimmingCharacters(in: .whitespacesAndNewlines) == domain else { return }

            // Every name service, in priority: the ending typed, else .kachat only (the others wait under Other domains).
            let results = await NameServicesClient.shared.resolveEverywhere(domain)
            let resolution = NameServicesClient.primary(of: results, typed: domain)
            await MainActor.run {
                // Input may have moved on while the lookup was in flight — a stale answer
                // must not overwrite the state for what's in the field now.
                guard addressText.trimmingCharacters(in: .whitespacesAndNewlines) == domain else { return }
                nameResolutions = results
                if let resolution, let address = resolution.address {
                    resolvedAddress = address
                    resolvedDomain = resolution.display
                    selectedTLD = resolution.tld
                    knsNotFound = false
                } else {
                    resolvedAddress = nil
                    resolvedDomain = nil
                    notFoundText = NameServicesClient.notFoundMessage(typed: domain, results: results)
                    knsNotFound = true
                }
                isResolvingKNS = false
            }
        }
    }

    /// Same normalization as ManageAddressesView's scan handler: strip URI query params
    /// (kaspa:addr?amount=...) so only the address itself lands in the field. Setting
    /// `addressText` triggers `handleInputChange` via `.onChange`.
    private func handleScannedQRCode(_ code: String) {
        var address = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.lowercased().hasPrefix("kaspa:") || address.lowercased().hasPrefix("kaspatest:") {
            if let queryIndex = address.firstIndex(of: "?") {
                address = String(address[..<queryIndex])
            }
        }
        addressText = address
    }

    private func startImport(address preset: String? = nil) {
        isImporting = true
        let address = preset ?? effectiveAddress
        Task {
            let result = await viewModel.importAddress(address) { text in
                Task { @MainActor in
                    progressText = text
                }
            }
            await MainActor.run {
                dismiss()
                onCompletion(result)
            }
        }
    }
}

// MARK: - Add/Edit editor

private struct PortfolioTransactionEditor: View {
    @ObservedObject var viewModel: PortfolioViewModel
    @EnvironmentObject private var settingsViewModel: SettingsViewModel
    let existing: PortfolioTransaction?
    @Environment(\.dismiss) private var dismiss

    @State private var type: PortfolioTransactionType
    @State private var quantityText: String
    @State private var priceText: String
    @State private var feeText: String = ""
    @State private var notesText: String
    @State private var timestamp: Date
    // Set on the first Add/Save tap, so a second tap before the sheet closes adds nothing.
    @State private var isSaving = false

    init(viewModel: PortfolioViewModel, existing: PortfolioTransaction?) {
        self.viewModel = viewModel
        self.existing = existing
        _type = State(initialValue: existing?.type ?? .buy)
        _notesText = State(initialValue: existing?.notes ?? "")
        _timestamp = State(initialValue: existing?.timestamp ?? Date())

        if let existing, existing.amountKas > 0 {
            _quantityText = State(initialValue: Self.trimmedNumber(existing.amountKas))
            _priceText = State(initialValue: Self.trimmedNumber(existing.fiatValue / existing.amountKas))
        } else {
            _quantityText = State(initialValue: "")
            // New transaction: prefill with the live price so the common case (recording a
            // trade that just happened) needs no manual lookup — still fully editable for
            // backdated entries.
            _priceText = State(initialValue: viewModel.currentPriceUsd.map(Self.trimmedNumber) ?? "")
        }
    }

    // Pasted amounts keep their commas and symbols - see PortfolioNumber.
    private var quantity: Double? { PortfolioNumber.parse(quantityText) }
    private var pricePerCoin: Double? { PortfolioNumber.parse(priceText) }
    private var fee: Double { PortfolioNumber.parse(feeText) ?? 0 }

    private var total: Double? {
        guard let quantity, let pricePerCoin else { return nil }
        let base = quantity * pricePerCoin
        switch type {
        case .buy: return base + fee
        case .sell: return base - fee
        // What the KAS was worth when it moved - a note on the row, counted nowhere.
        case .transfer: return base
        }
    }

    /// What the amounts here are in: an existing row's own currency (its price is shown and
    /// saved in it), else the app's (audit 2026-11-29).
    private var currency: AppCurrency {
        existing?.fiatAppCurrency ?? settingsViewModel.settings.currency
    }

    private var currencySymbol: String {
        PortfolioFormat.currencySymbol(for: currency)
    }

    /// The Portfolio tab's own formatting, so the total reads like the rows and totals.
    private func formatCurrency(_ value: Double) -> String {
        PortfolioFormat.currency(value, currency)
    }

    /// A transfer only needs its amount: it has no price that counts for anything. The amount
    /// must also be one the portfolio can store (at most the supply cap).
    private var isValid: Bool {
        guard let quantity, quantity > 0, PortfolioViewModel.sompi(fromKas: quantity) != nil else { return false }
        return type == .transfer || (pricePerCoin ?? 0) > 0
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Type", selection: $type) {
                        Text("Buy").tag(PortfolioTransactionType.buy)
                        Text("Sell").tag(PortfolioTransactionType.sell)
                        Text("Transfer").tag(PortfolioTransactionType.transfer)
                    }
                    .pickerStyle(.segmented)
                } footer: {
                    if type == .transfer {
                        Text("KAS moved between your own addresses - sent away and brought back, or wallet to wallet. It doesn't change your holdings, cost or profit.")
                    }
                }

                Section {
                    HStack {
                        Text("Quantity")
                        Spacer()
                        TextField("0.00", text: $quantityText.groupedAmount)
                            .keyboardType(.decimalPad)
                            .numericKeyboardDoneButton()
                            .multilineTextAlignment(.trailing)
                        Text(verbatim: KaspaUnit.symbol)
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("Price Per Coin")
                        Spacer()
                        Text(currencySymbol)
                            .foregroundColor(.secondary)
                        TextField("0.00", text: $priceText)
                            .keyboardType(.decimalPad)
                            .numericKeyboardDoneButton()
                            .multilineTextAlignment(.trailing)
                    }
                    if type != .transfer {
                        HStack {
                            Text("Fee (optional)")
                            Spacer()
                            Text(currencySymbol)
                                .foregroundColor(.secondary)
                            TextField("0.00", text: $feeText)
                                .keyboardType(.decimalPad)
                                .numericKeyboardDoneButton()
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    DatePicker("Date", selection: $timestamp, displayedComponents: [.date, .hourAndMinute])
                }

                Section {
                    TextField("Notes (optional)", text: $notesText, axis: .vertical)
                }

                Section {
                    HStack {
                        Text(type == .buy ? "Total Spent" : type == .sell ? "Total Received" : "Value at the Time")
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(formatCurrency(total ?? 0))
                            .fontWeight(.semibold)
                    }
                }

                if existing != nil {
                    Section {
                        Button("Delete Transaction", role: .destructive) {
                            if let existing {
                                viewModel.deleteTransaction(id: existing.id)
                            }
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle(existing == nil ? "Add Transaction" : "Edit Transaction")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(existing == nil ? "Add" : "Save") {
                        save()
                    }
                    .disabled(!isValid || isSaving)
                }
            }
        }
    }

    private func save() {
        guard !isSaving, let quantity else { return }
        isSaving = true
        // A transfer with no price is still a complete record.
        let total = self.total ?? 0
        let notes = notesText.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalNotes = notes.isEmpty ? nil : notes

        if let existing {
            viewModel.updateTransaction(
                id: existing.id,
                type: type,
                amountKas: quantity,
                fiatValue: total,
                timestamp: timestamp,
                notes: finalNotes,
                currency: currency
            )
        } else {
            viewModel.addTransaction(
                type: type,
                amountKas: quantity,
                fiatValue: total,
                timestamp: timestamp,
                notes: finalNotes,
                currency: currency
            )
        }
        dismiss()
    }

    private static func trimmedNumber(_ value: Double) -> String {
        var text = String(format: "%.8f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }
}

/// A full-row tap that exists only while the list is not in Select mode, so a selecting List
/// keeps its taps for the checkmarks.
/// Tap opens the editor; a long press (if given) does its own thing - moving the row to another
/// portfolio. Neither is attached in Select mode, where the List owns taps for selection.
private struct TapToEdit: ViewModifier {
    let enabled: Bool
    var onLongPress: (() -> Void)? = nil
    let action: () -> Void

    func body(content: Content) -> some View {
        if enabled {
            content
                .onTapGesture {
                    Haptics.impact(.light)
                    action()
                }
                .onLongPressGesture(minimumDuration: 0.45) {
                    guard let onLongPress else { return }
                    Haptics.impact(.medium)
                    onLongPress()
                }
        } else {
            content
        }
    }
}
