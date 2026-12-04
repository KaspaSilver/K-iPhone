#if DEBUG
import Foundation
import P256K

/// Kaspa Gift against silverc's own output for contracts/kaspa_gift.sil, byte for byte, and transactions of both
/// kinds written out for Kaspa's script engine to judge (scripts/kaspa_gift_check). Run it in the simulator:
/// `SIMCTL_CHILD_KACHAT_GIFT_OUT=/private/tmp/gift.json xcrun simctl launch <device> com.kachat.app`,
/// then look for GIFT in the log.
enum KaspaGiftSelfTest {
    static func runIfAsked() {
        guard let path = ProcessInfo.processInfo.environment["KACHAT_GIFT_OUT"] else { return }
        do {
            let keys = [Data(repeating: 0x07, count: 32), Data(repeating: 0x09, count: 32)]
            let addresses = try keys.map { KaspaAddress(hrp: "kaspa", type: .pubKey, payload: Data(try P256K.Schnorr.PrivateKey(dataRepresentation: $0).xonly.bytes)).address }
            let compiled = KaspaGift(recipient: Data(repeating: 0x11, count: 32), sender: Data(repeating: 0x22, count: 32), expiresAt: 1_800_000_000_000)?.redeem.hexString
            let matches = compiled == silverc
            let publicKeys = try keys.map { Data(try P256K.Schnorr.PrivateKey(dataRepresentation: $0).xonly.bytes) }
            let gift = KaspaGift(recipient: publicKeys[0], sender: publicKeys[1], expiresAt: 1_800_000_000_000)!
            let coins = [5 as UInt64, 2].enumerated().map { index, kas in
                UTXO(address: gift.address ?? "", outpoint: .init(transactionId: String(repeating: "ab", count: 32), index: UInt32(index)),
                     amount: kas * 100_000_000, scriptPublicKey: gift.lockingScript, blockDaaScore: 1, isCoinbase: false)
            }
            let opened = try gift.spend(.open, coins: coins, to: addresses[0], privateKey: keys[0])
            let back = try gift.spend(.takeBack, coins: coins, to: addresses[1], privateKey: keys[1])
            let stolen = try gift.spend(.open, coins: coins, to: addresses[1], privateKey: keys[1])
            // by link: made from the giver's words, read back from the link's text alone
            let link = KaspaGiftLink(root: keys[0], sender: publicKeys[1], expiresAt: 1_800_000_000_000)!
            var read: KaspaGiftLink?
            if let url = link.url, case .gift(let parsed) = KaChatInternalLink.match(in: "Open this: \(url.absoluteString).")?.link { read = parsed }
            let byLink = try link.gift.spend(.open, coins: coins, to: addresses[0], privateKey: read?.claimKey ?? keys[0])
            let linkReads = read == link && link.gift.senderAddress.hasSuffix(addresses[1].suffix(40)) && KaspaGiftLink(code: "abc") == nil
                && KaspaGiftLink.preview(of: link.url?.absoluteString ?? "")?.contains("gift/open") == false
            try link.url?.absoluteString.write(toFile: path + ".link", atomically: true, encoding: .utf8)
            let cases: [(String, KaspaRpcTransaction, KaspaGift)] = [("open", opened, gift), ("takeBack", back, gift), ("openByOther", stolen, gift), ("openByLink", byLink, link.gift)]
            let out = cases.map { name, tx, gift -> [String: Any] in
                ["name": name, "lockTime": tx.lockTime, "script": gift.lockingScript.hexString, "id": KasiaTransactionBuilder.computeTransactionId(tx),
                 "outputs": tx.outputs.map { ["value": $0.value, "script": $0.scriptPublicKey.script.hexString] as [String: Any] },
                 "inputs": zip(tx.inputs, coins).map { ["txId": $0.previousOutpoint.transactionId, "index": $0.previousOutpoint.index, "sequence": $0.sequence,
                                                       "sigOps": $0.sigOpCount, "signatureScript": $0.signatureScript.hexString, "amount": $1.amount] as [String: Any] }]
            }
            try JSONSerialization.data(withJSONObject: out, options: .prettyPrinted).write(to: URL(fileURLWithPath: path))
            let content = KaspaGiftNote(address: gift.address ?? "", amountSompi: 1, expiresAt: 2, txId: "ab")
            let reads = content.text.flatMap(KaspaGiftNote.parse) == content && KaspaGiftNote.parse("{\"type\":\"reply\"}") == nil && KaspaGiftNote.parse("hi") == nil
            let refused = KaspaGift(recipient: publicKeys[0], sender: publicKeys[0], expiresAt: 1_800_000_000_000) == nil
                && KaspaGift(recipient: publicKeys[0], sender: publicKeys[1], expiresAt: 1 << 47) == nil
            // what histories and the Explorer make of each
            func kind(_ tx: KaspaRpcTransaction, to address: String) -> ExplorerTxKind {
                ExplorerAPI.classify(payloadHex: tx.payload.hexString, subnetwork: nil, covenants: [], signatureScripts: tx.inputs.map(\.signatureScript.hexString),
                                     outputs: [address], network: .mainnet).0
            }
            let toGiver = try gift.spend(.open, coins: coins, to: addresses[1], privateKey: keys[0])
            let named = kind(opened, to: addresses[0]) == .giftOpened && kind(back, to: addresses[1]) == .giftReturned && kind(toGiver, to: addresses[1]) == .giftReturned
                && CovenantReader.funding(signatureScript: opened.inputs[0].signatureScript.hexString) == .giftSent
                && CovenantReader.kind(signatureScripts: [String(repeating: "41", count: 250), "41" + String(repeating: "ab", count: 65)], outputs: [], payloadHex: "") == nil
            AppLog.log("%@", "GIFT named \(named)")
            // every moment a gift can be given for is one the words look at
            let began = Date(), day = KaspaGiftSlots.first + 86_400_000
            let noon = Date(timeIntervalSince1970: Double(day) / 1000 + 43_200)
            // a day's quarters, then every minute of it too
            let quarters = KaspaGiftSlots.addresses(root: keys[0], sender: publicKeys[1], from: day, to: day + 86_400_000 - 1, now: noon.addingTimeInterval(400 * 86_400))
            let grid = KaspaGiftSlots.addresses(root: keys[0], sender: publicKeys[1], from: day, to: day + 86_400_000 - 1, now: noon)
            let quarter = KaspaGiftSlots.quarter(from: Date(timeIntervalSince1970: Double(day) / 1000 + 12 * 3600 + 15 * 60))
            let later = KaspaGiftSlots.quarter(from: Date(timeIntervalSince1970: Double(day) / 1000 + 12 * 3600 + 15 * 60 + 1))
            let isFound = quarters.count == 240 && grid.count == 240 + 1_440 - 96 && Set(quarters.keys).isSubset(of: grid.keys) && quarter == day + 44_100_000 && later == day + 45_000_000
                && [quarter, quarter + 1, later, day + 3_600_003, day + 43_500_000 + 60_000].allSatisfy { moment in
                    KaspaGiftLink(root: keys[0], sender: publicKeys[1], expiresAt: moment)?.gift.address.flatMap { grid[$0] } == moment
                }
            AppLog.log("%@", "GIFT moments \(isFound), a day's in \(String(format: "%.3f", Date().timeIntervalSince(began))) s")
            AppLog.log("%@", "GIFT script \(matches) link \(linkReads) content \(reads) refused \(refused) written \(path)")
        } catch {
            AppLog.log("%@", "GIFT failed \(error)")
        }
    }

    /// `silverc contracts/kaspa_gift.sil` with recipient 11..., sender 22..., expiresAt 1800000000000.
    private static let silverc = "76042426ad45876375768201419d7576201111111111111111111111111111111111111111111111111111111111111111ac6975516776045e85493e876375768201419d750600505c18a30176050088526a74a269b076202222222222222222222222222222222222222222222222222222222222222222ac697551676a6868"
}
#endif
