import Foundation
import CryptoKit

/// SeedQR, the seed-as-a-QR-code format KasSigner reads and shows (SeedSigner's spec; owner, 2026-12-15):
/// - Standard: each word's BIP39 index as four digits, 48 digits for 12 words, 96 for 24 (QR numeric mode).
/// - Compact: the seed's entropy as raw bytes, 16 or 32 (QR byte mode).
/// - KasSigner's Plain Text QR: the words, lower case, a space between each.
/// K shows the Standard one: KasSigner always loads it, where about one 24-word Compact code in 266,000 has the
/// shape of a v1.0.7 frame and never loads (KasSigner ui/camera.rs, `SEED_HINT`). Reading takes all three.
/// The passphrase is never in a SeedQR. Pure: tested by scripts/test_seedqr.swift against KasSigner's
/// spec/vectors/v107/seedqr.
enum SeedQR {
    /// The Standard SeedQR's digits, or nil when a word isn't on the list or the count isn't 12 or 24.
    static func standard(_ words: [String], wordList: [String]) -> String? {
        guard let indices = indices(words, wordList: wordList), isValid(indices) else { return nil }
        return indices.map { String(format: "%04d", $0) }.joined()
    }

    /// The words of whatever seed code was scanned: its text (Standard digits, or Plain Text words) or its raw
    /// byte-mode payload (Compact). Nil when it isn't a valid 12 or 24-word seed.
    static func words(scannedText: String?, payload: Data?, wordList: [String]) -> [String]? {
        if let text = scannedText?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if let words = words(fromStandard: text, wordList: wordList) { return words }
            if let words = words(fromPlainText: text, wordList: wordList) { return words }
        }
        if let payload, let words = words(fromCompact: payload, wordList: wordList) { return words }
        return nil
    }

    static func words(fromStandard text: String, wordList: [String]) -> [String]? {
        let digits = Array(text.utf8)
        guard digits.count == 48 || digits.count == 96, digits.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        var indices: [Int] = []
        for start in stride(from: 0, to: digits.count, by: 4) {
            let index = digits[start..<start + 4].reduce(0) { $0 * 10 + Int($1 - 0x30) }
            guard index < 2048 else { return nil }
            indices.append(index)
        }
        guard wordList.count == 2048, isValid(indices) else { return nil }
        return indices.map { wordList[$0] }
    }

    static func words(fromCompact data: Data, wordList: [String]) -> [String]? {
        guard data.count == 16 || data.count == 32, wordList.count == 2048 else { return nil }
        // any sixteen letters are some seed's bytes, so plain text is no seed: a real one is all printable once in millions (audit
        // 2026-12-17 R4)
        guard !data.allSatisfy({ (0x20...0x7e).contains($0) }) else { return nil }
        let entropy = [UInt8](data)
        let checksumBits = data.count / 4
        let checksum = Array(SHA256.hash(data: data))[0] >> (8 - checksumBits)
        var bits: [Int] = []
        for byte in entropy { for b in (0..<8).reversed() { bits.append(Int(byte >> b) & 1) } }
        for b in (0..<checksumBits).reversed() { bits.append(Int(checksum >> b) & 1) }
        let count = bits.count / 11
        return (0..<count).map { i in wordList[bits[i * 11..<i * 11 + 11].reduce(0) { $0 << 1 | $1 }] }
    }

    static func words(fromPlainText text: String, wordList: [String]) -> [String]? {
        let words = text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard let indices = indices(words, wordList: wordList), isValid(indices) else { return nil }
        return words
    }

    private static func indices(_ words: [String], wordList: [String]) -> [Int]? {
        guard words.count == 12 || words.count == 24, wordList.count == 2048 else { return nil }
        var lookup: [String: Int] = [:]
        for (i, word) in wordList.enumerated() { lookup[word] = i }
        var out: [Int] = []
        for word in words {
            guard let index = lookup[word.lowercased()] else { return nil }
            out.append(index)
        }
        return out
    }

    /// 12 or 24 indices whose last bits are the BIP39 checksum of the rest.
    private static func isValid(_ indices: [Int]) -> Bool {
        guard indices.count == 12 || indices.count == 24 else { return false }
        var bits: [Int] = []
        for index in indices { for b in (0..<11).reversed() { bits.append((index >> b) & 1) } }
        let entropyBytes = indices.count / 3 * 4
        let checksumBits = indices.count / 3
        var entropy = [UInt8](repeating: 0, count: entropyBytes)
        for i in 0..<entropyBytes * 8 where bits[i] == 1 { entropy[i / 8] |= UInt8(1 << (7 - i % 8)) }
        let expected = Int(Array(SHA256.hash(data: Data(entropy)))[0] >> (8 - checksumBits))
        let actual = bits[(entropyBytes * 8)...].reduce(0) { $0 << 1 | $1 }
        return expected == actual
    }
}
