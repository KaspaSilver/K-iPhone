#if DEBUG
import Foundation
import P256K

/// Covenants' Waiting Period against silverc's own output for contracts/waiting_period*.sil, byte for byte, and
/// transactions K signs written out for Kaspa's script engine to judge (scripts/waiting_period_check, which also tries
/// what someone with the key could). Run it in the simulator:
/// `SIMCTL_CHILD_KACHAT_WAITING_OUT=/private/tmp/waiting.json xcrun simctl launch <device> com.kachat.app`,
/// then look for WAITING in the log. `silverc` in that file's folder ("waiting.silverc.json") is compared too:
/// scripts/waiting_period_check/compile.py writes it.
enum WaitingPeriodSelfTest {
    static func runIfAsked() {
        guard let path = ProcessInfo.processInfo.environment["KACHAT_WAITING_OUT"] else { return }
        do {
            var matches = 0
            let compiled = (try? Data(contentsOf: URL(fileURLWithPath: path.replacingOccurrences(of: ".json", with: ".silverc.json"))))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: [String: String]] } ?? [:]
            let tags = WaitingPeriod.tagsForTest
            for wait in WaitingPeriod.choices {
                // compile.py's values
                let rule = WaitingPeriod(wait: wait, index: 0, owner: Data(repeating: 0x22, count: 32), cancelHash: Data(repeating: 0x55, count: 32), next: Data(repeating: 0x33, count: 35))
                guard let made = compiled["\(wait)"] else { continue }
                // the next rule's script has its version, two zeros, before it
                func plain(_ data: Data) -> String { data.hexString.replacingOccurrences(of: "250000" + String(repeating: "33", count: 35), with: "25" + String(repeating: "33", count: 37)) }
                if made["rule"] == plain(rule.redeem), made["holdHead"] == plain(rule.holdHead), made["holdTail"] == plain(rule.holdTail),
                   made["spend"] == tags.spend.hexString, made["send"] == tags.send.hexString, made["cancel"] == tags.cancel.hexString { matches += 1 }
            }
            let root = CovenantKeys.root(seed: Data(repeating: 0x07, count: 64))
            let began = Date()
            let chain = WaitingPeriod.chain(root: root, wait: 86_400)
            let took = Date().timeIntervalSince(began)
            let isChain = chain.count == WaitingPeriod.chainLength && zip(chain, chain.dropFirst()).allSatisfy { $0.next == $1.lockingScript }
                && Set(chain.map(\.owner) + chain.map(\.cancelHash)).count == 2 * chain.count && chain == WaitingPeriod.chain(root: root, wait: 86_400)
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
                add("cancel for \(name)", try rule.cancel(held, for: to, root: root), [held])
            }
            add("start, all eight coins", try rule.start(amount: nil, to: friend, coins: coins, root: root), coins)
            add("start, several coins", try rule.start(amount: 300 * 100_000_000, to: friend, coins: coins, root: root), coins)
            func refused(_ amount: UInt64, _ coins: [UTXO]) -> Bool { (try? rule.start(amount: amount, to: friend, coins: coins, root: root)) == nil }
            let refusals = refused(1_000_000, coins) && refused(9_990_000_000, [coins[8], coin(20, 10, rule.lockingScript)]) && refused(50_000_000_000, coins)
                && refused(10 * 100_000_000 - 10_000_000, [coins[0]])
            let last = chain[chain.count - 1]
            let lastOnly = (try? last.start(amount: 1_000_000_000, to: friend, coins: [coin(1, 50, last.lockingScript)], root: root)) == nil
                && (try? last.start(amount: nil, to: friend, coins: [coin(1, 50, last.lockingScript)], root: root)) != nil
            add("moved on, eight coins", try rule.move(coins, root: root), coins)
            // what histories and the Explorer make of each
            let named = cases.allSatisfy { item in
                let name = item["name"] as? String ?? ""
                let expected: ExplorerTxKind = name.hasPrefix("start") ? .waitingHeld : name.hasPrefix("send") ? .waitingSent : name.hasPrefix("cancel") ? .waitingCancelled : .waitingAdded
                let scripts = (item["inputs"] as? [[String: Any]] ?? []).compactMap { $0["signatureScript"] as? String }
                return ExplorerAPI.classify(payloadHex: item["payload"] as? String, subnetwork: nil, covenants: [], signatureScripts: scripts, outputs: [], network: .mainnet).0 == expected
            }
            AppLog.log("%@", "WAITING named \(named)")
            let out: [String: Any] = [
                "key": WaitingPeriod.spendKey(root: root, wait: rule.wait, index: rule.index).hexString,
                "cancelKey": WaitingPeriod.cancelKey(root: root, wait: rule.wait, index: rule.index).hexString,
                "rule": rule.redeem.hexString, "next": rule.next.hexString, "spendTag": tags.spend.hexString, "sendTag": tags.send.hexString, "cancelTag": tags.cancel.hexString,
                "holdHead": rule.holdHead.hexString, "holdTail": rule.holdTail.hexString, "wait": rule.waitScore, "cases": cases,
            ]
            try JSONSerialization.data(withJSONObject: out, options: .prettyPrinted).write(to: URL(fileURLWithPath: path))
            AppLog.log("%@", "WAITING scripts \(matches) of \(WaitingPeriod.choices.count) chain \(isChain) in \(String(format: "%.2f", took)) s last \(lastOnly) refusals \(refusals) cases \(cases.count) written \(path)")
        } catch {
            AppLog.log("%@", "WAITING failed \(error)")
        }
    }
}
#endif
