#if DEBUG
import CryptoKit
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
            // compile.py's Trusted Address: a key's address, 0x77...
            let placeholderTrusted = Data([0x20]) + Data(repeating: 0x77, count: 32) + Data([0xac])
            let placeholderSecret = Data(repeating: 0x44, count: 32)
            for wait in WaitingPeriod.choices + WaitingPeriod.testWaits {
                // compile.py's values
                let rule = WaitingPeriod(vault: VaultID(generation: 0, slot: 0, nonce: 0, wait: wait), index: 0, owner: Data(repeating: 0x22, count: 32), recoveryHash: Data(repeating: 0x55, count: 32),
                                         safe: placeholderSafe, next: Data(repeating: 0x33, count: 35), ahead: Data(repeating: 0x33, count: 32), trusted: placeholderTrusted, trustedSecret: placeholderSecret)
                guard let made = compiled["\(wait)"] else { continue }
                let scripts = made["rule"] == rule.redeem.hexString && made["hold"] == rule.holdRedeem.hexString
                let entries = ["start", "recover", "send", "hurry", "cancel", "escape", "back"].allSatisfy { made[$0] != nil && made[$0] == tags[$0]?.hexString }
                if scripts && entries { matches += 1 }
            }
            // the Safe Address's contract, with compile.py's keys
            let safeMatches = compiled["safe"].map {
                $0["script"] == WaitingPeriod.safeRedeem(safeKey: Data(repeating: 0x99, count: 32), escapeKey: Data(repeating: 0x88, count: 32),
                                                         trustedHash: WaitingPeriod.trustedHash(placeholderTrusted, secret: placeholderSecret)).hexString
                    && $0["spend"] == tags["safeSpend"]?.hexString && $0["escape"] == tags["escape"]?.hexString
            } ?? false
            let root = CovenantKeys.root(seed: Data(repeating: 0x07, count: 64))
            let recoveryKey = Data(repeating: 0x31, count: 32)
            let safeKey = Data(repeating: 0x41, count: 32)
            guard let recoveryPublic = WaitingPeriod.publicKey(recoveryKey), let safePublic = WaitingPeriod.publicKey(safeKey) else { throw KasiaError.invalidAddress }
            // the Trusted Address: a KasSigner's, say (0x55... as a key)
            let trusted = Data([0x20]) + Data(repeating: 0x55, count: 32) + Data([0xac])
            let keys = VaultRecovery.Keys(recovery: recoveryPublic, safe: safePublic, trusted: trusted)
            let vault = VaultID(generation: 2, slot: 5, nonce: 77, wait: 86_400)
            let began = Date()
            let chain = WaitingPeriod.chain(root: root, vault: vault, recoveryKey: recoveryPublic, safeKey: safePublic, trusted: trusted)
            let took = Date().timeIntervalSince(began)
            let linked = zip(chain, chain.dropFirst()).allSatisfy { $0.next == $1.lockingScript }
            let distinct = Set(chain.map { $0.owner }).count == chain.count
            let isChain = chain.count == WaitingPeriod.chainLength && linked && distinct
                && chain == WaitingPeriod.chain(root: root, vault: vault, recoveryKey: recoveryPublic, safeKey: safePublic, trusted: trusted)
            // another Recovery Phrase, or another Trusted Address, makes another vault: none of its addresses are this one's
            let otherVault = WaitingPeriod.chain(root: root, vault: vault, recoveryKey: Data(repeating: 0x02, count: 32), safeKey: safePublic, trusted: trusted, length: 3)
            let otherTrusted = WaitingPeriod.chain(root: root, vault: vault, recoveryKey: recoveryPublic, safeKey: safePublic,
                                                   trusted: Data([0x20]) + Data(repeating: 0x56, count: 32) + Data([0xac]), length: 3)
            let mine = Set(chain.prefix(3).map { $0.lockingScript })
            // and so does every part of a vault's number, the same wait or not: no key of one is ever another's
            let owners = Set(chain.prefix(3).map { $0.owner })
            let others = [VaultID(generation: 1, slot: 5, nonce: 77, wait: 86_400), VaultID(generation: 2, slot: 6, nonce: 77, wait: 86_400),
                          VaultID(generation: 2, slot: 5, nonce: 78, wait: 86_400), VaultID(generation: 2, slot: 5, nonce: 77, wait: 86_460)]
            let ownKeys = others.allSatisfy { other in
                let made = WaitingPeriod.chain(root: root, vault: other, recoveryKey: recoveryPublic, safeKey: safePublic, trusted: trusted, length: 3)
                return made.count == 3 && Set(made.map { $0.owner }).isDisjoint(with: owners)
            }
            let separate = ownKeys && Set(otherVault.map { $0.lockingScript }).isDisjoint(with: mine)
                && Set(otherTrusted.map { $0.lockingScript }).isDisjoint(with: mine)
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
            var proves = true
            for (name, to) in [("a friend", friend), ("a script address", quantum)] {
                let started = try rule.start(amount: 25 * 100_000_000, to: to, coins: coins, root: root)
                add("start for \(name)", started, coins)
                let held = UTXO(address: "", outpoint: .init(transactionId: KasiaTransactionBuilder.computeTransactionId(started), index: 0), amount: started.outputs[0].value,
                                scriptPublicKey: started.outputs[0].scriptPublicKey.script, blockDaaScore: 1, isCoinbase: false)
                let proof = WaitingPeriod.proof(of: started)!
                // the hold is the same whoever it's for, and who it's for is read back from the transaction
                proves = proves && held.scriptPublicKey == rule.holdScript && WaitingPeriod.recipient(payload: started.payload) == to.lowercased()
                    && rule.holdRedeem.range(of: KaspaAddress.scriptPublicKey(from: to)!) == nil
                add("send to \(name)", try rule.send(held, to: to, proof: proof), [held])
                add("hurry to \(name), at once, by the Recovery Phrase", try rule.hurry(held, to: to, proof: proof, recoveryKey: recoveryKey), [held])
                add("cancel for \(name), to the Safe Address", try rule.cancel(held, recoveryKey: recoveryKey), [held])
                add("back into the vault's next address, for \(name)", try rule.back(held, to: chain[4], chain: chain, root: root), [held])
                add("back straight to where the vault is now, for \(name)", try rule.back(held, to: chain[640], chain: chain, root: root), [held])
                add("escape for \(name), to the Trusted Address", try rule.escapeHold(held, root: root), [held])
            }
            add("start, all eight coins", try rule.start(amount: Optional<UInt64>.none, to: friend, coins: coins, root: root), coins)
            add("start, several coins", try rule.start(amount: 300 * 100_000_000, to: friend, coins: coins, root: root), coins)
            add("sweep, eight coins to the Safe Address", try rule.recover(coins, recoveryKey: recoveryKey), coins)
            add("sweep, one coin", try rule.recover([coins[4]], recoveryKey: recoveryKey), [coins[4]])
            add("moved on, eight coins", try rule.move(coins, root: root), coins)
            add("escape, eight coins to the Trusted Address", try rule.escape(coins, root: root), coins)
            add("escape, one coin", try rule.escape([coins[2]], root: root), [coins[2]])
            // in a rush, up to the most the contracts let a spend pay (audit 2026-12-16 VA-8)
            let held = coin(50, 30, rule.holdScript)
            let dear = [try rule.cancel(held, recoveryKey: recoveryKey, feeRate: 1_000_000), try rule.recover(coins, recoveryKey: recoveryKey, feeRate: 1_000_000)]
            add("cancel, at the most it can pay", dear[0], [held])
            add("sweep, at the most it can pay", dear[1], coins)
            // an escape's depends on what moves: a hundredth, 0.1 KAS at least and 1 KAS at most (owner, 2026-12-31)
            let few = [coin(51, 5, rule.lockingScript)]
            let escapePlace = WaitingPeriod.Place(vault: vault, index: rule.index)
            let safeHeld = [coin(52, 40, WaitingPeriod.safeScript(safePublic, at: escapePlace, trusted: trusted, root: root)!)]
            let escapes = [try rule.escape(coins, root: root, feeRate: 1_000_000), try rule.escape(few, root: root, feeRate: 1_000_000), try rule.escapeHold(held, root: root, feeRate: 1_000_000),
                           try WaitingPeriod.escapeSafe(safeHeld, at: escapePlace, safeKey: safePublic, trusted: trusted, root: root, feeRate: 1_000_000)]
            add("escape, at the most it can pay", escapes[0], coins)
            add("escape, a small vault at the most it can pay", escapes[1], few)
            add("escape, on hold, at the most it can pay", escapes[2], [held])
            add("safe escape, at the most it can pay", escapes[3], safeHeld)
            // ordinary spends on a busy network, up to what the contracts let those pay (audit 2026-12-17 V5)
            let busyStart = try rule.start(amount: 25 * 100_000_000, to: friend, coins: coins, root: root, feeRate: 1_000_000)
            add("start, at the most it can pay", busyStart, coins)
            let busyHeld = UTXO(address: "", outpoint: .init(transactionId: KasiaTransactionBuilder.computeTransactionId(busyStart), index: 0), amount: busyStart.outputs[0].value,
                                scriptPublicKey: busyStart.outputs[0].scriptPublicKey.script, blockDaaScore: 1, isCoinbase: false)
            let busySend = try rule.send(busyHeld, to: friend, proof: WaitingPeriod.proof(of: busyStart)!, feeRate: 1_000_000)
            add("send, at the most it can pay", busySend, [busyHeld])
            let busyMove = try rule.move(coins, root: root, feeRate: 1_000_000)
            add("moved on, at the most it can pay", busyMove, coins)
            add("start, on a busy network", try rule.start(amount: 25 * 100_000_000, to: friend, coins: coins, root: root, feeRate: 208), coins)
            // the least that can be left behind, whatever the fee
            let tight = coin(60, 1, rule.lockingScript)
            add("start, leaving the least there can be", try rule.start(amount: 70_000_000, to: friend, coins: [tight], root: root, feeRate: 1_000_000), [tight])
            func paid(_ tx: KaspaRpcTransaction, _ coins: [UTXO]) -> UInt64 { WaitingPeriodManager.fee(of: tx, coins: coins) }
            let busy = paid(busyStart, coins) == WaitingPeriod.maxFeeSompi && paid(busySend, [busyHeld]) == WaitingPeriod.maxFeeSompi && paid(busyMove, coins) == WaitingPeriod.maxFeeSompi
                && (try? rule.start(amount: 75_000_000, to: friend, coins: [tight], root: root, feeRate: 1_000_000)) == nil
            let escapeFees = paid(escapes[0], coins) == 100_000_000 && paid(escapes[1], few) == 10_000_000 && paid(escapes[2], [held]) == 30_000_000
                && paid(escapes[3], safeHeld) == 40_000_000
            let fees = busy && escapeFees && dear[0].outputs[0].value == held.amount - WaitingPeriod.maxExitFeeSompi
                && (try? rule.back(held, to: chain[9], chain: chain, root: root, feeRate: 1_000_000))?.outputs[0].value == held.amount - WaitingPeriod.maxFeeSompi
                && WaitingPeriod.priced(2_000_000, feeRate: 200, moving: 10_000_000_000) == 4_000_000
                && WaitingPeriod.priced(2_000_000, feeRate: 50, moving: 10_000_000_000) == 2_000_000
                && WaitingPeriod.priced(200_000, feeRate: 100_000, moving: 20_000_000) == 2_000_000
                && WaitingPeriod.priced(200_000, feeRate: .nan, moving: 20_000_000) == 200_000
            // a speck anyone can send beside the rest: no transaction can move it alone, and it never stops the others (VA-1)
            let speck = UTXO(address: "", outpoint: .init(transactionId: String(repeating: "ee", count: 32), index: 0), amount: 1_200_000,
                             scriptPublicKey: rule.lockingScript, blockDaaScore: 1, isCoinbase: false)
            let beside = WaitingPeriodManager.split([coins[0], speck])
            let specks = (try? rule.recover([speck], recoveryKey: recoveryKey)) == nil && WaitingPeriodManager.split([speck]).isEmpty
                && WaitingPeriodManager.split(Array(coins.prefix(8)) + [speck]).map(\.count) == [8]
                && beside.map(\.count) == [2] && beside.allSatisfy { (try? rule.recover($0, recoveryKey: recoveryKey)) != nil && (try? rule.escape($0, root: root)) != nil }
            add("sweep, a speck beside a coin", try rule.recover(beside[0], recoveryKey: recoveryKey), beside[0])
            // a vault's keys have names of their own on mainnet, gifts' and invites' don't change (MON-1)
            let names = CovenantKeys.name("vault:x", mainnet: true) == "mainnet:vault:x" && CovenantKeys.name("inherit:x", mainnet: true) == "mainnet:inherit:x"
                && CovenantKeys.name("vault:x", mainnet: false) == "testnet4:vault:x" && CovenantKeys.name("inherit:x", mainnet: false) == "testnet2:inherit:x"
                && ["gift:1", "gift-testnet:1", "invite:keeper", "invite:link:a", "kachat-covenants-v1"].allSatisfy { CovenantKeys.name($0, mainnet: true) == $0 }
            // the Safe Address: the Recovery Phrase's key anywhere, the account's escape key to the Trusted Address only
            let safeLocking = rule.safe
            let safeCoins = (40...42).map { coin($0, 10, safeLocking) }
            let place = WaitingPeriod.Place(vault: vault, index: rule.index)
            add("safe, moved by the Recovery Phrase", try WaitingPeriod.spendSafe(safeCoins, at: place, to: KaspaAddress.scriptPublicKey(from: friend)!, safePrivateKey: safeKey,
                                                                                    trusted: trusted, root: root), safeCoins)
            add("safe escape, to the Trusted Address", try WaitingPeriod.escapeSafe(safeCoins, at: place, safeKey: safePublic, trusted: trusted, root: root), safeCoins)
            // every rule's Safe Address is its own, and the phrase's key opens each: public and private halves meet at every one
            let safes = Set(chain.map(\.safe))
            let nextWait = WaitingPeriod.chain(root: root, vault: others[3], recoveryKey: recoveryPublic, safeKey: safePublic, trusted: trusted, length: 3)
            let otherPhrase = WaitingPeriod.chain(root: root, vault: vault, recoveryKey: recoveryPublic, safeKey: WaitingPeriod.publicKey(Data(repeating: 0x42, count: 32))!,
                                                  trusted: trusted, length: 3)
            let halves = (0..<200).allSatisfy { index in
                let at = WaitingPeriod.Place(vault: vault, index: index)
                return [(WaitingPeriod.PhraseKey.safe, safeKey, safePublic), (.recovery, recoveryKey, recoveryPublic)].allSatisfy { what, key, shown in
                    WaitingPeriod.placePrivateKey(key, what, at: at).flatMap(WaitingPeriod.publicKey) == WaitingPeriod.placePublicKey(shown, what, at: at)
                        && WaitingPeriod.placePublicKey(shown, what, at: at) != shown
                } && chain[index].safe == WaitingPeriod.safeScript(safePublic, at: at, trusted: trusted, root: root)
            }
            let cycles = safes.count == chain.count && Set(chain.map(\.recoveryHash)).count == chain.count && Set(chain.map(\.holdScript)).count == chain.count
                && safes.isDisjoint(with: Set(otherTrusted.map(\.safe) + nextWait.map(\.safe) + otherPhrase.map(\.safe)))
                && halves && chain[7].redeem.range(of: safePublic) == nil && chain[7].holdRedeem.range(of: recoveryPublic) == nil
            // what K itself refuses: amounts it can't send, and any key but the Recovery Phrase's to cancel or sweep
            func refused(_ amount: UInt64, _ coins: [UTXO]) -> Bool { (try? rule.start(amount: amount, to: friend, coins: coins, root: root)) == nil }
            let ownerKey = WaitingPeriod.spendKey(root: root, vault: rule.vault, index: rule.index)
            let probe = coin(30, 10, rule.lockingScript)
            let refusals = refused(1_000_000, coins) && refused(9_990_000_000, [coins[8], coin(20, 10, rule.lockingScript)]) && refused(50_000_000_000, coins)
                && refused(10 * 100_000_000 - 10_000_000, [coins[0]])
                && (try? rule.recover([probe], recoveryKey: ownerKey)) == nil
                && (try? rule.recover([probe], recoveryKey: Data(repeating: 0x32, count: 32))) == nil
                && (try? rule.cancel(probe, recoveryKey: ownerKey)) == nil
                && (try? rule.hurry(probe, to: friend, proof: Data([1]), recoveryKey: ownerKey)) == nil
                && (try? chain[chain.count - 1].back(probe, to: chain[chain.count - 1], chain: chain, root: root)) == nil
                // never back to a rule the vault already left, nor to itself, nor into another vault (2026-12-21)
                && (try? rule.back(probe, to: chain[2], chain: chain, root: root)) == nil
                && (try? rule.back(probe, to: rule, chain: chain, root: root)) == nil
                && (try? rule.back(probe, to: otherVault[2], chain: chain, root: root)) == nil
                // every rule's tree holds exactly the rules after it
                && [0, 3, 500, 998, 999].allSatisfy { chain[$0].ahead == WaitingPeriod.Ahead.of(chain, after: $0).root }
                && chain[999].ahead == WaitingPeriod.Ahead().root
            // the cancel and the sweep pay the Safe Address, a quantum-resistant script address of the phrase's second key,
            // and no script holds the recovery key or the safe key themselves (only hashes until they're used)
            let safeScript = WaitingPeriod.safeScript(safePublic, at: place, trusted: trusted, root: root)!
            let toSafe = (try? rule.recover(coins, recoveryKey: recoveryKey))?.outputs.map { $0.scriptPublicKey.script } == [safeScript]
                && safeScript.count == 35 && safeScript.first == 0xaa
                && rule.redeem.range(of: recoveryPublic) == nil && rule.redeem.range(of: safePublic) == nil
                && rule.holdRedeem.range(of: safePublic) == nil
                // every escape pays the Trusted Address alone
                && (try? rule.escape(coins, root: root))?.outputs.map { $0.scriptPublicKey.script } == [trusted]
                && (try? WaitingPeriod.escapeSafe(safeCoins, at: place, safeKey: safePublic, trusted: trusted, root: root))?.outputs.map { $0.scriptPublicKey.script } == [trusted]
            let last = chain[chain.count - 1]
            let lastOnly = (try? last.start(amount: 1_000_000_000, to: friend, coins: [coin(1, 50, last.lockingScript)], root: root)) == nil
                && (try? last.start(amount: Optional<UInt64>.none, to: friend, coins: [coin(1, 50, last.lockingScript)], root: root)).map { most in
                    // the amount Max fills in, typed: everything too, the same transaction
                    (try? last.start(amount: most.outputs[0].value, to: friend, coins: [coin(1, 50, last.lockingScript)], root: root))?.outputs.map(\.value) == most.outputs.map(\.value)
                        && most.outputs.count == 1
                } == true
            // what histories and the Explorer make of each
            let named = cases.allSatisfy { item in
                let name = item["name"] as? String ?? ""
                // a move out of the Safe Address by the Recovery Phrase is a payment like any other
                let expected: ExplorerTxKind = name.hasPrefix("start") ? .waitingHeld : name.hasPrefix("send") || name.hasPrefix("hurry") ? .waitingSent
                    : name.hasPrefix("back") ? .waitingBack
                    : (name.hasPrefix("cancel") || name.hasPrefix("sweep")) ? .waitingCancelled
                    : (name.hasPrefix("escape") || name.hasPrefix("safe escape")) ? .waitingEscaped
                    : name.hasPrefix("safe,") ? .payment : .waitingAdded
                let scripts = (item["inputs"] as? [[String: Any]] ?? []).compactMap { $0["signatureScript"] as? String }
                return ExplorerAPI.classify(payloadHex: item["payload"] as? String, subnetwork: nil, covenants: [], signatureScripts: scripts, outputs: [], network: .mainnet).0 == expected
            }
            // marker coins (owner, 2026-12-15): every vault reads back from its scrambled amount, in every slot and setup, open or
            // closed; 64 distinct quantum-resistant addresses a setup, none shared with the next setup; nothing else reads as one
            func markerAddresses(_ generation: Int) -> [String] {
                (0..<VaultMarker.slots).flatMap { slot in [false, true].compactMap { VaultMarker.address(root: root, generation: generation, slot: slot, closed: $0) } }
            }
            let markerPlaces = markerAddresses(0)
            let nextMarkers = markerAddresses(1)
            let markerWaits = WaitingPeriod.choices + WaitingPeriod.testWaits + [660, 2_591_940]
            let markers = markerWaits.allSatisfy { wait in
                [(0, 0, 0), (0, 31, 127), (1, 0, 64), (31, 12, 1)].allSatisfy { generation, slot, nonce in
                    let id = VaultID(generation: generation, slot: slot, nonce: nonce, wait: wait)
                    let parts = id.generation == generation && id.slot == slot && id.nonce == nonce && id.wait == wait && id.isValid
                    return parts && [false, true].allSatisfy { closed in
                        let amount = VaultMarker.amount(id, root: root, closed: closed)
                        return VaultMarker.vault(amount: amount, root: root, generation: generation, slot: slot, closed: closed) == id
                            && VaultMarker.vault(amount: amount, root: root, generation: (generation + 1) % 32, slot: slot, closed: closed) != id
                    }
                }
            }
                && Set(markerPlaces).count == VaultMarker.slots * 2 && Set(markerPlaces).isDisjoint(with: Set(nextMarkers))
                && markerPlaces.allSatisfy { KaspaAddress.scriptPublicKey(from: $0)?.first == 0xaa }
                && VaultMarker.vault(amount: 100_000_000, root: root, generation: 0, slot: 0, closed: false) == nil
                && VaultMarker.vault(amount: 1_000, root: root, generation: 0, slot: 0, closed: true) == nil
            // data coins: the keys and the Trusted Address back from the 35 amounts, for each kind of address; other words, or
            // another setup, read nothing; one coin a sompi off is refused; each setup has its own addresses and stream
            let otherRoot = CovenantKeys.root(seed: Data(repeating: 0x08, count: 64))
            let trustedKinds = [trusted, KachatNames.Codec.p2shScript(Data([0x51])),
                                Data([0x21, 0x02]) + Data(repeating: 0x33, count: 32) + Data([0xab])]
            let dataAddresses = (0..<VaultData.coins).compactMap { VaultData.address(root: root, generation: 0, coin: $0) }
            let nextData = (0..<VaultData.coins).compactMap { VaultData.address(root: root, generation: 1, coin: $0) }
            let dataCoins = trustedKinds.allSatisfy { kind in
                var made = keys
                made.trusted = kind
                guard let amounts = VaultData.encode(made, root: root, generation: 0),
                      let next = VaultData.encode(made, root: root, generation: 1) else { return false }
                var nudged = amounts
                nudged[17] += 1
                return amounts.count == VaultData.coins && amounts.allSatisfy { $0 >= VaultData.base && $0 < VaultData.base + (1 << 24) }
                    && VaultData.decode(amounts, root: root, generation: 0) == made && VaultData.decode(next, root: root, generation: 1) == made
                    && VaultData.decode(amounts, root: otherRoot, generation: 0) == nil
                    && VaultData.decode(nudged, root: root, generation: 0) == nil && VaultData.decode(Array(amounts.dropLast()), root: root, generation: 0) == nil
                    && zip(amounts, next).filter { $0 == $1 }.count < 3
            } && Set(dataAddresses).count == VaultData.coins && Set(dataAddresses).isDisjoint(with: Set(markerPlaces))
                && Set(dataAddresses).isDisjoint(with: Set(nextData))
            // a stranger's coins at a data address, older than K's own, never hide what they say; one K never wrote says nothing; a
            // later version is told from one that can't be read (audit 2026-12-16 V1, VA-6)
            let own = VaultData.encode(keys, root: root, generation: 0) ?? []
            var crowded = own.map { [$0] }
            for index in [0, 9, 34] where crowded.indices.contains(index) { crowded[index] = [VaultData.base + 5, VaultData.base + 77, own[index]] }
            var lost = crowded
            lost[9] = [VaultData.base + 5]
            func plain(_ version: UInt8) -> Data {
                var bytes = Data([version]) + keys.recovery + keys.safe + Data([UInt8(keys.trusted.count)]) + keys.trusted + Data(repeating: 0, count: 35 - keys.trusted.count)
                bytes += Data(SHA256.hash(data: bytes)).prefix(4)
                return bytes
            }
            let change = zip([UInt8](plain(VaultData.version)), [UInt8](plain(VaultData.version + 1))).map { $0 ^ $1 }
            let later = own.indices.map { index -> [UInt64] in
                let high = UInt64(change[3 * index]) << 16
                let middle = UInt64(change[3 * index + 1]) << 8
                return [VaultData.base + ((own[index] - VaultData.base) ^ (high | middle | UInt64(change[3 * index + 2])))]
            }
            let readings = VaultData.read(own.map { [$0] }, root: root, generation: 0) == .keys(keys)
                && VaultData.read(crowded, root: root, generation: 0) == .keys(keys)
                && VaultData.read(lost, root: root, generation: 0) == .unreadable
                && VaultData.read(Array(crowded.dropLast()) + [[]], root: root, generation: 0) == .incomplete
                && VaultData.read(later, root: root, generation: 0) == .newer
            let out: [String: Any] = ["cases": cases]
            try JSONSerialization.data(withJSONObject: out, options: .prettyPrinted).write(to: URL(fileURLWithPath: path))
            AppLog.log("%@", "VAULT scripts \(matches) of \(WaitingPeriod.choices.count + WaitingPeriod.testWaits.count) safe \(safeMatches) chain \(isChain) separate \(separate) in \(String(format: "%.2f", took)) s "
                + "last \(lastOnly) refusals \(refusals) toSafe \(toSafe) cycles \(cycles) proves \(proves) named \(named) markers \(markers) data \(dataCoins) fees \(fees) specks \(specks) names \(names) readings \(readings) cases \(cases.count) written \(path)")
        } catch {
            AppLog.log("%@", "VAULT failed \(error)")
        }
    }
}
#endif
