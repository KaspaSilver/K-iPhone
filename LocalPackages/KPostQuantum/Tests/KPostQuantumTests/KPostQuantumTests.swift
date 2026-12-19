import CryptoKit
import Foundation
import KPostQuantum
import XCTest

/// K's BoringSSL copy against CryptoKit (macOS 26): the same public keys from the same seeds, and
/// each side opens the other's encapsulations and checks the other's signatures.
final class KPostQuantumTests: XCTestCase {
    private func seed(_ byte: UInt8) -> Data { Data((0..<32).map { UInt8(truncatingIfNeeded: Int($0) &* 7 &+ Int(byte)) }) }

    func testXWingRoundTrip() throws {
        let s = seed(1)
        let pk = try KPQXWing.publicKey(seed: s)
        let (ct, ss) = try KPQXWing.encapsulate(to: pk)
        XCTAssertEqual(try KPQXWing.decapsulate(ct, seed: s), ss)
        var bad = ct; bad[0] ^= 1
        XCTAssertNotEqual(try KPQXWing.decapsulate(bad, seed: s), ss)
    }

    func testMLDSARoundTrip() throws {
        let s = seed(2)
        let pk = try KPQMLDSA65.publicKey(seed: s)
        let msg = Data("hello".utf8), ctx = Data("K".utf8)
        let sig = try KPQMLDSA65.sign(msg, context: ctx, seed: s)
        XCTAssertTrue(KPQMLDSA65.isValid(sig, for: msg, context: ctx, publicKey: pk))
        XCTAssertFalse(KPQMLDSA65.isValid(sig, for: Data("hellp".utf8), context: ctx, publicKey: pk))
        XCTAssertFalse(KPQMLDSA65.isValid(sig, for: msg, context: Data("L".utf8), publicKey: pk))
    }

    func testAgainstCryptoKit() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("needs macOS 26") }
        let s = seed(3)
        let ck = try XWingMLKEM768X25519.PrivateKey(seedRepresentation: s, publicKey: nil)
        XCTAssertEqual(ck.publicKey.rawRepresentation, try KPQXWing.publicKey(seed: s))
        let mine = try KPQXWing.encapsulate(to: ck.publicKey.rawRepresentation)
        let opened = try ck.decapsulate(mine.ciphertext)
        XCTAssertEqual(opened.withUnsafeBytes { Data($0) }, mine.sharedSecret)
        let theirs = try ck.publicKey.encapsulate()
        XCTAssertEqual(try KPQXWing.decapsulate(theirs.encapsulated, seed: s), theirs.sharedSecret.withUnsafeBytes { Data($0) })

        let d = try MLDSA65.PrivateKey(seedRepresentation: s, publicKey: nil)
        XCTAssertEqual(d.publicKey.rawRepresentation, try KPQMLDSA65.publicKey(seed: s))
        let msg = Data("kachat".utf8), ctx = Data("kachat-pq-key-v1".utf8)
        let ckSig = try d.signature(for: msg, context: ctx)
        XCTAssertTrue(KPQMLDSA65.isValid(ckSig, for: msg, context: ctx, publicKey: d.publicKey.rawRepresentation))
        let mySig = try KPQMLDSA65.sign(msg, context: ctx, seed: s)
        XCTAssertTrue(d.publicKey.isValidSignature(mySig, for: msg, context: ctx))
    }
}
