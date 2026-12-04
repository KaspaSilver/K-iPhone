#if DEBUG
import Foundation

/// K's multisig against KasSigner's own test data (its repo's `spec/vectors/v110`): the groups and addresses
/// rusty-kaspa's wallet makes, and a 2-of-3 spend, each cosigner's reply and the finished transaction, byte
/// for byte. Run it in the simulator, which reads the Mac's files:
/// `SIMCTL_CHILD_KACHAT_MULTISIG_VECTORS=<KasSigner>/spec/vectors/v110 xcrun simctl launch <device> com.kachat.app`
/// (a folder outside Desktop, which the simulator waits for permission to read),
/// then look for MULTISIG in the log.
enum MultisigSelfTest {
    static func runIfAsked() {
        guard let path = ProcessInfo.processInfo.environment["KACHAT_MULTISIG_VECTORS"] else { return }
        let root = URL(fileURLWithPath: path)
        var passed = 0, failed = 0
        func check(_ name: String, _ ok: Bool) {
            if ok { passed += 1 } else { failed += 1; AppLog.log("%@", "MULTISIG FAIL \(name)") }
        }
        do {
            try groups(root.appendingPathComponent("multisig/groups.json"), check)
            try spend(root.appendingPathComponent("sdk"), check)
        } catch {
            check("threw \(error)", false)
        }
        AppLog.log("%@", "MULTISIG \(passed) passed, \(failed) failed")
    }

    private static func groups(_ file: URL, _ check: (String, Bool) -> Void) throws {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] ?? [:]
        let accounts = json["account_kpubs"] as? [String] ?? []
        for entry in json["groups"] as? [[String: Any]] ?? [] {
            let members = entry["members"] as? [Int] ?? []
            let required = entry["required"] as? Int ?? 0
            let name = "\(required) of \(members)"
            guard members.count > 1 else {
                // K makes no wallet of one key
                check("\(name) refused", (try? MultisigGroup(required: required, kpubs: members.map { accounts[$0] })) == nil)
                continue
            }
            let group = try MultisigGroup(required: required, kpubs: members.map { accounts[$0] })
            check("\(name) order", group.kpubs == entry["stored_order_kpub"] as? [String])
            check("\(name) descriptor", try MultisigGroup(descriptor: "# KasSigner multisig\n" + group.descriptor + "\n") == group)
            for wallet in entry["wallets"] as? [[String: Any]] ?? [] {
                let cosigner = wallet["cosigner_index"] as? Int ?? -1
                check("\(name) cosigner", group.position(of: accounts[wallet["member"] as? Int ?? 0]) == cosigner)
                for (key, chain) in [("receive", MultisigPlace.receive), ("change", MultisigPlace.change)] {
                    for (index, address) in (wallet[key] as? [String] ?? []).enumerated() {
                        let place = MultisigPlace(cosigner: UInt32(cosigner), chain: chain, index: UInt32(index))
                        check("\(name) \(cosigner)/\(key)/\(index)", try group.address(at: place) == address)
                    }
                }
            }
        }
        let one = accounts[0]
        check("repeated key refused", (try? MultisigGroup(required: 2, kpubs: [one, one])) == nil)
        check("threshold refused", (try? MultisigGroup(required: 3, kpubs: Array(accounts.prefix(2)))) == nil)
        if case .success(.key(let kpub, true)) = MultisigImport.read("[73c5da0a/45'/111111'/0']\(one)") { check("cosigner file", kpub == one) } else { check("cosigner file", false) }
        if case .failure(.notACosignerKey) = MultisigImport.read("[73c5da0a/44'/111111'/0']\(one)") { check("44' file refused", true) } else { check("44' file refused", false) }
        if let body = Base58.decodeChecked(one), case .success(.key(let kpub, false)) = MultisigImport.read(Data([0x01]) + body) {
            check("raw key", kpub == one)
        } else { check("raw key", false) }
    }

    private static func spend(_ folder: URL, _ check: (String, Bool) -> Void) throws {
        func file(_ name: String) throws -> Data { try Data(contentsOf: folder.appendingPathComponent(name)) }
        let request = try file("multisig.request")
        let group = try MultisigGroup(required: 2, kpubs: benchKeys)
        let unsigned = try MultisigTransaction(kspt: request, group: group)
        check("request written back", try unsigned.kspt() == request)
        check("request unsigned", unsigned.signers.isEmpty && unsigned.change > 0 && unsigned.payments.count == 1 && unsigned.fee == 421_700)
        let a = try MultisigTransaction(kspt: file("multisig.reply.abandon12"), group: group)
        let z = try MultisigTransaction(kspt: file("multisig.reply.zoo12"), group: group)
        check("one signature each", a.signers.count == 1 && z.signers.count == 1 && a.signers != z.signers)
        check("reply written back", try a.kspt() == file("multisig.reply.abandon12"))
        // as Copy and Paste carry them, with words around them too
        let requestText = MultisigText.request(request, signatures: 0, of: group)
        for text in [requestText, "Please sign:\n" + requestText + "\nthanks", request.hexString, request.base64EncodedString(), "sign \(request.base64EncodedString()) please"] {
            check("pasted transaction", MultisigText.kspt(in: text) == request)
        }
        for text in [MultisigText.wallet(group), "Here it is: " + group.descriptor + " ok?", group.descriptor.replacingOccurrences(of: ",", with: ",\n")] {
            if case .success(.group(let read)) = MultisigImport.read(text) { check("pasted wallet", read == group) } else { check("pasted wallet", false) }
        }
        let keyText = MultisigText.key(benchKeys[0])
        for text in [keyText, "Mine:\n" + keyText + "\nbye", keyText.replacingOccurrences(of: "'", with: "\u{2019}")] {
            if case .success(.key(let kpub, true)) = MultisigImport.read(text) { check("pasted key", kpub == benchKeys[0]) } else { check("pasted key", false) }
        }
        check("several keys", MultisigText.keys(in: benchKeys.map(MultisigText.key).joined(separator: "\n")).count == 3)
        check("ordinary text", ["Hi", "", "4b5", "multisig", "[1] KSPT", "S1NQVAY", "# note"].allSatisfy { text in
            if case .success = MultisigImport.read(text) { return false }
            return MultisigText.kspt(in: text) == nil
        })
        let half = try unsigned.adding(a)
        check("half signed", !half.isComplete && (try? half.finished()) == nil)
        check("same reply refused", (try? half.adding(a)) == nil)
        let full = try half.adding(z)
        check("complete", full.isComplete)
        let signed = try JSONSerialization.jsonObject(with: file("multisig.safe.signed.json")) as? [String: Any]
        let input = (signed?["inputs"] as? [[String: Any]])?.first
        let finished = try full.finished()
        check("finished script", finished.inputs[0].signatureScript.hexString == input?["signatureScript"] as? String)
        check("id, signed or not", unsigned.txId == signed?["id"] as? String && full.txId == unsigned.txId)
        check("finished sig ops", Int(finished.inputs[0].sigOpCount) == input?["sigOpCount"] as? Int)
        check("signature script length", finished.inputs[0].signatureScript.count == group.signatureScriptLength)

        // changed on the way: every byte of the reply's signature, amounts and places is held to something
        var reply = try file("multisig.reply.zoo12")
        var refused = 0
        for at in stride(from: 6, to: reply.count, by: 7) {
            reply[at] ^= 0x01
            if let read = try? MultisigTransaction(kspt: reply, group: group), (try? unsigned.adding(read)) != nil {
                AppLog.log("%@", "MULTISIG accepted a reply changed at byte \(at)")
            } else { refused += 1 }
            reply[at] ^= 0x01
        }
        check("changed replies refused", refused == Array(stride(from: 6, to: reply.count, by: 7)).count)
    }

    /// The 2-of-3 the vectors are made with: the cosigner keys of BIP39's published test phrases "abandon" 12,
    /// "zoo" 12 and "abandon" 24. Never send to its addresses.
    private static let benchKeys = [
        "kpub2HgQUMVzkWe8YCDJDEg5zdMAiKnFE3inHgrv7VRUCxKanfXpGnPpSut8MQUHYBcSFKxDhNJKCFJTy6BSdUhXKd1VbrFdFRrJ2thq3ZJfPUU",
        "kpub2JG8myov28wfetFRquaJtuTJpL3jhYnBhu2V6ZuwHnDqPBAoyqgJKkQiba4wLfU9JcsNBBoBTm7zPtk1Nv4Nn36tUkoZWGUXjWn1aJCajdW",
        "kpub2JKepGqGb3usUsEfD7JgwbFZav8Nu2z4dBZQ42hg8JUGnCbLUb9phbpZW2TQuk2DmayefGMiVzCK7EL9hPbr2K2vVzSk8SpuUwwqTLq8y14",
    ]
}
#endif
