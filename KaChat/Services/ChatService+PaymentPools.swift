import Foundation
import Combine
import UIKit

// The payment's From, and what is left of Chats Payment Privacy.
//
// Chats Payment Privacy (fresh spending addresses offered to contacts through invisible
// `addr_pool` envelopes, payments sent to them, `payment_notice` bubbles) was removed on
// 2026-10-13: the person now picks where a payment comes FROM on every send screen (Chatting
// Address or Choose an Address), and payments go to the contact's chatting address. Other
// clients may still send `addr_pool` / `addr_pool_request`; they are swallowed so they never
// show as text.
//
// `payment_notice` lives on for one job (XP-022): a chat payment sent From a spending address
// is a plain transfer the payee can't place, so the chatting address sends a notice naming it
// right after, and both sides file it in their 1:1 chat. A notice for a payment to any other
// address (an old app paying one of our former pool addresses) is dropped (XP-023).

extension ChatService {
    /// The address a payment is funded from: the chatting address (nil, the default From) or
    /// the spending address at `spendingIndex` (Choose an Address).
    func paymentFundingSourceAddress(spendingIndex: Int? = nil) throws -> String {
        guard let wallet = WalletManager.shared.currentWallet else {
            throw KasiaError.walletNotFound
        }
        guard let spendingIndex else { return wallet.publicAddress }
        guard let address = WalletManager.shared.spendingAddress(at: spendingIndex) else {
            throw KasiaError.walletNotFound
        }
        return address
    }

    // MARK: - Chat payments From a spending address

    /// Tells the chat about a payment just sent From a spending address: an encrypted
    /// `payment_notice` from the chatting address, so the payee's app files the payment (and its
    /// memo, which travels only here) in the chat with us. Our own bubble is already there.
    /// Fire-and-forget: if it fails, the payee still has the KAS, shown in their self-chat.
    /// `owner`: the account that made the payment, captured before its first await. After a switch the notice is
    /// kept under it, never sent from the other account's chatting address (audit 2026-12-20 M2). `replaces`: the
    /// try this one's fee raise took the place of, so both sides drop that one's bubble (M1).
    func sendSpendingPaymentNotice(to contact: Contact, txId: String, amountSompi: UInt64, memo: String,
                                   owner: String, replaces: String? = nil) {
        let trimmedMemo = String(memo.trimmingCharacters(in: .whitespacesAndNewlines).prefix(PaymentNoticeContent.maxMemoLength))
        let payload = PaymentPoolCodec.encode(
            PaymentNoticeContent(txId: txId.lowercased(), amountSompi: amountSompi, address: contact.address,
                                 memo: trimmedMemo.isEmpty ? nil : trimmedMemo, replaces: replaces?.lowercased())
        )
        guard !payload.isEmpty else { return }
        guard WalletManager.shared.currentWallet?.publicAddress == owner else {
            keepUnsentNotice(UnsentPaymentNotice(contactAddress: contact.address, payload: payload, txId: txId), owner: owner)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.enqueueOutgoingTxOperation {
                    try await self.sendEnvelopeInternal(to: contact, payload: payload, owner: owner)
                }
                AppLog.log("[ChatService] Sent payment_notice for %@", String(txId.prefix(12)))
            } catch {
                // usually an empty chatting address: kept, and sent once it has KAS (IOS-086)
                AppLog.log("[ChatService] payment_notice send failed for %@, kept for later: %@",
                           String(txId.prefix(12)), error.localizedDescription)
                self.keepUnsentNotice(UnsentPaymentNotice(contactAddress: contact.address, payload: payload, txId: txId),
                                      owner: owner)
            }
        }
    }

    /// A payment From a spending address whose send got no answer (`SendOutcomeUnknownError`):
    /// its `payment_notice` waits until the payment shows up (C5). In memory: a week at most.
    struct OwedSpendingNotice {
        let contactAddress: String
        let amountSompi: UInt64
        let memo: String
        let owner: String
        let at: Date
    }

    /// The Not confirmed payment `txId` turned out Sent: the notice it owes goes now, from the
    /// account that made it only.
    func sendOwedSpendingNoticeIfAny(txId: String, contactAddress: String) {
        let key = txId.lowercased()
        owedSpendingNotices = owedSpendingNotices.filter { Date().timeIntervalSince($0.value.at) < 7 * 24 * 3600 }
        guard let owed = owedSpendingNotices[key],
              owed.contactAddress.lowercased() == contactAddress.lowercased() else { return }
        guard WalletManager.shared.currentWallet?.publicAddress == owed.owner else { return }
        guard let contact = contactsManager.getContact(byAddress: owed.contactAddress) else { return }
        owedSpendingNotices.removeValue(forKey: key)
        sendSpendingPaymentNotice(to: contact, txId: key, amountSompi: owed.amountSompi, memo: owed.memo, owner: owed.owner)
    }

    // MARK: - Notices waiting for the chatting address

    struct UnsentPaymentNotice: Codable, Equatable {
        let contactAddress: String
        let payload: String
        let txId: String
    }

    private var unsentNoticesKey: String? {
        WalletManager.shared.currentWallet.map { Self.unsentNoticesKey(owner: $0.publicAddress) }
    }

    private static func unsentNoticesKey(owner: String) -> String {
        "kachat_unsent_payment_notices.\(owner.lowercased())"
    }

    private var unsentNotices: [UnsentPaymentNotice] {
        guard let key = unsentNoticesKey else { return [] }
        return Self.readUnsentNotices(key: key).items
    }

    /// Kept under the account that made the payment (`owner`), never the one active when the send
    /// failed: after a switch, sending it from the other account's chatting address would link the
    /// two accounts on chain.
    private func keepUnsentNotice(_ notice: UnsentPaymentNotice, owner: String?) {
        guard let owner else { return }
        let key = Self.unsentNoticesKey(owner: owner)
        let saved = Self.readUnsentNotices(key: key)
        var list = saved.items
        guard !list.contains(where: { $0.txId == notice.txId }) else { return }
        list.append(notice)
        // notices this build can't read are written back as they were (audit 2026-12-10-4 M1)
        SavedList.save(Array(list.suffix(50)), keeping: saved.unreadable, key: key)
        scheduleUnsentNoticeRetry()
    }

    /// Its payment was replaced (`SlowSends`).
    func dropUnsentNotice(_ txId: String) {
        guard let key = unsentNoticesKey else { return }
        let saved = Self.readUnsentNotices(key: key)
        guard saved.items.contains(where: { $0.txId.lowercased() == txId }) else { return }
        SavedList.save(saved.items.filter { $0.txId.lowercased() != txId }, keeping: saved.unreadable, key: key)
    }

    /// A held notice is usually waiting for the payment's own change to become spendable, which
    /// doesn't change the balance, so the balance watch alone could hold it until some unrelated
    /// payment came in (a contact's kUSDT card arrived minutes late on 2026-11-22 that way). So
    /// it is also tried every 20 seconds while the app is open, for up to 15 minutes.
    func scheduleUnsentNoticeRetry() {
        guard unsentNoticeRetryTask == nil else { return }
        unsentNoticeRetryTask = Task { @MainActor [weak self] in
            let started = Date()
            while !Task.isCancelled, Date().timeIntervalSince(started) < 15 * 60 {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self, !Task.isCancelled else { return }
                if self.unsentNotices.isEmpty { break }
                // nothing while K isn't active: it waits for that, not every 20 s (audit 2026-12-10 L2)
                if !AppActiveGate.isActive {
                    await AppActiveGate.untilActive()
                    guard !Task.isCancelled, Date().timeIntervalSince(started) < 15 * 60 else { break }
                }
                await self.sendUnsentPaymentNotices()
            }
            self?.unsentNoticeRetryTask = nil
        }
    }

    /// Sends the notices that failed for want of KAS on the chatting address - called when its
    /// balance turns positive (`observeChattingBalanceForNotices`). One at a time; any that
    /// still fails stays for next time.
    func sendUnsentPaymentNotices() async {
        guard !sendingUnsentNotices else { return }
        // The account whose notices these are, fixed for the whole run (audit 2026-11-27 R4):
        // after a switch mid-run its notices stay under its own key, never written under (or
        // sent from) the other account's.
        guard let owner = WalletManager.shared.currentWallet?.publicAddress else { return }
        let key = Self.unsentNoticesKey(owner: owner)
        let pending = Self.readUnsentNotices(key: key).items
        guard !pending.isEmpty else { return }
        sendingUnsentNotices = true
        defer { sendingUnsentNotices = false }
        var sent = Set<String>()
        for notice in pending {
            guard WalletManager.shared.currentWallet?.publicAddress == owner else { break }
            // a contact not loaded yet keeps its notice for a later try
            guard let contact = contactsManager.getContact(byAddress: notice.contactAddress) else { continue }
            do {
                _ = try await enqueueOutgoingTxOperation {
                    try await self.sendEnvelopeInternal(to: contact, payload: notice.payload, owner: owner)
                }
                sent.insert(notice.txId)
                AppLog.log("[ChatService] Sent a kept payment_notice for %@", String(notice.txId.prefix(12)))
            } catch {
                // stays for next time
            }
        }
        guard !sent.isEmpty else { return }
        // Read again: a notice kept while these were sending stays. Only the sent ones go.
        let saved = Self.readUnsentNotices(key: key)
        let remaining = saved.items.filter { !sent.contains($0.txId) }
        if remaining.isEmpty, saved.unreadable.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            SavedList.save(remaining, keeping: saved.unreadable, key: key)
        }
    }

    /// One notice at a time: one this build can't read is kept as it was, a blob that isn't a list is set
    /// aside before anything writes the key again (audit 2026-12-10-4 M1).
    private static func readUnsentNotices(key: String) -> (items: [UnsentPaymentNotice], unreadable: [Data]) {
        SavedList.load(UnsentPaymentNotice.self, key: key) ?? (items: [], unreadable: [])
    }

    /// The chatting address got KAS: the notices waiting for it go out.
    func observeChattingBalanceForNotices() {
        unsentNoticesCancellable = WalletManager.shared.$currentWallet
            .map { $0?.balanceSompi ?? 0 }
            .removeDuplicates()
            .filter { $0 > 0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { await self?.sendUnsentPaymentNotices() }
            }
        // notices still held from an earlier run get the timer too
        if !unsentNotices.isEmpty { scheduleUnsentNoticeRetry() }
    }

    /// A `payment_notice` in a 1:1 chat - theirs (they paid us From a spending address) or our own
    /// read back on another device. It names a payment to the receiving side's chatting address;
    /// anything else (an old app's pool payment) is dropped. The payment becomes a payment bubble
    /// in this chat, with its memo. Deduped by the payment's txId.
    ///
    /// Any contact can send a notice naming any public txid (IOS-083), so a received one is checked
    /// on chain BEFORE anything is filed: the tx must pay our chatting address exactly the amount,
    /// carry no payload (a plain transfer) and be paid by nobody we know as another contact. Only
    /// a plain transfer from an unknown address that landed in the self-chat may move into the
    /// chat; another chat's payment, a message, or anything sent by us is never touched.
    func handlePaymentNotice(_ notice: PaymentNoticeContent, message: ChatMessage, contactAddress: String) {
        guard let wallet = WalletManager.shared.currentWallet else { return }
        let walletAddress = wallet.publicAddress
        let txId = notice.txId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // never more than all the Kaspa there is: no payment, and a number nothing here can hold (audit 2026-12-29 H1)
        guard txId.count == 64, txId.allSatisfy(\.isHexDigit), notice.amountSompi > 0,
              notice.amountSompi <= KsptCodec.maxSompi else { return }
        let paidAddress = message.isOutgoing ? contactAddress : walletAddress
        guard notice.address.lowercased() == paidAddress.lowercased() else {
            AppLog.log("[ChatService] Dropped payment_notice %@ - not a payment to the chatting address",
                       String(txId.prefix(12)))
            return
        }
        let isOutgoing = message.isOutgoing
        let memo = String((notice.memo ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(PaymentNoticeContent.maxMemoLength))
        // A raised fee's notice names the try it took the place of: that one never lands (audit 2026-12-20 M1).
        // A received notice's word holds only for that person's own notices: a contact naming someone else's payment can't hide it.
        let lostScope: String? = isOutgoing ? nil : contactAddress
        let replaced: String? = notice.replaces
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .flatMap { $0.count == 64 && $0.allSatisfy(\.isHexDigit) && $0 != txId ? $0 : nil }
        // The newer word wins, whatever order notices are read in: an earlier try that landed after all is sent again naming the
        // raised one, and reading that before the raise's own notice mustn't let the raise's undo it (audit 2026-12-20 review).
        let noticeAt = Int64(message.timestamp.timeIntervalSince1970 * 1000)
        if let replaced, (lostPaymentTryMark(txId, wallet: walletAddress, scope: lostScope) ?? .min) <= noticeAt {
            // the try it names is the one that counts now, even one an earlier notice had replaced (it landed after all)
            forgetLostPaymentTry(txId, wallet: walletAddress, scope: lostScope)
            noteLostPaymentTry(replaced, wallet: walletAddress, scope: lostScope, at: noticeAt)
        }
        guard !isLostPaymentTry(txId, wallet: walletAddress, scope: lostScope) else {
            AppLog.log("[ChatService] Dropped payment_notice %@ - a try whose fee was raised", String(txId.prefix(12)))
            return
        }

        Task { @MainActor [weak self] in
            guard let self, self.isActiveWallet(walletAddress) else { return }
            if let replaced { await self.dropReplacedTryBubble(replaced, isOutgoing: isOutgoing, contactAddress: contactAddress, walletAddress: walletAddress) }
            let existing = await self.findLocalMessage(txId: txId)
            if let existing {
                let counterpart = existing.isOutgoing ? existing.receiverAddress : existing.senderAddress
                if existing.isOutgoing == isOutgoing, counterpart.lowercased() == contactAddress.lowercased() {
                    // already in this chat; one filed unverified gets its chain check again
                    guard !isOutgoing, existing.messageType == .payment, existing.deliveryStatus == .warning else { return }
                    switch await self.checkNoticeOnChain(txId: txId, paidAddress: walletAddress,
                                                         claimedSompi: notice.amountSompi, payer: contactAddress) {
                    case .valid:
                        _ = self.updateIncomingPaymentStatus(
                            txId: txId, deliveryStatus: .sent,
                            content: self.paymentNoticeText(amountSompi: notice.amountSompi, memo: memo, isOutgoing: false))
                        self.saveMessages()
                    case .invalid(let reason):
                        // still this notice's unverified bubble after the await?
                        guard self.isActiveWallet(walletAddress),
                              let current = await self.findLocalMessage(txId: txId),
                              !current.isOutgoing, current.deliveryStatus == .warning,
                              current.senderAddress.lowercased() == contactAddress.lowercased() else { return }
                        // the claim was false: its unverified bubble goes (a real payment under
                        // that txid is filed where it belongs by the next payment fetch)
                        self.unmarkNoticeBubble(txId)
                        self.removeMessage(txId: txId)
                        self.messageStore.deleteMessage(txId: txId)
                        self.saveMessages()
                        AppLog.log("[ChatService] Removed unverified payment_notice bubble %@ - %@", String(txId.prefix(12)), reason)
                    case .unknown:
                        // checked again when read again, at most once a minute (audit 2026-12-10 H2, 2026-12-10-5 L7)
                        self.retryHandledSideTxLater(message.txId)
                    }
                    return
                }
                guard !isOutgoing, self.isClaimableSelfChatPayment(existing, walletAddress: walletAddress) else {
                    AppLog.log("[ChatService] Dropped payment_notice %@ - it names a message that isn't an unclaimed self-chat payment",
                               String(txId.prefix(12)))
                    return
                }
            }
            if isOutgoing {
                // our own notice on another device: the outgoing bubble, if this device has none
                guard existing == nil else { return }
                self.fileNoticeBubble(txId: txId, notice: notice, memo: memo, message: message, contactAddress: contactAddress,
                                      walletAddress: walletAddress, isOutgoing: true, status: .sent, moving: false)
                return
            }
            switch await self.checkNoticeOnChain(txId: txId, paidAddress: walletAddress,
                                                 claimedSompi: notice.amountSompi, payer: contactAddress) {
            case .valid:
                // Placement again, after the await: another notice for the same txid may have
                // claimed it meanwhile (first notice wins), or the record may have appeared.
                guard self.isActiveWallet(walletAddress) else { return }
                let current = await self.findLocalMessage(txId: txId)
                if let current {
                    guard self.isClaimableSelfChatPayment(current, walletAddress: walletAddress) else {
                        AppLog.log("[ChatService] Dropped payment_notice %@ - claimed or filed while it was checked",
                                   String(txId.prefix(12)))
                        return
                    }
                    self.removeMessage(txId: txId)
                }
                self.fileNoticeBubble(txId: txId, notice: notice, memo: memo, message: message, contactAddress: contactAddress,
                                      walletAddress: walletAddress, isOutgoing: false, status: .sent, moving: current != nil)
            case .invalid(let reason):
                AppLog.log("[ChatService] Dropped payment_notice %@ - %@", String(txId.prefix(12)), reason)
            case .unknown:
                self.retryHandledSideTxLater(message.txId)
                // no chain answer: never move a record on an unchecked claim; with nothing stored
                // yet, show it marked unverified (checked again when the notice is read again).
                // After the await: still this wallet (a switch meanwhile must not file A's bubble
                // into B - IOS-090), and still nothing stored under that txid.
                guard existing == nil, self.isActiveWallet(walletAddress),
                      await self.findLocalMessage(txId: txId) == nil else { return }
                self.fileNoticeBubble(txId: txId, notice: notice, memo: memo, message: message, contactAddress: contactAddress,
                                      walletAddress: walletAddress, isOutgoing: false, status: .warning, moving: false)
            }
        }
    }

    // MARK: Tries that lost to a raised fee (audit 2026-12-20 M1)
    //
    // A payment whose fee was raised has two ids; only one lands. The notice for the other one never stands for a payment: per account, the
    // newest 500, noted when the payer's K moves the row (`movePaymentRow`) and when a notice names the try it replaced.

    private static func lostTriesKey(wallet: String) -> String { "kachat_lost_payment_tries_v2_\(wallet.lowercased())" }

    /// An entry is the bare txid when this account's own K said so (its own move or its own notice read back), else "<contact>|<txid>":
    /// a contact's notice speaks only for the notices that contact sends. Each keeps when it was marked (ms), so a later word wins.
    private static func lostTryEntry(_ txId: String, scope: String?) -> String {
        scope.map { "\($0.lowercased())|\(txId.lowercased())" } ?? txId.lowercased()
    }

    private func lostTries(wallet: String) -> [String: Int64] {
        (UserDefaults.standard.dictionary(forKey: Self.lostTriesKey(wallet: wallet)) as? [String: NSNumber] ?? [:]).mapValues { $0.int64Value }
    }

    private func saveLostTries(_ tries: [String: Int64], wallet: String) {
        // the newest 500
        let kept = tries.count > 500 ? Dictionary(tries.sorted { $0.value > $1.value }.prefix(500).map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a }) : tries
        UserDefaults.standard.set(kept.mapValues { NSNumber(value: $0) }, forKey: Self.lostTriesKey(wallet: wallet))
    }

    func noteLostPaymentTry(_ txId: String, wallet: String, scope: String? = nil, at: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        var tries = lostTries(wallet: wallet)
        let entry = Self.lostTryEntry(txId, scope: scope)
        guard (tries[entry] ?? .min) < at else { return }
        tries[entry] = at
        saveLostTries(tries, wallet: wallet)
    }

    func forgetLostPaymentTry(_ txId: String, wallet: String, scope: String? = nil) {
        var tries = lostTries(wallet: wallet)
        guard tries.removeValue(forKey: Self.lostTryEntry(txId, scope: scope)) != nil else { return }
        saveLostTries(tries, wallet: wallet)
    }

    /// When the try was last marked lost, by this account's own word or (with `scope`) by that contact's; nil when it isn't.
    func lostPaymentTryMark(_ txId: String, wallet: String, scope: String? = nil) -> Int64? {
        let tries = lostTries(wallet: wallet)
        let own = tries[txId.lowercased()]
        let theirs = scope.flatMap { tries[Self.lostTryEntry(txId, scope: $0)] }
        return [own, theirs].compactMap { $0 }.max()
    }

    func isLostPaymentTry(_ txId: String, wallet: String, scope: String? = nil) -> Bool {
        lostPaymentTryMark(txId, wallet: wallet, scope: scope) != nil
    }

    /// The bubble a replaced try's notice filed in this chat goes: on the payee's side only one a notice from this same person filed,
    /// on the payer's only their own payment row in this chat.
    private func dropReplacedTryBubble(_ replaced: String, isOutgoing: Bool, contactAddress: String, walletAddress: String) async {
        guard let row = await findLocalMessage(txId: replaced), isActiveWallet(walletAddress),
              row.messageType == .payment, row.isOutgoing == isOutgoing else { return }
        let counterpart = row.isOutgoing ? row.receiverAddress : row.senderAddress
        guard counterpart.lowercased() == contactAddress.lowercased(), isOutgoing || isNoticeBubble(replaced) else { return }
        unmarkNoticeBubble(replaced)
        removeMessage(txId: replaced)
        messageStore.deleteMessage(txId: replaced)
        saveMessages()
        AppLog.log("[ChatService] Removed payment bubble %@ - its fee was raised", String(replaced.prefix(12)))
    }

    /// A stored message a received notice may claim: an incoming payment from an address that is
    /// no contact of ours (so it sits in the self-chat with "From:") and none of our own.
    private func isClaimableSelfChatPayment(_ m: ChatMessage, walletAddress: String) -> Bool {
        guard m.messageType == .payment, !m.isOutgoing else { return false }
        let sender = m.senderAddress.lowercased()
        guard !sender.isEmpty, !ownAddressesForNotices(walletAddress: walletAddress).contains(sender) else { return false }
        return contactsManager.getContact(byAddress: m.senderAddress) == nil
    }

    /// Every address this phone knows as the person's own, lowercased: the chatting address,
    /// every revealed spending address, every saved account's chatting and (cached) spending
    /// addresses. A transfer from any of them is the person moving their own
    /// money, which no contact's notice may ever claim (IOS-083).
    private func ownAddressesForNotices(walletAddress: String) -> Set<String> {
        var own = Set(WalletManager.shared.allSpendingAddresses().map { $0.lowercased() })
        own.insert(walletAddress.lowercased())
        // every saved account: its chatting address and every spending address this phone
        // derived for it (run 10: B's Address #2 topping up A's chatting address is ours too)
        for account in WalletManager.shared.savedAccounts {
            own.insert(account.publicAddress.lowercased())
            for spending in WalletManager.shared.cachedSpendingAddresses(ofAccount: account.publicAddress) {
                own.insert(spending.lowercased())
            }
        }
        return own
    }

    private func fileNoticeBubble(txId: String, notice: PaymentNoticeContent, memo: String, message: ChatMessage,
                                  contactAddress: String, walletAddress: String, isOutgoing: Bool,
                                  status: ChatMessage.DeliveryStatus, moving: Bool) {
        let bubble = ChatMessage(
            txId: txId,
            senderAddress: isOutgoing ? walletAddress : contactAddress,
            receiverAddress: notice.address,
            content: paymentNoticeText(amountSompi: notice.amountSompi, memo: memo, isOutgoing: isOutgoing),
            timestamp: message.timestamp,
            blockTime: message.blockTime,
            acceptingBlock: nil,
            isOutgoing: isOutgoing,
            messageType: .payment,
            deliveryStatus: status
        )
        if !isOutgoing { markNoticeBubble(txId, wallet: walletAddress) }
        if !isOutgoing, status == .warning { noteNoticeClaim(txId, sompi: notice.amountSompi, wallet: walletAddress) }
        addMessageToConversation(bubble, contactAddress: contactAddress)
        if moving, let key = messageEncryptionKey() {
            messageStore.upsertMessage(bubble, contactAddress: contactAddress, encryptionKey: key, refile: true)
        }
        saveMessages()
        AppLog.log("[ChatService] Payment %@ filed in its chat from a payment_notice (%@)",
                   String(txId.prefix(12)), status.rawValue)
    }

    // MARK: Bubbles a notice filed (IOS-083, run 11)
    //
    // A received payment a payment_notice filed in its sender's chat is that notice's to confirm
    // (its chain check, with the own-address and other-contact rules). The generic incoming-payment
    // code (UTXO resolution, the REST payment sync, the warning retry) knows nothing of notices,
    // and promoting such a bubble to "sent" in place would confirm a claim nobody checked - so it
    // leaves the txids listed here alone. Per wallet, the newest 2,000.

    private var noticeBubblesKey: String? {
        WalletManager.shared.currentWallet.map { Self.noticeBubblesKey(wallet: $0.publicAddress) }
    }

    private static func noticeBubblesKey(wallet: String) -> String {
        "kachat_notice_bubbles_\(wallet.lowercased())"
    }

    func isNoticeBubble(_ txId: String) -> Bool {
        guard let key = noticeBubblesKey else { return false }
        return (UserDefaults.standard.stringArray(forKey: key) ?? []).contains(txId.lowercased())
    }

    /// `wallet`: the wallet the bubble was filed for (default: the active one).
    func markNoticeBubble(_ txId: String, wallet: String? = nil) {
        guard let key = wallet.map(Self.noticeBubblesKey(wallet:)) ?? noticeBubblesKey else { return }
        var ids = UserDefaults.standard.stringArray(forKey: key) ?? []
        guard !ids.contains(txId.lowercased()) else { return }
        ids.append(txId.lowercased())
        UserDefaults.standard.set(Array(ids.suffix(2000)), forKey: key)
    }

    // MARK: Unverified notice bubbles, checked again (audit 2026-12-17-2 M4)
    //
    // A notice can come before its payment is in a block: its bubble is filed unverified. Its notice is read again only within the
    // cursor's rewind, so a slow payment stayed unverified for good, and a try whose fee was raised (it never lands) stayed beside the new
    // one. What each claimed is kept, and the sync looks at them again.

    private static func noticeClaimsKey(wallet: String) -> String { "kachat_notice_claims_\(wallet.lowercased())" }

    private func noteNoticeClaim(_ txId: String, sompi: UInt64, wallet: String) {
        let key = Self.noticeClaimsKey(wallet: wallet)
        var claims = UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Double]] ?? [:]
        claims[txId.lowercased()] = ["sompi": Double(sompi), "at": Date().timeIntervalSince1970]
        if claims.count > 200 {
            claims = Dictionary(claims.sorted { ($0.value["at"] ?? 0) > ($1.value["at"] ?? 0) }.prefix(200).map { ($0.key, $0.value) },
                                uniquingKeysWith: { first, _ in first })
        }
        UserDefaults.standard.set(claims, forKey: key)
    }

    private func forgetNoticeClaim(_ txId: String, wallet: String) {
        let key = Self.noticeClaimsKey(wallet: wallet)
        guard var claims = UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Double]],
              claims.removeValue(forKey: txId.lowercased()) != nil else { return }
        UserDefaults.standard.set(claims, forKey: key)
    }

    /// Every unverified notice bubble's claim, checked on chain again: confirmed, removed when false, and removed when a day on no
    /// node holds it and the API has never had it (a try that never landed). At most every five minutes.
    func recheckUnverifiedNoticeBubbles() async {
        guard let walletAddress = WalletManager.shared.currentWallet?.publicAddress else { return }
        let now = Date()
        if let last = Self.lastNoticeRecheck, now.timeIntervalSince(last) < 300 { return }
        Self.lastNoticeRecheck = now
        let claims = UserDefaults.standard.dictionary(forKey: Self.noticeClaimsKey(wallet: walletAddress)) as? [String: [String: Double]] ?? [:]
        for (txId, claim) in claims {
            guard isActiveWallet(walletAddress) else { return }
            guard let sompiValue = claim["sompi"], let claimed = UInt64(exactly: sompiValue.rounded()),
                  claimed > 0, claimed <= KsptCodec.maxSompi else {
                // one a build before this check saved. No payment is that large, so its
                // unverified bubble goes with it (audit 2026-12-29 H1)
                if let message = await findLocalMessage(txId: txId), !message.isOutgoing, message.messageType == .payment,
                   message.deliveryStatus == .warning, isActiveWallet(walletAddress), isNoticeBubble(txId) {
                    unmarkNoticeBubble(txId)
                    removeMessage(txId: txId)
                    messageStore.deleteMessage(txId: txId)
                    saveMessages()
                }
                forgetNoticeClaim(txId, wallet: walletAddress)
                continue
            }
            guard let message = await findLocalMessage(txId: txId), !message.isOutgoing, message.messageType == .payment,
                  message.deliveryStatus == .warning, isNoticeBubble(txId) else {
                forgetNoticeClaim(txId, wallet: walletAddress)
                continue
            }
            let payer = message.senderAddress
            let check = await checkNoticeOnChain(txId: txId, paidAddress: walletAddress, claimedSompi: claimed, payer: payer)
            guard isActiveWallet(walletAddress),
                  let current = await findLocalMessage(txId: txId), current.deliveryStatus == .warning else { continue }
            switch check {
            case .valid:
                if updateIncomingPaymentStatus(txId: txId, deliveryStatus: .sent, content: current.content) { saveMessages() }
                forgetNoticeClaim(txId, wallet: walletAddress)
            case .invalid(let reason):
                unmarkNoticeBubble(txId)
                removeMessage(txId: txId)
                messageStore.deleteMessage(txId: txId)
                saveMessages()
                forgetNoticeClaim(txId, wallet: walletAddress)
                AppLog.log("[ChatService] Removed unverified payment_notice bubble %@ - %@", String(txId.prefix(12)), reason)
            case .unknown:
                // a day on (nodes keep a waiting payment about that long), and no node holding it on two looks ten minutes apart
                let age = now.timeIntervalSince1970 - (claim["at"] ?? now.timeIntervalSince1970)
                guard age > 25 * 3_600, await restKnowsTransaction(txId: txId) == false,
                      await NodePoolService.shared.getMempoolEntry(txId: txId, attempt: 1) == nil,
                      isActiveWallet(walletAddress) else { Self.noticeAbsentSince[txId] = nil; continue }
                guard let first = Self.noticeAbsentSince[txId] else { Self.noticeAbsentSince[txId] = now; continue }
                guard now.timeIntervalSince(first) >= 600 else { continue }
                Self.noticeAbsentSince[txId] = nil
                unmarkNoticeBubble(txId)
                removeMessage(txId: txId)
                messageStore.deleteMessage(txId: txId)
                saveMessages()
                forgetNoticeClaim(txId, wallet: walletAddress)
                AppLog.log("[ChatService] Unverified payment_notice bubble %@ never landed, removed", String(txId.prefix(12)))
            }
        }
    }
    private static var lastNoticeRecheck: Date?
    private static var noticeAbsentSince: [String: Date] = [:]

    func unmarkNoticeBubble(_ txId: String) {
        guard let key = noticeBubblesKey else { return }
        let ids = (UserDefaults.standard.stringArray(forKey: key) ?? []).filter { $0 != txId.lowercased() }
        UserDefaults.standard.set(ids, forKey: key)
    }

    // MARK: Token payment bubbles
    //
    // A token payment's txid is a covenant transaction: it spends a token coin (a P2SH input), so
    // the contract filter (`isKachatContractTransaction`) hides it from payment chats for good, and
    // `removeSuppressedPaymentMessages` then took the bubble with it - the payer's card showed and
    // vanished once the chatting address's own transactions were read. The token bubbles are listed
    // here, per wallet (the newest 2,000), and that cleanup leaves them alone.

    nonisolated static func tokenBubblesKey(wallet: String) -> String {
        "kachat_token_payment_bubbles_\(wallet.lowercased())"
    }

    /// The active wallet's token payment bubbles.
    func tokenPaymentBubbleTxIds() -> Set<String> {
        guard let wallet = WalletManager.shared.currentWallet else { return [] }
        return Set(UserDefaults.standard.stringArray(forKey: Self.tokenBubblesKey(wallet: wallet.publicAddress)) ?? [])
    }

    func markTokenPaymentBubble(_ txId: String, wallet: String) {
        let key = Self.tokenBubblesKey(wallet: wallet)
        var ids = UserDefaults.standard.stringArray(forKey: key) ?? []
        guard !ids.contains(txId.lowercased()) else { return }
        ids.append(txId.lowercased())
        UserDefaults.standard.set(Array(ids.suffix(2000)), forKey: key)
    }

    private enum NoticeCheck {
        case valid
        case invalid(String)
        /// the transaction couldn't be read (not indexed yet, or no answer)
        case unknown
    }

    /// What the chain says about a received notice: the tx pays `paidAddress` exactly
    /// `claimedSompi`, carries no payload (a chat payment or a message is never a notice's
    /// payment), and none of its inputs is ours (any of `ownAddressesForNotices`) or another
    /// contact's.
    private func checkNoticeOnChain(txId: String, paidAddress: String, claimedSompi: UInt64, payer: String) async -> NoticeCheck {
        guard let url = kaspaRestURL(path: "/transactions/\(txId)",
                                     queryItems: [URLQueryItem(name: "resolve_previous_outpoints", value: "light")]),
              let (data, response) = try? await URLSession.shared.data(for: Self.timedRequest(url)),
              let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode),
              let fullTx = try? JSONDecoder().decode(KaspaFullTransactionResponse.self, from: data) else {
            return .unknown
        }
        // not accepted (yet): it has paid nobody, so it's asked about again (audit 2026-12-31)
        guard fullTx.isAccepted != false else { return .unknown }
        // REST's amounts: an overflowing sum can't equal the claim (R6, no trap)
        let paid = fullTx.outputs
            .filter { $0.scriptPublicKeyAddress?.lowercased() == paidAddress.lowercased() }
            .reduce(UInt64(0)) { total, output in
                let (sum, overflow) = total.addingReportingOverflow(output.amount)
                return overflow ? UInt64.max : sum
            }
        guard paid == claimedSompi else { return .invalid("it pays \(paid) sompi, not \(claimedSompi)") }
        guard (fullTx.payload ?? "").isEmpty else { return .invalid("the transaction carries a payload") }
        // an input without a resolved address could be one of ours: no chain answer yet
        let rawInputs = fullTx.inputs ?? []
        guard !rawInputs.isEmpty, rawInputs.allSatisfy({ $0.previousOutpointAddress != nil }) else { return .unknown }
        let inputs = rawInputs.compactMap { $0.previousOutpointAddress?.lowercased() }
        let own = ownAddressesForNotices(walletAddress: paidAddress)
        for input in inputs {
            if own.contains(input) { return .invalid("paid by one of our own addresses") }
            if input != payer.lowercased(), contactsManager.getContact(byAddress: input) != nil {
                return .invalid("paid by another contact")
            }
        }
        return .valid
    }

    // MARK: - Token payments in a chat (Send Dollars, 2026-11-20)
    //
    // A token transfer (kUSDT) is a covenant transaction with no chat payload, so the payee can't
    // tell which chat it belongs to. Right after it goes out, the payer's chatting address sends a
    // `token_payment_notice` in the 1:1 chat; the payer's bubble is made here, the payee's once the
    // notice checks out on chain (MESSAGING.md, "Token Payments in a Chat").

    /// A dollar send from a chat went out: the payer's bubble now, and the notice for the payee.
    /// If the notice can't go (an empty chatting address), it is kept and sent once there's KAS.
    /// `owner`: the account the send was made from; a report arriving after a switch to another
    /// one is dropped, never filed in (or announced from) that account (audit 2026-11-27 R5).
    func recordTokenPayment(to contact: Contact, token: WalletToken, txId: String, index: UInt32, amount: UInt64,
                            owner expectedOwner: String? = nil) {
        guard let wallet = WalletManager.shared.currentWallet else { return }
        if let expectedOwner, wallet.publicAddress != expectedOwner { return }
        let txId = txId.lowercased()
        // once per payment: a send whose outcome was unknown can report in twice
        guard !(conversations.first(where: { $0.contact.address == contact.address })?.messages
            .contains(where: { $0.txId == txId }) ?? false) else { return }
        let now = Date()
        let bubble = ChatMessage(
            txId: txId,
            senderAddress: wallet.publicAddress,
            receiverAddress: contact.address,
            content: tokenPaymentText(amount: amount, token: token, isOutgoing: true),
            timestamp: now,
            blockTime: UInt64(now.timeIntervalSince1970 * 1000),
            acceptingBlock: nil,
            isOutgoing: true,
            messageType: .payment,
            deliveryStatus: .sent
        )
        insertOwnTokenBubble(bubble, contactAddress: contact.address)

        let payload = PaymentPoolCodec.encode(
            TokenPaymentNoticeContent(token: token.id, txId: txId, index: index, amount: amount, address: contact.address)
        )
        guard !payload.isEmpty else { return }
        let owner = wallet.publicAddress
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.enqueueOutgoingTxOperation {
                    try await self.sendEnvelopeInternal(to: contact, payload: payload, owner: owner)
                }
                AppLog.log("[ChatService] Sent token_payment_notice for %@", String(txId.prefix(12)))
            } catch {
                AppLog.log("[ChatService] token_payment_notice send failed for %@, kept for later: %@",
                           String(txId.prefix(12)), error.localizedDescription)
                self.keepUnsentNotice(UnsentPaymentNotice(contactAddress: contact.address, payload: payload, txId: txId),
                                      owner: owner)
            }
        }
    }

    /// A row only this phone has (a gift request, `GiftRequestChat`): an outgoing one goes straight into its chat, never
    /// through `addMessageToConversation`'s outgoing path, which would take it as the answer to a send still pending in
    /// this chat and queue a self-stash (audit 2026-12-07 L4). An incoming one is a message like any other.
    func insertLocalRow(_ row: ChatMessage, contactAddress: String, quiet: Bool = false) {
        guard row.isOutgoing else {
            addMessageToConversation(row, contactAddress: contactAddress, local: true, quiet: quiet)
            return
        }
        guard !DeletedMessageLog.contains(row.txId, kind: .chat) else { return }
        if let index = conversations.firstIndex(where: { $0.contact.address.lowercased() == contactAddress.lowercased() }) {
            guard !conversations[index].messages.contains(where: { $0.txId == row.txId }) else { return }
            updateConversation(at: index) { $0.messages.append(row) }
        } else {
            // K's own row, never read as an edit, reaction or notice (audit 2026-12-08 L26)
            addMessageToConversation(row, contactAddress: contactAddress, local: true)
        }
    }

    /// Local rows (`ids`, lowercased) dated before K existed (a gift note given the REST API's 0 block time): dated now,
    /// and saved so, the ones held in memory and the ones only in the store (audit 2026-12-07-2 L5).
    /// False when nothing could be read yet (no message key).
    @discardableResult
    func redateEpochRows(_ ids: Set<String>) async -> Bool {
        guard !ids.isEmpty else { return true }
        guard let key = messageEncryptionKey() else { return false }
        let floor: TimeInterval = 1_262_304_000
        // one already read (its chat's cursor is past the epoch) is dated where reading left off, not now: it stays
        // read, and its chat doesn't jump to the top (audit 2026-12-07-4 L11)
        func redated(_ old: ChatMessage, cursorMs: Int64) -> ChatMessage {
            let now = cursorMs > Int64(floor * 1000) && cursorMs < Int64(Date().timeIntervalSince1970 * 1000)
                ? Date(timeIntervalSince1970: Double(cursorMs) / 1000) : Date()
            return ChatMessage(
                id: old.id, txId: old.txId, senderAddress: old.senderAddress, receiverAddress: old.receiverAddress,
                content: old.content, timestamp: now, blockTime: UInt64(now.timeIntervalSince1970 * 1000),
                acceptingBlock: old.acceptingBlock, isOutgoing: old.isOutgoing,
                messageType: old.messageType, deliveryStatus: old.deliveryStatus
            )
        }
        var seen = Set<String>()
        for index in conversations.indices {
            let held = conversations[index].messages.filter { ids.contains($0.txId.lowercased()) }
            for row in held { seen.insert(row.txId.lowercased()) }
            guard held.contains(where: { $0.timestamp.timeIntervalSince1970 < floor }) else { continue }
            let address = conversations[index].contact.address
            let cursorMs = readCursorByAddress[address] ?? 0
            var fixed: [ChatMessage] = []
            updateConversation(at: index) { conversation in
                for row in conversation.messages.indices {
                    let old = conversation.messages[row]
                    guard ids.contains(old.txId.lowercased()), old.timestamp.timeIntervalSince1970 < floor else { continue }
                    let new = redated(old, cursorMs: cursorMs)
                    conversation.messages[row] = new
                    fixed.append(new)
                }
                conversation.messages.sort { $0.timestamp < $1.timestamp }
            }
            for row in fixed { messageStore.upsertMessage(row, contactAddress: address, encryptionKey: key, refile: true) }
        }
        let me = WalletManager.shared.currentWallet?.publicAddress
        for id in ids.subtracting(seen) {
            guard let old = await messageStore.fetchMessage(txId: id, decryptionKey: key),
                  WalletManager.shared.currentWallet?.publicAddress == me,
                  old.timestamp.timeIntervalSince1970 < floor else { continue }
            let address = old.isOutgoing ? old.receiverAddress : old.senderAddress
            messageStore.upsertMessage(redated(old, cursorMs: readCursorByAddress[address] ?? 0), contactAddress: address, encryptionKey: key, refile: true)
        }
        return WalletManager.shared.currentWallet?.publicAddress == me
    }

    /// Our own token payment bubble, straight into the chat: not through
    /// `addMessageToConversation`, whose outgoing path would take it as the answer to a Kaspa
    /// payment still pending in this chat.
    private func insertOwnTokenBubble(_ bubble: ChatMessage, contactAddress: String) {
        // deleted stays deleted, when our own notice is read back
        guard !DeletedMessageLog.contains(bubble.txId, kind: .chat) else { return }
        markTokenPaymentBubble(bubble.txId, wallet: bubble.senderAddress)
        if let index = conversations.firstIndex(where: { $0.contact.address == contactAddress }) {
            guard !conversations[index].messages.contains(where: { $0.txId == bubble.txId }) else { return }
            updateConversation(at: index) { $0.messages.append(bubble) }
        } else {
            addMessageToConversation(bubble, contactAddress: contactAddress)
        }
        saveMessages()
    }

    /// A `token_payment_notice` in a 1:1 chat: theirs (they sent us dollars) or our own read back
    /// on another device. Like `handlePaymentNotice`: it must name the receiving side's chatting
    /// address, a received one is checked on chain before it shows, an unchecked one shows marked
    /// unverified, and nothing already stored under that txid is moved or overwritten.
    func handleTokenPaymentNotice(_ notice: TokenPaymentNoticeContent, message: ChatMessage, contactAddress: String) {
        guard let wallet = WalletManager.shared.currentWallet,
              let token = WalletToken.all.first(where: { $0.id == notice.token }) else { return }
        let walletAddress = wallet.publicAddress
        let txId = notice.txId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard txId.count == 64, txId.allSatisfy(\.isHexDigit), notice.amount > 0 else { return }
        let paidAddress = message.isOutgoing ? contactAddress : walletAddress
        guard notice.address.lowercased() == paidAddress.lowercased() else {
            AppLog.log("[ChatService] Dropped token_payment_notice %@ - not a payment to the chatting address",
                       String(txId.prefix(12)))
            return
        }
        let isOutgoing = message.isOutgoing
        let text = tokenPaymentText(amount: notice.amount, token: token, isOutgoing: isOutgoing)

        Task { @MainActor [weak self] in
            guard let self, self.isActiveWallet(walletAddress) else { return }
            if let existing = await self.findLocalMessage(txId: txId) {
                // only this notice's own unverified bubble is checked again; anything else stays
                guard !isOutgoing, !existing.isOutgoing, existing.messageType == .payment,
                      existing.deliveryStatus == .warning,
                      existing.senderAddress.lowercased() == contactAddress.lowercased() else { return }
                switch await self.checkTokenNoticeOnChain(notice, token: token, txId: txId, paidAddress: walletAddress, payer: contactAddress) {
                case .valid:
                    _ = self.updateIncomingPaymentStatus(txId: txId, deliveryStatus: .sent, content: text)
                    self.saveMessages()
                case .invalid(let reason):
                    // still this notice's unverified bubble after the await?
                    guard self.isActiveWallet(walletAddress),
                          let current = await self.findLocalMessage(txId: txId),
                          !current.isOutgoing, current.deliveryStatus == .warning,
                          current.senderAddress.lowercased() == contactAddress.lowercased() else { return }
                    self.unmarkNoticeBubble(txId)
                    self.removeMessage(txId: txId)
                    self.messageStore.deleteMessage(txId: txId)
                    self.saveMessages()
                    AppLog.log("[ChatService] Removed unverified token_payment_notice bubble %@ - %@", String(txId.prefix(12)), reason)
                case .unknown:
                    // checked again when read again, at most once a minute (audit 2026-12-10 H2, 2026-12-10-5 L7)
                    self.retryHandledSideTxLater(message.txId)
                }
                return
            }
            // An unchecked claim shows without its amount: anyone can make a look-alike coin, and
            // only the token's covenant id (checked once the chain answers) tells them apart.
            let bubble = { (status: ChatMessage.DeliveryStatus) in
                ChatMessage(
                    txId: txId,
                    senderAddress: isOutgoing ? walletAddress : contactAddress,
                    receiverAddress: notice.address,
                    content: status == .warning
                        ? String(format: AppLocalization.string("Unverified %@ payment"), token.symbol)
                        : text,
                    timestamp: message.timestamp,
                    blockTime: message.blockTime,
                    acceptingBlock: nil,
                    isOutgoing: isOutgoing,
                    messageType: .payment,
                    deliveryStatus: status
                )
            }
            if isOutgoing {
                // our own notice on another device: the bubble this device doesn't have
                self.insertOwnTokenBubble(bubble(.sent), contactAddress: contactAddress)
                return
            }
            let check = await self.checkTokenNoticeOnChain(notice, token: token, txId: txId, paidAddress: walletAddress, payer: contactAddress)
            // after the await: still this wallet, and still nothing stored under that txid
            guard self.isActiveWallet(walletAddress), await self.findLocalMessage(txId: txId) == nil else { return }
            let status: ChatMessage.DeliveryStatus
            switch check {
            case .valid: status = .sent
            case .unknown:
                status = .warning
                self.retryHandledSideTxLater(message.txId)
            case .invalid(let reason):
                AppLog.log("[ChatService] Dropped token_payment_notice %@ - %@", String(txId.prefix(12)), reason)
                return
            }
            // the generic payment code leaves it to this notice to confirm
            self.markNoticeBubble(txId, wallet: walletAddress)
            self.markTokenPaymentBubble(txId, wallet: walletAddress)
            self.addMessageToConversation(bubble(status), contactAddress: contactAddress)
            self.saveMessages()
            self.postTokenPaymentBanner(notice: notice, token: token, verified: status == .sent,
                                        noticeMessage: message, contactAddress: contactAddress)
            AppLog.log("[ChatService] Token payment %@ filed in its chat from a token_payment_notice (%@)",
                       String(txId.prefix(12)), status.rawValue)
        }
    }

    /// A contact's dollar payment in a chat, while the app is open: one banner under their name,
    /// like a Kaspa payment ("Sent you 1.00 kUSDT"; "Sent you kUSDT" until the coin is checked).
    /// Keyed by the notice message's txid, the same as its push (`InAppBanner`), and the wallet's
    /// own "Received kUSDT" skips a coin a notice filed (`TokenWallet.announceNewCoins`).
    private func postTokenPaymentBanner(notice: TokenPaymentNoticeContent, token: WalletToken, verified: Bool,
                                        noticeMessage: ChatMessage, contactAddress: String) {
        let settings = currentSettings
        guard settings.notificationsEnabled, !suppressNotificationsUntilSynced,
              let contact = contactsManager.getContact(byAddress: contactAddress),
              settings.shouldDeliverIncomingNotification(for: contact),
              InAppBanner.isRecent(blockTimeMs: Int64(clamping: noticeMessage.blockTime)),
              !isChatBlocked(contactAddress) else { return }
        let what = verified ? TokenAmount.amount(notice.amount, token: token) : token.symbol
        InAppBanner.post(
            txId: noticeMessage.txId,
            title: contactsManager.displayName(for: contact),
            body: String(format: AppLocalization.string("Sent you %@"), what),
            threadIdentifier: contactAddress,
            categoryIdentifier: AppDelegate.messageCategoryId,
            sender: contactAddress,
            sound: settings.shouldPlayIncomingNotificationSound(for: contact)
        )
    }

    /// What the chain says about a received token notice:
    /// - output `index` of the transaction is the coin of exactly `amount` owned by `paidAddress`
    ///   (its script worked out here from the pinned template), carrying the token's covenant id
    ///   (from the explorer, else from the node while the coin is unspent);
    /// - no input is ours or another contact's: by address, and for a token coin being spent, by
    ///   the owner key in its state (a coin's input address is its P2SH, which matches nobody, so a
    ///   contact could otherwise claim our own Combine Coins or another contact's whole send).
    /// A coin spent since still shows in the transaction, so this works for history too.
    private func checkTokenNoticeOnChain(_ notice: TokenPaymentNoticeContent, token: WalletToken, txId: String,
                                         paidAddress: String, payer: String) async -> NoticeCheck {
        guard token == .kusdt else { return .invalid("not a token this app can check") }
        guard let template = Kusdt.template else { return .unknown }
        guard let owner = Kusdt.schnorrOwner(of: paidAddress) else { return .invalid("the chatting address can't hold tokens") }
        let script = Kusdt.lockingScript(.plain(owner: owner, amount: notice.amount), template: template)
        guard let coinAddress = Kusdt.address(ofLockingScript: script) else { return .unknown }
        guard let url = kaspaRestURL(path: "/transactions/\(txId)",
                                     queryItems: [URLQueryItem(name: "resolve_previous_outpoints", value: "light")]),
              let (data, response) = try? await URLSession.shared.data(for: Self.timedRequest(url)),
              let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode),
              let fullTx = try? JSONDecoder().decode(KaspaFullTransactionResponse.self, from: data) else {
            return .unknown
        }
        let position = Int(notice.index)
        let output = fullTx.outputs.first(where: { $0.index == position })
            ?? (fullTx.outputs.indices.contains(position) && fullTx.outputs[position].index == nil ? fullTx.outputs[position] : nil)
        guard let output else { return .invalid("it has no output \(notice.index)") }
        guard output.scriptPublicKeyAddress?.lowercased() == coinAddress.lowercased() else {
            return .invalid("output \(notice.index) isn't a coin of that amount for this address")
        }

        // who paid
        let rawInputs = fullTx.inputs ?? []
        guard !rawInputs.isEmpty, rawInputs.allSatisfy({ $0.previousOutpointAddress != nil }) else { return .unknown }
        let own = ownAddressesForNotices(walletAddress: paidAddress)
        let payerAddress = payer.lowercased()
        let ownKeys = Set(own.compactMap { Kusdt.schnorrOwner(of: $0) })
        let payerKey = Kusdt.schnorrOwner(of: payer)
        let otherContactKeys = Set(contactsManager.contacts
            .filter { $0.address.lowercased() != payerAddress }
            .compactMap { Kusdt.schnorrOwner(of: $0.address) })
        let prefixHex = Kusdt.hex(template.prefix)
        for input in rawInputs {
            guard let address = input.previousOutpointAddress?.lowercased() else { return .unknown }
            if own.contains(address) { return .invalid("paid by one of our own addresses") }
            if address != payerAddress, contactsManager.getContact(byAddress: address) != nil {
                return .invalid("paid by another contact")
            }
            // a script input: if it spends a token coin, its owner is in the coin's state
            guard Kusdt.schnorrOwner(of: address) == nil else { continue }
            guard let sigScript = input.signatureScript?.lowercased() else { return .unknown }
            guard let coinOwner = Self.tokenCoinOwner(signatureScriptHex: sigScript, templatePrefixHex: prefixHex) else { continue }
            if ownKeys.contains(coinOwner) { return .invalid("it spends one of our own coins") }
            if coinOwner != payerKey, otherContactKeys.contains(coinOwner) { return .invalid("it spends another contact's coin") }
        }

        // The real token: its covenant id. The node decides while the coin is unspent; the REST
        // API's id is only a hint (audit 2026-11-27 C7: a user-set REST server could name kUSDT's
        // id on a look-alike). A REST id that isn't kUSDT's is refused at once.
        let kusdtCovenant = Kusdt.hex(Kusdt.current.covenantId)
        let restCovenant = output.covenantId?.lowercased() ?? ""
        if !restCovenant.isEmpty, restCovenant != kusdtCovenant {
            return .invalid("the coin isn't \(token.symbol)")
        }
        guard let utxos = try? await NodePoolService.shared.getUtxosByAddresses([coinAddress], allowRestFallback: false) else {
            // no node answer: asked again later
            return .unknown
        }
        if let coin = utxos.first(where: { $0.outpoint.transactionId.lowercased() == txId && $0.outpoint.index == notice.index }) {
            guard coin.scriptPublicKey == script, coin.covenantId?.lowercased() == kusdtCovenant else {
                return .invalid("the coin isn't \(token.symbol)")
            }
            return .valid
        }
        // Spent since (a notice read back from history, or the payee moved it first): the node
        // can't show it any more, so the REST API's matching id is all there is to go on.
        // Never one the network didn't accept (audit 2026-12-31).
        return restCovenant == kusdtCovenant && fullTx.isAccepted != false ? .valid : .unknown
    }

    /// The owner key of a token coin an input spends: the redeem script, the last push of a P2SH
    /// input's signature script, is `prefix ‖ 112-byte state ‖ suffix`, and the state's bytes 10-41
    /// are the owner (`Kusdt.State.encoded`). Nil when the input doesn't spend a token coin.
    nonisolated static func tokenCoinOwner(signatureScriptHex hex: String, templatePrefixHex prefix: String) -> Data? {
        var searchStart = hex.startIndex
        while let found = hex.range(of: prefix, range: searchStart..<hex.endIndex) {
            let offset = hex.distance(from: hex.startIndex, to: found.lowerBound)
            // byte-aligned only
            if offset % 2 == 0 {
                let stateHex = hex[found.upperBound...].prefix(224)
                if stateHex.count == 224, stateHex.hasPrefix("08") {
                    let ownerHex = stateHex.dropFirst(20).prefix(64)
                    if stateHex.dropFirst(18).hasPrefix("20"), let owner = Kusdt.unhexOrNil(String(ownerHex)) {
                        return owner
                    }
                }
            }
            searchStart = hex.index(after: found.lowerBound)
        }
        return nil
    }

    /// "Sent 12.50 kUSDT" / "Received 12.50 kUSDT": the amount with a dot and no grouping, so the
    /// payment bubble reads it back (`MessageBubbleView.paymentCardParts`).
    func tokenPaymentText(amount: UInt64, token: WalletToken, isOutgoing: Bool) -> String {
        String(format: AppLocalization.string(isOutgoing ? "Sent %1$@ %2$@" : "Received %1$@ %2$@"),
               token.plainAmount(amount), token.symbol)
    }

    private func paymentNoticeText(amountSompi: UInt64, memo: String, isOutgoing: Bool) -> String {
        let amount = formatKasAmount(amountSompi)
        if memo.isEmpty {
            return String(format: KaspaUnit.label(AppLocalization.string(isOutgoing ? "Sent %@ KAS" : "Received %@ KAS")), amount)
        }
        return String(format: KaspaUnit.label(AppLocalization.string(isOutgoing ? "Sent %@ KAS — %@" : "Received %@ KAS — %@")),
                      amount, memo)
    }
}
