import CryptoKit
import Foundation

/// An account's published quantum-safe keys (QUANTUM_SAFE_CHATS.md, section 5.1): a self-send from
/// the chatting address, `kchat:1:self_stash:pq_key:` then the record's bytes (raw, as every
/// self-stash note's sealed bytes are; the indexer serves them as hex). Public keys only.
///
/// ```
/// "KPQK" || v = 1 || kid u32le || createdMs u64le || pk (1216, X-Wing) || spk (1952, ML-DSA-65)
///        || sig (64) || qsig (3309) [|| prevQsig (3309), only when kid > 0]
/// m         = "kachat-pq-key-v1" || v || kid u32le || createdMs u64le || pk || spk || UTF8(chatting address, lowercase)
/// sig       = Schnorr(chatting key) over SHA-256(m)
/// qsig      = ML-DSA-65(sigSeed(kid),     m, context "kachat-pq-key-v1")
/// prevQsig  = ML-DSA-65(sigSeed(kid - 1), m, context "kachat-pq-key-change-v1")
/// ```
/// `sig` ties it to the address today; `qsig` and `prevQsig` keep a key change from being forged
/// once Schnorr can be (section 5.3).
struct QuantumSafeKeyRecord: Equatable, Codable {
    static let scope = "pq_key"
    static let version: UInt8 = 1
    static let header = Data("KPQK".utf8)

    let kid: UInt32
    let createdMs: UInt64
    /// X-Wing public key, what others encapsulate to.
    let kemPublicKey: Data
    /// ML-DSA-65 public key.
    let signingPublicKey: Data
    let signature: Data
    let quantumSignature: Data
    let previousQuantumSignature: Data?

    static func message(kid: UInt32, createdMs: UInt64, kemPublicKey: Data, signingPublicKey: Data, address: String) -> Data {
        var m = Data("kachat-pq-key-v1".utf8)
        m.append(version)
        m += QuantumSafeKeys.u32le(kid)
        m += withUnsafeBytes(of: createdMs.littleEndian) { Data($0) }
        m += kemPublicKey
        m += signingPublicKey
        m += Data(address.lowercased().utf8)
        return m
    }

    /// A new record for `keys`' account. `chattingPrivateKey` signs `sig`. Key changes (kid > 0)
    /// are signed by the key before too.
    static func make(keys: QuantumSafeKeys, kid: UInt32, createdMs: UInt64, chattingPrivateKey: Data) throws -> QuantumSafeKeyRecord {
        let pk = try QuantumSafeKEM.publicKey(seed: keys.kemSeed(kid: kid))
        let spk = try QuantumSafeSigner.publicKey(seed: keys.sigSeed(kid: kid))
        let m = message(kid: kid, createdMs: createdMs, kemPublicKey: pk, signingPublicKey: spk, address: keys.account)
        let sig = try GroupCipher.sign(Data(SHA256.hash(data: m)), privateKey: chattingPrivateKey)
        let qsig = try QuantumSafeSigner.sign(m, context: Data("kachat-pq-key-v1".utf8), seed: keys.sigSeed(kid: kid))
        let prev = kid == 0 ? nil
            : try QuantumSafeSigner.sign(m, context: Data("kachat-pq-key-change-v1".utf8), seed: keys.sigSeed(kid: kid - 1))
        return QuantumSafeKeyRecord(kid: kid, createdMs: createdMs, kemPublicKey: pk, signingPublicKey: spk,
                                    signature: sig, quantumSignature: qsig, previousQuantumSignature: prev)
    }

    var encoded: Data {
        var d = Self.header
        d.append(Self.version)
        d += QuantumSafeKeys.u32le(kid)
        d += withUnsafeBytes(of: createdMs.littleEndian) { Data($0) }
        d += kemPublicKey + signingPublicKey + signature + quantumSignature
        if let previousQuantumSignature { d += previousQuantumSignature }
        return d
    }

    /// The whole transaction payload.
    var payload: Data { Data("kchat:1:self_stash:\(Self.scope):".utf8) + encoded }

    /// Parses only; `verify` checks it.
    init?(encoded data: Data) {
        let d = Data(data)
        let fixed = 4 + 1 + 4 + 8 + 1216 + 1952 + 64 + 3309
        guard d.count == fixed || d.count == fixed + 3309, d.prefix(4) == Self.header, d[4] == Self.version else { return nil }
        var at = 5
        func take(_ n: Int) -> Data { defer { at += n }; return Data(d[at..<at + n]) }
        kid = take(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
        createdMs = take(8).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian
        kemPublicKey = take(1216)
        signingPublicKey = take(1952)
        signature = take(64)
        quantumSignature = take(3309)
        previousQuantumSignature = d.count > fixed ? take(3309) : nil
        // a first key has no key before it; a change must carry the old key's signature
        guard (kid == 0) == (previousQuantumSignature == nil) else { return nil }
    }

    /// From the indexer's `stashed_data` (hex of the bytes after the scope).
    init?(stashedHex: String) {
        guard stashedHex.utf8.count < 20_000, let data = Data(hexString: stashedHex) else { return nil }
        self.init(encoded: data)
    }

    init(kid: UInt32, createdMs: UInt64, kemPublicKey: Data, signingPublicKey: Data, signature: Data,
         quantumSignature: Data, previousQuantumSignature: Data?) {
        self.kid = kid
        self.createdMs = createdMs
        self.kemPublicKey = kemPublicKey
        self.signingPublicKey = signingPublicKey
        self.signature = signature
        self.quantumSignature = quantumSignature
        self.previousQuantumSignature = previousQuantumSignature
    }

    /// Both signatures, for `address` (the transaction's sender: a record can't be replayed under
    /// another address). A key change also needs the signing key of the record before it.
    func isValid(for address: String, previousSigningKey: Data? = nil) -> Bool {
        guard let payload = KaspaAddress(address: address)?.payload, payload.count == 32 else { return false }
        let m = Self.message(kid: kid, createdMs: createdMs, kemPublicKey: kemPublicKey, signingPublicKey: signingPublicKey, address: address)
        guard GroupCipher.verify(signature, message: Data(SHA256.hash(data: m)), xOnlyPublicKey: payload),
              QuantumSafeSigner.isValid(quantumSignature, for: m, context: Data("kachat-pq-key-v1".utf8), publicKey: signingPublicKey)
        else { return false }
        guard kid > 0 else { return true }
        guard let previousSigningKey, let previousQuantumSignature else { return false }
        return QuantumSafeSigner.isValid(previousQuantumSignature, for: m, context: Data("kachat-pq-key-change-v1".utf8),
                                         publicKey: previousSigningKey)
    }
}
