import CryptoKit
import Foundation
import KPostQuantum

/// X-Wing and ML-DSA-65 for quantum-safe chats (QUANTUM_SAFE_CHATS.md, section 13.1): CryptoKit on
/// iOS 26 and later, K's own BoringSSL copy (`KPostQuantum`) before that. Every key is its 32-byte
/// seed, and both give the same bytes for the same seed (`QuantumSafeSelfTest`, and the package's
/// own tests against CryptoKit).
enum QuantumSafeCrypto {
    /// Debug builds launched with `KACHAT_PQ_BUNDLED=1` use K's own copy on iOS 26 too, so it's
    /// tested on the simulators here.
    static var usesCryptoKit: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["KACHAT_PQ_BUNDLED"] == "1" { return false }
        #endif
        if #available(iOS 26, macOS 26, *) { return true }
        return false
    }
}

enum QuantumSafeKEM {
    static let publicKeyBytes = 1216
    static let ciphertextBytes = 1120

    static func publicKey(seed: Data) throws -> Data {
        if QuantumSafeCrypto.usesCryptoKit, #available(iOS 26, macOS 26, *) {
            return try XWingMLKEM768X25519.PrivateKey(seedRepresentation: seed, publicKey: nil).publicKey.rawRepresentation
        }
        return try KPQXWing.publicKey(seed: seed)
    }

    /// A fresh shared secret for `publicKey`, and the ciphertext that carries it.
    static func encapsulate(to publicKey: Data) throws -> (ciphertext: Data, sharedSecret: Data) {
        if QuantumSafeCrypto.usesCryptoKit, #available(iOS 26, macOS 26, *) {
            let result = try XWingMLKEM768X25519.PublicKey(rawRepresentation: publicKey).encapsulate()
            return (result.encapsulated, result.sharedSecret.withUnsafeBytes { Data($0) })
        }
        return try KPQXWing.encapsulate(to: publicKey)
    }

    /// The shared secret in `ciphertext`. A tampered ciphertext gives a different secret, never an
    /// error (implicit rejection): the message's tag is what fails.
    static func decapsulate(_ ciphertext: Data, seed: Data) throws -> Data {
        if QuantumSafeCrypto.usesCryptoKit, #available(iOS 26, macOS 26, *) {
            let key = try XWingMLKEM768X25519.PrivateKey(seedRepresentation: seed, publicKey: nil)
            return try key.decapsulate(ciphertext).withUnsafeBytes { Data($0) }
        }
        return try KPQXWing.decapsulate(ciphertext, seed: seed)
    }
}

enum QuantumSafeSigner {
    static let publicKeyBytes = 1952
    static let signatureBytes = 3309

    static func publicKey(seed: Data) throws -> Data {
        if QuantumSafeCrypto.usesCryptoKit, #available(iOS 26, macOS 26, *) {
            return try MLDSA65.PrivateKey(seedRepresentation: seed, publicKey: nil).publicKey.rawRepresentation
        }
        return try KPQMLDSA65.publicKey(seed: seed)
    }

    static func sign(_ message: Data, context: Data, seed: Data) throws -> Data {
        if QuantumSafeCrypto.usesCryptoKit, #available(iOS 26, macOS 26, *) {
            return try MLDSA65.PrivateKey(seedRepresentation: seed, publicKey: nil).signature(for: message, context: context)
        }
        return try KPQMLDSA65.sign(message, context: context, seed: seed)
    }

    static func isValid(_ signature: Data, for message: Data, context: Data, publicKey: Data) -> Bool {
        if QuantumSafeCrypto.usesCryptoKit, #available(iOS 26, macOS 26, *) {
            guard let key = try? MLDSA65.PublicKey(rawRepresentation: publicKey) else { return false }
            return key.isValidSignature(signature, for: message, context: context)
        }
        return KPQMLDSA65.isValid(signature, for: message, context: context, publicKey: publicKey)
    }
}
