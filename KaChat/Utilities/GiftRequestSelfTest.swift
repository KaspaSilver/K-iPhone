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
    /// silverc's own script of contracts/gift_request_pot_v2.sil for the same key (MAX_FEE 500,000), compiled on its own.
    private static let silvercV2 = "7604030e3147876375b3519c69b4519c690270177600050000000001a569b1b9bf00c378876900d5200000000000000000000000000000000000"
        + "000000000000000000000000000000876900c2b9be0320a10794a26900c20480969800a26975516776048e53bef6876375768201419d75762022"
        + "22222222222222222222222222222222222222222222222222222222222222ac697551676a6868"

    static func runIfAsked() {
        guard let path = ProcessInfo.processInfo.environment["KACHAT_GIFTASK_OUT"] else { return }
        do {
            let matches = GiftRequestPot(owner: Data(repeating: 0x22, count: 32))?.redeem.hexString == silverc
                && GiftRequestPot(owner: Data(repeating: 0x22, count: 32), version: 2)?.redeem.hexString == silvercV2
                && silvercV2 != silverc
                && GiftRequestPot.version(ofRedeem: GiftRequestPot(owner: Data(repeating: 0x22, count: 32), version: 2)!.redeem) == 2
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
            let payload = try note.sealed(for: pot, ownerKey: nil, senderKey: askerKey)
            var forged = try GiftRequestNote.make(pot: potAddress, address: asker, message: "pls", mark: "0123456789abcdef", key: ownerKey)
            forged = GiftRequestNote(a: asker, m: "pls", d: "0123456789abcdef", s: forged.s)
            let forgedPayload = try forged.sealed(for: pot, ownerKey: nil, senderKey: ownerKey)
            let noteReads = GiftRequestNote.open(payloadHex: payload.hexString, privateKey: ownerKey, pot: potAddress) == note
                && GiftRequestNote.open(payloadHex: payload.hexString, privateKey: askerKey, pot: potAddress) == nil
                && GiftRequestNote.open(payloadHex: forgedPayload.hexString, privateKey: ownerKey, pot: potAddress) == nil
                && GiftRequestNote.open(payloadHex: payload.hexString, privateKey: ownerKey, pot: owner) == nil
            let long = try? GiftRequestNote.make(pot: potAddress, address: asker, message: String(repeating: "👨‍👩‍👧‍👦", count: 100), mark: "0123456789abcdef", key: askerKey)
                .sealed(for: pot, ownerKey: nil, senderKey: askerKey)
            let capped = long.map { $0.count <= GiftRequestNote.maxPayloadBytes } ?? false

            // version 2 (owner, 2026-12-19): the note is a box to the owner's quantum-safe key, opened only with the
            // owner's words; the longest one still fits under the pot's 0.005 KAS
            let pot2 = GiftRequestPot(owner: publicKeys[0], version: 2)!
            let pot2Address = pot2.address ?? ""
            let ownerQS = QuantumSafeKeys(seed: Data(repeating: 0x5a, count: 64), chattingAddress: pot2.ownerAddress)
            let askerQS = QuantumSafeKeys(seed: Data(repeating: 0x6b, count: 64), chattingAddress: asker)
            let record = try QuantumSafeKeyRecord.make(keys: ownerQS, kid: 0, createdMs: 1_766_000_000_000, chattingPrivateKey: ownerKey)
            let ownerContext = QuantumSafeReader.Context(account: ownerQS.account, keys: ownerQS, privateKey: ownerKey, counterpart: nil)
            let askerContext = QuantumSafeReader.Context(account: askerQS.account, keys: askerQS, privateKey: askerKey, counterpart: nil)
            let note2 = try GiftRequestNote.make(pot: pot2Address, address: asker, message: "Hi! Just made my account 👋", mark: "0123456789abcdef", key: askerKey)
            let payload2 = try note2.sealed(for: pot2, ownerKey: record, senderKey: askerKey)
            let boxed = QuantumSafeCipher.kind(of: Data(payload2.dropFirst(GiftRequestNote.prefix.count))) == QuantumSafeCipher.Kind.box.rawValue
            let noRecord = (try? note2.sealed(for: pot2, ownerKey: nil, senderKey: askerKey)) == nil
            let note2Reads = boxed && noRecord
                && GiftRequestNote.open(payloadHex: payload2.hexString, privateKey: ownerKey, pot: pot2Address, quantumSafe: ownerContext) == note2
                && GiftRequestNote.open(payloadHex: payload2.hexString, privateKey: ownerKey, pot: pot2Address) == nil
                && GiftRequestNote.open(payloadHex: payload2.hexString, privateKey: askerKey, pot: pot2Address, quantumSafe: askerContext) == nil
                && GiftRequestNote.open(payloadHex: payload2.hexString, privateKey: ownerKey, pot: potAddress, quantumSafe: ownerContext) == nil
            let longest = String(repeating: "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", count: 100)
            let long2 = try GiftRequestNote.make(pot: pot2Address, address: asker, message: longest, mark: "0123456789abcdef0123456789abcdef", key: askerKey)
                .sealed(for: pot2, ownerKey: record, senderKey: askerKey)
            let capped2 = long2.count <= GiftRequestNote.maxPayloadBytesV2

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
            func coin2(_ amount: UInt64, age: UInt64, _ index: UInt32 = 0) -> UTXO {
                UTXO(address: "", outpoint: .init(transactionId: String(repeating: "d5", count: 32), index: index), amount: amount,
                     scriptPublicKey: pot2.lockingScript, blockDaaScore: daa - age, isCoinbase: false)
            }
            let one2 = coin2(100_000_000, age: 6_010)
            // the longest box note: it must fit under version 2's MAX_FEE, and version 1's can't take it
            let asked2 = try pot2.ask(coin: one2, payload: long2)
            let fee2 = one2.amount - asked2.outputs[0].value
            let tooBigForV1 = (try? pot.ask(coin: one, payload: long2)) == nil
            let two2 = [coin2(100_000_000, age: 10, 0), coin2(30_000_000, age: 10, 1)]
            let moved = try pot.takeOut(coins: two, to: pot2Address, privateKey: ownerKey)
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
                // version 2
                ("a quantum-safe request, the longest note", [one2], asked2, false),
                ("version 1's Kaspa moved to version 2", two, moved, false),
                ("taking everything out of version 2", two2, try pot2.takeOut(coins: two2, to: owner, privateKey: ownerKey), false),
                ("more than version 2's fee kept", [one2], changed(asked2, outputs: [output(one2.amount - GiftRequestPot.maxFeeV2 - 1_000, pot2.lockingScript)]), true),
                ("version 2's pot to someone else", [one2], changed(asked2, outputs: [output(asked2.outputs[0].value, thief)]), true),
                ("asking version 2 too often", [coin2(100_000_000, age: 5_000)], asked2, true),
                ("taking out of version 2 with another key", two2, try pot2.takeOut(coins: two2, to: asker, privateKey: askerKey), true),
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
            AppLog.log("%@", "GIFTASK silverc \(matches) note \(noteReads) capped \(capped) read \(read) fee \(fee) pot \(pot.address ?? "") "
                + "v2 note \(note2Reads) capped \(capped2) fee \(fee2) of \(GiftRequestPot.maxFeeV2) v1 refuses \(tooBigForV1) -> \(path)")
        } catch {
            AppLog.log("%@", "GIFTASK failed: \(error)")
        }
    }
}
#endif
