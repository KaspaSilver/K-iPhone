import Foundation

/// A setup the next text may carry (QUANTUM_SAFE_CHATS.md, section 6): set around a text send's builds
/// (`QuantumSafeSetupOffer.$current.withValue`) when the chat has no key yet and the recipient has a published one. Every
/// build makes a fresh setup (X-Wing's encapsulation is random); after the send went out, `chatKey(sentIn:)` finds the
/// one in the transaction that was sent, and only that one is kept.
final class QuantumSafeSetupOffer: @unchecked Sendable {
    @TaskLocal static var current: QuantumSafeSetupOffer?

    let account: String
    let peer: String
    let record: QuantumSafeKeyRecord
    let selfKey: Data

    private let lock = NSLock()
    private var made: [String: QuantumSafeCipher.ChatKey] = [:]

    init(account: String, peer: String, record: QuantumSafeKeyRecord, selfKey: Data) {
        self.account = account.lowercased()
        self.peer = peer.lowercased()
        self.record = record
        self.selfKey = selfKey
    }

    fileprivate func note(_ chatKey: QuantumSafeCipher.ChatKey) {
        lock.withLock { made[chatKey.convId.hexString] = chatKey }
    }

    /// The chat key of the setup in a sent transaction's payload (`kchat:1:comm:…:<base64>` or a first-contact `dm`).
    func chatKey(sentIn payload: Data) -> QuantumSafeCipher.ChatKey? {
        guard let text = String(data: payload, encoding: .utf8),
              let last = text.split(separator: ":", omittingEmptySubsequences: false).last,
              let blob = Data(base64Encoded: String(last)),
              let setup = QuantumSafeCipher.parseSetup(blob) else { return nil }
        return lock.withLock { made[setup.convId.hexString] }
    }
}

/// Seals what goes to one person the quantum-safe way when it can: with the chat's key, or as a setup when one is offered.
/// Nil: seal it today's way (sending off, no key with them, a note to yourself).
enum QuantumSafeSealing {
    static func seal(_ plaintext: Data, recipientPublicKey: Data, senderPrivateKey: Data?) throws -> Data? {
        guard QuantumSafe.sends, let account = QuantumSafeChatKeyStore.shared.currentAccount,
              let recipient = address(of: recipientPublicKey, like: account), recipient != account else { return nil }
        // once a chat has a key, never back to today's way (section 7). With two (both sides started one), the one
        // they started: they're sure to have it, while ours reached them only if they read our setup
        let known = QuantumSafeChatKeyStore.shared.keys(with: recipient)
        if let chatKey = known.first(where: { $0.initiator == recipient }) ?? known.first {
            return try QuantumSafeCipher.sealMessage(plaintext, chatKey: chatKey, sender: account)
        }
        guard let offer = QuantumSafeSetupOffer.current, offer.account == account, offer.peer == recipient else { return nil }
        let (ciphertext, ssX) = try QuantumSafeKEM.encapsulate(to: offer.record.kemPublicKey)
        let ssEc: Data
        if let senderPrivateKey {
            ssEc = try KasiaCipher.performECDH(privateKey: senderPrivateKey, ephemeralPublicKey: compressed(recipientPublicKey))
        } else {
            // a price, not a send: only the size matters
            ssEc = Data(repeating: 0, count: 32)
        }
        let (blob, chatKey) = try QuantumSafeCipher.makeSetup(plaintext: plaintext, kid: offer.record.kid, ciphertext: ciphertext,
                                                             ssX: ssX, ssEc: ssEc, sender: account, recipient: recipient,
                                                             senderSelfKey: offer.selfKey)
        if senderPrivateKey != nil { offer.note(chatKey) }
        return blob
    }

    /// The chatting address of a 32-byte (x-only) or compressed key, on the account's network.
    private static func address(of publicKey: Data, like account: String) -> String? {
        let xOnly = publicKey.count == 33 ? publicKey.dropFirst() : publicKey
        guard xOnly.count == 32, let hrp = account.split(separator: ":").first else { return nil }
        return KaspaAddress(hrp: String(hrp), type: .pubKey, payload: Data(xOnly)).address.lowercased()
    }

    private static func compressed(_ key: Data) -> Data {
        key.count == 32 ? Data([0x02]) + key : key
    }
}
