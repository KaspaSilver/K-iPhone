import SwiftUI

// MARK: - Activity

/// One line of a token's history, drawn like a transaction on a Kaspa address's page (Manage
/// Addresses): the circled arrow, Received or Sent in its colour, the transaction id, the date
/// and time; on the right the signed amount, the fee when this phone paid it, and the explorer
/// mark. A tap opens the transaction in the explorer.
struct TokenActivityRow: View {
    let token: WalletToken
    let row: TokenActivity
    @EnvironmentObject private var settingsViewModel: SettingsViewModel

    var body: some View {
        Button {
            guard let txid = row.txid,
                  let url = settingsViewModel.settings.kaspaExplorer.txURL(for: txid) else { return }
            Haptics.impact(.light)
            KaChatLinkRouter.openAnywhere(url)
        } label: {
            content
        }
        .buttonStyle(.plain)
    }

    private var content: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundColor(tint)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundColor(tint)
                    if row.pending {
                        Text("Pending")
                            .font(.caption2.weight(.bold))
                            .foregroundColor(.orange)
                    }
                }
                Text(verbatim: row.txid ?? row.counterparty)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(row.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(verbatim: sign + TokenAmount.amount(row.units, token: token))
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .foregroundColor(tint)
                    .monospacedDigit()
                if let fee = row.fee {
                    Text(verbatim: String(format: AppLocalization.string("Fee %@"), Self.feeText(fee)))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                if row.txid != nil {
                    Image(systemName: "arrow.up.right.square")
                        .font(.caption)
                        .foregroundColor(.accentColor)
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    /// The fee exactly, trailing zeros trimmed ("0.0002 KAS"), as the send screens write KAS
    /// (audit 2026-12-01-2 L39: four places hid part of it).
    static func feeText(_ sompi: UInt64) -> String {
        KaspaUnit.amount(sompi)
    }

    private var isIn: Bool { row.kind == .received || row.kind == .bridged || row.kind == .swapped }

    /// A combine moves nothing in or out: no sign.
    private var sign: String { row.kind == .combined ? "" : (isIn ? "+" : "-") }

    private var tint: Color {
        switch row.kind {
        case .received, .bridged, .swapped: return .green
        case .sent: return .red
        case .combined: return .accentColor
        }
    }

    private var icon: String {
        switch row.kind {
        case .received, .bridged: return "arrow.down.circle.fill"
        case .sent: return "arrow.up.circle.fill"
        case .swapped: return "arrow.triangle.2.circlepath.circle.fill"
        case .combined: return "arrow.triangle.merge"
        }
    }

    private var title: LocalizedStringKey {
        switch row.kind {
        case .received: return "Received"
        case .sent: return "Sent"
        case .swapped: return "Swapped"
        case .bridged: return "Bridged In"
        case .combined: return "Combined Coins"
        }
    }
}

// MARK: - Receive

/// Receive a token, on the shared receive screen (`AddressReceiveView`). Fresh Address first
/// (owner's call, 2026-11-19: privacy from the start): a brand-new regular address of yours, so
/// the payment can't be tied to your name; or the Chatting Address, which shows your .kachat name
/// and profile. From an address's own page (`fixedHolding`) it shows that address only. A fresh
/// address goes on Manage Addresses' list once it's copied or shared.
struct TokenReceiveSheet: View {
    let token: WalletToken
    let chattingAddress: String
    /// Receive on this address only (its own page's Receive): no Fresh / Chatting choice.
    var fixedHolding: TokenHolding? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var useFresh = true
    @State private var fresh: (index: Int, address: String)?
    /// The fresh address was copied or shared: it's being revealed, so its hold isn't let go.
    @State private var freshHandedOut = false

    private var shownAddress: String {
        if let fixedHolding { return fixedHolding.address }
        return useFresh ? (fresh?.address ?? "") : chattingAddress
    }

    private var privacyNote: ReceiveNote {
        if let fixedHolding { return fixedHolding.isChatting ? ReceiveNotes.chattingAddress : ReceiveNotes.spendingAddress }
        return useFresh ? ReceiveNotes.freshAddress : ReceiveNotes.chattingAddress
    }

    var body: some View {
        NavigationStack {
            AddressReceiveView(
                title: String(format: AppLocalization.string("Receive %@"), token.symbol),
                address: shownAddress,
                addressLabel: fixedHolding?.label,
                privacyNote: privacyNote,
                notes: [
                    ReceiveNote(kind: .allowed, text: String(format: AppLocalization.string("Only %@ on Kaspa, or KAS, can be sent here."), token.symbol)),
                    ReceiveNote(kind: .warning, text: AppLocalization.string("Don't send USDT from Ethereum, BNB Chain or an exchange to this address: it would be lost. Bridge it to Kaspa on Trestly first.")),
                ],
                onHandedOut: revealIfFresh,
                icon: { TokenIcon(token: token, size: 34) },
                choices: {
                    if fixedHolding == nil {
                        HStack(spacing: 10) {
                            SelectablePill(title: "Fresh Address", selected: useFresh) { useFresh = true }
                            SelectablePill(title: accountWord("Chatting Address"), selected: !useFresh) { useFresh = false }
                        }
                    }
                }
            )
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            if fresh == nil, fixedHolding == nil { fresh = TokenWallet.shared.freshReceiveAddress(for: .kusdtReceive) }
        }
        // found used on chain while shown: the next one instead (audit 2026-12-08-2 L13)
        .onReceive(NotificationCenter.default.publisher(for: .freshSlotPassedOver)) { note in
            guard fixedHolding == nil, !freshHandedOut,
                  note.userInfo?["purpose"] as? String == WalletManager.FreshSlotPurpose.kusdtReceive.rawValue,
                  note.userInfo?["index"] as? Int == fresh?.index else { return }
            fresh = TokenWallet.shared.freshReceiveAddress(for: .kusdtReceive)
        }
        // a second on screen counts as handed out, as Kaspa's Receive: it may be photographed, never copied (audit
        // 2026-12-08-2 L14)
        .task(id: "\(useFresh)-\(fresh?.index ?? -1)") {
            guard fixedHolding == nil, useFresh, fresh != nil, !freshHandedOut else { return }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            revealIfFresh()
        }
        .onDisappear {
            // shown but never handed out: other screens may give it out (audit 2026-11-29)
            if fixedHolding == nil, !freshHandedOut { TokenWallet.shared.releaseFreshReceiveAddress(for: .kusdtReceive) }
        }
    }

    /// A fresh address handed out goes on the list (and is watched) from now on.
    private func revealIfFresh() {
        guard fixedHolding == nil, useFresh, let fresh else { return }
        freshHandedOut = true
        Task { await TokenWallet.shared.revealFreshReceiveAddress(fresh.index) }
    }
}
