import CryptoKit
import Foundation

/// The push extension's reader for quantum-safe private messages (the app's `QuantumSafeCipher`, QUANTUM_SAFE_CHATS.md
/// section 7): a protected message (type 2) opens with its chat's key, which the app keeps in the Keychain
/// (`kachat_pq_chats.<device id>.<account>`, `QuantumSafeChatKeyStore`). A setup (type 1) needs the account's words,
/// which the extension never has: its banner says "New message" until the app opens it. Must match the app byte for byte.
enum NotificationQuantumSafe {
    static let magic = Data([0xFF, 0x4B, 0x51])

    /// The app's saved `QuantumSafeChatKeyStore.Entry`, the parts the extension needs.
    struct ChatKey: Decodable {
        let convId: Data
        let key: Data
        let initiator: String
        let responder: String
    }

    private struct Entry: Decodable {
        let chatKey: ChatKey?
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            chatKey = try? container.decode(ChatKey.self, forKey: .chatKey)
        }
        enum CodingKeys: String, CodingKey { case chatKey }
    }

    enum Read {
        /// Not a quantum-safe blob: read it the old way.
        case notQuantumSafe
        case message(Data)
        /// Quantum-safe, but not openable here (a setup, or a chat key the app hasn't learned): no ECIES try, whose
        /// failure would read as "not for this account" and silence the push.
        case unreadable
    }

    static func decodeChatKeys(_ data: Data) -> [ChatKey] {
        ((try? JSONDecoder().decode([Entry].self, from: data)) ?? []).compactMap(\.chatKey)
    }

    /// `sender`: who the push says it's from. The chat's bytes copied off the chain and sent again by somebody else aren't
    /// theirs (audit 2026-12-28 M8).
    static func open(_ sealed: Data, account: String, sender: String?, chatKeys: [ChatKey]) -> Read {
        let bytes = Data(sealed)
        guard bytes.count >= 4, bytes.prefix(3) == magic else { return .notQuantumSafe }
        guard bytes[3] == 2, bytes.count >= 4 + 8 + 12 + 16 else { return .unreadable }
        let convId = bytes[4..<12]
        guard let chat = chatKeys.first(where: { $0.convId == convId }) else { return .unreadable }
        let me = account.lowercased()
        let peer = me == chat.initiator ? chat.responder : chat.initiator
        if let from = sender?.lowercased(), !from.isEmpty, from != peer, from != me { return .unreadable }
        let aad = magic + Data([2]) + convId
        guard let box = try? ChaChaPoly.SealedBox(combined: bytes[12...]) else { return .unreadable }
        for sender in [peer, me] {
            let dirKey = HKDF<CryptoKit.SHA256>.deriveKey(
                inputKeyMaterial: SymmetricKey(data: chat.key), salt: convId,
                info: Data("kachat-pq-dir-v1".utf8) + Data(sender.utf8), outputByteCount: 32)
            if let plain = try? ChaChaPoly.open(box, using: dirKey, authenticating: aad) { return .message(plain) }
        }
        return .unreadable
    }
}
