#if DEBUG
import CryptoKit
import Foundation
import KPostQuantum
import P256K

/// Quantum-safe chats' bytes, from fixed words and keys: K's own BoringSSL copy and CryptoKit make the same keys and
/// open each other's setups, a chat key comes out the same on both sides and on the sender's other devices, and
/// anything tampered with fails. Run it in the simulator:
/// `SIMCTL_CHILD_KACHAT_PQ_TEST=1 xcrun simctl launch <device> com.kachat.app`, then look for PQTEST in the log.
/// With `KACHAT_PQ_VECTORS_OUT=<path>` it also writes the shared test vectors (QUANTUM_SAFE_VECTORS.json) every client
/// checks itself against.
enum QuantumSafeSelfTest {
    static func runIfAsked() {
        let env = ProcessInfo.processInfo.environment
        guard env["KACHAT_PQ_TEST"] == "1" || env["KACHAT_PQ_VECTORS_OUT"] != nil else { return }
        var passed = 0, tried = 0
        var vectors: [String: String] = [:]
        func check(_ name: String, _ ok: Bool) {
            tried += 1
            if ok { passed += 1 } else { AppLog.log("%@", "PQTEST failed: \(name)") }
        }
        func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
        do {
            // fixed words (as BIP39 seed bytes) and two chatting keys
            let seedA = Data((0..<64).map { UInt8($0) })
            let seedB = Data((0..<64).map { UInt8(255 - $0) })
            let privA = Data(repeating: 0x11, count: 32), privB = Data(repeating: 0x22, count: 32)
            func address(_ key: Data) throws -> String {
                KaspaAddress(hrp: "kaspa", type: .pubKey, payload: Data(try P256K.Schnorr.PrivateKey(dataRepresentation: key).xonly.bytes)).address
            }
            func compressed(_ key: Data) throws -> Data {
                Data([0x02]) + Data(try P256K.Schnorr.PrivateKey(dataRepresentation: key).xonly.bytes)
            }
            let addrA = try address(privA), addrB = try address(privB)
            let keysA = QuantumSafeKeys(seed: seedA, chattingAddress: addrA)
            let keysB = QuantumSafeKeys(seed: seedB, chattingAddress: addrB)
            vectors["seedA"] = hex(seedA); vectors["chattingPrivateKeyA"] = hex(privA); vectors["addressA"] = addrA
            vectors["seedB"] = hex(seedB); vectors["chattingPrivateKeyB"] = hex(privB); vectors["addressB"] = addrB
            vectors["rootA"] = hex(keysA.root); vectors["selfKeyA"] = hex(keysA.selfKey)
            vectors["archiveKeyA"] = hex(keysA.archiveKey)
            // worked out on its own, with Node's HKDF
            check("a chat archive's key", hex(keysA.archiveKey) == "c0d9ad5ccdf778846051adfbb1505a554e21d862ad188f935baccfa7789acc85")
            vectors["kemSeedA0"] = hex(keysA.kemSeed(kid: 0)); vectors["sigSeedA0"] = hex(keysA.sigSeed(kid: 0))
            vectors["kemSeedB0"] = hex(keysB.kemSeed(kid: 0)); vectors["sigSeedB0"] = hex(keysB.sigSeed(kid: 0))
            check("accounts differ", keysA.root != keysB.root)
            check("testnet differs", QuantumSafeKeys(seed: seedA, chattingAddress: "kaspatest:" + addrA.split(separator: ":")[1]).root != keysA.root)
            check("kids differ", keysA.kemSeed(kid: 0) != keysA.kemSeed(kid: 1) && keysA.kemSeed(kid: 0) != keysA.sigSeed(kid: 0))

            // the two libraries: same public keys, and each opens the other's
            let pkB = try KPQXWing.publicKey(seed: keysB.kemSeed(kid: 0))
            let spkA = try KPQMLDSA65.publicKey(seed: keysA.sigSeed(kid: 0))
            vectors["xwingPublicKeyB0"] = hex(pkB); vectors["mldsaPublicKeyA0"] = hex(spkA)
            if #available(iOS 26, *) {
                let ckB = try XWingMLKEM768X25519.PrivateKey(seedRepresentation: keysB.kemSeed(kid: 0), publicKey: nil)
                check("x-wing public keys match", ckB.publicKey.rawRepresentation == pkB)
                let ckSpk = try MLDSA65.PrivateKey(seedRepresentation: keysA.sigSeed(kid: 0), publicKey: nil).publicKey.rawRepresentation
                check("ml-dsa public keys match", ckSpk == spkA)
                let fromCK = try ckB.publicKey.encapsulate()
                check("bundled opens CryptoKit's", try KPQXWing.decapsulate(fromCK.encapsulated, seed: keysB.kemSeed(kid: 0))
                      == fromCK.sharedSecret.withUnsafeBytes { Data($0) })
                let fromKPQ = try KPQXWing.encapsulate(to: pkB)
                check("CryptoKit opens bundled", try ckB.decapsulate(fromKPQ.ciphertext).withUnsafeBytes { Data($0) } == fromKPQ.sharedSecret)
            } else {
                AppLog.log("%@", "PQTEST below iOS 26: CryptoKit not compared")
            }

            // a setup from A to B, with fixed randomness
            let entropy = Data((0..<64).map { UInt8(($0 * 3) & 0xff) })
            let encap = try KPQXWing.encapsulate(to: pkB, entropy: entropy)
            vectors["encapEntropy"] = hex(entropy); vectors["setupCiphertext"] = hex(encap.ciphertext); vectors["ssX"] = hex(encap.sharedSecret)
            check("decapsulates", try QuantumSafeKEM.decapsulate(encap.ciphertext, seed: keysB.kemSeed(kid: 0)) == encap.sharedSecret)
            let ssEcA = try KasiaCipher.performECDH(privateKey: privA, ephemeralPublicKey: try compressed(privB))
            let ssEcB = try KasiaCipher.performECDH(privateKey: privB, ephemeralPublicKey: try compressed(privA))
            check("ecdh both sides", ssEcA == ssEcB)
            vectors["ssEc"] = hex(ssEcA)
            let text = Data("hello from A".utf8)
            let wrapNonce = Data(repeating: 1, count: 12), nonce = Data(repeating: 2, count: 12)
            let (setupBlob, chatA) = try QuantumSafeCipher.makeSetup(plaintext: text, kid: 0, ciphertext: encap.ciphertext, ssX: encap.sharedSecret,
                                                                     ssEc: ssEcA, sender: addrA, recipient: addrB, senderSelfKey: keysA.selfKey,
                                                                     wrapNonce: wrapNonce, nonce: nonce)
            vectors["setupPlaintext"] = hex(text); vectors["setupWrapNonce"] = hex(wrapNonce); vectors["setupNonce"] = hex(nonce)
            vectors["convId"] = hex(chatA.convId); vectors["chatKey"] = hex(chatA.key)
            vectors["directionKeyA"] = hex(chatA.directionKey(sender: addrA)); vectors["directionKeyB"] = hex(chatA.directionKey(sender: addrB))
            vectors["setupBlob"] = hex(setupBlob)
            check("type 1", QuantumSafeCipher.kind(of: setupBlob) == 1)
            guard let setup = QuantumSafeCipher.parseSetup(setupBlob) else { throw QuantumSafeCipher.Failure.malformed }
            let ssXB = try QuantumSafeKEM.decapsulate(setup.ciphertext, seed: keysB.kemSeed(kid: setup.kid))
            let atB = try QuantumSafeCipher.openSetupAsRecipient(setup, ssX: ssXB, ssEc: ssEcB, sender: addrA, recipient: addrB)
            check("B opens the setup", atB.plaintext == text && atB.chatKey == chatA)
            let atA2 = try QuantumSafeCipher.openSetupAsSender(setup, selfKey: keysA.selfKey, sender: addrA, recipient: addrB)
            check("A's other device opens it", atA2.plaintext == text && atA2.chatKey == chatA)
            check("not with B's self key", (try? QuantumSafeCipher.openSetupAsSender(setup, selfKey: keysB.selfKey, sender: addrA, recipient: addrB)) == nil)
            check("not with the wrong ECDH", (try? QuantumSafeCipher.openSetupAsRecipient(setup, ssX: ssXB, ssEc: Data(repeating: 0, count: 32),
                                                                                         sender: addrA, recipient: addrB)) == nil)
            var badCt = setupBlob; badCt[200] ^= 1
            if let bad = QuantumSafeCipher.parseSetup(badCt), let ss = try? QuantumSafeKEM.decapsulate(bad.ciphertext, seed: keysB.kemSeed(kid: 0)) {
                check("a changed ciphertext fails", (try? QuantumSafeCipher.openSetupAsRecipient(bad, ssX: ss, ssEc: ssEcB, sender: addrA, recipient: addrB)) == nil)
            }

            // messages both ways
            let reply = Data("hi A, B here".utf8), replyNonce = Data(repeating: 3, count: 12)
            let fromB = try QuantumSafeCipher.sealMessage(reply, chatKey: atB.chatKey, sender: addrB, nonce: replyNonce)
            vectors["replyPlaintext"] = hex(reply); vectors["replyNonce"] = hex(replyNonce); vectors["replyBlob"] = hex(fromB)
            check("type 2", QuantumSafeCipher.kind(of: fromB) == 2 && QuantumSafeCipher.messageConvId(fromB) == chatA.convId)
            check("A reads B", try QuantumSafeCipher.openMessage(fromB, chatKey: chatA, sender: addrB) == reply)
            check("B reads its own", try QuantumSafeCipher.openMessage(fromB, chatKey: atB.chatKey, sender: addrB) == reply)
            check("not as the other direction", (try? QuantumSafeCipher.openMessage(fromB, chatKey: chatA, sender: addrA)) == nil)
            var badMsg = fromB; badMsg[badMsg.count - 1] ^= 1
            check("a changed message fails", (try? QuantumSafeCipher.openMessage(badMsg, chatKey: chatA, sender: addrB)) == nil)
            check("21 bytes smaller than today", fromB.count == reply.count + 40)

            // self-sealed
            let note = Data("a note".utf8), noteNonce = Data(repeating: 4, count: 12)
            let sealed = try QuantumSafeCipher.sealSelf(note, selfKey: keysA.selfKey, nonce: noteNonce)
            vectors["selfPlaintext"] = hex(note); vectors["selfNonce"] = hex(noteNonce); vectors["selfBlob"] = hex(sealed)
            check("type 3", try QuantumSafeCipher.openSelf(sealed, selfKey: keysA.selfKey) == note)
            check("type 3 not with another key", (try? QuantumSafeCipher.openSelf(sealed, selfKey: keysB.selfKey)) == nil)

            // box (type 4): a group's keys to B's published key, opened with B's words alone
            let groupKeys = Data("{\"type\":\"gctl_root\"}".utf8), boxNonce = Data(repeating: 5, count: 12)
            let boxEncap = try QuantumSafeKEM.encapsulate(to: pkB)
            let box = try QuantumSafeCipher.sealBox(groupKeys, kid: 0, ciphertext: boxEncap.ciphertext, ssX: boxEncap.sharedSecret,
                                                    recipient: addrB, nonce: boxNonce)
            // the shared vector: the setup's fixed encapsulation, so other clients can check the bytes
            vectors["boxPlaintext"] = hex(groupKeys); vectors["boxNonce"] = hex(boxNonce)
            vectors["boxBlob"] = hex(try QuantumSafeCipher.sealBox(groupKeys, kid: 0, ciphertext: encap.ciphertext, ssX: encap.sharedSecret,
                                                                  recipient: addrB, nonce: boxNonce))
            check("type 4", QuantumSafeCipher.kind(of: box) == 4 && box.count == groupKeys.count + 4 + 4 + 1120 + 12 + 16)
            if let parsed = QuantumSafeCipher.parseBox(box) {
                let ssBox = try QuantumSafeKEM.decapsulate(parsed.ciphertext, seed: keysB.kemSeed(kid: parsed.kid))
                check("B opens the box", try QuantumSafeCipher.openBox(parsed, ssX: ssBox, recipient: addrB) == groupKeys)
                check("box not for A", (try? QuantumSafeCipher.openBox(parsed, ssX: ssBox, recipient: addrA)) == nil)
                check("box not with A's key", (try? QuantumSafeKEM.decapsulate(parsed.ciphertext, seed: keysA.kemSeed(kid: 0)))
                    .flatMap { try? QuantumSafeCipher.openBox(parsed, ssX: $0, recipient: addrB) } == nil)
            } else {
                check("box parses", false)
            }
            var badBox = box; badBox[200] ^= 1
            check("a changed box fails", QuantumSafeCipher.parseBox(badBox).flatMap { b in
                (try? QuantumSafeKEM.decapsulate(b.ciphertext, seed: keysB.kemSeed(kid: 0))).flatMap { try? QuantumSafeCipher.openBox(b, ssX: $0, recipient: addrB) }
            } == nil)
            check("box through the reader", {
                guard case .opened(let plain) = QuantumSafeReader.open(box, context: QuantumSafeReader.Context(account: keysB.account, keys: keysB,
                                                                                                       privateKey: privB, counterpart: nil)) else { return false }
                return plain == groupKeys
            }())
            check("box not through A's reader", {
                if case .opened = QuantumSafeReader.open(box, context: QuantumSafeReader.Context(account: keysA.account, keys: keysA,
                                                                                               privateKey: privA, counterpart: nil)) { return false }
                return true
            }())

            // key records
            let record = try QuantumSafeKeyRecord.make(keys: keysA, kid: 0, createdMs: 1_800_000_000_000, chattingPrivateKey: privA)
            check("record verifies", record.isValid(for: addrA))
            check("record round-trips", QuantumSafeKeyRecord(stashedHex: record.encoded.hexString) == record)
            check("record not for B", !record.isValid(for: addrB))
            check("record size", record.encoded.count == 6558)
            vectors["recordMessageA0"] = hex(QuantumSafeKeyRecord.message(kid: 0, createdMs: 1_800_000_000_000, kemPublicKey: record.kemPublicKey,
                                                                          signingPublicKey: record.signingPublicKey, address: addrA))
            vectors["recordA0"] = hex(record.encoded)
            let change = try QuantumSafeKeyRecord.make(keys: keysA, kid: 1, createdMs: 1_800_000_001_000, chattingPrivateKey: privA)
            check("key change verifies", change.isValid(for: addrA, previousSigningKey: record.signingPublicKey))
            check("key change needs the old key", !change.isValid(for: addrA) && !change.isValid(for: addrA, previousSigningKey: Data(spkA.reversed())))
            var forged = record.encoded; forged[30] ^= 1
            check("forged record fails", QuantumSafeKeyRecord(encoded: forged).map { !$0.isValid(for: addrA) } ?? true)

            // the app's reader, as chats use it: B reads A's setup and its own reply, A's other device reads both, and a
            // message read before its chat's setup waits, then opens
            let store = QuantumSafeChatKeyStore.shared
            store.removeAll(forAccount: addrA); store.removeAll(forAccount: addrB)
            func context(_ keys: QuantumSafeKeys, _ priv: Data, _ peer: String?) -> QuantumSafeReader.Context {
                QuantumSafeReader.Context(account: keys.account, keys: keys, privateKey: priv, counterpart: peer)
            }
            let textA = String(decoding: text, as: UTF8.self), textB = String(decoding: reply, as: UTF8.self)
            store.setAccount(addrB)
            check("B: reply waits for the setup", ChatService.openSealed(fromB, privateKey: privB, quantumSafe: context(keysB, privB, addrA)) == nil)
            check("B: setup with no counterpart isn't guessed", ChatService.openSealed(setupBlob, privateKey: privB, quantumSafe: context(keysB, privB, nil)) == nil)
            check("B: opens the setup", ChatService.openSealed(setupBlob, privateKey: privB, quantumSafe: context(keysB, privB, addrA)) == textA)
            check("B: then its own reply", ChatService.openSealedSent(fromB, privateKey: privB, recipientPublicKey: Data(), quantumSafe: context(keysB, privB, addrA)) == textB)
            check("B: setup again with no counterpart", ChatService.openSealed(setupBlob, privateKey: privB, quantumSafe: context(keysB, privB, nil)) == textA)
            check("B: kept", store.keys(with: addrA).count == 1)
            store.setAccount(addrA)
            check("A elsewhere: its setup from its copy", ChatService.openSealedSent(setupBlob, privateKey: privA, recipientPublicKey: Data(), quantumSafe: context(keysA, privA, addrB)) == textA)
            check("A elsewhere: B's reply", ChatService.openSealed(fromB, privateKey: privA, quantumSafe: context(keysA, privA, addrB)) == textB)
            check("A: today's messages still read", {
                guard let pub = KaspaAddress.publicKey(from: addrA), let old = try? KasiaCipher.encrypt("plain", recipientPublicKey: Data([0x02]) + pub) else { return false }
                return ChatService.openSealed(old.toBytes(), privateKey: privA, quantumSafe: context(keysA, privA, addrB)) == "plain"
            }())
            check("type 3 note through the stash reader", ChatService.openSealed(sealed, privateKey: privA, quantumSafe: context(keysA, privA, nil)) == "a note")
            store.removeAll(forAccount: addrA); store.removeAll(forAccount: addrB); store.setAccount(nil)

            // sending, through the real payload builder (on unless KACHAT_PQ_SENDS=0): A's text carries a setup, B reads it
            // from the raw payload, then both directions are protected, payment records too
            if QuantumSafe.sends {
                guard let pubA = KaspaAddress.publicKey(from: addrA), let pubB = KaspaAddress.publicKey(from: addrB) else { throw QuantumSafeCipher.Failure.malformed }
                let recordB = try QuantumSafeKeyRecord.make(keys: keysB, kid: 0, createdMs: 1_800_000_000_000, chattingPrivateKey: privB)
                store.setAccount(addrA)
                let plainFirst = try KasiaTransactionBuilder.buildContextualMessagePayload(alias: "abc", message: "no key yet", recipientPublicKey: pubB, senderPrivateKey: privA)
                check("send: without an offer, today's way", QuantumSafeCipher.kind(of: Data(base64Encoded: String(String(decoding: plainFirst, as: UTF8.self).split(separator: ":").last!)) ?? Data()) == nil)
                let offer = QuantumSafeSetupOffer(account: addrA, peer: addrB, record: recordB, selfKey: keysA.selfKey)
                let first = try QuantumSafeSetupOffer.$current.withValue(offer) {
                    try KasiaTransactionBuilder.buildContextualMessagePayload(alias: "abc", message: "first protected", recipientPublicKey: pubB, senderPrivateKey: privA)
                }
                guard let sentKey = offer.chatKey(sentIn: first) else { throw QuantumSafeCipher.Failure.malformed }
                store.add(sentKey)
                let second = try KasiaTransactionBuilder.buildContextualMessagePayload(alias: "abc", message: "second", recipientPublicKey: pubB, senderPrivateKey: privA)
                let pay = try KasiaTransactionBuilder.buildPaymentPayload(message: "for lunch", amount: 5, recipientPublicKey: pubB, senderPrivateKey: privA)
                // what the chat shows comes from the bytes (`QuantumSafeLedger`): every form a payload reaches K in
                check("ledger: setup, message and payment read as quantum-safe",
                      QuantumSafeLedger.isSealed(payload: first) && QuantumSafeLedger.isSealed(payload: second) && QuantumSafeLedger.isSealed(payload: pay))
                check("ledger: the indexer's hex(base64) form too", {
                    let field = String(String(decoding: second, as: UTF8.self).split(separator: ":").last!)
                    return QuantumSafeLedger.isSealed(payloadHex: Data(field.utf8).hexString)
                }())
                check("ledger: today's payload isn't", !QuantumSafeLedger.isSealed(payload: plainFirst))
                store.setAccount(addrB)
                let ctxB = context(keysB, privB, addrA)
                check("send: B reads the setup text", ChatService.decryptContextualMessageFromRawPayloadSync(first.hexString, privateKey: privB, quantumSafe: ctxB) == "first protected")
                check("send: B reads the next", ChatService.decryptContextualMessageFromRawPayloadSync(second.hexString, privateKey: privB, quantumSafe: ctxB) == "second")
                check("send: B reads the payment memo", ChatService.decryptPaymentPayloadFromRawPayloadSync(pay.hexString, privateKey: privB, quantumSafe: ctxB)?.message == "for lunch")
                let back = try KasiaTransactionBuilder.buildContextualMessagePayload(alias: "def", message: "reply", recipientPublicKey: pubA, senderPrivateKey: privB)
                check("send: B's reply is protected", QuantumSafeCipher.kind(of: Data(base64Encoded: String(String(decoding: back, as: UTF8.self).split(separator: ":").last!)) ?? Data()) == 2)
                store.setAccount(addrA)
                check("send: A reads the reply", ChatService.decryptContextualMessageFromRawPayloadSync(back.hexString, privateKey: privA, quantumSafe: context(keysA, privA, addrB)) == "reply")
                // both started one: A then seals with the one B started, which B is sure to hold
                check("send: with two keys, the one they started", {
                    guard let pkA = try? QuantumSafeKEM.publicKey(seed: keysA.kemSeed(kid: 0)),
                          let (ctB, ssXB) = try? QuantumSafeKEM.encapsulate(to: pkA),
                          let (_, keyFromB) = try? QuantumSafeCipher.makeSetup(plaintext: Data("x".utf8), kid: 0, ciphertext: ctB, ssX: ssXB,
                                                                               ssEc: Data(repeating: 1, count: 32), sender: addrB,
                                                                               recipient: addrA, senderSelfKey: keysB.selfKey) else { return false }
                    store.add(keyFromB)
                    guard let third = try? KasiaTransactionBuilder.buildContextualMessagePayload(alias: "abc", message: "third", recipientPublicKey: pubB, senderPrivateKey: privA),
                          let blob = Data(base64Encoded: String(String(decoding: third, as: UTF8.self).split(separator: ":").last!)) else { return false }
                    return QuantumSafeCipher.messageConvId(blob) == keyFromB.convId
                }())
                check("send: a photo goes protected too", {
                    let media = #"{"type":"media","mime":"image/jpeg","data":"data:image/jpeg;base64,AAAA"}"#
                    guard let p = try? KasiaTransactionBuilder.buildContextualMessagePayload(alias: "abc", message: media, recipientPublicKey: pubB, senderPrivateKey: privA) else { return false }
                    return QuantumSafeCipher.kind(of: Data(base64Encoded: String(String(decoding: p, as: UTF8.self).split(separator: ":").last!)) ?? Data()) == 2
                }())
                store.removeAll(forAccount: addrA); store.removeAll(forAccount: addrB); store.setAccount(nil)
            }

            if let path = env["KACHAT_PQ_VECTORS_OUT"] {
                vectors["xwingDraft"] = "draft-connolly-cfrg-xwing-kem-06"
                vectors["note"] = "recordA0's signatures are randomized: check that it verifies, not its bytes"
                let json = try JSONSerialization.data(withJSONObject: vectors, options: [.prettyPrinted, .sortedKeys])
                try json.write(to: URL(fileURLWithPath: path))
            }
            AppLog.log("%@", "PQTEST result \(passed) of \(tried), bundled \(!QuantumSafeCrypto.usesCryptoKit)")
        } catch {
            AppLog.log("%@", "PQTEST failed: \(error)")
        }
    }
}
#endif
