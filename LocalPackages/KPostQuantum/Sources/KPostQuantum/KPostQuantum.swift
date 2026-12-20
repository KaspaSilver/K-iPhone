import CKPQShims
import Foundation

public enum KPQError: Error {
    case badLength
    case failed
}

/// X-Wing (ML-KEM-768 with X25519, draft-connolly-cfrg-xwing-kem-06), from K's own BoringSSL copy.
/// A private key is its 32-byte seed.
public enum KPQXWing {
    public static let seedBytes = 32
    public static let publicKeyBytes = 1216
    public static let ciphertextBytes = 1120
    public static let sharedSecretBytes = 32

    public static func publicKey(seed: Data) throws -> Data {
        guard seed.count == seedBytes else { throw KPQError.badLength }
        var out = Data(count: publicKeyBytes)
        let ok = out.withUnsafeMutableBytes { o in
            seed.withUnsafeBytes { s in kpq_xwing_public_key(s.bound(), o.bound()) }
        }
        guard ok == 1 else { throw KPQError.failed }
        return out
    }

    /// (ciphertext, shared secret)
    public static func encapsulate(to publicKey: Data) throws -> (ciphertext: Data, sharedSecret: Data) {
        guard publicKey.count == publicKeyBytes else { throw KPQError.badLength }
        var ct = Data(count: ciphertextBytes)
        var ss = Data(count: sharedSecretBytes)
        let ok = ct.withUnsafeMutableBytes { c in
            ss.withUnsafeMutableBytes { s in
                publicKey.withUnsafeBytes { p in kpq_xwing_encap(p.bound(), c.bound(), s.bound()) }
            }
        }
        guard ok == 1 else { throw KPQError.failed }
        return (ct, ss)
    }

    /// Test vectors only: the 64 bytes of randomness given.
    public static func encapsulate(to publicKey: Data, entropy: Data) throws -> (ciphertext: Data, sharedSecret: Data) {
        guard publicKey.count == publicKeyBytes, entropy.count == 64 else { throw KPQError.badLength }
        var ct = Data(count: ciphertextBytes)
        var ss = Data(count: sharedSecretBytes)
        let ok = ct.withUnsafeMutableBytes { c in
            ss.withUnsafeMutableBytes { s in
                publicKey.withUnsafeBytes { p in
                    entropy.withUnsafeBytes { e in kpq_xwing_encap_with_entropy(p.bound(), e.bound(), c.bound(), s.bound()) }
                }
            }
        }
        guard ok == 1 else { throw KPQError.failed }
        return (ct, ss)
    }

    public static func decapsulate(_ ciphertext: Data, seed: Data) throws -> Data {
        guard seed.count == seedBytes, ciphertext.count == ciphertextBytes else { throw KPQError.badLength }
        var ss = Data(count: sharedSecretBytes)
        let ok = ss.withUnsafeMutableBytes { o in
            seed.withUnsafeBytes { s in
                ciphertext.withUnsafeBytes { c in kpq_xwing_decap(s.bound(), c.bound(), o.bound()) }
            }
        }
        guard ok == 1 else { throw KPQError.failed }
        return ss
    }
}

/// ML-DSA-65 (FIPS 204), from K's own BoringSSL copy. A private key is its 32-byte seed. Signing is
/// randomized (hedged): only verification has to agree with other libraries.
public enum KPQMLDSA65 {
    public static let seedBytes = 32
    public static let publicKeyBytes = 1952
    public static let signatureBytes = 3309

    public static func publicKey(seed: Data) throws -> Data {
        guard seed.count == seedBytes else { throw KPQError.badLength }
        var out = Data(count: publicKeyBytes)
        let ok = out.withUnsafeMutableBytes { o in
            seed.withUnsafeBytes { s in kpq_mldsa65_public_key(s.bound(), o.bound()) }
        }
        guard ok == 1 else { throw KPQError.failed }
        return out
    }

    public static func sign(_ message: Data, context: Data, seed: Data) throws -> Data {
        guard seed.count == seedBytes, context.count <= 255 else { throw KPQError.badLength }
        var out = Data(count: signatureBytes)
        let ok = out.withUnsafeMutableBytes { o in
            seed.withUnsafeBytes { s in
                message.withUnsafeBytes { m in
                    context.withUnsafeBytes { c in
                        kpq_mldsa65_sign(s.bound(), m.bound(), message.count, c.bound(), context.count, o.bound())
                    }
                }
            }
        }
        guard ok == 1 else { throw KPQError.failed }
        return out
    }

    public static func isValid(_ signature: Data, for message: Data, context: Data, publicKey: Data) -> Bool {
        guard publicKey.count == publicKeyBytes, context.count <= 255 else { return false }
        return publicKey.withUnsafeBytes { p in
            signature.withUnsafeBytes { sg in
                message.withUnsafeBytes { m in
                    context.withUnsafeBytes { c in
                        kpq_mldsa65_verify(p.bound(), sg.bound(), signature.count, m.bound(), message.count, c.bound(), context.count)
                    }
                }
            }
        } == 1
    }
}

private extension UnsafeRawBufferPointer {
    /// A pointer the C side can read; never nil, so empty Data is fine.
    func bound() -> UnsafePointer<UInt8> {
        guard let base = baseAddress else { return UnsafePointer(bitPattern: 1)! }
        return base.assumingMemoryBound(to: UInt8.self)
    }
}

private extension UnsafeMutableRawBufferPointer {
    func bound() -> UnsafeMutablePointer<UInt8> {
        baseAddress!.assumingMemoryBound(to: UInt8.self)
    }
}
