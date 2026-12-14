#if DEBUG
import Foundation
import P256K

/// The Vault (contracts/vault.sil, vault_hold.sil) against silverc's own output, byte for byte, and transactions K signs
/// written out for Kaspa's script engine to judge (scripts/vault_check, which also tries everything a thief could). Run it
/// in the simulator:
/// `SIMCTL_CHILD_KACHAT_WAITING_OUT=/private/tmp/vault.json xcrun simctl launch <device> com.kachat.app`,
/// then look for VAULT in the log. "vault.silverc.json" in that file's folder is compared too: scripts/vault_check/compile.py
/// writes it. Then `cargo run --release -- <silverc> /private/tmp/vault.json` in scripts/vault_check.
enum WaitingPeriodSelfTest {
    static func runIfAsked() {
        guard let path = ProcessInfo.processInfo.environment["KACHAT_WAITING_OUT"] else { return }
        do {
            var matches = 0
            let compiled = (try? Data(contentsOf: URL(fileURLWithPath: path.replacingOccurrences(of: ".json", with: ".silverc.json"))))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: [String: String]] } ?? [:]
            let tags = WaitingPeriod.tagsForTest
            let placeholderSafe = Data([0xaa, 0x20]) + Data(repeating: 0x66, count: 32) + Data([0x87])
            for wait in WaitingPeriod.choices + WaitingPeriod.testWaits {
                // compile.py's values
                let rule = WaitingPeriod(wait: wait, index: 0, owner: Data(repeating: 0x22, count: 32), recoveryHash: Data(repeating: 0x55, count: 32),
                                         safe: placeholderSafe, next: Data(repeating: 0x33, count: 35))
                guard let made = compiled["\(wait)"] else { continue }
                let scripts = made["rule"] == rule.redeem.hexString && made["holdHead"] == rule.holdHead.hexString && made["holdTail"] == rule.holdTail.hexString
                let entries = made["start"] == tags.spend.hexString && made["recover"] == tags.recover.hexString
                    && made["send"] == tags.send.hexString && made["cancel"] == tags.cancel.hexString
                if scripts && entries { matches += 1 }
            }
            let root = CovenantKeys.root(seed: Data(repeating: 0x07, count: 64))
            let recoveryKey = Data(repeating: 0x31, count: 32)
            let safeKey = Data(repeating: 0x41, count: 32)
            guard let recoveryPublic = WaitingPeriod.publicKey(recoveryKey), let safePublic = WaitingPeriod.publicKey(safeKey) else { throw KasiaError.invalidAddress }
            let keys = VaultRecovery.Keys(recovery: recoveryPublic, safe: safePublic)
            let began = Date()
            let chain = WaitingPeriod.chain(root: root, wait: 86_400, recoveryKey: recoveryPublic, safeKey: safePublic)
            let took = Date().timeIntervalSince(began)
            let linked = zip(chain, chain.dropFirst()).allSatisfy { $0.next == $1.lockingScript }
            let distinct = Set(chain.map(\.owner)).count == chain.count
            let isChain = chain.count == WaitingPeriod.chainLength && linked && distinct
                && chain == WaitingPeriod.chain(root: root, wait: 86_400, recoveryKey: recoveryPublic, safeKey: safePublic)
            // another Recovery Phrase makes another vault: none of its addresses are this one's
            let otherVault = WaitingPeriod.chain(root: root, wait: 86_400, recoveryKey: Data(repeating: 0x02, count: 32), safeKey: safePublic, length: 3)
            let separate = Set(otherVault.map(\.lockingScript)).isDisjoint(with: Set(chain.prefix(3).map(\.lockingScript)))
            let rule = chain[3]
            let friend = KaspaAddress(hrp: KachatNamesService.addressPrefix, type: .pubKey, payload: Data(repeating: 0x44, count: 32)).address
            let quantum = KachatNamesService.p2shAddress(script: KachatNames.Codec.p2shScript(Data([0x51])))!
            func coin(_ n: Int, _ kas: UInt64, _ script: Data) -> UTXO {
                UTXO(address: "", outpoint: .init(transactionId: String(repeating: String(format: "%02x", n), count: 32), index: 0),
                     amount: kas * 100_000_000, scriptPublicKey: script, blockDaaScore: 1, isCoinbase: false)
            }
            let coins = (1...9).map { coin($0, UInt64($0) * 10, rule.lockingScript) }
            var cases: [[String: Any]] = []
            func add(_ name: String, _ tx: KaspaRpcTransaction, _ coins: [UTXO]) {
                let byId = Dictionary(coins.map { ($0.outpoint.transactionId, $0) }, uniquingKeysWith: { a, _ in a })
                cases.append([
                    "name": name, "id": KasiaTransactionBuilder.computeTransactionId(tx), "payload": tx.payload.hexString,
                    "outputs": tx.outputs.map { ["value": $0.value, "script": $0.scriptPublicKey.script.hexString] as [String: Any] },
                    "inputs": tx.inputs.map { input -> [String: Any] in
                        let coin = byId[input.previousOutpoint.transactionId]!
                        return ["txId": input.previousOutpoint.transactionId, "index": input.previousOutpoint.index, "sequence": input.sequence, "sigOps": input.sigOpCount,
                                "signatureScript": input.signatureScript.hexString, "amount": coin.amount, "script": coin.scriptPublicKey.hexString]
                    },
                ])
            }
            for (name, to) in [("a friend", friend), ("a script address", quantum)] {
                let started = try rule.start(amount: 25 * 100_000_000, to: to, coins: coins, root: root)
                add("start for \(name)", started, coins)
                let held = UTXO(address: "", outpoint: .init(transactionId: KasiaTransactionBuilder.computeTransactionId(started), index: 0), amount: started.outputs[0].value,
                                scriptPublicKey: started.outputs[0].scriptPublicKey.script, blockDaaScore: 1, isCoinbase: false)
                add("send to \(name)", try rule.send(held, to: to), [held])
                add("cancel for \(name), to the Safe Address", try rule.cancel(held, for: to, recoveryKey: recoveryKey), [held])
            }
            add("start, all eight coins", try rule.start(amount: nil, to: friend, coins: coins, root: root), coins)
            add("start, several coins", try rule.start(amount: 300 * 100_000_000, to: friend, coins: coins, root: root), coins)
            add("sweep, eight coins to the Safe Address", try rule.recover(coins, recoveryKey: recoveryKey), coins)
            add("sweep, one coin", try rule.recover([coins[4]], recoveryKey: recoveryKey), [coins[4]])
            add("moved on, eight coins", try rule.move(coins, root: root), coins)
            // what K itself refuses: amounts it can't send, and any key but the Recovery Phrase's to cancel or sweep
            func refused(_ amount: UInt64, _ coins: [UTXO]) -> Bool { (try? rule.start(amount: amount, to: friend, coins: coins, root: root)) == nil }
            let ownerKey = WaitingPeriod.spendKey(root: root, wait: rule.wait, index: rule.index)
            let probe = coin(30, 10, rule.lockingScript)
            let refusals = refused(1_000_000, coins) && refused(9_990_000_000, [coins[8], coin(20, 10, rule.lockingScript)]) && refused(50_000_000_000, coins)
                && refused(10 * 100_000_000 - 10_000_000, [coins[0]])
                && (try? rule.recover([probe], recoveryKey: ownerKey)) == nil
                && (try? rule.recover([probe], recoveryKey: Data(repeating: 0x32, count: 32))) == nil
                && (try? rule.cancel(probe, for: friend, recoveryKey: ownerKey)) == nil
            // the cancel and the sweep pay the Safe Address, a quantum-resistant script address of the phrase's second key,
            // and no script holds the recovery key or the safe key themselves (only hashes until they're used)
            let safeScript = WaitingPeriod.safeScript(safeKey: safePublic)
            let toSafe = (try? rule.recover(coins, recoveryKey: recoveryKey))?.outputs.map(\.scriptPublicKey.script) == [safeScript]
                && rule.safeAddress == VaultRecovery.safeAddress(safeKey: safePublic)
                && safeScript.count == 35 && safeScript.first == 0xaa
                && rule.redeem.range(of: recoveryPublic) == nil && rule.redeem.range(of: safePublic) == nil
                && rule.hold(for: Data([0x51])).redeem.range(of: safePublic) == nil
            let last = chain[chain.count - 1]
            let lastOnly = (try? last.start(amount: 1_000_000_000, to: friend, coins: [coin(1, 50, last.lockingScript)], root: root)) == nil
                && (try? last.start(amount: nil, to: friend, coins: [coin(1, 50, last.lockingScript)], root: root)) != nil
            // what histories and the Explorer make of each
            let named = cases.allSatisfy { item in
                let name = item["name"] as? String ?? ""
                let expected: ExplorerTxKind = name.hasPrefix("start") ? .waitingHeld : name.hasPrefix("send") ? .waitingSent
                    : (name.hasPrefix("cancel") || name.hasPrefix("sweep")) ? .waitingCancelled : .waitingAdded
                let scripts = (item["inputs"] as? [[String: Any]] ?? []).compactMap { $0["signatureScript"] as? String }
                return ExplorerAPI.classify(payloadHex: item["payload"] as? String, subnetwork: nil, covenants: [], signatureScripts: scripts, outputs: [], network: .mainnet).0 == expected
            }
            // the record of the recovery key opens with the words it was sealed with, and no other
            let record = try VaultRecovery.recordPayload(keys: keys, root: root)
            // and with the waits picked on the wheel (the button waits aren't listed)
            let listing = try VaultRecovery.recordPayload(keys: keys, waits: [86_400, 9_000, 864_000], root: root)
            let opened = VaultRecovery.openFullRecord(payloadHex: listing.hexString, root: root)
            let recordOpens = VaultRecovery.openRecord(payloadHex: record.hexString, root: root) == keys
                && VaultRecovery.openRecord(payloadHex: record.hexString, root: CovenantKeys.root(seed: Data(repeating: 0x08, count: 64))) == nil
                && opened?.keys == keys && opened?.waits == [9_000, 864_000]
            let out: [String: Any] = ["cases": cases]
            try JSONSerialization.data(withJSONObject: out, options: .prettyPrinted).write(to: URL(fileURLWithPath: path))
            AppLog.log("%@", "VAULT scripts \(matches) of \(WaitingPeriod.choices.count + WaitingPeriod.testWaits.count) chain \(isChain) separate \(separate) in \(String(format: "%.2f", took)) s "
                + "last \(lastOnly) refusals \(refusals) toSafe \(toSafe) named \(named) record \(recordOpens) cases \(cases.count) written \(path)")
        } catch {
            AppLog.log("%@", "VAULT failed \(error)")
        }
    }
}
#endif
