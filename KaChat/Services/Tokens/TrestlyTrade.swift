import Foundation

/// One trade on Trestly's pool, as K makes it (kusdt-open SPEC §14-15): Trestly's own pinned code
/// (`KusdtCore.wallet`) checks the pool and quotes (`prepare`), K asks the person
/// (`TrestlyApprovalSheet`), and only on Approve hands that code the address's key to build, sign and
/// send (`execute`). A pool that moved to a worse quote comes back as a requote and is asked again.
///
/// Shared by Trestly's site inside K (`TrestlyProvider`, any of its trades) and K's own Swap screen
/// (`SwapView` with kUSDT picked: a `kusdt_swap`), so both keep the same checks: one answer per
/// address at a time, the key wiped whatever happens, a trade that may have gone out holds its
/// address for 10 minutes, and spent coins are reserved like a send's.
@MainActor
enum TrestlyTrade {
    typealias ProviderError = TrestlyProvider.ProviderError
    typealias Code = TrestlyProvider.Code

    /// What a finished trade answered.
    struct Done {
        let result: [String: Any]
        /// The `prepare` the person approved (the last one, after any requote).
        let prepared: [String: Any]
        let fee: Any?
        /// The account signed in when the trade started (its history gets it).
        var account: String? = nil
        /// The coins it spent ("txid:index"): a trade still "Sending" is only marked failed while a
        /// node lists them all unspent (audit 2026-12-10-6 MO1).
        var inputs: [String] = []
    }

    /// K's network as Trestly's code names it.
    static var networkName: String {
        AppSettings.load().networkType == .mainnet ? "mainnet" : "testnet-10"
    }

    /// The address's side of a request to Trestly's code (no key: that is added only on Approve).
    static func wallet(for target: TrestlyTarget) throws -> [String: Any] {
        guard let owner = Kusdt.schnorrOwner(of: target.address) else {
            throw ProviderError(code: Code.failed, message: AppLocalization.string("K can't trade from this kind of address."))
        }
        return [
            "network": networkName,
            "address": target.address,
            "ownerHex": Kusdt.hex(owner),
            "apiUrl": AppSettings.load().trestlyAPIURL,
        ]
    }

    /// Trestly's `prepare` alone: the quote and its checks, nothing signed or sent.
    /// Held to `KusdtCore.quoteLimit` (20 s in all), not the trade's 90 s.
    static func prepare(method: String, params: Any?, target: TrestlyTarget) async throws -> [String: Any] {
        try await walletCall("prepare", ["method": method, "params": params ?? NSNull(), "wallet": try wallet(for: target)], quote: true)
    }

    /// The whole trade. `ask` shows the approval and answers Approve (true) or Decline; `isClosed`
    /// stops it when the screen that asked has gone away.
    static func run(method: String, params: Any?, target: TrestlyTarget,
                    native: Bool = false,
                    ask: (TrestlyApproval) async -> Bool,
                    isClosed: () -> Bool = { false }) async throws -> Done {
        let startAccount = WalletManager.shared.currentWallet?.publicAddress.lowercased()
        if let minutes = await heldMinutes(for: target.address) {
            // translated, minutes as a number (audit 2026-12-10-5 M11)
            throw ProviderError(code: Code.busy, message: String(
                format: AppLocalization.string("Your last trade from this address gave no answer and may still go through. Check the address's history. K takes trades from it again once that one shows on the network, or in about %lld min."),
                locale: AppLocalization.locale, Int64(minutes)))
        }
        // a coin a scheduled post holds is never offered to the trade (audit 2026-12-01 M3):
        // refused before the approval is even shown
        _ = try await coinsClearOfK(address: target.address)
        let paramsJSON: Any = params ?? NSNull()
        var wallet = try wallet(for: target)
        var prepared = try await walletCall("prepare", ["method": method, "params": paramsJSON, "wallet": wallet])
        var seen: [String: Any]? = nil

        while true {
            let approved = await ask(TrestlyApproval(method: method, prepared: prepared, seen: seen, from: target.label, native: native))
            guard approved, !isClosed() else {
                throw ProviderError(code: Code.rejected, message: AppLocalization.string("You declined in K. Nothing was sent."))
            }

            // the address's coins as they were before the trade: if it gives no answer, these are
            // held, and the hold ends early once one of them is spent (the trade landed). Checked
            // again right before the key goes in: no coin a scheduled post holds, and a K send
            // still going out is let settle first (M3).
            let coinsBefore = try await coinsClearOfK(address: target.address, settleHeld: true)
            guard !isClosed() else {
                throw ProviderError(code: Code.rejected, message: AppLocalization.string("You declined in K. Nothing was sent."))
            }

            guard var secret = target.spendingIndex.map({ WalletManager.shared.spendingPrivateKey(at: $0) }) ?? WalletManager.shared.getPrivateKey() else {
                throw ProviderError(code: Code.failed, message: AppLocalization.string("K couldn't unlock this address's key."))
            }
            // The key must be this address's own: a target picked on another account (the
            // account switched while Swap kept it) would pair this account's key with the other
            // account's address (audit 2026-11-24 #5).
            guard let owner = Kusdt.schnorrOwner(of: target.address),
                  let signer = try? KachatNamesService.xonlyKey(privateKey: secret),
                  signer == owner else {
                secret.resetBytes(in: secret.startIndex..<secret.endIndex)
                throw ProviderError(code: Code.failed, message: AppLocalization.string("This address doesn't belong to the account that's open now. Nothing was sent."))
            }
            wallet["secret"] = Kusdt.hex(secret)
            var request: [String: Any] = ["method": method, "params": paramsJSON, "wallet": wallet,
                                          "shownFeerate": prepared["feerate"] ?? NSNull(),
                                          "acceptedFee": prepared["acceptedFee"] ?? NSNull()]
            // the key leaves this function's hands whether execute answers, throws or times out
            // (audit 2026-11-21, #7)
            defer {
                wallet["secret"] = nil
                request["wallet"] = nil
                secret.resetBytes(in: secret.startIndex..<secret.endIndex)
            }
            if method == "kusdt_removeLiquidity" {
                request["quoted"] = ["kasOut": prepared["kasOut"] ?? NSNull(), "tokensOut": prepared["tokensOut"] ?? NSNull()] as [String: Any]
            } else {
                request["quoted"] = prepared["quote"] ?? NSNull()
            }
            let done: [String: Any]
            do {
                done = try await walletCall("execute", request)
            } catch let error as ProviderError where error.maybeSent {
                // it may have gone out: hold this address's coins and its trades (audit 2026-11-21, #1)
                hold(address: target.address, outpoints: coinsBefore)
                if !coinsBefore.isEmpty { ChatService.shared.reserveOutpoints(coinsBefore) }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    await TokenWallet.shared.refresh()
                }
                throw error
            }
            wallet["secret"] = nil

            for step in (done["steps"] as? [String]) ?? [] { AddressActivityNotifier.shared.markOwnTransaction(step) }
            // the coins it spent are held like a send's own (10 minutes), so a send from this
            // address right after can't pick them (audit, 2026-11-20)
            let spent = ((done["inputs"] as? [String]) ?? []).filter { $0.count > 65 && $0.count < 80 }
            if !spent.isEmpty { ChatService.shared.reserveOutpoints(spent) }
            if done["requote"] != nil {
                // The pool moved and pays less than approved: nothing was sent. Trestly's code
                // prepares it again from scratch, so the sheet shows the new quote with its own
                // warnings, fee and minimum check, not the first one's (audit, 2026-11-20).
                if method == "kusdt_removeLiquidity" {
                    seen = ["kasOut": prepared["kasOut"] ?? "0", "tokensOut": prepared["tokensOut"] ?? "0"]
                } else {
                    seen = ["quote": prepared["quote"] ?? "0"]
                }
                prepared = try await walletCall("prepare", ["method": method, "params": paramsJSON, "wallet": wallet])
                continue
            }
            guard let result = done["result"] as? [String: Any] else {
                throw ProviderError(code: Code.failed, message: AppLocalization.string("Trestly's pool code gave no result."))
            }
            if let txid = result["txid"] as? String {
                AddressActivityNotifier.shared.markOwnTransaction(txid)
                // looked up again until the swap's coins show (`TokenWallet.followTrade`)
                TokenWallet.shared.followTrade(txid: txid, address: target.address)
            } else {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    await TokenWallet.shared.refresh()
                }
            }
            return Done(result: result, prepared: prepared, fee: done["fee"], account: startAccount, inputs: spent)
        }
    }

    /// A swap that went through: a line in Notifications (the bell) and the kUSDT side in that
    /// address's history. Returns the text ("Swapped 10 KAS for 0.26 kUSDT"), for a banner;
    /// "Swap sent" when it went out and wasn't seen accepted in time (it may still be).
    @discardableResult
    static func recordSwap(_ done: Done, target: TrestlyTarget) -> String? {
        guard let txid = done.result["txid"] as? String,
              let amountIn = TrestlyApproval.number(done.prepared["amountIn"]),
              let amountOut = TrestlyApproval.number(done.result["amountOut"]) else { return nil }
        let bought = done.prepared["side"] as? String == "buy"
        let kas = KaspaUnit.amount(bought ? amountIn : amountOut)
        let kusdt = TokenAmount.amount(bought ? amountOut : amountIn, token: .kusdt)
        let confirmed = done.result["confirmed"] as? Bool != false
        let text = String(format: AppLocalization.string(confirmed ? "Swapped %@ for %@" : "Swap sent: %@ for %@"),
                          bought ? kas : kusdt, bought ? kusdt : kas)
        // the bell of the account the trade started on, as its history (audit 2026-12-01-3 W4)
        recordInBell(id: "trestly-swap-\(txid)",
                     title: AppLocalization.string(confirmed ? "Swap Complete" : "Swap Sent"),
                     body: text, account: done.account ?? currentAccount)
        TokenWallet.shared.noteSwap(token: .kusdt, spendingIndex: target.spendingIndex, txid: txid,
                                    units: bought ? amountOut : amountIn, sold: !bought,
                                    fee: TrestlyApproval.number(done.fee),
                                    // the account the trade started on (audit 2026-12-07 L17)
                                    account: done.account)
        // and in Buy/Sell History, with the ChangeNOW swaps (owner, 2026-11-27)
        SwapService.shared.recordKusdtSwap(txid: txid, bought: bought, amountIn: amountIn,
                                           amountOut: amountOut, address: target.address,
                                           confirmed: confirmed, forAccount: done.account, spent: done.inputs)
        return text
    }

    /// A trade whose outcome K doesn't know (`maybeSent`): a line in the bell of the account it
    /// started on, opening Manage kUSDT, with what was traded (when known) and what to check. Used
    /// by Swap and by Trestly's site inside K alike (audit 2026-12-01-3 W4: the site's trades and
    /// a trade outliving an account switch said nothing).
    static func recordMaybeSent(_ failure: ProviderError, summary: String, account: String?) {
        let now = Date()
        recordInBell(id: "trestly-swap-unknown-\(Int64(now.timeIntervalSince1970 * 1000))",
                     title: AppLocalization.string("Swap Outcome Unknown"),
                     body: summary.isEmpty ? failure.message : summary + "\n" + failure.message,
                     account: account)
    }

    static var currentAccount: String? { WalletManager.shared.currentWallet?.publicAddress.lowercased() }

    /// A kUSDT line (`.token`, opening Manage kUSDT) in `account`'s bell (audit 2026-12-01-3 W4).
    /// The bell holds only the signed-in account's rows in memory and saves each account's feed
    /// under its own key, reloading it at sign-in. So for another account still saved on this
    /// phone the row is added to that saved feed, newest first and capped as the bell caps it, and
    /// shows the next time that account signs in. An account no longer on the phone (deleted
    /// meanwhile) gets nothing, so nothing of it is written back.
    static func recordInBell(id: String, title: String, body: String, account: String?) {
        guard let account = account?.lowercased() else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        if currentAccount == account {
            GlobalNotificationCenter.shared.record(id: id, source: .token, title: title, body: body,
                                                   timestamp: now, targetId: WalletToken.kusdt.id)
            return
        }
        guard let saved = WalletManager.shared.savedAccounts.first(where: { $0.publicAddress.lowercased() == account }) else { return }
        // GlobalNotificationCenter's own key for that account's feed
        let key = "globalNotifCenter.entries.\(saved.publicAddress)"
        var stored: [GlobalNotificationCenter.Entry] = []
        if let data = UserDefaults.standard.data(forKey: key) {
            // a feed this build can't read is left as it is, never overwritten
            guard let decoded = try? JSONDecoder().decode([GlobalNotificationCenter.Entry].self, from: data) else { return }
            stored = decoded
        }
        guard !stored.contains(where: { $0.id == id }) else { return }
        stored.insert(GlobalNotificationCenter.Entry(id: id, source: .token, title: title, body: body, timestamp: now,
                                                     targetId: WalletToken.kusdt.id, recordedAt: now), at: 0)
        if stored.count > 100 { stored.removeLast(stored.count - 100) }
        if let data = try? JSONEncoder().encode(stored) { UserDefaults.standard.set(data, forKey: key) }
    }

    // MARK: K's own reservations (audit 2026-12-01 M3)

    // Trestly's pinned code picks the address's KAS coins itself. It leaves out coins it spent
    // (its own pending set, private to the page) and coins already spent in the mempool, but it
    // can't see K's reservations: the coins a scheduled KaPost's signed transaction will spend
    // (`KaPostsScheduledStore`) and the coins a K send is submitting right now (`ChatService`'s
    // holds, placed just before the submit). The page offers no hook to mark coins as taken, and
    // its files are pinned, so K checks the address itself instead:
    // - a coin a scheduled post holds: the trade is refused (it would make the post invalid at
    //   its time), until the post goes out or from another address;
    // - a coin a K send holds: the trade waits a few seconds for that send to reach the mempool
    //   (where Trestly's code sees it as spent) or a block. A hold still there after that is one
    //   left from a send that already landed or a trade that gave no answer; at worst one of the
    //   two transactions is refused by the network and nothing is lost.

    /// The address's coin ids ("txid:index") from K's node, once none is reserved by K. Throws
    /// when a scheduled post holds one, or when the coins can't be read while scheduled posts
    /// hold coins (K can't tell which address they're on). An unreadable list with nothing
    /// scheduled answers empty, as before.
    private static func coinsClearOfK(address: String, settleHeld: Bool = false) async throws -> [String] {
        var waits = 0
        while true {
            // the REST API alone can't say a scheduled post's coin is here: read as no answer (audit 2026-12-08-6 L18)
            let read = try? await NodePoolService.shared.getUtxosByAddressesSourced([address])
            guard let read, !read.fromRest else {
                let scheduled = KaPostsScheduledStore.shared.entries.contains { $0.status == .scheduled }
                guard !scheduled else {
                    throw ProviderError(code: Code.busy, message: AppLocalization.string("K couldn't read this address's coins to check them before the trade. Nothing was sent. Try again in a moment."))
                }
                return []
            }
            let utxos = read.utxos
            if KaPostsScheduledStore.filterReserved(utxos).count != utxos.count {
                throw ProviderError(code: Code.busy, message: AppLocalization.string("A scheduled post is holding coins on this address until it posts. Nothing was sent. Trade from another address, or after the post goes out."))
            }
            let ids = utxos.map(\.id)
            guard settleHeld, waits < 4 else { return ids }
            let held = ChatService.shared.heldOutpointKeys()
            guard ids.contains(where: { held.contains($0) }) else { return ids }
            waits += 1
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    /// One call into Trestly's code; its refusal becomes the provider's error (their message, their code).
    static func walletCall(_ function: String, _ request: [String: Any], quote: Bool = false) async throws -> [String: Any] {
        let answer: [String: Any]
        do {
            answer = quote
                ? try await KusdtCore.shared.quote(request: request)
                : try await KusdtCore.shared.wallet(function, request: request)
        } catch KusdtCore.CoreError.maybeSent(let why) {
            throw ProviderError(code: Code.failed, message: maybeSentMessage(why), maybeSent: true)
        } catch {
            throw ProviderError(code: Code.failed, message: UserFacingError.message(for: error))
        }
        if let message = answer["error"] as? String {
            let code = (answer["code"] as? NSNumber)?.intValue ?? Code.failed
            // Trestly's code speaks English and its own terms: the raw text is logged, and a
            // translated sentence is shown (audit 2026-12-10-5 M11)
            AppLog.log("[Trestly] %@ refused (%d): %@", function, code, String(message.prefix(300)))
            if answer["maybeSent"] as? Bool == true {
                throw ProviderError(code: code, message: maybeSentMessage(AppLocalization.string("Trestly's pool code stopped before saying whether the trade went out.")), maybeSent: true)
            }
            throw ProviderError(code: code, message: AppLocalization.string("Trestly's pool couldn't do this trade. Nothing was sent."))
        }
        return answer
    }

    private static func maybeSentMessage(_ why: String) -> String {
        why + " " + AppLocalization.string("The trade may have gone through.") + " "
            + AppLocalization.string("Check the address's history before trying again.")
    }

    // MARK: Trades that may have gone out

    /// A trade whose `execute` gave no answer may still land (audit 2026-11-21, #1): its address
    /// takes no new trade until one of the coins it held before is spent (the trade shows on the
    /// network) or `holdSeconds` pass. Kept on the phone, so a relaunch doesn't drop it.
    private struct MaybeSentHold: Codable {
        let until: Date
        let outpoints: [String]
    }

    private static let holdsKey = "kachat_trestly_maybe_sent_holds"
    private static let holdSeconds: TimeInterval = 600

    private static var holds: [String: MaybeSentHold] {
        get {
            guard let data = UserDefaults.standard.data(forKey: holdsKey),
                  let decoded = try? JSONDecoder().decode([String: MaybeSentHold].self, from: data) else { return [:] }
            return decoded
        }
        set {
            let now = Date()
            let live = newValue.filter { $0.value.until > now }
            if live.isEmpty {
                UserDefaults.standard.removeObject(forKey: holdsKey)
            } else if let data = try? JSONEncoder().encode(live) {
                UserDefaults.standard.set(data, forKey: holdsKey)
            }
        }
    }

    private static func hold(address: String, outpoints: [String]) {
        var all = holds
        all[address] = MaybeSentHold(until: Date().addingTimeInterval(holdSeconds), outpoints: outpoints)
        holds = all
    }

    /// Minutes left on this address's hold, or nil when it may trade: no hold, the hold ran out,
    /// or a coin it had before is gone from the node (the earlier trade landed). A gone coin counts
    /// only while this run still reserves the hold's coins: then no send of K's could have spent
    /// it. After a relaunch the reservation is gone, a send may have taken one, and the hold lasts
    /// its ten minutes (release audit 2026-11-27, Low).
    static func heldMinutes(for address: String) async -> Int? {
        guard let held = holds[address] else { return nil }
        let left = held.until.timeIntervalSinceNow
        guard left > 0 else {
            var all = holds
            all[address] = nil
            holds = all
            return nil
        }
        let reserved = ChatService.shared.heldOutpointKeys()
        if !held.outpoints.isEmpty, held.outpoints.allSatisfy({ reserved.contains($0) }),
           // a node's answer only: the REST API alone, empty, says nothing, and lifted the hold (audit 2026-12-08-5 M10)
           let read = try? await NodePoolService.shared.getUtxosByAddressesSourced([address]), !read.fromRest {
            let present = Set(read.utxos.map(\.id))
            if held.outpoints.contains(where: { !present.contains($0) }) {
                var all = holds
                all[address] = nil
                holds = all
                return nil
            }
        }
        return max(1, Int((left / 60).rounded(.up)))
    }
}
