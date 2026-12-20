import CryptoKit
import Foundation

/// The sealed bytes of quantum-safe chats (QUANTUM_SAFE_CHATS.md, sections 4.1, 6 and 7). Pure: no
/// keys are looked up here, so every client can check these bytes with the shared vectors
/// (`QuantumSafeSelfTest`).
///
/// Every blob starts with `0xFF 'K' 'Q'` and a type:
/// ```
/// 1 setup     FF4B5101 || kid u32le || ct (1120) || wrapNonce (12) || wrap (32+16) || nonce (12) || body || tag (16)
/// 2 message   FF4B5102 || convId (8) || nonce (12) || body || tag (16)
/// 3 self      FF4B5103 || nonce (12) || body || tag (16)
/// 4 box       FF4B5104 || kid u32le || ct (1120) || nonce (12) || body || tag (16)
/// ```
/// A setup starts a chat's key: the X-Wing ciphertext to the recipient's published key, the chat
/// key sealed for the sender's own devices (`wrap`), and the message itself. After it, every
/// message both ways is type 2, sealed with that direction's key. A box is one message to one person's published key with
/// no chat around it (a group's keys, QUANTUM_SAFE_CHATS.md section 9): only that person's words open it, on any device.
enum QuantumSafeCipher {
    static let magic = Data([0xFF, 0x4B, 0x51])
    static let convIdBytes = 8

    enum Kind: UInt8 {
        case setup = 1
        case message = 2
        case selfSealed = 3
        case box = 4
    }

    enum Failure: Error {
        case malformed
        case cannotOpen
    }

    /// A chat's key, from one setup. A chat can have two (both sides started at once): each message
    /// names its own by `convId`.
    struct ChatKey: Equatable, Codable {
        let convId: Data
        let key: Data
        /// Who sent the setup, and to whom (both lowercase).
        let initiator: String
        let responder: String

        /// The key `sender`'s messages in this chat are sealed with.
        func directionKey(sender: String) -> Data {
            QuantumSafeKeys.hkdf(key, salt: convId, info: Data("kachat-pq-dir-v1".utf8) + Data(sender.lowercased().utf8))
        }

        func peer(of account: String) -> String {
            account.lowercased() == initiator ? responder : initiator
        }
    }

    /// The type a blob claims, or nil when it doesn't start with the magic. A plain (ECIES) message
    /// can start with it by chance, 1 in 16.7 million: a reader that fails to open it as claimed
    /// tries the old way too.
    static func kind(of blob: Data) -> UInt8? {
        guard blob.count >= 4, blob.prefix(3) == magic else { return nil }
        return blob[blob.startIndex + 3]
    }

    static func convId(ciphertext: Data) -> Data {
        Data(SHA256.hash(data: Data("kachat-pq-conv-id-v1".utf8) + ciphertext).prefix(convIdBytes))
    }

    /// `ssX`: the X-Wing shared secret. `ssEc`: today's secp256k1 one (the x-coordinate of the
    /// chatting keys' ECDH, as `KasiaCipher` makes it), so breaking only the new part gains nothing.
    static func chatKey(ssX: Data, ssEc: Data, convId: Data, initiator: String, responder: String) -> ChatKey {
        let a = initiator.lowercased(), b = responder.lowercased()
        let key = QuantumSafeKeys.hkdf(ssX + ssEc, salt: convId,
                                       info: Data("kachat-pq-ck-v1".utf8) + Data(a.utf8) + Data(b.utf8))
        return ChatKey(convId: convId, key: key, initiator: a, responder: b)
    }

    // MARK: - Setup (type 1)

    struct Setup {
        let kid: UInt32
        let ciphertext: Data
        let wrapped: Data   // wrapNonce || wrap || tag
        let sealed: Data    // nonce || body || tag
        var convId: Data { QuantumSafeCipher.convId(ciphertext: ciphertext) }
    }

    static func parseSetup(_ blob: Data) -> Setup? {
        let bytes = Data(blob)
        let wrappedBytes = 12 + 32 + 16
        guard kind(of: bytes) == Kind.setup.rawValue, bytes.count >= 4 + 4 + 1120 + wrappedBytes + 12 + 16 else { return nil }
        var at = 4
        let kid = bytes[at..<at + 4].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
        at += 4
        let ct = bytes[at..<at + 1120]; at += 1120
        let wrapped = bytes[at..<at + wrappedBytes]; at += wrappedBytes
        return Setup(kid: kid, ciphertext: Data(ct), wrapped: Data(wrapped), sealed: Data(bytes[at...]))
    }

    /// The setup blob. `ciphertext` and `ssX` come from encapsulating to the recipient's published
    /// key `kid`; `senderSelfKey` seals the chat key for the sender's own devices. Nonces are random
    /// unless given (test vectors).
    static func makeSetup(plaintext: Data, kid: UInt32, ciphertext: Data, ssX: Data, ssEc: Data,
                          sender: String, recipient: String, senderSelfKey: Data,
                          wrapNonce: Data? = nil, nonce: Data? = nil) throws -> (blob: Data, chatKey: ChatKey) {
        guard ciphertext.count == 1120, ssX.count == 32, ssEc.count == 32, senderSelfKey.count == 32 else { throw Failure.malformed }
        let id = convId(ciphertext: ciphertext)
        let chat = chatKey(ssX: ssX, ssEc: ssEc, convId: id, initiator: sender, responder: recipient)
        let wrapped = try seal(chat.key, key: senderSelfKey, aad: wrapAAD(convId: id, peer: recipient), nonce: wrapNonce)
        let body = try seal(plaintext, key: chat.directionKey(sender: sender), aad: aad(.setup, convId: id), nonce: nonce)
        var blob = magic + Data([Kind.setup.rawValue])
        blob += QuantumSafeKeys.u32le(kid)
        blob += ciphertext
        blob += wrapped
        blob += body
        return (blob, chat)
    }

    /// The recipient opens a setup: `ssX` from decapsulating its ciphertext with the key `kid`
    /// names, `ssEc` from its own chatting key and the sender's.
    static func openSetupAsRecipient(_ setup: Setup, ssX: Data, ssEc: Data, sender: String, recipient: String) throws -> (plaintext: Data, chatKey: ChatKey) {
        let chat = chatKey(ssX: ssX, ssEc: ssEc, convId: setup.convId, initiator: sender, responder: recipient)
        let plaintext = try open(setup.sealed, key: chat.directionKey(sender: sender), aad: aad(.setup, convId: chat.convId))
        return (plaintext, chat)
    }

    /// The sender's own devices (and a restored seed) open a setup they sent: the chat key from its
    /// wrap. X-Wing's encapsulation is random, so the wrap is the only way back to it.
    static func openSetupAsSender(_ setup: Setup, selfKey: Data, sender: String, recipient: String) throws -> (plaintext: Data, chatKey: ChatKey) {
        let id = setup.convId
        let key = try open(setup.wrapped, key: selfKey, aad: wrapAAD(convId: id, peer: recipient))
        guard key.count == 32 else { throw Failure.cannotOpen }
        let chat = ChatKey(convId: id, key: key, initiator: sender.lowercased(), responder: recipient.lowercased())
        let plaintext = try open(setup.sealed, key: chat.directionKey(sender: sender), aad: aad(.setup, convId: id))
        return (plaintext, chat)
    }

    /// A setup's message, with its chat key already known (learned before, here or from the sender's copy).
    static func openSetupBody(_ setup: Setup, chatKey: ChatKey) throws -> Data {
        guard chatKey.convId == setup.convId else { throw Failure.malformed }
        return try open(setup.sealed, key: chatKey.directionKey(sender: chatKey.initiator), aad: aad(.setup, convId: chatKey.convId))
    }

    // MARK: - Message (type 2)

    static func sealMessage(_ plaintext: Data, chatKey: ChatKey, sender: String, nonce: Data? = nil) throws -> Data {
        let body = try seal(plaintext, key: chatKey.directionKey(sender: sender), aad: aad(.message, convId: chatKey.convId), nonce: nonce)
        return magic + Data([Kind.message.rawValue]) + chatKey.convId + body
    }

    /// The chat a type-2 blob names, to find its key.
    static func messageConvId(_ blob: Data) -> Data? {
        let bytes = Data(blob)
        guard kind(of: bytes) == Kind.message.rawValue, bytes.count >= 4 + convIdBytes + 12 + 16 else { return nil }
        return bytes[4..<4 + convIdBytes]
    }

    static func openMessage(_ blob: Data, chatKey: ChatKey, sender: String) throws -> Data {
        let bytes = Data(blob)
        guard let id = messageConvId(bytes), id == chatKey.convId else { throw Failure.malformed }
        return try open(bytes[(4 + convIdBytes)...], key: chatKey.directionKey(sender: sender), aad: aad(.message, convId: id))
    }

    // MARK: - Self-sealed (type 3)

    static func sealSelf(_ plaintext: Data, selfKey: Data, nonce: Data? = nil) throws -> Data {
        let header = magic + Data([Kind.selfSealed.rawValue])
        return header + (try seal(plaintext, key: selfKey, aad: header, nonce: nonce))
    }

    static func openSelf(_ blob: Data, selfKey: Data) throws -> Data {
        let bytes = Data(blob)
        guard kind(of: bytes) == Kind.selfSealed.rawValue, bytes.count >= 4 + 12 + 16 else { throw Failure.malformed }
        return try open(bytes[4...], key: selfKey, aad: bytes.prefix(4))
    }

    // MARK: - Box (type 4)

    struct Box {
        let kid: UInt32
        let ciphertext: Data
        let sealed: Data    // nonce || body || tag
        /// What the body's seal covers: the header and the X-Wing ciphertext.
        let header: Data
    }

    static func parseBox(_ blob: Data) -> Box? {
        let bytes = Data(blob)
        guard kind(of: bytes) == Kind.box.rawValue, bytes.count >= 4 + 4 + 1120 + 12 + 16 else { return nil }
        let kid = bytes[4..<8].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
        return Box(kid: kid, ciphertext: Data(bytes[8..<1128]), sealed: Data(bytes[1128...]), header: Data(bytes.prefix(1128)))
    }

    /// The key a box's body is sealed with: from the X-Wing secret alone (X-Wing is X25519 and ML-KEM together already),
    /// bound to whom it's for.
    static func boxKey(ssX: Data, recipient: String) -> Data {
        QuantumSafeKeys.hkdf(ssX, salt: Data("kachat-pq-box-v1".utf8), info: Data(recipient.lowercased().utf8))
    }

    /// `ciphertext` and `ssX` from encapsulating to the recipient's published key `kid`.
    static func sealBox(_ plaintext: Data, kid: UInt32, ciphertext: Data, ssX: Data, recipient: String, nonce: Data? = nil) throws -> Data {
        guard ciphertext.count == 1120, ssX.count == 32 else { throw Failure.malformed }
        let header = magic + Data([Kind.box.rawValue]) + QuantumSafeKeys.u32le(kid) + ciphertext
        return header + (try seal(plaintext, key: boxKey(ssX: ssX, recipient: recipient), aad: header, nonce: nonce))
    }

    /// `ssX` from decapsulating the box's ciphertext with the key its `kid` names.
    static func openBox(_ box: Box, ssX: Data, recipient: String) throws -> Data {
        try open(box.sealed, key: boxKey(ssX: ssX, recipient: recipient), aad: box.header)
    }

    // MARK: - ChaCha20-Poly1305

    private static func aad(_ kind: Kind, convId: Data) -> Data {
        magic + Data([kind.rawValue]) + convId
    }

    private static func wrapAAD(convId: Data, peer: String) -> Data {
        Data("kachat-pq-wrap-v1".utf8) + convId + Data(peer.lowercased().utf8)
    }

    /// nonce (12) || ciphertext || tag (16)
    private static func seal(_ plaintext: Data, key: Data, aad: Data, nonce: Data?) throws -> Data {
        let n = try nonce.map { try ChaChaPoly.Nonce(data: $0) } ?? ChaChaPoly.Nonce()
        return try ChaChaPoly.seal(plaintext, using: SymmetricKey(data: key), nonce: n, authenticating: aad).combined
    }

    private static func open(_ combined: Data, key: Data, aad: Data) throws -> Data {
        do {
            let box = try ChaChaPoly.SealedBox(combined: Data(combined))
            return try ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: aad)
        } catch {
            throw Failure.cannotOpen
        }
    }
}
