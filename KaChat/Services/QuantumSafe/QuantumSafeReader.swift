import Foundation

/// Opens quantum-safe sealed bytes (QUANTUM_SAFE_CHATS.md, section 7.1) wherever a private message, payment memo or note
/// is opened: anything that isn't one of its types goes on to today's ECIES. Runs off the main thread; what it needs from
/// the main actor comes in its `Context`.
enum QuantumSafeReader {
    struct Context: Sendable {
        /// This account's chatting address, lowercase.
        let account: String
        let keys: QuantumSafeKeys
        /// The chatting private key: today's half of a setup's chat key.
        let privateKey: Data
        /// The other side of the chat, when the caller knows it: a setup can't be opened without it, unless this phone
        /// already learned its chat key.
        let counterpart: String?
    }

    enum Outcome {
        /// Not one of the quantum-safe types (or not openable as one): try today's way.
        case notQuantumSafe
        case opened(Data)
        /// A message whose chat key this phone hasn't learned yet: its setup hasn't been read here.
        case waiting
    }

    static func open(_ sealed: Data, context: Context?) -> Outcome {
        guard let kind = QuantumSafeCipher.kind(of: sealed) else { return .notQuantumSafe }
        guard let context else {
            // a protected message with no keys at hand (wallet-only, signed out): never "today's way" by mistake, but
            // a plain message that happens to start with the magic still gets its try
            return .notQuantumSafe
        }
        // Notes to yourself and boxes are never a message from somebody else: one copied off the chain and sent back opened as
        // theirs (audit 2027-01-01).
        if let counterpart = context.counterpart, !counterpart.isEmpty, counterpart.lowercased() != context.account.lowercased(),
           kind == QuantumSafeCipher.Kind.selfSealed.rawValue || kind == QuantumSafeCipher.Kind.box.rawValue { return .notQuantumSafe }
        switch kind {
        case QuantumSafeCipher.Kind.message.rawValue:
            return openMessage(sealed, context: context)
        case QuantumSafeCipher.Kind.setup.rawValue:
            return openSetup(sealed, context: context)
        case QuantumSafeCipher.Kind.selfSealed.rawValue:
            guard let plain = try? QuantumSafeCipher.openSelf(sealed, selfKey: context.keys.selfKey) else { return .notQuantumSafe }
            return .opened(plain)
        case QuantumSafeCipher.Kind.box.rawValue:
            guard let box = QuantumSafeCipher.parseBox(sealed),
                  let ssX = try? QuantumSafeKEM.decapsulate(box.ciphertext, seed: context.keys.kemSeed(kid: box.kid)),
                  let plain = try? QuantumSafeCipher.openBox(box, ssX: ssX, recipient: context.account) else { return .notQuantumSafe }
            return .opened(plain)
        default:
            return .notQuantumSafe
        }
    }

    private static func openMessage(_ sealed: Data, context: Context) -> Outcome {
        guard let convId = QuantumSafeCipher.messageConvId(sealed) else { return .notQuantumSafe }
        guard let chatKey = QuantumSafeChatKeyStore.shared.key(convId: convId) else {
            QuantumSafeChatKeyStore.shared.noteWaiting(convId: convId)
            return .waiting
        }
        guard isFrom(context.counterpart, chatKey, account: context.account) else { return .notQuantumSafe }
        // from the other side, or one of this account's own sends read back
        for sender in [chatKey.peer(of: context.account), context.account] {
            if let plain = try? QuantumSafeCipher.openMessage(sealed, chatKey: chatKey, sender: sender) { return .opened(plain) }
        }
        return .notQuantumSafe
    }

    /// The chat key is this chat's: sealed bytes copied off the chain and sent again by somebody else opened as theirs (audit
    /// 2026-12-28 M8). With no other side known, the key alone says whose it is.
    private static func isFrom(_ counterpart: String?, _ chatKey: QuantumSafeCipher.ChatKey, account: String) -> Bool {
        guard let counterpart, !counterpart.isEmpty else { return true }
        return chatKey.peer(of: account) == counterpart.lowercased()
    }

    private static func openSetup(_ sealed: Data, context: Context) -> Outcome {
        guard let setup = QuantumSafeCipher.parseSetup(sealed) else { return .notQuantumSafe }
        let account = context.account
        // already learned (an earlier read, the other device's copy): no X-Wing needed
        if let known = QuantumSafeChatKeyStore.shared.key(convId: setup.convId), isFrom(context.counterpart, known, account: account),
           let plain = try? QuantumSafeCipher.openSetupBody(setup, chatKey: known) {
            return .opened(plain)
        }
        guard let counterpart = context.counterpart?.lowercased(), counterpart != account else { return .notQuantumSafe }
        // sent to this account: X-Wing with its key `kid`, and today's ECDH with the sender's chatting key
        if let peerKey = KaspaAddress.publicKey(from: counterpart),
           let ssX = try? QuantumSafeKEM.decapsulate(setup.ciphertext, seed: context.keys.kemSeed(kid: setup.kid)),
           let ssEc = try? KasiaCipher.performECDH(privateKey: context.privateKey, ephemeralPublicKey: compressed(peerKey)),
           let opened = try? QuantumSafeCipher.openSetupAsRecipient(setup, ssX: ssX, ssEc: ssEc, sender: counterpart, recipient: account) {
            QuantumSafeChatKeyStore.shared.add(opened.chatKey)
            return .opened(opened.plaintext)
        }
        // sent by this account, from another of its devices or before a restore: the chat key from its own copy
        if let opened = try? QuantumSafeCipher.openSetupAsSender(setup, selfKey: context.keys.selfKey, sender: account, recipient: counterpart) {
            QuantumSafeChatKeyStore.shared.add(opened.chatKey)
            return .opened(opened.plaintext)
        }
        return .notQuantumSafe
    }

    /// A Kaspa address's x-only key as the compressed key `KasiaCipher`'s ECDH takes (either parity gives the same
    /// x-coordinate).
    private static func compressed(_ key: Data) -> Data {
        key.count == 32 ? Data([0x02]) + key : key
    }
}
