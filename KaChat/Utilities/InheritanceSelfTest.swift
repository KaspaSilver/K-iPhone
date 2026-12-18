#if DEBUG
import Foundation

/// Inheritance (contracts/inheritance*.sil) against silverc's own output, byte for byte, its backup, how the one it's left to finds
/// it, and the
/// transactions K signs written out for Kaspa's script engine to judge (scripts/inheritance_check, which also tries everything a
/// thief could). Run it in the simulator:
/// `SIMCTL_CHILD_KACHAT_INHERIT_OUT=/private/tmp/inheritance.json xcrun simctl launch <device> com.kachat.app`,
/// then look for INHERIT in the log. "inheritance.silverc.json" in that file's folder is compared too: compile.py writes it.
enum InheritanceSelfTest {
    static func runIfAsked() {
        guard let path = ProcessInfo.processInfo.environment["KACHAT_INHERIT_OUT"] else { return }
        do {
            let compiled = (try? Data(contentsOf: URL(fileURLWithPath: path.replacingOccurrences(of: ".json", with: ".silverc.json"))))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: [String: String]] } ?? [:]
            let tags = Inheritance.tagsForTest
            // compile.py's values
            let sealed = Data(repeating: 0x55, count: 24)
            let kinds = ["key": Data([0x20]) + Data(repeating: 0x77, count: 32) + Data([0xac]), "script": Data([0xaa, 0x20]) + Data(repeating: 0x66, count: 32) + Data([0x87])]
            let matches = compiled.filter { name, made in
                let parts = name.split(separator: ":").map(String.init)
                switch parts[0] {
                case "vault":
                    let contract = Inheritance(seal: sealed, mark: Data([0xa1, 0xa2, 0xa3]), limitDays: Int(parts[3])!, trusted: kinds[parts[1]]!)
                    return made["script"] == contract.redeem(day: Int(parts[2])!).hexString && ["checkIn", "claim", "end"].allSatisfy { made[$0] == tags[$0]?.hexString }
                case "minutes":
                    let contract = Inheritance(seal: sealed, mark: Data([0xa1, 0xa2, 0xa3]), limitDays: Int(parts[3])!, trusted: kinds[parts[1]]!, clock: .minutes)
                    return made["script"] == contract.redeem(day: Int(parts[2])!).hexString && ["checkIn", "claim", "end"].allSatisfy { made[$0] == tags[$0]?.hexString }
                case "beacon": return made["script"] == InheritanceBeacon.redeem(kinds[parts[1]]!).hexString && made["take"] == tags["take"]?.hexString
                case "marker": return made["script"] == InheritanceMarker.redeem(sealed, slot: Int(parts[1])!).hexString && made["take"] == tags["take"]?.hexString
                default: return false
                }
            }.count

            let root = CovenantKeys.root(seed: Data(repeating: 0x07, count: 64))
            let today = InheritanceClock.days.now()
            let id = InheritanceID(generation: 1, slot: 4, months: 18, madeDay: InheritanceID.firstDay + 20, nonce: 9)
            let key = InheritanceSeal.ownerKey(root: root, place: id.place)
            let backupKey = InheritanceSeal.backupKey(root: root, place: id.place)
            let trusted = Data([0x20]) + Data(repeating: 0x55, count: 32) + Data([0xac])
            let reset = KachatNames.Codec.p2shScript(Data([0x52]))
            let seal = InheritanceSeal(root: root, place: id.place, reset: reset)!
            let contract = Inheritance(seal: seal.bytes, mark: id.mark, limitDays: id.limitDays, trusted: trusted)
            let day = today + 200

            var cases: [[String: Any]] = []
            func coin(_ n: Int, _ kas: UInt64, _ day: Int) -> Inheritance.Coin {
                .init(utxo: UTXO(address: "", outpoint: .init(transactionId: String(repeating: String(format: "%02x", n), count: 32), index: 0), amount: kas * 100_000_000,
                                 scriptPublicKey: contract.lockingScript(day: day), blockDaaScore: 1, isCoinbase: false), day: day)
            }
            func add(_ name: String, _ tx: KaspaRpcTransaction, _ coins: [Inheritance.Coin]) { add(name, tx, coins.map(\.utxo)) }
            func add(_ name: String, _ tx: KaspaRpcTransaction, _ coins: [UTXO]) {
                let byId = Dictionary(coins.map { ("\($0.outpoint.transactionId.lowercased()):\($0.outpoint.index)", $0) }, uniquingKeysWith: { a, _ in a })
                cases.append([
                    "name": name, "id": KasiaTransactionBuilder.computeTransactionId(tx), "payload": tx.payload.hexString, "lockTime": tx.lockTime,
                    "outputs": tx.outputs.map { ["value": $0.value, "script": $0.scriptPublicKey.script.hexString] as [String: Any] },
                    "inputs": tx.inputs.map { input -> [String: Any] in
                        let coin = byId["\(input.previousOutpoint.transactionId.lowercased()):\(input.previousOutpoint.index)"]!
                        return ["txId": input.previousOutpoint.transactionId, "index": input.previousOutpoint.index, "sequence": input.sequence, "sigOps": input.sigOpCount,
                                "signatureScript": input.signatureScript.hexString, "amount": coin.amount, "script": coin.scriptPublicKey.hexString]
                    },
                ])
            }
            let one = [coin(1, 100, day)]
            let eight = (1...8).map { coin($0, UInt64($0) * 10, day) }
            let mixed = [coin(11, 50, day), coin(12, 5, today + 3), coin(13, 7, today - 2)]
            add("check in, one coin", try contract.checkIn(one, today: today, seal: seal, ownerKey: key), one)
            add("check in, eight coins", try contract.checkIn(eight, today: today, seal: seal, ownerKey: key), eight)
            add("check in, coins of different days", try contract.checkIn(mixed, today: today, seal: seal, ownerKey: key), mixed)
            add("claim", try contract.claim(coin(21, 100, today - 1)), [coin(21, 100, today - 1)])
            add("check in, at the most it can pay", try contract.checkIn(eight, today: today, seal: seal, ownerKey: key, feeRate: 1_000_000), eight)
            add("end early, at the most it can pay", try contract.end(eight, seal: seal, ownerKey: key, feeRate: 1_000_000), eight)
            add("claim, at the most it can pay", try contract.claim(coin(21, 100, today - 1), feeRate: 1_000_000), [coin(21, 100, today - 1)])
            add("end early, one coin", try contract.end(one, seal: seal, ownerKey: key), one)
            add("end early, eight coins", try contract.end(eight, seal: seal, ownerKey: key), eight)
            add("end early, coins of different days", try contract.end(mixed, seal: seal, ownerKey: key), mixed)
            // testnet's one-day limit: a day more from today, then claimed
            let short = InheritanceID(generation: 1, slot: 5, months: InheritanceID.testDay, madeDay: InheritanceID.firstDay + 20, nonce: 3)
            let quick = Inheritance(seal: seal.bytes, mark: short.mark, limitDays: short.limitDays, trusted: trusted)
            let brief = [today + 1, today].enumerated().map { n, day in
                Inheritance.Coin(utxo: UTXO(address: "", outpoint: .init(transactionId: String(repeating: String(format: "%02x", 60 + n), count: 32), index: 0), amount: 500_000_000,
                                            scriptPublicKey: quick.lockingScript(day: day), blockDaaScore: 1, isCoinbase: false), day: day)
            }
            add("check in, one day's limit", try quick.checkIn([brief[0]], today: today, seal: seal, ownerKey: key), [brief[0]])
            add("claim, one day's limit", try quick.claim(brief[1]), [brief[1]])
            add("end early, one day's limit", try quick.end([brief[0]], seal: seal, ownerKey: key), [brief[0]])
            // the test limits never on mainnet, read from a coin either (audit 2026-12-16 S3)
            let testCoin = [short, InheritanceID(generation: 1, slot: 5, months: InheritanceID.testMinutes, madeDay: InheritanceID.firstDay, nonce: 1)].map { one in
                UTXO(address: "", outpoint: .init(transactionId: String(repeating: "92", count: 32), index: 0), amount: InheritanceMarker.amount(one), scriptPublicKey: Data(), blockDaaScore: 1, isCoinbase: false)
            }
            let offMainnet = !short.isValid(on: .mainnet) && InheritanceMarker.ids(testCoin, generation: 1, slot: 5, network: .mainnet).isEmpty && id.isValid(on: .mainnet)
            let onTestnet = short.isValid(on: .testnet) && InheritanceMarker.ids(testCoin, generation: 1, slot: 5, network: .testnet).count == 2
            let testOnly = offMainnet && onTestnet && short.limitDays == 2
                // put in today it ends where it's first looked for, and a check-in the same day puts it off
                && InheritanceID.firstDays(months: short.months) == short.limitDays - 1 && InheritanceID.firstDays(months: 18) == InheritanceID.limitDays(months: 18)
                && (try? quick.checkIn([brief[0]], today: today, seal: seal, ownerKey: key))?.outputs.map { $0.scriptPublicKey.script } == [quick.lockingScript(day: today + 2)]

            // testnet's five minutes: the same three, counted in minutes
            let five = InheritanceID(generation: 1, slot: 6, months: InheritanceID.testMinutes, madeDay: today, nonce: 2)
            let fiveContract = Inheritance(seal: seal.bytes, mark: five.mark, limitDays: five.limitDays, trusted: trusted, clock: five.clock)
            let minute = five.clock.now()
            let minutes = [minute + 3, minute].enumerated().map { n, at in
                Inheritance.Coin(utxo: UTXO(address: "", outpoint: .init(transactionId: String(repeating: String(format: "%02x", 0x64 + n), count: 32), index: 0), amount: 500_000_000,
                                            scriptPublicKey: fiveContract.lockingScript(day: at), blockDaaScore: 1, isCoinbase: false), day: at)
            }
            let putOff = try fiveContract.checkIn([minutes[0]], today: minute, seal: seal, ownerKey: key)
            add("check in, five minutes", putOff, [minutes[0]])
            add("claim, five minutes", try fiveContract.claim(minutes[1]), [minutes[1]])
            add("end early, five minutes", try fiveContract.end([minutes[0]], seal: seal, ownerKey: key), [minutes[0]])
            // a real one made some days ago: where it ended first, and where a check-in today has it
            let real = InheritanceID(generation: 1, slot: 7, months: 18, madeDay: InheritanceID.firstDay + 2, nonce: 1)
            let fiveOnly = five.isValid(on: .testnet) && !five.isValid(on: .mainnet)
            let quickOnes = fiveOnly && five.clock == .minutes && short.clock == .days && id.clock == .days && five.ends.contains(minute + 8) && five.ends.contains(minute)
                && putOff.outputs.map { $0.scriptPublicKey.script } == [fiveContract.lockingScript(day: minute + 8)] && five.clock.isOver(minute) && !five.clock.isOver(minute + 2)
                && abs(five.clock.date(minute + 8).timeIntervalSinceNow - 300) <= 61 && real.ends.contains(today + real.limitDays) && real.ends.contains(InheritanceID.firstDay + 2 + real.limitDays)

            // the backup paid from its temporary address, and taken back: what tells the one it's left to, and a vault's coin
            let fund = InheritanceData.place(InheritanceData.fundKey(root: root, place: id.place))!
            let fundScript = KaspaAddress.scriptPublicKey(from: fund.address)!
            let funded = UTXO(address: fund.address, outpoint: .init(transactionId: String(repeating: "71", count: 32), index: 0), amount: 1_000_000_000,
                              scriptPublicKey: fundScript, blockDaaScore: 1, isCoinbase: false)
            let beacon = InheritanceBeacon.address(trusted)!
            let beaconScript = KachatNames.Codec.p2shScript(InheritanceBeacon.redeem(trusted))
            let amounts = InheritanceBeacon.amounts(seal.bytes)
            let first = try VaultPayment(amounts[0..<4].map { (beacon, $0) }).transaction(from: fund, script: fundScript, utxos: [funded])
            add("backup, the first half of what tells them", first, [funded])
            func left(_ amounts: [UInt64], _ n: Int, _ score: UInt64 = 5) -> [UTXO] {
                amounts.enumerated().map { UTXO(address: beacon, outpoint: .init(transactionId: String(repeating: String(format: "%02x", n), count: 32), index: UInt32($0.offset)), amount: $0.element,
                                                scriptPublicKey: beaconScript, blockDaaScore: score, isCoinbase: false) }
            }
            let halves = left(Array(amounts[0..<4]), 0x81) + left(Array(amounts[4..<8]), 0x82)
            // with somebody else's there too, and coins that are nothing
            let others = InheritanceSeal(root: CovenantKeys.root(seed: Data(repeating: 0x09, count: 64)), place: 0, reset: reset)!
            let crowd = left(Array(InheritanceBeacon.amounts(others.bytes)[0..<4]), 0x83, 2) + left([5, 900_000_000], 0x84) + halves.shuffled() + left(Array(InheritanceBeacon.amounts(others.bytes)[4..<8]), 0x85, 9)
            let own = InheritanceBeacon.own(crowd, seal: seal.bytes) ?? []
            let home = Data([0x20]) + Data(repeating: 0x56, count: 32) + Data([0xac])
            let taken = try InheritanceBeacon.take(own, trusted: trusted, seal: seal, backupKey: backupKey, to: home)
            add("backup, what tells them taken back", taken, own)
            let marked = UTXO(address: "", outpoint: .init(transactionId: String(repeating: "91", count: 32), index: 0), amount: InheritanceMarker.amount(id),
                              scriptPublicKey: KachatNames.Codec.p2shScript(InheritanceMarker.redeem(seal.bytes)), blockDaaScore: 1, isCoinbase: false)
            add("backup, a vault's coin taken back", try InheritanceMarker.take([marked], seal: seal, backupKey: backupKey, to: home), [marked])
            // from the Trusted Address alone: the seal, then the vault's coin, then the vault's own address on any day
            let found = InheritanceBeacon.seals(crowd)
            let read = InheritanceMarker.ids([marked], generation: 0, slot: 0).first
            let theirs = read.map { Inheritance(seal: seal.bytes, mark: $0.mark, limitDays: $0.limitDays, trusted: trusted) }
            let finds = own.map(\.amount) == amounts && found.contains(seal.bytes) && found.contains(others.bytes) && read?.madeDay == id.madeDay && theirs?.address(day: day) == contract.address(day: day)
                && InheritanceBeacon.missing(crowd, seal: seal.bytes).isEmpty && InheritanceBeacon.missing(Array(halves[0..<4]), seal: seal.bytes) == [1]
                && InheritanceBeacon.own(Array(halves[0..<7]), seal: seal.bytes) == nil
                && first.outputs.count == 5 && first.outputs.prefix(4).map(\.value) == Array(amounts[0..<4]) && first.outputs.allSatisfy { $0.value >= 20_000_000 }
            // the temporary address filled with exactly what `pay` works out: both halves go out of it, the second from the first's change
            let exact = [Data(repeating: 0, count: 24), seal.bytes, Data(repeating: 0xff, count: 24)].allSatisfy { bytes in
                let parts = InheritanceBeacon.amounts(bytes)
                let payments = [VaultPayment(parts[0..<4].map { (beacon, $0) }), VaultPayment(parts[4..<8].map { (beacon, $0) })]
                func coin(_ sompi: UInt64, _ n: String, _ index: UInt32) -> UTXO {
                    UTXO(address: fund.address, outpoint: .init(transactionId: String(repeating: n, count: 32), index: index), amount: sompi, scriptPublicKey: fundScript, blockDaaScore: 0, isCoinbase: false)
                }
                func fee(_ tx: KaspaRpcTransaction, _ from: UInt64) -> UInt64 { from - tx.outputs.reduce(0) { $0 + $1.value } }
                let trial: UInt64 = 10_000_000_000
                guard let a = try? payments[0].transaction(from: fund, script: fundScript, utxos: [coin(trial, "a1", 0)]),
                      let b = try? payments[1].transaction(from: fund, script: fundScript, utxos: [coin(trial, "a1", 0)]) else { return false }
                let total = parts.reduce(0, +) + fee(a, trial) + fee(b, trial)
                guard let one = try? payments[0].transaction(from: fund, script: fundScript, utxos: [coin(total, "a2", 0)]), one.outputs.count == 5,
                      let two = try? payments[1].transaction(from: fund, script: fundScript, utxos: [coin(one.outputs[4].value, "a3", 4)]) else { return false }
                return two.outputs.map(\.value) == Array(parts[4..<8]) && one.outputs.prefix(4).map(\.value) == Array(parts[0..<4]) && fee(two, one.outputs[4].value) < 1_000_000
            }
            // two made in one place on two phones: both found, and the one left to each finds theirs
            let twin = InheritanceID(generation: id.generation, slot: id.slot, months: 6, madeDay: id.madeDay + 3, nonce: 4)
            let twins = [marked, UTXO(address: "", outpoint: .init(transactionId: String(repeating: "93", count: 32), index: 0), amount: InheritanceMarker.amount(twin),
                                      scriptPublicKey: marked.scriptPublicKey, blockDaaScore: 7, isCoinbase: false)]
            let kept = [id, twin].compactMap { InheritanceData.places(root: root, .trusted($0)).first?.address }
            let both = twin.place == id.place && Set(kept).count == 2 && InheritanceMarker.ids(twins, generation: id.generation, slot: id.slot, network: .mainnet) == [id, twin]
            // with a crowd of somebody's coins there, the two that landed together are still tried
            let busy = (0..<400).flatMap { n -> [UTXO] in
                let score = UInt64(n < 200 ? 1_000 + n * 50 : 90_000 + n * 50)
                let txId = String(format: "%064x", 1_000_000 + n)
                return (0..<4).map { part -> UTXO in
                    UTXO(address: beacon, outpoint: .init(transactionId: txId, index: UInt32(part)), amount: 45_000_000 + UInt64(n * 4 + part), scriptPublicKey: beaconScript, blockDaaScore: score, isCoinbase: false)
                }
            }
            let crowded = InheritanceBeacon.seals(busy + left(Array(amounts[0..<4]), 0x81, 50_000) + left(Array(amounts[4..<8]), 0x82, 50_012)).contains(seal.bytes)
            // a speck or a little on an ended day beside the real Kaspa never moves the vault's own end (audit 2026-12-16 I10)
            let isOver: (Int) -> Bool = { $0 <= today }
            let kas: UInt64 = 100_000_000
            let plainOne = InheritanceStanding([day: 100 * kas], isOver: isOver)
            let beside = InheritanceStanding([day: 100 * kas, today - 3: kas / 5, today + 1: kas / 5], isOver: isOver)
            let over = InheritanceStanding([today - 3: 100 * kas, today - 9: kas], isOver: isOver)
            let mostly = InheritanceStanding([today: 100 * kas, day: kas], isOver: isOver)
            let aloneIsFine = plainOne.day == day && plainOne.ended == 0 && plainOne.sooner == 0
            let besideIsFine = beside.day == day && beside.ended == kas / 5 && beside.sooner == kas / 5 && beside.soonerDay == today + 1
            let overIsFine = over.day == today - 3 && over.ended == 101 * kas && mostly.day == day && mostly.ended == 100 * kas
            let stands = aloneIsFine && besideIsFine && overIsFine
            // a day before 1970 (its lock time would read as a very late one) is never signed
            let refuses = [-1, -today, 0].allSatisfy { (try? contract.checkIn(one, today: $0, seal: seal, ownerKey: key)) == nil }
            // every vault's backup is paid from an address of its own, and the Reset Address's later ones too (audit 2026-12-16 I4)
            let funds = (0..<InheritanceData.resetFunds + InheritanceData.generations).compactMap { InheritanceData.fund(root: root, $0)?.address }
            let datas = InheritanceData.places(root: root, .reset(1)) + InheritanceData.places(root: root, .trusted(id))
            let apart = funds.count == 1_056 && Set(funds).count == funds.count && funds[id.place] == fund.address && Set(funds).isDisjoint(with: datas.map(\.address))
            // another Reset Address most often gets another setup, and the same one the same
            let setups = Set((0..<64).map { InheritanceData.firstSetup(Data([0x20]) + Data(repeating: UInt8($0), count: 32) + Data([0xac])) })
            let spread = setups.count > 8 && setups.allSatisfy { (0..<InheritanceData.generations).contains($0) } && InheritanceData.firstSetup(reset) == InheritanceData.firstSetup(reset)

            // none of the owner's keys, nor the Reset Address, is in anything left on chain before it's used
            let quiet = [contract.redeem(day: day), InheritanceBeacon.redeem(trusted), InheritanceMarker.redeem(seal.bytes)].allSatisfy { script in
                [seal.owner, seal.backup, Data(reset.dropFirst(2).dropLast())].allSatisfy { script.range(of: $0) == nil }
            }
            let goes = (try? contract.checkIn(one, today: today, seal: seal, ownerKey: key))?.outputs.map { $0.scriptPublicKey.script } == [contract.lockingScript(day: today + id.limitDays)]
                && (try? contract.claim(one[0]))?.outputs.map { $0.scriptPublicKey.script } == [trusted]
                && (try? contract.end(one, seal: seal, ownerKey: key))?.outputs.map { $0.scriptPublicKey.script } == [reset]

            // what histories and the Explorer make of each
            let named = cases.allSatisfy { item in
                let name = item["name"] as? String ?? ""
                if name.hasPrefix("backup") { return true }
                let expected: ExplorerTxKind = name.hasPrefix("check in") ? .inheritanceCheckedIn : name.hasPrefix("claim") ? .inheritanceClaimed : .inheritanceEnded
                let scripts = (item["inputs"] as? [[String: Any]] ?? []).compactMap { $0["signatureScript"] as? String }
                return ExplorerAPI.classify(payloadHex: "", subnetwork: nil, covenants: [], signatureScripts: scripts, outputs: [], network: .mainnet).0 == expected
            }

            // every vault reads back from its marker coin; each has keys, a seal and places of its own, however alike two are
            let ids = [(0, 0, 1, 0, 1), (0, 31, 120, 8_191, 15), (31, 7, 18, 400, 0), (3, 12, 6, 1, 8), (2, 9, InheritanceID.testDay, 30, 5), (1, 5, 18, 20, 9)].map {
                InheritanceID(generation: $0.0, slot: $0.1, months: $0.2, madeDay: InheritanceID.firstDay + $0.3, nonce: $0.4)
            } + [id]
            let ownSeals = ids.compactMap { InheritanceSeal(root: root, place: $0.place, reset: reset) }
            let markers = ids.allSatisfy { one in
                one.isValid(on: .testnet) && InheritanceMarker.id(amount: InheritanceMarker.amount(one), generation: one.generation, slot: one.slot, network: .testnet) == one && one.place == one.generation * 32 + one.slot
            } && Set(ownSeals.map(\.bytes)).count == ids.count && Set(ownSeals.map(\.owner) + ownSeals.map(\.backup)).count == 2 * ids.count
                && Set(ownSeals.compactMap { InheritanceMarker.address($0.bytes) }).count == ids.count
                && Set(zip(ids, ownSeals).map { Inheritance(seal: $1.bytes, mark: $0.mark, limitDays: $0.limitDays, trusted: trusted).address(day: day) }).count == ids.count
                && Set(ids.flatMap { one in (InheritanceData.places(root: root, .trusted(one)) + InheritanceData.places(root: root, .reset(one.generation))).map(\.address) }).count == 12 * (ids.count + 5)
            // each address back from its 12 amounts, for each kind of address; other words, another vault or the other use read nothing
            let other = CovenantKeys.root(seed: Data(repeating: 0x08, count: 64))
            let scripts = [trusted, reset, Data([0x21, 0x02]) + Data(repeating: 0x33, count: 32) + Data([0xab]), Data([0x21, 0x03]) + Data(repeating: 0x34, count: 32) + Data([0xab])]
            let data = scripts.allSatisfy { a in
                [InheritanceData.Item.reset(2), .trusted(id)].allSatisfy { item in
                    guard let amounts = InheritanceData.encode(a, root: root, item), amounts.count == InheritanceData.coins else { return false }
                    var nudged = amounts
                    nudged[5] += 1
                    return InheritanceData.decode(amounts, root: root, item) == a && InheritanceData.decode(amounts, root: other, item) == nil
                        && InheritanceData.decode(amounts, root: root, .reset(3)) == nil && InheritanceData.decode(amounts, root: root, .trusted(ids[0])) == nil
                        && InheritanceData.decode(nudged, root: root, item) == nil
                        // strangers' coins at some of the places, before the own ones or after (audit 2026-12-17 I1)
                        && InheritanceData.read(amounts.enumerated().map { $0 % 4 == 0 ? [InheritanceData.base + 77, $1, InheritanceData.base + 9, 5] : [$1, InheritanceData.base + 3] }, root: root, item) == a
                        && InheritanceData.read(amounts.enumerated().map { $0 == 2 ? [InheritanceData.base + 77] : [$1] }, root: root, item) == nil
                }
            }
            // each limit at least as long as its months, and a day's address is its own
            let limits = (1...InheritanceID.maximumMonths).allSatisfy { months in
                let from = Date(timeIntervalSince1970: 1_797_000_000)
                let to = Calendar(identifier: .gregorian).date(byAdding: .month, value: months, to: from)!
                let exact = Int((to.timeIntervalSince(from) / 86_400).rounded())
                return abs(InheritanceID.limitDays(months: months) - exact) <= 4
            }
            // whoever it's left to can put Kaspa on any day's address: the next deposit never ends with theirs (audit 2026-12-17 I4)
            let coinOf1: UInt64 = 100_000_000
            func deposit(_ held: [Int: UInt64], whole: Int = 366, isTest: Bool = false) -> Int { InheritanceManager.depositDay(held, today: 1_000, whole: whole, isTest: isTest) }
            let deposits = deposit([:]) == 1_366 && deposit([1_001: coinOf1 / 2]) == 1_366 && deposit([1_001: coinOf1]) == 1_366 && deposit([1_001: 5_000 * coinOf1]) == 1_366
                && deposit([1_182: 50 * coinOf1]) == 1_366 && deposit([1_300: 50 * coinOf1]) == 1_300 && deposit([1_300: 50 * coinOf1, 1_001: coinOf1]) == 1_300
                && deposit([1_300: 50 * coinOf1, 1_360: coinOf1 / 4]) == 1_300 && deposit([900: 50 * coinOf1]) == 1_366 && deposit([1_300: 50 * coinOf1], isTest: true) == 1_366
            let began = Date()
            let addresses = contract.addresses(days: today...today + 3_652)
            let took = Date().timeIntervalSince(began)
            try JSONSerialization.data(withJSONObject: ["cases": cases], options: .prettyPrinted).write(to: URL(fileURLWithPath: path))
            AppLog.log("%@", "INHERIT scripts \(matches) of \(compiled.count) goes \(goes) named \(named) markers \(markers) data \(data) finds \(finds) quiet \(quiet) exact \(exact) both \(both) crowded \(crowded) stands \(stands) refuses \(refuses) spread \(spread) apart \(apart) day \(testOnly) minutes \(quickOnes) limits \(limits) deposits \(deposits) "
                + "addresses \(addresses.count) in \(String(format: "%.2f", took)) s cases \(cases.count)")
        } catch {
            AppLog.log("%@", "INHERIT failed \(error)")
        }
    }
}
#endif
