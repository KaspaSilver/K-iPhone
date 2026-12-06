#if DEBUG
import Foundation
import P256K

/// The gift request pot against silverc's own output for contracts/gift_request_pot.sil, byte for byte, and its
/// transactions written out for Kaspa's own rules to judge (scripts/gift_request_check): K's request and taking out must
/// pass, and what a thief would try must fail. Run it in the simulator:
/// `SIMCTL_CHILD_KACHAT_GIFTASK_OUT=/private/tmp/gift_request.json xcrun simctl launch <device> com.kachat.app`,
/// then look for GIFTASK in the log.
enum GiftRequestSelfTest {
    /// silverc's script for an owner key of 0x22 bytes.
    private static let silverc = "7604030e3147876375b3519c69b4519c690270177600050000000001a569b1b9bf00c378876900d5200000000000000000000000000000000000"
        + "000000000000000000000000000000876900c2b9be0390d00394a26900c20480969800a26975516776048e53bef6876375768201419d75762022"
        + "22222222222222222222222222222222222222222222222222222222222222ac697551676a6868"

    static func runIfAsked() {
        guard let path = ProcessInfo.processInfo.environment["KACHAT_GIFTASK_OUT"] else { return }
        do {
            let matches = GiftRequestPot(owner: Data(repeating: 0x22, count: 32))?.redeem.hexString == silverc
            let keys = [Data(repeating: 0x07, count: 32), Data(repeating: 0x09, count: 32)]
            let publicKeys = try keys.map { Data(try P256K.Schnorr.PrivateKey(dataRepresentation: $0).xonly.bytes) }
            let (ownerKey, askerKey) = (keys[0], keys[1])
            let pot = GiftRequestPot(owner: publicKeys[0])!
            let owner = KaspaAddress(hrp: "kaspa", type: .pubKey, payload: publicKeys[0]).address
            let asker = KaspaAddress(hrp: "kaspa", type: .pubKey, payload: publicKeys[1]).address
            let daa: UInt64 = 600_000_000

            func coin(_ amount: UInt64, age: UInt64, _ index: UInt32 = 0) -> UTXO {
                UTXO(address: "", outpoint: .init(transactionId: String(repeating: "c4", count: 32), index: index), amount: amount,
                     scriptPublicKey: pot.lockingScript, blockDaaScore: daa - age, isCoinbase: false)
            }
            func changed(_ tx: KaspaRpcTransaction, inputs: [KaspaRpcTransactionInput]? = nil, outputs: [KaspaRpcTransactionOutput]) -> KaspaRpcTransaction {
                KaspaRpcTransaction(version: tx.version, inputs: inputs ?? tx.inputs, outputs: outputs, lockTime: tx.lockTime,
                                    subnetworkId: tx.subnetworkId, gas: tx.gas, payload: tx.payload)
            }
            func output(_ value: UInt64, _ script: Data) -> KaspaRpcTransactionOutput {
                KaspaRpcTransactionOutput(value: value, scriptPublicKey: KaspaScriptPublicKey(version: 0, script: script))
            }

            // the note: signed by the asker, sealed to the owner, read back by the owner only; one naming an address
            // whose key didn't sign it is refused
            let potAddress = pot.address ?? ""
            let note = try GiftRequestNote.make(pot: potAddress, address: asker, message: "Hi! Just made my account 👋", mark: "0123456789abcdef", key: askerKey)
            let payload = try note.sealed(to: pot.owner, senderKey: askerKey)
            var forged = try GiftRequestNote.make(pot: potAddress, address: asker, message: "pls", mark: "0123456789abcdef", key: ownerKey)
            forged = GiftRequestNote(a: asker, m: "pls", d: "0123456789abcdef", s: forged.s)
            let forgedPayload = try forged.sealed(to: pot.owner, senderKey: ownerKey)
            let noteReads = GiftRequestNote.open(payloadHex: payload.hexString, privateKey: ownerKey, pot: potAddress) == note
                && GiftRequestNote.open(payloadHex: payload.hexString, privateKey: askerKey, pot: potAddress) == nil
                && GiftRequestNote.open(payloadHex: forgedPayload.hexString, privateKey: ownerKey, pot: potAddress) == nil
                && GiftRequestNote.open(payloadHex: payload.hexString, privateKey: ownerKey, pot: owner) == nil
            let long = try? GiftRequestNote.make(pot: potAddress, address: asker, message: String(repeating: "👨‍👩‍👧‍👦", count: 100), mark: "0123456789abcdef", key: askerKey)
                .sealed(to: pot.owner, senderKey: askerKey)
            let capped = long.map { $0.count <= GiftRequestNote.maxPayloadBytes } ?? false

            let one = coin(100_000_000, age: 6_010)
            let asked = try pot.ask(coin: one, payload: payload)
            let big = coin(5_000_000_000, age: 6_010)
            let askedBig = try pot.ask(coin: big, payload: payload)
            let two = [coin(100_000_000, age: 10, 0), coin(30_000_000, age: 10, 1)]
            let takenOut = try pot.takeOut(coins: two, to: owner, privateKey: ownerKey)
            let oldTwo = [coin(100_000_000, age: 6_100, 0), coin(30_000_000, age: 6_100, 1)]
            let thief = Data([0x20]) + publicKeys[1] + Data([0xac])
            let fee = one.amount - asked.outputs[0].value
            let small = coin(10_000_000 + fee, age: 6_010)
            let cases: [(String, [UTXO], KaspaRpcTransaction, Bool)] = [
                ("a request", [one], asked, false),
                ("a request from a big pot", [big], askedBig, false),
                ("taking everything out", two, takenOut, false),
                // what a thief would try
                ("part of the pot to someone else", [one], changed(asked, outputs: [output(asked.outputs[0].value - 50_000_000, pot.lockingScript), output(50_000_000, thief)]), true),
                ("the pot to someone else", [one], changed(asked, outputs: [output(asked.outputs[0].value, thief)]), true),
                ("more than the fee kept", [one], changed(asked, outputs: [output(one.amount - GiftRequestPot.maxFee - 1_000, pot.lockingScript)]), true),
                ("asking too often", [coin(100_000_000, age: 5_000)], asked, true),
                ("below the least", [small], changed(asked, outputs: [output(small.amount - fee - 1, pot.lockingScript)]), true),
                ("two coins asked with at once", oldTwo, changed(asked, inputs: oldTwo.map { c in KaspaRpcTransactionInput(previousOutpoint: c.outpoint, signatureScript: asked.inputs[0].signatureScript, sequence: GiftRequestPot.gap, sigOpCount: 0) },
                                                           outputs: [output(oldTwo[0].amount + oldTwo[1].amount - 300_000, pot.lockingScript)]), true),
                ("taking out with another key", two, try pot.takeOut(coins: two, to: asker, privateKey: askerKey), true),
            ]
            let out = cases.map { name, coins, tx, fails -> [String: Any] in
                ["name": name, "daa": daa, "version": 0, "lockTime": tx.lockTime, "id": KasiaTransactionBuilder.computeTransactionId(tx), "mass": 0,
                 "payload": tx.payload.hexString, "fails": fails,
                 "inputs": zip(tx.inputs, coins).map { i, c -> [String: Any] in
                     ["txId": i.previousOutpoint.transactionId, "index": i.previousOutpoint.index, "sequence": i.sequence, "sigOps": i.sigOpCount,
                      "signatureScript": i.signatureScript.hexString, "amount": c.amount, "script": c.scriptPublicKey.hexString, "coinDaa": c.blockDaaScore, "covenant": ""] },
                 "outputs": tx.outputs.map { o -> [String: Any] in ["value": o.value, "script": o.scriptPublicKey.script.hexString, "covenant": "", "by": 0] }]
            }
            let data = try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted])
            try data.write(to: URL(fileURLWithPath: path))
            let read = GiftRequestPot.entry(signatureScriptHex: asked.inputs[0].signatureScript.hexString) == .ask
                && GiftRequestPot.entry(signatureScriptHex: takenOut.inputs[0].signatureScript.hexString) == .takeOut
            AppLog.log("%@", "GIFTASK silverc \(matches) note \(noteReads) capped \(capped) read \(read) fee \(fee) pot \(pot.address ?? "") -> \(path)")
        } catch {
            AppLog.log("%@", "GIFTASK failed: \(error)")
        }
    }
}
#endif
