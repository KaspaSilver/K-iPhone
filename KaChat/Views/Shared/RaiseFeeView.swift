import SwiftUI

/// A payment still waiting, on its Review again with the fee controls of any send (owner, 2026-12-17): only the fee can change. Swiped, the
/// same payment goes out again with the same coins, and the network takes whichever pays more: never both (`SlowSends`).
struct RaiseFeeView: View {
    @ObservedObject private var sends = SlowSends.shared
    /// The first try's id, which stays its name.
    let id: String
    let onDone: () -> Void
    /// The new id of each try.
    var onReplaced: ((String) -> Void)? = nil

    /// As it was when this opened: it may land, and go from the list, while the screen is up.
    @State private var item: SlowSends.Pending?
    @State private var quote: SlowSends.Quote?
    @State private var tier: WithdrawFeeTier = .normal
    /// A fee of one's own, or the one suggested to start with.
    @State private var typedFee: UInt64?
    @State private var isLoading = true
    @State private var isEditing = false
    @State private var draft = ""
    @State private var isSending = false
    @State private var errorMessage: String?
    @State private var sent: SentTransaction?
    @State private var waiting: SwipeUpWaiting?
    /// The Still Waiting look that's current: an older one waking on the beat stops (audit 2026-12-21 B3).
    @State private var waitingRound = 0
    @State private var pendingHighFee: UInt64?

    /// A speed scales what the network asks now (the suggestion), never the stuck fee, which can't replace itself (audit 2026-12-17-2).
    private var fee: UInt64? {
        if let typedFee { return typedFee }
        if let quote {
            let scaled = quote.suggested.multipliedReportingOverflow(by: tier.multiplier)
            return min(max(scaled.overflow ? quote.most : scaled.partialValue, quote.least), quote.most)
        }
        return item.map { $0.fee.multipliedReportingOverflow(by: tier.multiplier).partialValue }
    }
    /// "Use a High Fee?" was answered yes for this fee.
    @State private var acceptedHighFee: UInt64?
    @State private var asksHighFee = false
    private var takesFromAmount: Bool { (item?.outputs.count ?? 2) < 2 }
    private var amount: UInt64 {
        guard let item else { return 0 }
        guard takesFromAmount, let fee, let outputs = item.outputs(fee: fee) else { return item.sompi }
        return outputs[0].sompi
    }
    private var problem: String? {
        guard let item, let fee, !isLoading else { return nil }
        if item.isSpentOn { return SlowSends.Failure.dependedOn.errorDescription }
        if quote == nil || item.outputs(fee: fee) == nil, fee > item.fee {
            return (item.amountIsFixed ? SlowSends.Failure.amountFixed : SlowSends.Failure.notEnough).errorDescription
        }
        return item.replaces(at: fee) ? nil : String(format: AppLocalization.string("It pays %@ now. Pick a higher fee."), "\(KaspaUnit.plain(item.fee)) \(KaspaUnit.symbol)")
    }

    var body: some View {
        Group {
            if isEditing {
                SendFeeEditorScreen(draft: $draft, minimumSompi: quote?.least ?? item?.fee, onCancel: { isEditing = false }) { typed in
                    if typed > MessageFeeLimit.maxSompi { pendingHighFee = typed } else { use(typed) }
                }
                .highFeeQuestion(isPresented: pendingHighFee != nil, note: AppLocalization.string("This is much more than the network needs."),
                                 onUse: { if let typed = pendingHighFee { use(typed); acceptedHighFee = typedFee }; pendingHighFee = nil }, onCancel: { pendingHighFee = nil })
            } else {
                review
                    .highFeeQuestion(isPresented: asksHighFee, note: AppLocalization.string("This is much more than the network needs."),
                                     onUse: { asksHighFee = false; acceptedHighFee = fee; send() }, onCancel: { asksHighFee = false })
            }
        }
        .idleSendSheet(busy: isSending && waiting == nil)
        .onAppear { SlowSends.shared.hold(id) }
        .task { await load() }
        .onDisappear {
            waiting = nil
            SlowSends.shared.leave(id)
        }
    }

    private func use(_ typed: UInt64) {
        typedFee = max(typed, quote?.least ?? 0)
        isEditing = false
    }

    private func load() async {
        guard let found = item ?? sends.pending(id) else {
            isLoading = false
            errorMessage = SlowSends.Failure.gone.errorDescription
            return
        }
        item = found
        isLoading = true
        quote = await sends.quote(found)
        if typedFee == nil { typedFee = quote?.suggested }
        isLoading = false
    }

    private var review: some View {
        SwipeUpToSendScrollView(
            screenTitle: "Review",
            onCancel: onDone,
            title: "Swipe up to Send",
            isBusy: isSending,
            isEnabled: item != nil && fee != nil && problem == nil && !isLoading && !isSending,
            amountSompi: amount,
            recipient: item.map { SlowSends.name($0.recipient) },
            sent: sent,
            failureMessage: errorMessage,
            waiting: waiting,
            onDone: onDone,
            action: send
        ) {
            VStack(spacing: 18) {
                if let item {
                    VStack(spacing: 4) {
                        Text("You're sending").font(.subheadline).foregroundColor(.secondary)
                        Text(verbatim: "\(KaspaUnit.plain(amount)) \(KaspaUnit.symbol)")
                            .font(.system(size: 34, weight: .bold, design: .rounded))
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                    }
                    .padding(.top, 8)
                    note(SlowSends.waitingText(seconds: quote?.seconds), icon: "hourglass")
                    VStack(alignment: .leading, spacing: 14) {
                        SendReviewParty(label: "To", address: item.recipient, fallbackName: SlowSends.knownName(item.recipient), isRecipient: true)
                        Divider()
                        ForEach(Array(Set(item.coins.map(\.address))).sorted(), id: \.self) { address in
                            SendReviewParty(label: "From", address: address, fallbackName: SlowSends.name(address))
                        }
                        Divider()
                        HStack {
                            Text("Total").foregroundColor(.secondary)
                            Spacer()
                            Text(verbatim: fee.map { "\(KaspaUnit.plain(amount.addingSaturated($0))) \(KaspaUnit.symbol)" } ?? "—")
                                .fontWeight(.semibold)
                                .monospacedDigit()
                        }
                    }
                    .font(.subheadline)
                    .padding(14)
                    .background(sendKaspaGlass(cornerRadius: 20))
                    SendFeeControls(
                        feeTier: Binding(get: { tier }, set: { tier = $0; typedFee = nil }),
                        isEditingFee: .constant(false), customFeeText: .constant(""),
                        isEstimatingFee: isLoading,
                        feeText: fee.map { "\(KaspaUnit.plain($0)) \(KaspaUnit.symbol)" },
                        onStartEditing: {}, onCommit: {}, showsCoinControl: false,
                        onEditFee: {
                            draft = fee.map { KaspaUnit.plain($0) } ?? ""
                            isEditing = true
                        },
                        isCustomFee: typedFee != nil, alwaysFull: true)
                    if takesFromAmount {
                        note(AppLocalization.string("Nothing was left over from this payment, so the extra fee comes out of the amount."), icon: "info.circle")
                    }
                }
                if let message = problem ?? errorMessage {
                    Text(verbatim: message).font(.footnote).foregroundColor(.red).multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
    }

    private func note(_ text: String, icon: String) -> some View {
        Label {
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        } icon: { Image(systemName: icon).foregroundColor(.orange) }
            .font(.footnote)
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func send() {
        guard let item, let fee, !isSending else { return }
        // past 1 KAS it's asked, whichever way the fee was set (audit 2026-12-17-2)
        if fee > MessageFeeLimit.maxSompi, acceptedHighFee != fee {
            asksHighFee = true
            return
        }
        isSending = true
        errorMessage = nil
        let name = SlowSends.name(item.recipient), sompi = amount
        Task {
            do {
                let txId = try await sends.raise(item.id, to: fee)
                // only once a node took it: with its answer lost, whatever names the payment stays on the try before (`follows`)
                if sends.pending(item.id)?.follows == nil { onReplaced?(txId) }
                await finish(txId, name: name, sompi: sompi)
            } catch {
                // the first one got there by itself
                if case SlowSends.Failure.landed = error {
                    let landed = sends.landedTry(item.id)
                    sent = SentTransaction(txId: landed?.txId ?? item.txIds.last ?? item.id, amountSompi: landed?.sompi ?? item.sompi, recipient: name)
                } else {
                    errorMessage = UserFacingError.message(for: error)
                    await load()
                }
                isSending = false
            }
        }
    }

    private func finish(_ txId: String, name: String, sompi: UInt64) async {
        let now = await sends.landing(of: txId)
        if now == .waiting {
            waiting = SwipeUpWaiting(text: SlowSends.waitingText(seconds: nil), onRaise: {
                waiting = nil
                isSending = false
                typedFee = nil
                item = sends.pending(id) ?? item
                Task { await load() }
            }, onLeave: onDone)
            // it may still get there while this is read
            waitingRound += 1
            let round = waitingRound
            var quickLooks = 4
            while waiting != nil {
                // after its first ten seconds, four looks five seconds apart (a payment just landing turns to Sent soon), then one on
                // the shared beat, only while K is active (audit 2026-12-21 B3)
                if quickLooks > 0 {
                    quickLooks -= 1
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                } else {
                    await ForegroundBeat.sleepUntilNextBeat(offset: 4)
                }
                await AppActiveGate.untilActive()
                guard waiting != nil, waitingRound == round else { break }
                let now = await sends.landing(of: txId, within: 0.5)
                guard waiting != nil, waitingRound == round else { break }
                if case .landed(let landed) = now {
                    waiting = nil
                    sent = SentTransaction(txId: landed, amountSompi: sends.landedSompi(landed) ?? sompi, recipient: name)
                    isSending = false
                }
            }
            return
        }
        var final = txId
        if case .landed(let landed) = now { final = landed }
        sent = SentTransaction(txId: final, amountSompi: sends.landedSompi(final) ?? sompi, recipient: name)
        isSending = false
    }
}

extension SlowSends {
    /// Why it's waiting, with about how long when the network says.
    static func waitingText(seconds: Double?) -> String {
        let busy = AppLocalization.string("The network is busy, so this payment is still waiting to get into a block.")
        guard let seconds, seconds.isFinite, seconds >= 60 else { return busy }
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.maximumUnitCount = 1
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.calendar?.locale = AppLocalization.locale
        guard seconds < 7 * 86_400, let time = formatter.string(from: seconds) else { return busy }
        return busy + " " + String(format: AppLocalization.string("At its fee that could take about %@."), time)
    }

    /// From its banner or its row in the bell, over whatever is up.
    static func open(_ id: String) {
        guard let item = shared.pending(id) else { return }
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState != .unattached }
        guard let top = TopSheet.current() ?? (scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first)?.rootViewController else { return }
        TopSheet.present(RaiseFeeSheet(id: item.id), over: top)
    }
    /// A tapped notification: its own payment, once the account is loaded (a cold start opens before it is); a "didn't go through" one
    /// opens the bell, as nothing is left to raise (audit 2026-12-17-2).
    static func openTapped(_ tapped: String) {
        if tapped.hasSuffix("-dropped") {
            NotificationsRoute.pending = true
            NotificationCenter.default.post(name: .openAllNotifications, object: nil)
            return
        }
        let id = tapped.hasPrefix("slow-") ? String(tapped.dropFirst(5)) : tapped
        Task { @MainActor in
            var tries = 0
            while tries < 60 {
                if WalletManager.shared.currentWallet != nil, shared.pending(id) != nil || tries >= 6 { break }
                tries += 1
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            // the tabs are up first
            try? await Task.sleep(nanoseconds: 500_000_000)
            open(id)
        }
    }
}

struct RaiseFeeSheet: View {
    let id: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        RaiseFeeView(id: id, onDone: { dismiss() })
            .sendKaspaSheetSizing()
            .interactiveDismissDisabled()
    }
}
