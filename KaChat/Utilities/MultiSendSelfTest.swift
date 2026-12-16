#if DEBUG
import Foundation
import P256K

/// Multi Send's plan and its signatures, on made-up coins: every coin signed by its own address's key, nothing lost, and
/// what the Review says leaves each address adding up to the amount plus the fee. Run it in the simulator:
/// `SIMCTL_CHILD_KACHAT_MULTI_SEND_TEST=1 xcrun simctl launch <device> com.kachat.app`, then look for MULTISEND in the log.
enum MultiSendSelfTest {
    private struct Address {
        let address: String
        let script: Data
        let key: Data
        let redeem: Data?
    }

    static func runIfAsked() {
        guard ProcessInfo.processInfo.environment["KACHAT_MULTI_SEND_TEST"] != nil else { return }
        do {
            let all = try (1...5).map { try make($0, quantum: $0 == 3 || $0 == 4) }
            let recipient = try make(40, quantum: false)
            let fresh = try make(41, quantum: true)
            let kas: UInt64 = 100_000_000
            // 0: the Chatting Address; 1: regular; 2 and 3: quantum-protected; 4: regular, many small coins
            let sources = [
                source(all[0], chatting: true, [50 * kas]),
                source(all[1], [4 * kas, 3 * kas]),
                source(all[2], quantum: true, [10 * kas, 2 * kas, kas / 2]),
                source(all[3], quantum: true, [5 * kas]),
                source(all[4], Array(repeating: kas / 4, count: 90)),
            ]
            let amounts: [UInt64?] = [kas / 5, kas, 12 * kas, 12 * kas + 49_000_000, 17 * kas + 45_000_000, 20 * kas, 24 * kas, 30 * kas, nil]
            var passed = 0, tried = 0
            func check(_ plan: MultiSendPlan, extra: UInt64) throws {
                tried += 1
                let tx = try KasiaTransactionBuilder.buildMultiSendTx(
                    plan, to: recipient.address, changeAddress: plan.changeGoesToFresh ? fresh.address : plan.changeOwner,
                    signers: Dictionary(uniqueKeysWithValues: all.map { ($0.address, ($0.key, $0.redeem)) }))
                let spent = plan.coins.reduce(UInt64(0)) { $0 + $1.utxo.amount }
                let paid = tx.outputs.reduce(UInt64(0)) { $0 + $1.value }
                let fee = plan.estimate.networkFee + plan.estimate.foldedChange
                let adds = spent == paid + fee && tx.outputs[0].value == plan.amount && plan.leaving.reduce(UInt64(0)) { $0 + $1.sompi } == plan.amount + fee
                let distinct = Set(plan.estimate.spentOutpoints).count == tx.inputs.count && tx.inputs.count <= KasiaTransactionBuilder.maxInputsPerTransaction
                // a quantum-protected address is spent whole or not at all, and never gets its change back
                let whole = [2, 3].allSatisfy { at in
                    let count = plan.coins.filter { $0.address == all[at].address }.count
                    return count == 0 || count == sources[at].coins.count
                }
                let changeSafe = plan.change == 0 || plan.changeGoesToFresh || ![all[2].address, all[3].address].contains(plan.changeOwner ?? "")
                let signed = try tx.inputs.indices.allSatisfy { index in
                    let coin = plan.coins[index]
                    guard let owner = all.first(where: { $0.script == coin.utxo.scriptPublicKey }) else { return false }
                    var hash = [UInt8](try KasiaTransactionBuilder.computeSighash(transaction: tx, inputIndex: index, utxoScriptPubKey: coin.utxo.scriptPublicKey, utxoAmount: coin.utxo.amount))
                    let script = tx.inputs[index].signatureScript
                    // the key the coin itself names: in its script, or in the redeem script whose hash it is
                    let lock = owner.redeem ?? coin.utxo.scriptPublicKey
                    let tail = owner.redeem.map { Data([UInt8($0.count)]) + $0 } ?? Data()
                    guard script.count == 66 + tail.count, script.first == 0x41, script[script.startIndex + 65] == 0x01, Data(script.suffix(tail.count)) == tail else { return false }
                    let signature = try P256K.Schnorr.SchnorrSignature(dataRepresentation: Data(script.dropFirst().prefix(64)))
                    return P256K.Schnorr.XonlyKey(dataRepresentation: Data(lock.dropFirst().prefix(32))).isValid(signature, for: &hash)
                }
                if adds, distinct, whole, changeSafe, signed { passed += 1 }
                let names = plan.leaving.map { item in "\(all.firstIndex { $0.address == item.address } ?? -1):\(KaspaUnit.plain(item.sompi))" }.joined(separator: " ")
                AppLog.log("%@", "MULTISEND \(KaspaUnit.plain(plan.amount)) extra \(extra) from [\(names)] change \(KaspaUnit.plain(plan.change)) fresh \(plan.changeGoesToFresh) capped \(plan.isCapped) coins \(tx.inputs.count) adds \(adds) distinct \(distinct) whole \(whole) safe \(changeSafe) signed \(signed)")
            }
            for amount in amounts {
                for extra in [UInt64(0), 2_000_000] {
                    let plan = try KasiaTransactionBuilder.planMultiSend(sources: sources, amount: amount, recipientScriptPubKey: recipient.script, extraFeeSompi: extra)
                    try check(plan, extra: extra)
                    // Max, sent as that amount, is the same send
                    if amount == nil {
                        let again = try KasiaTransactionBuilder.planMultiSend(sources: sources, amount: plan.amount, recipientScriptPubKey: recipient.script, extraFeeSompi: extra)
                        try check(again, extra: extra)
                        if again.estimate.spentOutpoints != plan.estimate.spentOutpoints { AppLog.log("%@", "MULTISEND Max isn't the send it became") }
                    }
                }
            }
            let refused = (try? KasiaTransactionBuilder.planMultiSend(sources: sources, amount: 1_000 * kas, recipientScriptPubKey: recipient.script)) == nil
                && (try? KasiaTransactionBuilder.planMultiSend(sources: [], amount: kas, recipientScriptPubKey: recipient.script)) == nil
            AppLog.log("%@", "MULTISEND result \(passed) of \(tried), refused \(refused)")
        } catch {
            AppLog.log("%@", "MULTISEND failed: \(error)")
        }
    }

    private static func make(_ seed: UInt8, quantum: Bool) throws -> Address {
        let key = Data(repeating: seed, count: 32)
        let publicKey = Data(try P256K.Schnorr.PrivateKey(dataRepresentation: key).xonly.bytes)
        let p2pk = Data([0x20]) + publicKey + Data([0xac])
        let script = quantum ? Data([0xaa, 0x20]) + Blake2b.hash(p2pk, digestLength: 32) + Data([0x87]) : p2pk
        guard let address = KaspaAddress.address(fromScriptPublicKey: script, hrp: "kaspa"), KaspaAddress.scriptPublicKey(from: address) == script else { throw KasiaError.invalidAddress }
        return Address(address: address, script: script, key: key, redeem: quantum ? p2pk : nil)
    }

    private static func source(_ address: Address, quantum: Bool = false, chatting: Bool = false, _ amounts: [UInt64]) -> MultiSendSource {
        MultiSendSource(address: address.address, isQuantum: quantum, isChatting: chatting, coins: amounts.enumerated().map { index, amount in
            UTXO(address: address.address, outpoint: UTXO.Outpoint(transactionId: address.key.hexString, index: UInt32(index)), amount: amount,
                 scriptPublicKey: address.script, blockDaaScore: 1, isCoinbase: false)
        })
    }
}
#endif
