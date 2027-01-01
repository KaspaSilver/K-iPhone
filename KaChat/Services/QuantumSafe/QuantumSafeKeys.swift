import CryptoKit
import Foundation

/// Quantum-safe chats' keys (QUANTUM_SAFE_CHATS.md, section 4). Every one comes from the BIP39 seed
/// (the words and passphrase), never from the chatting private key: a quantum computer can work
/// that out from the chatting address, but not the seed.
///
/// ```
/// root      = HKDF-SHA256(ikm = seed64, salt = "kachat-pq-v1",     info = UTF8(chatting address, lowercase))
/// selfKey   = HKDF-SHA256(ikm = root,   salt = "kachat-self-v1",   info = "")
/// kemSeed(k) = HKDF-SHA256(ikm = root,  salt = "kachat-pq-kem-v1", info = u32le(k))
/// sigSeed(k) = HKDF-SHA256(ikm = root,  salt = "kachat-pq-sig-v1", info = u32le(k))
/// ```
///
/// The chatting address keeps two accounts on one seed, and mainnet and testnet (their addresses
/// differ), from sharing a key. Pure: the same bytes on every client (`QuantumSafeSelfTest`).
struct QuantumSafeKeys: Equatable {
    /// The chatting address these keys belong to, lowercase.
    let account: String
    let root: Data

    init(seed: Data, chattingAddress: String) {
        account = chattingAddress.lowercased()
        root = Self.hkdf(seed, salt: "kachat-pq-v1", info: Data(account.utf8))
    }

    /// Seals what only this account reads back (its copy of a chat key, self-stash notes).
    var selfKey: Data { Self.hkdf(root, salt: "kachat-self-v1", info: Data()) }

    /// Seals an exported chat archive (`BackupEnvelope`, version 2).
    var archiveKey: Data { Self.hkdf(root, salt: "kachat-archive-v2", info: Data()) }

    /// X-Wing private key `kid` (its 32-byte seed).
    func kemSeed(kid: UInt32) -> Data { Self.hkdf(root, salt: "kachat-pq-kem-v1", info: Self.u32le(kid)) }

    /// ML-DSA-65 private key `kid` (its 32-byte seed).
    func sigSeed(kid: UInt32) -> Data { Self.hkdf(root, salt: "kachat-pq-sig-v1", info: Self.u32le(kid)) }

    static func hkdf(_ ikm: Data, salt: String, info: Data) -> Data {
        hkdf(ikm, salt: Data(salt.utf8), info: info)
    }

    static func hkdf(_ ikm: Data, salt: Data, info: Data) -> Data {
        HKDF<CryptoKit.SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: salt, info: info, outputByteCount: 32)
            .withUnsafeBytes { Data($0) }
    }

    static func u32le(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }
}
