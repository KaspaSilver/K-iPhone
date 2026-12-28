import SwiftUI

// Kaspa another wallet left on this seed's other addresses (`OtherWalletFunds`): the line on the import screen, the card in
// Manage Addresses, the question after an import, and the move's Review. It's only ever moved by hand.

/// Under what an import opens: what else these words hold, and an ECDSA wallet's Kaspa, which K can't move.
struct OtherWalletImportNote: View {
    let funds: OtherWalletFunds

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !funds.movable.isEmpty {
                line(OtherWalletFunds.sentence(funds.movable,
                                               one: "These words also hold %@ on 1 other address, likely from the wallet you used before. You can move it to this account after you import.",
                                               many: "These words also hold %@ on %lld other addresses, likely from the wallet you used before. You can move it to this account after you import."),
                     icon: "tray.and.arrow.down.fill", color: .accentColor)
            }
            if !funds.ecdsa.isEmpty {
                line(OtherWalletText.ecdsa(funds), icon: "exclamationmark.triangle.fill", color: .orange)
            }
        }
        .padding(.top, 6)
    }

    private func line(_ text: String, icon: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundColor(color)
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
    }
}

enum OtherWalletText {
    static func found(_ funds: OtherWalletFunds) -> String {
        OtherWalletFunds.sentence(funds.movable,
                                  one: "Your words also hold %@ on 1 other address, likely from the wallet you used before.",
                                  many: "Your words also hold %@ on %lld other addresses, likely from the wallet you used before.")
    }

    static func ecdsa(_ funds: OtherWalletFunds) -> String {
        String(format: AppLocalization.string("These words also hold %@ on ECDSA addresses, a kind K can't use. To bring it here, send it from the wallet you used before to an address in K."),
               locale: AppLocalization.locale, KaspaUnit.amount(OtherWalletFunds.sum(funds.ecdsa)))
    }
}

/// Manage Addresses, under Total Balance, while there's Kaspa to bring in.
struct OtherWalletCard: View {
    let funds: OtherWalletFunds
    let onMove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Kaspa on Other Addresses").font(.headline)
            if !funds.movable.isEmpty {
                Text(verbatim: OtherWalletText.found(funds))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Button {
                    Haptics.impact(.light)
                    onMove()
                } label: {
                    Text("Move to This Account")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Capsule().fill(Color.accentColor))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            if !funds.ecdsa.isEmpty {
                Text(verbatim: OtherWalletText.ecdsa(funds))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(BalanceCardBackground())
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }
}

/// The move: its Review, then its transactions, as any vault action's.
struct OtherWalletMoveView: View {
    var onDone: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var isSending = false

    var body: some View {
        VaultActionView(make: { try await WalletManager.shared.planOtherWalletMove() },
                        onCancel: { dismiss() },
                        onBusy: { isSending = $0 }) { _, _ in
            onDone()
            dismiss()
        }
        .interactiveDismissDisabled()
        .idleSendSheet(busy: isSending)
    }
}

/// Asked once after an import, when nothing else is on screen: move it, or leave it for Manage Addresses.
struct OtherWalletPresenter: ViewModifier {
    let isHeld: Bool

    @ObservedObject private var finder = OtherWalletFinder.shared
    @State private var asksToMove = false
    @State private var ecdsaNote: String?
    @State private var showMove = false
    @State private var task: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .panelQuestion("Kaspa on Other Addresses",
                           note: finder.found.map(OtherWalletText.found) ?? "",
                           isPresented: $asksToMove, choices: [
                .init(title: "Move to This Account", icon: "tray.and.arrow.down") {
                    finder.asked()
                    showMove = true
                },
                .init(title: "Not Now", hint: "It stays in Manage Addresses.", icon: "xmark", showsHint: true) { finder.asked() },
            ])
            .panelNotice("Kaspa on Other Addresses", $ecdsaNote)
            .sheet(isPresented: $showMove) { OtherWalletMoveView() }
            .closesOnRoute { showMove = false }
            .onAppear {
                finder.resumeOwedLook()
                ask(held: isHeld, wanted: finder.shouldAsk)
            }
            // the new values, passed on: `self` in these closures is the view as it was before the change
            .onChange(of: isHeld) { held in ask(held: held, wanted: finder.shouldAsk) }
            .onChange(of: finder.shouldAsk) { wanted in ask(held: isHeld, wanted: wanted) }
            .onDisappear { task?.cancel(); task = nil }
    }

    private func ask(held: Bool, wanted: Bool) {
        guard wanted, !held else { return }
        task?.cancel()
        task = Task { @MainActor in
            while !Task.isCancelled, finder.shouldAsk {
                if !WelcomeGuideView.isOnboardingRunPending, !WalletManager.shared.justCreatedNewWallet, !BackupReminderPresenter.isAsking,
                   !asksToMove, ecdsaNote == nil, !showMove,
                   UIApplication.shared.applicationState == .active, StarterTips.screenIsFree(), let found = finder.found {
                    if found.movable.isEmpty {
                        ecdsaNote = OtherWalletText.ecdsa(found)
                        finder.asked()
                        return
                    }
                    // refused when another panel came first: the binding goes back, and the next look asks again
                    asksToMove = true
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }
}
