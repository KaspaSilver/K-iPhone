#if DEBUG
import Foundation
import P256K

/// K's invite transactions, all of them, written out for the network's own rules to judge (scripts/invite_check). Run it
/// in the simulator: `SIMCTL_CHILD_KACHAT_INVITE_OUT=/private/tmp/invite.json xcrun simctl launch <device> com.kachat.app`,
/// then look for INVITE in the log.
enum InviteSelfTest {
    static func runIfAsked() {
        guard let path = ProcessInfo.processInfo.environment["KACHAT_INVITE_OUT"] else { return }
        do {
            var out: [[String: Any]] = []
            for network in ["mainnet", "testnet-10"] {
                let c = network == "mainnet" ? InviteContracts.mainnet : InviteContracts.testnet
                let daa = c.clockDaa + 200_000_000
                let now = c.clockMs + 20_000_000_000
                let keys = (1...4).map { Data(repeating: UInt8($0), count: 32) }
                let publicKeys = try keys.map { Data(try P256K.Schnorr.PrivateKey(dataRepresentation: $0).xonly.bytes) }
                let (ownerKey, owner, keeper, linkKey) = (keys[0], publicKeys[0], publicKeys[1], keys[2])
                let friend = KaspaAddress(hrp: KachatNamesService.addressPrefix, type: .pubKey, payload: publicKeys[3]).address

                // the invites out of the pot
                guard let url = Bundle.main.url(forResource: KachatNames.Manifest.bundleResource(network: network), withExtension: "json") else { throw KasiaError.networkError("no manifest") }
                let manifest = try KachatNames.Manifest.decode(try Data(contentsOf: url))
                let builder = try KachatNames.Builder(manifest: manifest)
                let nameKey = KachatNames.blake3(Data("alice".utf8))
                let fields = KachatNames.NameFields(key: nameKey, paddedName: KachatNames.Codec.padded("alice"), owner: owner, price: 0, periodStart: now, expiresAt: now + 4_000_000_000_000)
                for (count, potSompi) in [(1, 60_000_000 as UInt64), (3, 10_000_000_000), (5, 10_000_000_000)] {
                    let age = UInt64(count) * c.week + 50
                    let name = KachatNames.Utxo(outpoint: .init(txid: Data(repeating: 0xa1, count: 32), index: 0),
                                                entry: .init(amount: manifest.params.bond, script: manifest.name.script(fields.encoded), blockDaaScore: daa - age, covenantId: manifest.registryCovenantId))
                    let pot = KachatNames.Utxo(outpoint: .init(txid: Data(repeating: 0xa2, count: 32), index: 1), entry: .init(amount: potSompi, script: c.potScript, blockDaaScore: 1_000))
                    let env = KachatNames.Env(me: owner, blockDaa: daa, blockTimeMs: UInt64(now), wallMs: now, feerate: count == 5 ? 5_000 : 100, budgets: .recommended(forRegistryVersion: manifest.registryVersion))
                    let plan = try builder.invite(env: env, name: .init(fields: fields, value: manifest.params.bond, utxo: name), pot: pot, count: count, keeper: keeper, contracts: c)
                    let tx = try KachatNamesService.sign(plan, privateKey: ownerKey, me: owner)
                    let isNamed = CovenantReader.kind(signatureScripts: tx.inputs.map(\.signatureScript.hexString), outputs: [], payloadHex: "") == .inviteMade
                    if !isNamed { AppLog.log("%@", "INVITE \(network) \(count) out of the pot NOT named") }
                    out.append(["name": "\(network): \(count) out of the pot", "network": network, "daa": daa, "time": now, "version": 1, "lockTime": tx.lockTime, "id": tx.idHex, "mass": tx.storageMass, "payload": tx.payload.hexString,
                                "inputs": zip(tx.inputs, plan.entries).map { i, e -> [String: Any] in
                                    ["txId": i.outpoint.txid.hexString, "index": i.outpoint.index, "sequence": i.sequence, "budget": i.computeBudget, "signatureScript": i.signatureScript.hexString,
                                     "amount": e.amount, "script": e.script.hexString, "coinDaa": e.blockDaaScore, "covenant": e.covenantId?.hexString ?? ""] },
                                "outputs": tx.outputs.map { o -> [String: Any] in
                                    ["value": o.value, "script": o.script.hexString, "covenant": o.covenant?.covenantId.hexString ?? "", "by": o.covenant?.authorizingInput ?? 0] }])
                }
                // the rest, all of them small and version 0
                func coin(_ script: Data, _ amount: UInt64, age: UInt64, _ index: UInt32 = 0) -> UTXO {
                    UTXO(address: "", outpoint: .init(transactionId: String(repeating: "b7", count: 32), index: index), amount: amount, scriptPublicKey: script, blockDaaScore: daa - age, isCoinbase: false)
                }
                let book = c.bookScript(keeper: keeper), link = c.linkScript(key: publicKeys[2])
                let five = coin(book, 5 * InviteContracts.amount, age: 5), one = coin(book, InviteContracts.amount, age: 5), behind = coin(link, InviteContracts.linkAmount, age: 5)
                let oldLink = coin(link, InviteContracts.linkAmount, age: c.linkBack + 1), oldBook = coin(book, 3 * InviteContracts.amount, age: c.bookBack + 1)
                let small = (0..<8).map { coin(c.potScript, 20_000_000 + UInt64($0), age: 100, UInt32($0)) }
                let cases: [(String, [UTXO], KaspaRpcTransaction)] = [
                    ("a link, five saved", [five], try c.make(coin: five, link: publicKeys[2], keeperKey: keys[1])),
                    ("a link, the last one", [one], try c.make(coin: one, link: publicKeys[2], keeperKey: keys[1])),
                    ("opened", [behind], try c.open(coins: [behind], linkKey: linkKey, to: friend)),
                    ("a link goes back", [oldLink], try c.linkGoesBack(coin: oldLink, key: publicKeys[2])),
                    ("saved ones go back", [oldBook], try c.bookGoesBack(coin: oldBook, keeper: keeper)),
                    ("two pot coins", Array(small.prefix(2)), try c.merge(coins: Array(small.prefix(2)))),
                    ("eight pot coins", small, try c.merge(coins: small)),
                ]
                for (what, coins, tx) in cases {
                    out.append(["name": "\(network): \(what)", "network": network, "daa": daa, "time": now, "version": 0, "lockTime": tx.lockTime, "id": KasiaTransactionBuilder.computeTransactionId(tx), "mass": 0, "payload": "",
                                "inputs": zip(tx.inputs, coins).map { i, e -> [String: Any] in
                                    ["txId": i.previousOutpoint.transactionId, "index": i.previousOutpoint.index, "sequence": i.sequence, "sigOps": i.sigOpCount, "signatureScript": i.signatureScript.hexString,
                                     "amount": e.amount, "script": e.scriptPublicKey.hexString, "coinDaa": e.blockDaaScore, "covenant": ""] },
                                "outputs": tx.outputs.map { o -> [String: Any] in ["value": o.value, "script": o.scriptPublicKey.script.hexString, "covenant": "", "by": 0] }])
                }
                // what histories and the Explorer make of each
                let pot = KachatNamesService.p2shAddress(script: c.potScript) ?? ""
                func kind(_ tx: KaspaRpcTransaction, to address: String) -> ExplorerTxKind? {
                    CovenantReader.kind(signatureScripts: tx.inputs.map(\.signatureScript.hexString), outputs: [address], payloadHex: "")
                }
                let named = kind(cases[0].2, to: "") == .inviteMade && kind(cases[2].2, to: friend) == .inviteOpened && kind(cases[2].2, to: pot) == .inviteReturned
                    && kind(cases[3].2, to: pot) == .inviteReturned && kind(cases[4].2, to: pot) == .inviteReturned && kind(cases[6].2, to: pot) == .inviteAdded
                    && CovenantReader.funding(signatureScript: cases[2].2.inputs[0].signatureScript.hexString) == .inviteMade
                let rules = c.earned(coinDaa: daa - c.week, nowDaa: daa, price: 0, expiresAt: now) == 0 && c.earned(coinDaa: daa - c.week - 1, nowDaa: daa, price: 0, expiresAt: now) == 1
                    && c.earned(coinDaa: daa - 50 * c.week, nowDaa: daa, price: 0, expiresAt: now) == 5 && c.earned(coinDaa: daa - 50 * c.week, nowDaa: daa, price: 1, expiresAt: now) == 0
                    && c.earned(coinDaa: daa - c.week - 1, nowDaa: daa, price: 0, expiresAt: now - 2 * Int64(c.week) * 100) == 0
                AppLog.log("%@", "INVITE \(network) named \(named) rules \(rules) pot \(pot)")
            }
            // the link, read back from its text alone; a gift's isn't one, and neither is one for the other network
            let link = InviteLink(root: Data(repeating: 7, count: 32), coin: "ab:1", inviter: Data(repeating: 9, count: 32))!
            var read: InviteLink?
            if let url = link.url, case .invite(let parsed) = KaChatInternalLink.match(in: "Join me: \(url.absoluteString) .")?.link { read = parsed }
            let text = link.url?.absoluteString ?? ""
            let other = InviteLink(root: Data(repeating: 7, count: 32), coin: "ab:2", inviter: Data(repeating: 9, count: 32))
            let gift = KaspaGiftLink(root: Data(repeating: 7, count: 32), sender: try Data(P256K.Schnorr.PrivateKey(dataRepresentation: Data(repeating: 9, count: 32)).xonly.bytes), expiresAt: 1_800_000_000_000)
            let links = read == link && other != link && InviteLink.isIn(text) && !InviteLink.isIn(gift?.url?.absoluteString ?? "") && InviteLink(code: "abc") == nil
                && KaspaGiftLink(code: link.url?.fragment ?? "") == nil && KaspaGiftLink.preview(of: text)?.contains("gift/open") == false
            try JSONSerialization.data(withJSONObject: out, options: .prettyPrinted).write(to: URL(fileURLWithPath: path))
            AppLog.log("%@", "INVITE links \(links) written \(path)")
        } catch {
            AppLog.log("%@", "INVITE failed \(error)")
        }
    }
}
#endif
