import SwiftUI

/// The Wallet tab's Send (owner's design, 2026-11-19): "What are you sending?" first, Kaspa or a
/// token (kUSDT), each with its balance; a tap goes on to that one's steps in the same sheet
/// (`WithdrawKaspaView` or `TokenSendView`).
struct SendAssetChooser: View {
    /// Every hot address together, as the Wallet tab's balance card shows it; nil until known.
    let kaspaTotal: UInt64?
    @EnvironmentObject private var walletManager: WalletManager
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var tokens = TokenWallet.shared

    private enum Choice: Equatable {
        /// From one address or several, ticked on its From step (owner, 2026-12-17; asked here before).
        case kaspa
        /// Kaspa behind a link, yours again if nobody opens it.
        case gift
        case token(WalletToken)
    }

    @State private var choice: Choice?

    var body: some View {
        ZStack {
            switch choice {
            case .none:
                chooser.transition(.asymmetric(insertion: .move(edge: .leading), removal: .move(edge: .leading)))
            case .kaspa:
                if let wallet = walletManager.currentWallet {
                    WithdrawKaspaView(fromAddress: wallet.publicAddress, availableBalanceSompi: wallet.balanceSompi)
                        .transition(.move(edge: .trailing))
                }
            case .gift:
                if let wallet = walletManager.currentWallet {
                    WithdrawKaspaView(fromAddress: wallet.publicAddress, availableBalanceSompi: wallet.balanceSompi, isGift: true)
                        .transition(.move(edge: .trailing))
                }
            case .token(let token):
                TokenSendView(token: token)
                    .transition(.move(edge: .trailing))
            }
        }
    }

    private var chooser: some View {
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text("Send"))
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SendStepQuestion(text: "What are you sending?")
                    option(
                        icon: AnyView(
                            Image("KaspaLogo")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 44, height: 44)
                                .clipShape(Circle())
                        ),
                        title: "Kaspa",
                        subtitle: KaspaUnit.symbol,
                        amount: kaspaTotal.map(KaspaUnit.amount)
                    ) { pick(.kaspa) }
                    ForEach(tokens.tokens) { token in
                        option(
                            icon: AnyView(TokenIcon(token: token, size: 44)),
                            title: LocalizedStringKey(token.symbol),
                            subtitle: AppLocalization.string("Bridged USDT"),
                            amount: tokens.balance(of: token).map { TokenAmount.amount($0, token: token) }
                        ) { pick(.token(token)) }
                    }
                    option(
                        icon: AnyView(
                            Image(systemName: "gift.fill")
                                .font(.title3.weight(.semibold))
                                .foregroundColor(.accentColor)
                                .frame(width: 44, height: 44)
                                .background(Circle().fill(Color.accentColor.opacity(0.18)))
                        ),
                        title: "Kaspa Gift",
                        subtitle: AppLocalization.string("A QR code or link anyone can open. Yours again if they don't."),
                        amount: ""
                    ) { pick(.gift) }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
        }
        .background(Color(.systemBackground))
        .task { await tokens.refreshIfStale() }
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

    private func pick(_ next: Choice) {
        Haptics.impact(.light)
        withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { choice = next }
    }

    private func option(icon: AnyView, title: LocalizedStringKey, subtitle: String, amount: String?,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                icon
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.headline)
                            .foregroundColor(.primary)
                    }
                    Text(verbatim: subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 8)
                Text(verbatim: amount ?? "--")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Image(systemName: "chevron.forward")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(sendKaspaGlass(cornerRadius: 20))
            .contentShape(RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(.plain)
    }
}
