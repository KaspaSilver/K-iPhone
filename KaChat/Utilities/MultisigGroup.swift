import Foundation
import CryptoKit

// KasSigner multisig (Cold Storage, owner 2026-12-03): Kaspa's 45' scheme as rusty-kaspa's wallet and
// KasSigner v1.1 make it (KasSigner repo: crates/kassigner-kaspa/src/multisig.rs, descriptor.rs, group.rs;
// its own test data is what `MultisigSelfTest` checks). Only public keys here: every signature is made on a
// KasSigner.

/// Where one address of a group is: whose branch, receive (0) or change (1), and its number.
struct MultisigPlace: Codable, Hashable {
    var cosigner: UInt32
    var chain: UInt32
    var index: UInt32

    static let receive: UInt32 = 0
    static let change: UInt32 = 1
    /// What its name and hiding are saved under.
    var key: String { "\(cosigner)/\(chain)/\(index)" }
}

/// M of N cosigner keys (`m/45'/111111'/0'`). The keys are kept in cosigner order: their base58 texts
/// sorted by bytes, so every unit and wallet holding the same keys builds the same addresses, and a key's
/// place in that order is its cosigner number and its place in every script.
struct MultisigGroup: Codable, Hashable {
    let required: Int
    /// In cosigner order.
    let kpubs: [String]

    /// The most a KasSigner signs.
    static let maxKeys = 5
    static let descriptorPrefix = "multi_hd45("

    enum GroupError: LocalizedError, Equatable {
        case notADescriptor
        case badKey
        case notACosignerKey
        case repeatedKey
        case keyCount
        case threshold

        var errorDescription: String? {
            switch self {
            case .notADescriptor:
                return AppLocalization.string("That isn't a KasSigner multisig descriptor.")
            case .badKey:
                return AppLocalization.string("That isn't a multisig kpub from KasSigner.")
            case .notACosignerKey:
                return AppLocalization.string("That's a watch-only kpub, not a multisig one. A wallet made with it could never be spent. On KasSigner, choose kpub Multisig QR.")
            case .repeatedKey:
                return AppLocalization.string("That key is already in this wallet.")
            case .keyCount:
                return AppLocalization.string("A multisig wallet takes 2 to 5 keys.")
            case .threshold:
                return AppLocalization.string("The signatures needed must be between 1 and the number of keys.")
            }
        }
    }

    init(required: Int, kpubs: [String]) throws {
        guard (2...Self.maxKeys).contains(kpubs.count) else { throw GroupError.keyCount }
        guard (1...kpubs.count).contains(required) else { throw GroupError.threshold }
        // a key text has one length, so sorting the texts sorts the encoded bytes
        let sorted = kpubs.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        var seen = Set<Data>()
        for text in sorted {
            guard let key = KaspaExtendedPublicKey(kpubString: text), key.depth == 3,
                  (try? key.deriveChild(index: 0)) != nil else { throw GroupError.badKey }
            // by its public key, whatever its text says: the holder of a key twice in a group could not
            // tell which place is theirs
            guard seen.insert(key.pubkey).inserted else { throw GroupError.repeatedKey }
        }
        self.required = required
        self.kpubs = sorted
    }

    /// `multi_hd45(M,<kpub>,...)`, with or without KasSigner's `#` line above it. The written order means
    /// nothing.
    init(descriptor text: String) throws {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("\u{FEFF}") { body.removeFirst() }
        if body.hasPrefix("#") {
            guard let end = body.firstIndex(where: \.isNewline) else { throw GroupError.notADescriptor }
            body = String(body[body.index(after: end)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard body.hasPrefix(Self.descriptorPrefix), body.hasSuffix(")") else { throw GroupError.notADescriptor }
        let parts = body.dropFirst(Self.descriptorPrefix.count).dropLast().split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard let first = parts.first, !first.isEmpty, first.allSatisfy({ "0123456789".contains($0) }), !first.hasPrefix("0"),
              let required = Int(first) else { throw GroupError.notADescriptor }
        try self.init(required: required, kpubs: Array(parts.dropFirst()))
    }

    private enum CodingKeys: String, CodingKey { case required, kpubs }

    /// Saved groups are checked again as they're read: a changed key would be another wallet.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(required: values.decode(Int.self, forKey: .required), kpubs: values.decode([String].self, forKey: .kpubs))
    }

    var total: Int { kpubs.count }
    /// "2 of 3"
    var title: String {
        String(format: AppLocalization.string("%lld of %lld"), locale: AppLocalization.locale, Int64(required), Int64(total))
    }

    /// The whole group in one line: what every cosigner keeps, and what a KasSigner loads to check change.
    var descriptor: String { "\(Self.descriptorPrefix)\(required),\(kpubs.joined(separator: ",")))" }

    func position(of kpub: String) -> Int? { kpubs.firstIndex(of: kpub) }

    /// `OP_M <key>... OP_N OP_CHECKMULTISIG`, the keys in cosigner order, each derived at `place`.
    func redeem(at place: MultisigPlace) throws -> Data {
        let keys = try MultisigKeyCache.shared.keys(of: self, at: place)
        var script = Data([0x50 + UInt8(required)])
        for key in keys {
            script.append(0x20)
            script.append(key)
        }
        script.append(0x50 + UInt8(keys.count))
        script.append(0xAE)
        return script
    }

    /// The x-only keys of `place`, in cosigner order: what its signatures are checked against.
    func keys(at place: MultisigPlace) throws -> [Data] { try MultisigKeyCache.shared.keys(of: self, at: place) }

    /// `OP_BLAKE2B <hash> OP_EQUAL`.
    func lockingScript(at place: MultisigPlace) throws -> Data {
        KachatNames.Codec.p2shScript(try redeem(at: place))
    }

    /// Mainnet only: a KasSigner signs for no other network.
    func address(at place: MultisigPlace) throws -> String {
        KaspaAddress(hrp: "kaspa", type: .scriptHash, payload: KachatNames.blake2b256(try redeem(at: place))).address
    }

    /// Bytes a redeem script of this group takes.
    var redeemLength: Int { 3 + 33 * total }
    /// A signed input's script: the signatures, then the redeem script pushed.
    var signatureScriptLength: Int {
        required * 66 + (redeemLength <= 75 ? 1 : (redeemLength <= 255 ? 2 : 3)) + redeemLength
    }
}

/// Each group's keys worked down to every branch's two chains, once a launch: an address after that is one
/// step per key.
final class MultisigKeyCache: @unchecked Sendable {
    static let shared = MultisigKeyCache()

    private struct Branch: Hashable {
        let group: MultisigGroup
        let cosigner: UInt32
        let chain: UInt32
    }

    private let lock = NSLock()
    private var branches: [Branch: [KaspaExtendedPublicKey]] = [:]
    private var derived: [Branch: [UInt32: [Data]]] = [:]

    func keys(of group: MultisigGroup, at place: MultisigPlace) throws -> [Data] {
        let branch = Branch(group: group, cosigner: place.cosigner, chain: place.chain)
        lock.lock()
        let known = derived[branch]?[place.index]
        let parents = branches[branch]
        lock.unlock()
        if let known { return known }

        let chainKeys = try parents ?? group.kpubs.map { text in
            guard let key = KaspaExtendedPublicKey(kpubString: text) else { throw MultisigGroup.GroupError.badKey }
            return try key.deriveChild(index: place.cosigner).deriveChild(index: place.chain)
        }
        let keys = try chainKeys.map { Data(try $0.deriveChild(index: place.index).xOnlyPubKey) }
        lock.lock()
        branches[branch] = chainKeys
        derived[branch, default: [:]][place.index] = keys
        lock.unlock()
        return keys
    }
}

/// What a KasSigner (or another K) hands over while a multisig wallet is being made.
enum MultisigImport {
    /// A cosigner's key. `marked`: it came with its path (`[fingerprint/45'/111111'/0']kpub...`, a unit's
    /// `.K45` file), so it's certainly a multisig one. A bare kpub is the same 111 characters as a
    /// watch-only (`44'`) one: only the person knows which screen it was read from.
    case key(kpub: String, marked: Bool)
    case group(MultisigGroup)

    private static let cosignerPath = "/45'/111111'/0']"

    static func read(_ data: Data) -> Result<MultisigImport, MultisigGroup.GroupError> {
        // a kpub's raw form: what one KasSigner shows another
        if data.count == 79, data.first == 0x01, Array(data.dropFirst().prefix(4)) == [0x03, 0x8f, 0x33, 0x2e] {
            return key(checked(Data(data.dropFirst())), marked: false)
        }
        guard let text = String(data: data, encoding: .utf8) else { return .failure(.badKey) }
        // A scanned code is a whole key or a whole wallet, nothing else: one frame of a wallet's code, or one cut short,
        // holds keys too, and was read as one.
        let code = text.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
            .joined().filter { !$0.isWhitespace }
        guard code.hasPrefix(MultisigGroup.descriptorPrefix) ? code.hasSuffix(")") : MultisigText.keys(in: code) == [code] else {
            return .failure(code.contains(MultisigGroup.descriptorPrefix) ? .notADescriptor : .badKey)
        }
        return read(code)
    }

    /// Read wherever it stands in the text: pasted from a chat it may have words around it.
    static func read(_ raw: String) -> Result<MultisigImport, MultisigGroup.GroupError> {
        let text = MultisigText.code(in: raw)
        // a wallet's code cut short is no key: its first key isn't the wallet
        if text.hasPrefix(MultisigGroup.descriptorPrefix) || (MultisigText.straight(raw).contains(MultisigGroup.descriptorPrefix) && !text.hasPrefix(MultisigGroup.descriptorPrefix)) {
            do { return .success(.group(try MultisigGroup(descriptor: text))) } catch {
                return .failure(error as? MultisigGroup.GroupError ?? .notADescriptor)
            }
        }
        if text.hasPrefix("[") {
            let fingerprint = text.dropFirst().prefix(8)
            let rest = text.dropFirst(9)
            guard fingerprint.count == 8, fingerprint.allSatisfy(\.isHexDigit) else { return .failure(.badKey) }
            guard rest.hasPrefix(cosignerPath) else {
                return .failure(rest.hasPrefix("/44'") ? .notACosignerKey : .badKey)
            }
            return key(String(rest.dropFirst(cosignerPath.count)), marked: true)
        }
        if text.hasPrefix("kpub") { return key(text, marked: false) }
        if text.contains(MultisigGroup.descriptorPrefix) {
            do { return .success(.group(try MultisigGroup(descriptor: text))) } catch {
                return .failure(error as? MultisigGroup.GroupError ?? .notADescriptor)
            }
        }
        return .failure(.badKey)
    }

    private static func key(_ text: String, marked: Bool) -> Result<MultisigImport, MultisigGroup.GroupError> {
        guard let key = KaspaExtendedPublicKey(kpubString: text), key.depth == 3,
              (try? key.deriveChild(index: 0)) != nil else { return .failure(.badKey) }
        return .success(.key(kpub: text, marked: marked))
    }

    /// Base58Check of a key's 78 bytes: its text.
    private static func checked(_ body: Data) -> String {
        let sum = Data(SHA256.hash(data: Data(SHA256.hash(data: body)))).prefix(4)
        return Base58.encode(body + sum)
    }
}

/// What multisig's Copy buttons put on the clipboard and its Paste buttons read: ordinary text for any chat,
/// group or note (owner, 2026-12-03: no chat integration, only copy and paste). A `#` line on top says what it
/// is; KasSigner's own files start with one too, and readers skip it. Nothing pasted is trusted:
/// `MultisigGroup` and `MultisigTransaction` check all of it.
enum MultisigText {
    /// The key with the path that makes it a multisig one. Its seed's fingerprint isn't known here: zeros.
    static func key(_ kpub: String) -> String {
        "# \(AppLocalization.string("Multisig key"))\n[00000000/45'/111111'/0']\(kpub)"
    }

    static func wallet(_ group: MultisigGroup) -> String {
        "# \(AppLocalization.string("Multisig wallet")), \(group.title)\n\(group.descriptor)"
    }

    /// The transaction with the signatures so far, in base64: a third shorter than hex.
    static func request(_ kspt: Data, signatures: Int, of group: MultisigGroup) -> String {
        let progress = String(format: AppLocalization.string("%lld of %lld signatures"), locale: AppLocalization.locale,
                              Int64(min(signatures, group.required)), Int64(group.required))
        return "# \(AppLocalization.string("Multisig transaction")), \(progress)\n\(kspt.base64EncodedString())"
    }

    /// Whatever a person somewhere else needs to do to get their key here.
    static func invite(required: Int, total: Int) -> String {
        String(format: AppLocalization.string("I'm setting up a %lld of %lld multisig wallet and need your KasSigner's key. In K, open Wallet > Cold Storage > Multisig Wallet > Someone Else Is Making It. Scan your key, tap Copy My Key and paste it here. I'll send you the finished wallet once I have every key."),
               locale: AppLocalization.locale, Int64(required), Int64(total))
    }

    static func shortKey(_ kpub: String) -> String { "\(kpub.prefix(10))…\(kpub.suffix(8))" }

    // MARK: Reading

    /// The descriptor, else the first key, else the text itself.
    static func code(in raw: String) -> String {
        let text = straight(raw)
        if let start = text.range(of: MultisigGroup.descriptorPrefix), let end = text.range(of: ")", range: start.upperBound..<text.endIndex) {
            // a chat or a mail can have broken it over lines
            return text[start.lowerBound..<end.upperBound].filter { !$0.isWhitespace }
        }
        return keys(in: raw).first ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Every key in a text, with its path when it has one: several people's answers copied together.
    static func keys(in raw: String) -> [String] {
        let text = straight(raw)
        let range = NSRange(text.startIndex..., in: text)
        return keyPattern.matches(in: text, range: range).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }

    static func kspt(in raw: String) -> Data? {
        let lines = raw.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
        // hex is also valid base64, so it's tried first
        func code(_ text: String) -> Data? { (Data(hexString: text) ?? Data(base64Encoded: text)).flatMap { KsptCodec.looksLikeKspt($0) ? $0 : nil } }
        if let whole = code(String(lines.joined().filter { !$0.isWhitespace })) { return whole }
        // broken over lines with words around it: from each line it could start on, as many as make it whole
        let cleaned = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.prefix(400)
        for start in cleaned.indices where cleaned[start].utf8.count >= 8 {
            var joined = ""
            var best: Data?
            for line in cleaned[start...] {
                guard line.utf8.allSatisfy(isCodeByte) else { break }
                joined += line
                if let data = code(joined) { best = data }
            }
            if let best { return best }
        }
        // a single word of a sentence
        for word in lines.joined(separator: " ").split(whereSeparator: \.isWhitespace) { if let data = code(String(word)) { return data } }
        return nil
    }

    private static func isCodeByte(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 43 || byte == 47 || byte == 61
    }

    private static let keyPattern = try! NSRegularExpression(pattern: "(\\[[0-9a-fA-F]{8}/[0-9'/]+\\])?kpub[1-9A-HJ-NP-Za-km-z]{100,120}")

    /// Keyboards and notes turn the path's ' into a curly one.
    static func straight(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'").replacingOccurrences(of: "\u{2032}", with: "'")
    }
}
