import SwiftUI
import UIKit

// The pieces every Send Kaspa screen is built from, so they look and behave the same: the 1:1
// chat's Send KAS sheet, Wallet's Send Kaspa, and a spending address's Send.
// Recipient on top (paste, scan a QR, names resolve), then the big amount (KAS or your currency,
// Max), the fee and balance, the fee speed and coin control, and a slide-to-send button.

/// The frosted card the Send Kaspa pieces sit on.
/// Its edge is `KPalette.hairline`, seen on white pages too (audit 2026-12-10-2 M10).
func sendKaspaGlass(cornerRadius: CGFloat) -> some View {
    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .fill(.regularMaterial)
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .stroke(KPalette.hairline, lineWidth: 0.8)
        )
}

extension View {
    /// The Send Kaspa sheets' size. On iPad a `.large` sheet is a short centred form, too short
    /// for Review (the fee hint ended up under the slide-to-send bar); page sizing gives it most
    /// of the screen. iPhone is unchanged, and iPadOS 17 and earlier keep the form size.
    @ViewBuilder
    func sendKaspaSheetSizing() -> some View {
        if #available(iOS 18.0, *) {
            presentationSizing(.page)
        } else {
            self
        }
    }
}

// MARK: - Recipient

/// Who the Kaspa goes to: an address or a name, with Paste and Scan QR beside the field and a
/// line saying what the input resolved to. The screen keeps its own lookup logic (it watches
/// `input`); this only shows it. With `lockedAddress` (Compound UTXOs) the recipient is fixed.
struct SendRecipientCard: View {
    @Binding var input: String
    var lockedAddress: String? = nil
    let isResolving: Bool
    let resolvedAddress: String?
    let resolvedName: String?
    let lookupError: String?
    let isValidAddress: Bool
    let onScan: () -> Void
    /// Every service's answer for a typed name (`NameServicesClient.resolveEverywhere`, .kachat
    /// first) and the one in use: the rest are offered under "Other domains".
    var nameResolutions: [NameResolution] = []
    var selectedTLD: NameServiceTLD? = nil
    var onSelectResolution: (NameResolution) -> Void = { _ in }
    /// Puts the cursor in the field when it appears empty (a send's first step).
    var focusOnAppear = false
    /// Your Other Addresses (owner, 2026-12-17): a dropdown of the account's own addresses. The screen draws its panel with
    /// `PanelMenuOverlay`; nil leaves the pill out.
    var ownMenu: PanelMenu? = nil
    var ownChoices: () -> [FloatingActionMenu.Item] = { [] }
    /// A fresh one is being worked out.
    var isFindingOwn = false

    @ObservedObject private var addressBook = AddressBookManager.shared
    @State private var showAddressBook = false
    @FocusState private var isFocused: Bool

    private var trimmed: String { input.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("To")
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
            if let lockedAddress {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.merge")
                        .foregroundColor(.accentColor)
                    Text(verbatim: lockedAddress)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text("Consolidating This Address")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                TextField("kaspa:qr... or username", text: $input)
                    .font(.system(.subheadline, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($isFocused)
                HStack(spacing: 6) {
                    inputPill("Paste", systemImage: "doc.on.clipboard") {
                        if let pasted = UIPasteboard.general.string {
                            input = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    inputPill("Scan QR", systemImage: "qrcode.viewfinder", action: onScan)
                    inputPill("Contacts", systemImage: "person.text.rectangle") {
                        showAddressBook = true
                    }
                    Spacer(minLength: 0)
                }
                if let ownMenu {
                    HStack(spacing: 8) {
                        Image(systemName: "wallet.pass")
                        Text("Your Other Addresses")
                        if isFindingOwn {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "chevron.down").font(.caption.weight(.bold))
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.accentColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                    .contentShape(Capsule())
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    // a tap, not a press: the step scrolls from it
                    .panelMenuTap(ownMenu, placement: .below) {
                        isFocused = false
                        return ownChoices()
                    }
                    .allowsHitTesting(!isFindingOwn)
                }
                AddressResolutionCard(address: resolvedAddress ?? (isValidAddress ? trimmed : nil), domain: resolvedName)
                if let savedName = addressBook.entry(for: resolvedAddress ?? trimmed)?.customName {
                    Label(savedName, systemImage: "person.text.rectangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.accentColor)
                }
                if !trimmed.isEmpty {
                    statusLine
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(sendKaspaGlass(cornerRadius: 20))
        .fullScreenCover(isPresented: $showAddressBook) {
            AddressBookPickerSheet { entry in input = entry.address }
        }
        .onAppear {
            guard focusOnAppear, lockedAddress == nil, trimmed.isEmpty else { return }
            // The field doesn't exist yet on the tap that presented the screen.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { isFocused = true }
        }
    }

    /// Paste, Scan QR, Contacts: a labelled pill under the field.
    private func inputPill(_ title: LocalizedStringKey, systemImage: String, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.accentColor)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.accentColor.opacity(0.15)))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var statusLine: some View {
        if isResolving {
            HStack(spacing: 6) {
                ProgressView().scaleEffect(0.8)
                Text("Looking up username...")
            }
            .font(.caption)
            .foregroundColor(.secondary)
        } else if let lookupError {
            Label(lookupError, systemImage: "xmark.circle.fill")
                .font(.caption)
                .foregroundColor(.red)
        } else if resolvedAddress != nil {
            // The card above already shows the name and its address: a "Resolved: name" line
            // under it said the name twice (release audit).
            EmptyView()
        } else {
            Label(KaspaAddress.validityText(trimmed, isValid: isValidAddress),
                  systemImage: isValidAddress ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.caption)
                .foregroundColor(isValidAddress ? .green : .red)
        }
    }
}

// MARK: - Amount

/// The big centred amount and its unit, with the KAS / your-currency switch (showing the
/// converted value) and Max under it. Hands the screen the KAS amount text after every edit.
struct KaspaAmountEntry: View {
    @ObservedObject var fiatAmountState: KaspaFiatAmountState
    @ObservedObject private var priceModel = KasPriceModel.shared
    /// Receives the amount in KAS (as text) after each edit - what the screen stores.
    let onAmountChange: (String) -> Void
    /// Cleans what was typed before it's used: by default digits and one decimal point, with
    /// "," read as "." for comma-decimal keyboards, at most 8 decimals.
    var sanitize: (String) -> String = KaspaUnit.sanitizeAmountInput
    var isEstimatingMax = false
    var maxEnabled = true
    /// False leaves Max out (asking for an amount, not sending one: Request Payment).
    var showsMax = true
    /// Puts the cursor in the amount when the screen appears (the amount is the first thing to type).
    var focusOnAppear = false
    let onMax: () -> Void
    /// Any edit the person makes (not Max): the screen stops treating the amount as Max, and a
    /// Max still being worked out must not replace it.
    var onKeyTyped: () -> Void = {}

    @FocusState private var isFocused: Bool

    var body: some View {
        let display = Self.grouped(fiatAmountState.displayText)
        let fontSize: CGFloat = display.count <= 7 ? 52 : (display.count <= 10 ? 40 : 30)
        let price = priceModel.currentPriceUsd
        VStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                TextField(
                    "0",
                    // Shown with thousands separators ("12,345.5", or "12 345.5" where "," is the decimal point); what the screen gets stays plain.
                    text: Binding(
                        get: { Self.grouped(fiatAmountState.displayText) },
                        set: { newValue in
                            let plain = Self.ungrouped(newValue, previous: Self.grouped(fiatAmountState.displayText))
                            let cleaned = sanitize(plain)
                            if cleaned != fiatAmountState.displayText { onKeyTyped() }
                            onAmountChange(fiatAmountState.onDisplayTextChange(cleaned, priceInCurrency: price))
                        }
                    )
                )
                .font(.system(size: fontSize, weight: .bold, design: .rounded))
                .multilineTextAlignment(.center)
                .keyboardType(.decimalPad)
                .fixedSize()
                .focused($isFocused)
                .accessibilityLabel(Text(KaspaUnit.label(AppLocalization.string("Amount (KAS)"))))

                Text(verbatim: fiatAmountState.isFiatMode ? priceModel.currentCurrency.code : KaspaUnit.symbol)
                    .font(.system(size: fontSize * 0.55, weight: .semibold, design: .rounded))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { isFocused = true }

            HStack(spacing: 10) {
                if price != nil {
                    Button {
                        fiatAmountState.toggleMode(priceInCurrency: price)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.up.arrow.down")
                                .font(.caption.weight(.semibold))
                            if let conversion = fiatAmountState.conversionLabelText(priceInCurrency: price, currency: priceModel.currentCurrency) {
                                Text(verbatim: conversion)
                            } else {
                                Text(verbatim: fiatAmountState.isFiatMode ? KaspaUnit.symbol : priceModel.currentCurrency.code)
                            }
                        }
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(sendKaspaGlass(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Switch between Kaspa and your currency"))
                    // no amount typed in your currency on an old price (audit 2026-12-10-5 M8)
                    .disabled(priceModel.priceIsStale)
                    .opacity(priceModel.priceIsStale ? 0.4 : 1)
                }

                if showsMax {
                Button(action: onMax) {
                    Group {
                        if isEstimatingMax {
                            ProgressView().scaleEffect(0.7)
                        } else {
                            Text("Max")
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.accentColor)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(sendKaspaGlass(cornerRadius: 14))
                }
                .buttonStyle(.plain)
                .disabled(!maxEnabled || isEstimatingMax)
                .opacity(maxEnabled ? 1 : 0.5)
                }
            }
            if priceModel.priceIsStale, price != nil {
                StalePriceNote()
            }
        }
        .modifier(StalePriceFiatGuard(fiatAmountState: fiatAmountState, priceModel: priceModel))
        .onAppear {
            guard focusOnAppear else { return }
            // The field doesn't exist yet on the tap that presented the screen.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { isFocused = true }
        }
    }
}

extension KaspaAmountEntry {
    /// Where the device writes the decimal point as "," (de, fr, es, it, pt, ru, tr, id, vi...),
    /// a comma is ALWAYS the decimal point - "0,001" pasted from a chat is 0.001, never 1 (IOS-078) -
    /// and thousands show as a thin space ("2 500"), which no reader takes for a decimal.
    /// Elsewhere thousands show as "," ("12,345.5").
    static func usesCommaDecimal(_ locale: Locale = .current) -> Bool {
        locale.decimalSeparator == ","
    }

    static func groupingSeparator(_ locale: Locale = .current) -> String {
        usesCommaDecimal(locale) ? "\u{202F}" : ","
    }

    /// "12345.5" -> "12,345.5", or "12 345,5" where "," is the decimal point: a separator every
    /// three digits of the whole part, the decimal point the device's own (so the person sees the
    /// "," they typed and doesn't type it again - IOS-082), the rest as typed.
    static func grouped(_ plain: String, locale: Locale = .current) -> String {
        let parts = plain.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let point = usesCommaDecimal(locale) ? "," : "."
        guard let whole = parts.first, whole.allSatisfy({ $0.isASCII && $0.isNumber }) else { return plain }
        var out = ""
        if whole.count > 3 {
            let separator = groupingSeparator(locale)
            for (i, ch) in whole.enumerated() {
                if i > 0, (whole.count - i) % 3 == 0 { out.append(separator) }
                out.append(ch)
            }
        } else {
            out = String(whole)
        }
        return parts.count > 1 ? out + point + parts[1] : out
    }

    /// The edited field back to a plain number ("." the decimal point).
    /// - Comma-decimal device: the thin spaces shown are ours and go; the first "," is the
    ///   decimal point and any further one is dropped (a second tap on the key never moves the
    ///   point - IOS-082). A pasted "1.234,5" (dots as grouping, a comma decimal) is 1234.5.
    /// - Otherwise: the commas shown are ours and go; a comma TYPED as the decimal point stays one:
    ///   typed at the end, or a single comma not three digits from the end in a number that had no
    ///   grouping ("0,5" is 0.5), or after a lone leading zero ("0,001" is 0.001, as no grouped
    ///   number starts "0,").
    static func ungrouped(_ edited: String, previous: String, locale: Locale = .current) -> String {
        if usesCommaDecimal(locale) {
            var text = edited.replacingOccurrences(of: "\u{202F}", with: "")
                .replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "\u{00A0}", with: "")
            if text.contains(",") {
                // a comma is the decimal point; dots beside it can only be grouping
                text = text.replacingOccurrences(of: ".", with: "")
                if let first = text.firstIndex(of: ",") {
                    let head = text[..<first]
                    let tail = text[text.index(after: first)...].replacingOccurrences(of: ",", with: "")
                    text = String(head) + "." + tail
                }
            }
            return text
        }
        if edited == previous + "," {
            return previous.replacingOccurrences(of: ",", with: "") + "."
        }
        if !previous.contains(","), !edited.contains("."), edited.filter({ $0 == "," }).count == 1,
           let comma = edited.firstIndex(of: ","),
           edited[..<comma] == "0" || edited[..<comma].isEmpty
            || edited.distance(from: edited.index(after: comma), to: edited.endIndex) != 3 {
            return edited.replacingOccurrences(of: ",", with: ".")
        }
        return edited.replacingOccurrences(of: ",", with: "")
    }
}

// MARK: - Fee and coin control

/// Whether the network is busy enough for the fee speeds to matter, by the usernames' own rule (`FeeEstimate.isBusy`):
/// Normal costs clearly more than the least, or is a wait. Unknown is not busy.
@MainActor
final class NetworkCongestion: ObservableObject {
    static let shared = NetworkCongestion()
    @Published private(set) var isBusy = false
    private var readAt = Date.distantPast
    private var network: NetworkType?
    private var look: Task<Void, Never>?

    /// Asks a node, at most every 20 seconds. Busy only when a second look, 2 seconds on, says so too: a node's estimate
    /// jumps for a second at a time on a quiet network.
    ///
    /// The look goes on when the screen that asked closes: cut short between its two reads it counted as a quiet network
    /// for the next 20 seconds (audit 2026-12-26).
    func refresh() async {
        if look == nil { look = Task { await read(); look = nil } }
        await look?.value
    }

    private func read() async {
        let now = AppSettings.activeNetwork
        if network != now { isBusy = false; readAt = .distantPast }
        guard Date().timeIntervalSince(readAt) > 20 else { return }
        network = now
        readAt = Date()
        guard var busy = await Self.readsBusy() else {
            if network == now { readAt = .distantPast }
            return
        }
        if busy, !isBusy {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            busy = await Self.readsBusy() ?? false
        }
        guard network == now, busy != isBusy else { return }
        isBusy = busy
    }

    private static func readsBusy() async -> Bool? {
        guard let read = try? await NodePoolService.shared.feeEstimate() else { return nil }
        return KachatNamesActions.FeeEstimate(normal: read.normal.feerate, normalSeconds: read.normal.seconds,
                                              priority: read.priority.feerate, prioritySeconds: read.priority.seconds).isBusy
    }
}

/// UTXO Selection (coin control) in its own card above, so people notice they can pick the
/// coins a send spends (owner, 2026-11-22), then the network fee (tap to set a custom one) and
/// the fee speed. On a quiet network that's one line, the fee and Advanced, which opens the rest; busy, it's all there from
/// the start (owner, 2026-12-25). Once open it stays open, so nothing moves under a finger.
struct SendFeeControls: View {
    @Binding var feeTier: WithdrawFeeTier
    @Binding var isEditingFee: Bool
    @Binding var customFeeText: String
    let isEstimatingFee: Bool
    /// The fee as shown ("0.0001 KAS"), nil while unknown.
    let feeText: String?
    let onStartEditing: () -> Void
    let onCommit: () -> Void
    var showsCoinControl = true
    var coinControlSummary: String = ""
    var onCoinControl: () -> Void = {}
    /// Set: the fee shows with an Edit button that opens the screen's own fee editor (a send's
    /// review), instead of being typed here.
    var onEditFee: (() -> Void)? = nil
    /// A fee of one's own is set: no speed is lit, so any one can be tapped to go back to it (audit 2026-12-08-3 L6).
    var isCustomFee = false
    /// The Network Fee panels, opened to pick one, and Raise the Fee: always all of it.
    var alwaysFull = false
    @ObservedObject private var congestion = NetworkCongestion.shared
    @State private var isOpen = false

    private var showsAll: Bool {
        alwaysFull || isOpen || congestion.isBusy || isCustomFee || isEditingFee || feeTier != .normal || onEditFee == nil
    }

    var body: some View {
        VStack(spacing: 12) {
            if showsCoinControl { utxoSelectionCard }
            if showsAll { feeCard } else { shortFeeCard }
        }
        .animation(.easeInOut(duration: 0.2), value: showsAll)
        .task {
            guard !alwaysFull else { return }
            while !Task.isCancelled {
                await congestion.refresh()
                if showsAll { isOpen = true; return }
                await ForegroundBeat.sleepUntilNextBeat()
                await AppActiveGate.untilActive()
            }
        }
    }

    private var shortFeeCard: some View {
        HStack(spacing: 10) {
            Text("Network Fee")
                .font(.subheadline)
            Spacer(minLength: 8)
            if isEstimatingFee {
                ProgressView().scaleEffect(0.75)
            } else {
                Text(verbatim: feeText ?? "—")
                    .font(.subheadline.monospacedDigit())
                    .foregroundColor(feeText == nil ? .secondary : .primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            Button {
                Haptics.impact(.light)
                isOpen = true
            } label: {
                Text("Advanced (sign-in)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.accentColor)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .background(sendKaspaGlass(cornerRadius: 20))
    }

    private var utxoSelectionCard: some View {
        Button {
            Haptics.impact(.light)
            onCoinControl()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(Color.accentColor.opacity(0.15)))
                VStack(alignment: .leading, spacing: 2) {
                    Text("UTXO Selection")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                    Text("Choose which coins this send spends.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Text(verbatim: coinControlSummary)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
            }
            .padding(14)
            .background(sendKaspaGlass(cornerRadius: 20))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var feeCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Network Fee")
                    .font(.subheadline)
                Spacer()
                if let onEditFee {
                    if isEstimatingFee {
                        ProgressView().scaleEffect(0.75)
                    } else {
                        Text(verbatim: feeText ?? "—")
                            .font(.subheadline.monospacedDigit())
                            .foregroundColor(feeText == nil ? .secondary : .primary)
                    }
                    Button {
                        Haptics.impact(.light)
                        onEditFee()
                    } label: {
                        Label("Edit", systemImage: "pencil")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.accentColor)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                    }
                    .buttonStyle(.plain)
                    .disabled(feeText == nil)
                    .opacity(feeText == nil ? 0.5 : 1)
                } else if isEditingFee {
                    TextField("0.00", text: $customFeeText)
                        .keyboardType(.decimalPad)
                        .numericKeyboardDoneButton()
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 110)
                        .onSubmit(onCommit)
                    Button(action: onCommit) {
                        Image(systemName: "checkmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.accentColor)
                } else if isEstimatingFee {
                    ProgressView().scaleEffect(0.75)
                } else if let feeText {
                    Button(action: onStartEditing) {
                        HStack(spacing: 4) {
                            Text(verbatim: feeText).underline()
                            Image(systemName: "pencil").font(.caption2)
                        }
                        .font(.subheadline)
                        .foregroundColor(.accentColor)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(verbatim: "—").foregroundColor(.secondary)
                }
            }
            Picker("Fee", selection: Binding<WithdrawFeeTier?>(get: { isCustomFee ? nil : feeTier },
                                                              set: { if let tier = $0 { feeTier = tier } })) {
                ForEach(WithdrawFeeTier.allCases) { tier in
                    Text(LocalizedStringKey(tier.rawValue)).tag(Optional(tier))
                }
            }
            .pickerStyle(.segmented)
            Text(onEditFee == nil
                 ? LocalizedStringKey("If the network is busy, Fast or Priority pays a higher fee to help this confirm sooner. Tap the fee amount to set a custom fee.")
                 : LocalizedStringKey("If the network is busy, Fast or Priority pays a higher fee to help this confirm sooner. Edit sets a fee of your own."))
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(14)
        .background(sendKaspaGlass(cornerRadius: 20))
    }
}

/// The fee speeds alone, for a Review that already shows its fee (multisig): there from the start on a busy network, behind
/// Advanced on a quiet one, as `SendFeeControls`.
struct SendFeeSpeeds: View {
    @Binding var tier: WithdrawFeeTier
    @ObservedObject private var congestion = NetworkCongestion.shared
    @State private var isOpen = false

    var body: some View {
        Group {
            if isOpen || congestion.isBusy || tier != .normal {
                Picker("Network Fee", selection: $tier) {
                    ForEach(WithdrawFeeTier.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
                .pickerStyle(.segmented)
                .onAppear { isOpen = true }
            } else {
                Button("Advanced (sign-in)") {
                    Haptics.impact(.light)
                    isOpen = true
                }
                .font(.subheadline.weight(.semibold))
            }
        }
        .task { await congestion.refresh() }
    }
}

/// "Automatic" or "3 UTXOs selected", for the UTXO Selection card.
func coinControlSummary(_ manualUtxos: [UTXO]?) -> String {
    guard let manualUtxos else { return AppLocalization.string("Automatic") }
    return manualUtxos.count == 1 ? AppLocalization.string("1 UTXO selected")
        : String(format: AppLocalization.string("%lld UTXOs selected"), locale: AppLocalization.locale, Int64(manualUtxos.count))
}

/// A small glass capsule for one line of context (available balance, fee).
struct SendInfoPill<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .font(.caption)
            .foregroundColor(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(sendKaspaGlass(cornerRadius: 14))
    }
}

// MARK: - Send steps

/// Puts the system keyboard away, wherever it is.
@MainActor
func dismissSystemKeyboard() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

/// A step slide in progress. While it runs the steps ignore the keyboard's safe area, so the
/// pinned Continue doesn't ride the keyboard down while sliding sideways and travel diagonally
/// (smoothness audit T3). Held as `@State` (not observed) by the flow; only
/// `ignoresKeyboardWhileSliding` watches it.
@MainActor
final class StepSlideState: ObservableObject {
    @Published private(set) var sliding = false
    private var generation = 0

    /// Called as a step change starts: on for the slide, then off again with a short ease (a
    /// keyboard the new step brings up then lifts its Continue).
    func begin() {
        generation += 1
        let mine = generation
        if !sliding { sliding = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self, self.generation == mine else { return }
            withAnimation(.easeOut(duration: 0.2)) { self.sliding = false }
        }
    }
}

private struct StepSlideKeyboard: ViewModifier {
    @ObservedObject var slide: StepSlideState

    func body(content: Content) -> some View {
        content.ignoresSafeArea(slide.sliding ? SafeAreaRegions.keyboard : SafeAreaRegions(), edges: .bottom)
    }
}

extension View {
    /// The keyboard's safe area is ignored while `slide` runs (`StepSlideState`).
    func ignoresKeyboardWhileSliding(_ slide: StepSlideState) -> some View {
        modifier(StepSlideKeyboard(slide: slide))
    }
}

/// The header every send step draws in place of the navigation bar: Back (or Cancel on the
/// first step) on the left, the title in the middle, Cancel on the right once there is a Back.
/// Without `onCancel` (a step whose Cancel sits at the bottom, beside Continue) only the title
/// and Back show.
struct SendStepHeader: View {
    let title: Text
    var onBack: (() -> Void)? = nil
    var onCancel: (() -> Void)? = nil

    init(title: String, onBack: (() -> Void)? = nil, onCancel: (() -> Void)? = nil) {
        self.init(titleText: Text(LocalizedStringKey(title)), onBack: onBack, onCancel: onCancel)
    }

    init(titleText: Text, onBack: (() -> Void)? = nil, onCancel: (() -> Void)? = nil) {
        self.title = titleText
        self.onBack = onBack
        self.onCancel = onCancel
    }

    var body: some View {
        ZStack {
            title
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                // room for the buttons only when there are any
                .padding(.horizontal, onBack != nil || onCancel != nil ? 96 : 16)
            HStack {
                if let onBack {
                    Button(action: onBack) {
                        Image(systemName: "chevron.backward")
                            .font(.body.weight(.semibold))
                            .foregroundColor(.accentColor)
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(.regularMaterial))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Back"))
                } else if let onCancel {
                    cancelButton(onCancel)
                }
                Spacer()
                if onBack != nil, let onCancel {
                    cancelButton(onCancel)
                }
            }
        }
        .frame(minHeight: 40)
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }

    private func cancelButton(_ onCancel: @escaping () -> Void) -> some View {
        Button(action: onCancel) {
            Text("Cancel")
                .font(.body)
                .foregroundColor(.accentColor)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(Capsule().fill(.regularMaterial))
        }
        .buttonStyle(.plain)
    }
}

/// A send step's Continue: a teal capsule pinned at the bottom, full width, or beside Cancel
/// when the step has `onCancel` (its header then leaves Cancel out).
struct SendContinueButton: View {
    var title: LocalizedStringKey = "Continue"
    let isEnabled: Bool
    var onCancel: (() -> Void)? = nil
    /// An optional second action, full width under the main button (Request Payment's QR).
    var secondaryTitle: LocalizedStringKey? = nil
    var secondaryIcon: String? = nil
    var onSecondary: (() -> Void)? = nil
    let action: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            mainRow
            if let secondaryTitle, let onSecondary {
                Button {
                    Haptics.impact(.light)
                    onSecondary()
                } label: {
                    Label {
                        Text(secondaryTitle)
                    } icon: {
                        if let secondaryIcon { Image(systemName: secondaryIcon) }
                    }
                    .font(.headline)
                    .foregroundColor(.accentColor)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(Capsule().fill(.regularMaterial))
                    .overlay(Capsule().stroke(Color.accentColor.opacity(0.35), lineWidth: 1))
                    .opacity(isEnabled ? 1 : 0.4)
                }
                .buttonStyle(.plain)
                .disabled(!isEnabled)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        // no bar behind it: the button sits clean on the screen (owner, 2026-12-14)
    }

    private var mainRow: some View {
        HStack(spacing: 12) {
            if let onCancel {
                Button(action: onCancel) {
                    Text("Cancel")
                        .font(.headline)
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 56)
                        .background(Capsule().fill(.regularMaterial))
                        .overlay(Capsule().stroke(Color.accentColor.opacity(0.35), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            Button {
                Haptics.impact(.light)
                action()
            } label: {
                Text(title)
                    .font(.headline)
                    .foregroundColor(.black)
                    .frame(maxWidth: .infinity)
                    .frame(height: 56)
                    .background(Capsule().fill(Color.accentColor.opacity(isEnabled ? 1 : 0.4)))
            }
            .buttonStyle(.plain)
            .disabled(!isEnabled)
        }
    }
}

/// One step of a send (who to, how much, a fee, a price...): the header, the step's content, and
/// Continue pinned at the bottom. The first step (no `onBack`) has Cancel beside Continue; a
/// later one has Back and Cancel in its header.
struct SendStepScreen<Content: View>: View {
    let title: Text
    var onBack: (() -> Void)? = nil
    let onCancel: () -> Void
    var continueTitle: LocalizedStringKey = "Continue"
    let canContinue: Bool
    /// An optional second button under Continue (`SendContinueButton.secondaryTitle`).
    var secondaryTitle: LocalizedStringKey? = nil
    var secondaryIcon: String? = nil
    var onSecondary: (() -> Void)? = nil
    /// Keyboard-sized, under a chat's composer (owner, 2026-12-08): one slim header line with Back or Cancel and
    /// Continue in it, no bottom bar.
    var compact = false
    /// Something is going out: Back and Cancel wait for it (a chat's slim steps; audit 2026-12-08-4 H1).
    var isBusy = false
    let onContinue: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        if compact {
            VStack(spacing: 0) {
                SendSlimHeader(title: title, onBack: isBusy ? nil : onBack)
                content
                    .frame(maxHeight: .infinity, alignment: .top)
                // Cancel and Continue under everything, the keypad too (owner, 2026-12-08)
                SendSlimButtons(onCancel: onCancel, actionTitle: continueTitle, canAct: canContinue && !isBusy,
                                canCancel: !isBusy, action: onContinue)
            }
            .background(Color(.systemBackground))
        } else {
            VStack(spacing: 0) {
                SendStepHeader(titleText: title, onBack: onBack, onCancel: onBack == nil ? nil : onCancel)
                content
                    .frame(maxHeight: .infinity, alignment: .top)
            }
            .background(Color(.systemBackground))
            .safeAreaInset(edge: .bottom) {
                SendContinueButton(title: continueTitle, isEnabled: canContinue,
                                   onCancel: onBack == nil ? onCancel : nil,
                                   secondaryTitle: secondaryTitle, secondaryIcon: secondaryIcon,
                                   onSecondary: onSecondary, action: onContinue)
                // no bar, but a long list fades out before the buttons: it read through them (2026-12-17)
                .background(
                    VStack(spacing: 0) {
                        LinearGradient(colors: [Color(.systemBackground).opacity(0), Color(.systemBackground)], startPoint: .top, endPoint: .bottom)
                            .frame(height: 20)
                        Color(.systemBackground)
                    }
                    .padding(.top, -12)
                    .ignoresSafeArea(edges: .bottom)
                    // a tap beside or between the buttons never picks what's under them
                    .contentShape(Rectangle())
                    .onTapGesture {}
                    .accessibilityHidden(true)
                )
            }
        }
    }
}

/// A keyboard-sized step's header line: Back at the left when there's a step to go back to, the title in the middle
/// (`SendStepScreen(compact:)`).
struct SendSlimHeader: View {
    let title: Text
    var onBack: (() -> Void)? = nil

    var body: some View {
        ZStack {
            title
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 48)
            HStack {
                if let onBack {
                    Button(action: onBack) {
                        Image(systemName: "chevron.backward")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.accentColor)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(.regularMaterial))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Back"))
                }
                Spacer()
            }
        }
        .frame(height: 30)
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 2)
    }
}

/// A keyboard-sized step's Cancel and Continue, side by side at the bottom (`SendStepScreen(compact:)`).
struct SendSlimButtons: View {
    let onCancel: () -> Void
    let actionTitle: LocalizedStringKey
    let canAct: Bool
    var canCancel = true
    let action: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onCancel) {
                Text("Cancel")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background(Capsule().fill(.regularMaterial))
                    .overlay(Capsule().stroke(Color.accentColor.opacity(0.35), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .disabled(!canCancel)
            .opacity(canCancel ? 1 : 0.5)
            Button {
                Haptics.impact(.light)
                action()
            } label: {
                Text(actionTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(canAct ? .black : .secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background(Capsule().fill(canAct ? Color.accentColor : Color(.tertiarySystemFill)))
            }
            .buttonStyle(.plain)
            .disabled(!canAct)
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 4)
    }
}

/// "To alice.kachat", "From Chatting Address": one line of what a step is about, as a glass
/// chip above its content (the amount step).
struct SendStepChip: View {
    let label: LocalizedStringKey
    let value: String
    /// An address: monospaced, cut in the middle.
    var isAddress = false

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .foregroundColor(.secondary)
            if isAddress {
                Text(verbatim: value)
                    .font(.subheadline.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                Text(verbatim: value)
                    .fontWeight(.semibold)
                    .lineLimit(1)
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(sendKaspaGlass(cornerRadius: 18))
    }
}

/// One side of a send on its Review, To or From (owner, 2026-12-01): inside the Review's summary
/// card, the picture (the address's own, else the default empty avatar) at a readable size on the
/// left, then the "To" / "From" label, the name and the full address, all left-aligned. Every
/// send's Review uses it for both rows, so they look alike.
/// - `name`: the name you saved for the address (a chat or Address Book name) shows as is. Any
///   other name that is, or reads as, a username (typed "bob", the indexer's label for the
///   address) shows only once the registry confirms the address holds it, as "@bob", so it can't
///   pass for a saved contact; unconfirmed, it isn't shown (the full address still is). An
///   indexer's label is only a claim: a lying one could make a scammer's address read "alice".
///   Other names (a payment request's "ChangeNOW", "Shared Pot") show as is.
/// - `fallbackName`: shown only when the address has no confirmed username (From: "Chatting
///   Address", "Address #3", "Cold Storage"), so your own address reads as your username when it
///   has one.
/// Paying someone counts as looking at them, so a To address's picture may be looked up.
struct SendReviewParty: View {
    let label: LocalizedStringKey
    let address: String
    var name: String? = nil
    var fallbackName: String? = nil
    /// To: the recipient's profile counts as opened, so their picture may be looked up.
    var isRecipient = false
    /// The username confirmed for this address (bare), shown as "@name".
    @State private var username: String?
    /// `name` is a username claim the registry didn't (or hasn't yet) confirmed: not shown.
    @State private var nameUnconfirmed = false

    private var trimmedName: String? {
        guard let name else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The bare username `name` claims to be, when it reads as one: "bob", "@bob", "bob.kachat"
    /// (lowercase, as the registry writes names). Case-insensitively when it is the address's
    /// identity label (`label`), so an indexer answering "Alice" is still checked.
    private static func claimedUsername(_ name: String, label: String?) -> String? {
        let bare = name.hasPrefix("@") ? String(name.dropFirst()) : name
        let canonical = KachatNames.Codec.normalize(bare)
        guard KachatNames.Codec.isValid(canonical) else { return nil }
        if bare == canonical || bare == canonical + ".kachat" { return canonical }
        if let label, KachatNames.Codec.normalize(label) == canonical { return canonical }
        return nil
    }

    /// The name you gave this address yourself: a chat name, else its Address Book name.
    private var savedName: String? {
        let saved = ContactsManager.shared.getContact(byAddress: address)?.assignedName
            ?? AddressBookManager.shared.entry(for: address)?.customName
        let trimmed = saved?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    private var shownName: String? {
        if let username { return "@" + KachatNameLabel.display(username) }
        if let given = trimmedName {
            // a name that reads as a username is never shown on a claim alone
            let looksLikeUsername = given != savedName && Self.claimedUsername(given, label: nil) != nil
            if !nameUnconfirmed && !looksLikeUsername { return given }
        }
        if let fallbackName, !fallbackName.isEmpty { return fallbackName }
        return nil
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            KNSAvatarView(avatarURLString: nil, fallbackText: "", size: 44, contactAddress: address)
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                if let shownName {
                    Text(verbatim: shownName)
                        .font(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                }
                SendReviewAddress(address: address)
            }
            Spacer(minLength: 0)
        }
        .task(id: "\(address)|\(name ?? "")") {
            username = nil
            let given = trimmedName
            let saved = savedName
            // anything but your own name for the address waits for the identity check below
            nameUnconfirmed = given != nil && given != saved
            if isRecipient { KachatSocialImageResolver.shared.noteProfileOpened(address) }
            guard KachatNamesService.isEnabled else { nameUnconfirmed = false; return }
            let registry = KachatNamesRegistry.shared
            if let given {
                guard given != saved else { return }
                let label = (try? await registry.identity(address: address))?.label
                guard !Task.isCancelled else { return }
                guard let claimed = Self.claimedUsername(given, label: label) else {
                    nameUnconfirmed = false   // not a username: shown as given
                    return
                }
                let ok = await registry.nameBelongs(claimed, to: address)
                guard !Task.isCancelled else { return }
                if ok { username = claimed; nameUnconfirmed = false }
                return
            }
            let confirmed = await registry.verifiedUsername(address: address)
            guard !Task.isCancelled else { return }
            username = confirmed
        }
    }
}

/// An address on a send's Review, To or From: always in full, wrapped, never cut in the middle
/// (owner, 2026-12-01: the last check before money moves, so every character must be there to
/// compare).
struct SendReviewAddress: View {
    let address: String

    var body: some View {
        Text(verbatim: Self.wrappable(address))
            .font(.caption.monospaced())
            .foregroundColor(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The address with a zero-width space after every character, so it wraps at the edge
    /// without the hyphen iOS otherwise puts in a long "word" ("745rt-"), which reads as part of
    /// the address. Display only: never copy or send this string (no text selection for that).
    static func wrappable(_ address: String) -> String {
        address.map(String.init).joined(separator: "\u{200B}")
    }
}

/// A first step that slides up as a full-height sheet, as Send's "What are you sending?" (owner,
/// 2026-12-01: Receive, Swap and Buy open the same way): the title in the step header, the big
/// question, the choices, and Cancel pinned at the bottom.
struct StepChoiceSheet<Content: View>: View {
    let title: LocalizedStringKey
    let question: LocalizedStringKey
    /// A choice after another choice (Receive > Kaspa's address): Back to the one before.
    var onBack: (() -> Void)? = nil
    @ViewBuilder let content: () -> Content
    @Environment(\.dismiss) private var dismiss

    init(title: LocalizedStringKey, question: LocalizedStringKey, onBack: (() -> Void)? = nil,
         @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.question = question
        self.onBack = onBack
        self.content = content
    }

    var body: some View {
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text(title), onBack: onBack)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SendStepQuestion(text: question)
                    content()
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
        }
        .background(Color(.systemBackground))
        .safeAreaInset(edge: .bottom) {
            Button { dismiss() } label: {
                Text("Cancel")
                    .font(.headline)
                    .foregroundColor(.primary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 56)
                    .background(Capsule().fill(.regularMaterial))
                    .overlay(Capsule().stroke(Color.accentColor.opacity(0.35), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }
}

/// The question a step asks, big, at the top of its content ("Who are you sending to?").
struct SendStepQuestion: View {
    let text: LocalizedStringKey

    var body: some View {
        Text(text)
            .font(.title2.weight(.bold))
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A review's fee editor (its fee row's Edit): the whole network fee typed on `KaspaKeypad`,
/// Confirm hands it back, Cancel leaves it as it was. Says the network's minimum when known
/// (`minimumSompi`) and warns at more than ten times `referenceSompi` (the minimum, else the fee
/// it opened with).
struct SendFeeEditorScreen: View {
    @Binding var draft: String
    var minimumSompi: UInt64? = nil
    var referenceSompi: UInt64? = nil
    let onCancel: () -> Void
    /// Keyboard-sized (`SendStepScreen(compact:)`).
    var compact = false
    let onConfirm: (UInt64) -> Void

    private var draftSompi: UInt64? {
        guard let sompi = KaspaUnit.sompi(fromUserText: draft), sompi > 0 else { return nil }
        return sompi
    }

    private var isHigh: Bool {
        guard let draftSompi, let reference = minimumSompi ?? referenceSompi, reference > 0 else { return false }
        return draftSompi > reference * 10
    }

    private var footnote: String? {
        let minimum = minimumSompi.map {
            KaspaUnit.label(String(format: AppLocalization.string("The network needs at least %@ KAS. A lower fee is raised to that."),
                                   locale: AppLocalization.locale, KaspaUnit.plain($0)))
        }
        guard isHigh else { return minimum }
        return [AppLocalization.string("This is much more than the network needs."), minimum]
            .compactMap { $0 }.joined(separator: " ")
    }

    var body: some View {
        // Cancel sits at the bottom, beside Confirm.
        SendStepScreen(title: Text("Network Fee"), onCancel: onCancel, continueTitle: "Confirm",
                       canContinue: draftSompi != nil, compact: compact) {
            guard let draftSompi else { return }
            Haptics.success()
            onConfirm(draftSompi)
        } content: {
            VStack(spacing: 0) {
                if !compact {
                    Text("Set your network fee")
                        .font(.title3.weight(.bold))
                        .padding(.top, 8)
                }
                Spacer(minLength: compact ? 2 : 8)
                KeypadAmountText(typed: draft, unit: KaspaUnit.symbol,
                                 accessibilityName: AppLocalization.string("Network Fee"), compact: compact)
                Text(verbatim: footnote ?? " ")
                    .font(compact ? .caption : .footnote)
                    .foregroundColor(isHigh ? .orange : .secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(compact ? 2 : nil)
                    .padding(.top, compact ? 2 : 10)
                    .padding(.horizontal, 24)
                Spacer(minLength: compact ? 4 : 8)
                KaspaKeypad(compact: compact) { key in
                    let text = KaspaKeypad.applying(key, to: draft, maxDecimals: 8)
                    guard text != draft else {
                        Haptics.impact(.rigid)
                        return
                    }
                    draft = text
                }
                .padding(.horizontal, 12)
            }
        }
    }
}

/// "The price is out of date.", under an amount entry while the KAS price is over 15 minutes old
/// (audit 2026-12-10-5 M8).
struct StalePriceNote: View {
    var body: some View {
        Text("The price is out of date.")
            .font(.caption)
            .foregroundColor(.orange)
            .multilineTextAlignment(.center)
            .padding(.top, 4)
    }
}

/// While the KAS price is stale, an amount entry is in KAS: one typed in your currency goes back
/// to the KAS it holds, and the switch is off (audit 2026-12-10-5 M8: a fiat amount was sent at a
/// price of any age).
@MainActor
struct StalePriceFiatGuard: ViewModifier {
    @ObservedObject var fiatAmountState: KaspaFiatAmountState
    @ObservedObject var priceModel: KasPriceModel

    func body(content: Content) -> some View {
        content
            // The price is fetched at launch and on Wallet only: an amount asked for anywhere else (a chat's gift or
            // Send KAS) after 15 minutes read "The price is out of date." and never fetched one (owner, 2026-12-12).
            .onAppear {
                priceModel.refreshIfStale()
                backToKasIfStale()
            }
            .onChange(of: priceModel.priceIsStale) { stale in
                if stale { priceModel.refreshIfStale() }
                backToKasIfStale()
            }
    }

    private func backToKasIfStale() {
        guard priceModel.priceIsStale, fiatAmountState.isFiatMode else { return }
        fiatAmountState.toggleMode(priceInCurrency: priceModel.currentPriceUsd)
    }
}

/// The amount on a send's amount step, typed on the app's own number pad (`KaspaKeypad`), so no
/// system keyboard comes up: the big amount and its unit, the KAS / your-currency switch and
/// Max, then the keys. Hands the screen the KAS amount text after every key, like
/// `KaspaAmountEntry`.
struct KaspaKeypadAmountEntry: View {
    @ObservedObject var fiatAmountState: KaspaFiatAmountState
    @ObservedObject private var priceModel = KasPriceModel.shared
    let onAmountChange: (String) -> Void
    var isEstimatingMax = false
    var maxEnabled = true
    /// False leaves Max out (an offer, a price).
    var showsMax = true
    /// A line under the amount (Available, or why the amount can't be sent).
    var footnote: String? = nil
    var footnoteIsError = false
    let onMax: () -> Void
    /// Any key press (not Max): the screen stops treating the amount as Max.
    var onKeyTyped: () -> Void = {}
    /// Keyboard-sized: the amount with the switch and Max beside it, smaller keys (`SendStepScreen(compact:)`).
    var compact = false

    var body: some View {
        let price = priceModel.currentPriceUsd
        VStack(spacing: 0) {
            Spacer(minLength: compact ? 2 : 8)
            if compact {
                // the amount in the middle, the currency switch on its left and Max on its right (owner, 2026-12-08),
                // room kept on both sides so a long amount shrinks before it reaches them
                amountLine
                    .padding(.horizontal, 76)
                    .overlay {
                        HStack {
                            switchButton(price: price)
                            Spacer(minLength: 8)
                            maxButton
                        }
                        .padding(.horizontal, 16)
                    }
            } else {
                amountLine
                HStack(spacing: 10) { controls(price: price) }
                    .padding(.top, 12)
            }
            Text(verbatim: footnote ?? " ")
                .font(compact ? .caption : .footnote)
                .foregroundColor(footnoteIsError ? .red : .secondary)
                .multilineTextAlignment(.center)
                .lineLimit(compact ? 1 : 2)
                .minimumScaleFactor(0.8)
                .padding(.top, compact ? 2 : 10)
                .padding(.horizontal, 20)
            if priceModel.priceIsStale, price != nil {
                StalePriceNote()
            }
            Spacer(minLength: compact ? 4 : 8)
            KaspaKeypad(compact: compact) { key in
                let text = KaspaKeypad.applying(key, to: fiatAmountState.displayText,
                                                maxDecimals: fiatAmountState.isFiatMode ? 2 : 8)
                guard text != fiatAmountState.displayText else {
                    Haptics.impact(.rigid)
                    return
                }
                onKeyTyped()
                onAmountChange(fiatAmountState.onDisplayTextChange(text, priceInCurrency: price))
            }
            .padding(.horizontal, compact ? 8 : 12)
        }
        .modifier(StalePriceFiatGuard(fiatAmountState: fiatAmountState, priceModel: priceModel))
    }

    /// The KAS / your-currency switch and Max.
    @ViewBuilder
    private func controls(price: Double?) -> some View {
        switchButton(price: price)
        maxButton
    }

    /// The KAS / your-currency switch (nothing without a price).
    @ViewBuilder
    private func switchButton(price: Double?) -> some View {
                if price != nil {
                    Button {
                        fiatAmountState.toggleMode(priceInCurrency: price)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.up.arrow.down")
                                .font(.caption.weight(.semibold))
                            if let conversion = fiatAmountState.conversionLabelText(priceInCurrency: price, currency: priceModel.currentCurrency) {
                                Text(verbatim: conversion)
                            } else {
                                Text(verbatim: fiatAmountState.isFiatMode ? KaspaUnit.symbol : priceModel.currentCurrency.code)
                            }
                        }
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(sendKaspaGlass(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Switch between Kaspa and your currency"))
                    // no amount typed in your currency on an old price (audit 2026-12-10-5 M8)
                    .disabled(priceModel.priceIsStale)
                    .opacity(priceModel.priceIsStale ? 0.4 : 1)
                }
    }

    @ViewBuilder
    private var maxButton: some View {
                if showsMax {
                    Button(action: onMax) {
                        Group {
                            if isEstimatingMax {
                                ProgressView().scaleEffect(0.7)
                            } else {
                                Text("Max")
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.accentColor)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(sendKaspaGlass(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                    .disabled(!maxEnabled || isEstimatingMax)
                    .opacity(maxEnabled ? 1 : 0.5)
                }
    }

    private var amountLine: some View {
        KeypadAmountText(typed: fiatAmountState.displayText,
                         unit: fiatAmountState.isFiatMode ? priceModel.currentCurrency.code : KaspaUnit.symbol,
                         accessibilityName: KaspaUnit.label(AppLocalization.string("Amount (KAS)")), compact: compact)
    }
}

/// The big number a keypad types into: the typed text grouped ("12,345.5", "0" while empty) and
/// its unit, shrinking as it grows.
struct KeypadAmountText: View {
    let typed: String
    let unit: String
    let accessibilityName: String
    var compact = false

    var body: some View {
        let display = typed.isEmpty ? "0" : KaspaAmountEntry.grouped(typed)
        let fontSize: CGFloat = compact
            ? (display.count <= 7 ? 38 : (display.count <= 10 ? 30 : 24))
            : (display.count <= 7 ? 60 : (display.count <= 10 ? 46 : 34))
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: display)
                .font(.system(size: fontSize, weight: .bold, design: .rounded))
                .foregroundColor(typed.isEmpty ? .secondary : .primary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .contentTransition(.numericText())
                .animation(.easeOut(duration: 0.15), value: display)
            Text(verbatim: unit)
                .font(.system(size: fontSize * 0.5, weight: .semibold, design: .rounded))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: accessibilityName))
        .accessibilityValue(Text(verbatim: display))
    }
}

/// The app's own number pad: 1-9, the decimal point, 0 and delete (hold to clear). Used where a
/// system keyboard would cover the screen (a send's amount step).
struct KaspaKeypad: View {
    enum Key: Hashable {
        case digit(Int)
        case decimal
        case delete
        case clear
    }

    /// Smaller keys, for a keyboard-sized step.
    var compact = false
    let onKey: (Key) -> Void

    private static let rows: [[Key]] = [
        [.digit(1), .digit(2), .digit(3)],
        [.digit(4), .digit(5), .digit(6)],
        [.digit(7), .digit(8), .digit(9)],
        [.decimal, .digit(0), .delete],
    ]

    var body: some View {
        VStack(spacing: 4) {
            ForEach(Self.rows, id: \.self) { row in
                HStack(spacing: 4) {
                    ForEach(row, id: \.self) { key in
                        keyButton(key)
                    }
                }
            }
        }
        // a number pad keeps its layout in every language, delete at the right as on a phone's
        // own pad (audit 2026-12-10-3 L10)
        .environment(\.layoutDirection, .leftToRight)
    }

    private func keyButton(_ key: Key) -> some View {
        Button {
            Haptics.impact(.light)
            onKey(key)
        } label: {
            Group {
                switch key {
                case .digit(let n):
                    Text(verbatim: "\(n)")
                case .decimal:
                    Text(verbatim: KaspaAmountEntry.usesCommaDecimal() ? "," : ".")
                case .delete, .clear:
                    Image(systemName: "delete.left")
                        .font(.title2.weight(.medium))
                }
            }
            .font(.system(size: compact ? 24 : 30, weight: .medium, design: .rounded))
            .foregroundColor(.primary)
            .frame(maxWidth: .infinity)
            .frame(height: compact ? 38 : 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(KaspaKeypadKeyStyle())
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.5).onEnded { _ in
                guard key == .delete else { return }
                Haptics.impact(.medium)
                onKey(.clear)
            }
        )
        .accessibilityLabel(Text(Self.accessibilityName(key)))
    }

    private static func accessibilityName(_ key: Key) -> String {
        switch key {
        case .digit(let n): return "\(n)"
        case .decimal: return AppLocalization.string("Decimal point")
        case .delete, .clear: return AppLocalization.string("Delete")
        }
    }

    /// The amount text after a key: plain digits with "." as the point, at most `maxDecimals`
    /// decimals and 11 whole digits (more than all the Kaspa there will ever be). A leading zero
    /// gives way to the next digit; the point on an empty amount writes "0.". A key that can't
    /// apply leaves the text as it was.
    static func applying(_ key: Key, to text: String, maxDecimals: Int) -> String {
        switch key {
        case .clear:
            return ""
        case .delete:
            return String(text.dropLast())
        case .decimal:
            if text.contains(".") || maxDecimals == 0 { return text }
            return text.isEmpty ? "0." : text + "."
        case .digit(let n):
            if let point = text.firstIndex(of: ".") {
                let decimals = text.distance(from: text.index(after: point), to: text.endIndex)
                return decimals >= maxDecimals ? text : text + "\(n)"
            }
            if text == "0" { return "\(n)" }
            if text.count >= 11 { return text }
            return text + "\(n)"
        }
    }
}

/// A keypad key: a soft round highlight while pressed.
private struct KaspaKeypadKeyStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.08 : 0))
            )
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - Send button

/// The send button: slide the knob to the right end to send, so a payment can't go out on a
/// stray touch. Letting go before the end springs it back; after a send that didn't go through
/// (an error, the small-amount question) it resets by itself. VoiceOver gets a plain activate
/// action. With `requiresSlide: false` it's an ordinary tap in the same look, for a step that
/// moves nothing by itself.
struct SendActionButton: View {
    let title: LocalizedStringKey
    let isBusy: Bool
    let isEnabled: Bool
    var requiresSlide = true
    let action: () -> Void

    @State private var offset: CGFloat = 0
    @State private var reachedEnd = false
    /// K's language's direction, for the title; the slider itself always runs left to right.
    @Environment(\.layoutDirection) private var appDirection
    private let height: CGFloat = 56
    private let inset: CGFloat = 4

    private var active: Bool { isEnabled && !isBusy }

    var body: some View {
        Group {
            if requiresSlide {
                slider
            } else {
                track(progress: 0)
                    .overlay {
                        label.frame(maxWidth: .infinity)
                    }
                    .onTapGesture {
                        guard active else { return }
                        action()
                    }
            }
        }
        .frame(height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            guard active else { return }
            action()
        }
        .onChange(of: isBusy) { busy in
            if !busy { reset() }
        }
    }

    private var slider: some View {
        GeometryReader { geometry in
            let knob = height - inset * 2
            let maxOffset = max(1, geometry.size.width - knob - inset * 2)
            let progress = min(1, offset / maxOffset)
            ZStack(alignment: .leading) {
                track(progress: progress, knob: knob)
                label
                    .environment(\.layoutDirection, appDirection)
                    .opacity(isBusy ? 1 : Double(1 - progress))
                    .frame(maxWidth: .infinity)
                if !isBusy {
                    Circle()
                        .fill(Color.white)
                        .frame(width: knob, height: knob)
                        .overlay(
                            Image(systemName: "chevron.right.2")
                                .font(.headline.weight(.bold))
                                .foregroundColor(Color.accentColor)
                        )
                        .shadow(color: Color.black.opacity(0.15), radius: 4, x: 0, y: 2)
                        .offset(x: inset + offset)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    guard active else { return }
                                    if offset == 0 && value.translation.width > 0 { Haptics.impact(.light) }
                                    offset = min(max(0, value.translation.width), maxOffset)
                                    if offset >= maxOffset && !reachedEnd {
                                        reachedEnd = true
                                        Haptics.impact(.medium)
                                    } else if offset < maxOffset {
                                        reachedEnd = false
                                    }
                                }
                                .onEnded { _ in
                                    guard active else { return }
                                    if offset >= maxOffset * 0.95 {
                                        offset = maxOffset
                                        action()
                                        // A send that didn't start (dust question, a validation
                                        // error) leaves it not busy: put the knob back.
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                                            if !isBusy { reset() }
                                        }
                                    } else {
                                        reset()
                                    }
                                }
                        )
                }
            }
            // The knob's offset and the drag's width are one direction: a slider mirrored in
            // Arabic, Persian or Hebrew mixed the two (audit 2026-12-10-3 L10).
            .environment(\.layoutDirection, .leftToRight)
        }
    }

    private func track(progress: CGFloat, knob: CGFloat = 0) -> some View {
        ZStack(alignment: .leading) {
            Capsule()
                .fill(Color.accentColor.opacity(isEnabled || isBusy ? 1 : 0.4))
            if knob > 0 {
                Capsule()
                    .fill(Color.white.opacity(0.25))
                    .frame(width: inset * 2 + knob + offset)
            }
        }
    }

    private var label: some View {
        HStack(spacing: 8) {
            if isBusy {
                ProgressView().tint(.black)
            } else {
                Text(title).font(.headline)
            }
        }
        .foregroundColor(.black)
    }

    private func reset() {
        reachedEnd = false
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { offset = 0 }
    }
}

// MARK: - Testing a failed send

/// Debug builds only: launched with `KACHAT_FAIL_SEND=1` in the environment (in the Simulator:
/// `SIMCTL_CHILD_KACHAT_FAIL_SEND=1 xcrun simctl launch ...`), every Send Kaspa send fails after a
/// moment as if the phone were offline - so the failure path can be seen without cutting the
/// Mac's network. Nothing is built or broadcast. Does nothing in release builds.
enum SendFailureSimulation {
    static func failIfEnabled() async throws {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["KACHAT_FAIL_SEND"] == "1" else { return }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        throw URLError(.notConnectedToInternet)
        #endif
    }
}

// MARK: - Swipe up to send

/// The words a swipe-up screen uses: a Kaspa send by default.
struct SwipeUpLabels {
    var release: LocalizedStringKey = "Release to Send"
    var working: LocalizedStringKey = "Sending"
    var workingDetail: LocalizedStringKey = "Broadcasting to the Kaspa BlockDAG..."
    var done: LocalizedStringKey = "Sent"
    var hint: LocalizedStringKey = "Swipe up, then let go to send."
    /// Before the recipient line: "to kaspa:..." or "for name.kachat".
    var recipientWord = "to"
    var failedFallback = "The send didn't go out."

    static let send = SwipeUpLabels()
    /// A covenant's send: it waits first.
    static let hold = SwipeUpLabels(working: "Putting It on Hold", done: "On Hold", recipientWord: "for")
    static let buy = SwipeUpLabels(
        release: "Release to Buy",
        working: "Buying",
        workingDetail: "Sending the purchase to the Kaspa BlockDAG...",
        done: "Name Bought",
        recipientWord: "for",
        failedFallback: "The purchase didn't go out."
    )
    static let claim = SwipeUpLabels(
        release: "Release to Claim",
        working: "Claiming",
        workingDetail: "Committing to the Kaspa BlockDAG...",
        done: "Claim Started",
        recipientWord: "for",
        failedFallback: "The claim didn't start."
    )
}

/// Out, and not in a block after a while (`SlowSends`): the sending screen says so, and the fee can be raised.
struct SwipeUpWaiting {
    let text: String
    /// nil when it can't be raised from here.
    var onRaise: (() -> Void)? = nil
    let onLeave: () -> Void
}

/// A send screen's scroll view with "Swipe up to Send" pinned at the bottom. Press the bar and
/// drag it up: the whole screen moves up with the finger, and the send screen rises from below
/// in its place. Letting go about a third of the way up sends: the send screen takes over the full screen,
/// a BlockDAG runs across it while the transaction goes out, and then it shows the
/// confirmation (`sent`). Letting go sooner springs it back. A send that fails or never starts
/// shows "Failed" there with the screen's error, and Try Again brings the form back as it was.
/// Only the bar answers - scrolling the form never sends.
/// VoiceOver gets a plain activate action on the bar.
///
/// It draws its own header (Cancel and the screen's title) in place of the navigation bar, so
/// the header goes up with the rest of the screen.
struct SwipeUpToSendScrollView<Content: View>: View {
    /// The header's title, e.g. "Send Kaspa".
    let screenTitle: String
    let onCancel: () -> Void
    /// A step-by-step send's review: the header shows Back (and Cancel on the right).
    var onBack: (() -> Void)? = nil
    /// The title as a ready `Text` (a localized key with values), in place of `screenTitle`.
    var titleText: Text? = nil
    /// False: only Back in the header (a step pushed inside another sheet, which Back leaves).
    var showsCancel = true
    let title: LocalizedStringKey
    let isBusy: Bool
    let isEnabled: Bool
    /// What is being sent, for the sending screen; nil leaves the line out.
    var amountSompi: UInt64?
    var recipient: String?
    /// Set by the screen once the send went out: the confirmation shows it.
    let sent: SentTransaction?
    /// The screen's error for a send that failed, shown under "Failed".
    var failureMessage: String?
    var labels: SwipeUpLabels = .send
    /// Set: Face ID (or the passcode) before the action, with this prompt - .kachat name
    /// transactions (CLAUDE.md, "Face ID on deleting, not on sends"). Nil, as for a plain Kaspa
    /// send: the swipe sends straight away.
    var authReason: String? = nil
    /// For an action that ends without a `SentTransaction` (a .kachat claim): true once it
    /// worked, and `outcome` shows under the title in place of the transaction.
    var succeeded = false
    var outcome: AnyView?
    /// Sent, and still waiting for a block.
    var waiting: SwipeUpWaiting? = nil
    /// What's going out, live, under "Sending" (a vault action's transactions), and what became of it under "Failed".
    var working: AnyView? = nil
    /// Try Again was tapped: the form is coming back.
    var onReturn: (() -> Void)? = nil
    /// The confirmation's Done.
    let onDone: () -> Void
    let action: () -> Void
    @ViewBuilder let content: Content

    private enum Phase { case form, sending }

    /// How far the screen has been pushed up.
    @State private var lift: CGFloat = 0
    /// Past the threshold: letting go sends.
    @State private var armed = false
    @State private var phase: Phase = .form
    /// The DAG gets a moment on screen before the confirmation, however fast the send was.
    @State private var dagShown = false
    /// The screen went busy after the swipe: the send really started. State, not `isBusy`
    /// itself, so the delayed check in `startSending` reads today's value rather than the one
    /// its closure captured.
    @State private var sendStarted = false
    /// `sent` arrived. Read through state for the same reason as `sendStarted`: an `onChange`
    /// closure can still hold the view from before the change.
    @State private var confirmed = false
    /// The send ended without a transaction: the sending screen shows "Failed".
    @State private var failed = false
    /// Face ID is up for an `authReason` action: a second swipe waits.
    @State private var authPending = false
    /// The amount and recipient as they were when the swipe sent: the screen behind may clear
    /// its form once the send goes out, and the sending screen must keep saying what's being
    /// sent ("Sending 10 KAS" never drops to 0 KAS before the confirmation; owner, 2026-11-22).
    @State private var sendingAmountSompi: UInt64?
    @State private var sendingRecipient: String?

    private static var barHeight: CGFloat { 64 }
    private static var settle: Animation { .spring(response: 0.45, dampingFraction: 0.86) }

    private var active: Bool { isEnabled && !isBusy }

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height + geometry.safeAreaInsets.bottom
            let threshold = max(120, height * 0.3)
            ZStack(alignment: .top) {
                form(threshold: threshold)
                    .offset(y: -lift)
                if lift > 0 || phase == .sending {
                    SendProgressScreen(
                        amountSompi: phase == .sending ? (sendingAmountSompi ?? amountSompi) : amountSompi,
                        recipient: phase == .sending ? (sendingRecipient ?? recipient) : recipient,
                        sent: dagShown ? sent : nil,
                        done: dagShown && (sent != nil || succeeded),
                        outcome: outcome,
                        working: working,
                        waiting: dagShown ? waiting.map { shown in
                            SwipeUpWaiting(text: shown.text, onRaise: shown.onRaise.map { raise in { returnToForm(); raise() } }, onLeave: shown.onLeave)
                        } : nil,
                        labels: labels,
                        failure: failed && dagShown
                            ? (failureMessage ?? AppLocalization.string(labels.failedFallback))
                            : nil,
                        isSending: phase == .sending,
                        armed: armed,
                        onDone: onDone,
                        onTryAgain: returnToForm
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .offset(y: max(0, height - lift))
                }
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .interactiveDismissDisabled(phase == .sending)
        .onChange(of: isBusy) { busy in
            if busy {
                sendStarted = true
            } else {
                // The screen sets `sent` as it stops being busy; give that a moment to land.
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    if !confirmed { showFailure() }
                }
            }
        }
        .onChange(of: sent) { sent in
            if sent != nil {
                confirmed = true
                Haptics.success()
            }
        }
        .onChange(of: succeeded) { ok in
            if ok {
                confirmed = true
                Haptics.success()
            }
        }
    }

    private func form(threshold: CGFloat) -> some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                content
            }
        }
        .background(Color(.systemBackground))
        .safeAreaInset(edge: .bottom) { bar(threshold: threshold) }
    }

    /// Cancel (or Back) and the title, where the navigation bar would be.
    private var header: some View {
        SendStepHeader(titleText: titleText ?? Text(LocalizedStringKey(screenTitle)), onBack: onBack,
                       onCancel: showsCancel || onBack == nil ? onCancel : nil)
    }

    private func bar(threshold: CGFloat) -> some View {
        VStack(spacing: 6) {
            Image(systemName: armed ? "checkmark" : "chevron.up")
                .font(.headline.weight(.bold))
            Text(armed ? labels.release : title)
                .font(.headline)
        }
        .foregroundColor(.black)
        .frame(maxWidth: .infinity)
        .frame(height: Self.barHeight)
        .background(
            Capsule()
                .fill(Color.accentColor.opacity(isEnabled ? 1 : 0.4))
        )
        .contentShape(Capsule())
        .gesture(
            // Global coordinates: the bar moves with the screen, so its own space would chase
            // the finger.
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in
                    guard active, phase == .form else { return }
                    if lift == 0 && value.translation.height < 0 {
                        // a keyboard left up (a custom fee) would sit over the rising screen
                        dismissSystemKeyboard()
                        Haptics.impact(.light)
                    }
                    lift = max(0, -value.translation.height)
                    let pastThreshold = lift >= threshold
                    if pastThreshold != armed {
                        armed = pastThreshold
                        Haptics.impact(pastThreshold ? .medium : .light)
                    }
                }
                .onEnded { _ in
                    guard phase == .form else { return }
                    if armed && active {
                        authenticateThenSend()
                    } else {
                        armed = false
                        withAnimation(Self.settle) { lift = 0 }
                    }
                }
        )
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(.bar)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            guard active, phase == .form else { return }
            authenticateThenSend()
        }
    }

    /// A Kaspa send goes on the swipe alone. A .kachat name transaction (`authReason` set) asks
    /// Face ID first; declined, the screen settles back with everything still filled in.
    private func authenticateThenSend() {
        guard !authPending, phase == .form else { return }
        guard let authReason else {
            startSending()
            return
        }
        authPending = true
        DeviceAuth.authenticate(
            reason: authReason,
            onSuccess: {
                startSending()
                authPending = false
            },
            onFailure: {
                authPending = false
                armed = false
                withAnimation(Self.settle) { lift = 0 }
            }
        )
    }

    /// The swipe is the confirmation: no Face ID on sends (owner's call, 2026-11-13). The switch
    /// to `.sending` happens at once, so a second swipe or VoiceOver activation can't send twice.
    private func startSending() {
        guard phase == .form else { return }
        sendingAmountSompi = amountSompi
        sendingRecipient = recipient
        armed = false
        dagShown = false
        sendStarted = isBusy
        confirmed = false
        failed = false
        // Only the movement animates: switching the screen's text and DAG to "sending" inside
        // the animation cross-faded two copies of them.
        phase = .sending
        withAnimation(Self.settle) {
            lift = UIScreen.main.bounds.height * 2
        }
        action()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            withAnimation(.easeInOut(duration: 0.35)) { dagShown = true }
        }
        // A send that never started (a check failed before it went busy) fails too.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            if !sendStarted { showFailure() }
        }
    }

    /// The send ended without a transaction: "Failed" with the error, once the DAG has had its
    /// moment.
    private func showFailure() {
        guard phase == .sending, !confirmed, !failed else { return }
        withAnimation(.easeInOut(duration: 0.35)) { failed = true }
        Haptics.error()
    }

    /// Try Again: back down to the form, filled in as it was.
    private func returnToForm() {
        guard phase == .sending, !confirmed else { return }
        onReturn?()
        withAnimation(Self.settle) {
            lift = 0
        }
        // After the screen is back down, so the sending screen doesn't change on its way out.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 450_000_000)
            phase = .form
            failed = false
        }
    }
}

/// The full screen a swipe-up send moves to: a BlockDAG running across while the transaction
/// goes out, then the confirmation - what was sent, to whom, and the transaction id as a link to
/// the block explorer Settings names - or "Failed" with the error and Try Again.
private struct SendProgressScreen: View {
    let amountSompi: UInt64?
    let recipient: String?
    /// Non-nil once confirmed.
    let sent: SentTransaction?
    /// It worked: `sent` (with its transaction) or a screen's own `outcome`.
    let done: Bool
    let outcome: AnyView?
    var working: AnyView? = nil
    var waiting: SwipeUpWaiting? = nil
    let labels: SwipeUpLabels
    /// Non-nil once the send failed: the error to show.
    let failure: String?
    /// False while the swipe is still being dragged (a preview of what's coming).
    let isSending: Bool
    let armed: Bool
    let onDone: () -> Void
    let onTryAgain: () -> Void

    /// Sent or failed: the DAG steps back and the outcome takes over.
    private var finished: Bool { done || failure != nil || waiting != nil }

    /// It may have gone through, so there's nothing to try again.
    private var outcomeUnknown: Bool { failure == SendOutcomeUnknownError.message }

    private var explorerURL: URL? {
        sent.flatMap { AppSettings.load().kaspaExplorer.txURL(for: $0.txId) }
    }

    private func kasText(_ sompi: UInt64) -> String {
        var text = String(format: "%.8f", Double(sompi) / 100_000_000.0)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return "\(text) \(KaspaUnit.symbol)"
    }

    var body: some View {
        VStack(spacing: 0) {
            // From the top rather than centred: while the swipe is still rising, the DAG is the
            // first thing that comes into view.
            ZStack {
                // 60 fps, not the display's 120, and still once it's Sent or Failed and dimmed
                // (smoothness audit T6). The owner kept it still for battery (2026-11-30): don't
                // animate it behind Sent.
                BlockDAGAnimationView(highlight: isSending && failure == nil, paused: finished,
                                      minimumInterval: 1.0 / 60)
                    .frame(height: 200)
                    .opacity(finished ? 0.35 : 1)
                if done {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.scaled(size: 72, weight: .semibold))
                        .foregroundStyle(.black, Color.accentColor)
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                } else if waiting != nil {
                    Image(systemName: "hourglass.circle.fill")
                        .font(.scaled(size: 72, weight: .semibold))
                        .foregroundStyle(.black, Color.orange)
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                } else if outcomeUnknown {
                    Image(systemName: "questionmark.circle.fill")
                        .font(.scaled(size: 72, weight: .semibold))
                        .foregroundStyle(.black, Color.orange)
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                } else if failure != nil {
                    Image(systemName: "xmark.circle.fill")
                        .font(.scaled(size: 72, weight: .semibold))
                        .foregroundStyle(.white, Color.red)
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                }
            }

            VStack(spacing: 6) {
                Text(done ? labels.done : waiting != nil ? "Still Waiting" : outcomeUnknown ? "Not confirmed" : failure != nil ? "Failed"
                     : (isSending ? labels.working : (armed ? labels.release : "Keep Swiping")))
                    .font(.largeTitle.weight(.bold))
                if let amount = sent?.amountSompi ?? amountSompi {
                    Text(verbatim: kasText(amount))
                        .font(.title3.weight(.semibold))
                        .foregroundColor(.accentColor)
                }
                if let to = sent?.recipient ?? recipient, !to.isEmpty {
                    Text(verbatim: "\(AppLocalization.string(labels.recipientWord)) \(to)")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 32)
                }
                if !finished {
                    Text(isSending ? labels.workingDetail : labels.hint)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .padding(.top, 8)
                }
            }
            .padding(.top, 24)

            if let failure {
                Label {
                    Text(verbatim: failure)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.subheadline)
                .foregroundColor(outcomeUnknown ? .orange : .red)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(sendKaspaGlass(cornerRadius: 14))
                .padding(.horizontal, 24)
                .padding(.top, 24)
                .transition(.opacity)
            }

            if let waiting, !done {
                Text(verbatim: waiting.text + (waiting.onRaise == nil ? "" : " " + AppLocalization.string("Raise its fee to send it sooner, or leave it and it goes through once the network is quieter. It can only be paid once.")))
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(sendKaspaGlass(cornerRadius: 14))
                    .padding(.horizontal, 24)
                    .padding(.top, 24)
                    .transition(.opacity)
            }

            if let sent {
                VStack(spacing: 8) {
                    if let explorerURL {
                        Link(destination: explorerURL) {
                            HStack(spacing: 6) {
                                Text(sent.txId)
                                    .font(.system(.footnote, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Image(systemName: "arrow.up.right.square")
                                    .font(.footnote)
                            }
                            .foregroundColor(.accentColor)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity)
                            .background(sendKaspaGlass(cornerRadius: 14))
                        }
                        .buttonStyle(.plain)
                        Text("Tap the transaction to open it in the explorer.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        Text(sent.txId)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 24)
                .transition(.opacity)
            }

            if isSending, !done, let working {
                ScrollView {
                    working
                        .padding(.horizontal, 20)
                }
                .padding(.top, 20)
            }

            if done, let outcome {
                ScrollView {
                    outcome
                        .padding(.horizontal, 20)
                }
                .padding(.top, 20)
                .transition(.opacity)
            }

            Spacer(minLength: 0)

            if let waiting, !done {
                VStack(spacing: 12) {
                    if let onRaise = waiting.onRaise {
                        Button(action: onRaise) {
                            Text("Raise the Fee")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .frame(height: 56)
                                .foregroundColor(.black)
                                .background(Capsule().fill(Color.accentColor))
                        }
                        .buttonStyle(.plain)
                    }
                    Button(action: waiting.onLeave) {
                        Text("Leave It")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .foregroundColor(.accentColor)
                            .background(Capsule().fill(.regularMaterial))
                            .overlay(Capsule().stroke(Color.accentColor.opacity(0.35), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if done || outcomeUnknown {
                Button(action: onDone) {
                    Text("Done")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .frame(height: 56)
                        .foregroundColor(.black)
                        .background(Capsule().fill(Color.accentColor))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if failure != nil {
                Button(action: onTryAgain) {
                    Text("Try Again")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .frame(height: 56)
                        .foregroundColor(.black)
                        .background(Capsule().fill(Color.accentColor))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.top, 70)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(.systemBackground))
    }
}

/// Kaspa's BlockDAG drifting right to left: columns of blocks, each pointing back at one to three
/// blocks of the column before (several parents, not a chain). With `highlight`, one block -
/// the transaction going out - lights up as it enters on the right, and the blocks after it
/// point back at it in the same colour. Laid out from each
/// column's index, so the picture is stable as it moves.
struct BlockDAGAnimationView: View {
    var highlight = true
    /// Stops drawing new frames (audit 2026-11-25 B2): the Explorer's card sets it while its Hub
    /// section is hidden, the app isn't active or the card is off screen.
    var paused = false
    /// The shortest time between frames; nil draws at the display's rate. The send screens ask
    /// for 60 fps, the Explorer's small card for 30.
    var minimumInterval: Double? = nil

    @State private var start = Date()
    /// When `highlight` turned on: the block entering on the right then is the transaction's.
    @State private var highlightStart: Date?

    private static let spacing: CGFloat = 54
    /// Points per second.
    private static let speed: CGFloat = 60
    private static let block: CGFloat = 18

    /// A stable pseudo-random number for (column, salt).
    private static func hash(_ column: Int, _ salt: Int) -> Int {
        var x = UInt64(bitPattern: Int64(column &* 73_856_093 ^ salt &* 19_349_663))
        x ^= x >> 33; x &*= 0xff51afd7ed558ccd; x ^= x >> 33
        return Int(x % 1_000_003)
    }

    private static func count(_ column: Int) -> Int { 1 + hash(column, 1) % 3 }

    /// Block `row` of `column`'s centre height, as a fraction of the view.
    private static func y(_ column: Int, _ row: Int) -> CGFloat {
        let n = count(column)
        let jitter = CGFloat(hash(column, 10 + row) % 100) / 100 * 0.12 - 0.06
        return (CGFloat(row) + 1) / CGFloat(n + 1) + jitter
    }

    /// The parents of block `row` in `column`: rows of `column - 1`.
    private static func parents(_ column: Int, _ row: Int) -> [Int] {
        let previous = count(column - 1)
        let first = hash(column, 20 + row) % previous
        var result = [first]
        if previous > 1, hash(column, 30 + row) % 2 == 0 { result.append((first + 1) % previous) }
        return result
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: minimumInterval, paused: paused)) { timeline in
            Canvas { context, size in
                let elapsed = timeline.date.timeIntervalSince(start)
                let scroll = CGFloat(elapsed) * Self.speed
                let firstVisible = Int(floor(scroll / Self.spacing)) - 1
                let visibleColumns = Int(size.width / Self.spacing) + 3
                // The column just off the right edge when the send started is the transaction's.
                let highlightScroll = CGFloat((highlightStart ?? start).timeIntervalSince(start)) * Self.speed
                let txColumn = Int((highlightScroll + size.width) / Self.spacing) + 1
                func x(_ column: Int) -> CGFloat { CGFloat(column) * Self.spacing - scroll }
                func point(_ column: Int, _ row: Int) -> CGPoint {
                    CGPoint(x: x(column), y: Self.y(column, row) * size.height)
                }
                let accent = Color.accentColor
                let dim = Color.primary.opacity(0.28)

                // Edges first, under the blocks.
                for column in firstVisible...(firstVisible + visibleColumns) {
                    for row in 0..<Self.count(column) {
                        for parent in Self.parents(column, row) {
                            var path = Path()
                            path.move(to: point(column, row))
                            path.addLine(to: point(column - 1, parent))
                            let lit = highlight && column - 1 == txColumn && parent == 0
                            context.stroke(path, with: .color(lit ? accent.opacity(0.8) : dim), lineWidth: lit ? 2 : 1)
                        }
                    }
                }
                for column in firstVisible...(firstVisible + visibleColumns) {
                    for row in 0..<Self.count(column) {
                        let center = point(column, row)
                        let rect = CGRect(x: center.x - Self.block / 2, y: center.y - Self.block / 2,
                                          width: Self.block, height: Self.block)
                        let shape = Path(roundedRect: rect, cornerRadius: 5)
                        if highlight && column == txColumn && row == 0 {
                            let glow = Path(roundedRect: rect.insetBy(dx: -7, dy: -7), cornerRadius: 9)
                            let pulse = 0.25 + 0.2 * sin(elapsed * 4)
                            context.fill(glow, with: .color(accent.opacity(pulse)))
                            context.fill(shape, with: .color(accent))
                        } else {
                            context.fill(shape, with: .color(Color.primary.opacity(0.16)))
                            context.stroke(shape, with: .color(Color.primary.opacity(0.45)), lineWidth: 1)
                        }
                    }
                }
            }
        }
        .onAppear {
            start = Date()
            if highlight { highlightStart = start }
        }
        .onChange(of: highlight) { on in
            highlightStart = on ? Date() : nil
        }
        .accessibilityHidden(true)
    }
}

// MARK: - From (which of your addresses a send comes out of)

/// Where a send comes from: the chatting address (every send screen's default), or one of the
/// spending addresses picked under Choose an Address.
enum SendSource: Equatable, Hashable {
    case chatting
    case spending(index: Int, address: String, label: String)

    var spendingIndex: Int? {
        if case .spending(let index, _, _) = self { return index }
        return nil
    }

    @MainActor
    var address: String? {
        switch self {
        case .chatting: return WalletManager.shared.currentWallet?.publicAddress
        case .spending(_, let address, _): return address
        }
    }
}

extension SendSource {
    /// Where tips leave from unless picked otherwise (KaPosts > Settings > Tips From): the
    /// chatting address, or a spending address, whose tips are private. Nil when a spending
    /// address is set but can't be read or isn't one of this account's revealed ones: nothing
    /// should then go out on its own, since a tip from the chatting address isn't private.
    @MainActor
    static func defaultTip() -> SendSource? {
        guard let index = KaPostsTipSourceStore.shared.index else { return .chatting }
        let wallet = WalletManager.shared
        let revealed = WalletManager.isQuantumIndex(index)
            ? index - WalletManager.quantumIndexBase <= wallet.maxQuantumAddressIndex
            : index <= wallet.maxSpendingAddressIndex
        guard index >= 0, revealed, let address = wallet.spendingAddress(at: index) else { return nil }
        let label = wallet.ownAddressLabel(for: address)
            ?? String(format: AppLocalization.string("Address #%lld"), locale: AppLocalization.locale,
                      Int64(WalletManager.addressNumber(forIndex: index)))
        return .spending(index: index, address: address, label: label)
    }
}

/// KaPosts > Settings > Tips From, per account: a spending index only means something on the
/// account that revealed it.
@MainActor
final class KaPostsTipSourceStore: ObservableObject {
    static let shared = KaPostsTipSourceStore()

    private init() {}

    private static func key(_ address: String) -> String {
        "kachat_kaposts_tip_source_" + address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The spending address this account tips from, by index. nil = the chatting address.
    var index: Int? {
        get {
            guard let address = WalletManager.shared.currentWallet?.publicAddress else { return nil }
            return UserDefaults.standard.object(forKey: Self.key(address)) as? Int
        }
        set {
            guard let address = WalletManager.shared.currentWallet?.publicAddress else { return }
            objectWillChange.send()
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: Self.key(address))
            } else {
                UserDefaults.standard.removeObject(forKey: Self.key(address))
            }
        }
    }

    /// A send from the Tips From address put its change on a fresh quantum slot
    /// (`ChatService.settleSpendingChange`): Tips From moves there with the coins. A quantum
    /// (KIP-22) source spends every coin and puts its key on chain: left behind, the next
    /// instant tip failed on an empty address, and anything sent to it later sat behind a public
    /// key (audit 2026-12-01-2 M4). A regular source is followed only when the send emptied it
    /// and the new address took its place (owner, 2026-12-01); the caller decides that. Only
    /// when `owner`'s Tips From is `oldIndex`; call once the change slot is revealed. `owner`:
    /// the account that sent.
    func followChange(from oldIndex: Int, to newIndex: Int, owner: String?) {
        guard oldIndex >= 0, WalletManager.isQuantumIndex(newIndex),
              oldIndex != newIndex, let owner, !owner.isEmpty else { return }
        let key = Self.key(owner)
        guard (UserDefaults.standard.object(forKey: key) as? Int) == oldIndex else { return }
        if owner.lowercased() == WalletManager.shared.currentWallet?.publicAddress.lowercased() {
            objectWillChange.send()
        }
        UserDefaults.standard.set(newIndex, forKey: key)
    }

    /// Delete Account: one wallet's choice, from this device.
    static func removeAllData(forWalletAddress walletAddress: String) {
        UserDefaults.standard.removeObject(forKey: key(walletAddress))
    }
}

/// A pill to pick one of a few choices, like the amount's currency switch: the chosen one
/// filled in teal. Send screens' From, Request Payment's address.
struct SelectablePill: View {
    let title: LocalizedStringKey
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(selected ? .black : .primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .padding(.horizontal, 6)
                .background(
                    Capsule().fill(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.regularMaterial))
                )
                .overlay(Capsule().stroke(Color.accentColor.opacity(selected ? 0 : 0.35), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The address list itself, to sit on a screen (Request Payment's "Where do you want to be
/// paid?"): the chatting address, then the spending addresses,
/// as tappable cards with Used / Unused and the balance; the picked one has a check.
/// Why an address in a chooser can't be picked: full strength, with a warning sign, under the
/// dimmed address (owner, 2026-11-28: the reason has to be easy to read).
struct BlockedAddressNote: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.footnote)
            Text(verbatim: text)
                .font(.footnote.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .foregroundColor(.orange)
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.orange.opacity(0.14))
        )
    }
}

struct OwnAddressList: View {
    let selected: String?
    var excludeQuantum: Bool = false
    /// Only the ones holding Kaspa (and the Chatting Address): where it's being spent whole.
    var onlyFunded: Bool = false
    /// Every address but the Chatting Address: Kaspa for a Timed Vault (owner, 2026-12-15).
    var excludeChatting: Bool = false
    /// No headings: the Chatting Address is one of the list (Send Kaspa's From, owner 2026-12-17).
    var isOneList: Bool = false
    /// Where the Kaspa is going: a quantum-protected address can't pay itself (the send puts its key on chain), so it isn't
    /// in the list at all (owner, 2026-12-17: picked and then refused, it only confused).
    var recipient: String? = nil
    /// Multi Send (owner, 2026-12-15): several can be picked, each with Kaspa on it, with what they hold together and
    /// Select All on top. `onPick` isn't called.
    var picks: Binding<[SendSource]>? = nil
    /// Before `onLoaded`, so a trailing closure is this one.
    var onPick: (SendSource) -> Void = { _ in }
    /// Once a node has said what each holds: what can be picked, and whether every balance is known.
    var onLoaded: (_ pickable: [SendSource], _ isSure: Bool) -> Void = { _, _ in }
    @State private var retry = 0
    /// The nodes' answer is in: an empty list means there's none.
    @State private var isRead = false
    @State private var entries: [SpendingAddressEntry]?
    @State private var used: [String: Bool] = [:]
    /// Each quantum address's tag, worked out once when the list loads (release audit: the
    /// quantum #0 showed beside the regular #0 with nothing to tell them apart).
    @State private var quantumTags: [String: QuantumProtection] = [:]
    /// Addresses whose balance the last read couldn't learn: "--", never 0 (audit 2026-12-06 L2).
    @State private var unknownBalances: Set<String> = []

    var body: some View {
        // Lazy: an account can have hundreds of addresses (smoothness audit L2).
        LazyVStack(alignment: .leading, spacing: 8) {
            if let picks { picksBar(picks) }
            if !excludeChatting, let chatting = WalletManager.shared.currentWallet, picks == nil || (chatting.balanceSompi ?? 0) > 0 {
                if !isOneList { sectionTitle(WalletOnly.isOn ? "Addresses" : "Chatting Address") }
                row(title: AppLocalization.string("Chatting Address"), address: chatting.publicAddress,
                    balance: chatting.balanceSompi) { .chatting }
            }
            // no heading over nothing, when none of them holds Kaspa
            if !isOneList, AccountKind.isWhole, !onlyFunded || entries?.isEmpty != true {
                sectionTitle("Spending Addresses")
                    .padding(.top, 8)
            }
            if let entries {
                ForEach(entries) { entry in
                    // where quantum ones can't be used, one holding Kaspa still shows (owner,
                    // 2026-11-28: every address with a balance is listed), just not pickable
                    let blocked = excludeQuantum && entry.isQuantum
                    row(title: entry.displayLabel, address: entry.address,
                        balance: unknownBalances.contains(entry.address) ? nil : entry.balanceSompi,
                        blockedNote: blocked ? AppLocalization.string("A quantum-protected address can't be used here.") : nil) {
                        .spending(index: entry.index, address: entry.address, label: entry.displayLabel)
                    }
                }
            } else {
                HStack { Spacer(); ProgressView(); Spacer() }
                    .padding(.vertical, 12)
            }
            // one whose balance couldn't be read isn't listed as holding any: said, never left out in silence (audit 2026-12-17 M2)
            if onlyFunded, isRead, !unknownBalances.isEmpty {
                HStack(spacing: 10) {
                    Text("Some addresses couldn't be checked, so one holding Kaspa may be missing here.")
                        .font(.footnote)
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Retry") { retry += 1 }
                        .font(.footnote.weight(.semibold))
                }
            } else if onlyFunded, isRead, pickable.isEmpty {
                Text("None of your addresses hold Kaspa.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
        .task(id: retry) {
            // a chat-only account has only its Chatting Address
            if ChatOnly.isOn {
                entries = []
                isRead = true
                onLoaded(pickable.map(\.source), true)
                return
            }
            // the saved list at once, so every address with a balance is there the moment the
            // step shows (owner, 2026-11-28); the node's answer replaces it a moment later
            let saved = WalletManager.shared.cachedSpendingAddressList()
            if entries == nil, !saved.isEmpty { apply(shownEntries(saved)) }
            let all = retry == 0 ? await WalletManager.shared.recentSpendingAddressList() : await WalletManager.shared.getSpendingAddressList()
            let shown = shownEntries(all)
            // each entry's own flag: the global set may be another read's by now (audit 2026-12-08-6 L20)
            let unknown = Set((onlyFunded ? all : shown).filter { $0.balanceUnknown == true }.map(\.address))
            if unknown != unknownBalances { unknownBalances = unknown }
            apply(shown)
            guard !Task.isCancelled else { return }
            isRead = true
            onLoaded(pickable.map(\.source), unknown.isEmpty)
            // the chain checks belong to this step: leaving it cancels them (audit 2026-12-06 L1)
            async let quantum: Void = checkQuantum(shown)
            await checkUsed(shown)
            await quantum
        }
    }

    /// Every address that can be picked for a Multi Send, with what it holds.
    private var pickable: [(source: SendSource, balance: UInt64)] {
        var all: [(source: SendSource, balance: UInt64)] = []
        if !excludeChatting, let balance = WalletManager.shared.currentWallet?.balanceSompi, balance > 0 { all.append((.chatting, balance)) }
        for entry in entries ?? [] where entry.balanceSompi > 0 {
            all.append((.spending(index: entry.index, address: entry.address, label: entry.displayLabel), entry.balanceSompi))
        }
        return all
    }

    private func picksBar(_ picks: Binding<[SendSource]>) -> some View {
        let all = pickable
        let picked = Set(picks.wrappedValue.compactMap(\.address))
        let total = all.filter { picked.contains($0.source.address ?? "") }.reduce(UInt64(0)) { $0.addingSaturated($1.balance) }
        let everyOne = !all.isEmpty && all.allSatisfy { picked.contains($0.source.address ?? "") }
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: String(format: AppLocalization.string("%lld picked"), locale: AppLocalization.locale, Int64(picked.count)))
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(verbatim: "\(KaspaUnit.plain(total)) \(KaspaUnit.symbol)")
                    .font(.headline.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            Spacer(minLength: 8)
            Button {
                Haptics.impact(.light)
                picks.wrappedValue = everyOne ? [] : all.map(\.source)
            } label: {
                Text(everyOne ? "Deselect All" : "Select All")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.accentColor)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.accentColor.opacity(0.15)))
            }
            .buttonStyle(.plain)
            .disabled(all.isEmpty)
        }
        .padding(.bottom, 4)
    }

    /// Every address not hidden, and every hidden one holding Kaspa. Where quantum ones can't be
    /// used (`excludeQuantum`), only those holding Kaspa, shown but not pickable.
    private func shownEntries(_ all: [SpendingAddressEntry]) -> [SpendingAddressEntry] {
        all
            .filter { (!$0.hidden && !onlyFunded) || $0.balanceSompi > 0 }
            .filter { !excludeQuantum || !$0.isQuantum || $0.balanceSompi > 0 }
            .filter { !$0.isQuantum || $0.address.lowercased() != recipient?.lowercased() }
            // regular ones by number, then the quantum ones by number
            .sorted { ($0.isQuantum ? 1 : 0, $0.index) < ($1.isQuantum ? 1 : 0, $1.index) }
    }

    private func apply(_ shown: [SpendingAddressEntry]) {
        // From this phone's spend marks, as Manage Addresses first shows them: a quantum
        // address that spent has its key on chain.
        var tags: [String: QuantumProtection] = [:]
        for entry in shown where entry.isQuantum {
            let spent = WalletManager.shared.isQuantumAddressSpentLocally(entry.address)
            tags[entry.address] = !spent ? .protected : (entry.balanceSompi > 0 ? .revealedWithFunds : .notProtected)
        }
        if tags != quantumTags { quantumTags = tags }
        if shown != entries { entries = shown }
    }

    /// Then the chain's word, as Manage Addresses asks it: a spend made on another device or
    /// before a restore put the key on chain too, and this list read Quantum Protected for it
    /// (owner, 2026-12-06). "Not spent" answers are reused for 10 minutes, spends for good.
    /// At most 4 walks at once, in the view's task (audit 2026-12-06 L1).
    private func checkQuantum(_ shown: [SpendingAddressEntry]) async {
        let chat = ChatService.shared
        let toCheck = shown.filter { $0.isQuantum && quantumTags[$0.address] == .protected }
        guard !toCheck.isEmpty else { return }
        let funded = Dictionary(toCheck.map { ($0.address, $0.balanceSompi > 0) }, uniquingKeysWith: { first, _ in first })
        var pending = Array(funded.keys).makeIterator()
        await withTaskGroup(of: (String, Bool?).self) { group in
            for _ in 0..<4 {
                guard let address = pending.next() else { break }
                group.addTask { (address, await chat.quantumAddressSpentState(address)) }
            }
            while let (address, spent) = await group.next() {
                if spent == true, quantumTags[address] == .protected {
                    quantumTags[address] = funded[address] == true ? .revealedWithFunds : .notProtected
                }
                guard !Task.isCancelled, let next = pending.next() else { continue }
                group.addTask { (next, await chat.quantumAddressSpentState(next)) }
            }
        }
    }

    private func sectionTitle(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundColor(.secondary)
            .textCase(.uppercase)
    }

    /// Used / Unused for every row. Answers are written in batches, at most every 0.3 s, so the
    /// list redraws a few times rather than once per answer (smoothness audit L2).
    private func checkUsed(_ shown: [SpendingAddressEntry]) async {
        let chat = ChatService.shared
        var all: [(address: String, balance: UInt64)] = shown.map { ($0.address, $0.balanceSompi) }
        if let wallet = WalletManager.shared.currentWallet {
            all.insert((wallet.publicAddress, wallet.balanceSompi ?? 0), at: 0)
        }
        var known = used
        var toProbe: [String] = []
        for item in all {
            if item.balance > 0 {
                known[item.address] = true
            } else if let cached = chat.cachedSpendingAddressUsedState(item.address) {
                known[item.address] = cached
            } else {
                toProbe.append(item.address)
            }
        }
        if known != used { used = known }
        guard !toProbe.isEmpty else { return }
        // Let the step's slide finish before the answers start redrawing the list.
        try? await Task.sleep(nanoseconds: 350_000_000)
        guard !Task.isCancelled else { return }
        var pending = toProbe.makeIterator()
        var batch: [String: Bool] = [:]
        var lastFlush = Date()
        await withTaskGroup(of: (String, Bool?).self) { group in
            for _ in 0..<8 {
                guard let address = pending.next() else { break }
                group.addTask { (address, await chat.spendingAddressUsedState(address)) }
            }
            while let (address, answer) = await group.next() {
                if let answer { batch[address] = answer }
                if !batch.isEmpty, Date().timeIntervalSince(lastFlush) >= 0.3 {
                    used.merge(batch) { _, new in new }
                    batch.removeAll()
                    lastFlush = Date()
                }
                if let next = pending.next() {
                    group.addTask { (next, await chat.spendingAddressUsedState(next)) }
                }
            }
        }
        if !batch.isEmpty { used.merge(batch) { _, new in new } }
    }

    @ViewBuilder
    private func usedTag(_ address: String) -> some View {
        switch used[address] {
        case true?:
            Text("Used")
                .font(.caption2.weight(.bold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.secondary.opacity(0.15)))
        case false?:
            Text("Unused")
                .font(.caption2.weight(.bold))
                .foregroundColor(.green)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.green.opacity(0.15)))
        case nil:
            Text("Checking")
                .font(.caption2.weight(.semibold))
                .foregroundColor(.secondary)
        }
    }

    private func row(title: String, address: String, balance: UInt64?, blockedNote: String? = nil,
                     source: @escaping () -> SendSource) -> some View {
        let isSelected = (address == selected || picks?.wrappedValue.contains { $0.address == address } == true) && blockedNote == nil
        return Button {
            Haptics.impact(.light)
            guard let picks else { return onPick(source()) }
            if isSelected {
                picks.wrappedValue.removeAll { $0.address == address }
            } else {
                picks.wrappedValue.append(source())
            }
        } label: {
          VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(verbatim: title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        // only an empty address says Used / Unused (owner, 2026-12-06); an
                        // unknown balance says neither (audit 2026-12-06 L2)
                        if balance == 0 { usedTag(address) }
                        Spacer(minLength: 8)
                        // whole, on one line beside the name: the tag and the address have theirs to themselves (2026-12-17)
                        Text(verbatim: "\(balance.map(KaspaUnit.plain) ?? "--") \(KaspaUnit.symbol)") // unknown: never 0 (audit 2026-12-06 L2)
                            .font(.subheadline.monospacedDigit())
                            .foregroundColor((balance ?? 0) > 0 ? .primary : .secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .layoutPriority(1)
                    }
                    if let quantum = quantumTags[address] {
                        QuantumProtectionTag(state: quantum)
                    }
                    Text(verbatim: address)
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Image(systemName: blockedNote != nil ? "lock.fill" : (isSelected ? "checkmark.circle.fill" : "circle"))
                    .foregroundColor(isSelected ? .accentColor : .secondary)
            }
            // the address dimmed when it can't be picked; the reason below stays full strength
            .opacity(blockedNote == nil ? 1 : 0.55)
            if let blockedNote {
                BlockedAddressNote(text: blockedNote)
            }
          }
            .padding(14)
            // A flat fill, not the glass: a blur behind every row of a long list cost frames
            // (smoothness audit L2).
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(uiColor: .tertiarySystemFill))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(KPalette.hairline, lineWidth: 0.8)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color.accentColor.opacity(isSelected ? 0.9 : 0), lineWidth: 1.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .disabled(blockedNote != nil)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// Coin Control: `CoinControlView` lives in Views/ColdStorage/ColdStorageView.swift (KaPay's, 2026-11-21).
