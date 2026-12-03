import SwiftUI

/// Settings > Chats & Posts, the Posts sections: the switch for the whole feature (owner, 2026-12-03: it was
/// in Kaspa Hub's list until Posts moved to the dock), the cool down (the 5-second Undo window every
/// action waits out, or none), and who's muted or blocked.
struct PostsSettingsSections: View {
    @EnvironmentObject private var settingsViewModel: SettingsViewModel
    @ObservedObject private var moderationStore = KaPostsModerationStore.shared
    @ObservedObject private var layout = DockLayout.shared
    /// Posts would be turned off: asked first, with how many scheduled posts that cancels.
    @State private var turningOff: Int?

    private var isOn: Bool { !layout.hidden.contains(.kaposts) }

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { isOn && turningOff == nil },
                set: { on in
                    guard on != isOn else { return }
                    if on {
                        set(on: true)
                    } else {
                        turningOff = KaPostsScheduledStore.shared.scheduledCountForCurrentAccount()
                    }
                }
            )) {
                Label("Posts", systemImage: AppTab.kaposts.icon)
            }
            .alert("Turn Off Posts?", isPresented: Binding(get: { turningOff != nil }, set: { if !$0 { turningOff = nil } })) {
                Button("Turn Off Posts", role: .destructive) {
                    turningOff = nil
                    set(on: false)
                }
                Button("Cancel", role: .cancel) { turningOff = nil }
            } message: {
                Text(verbatim: turnOffMessage)
            }
            if isOn {
                Toggle("Cool down before post", isOn: Binding(
                    get: { settingsViewModel.settings.kaPostsCooldownEnabled },
                    set: { enabled in
                        guard enabled != settingsViewModel.settings.kaPostsCooldownEnabled else { return }
                        settingsViewModel.settings.kaPostsCooldownEnabled = enabled
                        settingsViewModel.saveSettings()
                    }
                ))
            }
        } header: {
            Text("Posts")
        } footer: {
            if isOn {
                Text(settingsViewModel.settings.kaPostsCooldownEnabled
                     ? "Posts, comments, likes, reposts, votes, edits and deletes wait 5 seconds, with an Undo, before they go on chain."
                     : "Posts, comments, likes, reposts, votes, edits and deletes go on chain at once, with no Undo.")
            }
        }
        // From Posts' own menu, which is gone (owner, 2026-12-02).
        if isOn {
            Section {
                moderationLink(.muted, count: moderationStore.muted.count)
                moderationLink(.blocked, count: moderationStore.blocked.count)
            }
        }
    }

    /// The dock is rebuilt with or without Posts, which closes Settings back to Profile.
    private func set(on: Bool) {
        var hidden = layout.hidden
        if on { hidden.remove(.kaposts) } else { hidden.insert(.kaposts) }
        Haptics.success()
        layout.setHidden(hidden)
    }

    /// Turning Posts off cancels this account's scheduled posts (their words go to Drafts). Other saved
    /// accounts' are cancelled when they next sign in (audit 2026-12-01-2 M6).
    private var turnOffMessage: String {
        let what = AppLocalization.string("Turning Posts off turns the whole feature off: it leaves Profile, and its notifications stop.")
        guard let count = turningOff, count > 0 else { return what }
        let scheduled = count == 1
            ? AppLocalization.string("1 scheduled post will be cancelled. Its text is kept in Drafts.")
            : String(format: AppLocalization.string("%d scheduled posts will be cancelled. Their text is kept in Drafts."), locale: AppLocalization.locale, count)
        return what + " " + scheduled
    }

    private func moderationLink(_ kind: KaPostsModerationList.Kind, count: Int) -> some View {
        NavigationLink {
            KaPostsModerationList(kind: kind)
        } label: {
            HStack {
                Label(LocalizedStringKey(kind.title), systemImage: kind.icon)
                Spacer()
                Text(verbatim: "\(count)")
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }
        }
    }
}

/// Settings > Chats & Posts > Tipping: what Tip sends, on a post and in a 1:1 chat's + - Tip In, and the
/// default tip a tap on "Tip" sends at once, with no amount screen in between. The tip is set in KAS
/// or, with the unit tapped, in the app's currency (USD unless changed in Settings): then each
/// tip sends that much worth of KAS at the price of the moment.
struct KaPostsSettingsView: View {
    @EnvironmentObject private var settingsViewModel: SettingsViewModel
    @ObservedObject private var priceService = KasPriceModel.shared
    /// Tips From on the row below, once its page has changed it.
    @ObservedObject private var tipSourceStore = KaPostsTipSourceStore.shared
    @State private var defaultTipText = ""
    @State private var instantTipEnabled = false
    /// The tip amount is being typed: a checkmark beside it locks it in, then it's read-only
    /// with a pencil to change it.
    @State private var editingTip = false
    @FocusState private var tipFieldFocused: Bool
    /// The default tip is typed in `tipCurrency` rather than KAS.
    @State private var tipInFiat = false
    @State private var tipCurrency: AppCurrency = .usDollar
    /// Tip In: Kaspa, kUSDT, or nil to ask each time.
    @State private var tipAsset: KaPostsTipAsset?

    /// What the amount starts at when the switch goes on: the smallest tip the network takes.
    private static var fallbackTipKas: Double { Double(instantTipMinimumSompi) / 100_000_000.0 }

    /// Instant tips go on one tap, with no swipe, so the most one may send: a bigger default tip opens
    /// the tip sheet, whose swipe is the confirmation.
    static let instantTipLimitSompi: UInt64 = 10 * 100_000_000
    /// The smallest default tip: Kaspa's storage mass (KIP-9) refuses a payment output much under
    /// 0.1 KAS whatever coins pay for it, so 0.0021 KAS could never go out. 0.2 KAS, the wallet's
    /// dust threshold, leaves room for the change output too.
    static let instantTipMinimumSompi: UInt64 = KasiaTransactionBuilder.dustThreshold
    static var instantTipMinimumText: String { "\(KaspaUnit.plain(instantTipMinimumSompi)) \(KaspaUnit.symbol)" }
    static let instantTipLimitNotice = "Instant tips are limited to 10 KAS. Swipe up to send this one."

    /// What a Kaspa tip with the saved default ("Send a default tip instantly") does now.
    enum InstantTip {
        /// No default tip: the tip screen asks the amount.
        case none
        /// Send this at once; `fiatText` is the currency amount it was worked out from.
        case send(sompi: UInt64, fiatText: String?)
        /// Above the instant limit (or not a real amount): the tip screen, which says why.
        case overLimit
        /// Under what the network takes.
        case tooSmall
        /// A currency default with no recent price to turn into KAS.
        case noPrice(fiatText: String)
    }

    /// The saved default tip as it stands now (shared by KaPost and a chat's Tip).
    @MainActor
    static func instantTip(_ settings: AppSettings) -> InstantTip {
        if let fiat = settings.kaPostsDefaultTipFiat, fiat > 0 {
            let currency = settings.kaPostsDefaultTipFiatCurrency ?? settings.currency
            let fiatText = formatFiatAmount(fiat, currency: currency)
            guard let price = KasPriceModel.shared.freshPrice(in: currency), price > 0 else { return .noPrice(fiatText: fiatText) }
            guard let sompi = sompi(fiat: fiat, price: price) else { return .overLimit }
            guard sompi >= instantTipMinimumSompi else { return .tooSmall }
            guard sompi <= instantTipLimitSompi else { return .overLimit }
            return .send(sompi: sompi, fiatText: fiatText)
        }
        if let amount = settings.kaPostsDefaultTipSompi, amount > 0 {
            guard amount >= instantTipMinimumSompi else { return .tooSmall }
            guard amount <= instantTipLimitSompi else { return .overLimit }
            return .send(sompi: amount, fiatText: nil)
        }
        return .none
    }

    /// A currency amount in sompi at a KAS price, or nil when the answer isn't a real amount: not
    /// finite, negative, or more than all the KAS there will ever be (`KaspaUnit.maxTypedSompi`).
    /// `UInt64(_:)` traps past `UInt64.max`, so every currency-to-sompi conversion goes through here.
    static func sompi(fiat: Double, price: Double) -> UInt64? {
        guard fiat.isFinite, price.isFinite, fiat >= 0, price > 0 else { return nil }
        let value = (fiat / price * 100_000_000).rounded()
        guard value.isFinite, value >= 0, value <= Double(KaspaUnit.maxTypedSompi) else { return nil }
        return UInt64(value)
    }

    private var tipSourceTitle: String {
        switch SendSource.defaultTip() {
        case .chatting: return AppLocalization.string("Chatting Address")
        case .spending(_, _, let label): return label
        case nil: return AppLocalization.string("Not available")
        }
    }

    var body: some View {
            Form {
                Section {
                    Picker("Tip In", selection: $tipAsset) {
                        Text("Ask Each Time").tag(KaPostsTipAsset?.none)
                        Text(verbatim: "Kaspa").tag(KaPostsTipAsset?.some(.kaspa))
                        Text(verbatim: WalletToken.kusdt.symbol).tag(KaPostsTipAsset?.some(.kusdt))
                    }
                    .onChange(of: tipAsset) { asset in
                        guard asset != settingsViewModel.settings.kaPostsTipAssetInUse else { return }
                        Haptics.selection()
                        settingsViewModel.settings.kaPostsTipAsset = asset
                        // an instant tip is always Kaspa: Ask Each Time and kUSDT turn it off
                        if asset != .kaspa {
                            instantTipEnabled = false
                            settingsViewModel.settings.kaPostsDefaultTipSompi = nil
                            settingsViewModel.settings.kaPostsDefaultTipFiat = nil
                            settingsViewModel.settings.kaPostsDefaultTipFiatCurrency = nil
                        }
                        settingsViewModel.saveSettings()
                    }
                    if tipAsset == .kaspa {
                    Toggle("Send a default tip instantly", isOn: $instantTipEnabled)
                        .onChange(of: instantTipEnabled) { enabled in
                            if enabled {
                                // No Face ID: sends don't ask (owner's call, 2026-11-13).
                                guard settingsViewModel.settings.kaPostsDefaultTipSompi == nil,
                                      settingsViewModel.settings.kaPostsDefaultTipFiat == nil else { return }
                                // starts at 0.2 KAS (anything left from before that the network
                                // wouldn't take is replaced too)
                                if defaultTipText.trimmingCharacters(in: .whitespaces).isEmpty
                                    || (typedAmount ?? 0) <= 0 || tipBelowMinimum {
                                    tipInFiat = false
                                    defaultTipText = Self.trimmed(Self.fallbackTipKas)
                                }
                                editingTip = false
                                commitDefaultTip()
                            } else {
                                settingsViewModel.settings.kaPostsDefaultTipSompi = nil
                                settingsViewModel.settings.kaPostsDefaultTipFiat = nil
                                settingsViewModel.settings.kaPostsDefaultTipFiatCurrency = nil
                                settingsViewModel.saveSettings()
                            }
                        }
                    if instantTipEnabled {
                        HStack {
                            if tipInFiat {
                                Text(verbatim: currencySymbol(for: tipCurrency))
                                    .font(.headline)
                                    .foregroundColor(.secondary)
                                    .frame(minWidth: 22)
                            } else {
                                Image("KaspaLogo")
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 22, height: 22)
                            }
                            TextField("1", text: $defaultTipText)
                                .keyboardType(.decimalPad)
                                .focused($tipFieldFocused)
                                .disabled(!editingTip)
                                .foregroundColor(editingTip ? .primary : .secondary)
                                .onSubmit { lockTip() }
                                // Nothing is saved while typing: the checkmark saves, and so does
                                // the keyboard closing some other way, with an amount that can go out.
                                .onChange(of: tipFieldFocused) { focused in
                                    guard !focused else { return }
                                    editingTip = false
                                    // left empty, zero or too small: show the saved tip again
                                    if tipAmountIsValid { commitDefaultTip() } else { showSavedTip() }
                                }
                            // Beside the value: a checkmark locks the amount in (or, with an amount
                            // that can't go out, puts the saved one back) and closes the keyboard,
                            // then a pencil opens it again.
                            Button {
                                if editingTip {
                                    lockTip()
                                } else {
                                    Haptics.selection()
                                    editingTip = true
                                    // a turn later, once the field is enabled and can take focus
                                    DispatchQueue.main.async { tipFieldFocused = true }
                                }
                            } label: {
                                Image(systemName: editingTip ? "checkmark" : "pencil")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundColor(editingTip ? .black : .accentColor)
                                    .frame(width: 32, height: 32)
                                    .background(Circle().fill(editingTip ? Color.accentColor : Color.accentColor.opacity(0.12)))
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(Text(editingTip ? "Done" : "Edit"))
                            // Tap to set the tip in the other unit.
                            Button(action: switchTipUnit) {
                                HStack(spacing: 4) {
                                    Text(verbatim: tipInFiat ? tipCurrency.code : KaspaUnit.symbol)
                                    Image(systemName: "arrow.up.arrow.down")
                                        .font(.caption.weight(.semibold))
                                }
                                .foregroundColor(.accentColor)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(Text(verbatim: tipInFiat
                                ? String(format: AppLocalization.string("Tip in %@, switch to KAS"), tipCurrency.code)
                                : String(format: AppLocalization.string("Tip in KAS, switch to %@"), settingsViewModel.settings.currency.code)))
                        }
                        // a full-width line under the amount, not one starting at the unit button
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                    }
                    }
                    if tipAsset != .kusdt {
                    NavigationLink {
                        TipSourcePage()
                    } label: {
                        HStack {
                            Text("Tips From")
                            Spacer()
                            Text(verbatim: tipSourceTitle)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                    }
                } header: {
                    Text("Tipping")
                } footer: {
                    if tipAsset == nil {
                        Text("Tip asks whether to send Kaspa or kUSDT each time.")
                    } else if tipAsset == .kusdt {
                        Text("Tip sends kUSDT to their chatting address. kUSDT tips aren't counted on a post.")
                    } else if instantTipEnabled {
                        VStack(alignment: .leading, spacing: 6) {
                            if tipBelowMinimum {
                                Text(verbatim: String(format: AppLocalization.string("The smallest tip the network takes is %@."),
                                                      Self.instantTipMinimumText))
                                    .foregroundColor(.red)
                            }
                            Text(verbatim: tipFooter)
                        }
                    }
                }
            }
            .navigationTitle("Tipping")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                let settings = settingsViewModel.settings
                tipCurrency = settings.currency
                tipAsset = settings.kaPostsTipAssetInUse
                if settings.kaPostsDefaultTipFiat ?? 0 > 0 || settings.kaPostsDefaultTipSompi ?? 0 > 0 {
                    instantTipEnabled = true
                    showSavedTip()
                }
            }
    }

    /// The amount typed, as a number (either unit).
    private var typedAmount: Double? {
        // The KAS parser reads any decimal number (the locale's comma included, up to 8 places).
        KaspaUnit.sompi(fromUserText: defaultTipText).map { Double($0) / 100_000_000.0 }
    }

    /// The typed tip in sompi: as typed in KAS, or worked out at today's price for a currency
    /// (nil without a price).
    private var typedSompi: UInt64? {
        guard let amount = typedAmount, amount > 0 else { return nil }
        guard tipInFiat else { return KaspaUnit.sompi(fromUserText: defaultTipText) }
        guard let price = tipPrice(in: tipCurrency), price > 0 else { return nil }
        return Self.sompi(fiat: amount, price: price)
    }

    /// A currency amount worth more KAS than can exist at today's price: not a tip, not saved.
    private var tipOutOfRange: Bool {
        guard tipInFiat, let amount = typedAmount, amount > 0,
              let price = tipPrice(in: tipCurrency), price > 0 else { return false }
        return Self.sompi(fiat: amount, price: price) == nil
    }

    /// The KAS price a currency tip is measured at here: the fresh one tips are sent at
    /// (`KasPriceModel.freshPrice`) when there is one, else the last known.
    private func tipPrice(in currency: AppCurrency) -> Double? {
        priceService.freshPrice(in: currency) ?? priceService.price(in: currency)
    }

    /// An amount that can be saved: above zero and not under the network's minimum.
    private var tipAmountIsValid: Bool {
        (typedAmount ?? 0) > 0 && !tipBelowMinimum && !tipOutOfRange
    }

    /// Under the smallest tip the network takes (`instantTipMinimumSompi`): not saved.
    private var tipBelowMinimum: Bool {
        guard let sompi = typedSompi else { return false }
        return sompi < Self.instantTipMinimumSompi
    }

    /// What a tip sends: in KAS, or the currency amount with what it comes to in KAS today.
    private var tipFooter: String {
        tipAmountFooter + " " + AppLocalization.string("Up to 10 KAS goes out without asking; a bigger tip opens the tip screen.")
    }

    private var tipAmountFooter: String {
        guard tipInFiat else {
            return AppLocalization.string("Tap the unit to set the tip in your currency instead.")
        }
        let price = tipPrice(in: tipCurrency)
        if let amount = typedAmount, amount > 0, let price, price > 0 {
            return String(format: AppLocalization.string("Each tip sends %@ worth of KAS at the price of the moment - about %@ KAS now."),
                          formatFiatAmount(amount, currency: tipCurrency), formatKasAmountPlain(amount / price))
        }
        return AppLocalization.string("Each tip sends this much worth of KAS at the price of the moment.")
    }

    /// Flips the tip between KAS and the app's currency, carrying the amount over at today's
    /// price (the number stays as typed when there is no price yet). Saved at once unless the
    /// amount is being typed (then the checkmark saves it). An amount that comes out under the
    /// network's minimum (a currency amount rounds to the cent) puts the saved tip back instead.
    private func switchTipUnit() {
        Haptics.selection()
        let toFiat = !tipInFiat
        let currency = toFiat ? settingsViewModel.settings.currency : tipCurrency
        let price = tipPrice(in: currency)
        var newText = defaultTipText
        if let amount = typedAmount, amount > 0, let price, price > 0 {
            newText = toFiat ? Self.fiatText(amount * price, currency: currency) : Self.trimmed(amount / price)
        }
        tipCurrency = currency
        tipInFiat = toFiat
        defaultTipText = newText
        if tipBelowMinimum {
            showSavedTip()
            return
        }
        if !editingTip { commitDefaultTip() }
    }

    /// The saved default tip, in the unit it was saved in.
    private func showSavedTip() {
        let settings = settingsViewModel.settings
        if let fiat = settings.kaPostsDefaultTipFiat, fiat > 0 {
            tipInFiat = true
            tipCurrency = settings.kaPostsDefaultTipFiatCurrency ?? settings.currency
            defaultTipText = Self.fiatText(fiat, currency: tipCurrency)
        } else if let sompi = settings.kaPostsDefaultTipSompi, sompi > 0 {
            tipInFiat = false
            defaultTipText = Self.trimmed(Double(sompi) / 100_000_000.0)
        }
    }

    /// The checkmark (or the keyboard's return): saves the amount and closes the keyboard. One
    /// that can't go out (empty, zero, under the minimum) isn't saved: the saved tip comes back,
    /// so the keyboard can always be closed.
    private func lockTip() {
        Haptics.selection()
        if tipAmountIsValid {
            commitDefaultTip()
        } else {
            showSavedTip()
        }
        tipFieldFocused = false
        editingTip = false
    }

    private func commitDefaultTip() {
        guard instantTipEnabled, !tipBelowMinimum else { return }
        if tipInFiat {
            guard let amount = typedAmount, amount > 0 else { return }
            let settings = settingsViewModel.settings
            guard amount != settings.kaPostsDefaultTipFiat || tipCurrency != settings.kaPostsDefaultTipFiatCurrency
                    || settings.kaPostsDefaultTipSompi != nil else { return }
            settingsViewModel.settings.kaPostsDefaultTipFiat = amount
            settingsViewModel.settings.kaPostsDefaultTipFiatCurrency = tipCurrency
            settingsViewModel.settings.kaPostsDefaultTipSompi = nil
        } else {
            guard let sompi = KaspaUnit.sompi(fromUserText: defaultTipText), sompi > 0 else { return }
            guard sompi != settingsViewModel.settings.kaPostsDefaultTipSompi
                    || settingsViewModel.settings.kaPostsDefaultTipFiat != nil else { return }
            settingsViewModel.settings.kaPostsDefaultTipSompi = sompi
            settingsViewModel.settings.kaPostsDefaultTipFiat = nil
            settingsViewModel.settings.kaPostsDefaultTipFiatCurrency = nil
        }
        settingsViewModel.saveSettings()
    }

    /// A currency amount for the field: the currency's decimals (8 for Bitcoin, else 2), trimmed
    /// ("1", "1.5", "0.25").
    private static func fiatText(_ value: Double, currency: AppCurrency) -> String {
        var text = formatCurrencyAmountPlain(value, currency: currency)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    private static func trimmed(_ kas: Double) -> String {
        var text = String(format: "%.8f", kas)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }
}


/// Settings > Chats & Posts > Tipping > Tips From: the address tips leave from unless the tip
/// sheet picks another.
/// The chatting address sends a tip that counts on the post; another address sends it privately
/// (`ChatService.sendPayment`: no post named, nothing counted, nobody listed as the tipper).
private struct TipSourcePage: View {
    @ObservedObject private var tipSourceStore = KaPostsTipSourceStore.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Tips from your Chatting Address count on the post, and you're listed as a tipper. From another address a tip is private: the author gets it, and sees it in your chat, but it doesn't count on the post or name you. A tip in a chat comes from here too.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                OwnAddressList(selected: SendSource.defaultTip()?.address) { picked in
                    let index = picked.spendingIndex
                    guard index != tipSourceStore.index else { return }
                    tipSourceStore.index = index
                    Haptics.selection()
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .navigationTitle("Tips From")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The accounts muted or blocked in Posts, each with its way back (Settings > Chats & Posts).
struct KaPostsModerationList: View {
    enum Kind {
        case muted, blocked

        var title: String { self == .muted ? "Muted" : "Blocked" }
        var icon: String { self == .muted ? "speaker.slash" : "hand.raised" }
        var emptyTitle: String { self == .muted ? "No muted accounts" : "No blocked accounts" }
        var emptyText: String {
            self == .muted
                ? "Accounts you mute disappear from your feeds but can still interact with you."
                : "Blocked accounts are removed everywhere and can't interact with you."
        }
        var actionLabel: String { self == .muted ? "Unmute" : "Unblock" }
    }

    let kind: Kind
    @ObservedObject private var moderationStore = KaPostsModerationStore.shared
    /// Names and pictures as they land.
    @ObservedObject private var identityTicker = IdentityChangeTicker.shared

    var body: some View {
        let addresses = (kind == .muted ? moderationStore.muted : moderationStore.blocked).sorted()
        Group {
            if addresses.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: kind.icon)
                        .font(.scaled(size: 44))
                        .foregroundColor(.secondary)
                    Text(LocalizedStringKey(kind.emptyTitle))
                        .font(.headline)
                    Text(LocalizedStringKey(kind.emptyText))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(addresses, id: \.self) { address in
                        let name = ContactsManager.shared.displayName(for: address)
                        HStack(spacing: 12) {
                            KNSAvatarView(avatarURLString: nil, fallbackText: name, size: 40, contactAddress: address)
                            Text(verbatim: name)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Spacer()
                            Button(LocalizedStringKey(kind.actionLabel)) {
                                Haptics.impact(.light)
                                if kind == .muted {
                                    moderationStore.unmute(address)
                                } else {
                                    moderationStore.unblock(address)
                                }
                            }
                            .font(.caption.weight(.bold))
                            .buttonStyle(.bordered)
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        // a Posts list, so any author's picture may be looked up here too
        .environment(\.avatarLooksUpAnyone, true)
        .navigationTitle(LocalizedStringKey(kind.title))
        .navigationBarTitleDisplayMode(.inline)
    }
}
