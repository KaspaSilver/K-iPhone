import Foundation
import Combine
import UIKit
import UserNotifications
import CryptoKit

// MARK: - Message decryption, hex utilities, support structures

extension ChatService {
    // MARK: - Quantum-safe chats (QUANTUM_SAFE_CHATS.md)

    /// What the quantum-safe reader needs from the main actor: this account's keys and the other side of the chat. Nil
    /// for a wallet-only account or with no words on this phone (only today's encryption is read then).
    func quantumSafeContext(privateKey: Data, counterpart: String?) -> QuantumSafeReader.Context? {
        guard let keys = QuantumSafeAccount.keys() else { return nil }
        return QuantumSafeReader.Context(account: keys.account, keys: keys, privateKey: privateKey, counterpart: counterpart)
    }

    /// The other side of a chat from a message's sender: nil when it's this account (one of its own sends, whose chat is
    /// named elsewhere).
    func quantumSafeCounterpart(_ sender: String) -> String? {
        guard let me = WalletManager.shared.currentWallet?.publicAddress, sender.lowercased() != me.lowercased() else { return nil }
        return sender
    }

    /// A message's sealed bytes: a quantum-safe type first, then today's ECIES.
    nonisolated static func openSealed(_ bytes: Data, privateKey: Data, quantumSafe: QuantumSafeReader.Context?) -> String? {
        switch QuantumSafeReader.open(bytes, context: quantumSafe) {
        case .opened(let plain): return sealedText(plain)
        case .waiting: return nil
        case .notQuantumSafe: break
        }
        guard let encrypted = KasiaCipher.EncryptedMessage(fromBytes: bytes) else { return nil }
        return try? KasiaCipher.decrypt(encrypted, privateKey: privateKey)
    }

    /// One of this account's own sends, read back: a quantum-safe type first (its own copy of the chat key, or the chat
    /// key learned from the other side), then today's way.
    nonisolated static func openSealedSent(_ bytes: Data, privateKey: Data, recipientPublicKey: Data,
                                           quantumSafe: QuantumSafeReader.Context?) -> String? {
        switch QuantumSafeReader.open(bytes, context: quantumSafe) {
        case .opened(let plain): return sealedText(plain)
        case .waiting: return nil
        case .notQuantumSafe: break
        }
        guard let encrypted = KasiaCipher.EncryptedMessage(fromBytes: bytes) else { return nil }
        return try? KasiaCipher.decryptSent(encrypted, senderPrivateKey: privateKey, recipientPublicKey: recipientPublicKey)
    }

    /// What an opened message reads as, the way `KasiaCipher` turns it into text: a binary media frame as its media JSON.
    nonisolated static func sealedText(_ plain: Data) -> String? {
        ContextualMediaFrame.envelopeText(from: plain) ?? String(data: plain, encoding: .utf8)
    }

    func decryptHandshakePayload(_ payload: String?, privateKey: Data) async -> DecryptedHandshake? {
        guard let payload = payload else { return nil }
        return await Task.detached(priority: .userInitiated) {
            Self.decryptHandshakePayloadSync(payload, privateKey: privateKey)
        }.value
    }

    /// Synchronous handshake decryption (runs on background thread)
    /// Handles two payload formats:
    /// - Indexer format: just the encrypted hex (no prefix)
    /// - REST API format: full transaction payload hex = hex("kchat:1:handshake:") + encrypted_hex (legacy ciph_msg:1: read too)
    nonisolated static func decryptHandshakePayloadSync(_ payload: String, privateKey: Data) -> DecryptedHandshake? {
        var encryptedHex = payload

        // Strip protocol prefix if present (REST API returns full transaction payload).
        // Dual-read: new `kchat:1:handshake:` and legacy `ciph_msg:1:handshake:` hex roots.
        let handshakePrefixHexes = [
            "6b636861743a313a68616e647368616b653a",       // kchat:1:handshake:
            "636970685f6d73673a313a68616e647368616b653a", // ciph_msg:1:handshake: (legacy)
        ]
        let lowered = payload.lowercased()

        // Also handle optional OP_RETURN prefix: "6a" + 1 byte length
        for handshakePrefixHex in handshakePrefixHexes {
            if lowered.hasPrefix("6a") {
                let stripped = String(lowered.dropFirst(4))
                if stripped.hasPrefix(handshakePrefixHex) {
                    encryptedHex = String(payload.dropFirst(4 + handshakePrefixHex.count))
                    break
                }
            } else if lowered.hasPrefix(handshakePrefixHex) {
                encryptedHex = String(payload.dropFirst(handshakePrefixHex.count))
                break
            }
        }

        // Decrypt the encrypted portion
        if let decrypted = try? KasiaCipher.decryptHex(encryptedHex, privateKey: privateKey) {
            if let data = decrypted.data(using: .utf8),
               let json = try? JSONDecoder().decode(DecryptedHandshake.self, from: data) {
                return json  // alias may be nil for deterministic handshakes
            }
            // Legacy: raw decrypted text is not valid JSON — treat as alias-less handshake
            return DecryptedHandshake(alias: nil, type: "handshake")
        }

        // Fallback: try decrypting the raw payload (indexer format without prefix)
        if encryptedHex != payload {
            if let decrypted = try? KasiaCipher.decryptHex(payload, privateKey: privateKey) {
                if let data = decrypted.data(using: .utf8),
                   let json = try? JSONDecoder().decode(DecryptedHandshake.self, from: data) {
                    return json
                }
                return DecryptedHandshake(alias: nil, type: "handshake")
            }
        }

        return nil
    }

    /// Decrypt contextual message on background thread
    func decryptContextualMessage(_ payload: String?, privateKey: Data, counterpart: String? = nil, txId: String? = nil) async -> String? {
        guard let payload = payload else { return nil }
        let quantumSafe = quantumSafeContext(privateKey: privateKey, counterpart: counterpart)
        let text = await Task.detached(priority: .userInitiated) {
            Self.decryptContextualMessageSync(payload, privateKey: privateKey, quantumSafe: quantumSafe)
        }.value
        if text != nil { QuantumSafeLedger.shared.note(txId, ifSealed: payload) }
        return text
    }

    /// Synchronous contextual message decryption (runs on background thread)
    /// Expects format: hex(base64(encrypted)) - as returned by indexer
    nonisolated static func decryptContextualMessageSync(_ payload: String, privateKey: Data,
                                                         quantumSafe: QuantumSafeReader.Context? = nil) -> String? {
        // Contextual message payload is hex(base64(encrypted))
        // First decode hex to get the base64 string
        guard let base64Data = hexStringToData(payload),
              let base64String = String(data: base64Data, encoding: .utf8) else {
            return nil
        }

        // Then decode base64 to get the encrypted bytes
        guard let encryptedData = Data(base64Encoded: base64String) else {
            return nil
        }

        return openSealed(encryptedData, privateKey: privateKey, quantumSafe: quantumSafe)
    }

    /// Reads back a message this wallet sent, from either form the chain's payload reaches us in:
    /// the indexer's hex(base64(encrypted)) or a raw `kchat:1:comm:ALIAS:BASE64` transaction payload.
    /// Nil for what can't be read this way: anything sent before sends were recoverable.
    func decryptSentMessage(_ payload: String?, contactAddress: String, privateKey: Data?, txId: String? = nil) async -> String? {
        guard let payload, let privateKey, let recipientKey = KaspaAddress.publicKey(from: contactAddress) else { return nil }
        let quantumSafe = quantumSafeContext(privateKey: privateKey, counterpart: contactAddress)
        let text = await Task.detached(priority: .userInitiated) {
            Self.decryptSentMessageSync(payload, privateKey: privateKey, recipientPublicKey: recipientKey, quantumSafe: quantumSafe)
        }.value
        if text != nil { QuantumSafeLedger.shared.note(txId, ifSealed: payload) }
        return text
    }

    nonisolated static func decryptSentMessageSync(_ payload: String, privateKey: Data, recipientPublicKey: Data,
                                                   quantumSafe: QuantumSafeReader.Context? = nil) -> String? {
        guard let data = hexStringToData(payload), let text = String(data: data, encoding: .utf8) else { return nil }
        let normalized = ContextualPayloadFormat.normalized(text)
        let base64: String
        if normalized.hasPrefix("kchat:1:comm:") || normalized.hasPrefix("ciph_msg:1:comm:") {
            guard let last = normalized.split(separator: ":", omittingEmptySubsequences: false).last else { return nil }
            base64 = String(last)
        } else {
            base64 = normalized
        }
        guard let bytes = Data(base64Encoded: base64) else { return nil }
        return openSealedSent(bytes, privateKey: privateKey, recipientPublicKey: recipientPublicKey, quantumSafe: quantumSafe)
    }

    /// Decrypt contextual message from raw TX payload on background thread
    /// Raw TX payload format: "kchat:1:comm:ALIAS:BASE64_ENCRYPTED" (as returned by REST API;
    /// the legacy "ciph_msg:1:comm:" root is read too, never written)
    func decryptContextualMessageFromRawPayload(_ payload: String?, privateKey: Data, counterpart: String? = nil,
                                                txId: String? = nil) async -> String? {
        guard let payload = payload else { return nil }
        let quantumSafe = quantumSafeContext(privateKey: privateKey, counterpart: counterpart)
        let text = await Task.detached(priority: .userInitiated) {
            Self.decryptContextualMessageFromRawPayloadSync(payload, privateKey: privateKey, quantumSafe: quantumSafe)
        }.value
        if text != nil { QuantumSafeLedger.shared.note(txId, ifSealed: payload) }
        return text
    }

    /// Synchronous decryption from raw TX payload
    nonisolated static func decryptContextualMessageFromRawPayloadSync(_ payload: String, privateKey: Data,
                                                                       quantumSafe: QuantumSafeReader.Context? = nil) -> String? {
        // Raw payload from REST API is hex-encoded
        guard let payloadData = hexStringToData(payload),
              let rawPayloadString = String(data: payloadData, encoding: .utf8) else {
            AppLog.log("[ChatService] Raw payload: failed to decode hex to string")
            return nil
        }
        // A first-contact `dm` message is a contextual message plus an inbox tag.
        let payloadString = ContextualPayloadFormat.normalized(rawPayloadString)

        // Check if it's a contextual message: "kchat:1:comm:ALIAS:BASE64_ENCRYPTED" (dual-read
        // of the legacy "ciph_msg:1:comm:" root too).
        guard payloadString.hasPrefix("kchat:1:comm:") || payloadString.hasPrefix("ciph_msg:1:comm:") else {
            // Not a contextual message - could be handshake or other type
            if payloadString.hasPrefix("kchat:") || payloadString.hasPrefix("ciph_msg:") {
                AppLog.log("[ChatService] Raw payload: different message type: %@", String(payloadString.prefix(30)))
            }
            return nil
        }

        // Split by ":" and get the last part (encrypted base64)
        let parts = payloadString.split(separator: ":", maxSplits: 4, omittingEmptySubsequences: false)
        // parts: ["ciph_msg", "1", "comm", "ALIAS", "BASE64_ENCRYPTED"]
        guard parts.count >= 5 else {
            AppLog.log("[ChatService] Raw payload: unexpected format, parts=%d", parts.count)
            return nil
        }

        let base64String = String(parts[4])
        guard !base64String.isEmpty else {
            AppLog.log("[ChatService] Raw payload: empty base64 content")
            return nil
        }

        // Decode base64 to get encrypted bytes
        guard let encryptedData = Data(base64Encoded: base64String) else {
            AppLog.log("[ChatService] Raw payload: failed to decode base64")
            return nil
        }

        guard let decrypted = openSealed(encryptedData, privateKey: privateKey, quantumSafe: quantumSafe) else {
            AppLog.log("[ChatService] Raw payload: decryption failed")
            return nil
        }
        return decrypted
    }

    nonisolated static func extractContextualAlias(fromRawPayloadString rawPayloadString: String) -> String? {
        let payloadString = ContextualPayloadFormat.normalized(rawPayloadString)
        guard payloadString.hasPrefix("kchat:1:comm:") || payloadString.hasPrefix("ciph_msg:1:comm:") else {
            return nil
        }

        let parts = payloadString.split(separator: ":", maxSplits: 4, omittingEmptySubsequences: false)
        guard parts.count >= 5 else {
            AppLog.log("[ChatService] Raw payload: unexpected format, parts=%d", parts.count)
            return nil
        }

        let alias = String(parts[3])
        if alias.isEmpty {
            AppLog.log("[ChatService] Raw payload: empty alias")
            return nil
        }

        return alias
    }

    func decryptPaymentPayloadFromSealedHex(_ payload: String?, privateKey: Data, counterpart: String? = nil,
                                            txId: String? = nil) async -> PaymentPayload? {
        guard let payload = payload else { return nil }
        let quantumSafe = quantumSafeContext(privateKey: privateKey, counterpart: counterpart)
        let opened = await Task.detached(priority: .userInitiated) {
            Self.decryptPaymentPayloadFromSealedHexSync(payload, privateKey: privateKey, quantumSafe: quantumSafe)
        }.value
        if opened != nil { QuantumSafeLedger.shared.note(txId, ifSealed: payload) }
        return opened
    }

    nonisolated static func decryptPaymentPayloadFromSealedHexSync(_ payload: String, privateKey: Data,
                                                                   quantumSafe: QuantumSafeReader.Context? = nil) -> PaymentPayload? {
        guard let bytes = Data(hexString: payload),
              let decrypted = openSealed(bytes, privateKey: privateKey, quantumSafe: quantumSafe),
              let json = try? JSONDecoder().decode(PaymentPayload.self, from: Data(decrypted.utf8)) else { return nil }
        return json
    }

    /// The sealed record inside a raw payment payload.
    private nonisolated static func rawPaymentSealedBytes(_ payload: String) -> Data? {
        guard let payloadData = hexStringToData(payload) else {
            AppLog.log("[ChatService] Raw payload: failed to decode hex for payment")
            return nil
        }

        // Dual-read: new `kchat:1:pay:` root and the two legacy `ciph_msg:` roots - and a KaPosts
        // tip (`kchat:1:tip:`), whose sealed record is the same, as hex in its last field.
        let prefixNew = Data("kchat:1:pay:".utf8)
        let prefixV1 = Data("ciph_msg:1:pay:".utf8)
        let prefixLegacy = Data("ciph_msg:pay:".utf8)
        let encryptedBytes: Data

        if let sealed = tipSealedBytes(payloadData) {
            encryptedBytes = sealed
        } else if payloadData.starts(with: prefixNew) {
            encryptedBytes = Data(payloadData.dropFirst(prefixNew.count))
        } else if payloadData.starts(with: prefixV1) {
            encryptedBytes = Data(payloadData.dropFirst(prefixV1.count))
        } else if payloadData.starts(with: prefixLegacy) {
            encryptedBytes = Data(payloadData.dropFirst(prefixLegacy.count))
        } else {
            return nil
        }
        return encryptedBytes
    }

    /// A payment this wallet sent, read back with the seed: its memo isn't otherwise readable here.
    func decryptSentPayment(_ payload: String?, contactAddress: String, privateKey: Data?, txId: String? = nil) async -> PaymentPayload? {
        guard let payload, let privateKey, let recipientKey = KaspaAddress.publicKey(from: contactAddress) else { return nil }
        let quantumSafe = quantumSafeContext(privateKey: privateKey, counterpart: contactAddress)
        let opened = await Task.detached(priority: .userInitiated) { () -> PaymentPayload? in
            guard let bytes = Self.rawPaymentSealedBytes(payload),
                  let text = Self.openSealedSent(bytes, privateKey: privateKey, recipientPublicKey: recipientKey, quantumSafe: quantumSafe) else {
                return nil
            }
            return try? JSONDecoder().decode(PaymentPayload.self, from: Data(text.utf8))
        }.value
        if opened != nil { QuantumSafeLedger.shared.note(txId, ifSealed: payload) }
        return opened
    }

    func decryptPaymentPayloadFromRawPayload(_ payload: String?, privateKey: Data, counterpart: String? = nil,
                                             txId: String? = nil) async -> PaymentPayload? {
        guard let payload = payload else { return nil }
        let quantumSafe = quantumSafeContext(privateKey: privateKey, counterpart: counterpart)
        let opened = await Task.detached(priority: .userInitiated) {
            Self.decryptPaymentPayloadFromRawPayloadSync(payload, privateKey: privateKey, quantumSafe: quantumSafe)
        }.value
        if opened != nil { QuantumSafeLedger.shared.note(txId, ifSealed: payload) }
        return opened
    }

    nonisolated static func decryptPaymentPayloadFromRawPayloadSync(_ payload: String, privateKey: Data,
                                                                    quantumSafe: QuantumSafeReader.Context? = nil) -> PaymentPayload? {
        guard let encryptedBytes = rawPaymentSealedBytes(payload),
              let decrypted = openSealed(encryptedBytes, privateKey: privateKey, quantumSafe: quantumSafe),
              let json = try? JSONDecoder().decode(PaymentPayload.self, from: Data(decrypted.utf8)) else { return nil }
        return json
    }

    nonisolated static func isPaymentRawPayload(_ payload: String) -> Bool {
        guard let payloadData = hexStringToData(payload) else { return false }
        let prefixNew = Data("kchat:1:pay:".utf8)
        let prefixV1 = Data("ciph_msg:1:pay:".utf8)
        let prefixLegacy = Data("ciph_msg:pay:".utf8)
        return payloadData.starts(with: prefixNew) || payloadData.starts(with: prefixV1) || payloadData.starts(with: prefixLegacy)
            || payloadData.starts(with: Data(tipPrefix.utf8))
    }

    /// A KaPosts tip: `kchat:1:tip:<pubkey>:<signature>:<post_id>:<author_pubkey>:<sealed_hex>`
    /// (KAPOSTS_INDEXER.md 5.11) - a chat payment to the post's author that names the post.
    nonisolated static let tipPrefix = "kchat:1:tip:"

    /// The tip's parts, or nil when `payloadData` isn't a well-formed tip.
    nonisolated static func tipParts(_ payloadData: Data) -> (pubkey: String, postId: String, authorPubkey: String, sealedHex: String)? {
        guard payloadData.starts(with: Data(tipPrefix.utf8)),
              let text = String(data: payloadData, encoding: .utf8) else { return nil }
        let fields = text.dropFirst(tipPrefix.count).split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 5, !fields[4].isEmpty else { return nil }
        return (fields[0], fields[2], fields[3], fields[4])
    }

    /// A payment (received, or sent from another device) whose payload (hex, or its text root intact) is a Posts tip: filed
    /// in `KaPostTipLedger`, so `addMessageToConversation` files it in Your Address (owner, 2026-12-14).
    func noteTipReceived(txId: String, payload: String) {
        guard !payload.isEmpty else { return }
        let data: Data? = payload.hasPrefix(Self.tipPrefix) ? Data(payload.utf8) : Self.hexStringToData(payload)
        guard let data, let parts = Self.tipParts(data) else { return }
        KaPostTipLedger.shared.record(txId: txId, postId: parts.postId)
    }

    /// Who gave a received tip, by the key that signed it: the payment itself may come from another address of theirs, which
    /// no chat belongs to. Nil when it can't be read, or isn't signed by the key it names.
    func tipperAddress(txId: String) async -> String? {
        guard let tx = await fetchKaspaTransaction(txId: txId), let payload = tx.payload,
              let data = Self.hexStringToData(payload), let parts = Self.tipParts(data),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let signature = text.dropFirst(Self.tipPrefix.count).split(separator: ":", omittingEmptySubsequences: false)[1]
        let signed = KaPostsProtocol.tipSigningString(postId: parts.postId, authorPubkey: parts.authorPubkey, sealedHex: parts.sealedHex)
        guard KaPostsChainPosts.signatureIsValid(String(signature), signingString: signed, pubkey: parts.pubkey) else { return nil }
        return KaPostsAPIClient.kaspaAddress(fromPubkey: parts.pubkey)
    }

    /// The sealed payment record inside a tip, as bytes.
    nonisolated static func tipSealedBytes(_ payloadData: Data) -> Data? {
        guard let parts = tipParts(payloadData) else { return nil }
        return hexStringToData(parts.sealedHex)
    }

    /// Decrypt self-stash on background thread
    func decryptSelfStash(_ stashedData: String, privateKey: Data) async -> SavedHandshakeData? {
        let quantumSafe = quantumSafeContext(privateKey: privateKey, counterpart: nil)
        return await Task.detached(priority: .userInitiated) {
            Self.decryptSelfStashSync(stashedData, privateKey: privateKey, quantumSafe: quantumSafe)
        }.value
    }

    /// Synchronous self-stash decryption (runs on background thread). A note sealed with the account's own key from the
    /// words (quantum-safe type 3) is read first.
    nonisolated static func decryptSelfStashSync(_ stashedData: String, privateKey: Data,
                                                 quantumSafe: QuantumSafeReader.Context? = nil) -> SavedHandshakeData? {
        // Self-stash data is hex-encoded encrypted JSON
        do {
            let decrypted: String
            if let bytes = Data(hexString: stashedData), case .opened(let plain) = QuantumSafeReader.open(bytes, context: quantumSafe),
               let text = String(data: plain, encoding: .utf8) {
                decrypted = text
            } else {
                decrypted = try KasiaCipher.decryptHex(stashedData, privateKey: privateKey)
            }

            // Parse JSON to extract saved handshake data
            if let data = decrypted.data(using: .utf8) {
                // Try to parse as SavedHandshakeData directly
                if let savedData = try? JSONDecoder().decode(SavedHandshakeData.self, from: data) {
                    return savedData
                }

                // Try to parse as a flexible JSON structure with Kasia's field names
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    // Extract alias (our alias)
                    let ourAlias = json["alias"] as? String ?? ""

                    // Extract contact address (could be partnerAddress or recipientAddress)
                    let contactAddress = json["partnerAddress"] as? String
                        ?? json["recipientAddress"] as? String
                        ?? json["partner_address"] as? String
                        ?? json["recipient_address"] as? String
                        ?? ""

                    // Extract their alias
                    let theirAlias = json["theirAlias"] as? String
                        ?? json["their_alias"] as? String

                    if !ourAlias.isEmpty && !contactAddress.isEmpty {
                        return SavedHandshakeData(
                            type: json["type"] as? String,
                            alias: ourAlias,
                            timestamp: json["timestamp"] as? UInt64,
                            version: json["version"] as? Int,
                            theirAlias: theirAlias,
                            partnerAddress: contactAddress,
                            recipientAddress: nil,
                            isResponse: json["isResponse"] as? Bool
                        )
                    }
                }
            }

            return nil
        } catch {
            return nil
        }
    }
}

// MARK: - Supporting Types

    struct CachedConversation: Codable {
        let id: UUID
        let contactAddress: String
        let messages: [ChatMessage]
        let unreadCount: Int
    }

    struct ChatHistoryArchive: Codable {
        let schemaVersion: Int
        let exportedAt: Date
        let walletAddress: String?
        let conversations: [ChatHistoryArchiveConversation]
        // Cross-platform group key material (optional; older archives omit it). Carries the
        // full bag - including the admin's groupSeed - so another device of the same account
        // recovers admin groups that have no on-chain invite addressed to it.
        let groups: [ChatHistoryArchiveGroup]?
        // Deletion tombstones (optional; older archives omit it): addresses whose chats the
        // user deleted. A restore must never resurrect them, even on a fresh install with no
        // local tombstones.
        let deletedContactAddresses: [String]?
        // Address Book (optional; older archives omit it): this wallet's saved addresses, and
        // the deleted ones so a restore never brings them back.
        var addressBook: [AddressBookEntry]? = nil
        var addressBookDeleted: [AddressBookTombstone]? = nil
        // Portfolios are not read or written here: they stay on the phone. Archives from K
        // Android or K Desktop may carry portfolio keys; they're ignored.
    }

    struct ChatHistoryArchiveConversation: Codable {
        let conversationId: UUID?
        let contactAddress: String
        let contactAlias: String?
        // Cross-platform base64 JPEG contact photo (optional; older archives omit it).
        let contactPhoto: String?
        let unreadCount: Int
        let messages: [ChatMessage]
        // All optional; older archives and the other apps' omit them. Edits and reactions that went out, and whether the chat was
        // one of yours rather than waiting in Message Requests.
        var edits: [ChatHistoryArchiveEdit]? = nil
        var reactions: [ChatHistoryArchiveReaction]? = nil
        var isAccepted: Bool? = nil
    }

    struct ChatHistoryArchiveEdit: Codable {
        let targetTxId: String
        let text: String
        let editTxId: String?
        let blockTime: Int64
    }

    struct ChatHistoryArchiveReaction: Codable {
        let targetTxId: String
        let reactorAddress: String
        let emoji: String
        let reactionTxId: String?
        let blockTime: Int64
    }

    // Field names match the desktop/Android archive schema exactly. deviceId/msgCounter are
    // per-device and deliberately NOT carried (the importer mints its own).
    struct ChatHistoryArchiveGroup: Codable {
        let groupId: String
        let name: String
        let isAdmin: Bool
        let adminAddress: String?
        let adminSigningPub: String?
        let groupSeed: String?
        let groupRootEpoch: String?
        let blindingKey: String?
        let currentEpoch: UInt64
        // Roots for epochs the group has already left, keyed by decimal epoch. Optional so older
        // archives (and other platforms that predate the field) still decode. Without these a
        // NON-ADMIN member restoring onto a device that holds no bag can decrypt only the
        // current epoch, and everything older reads as an empty thread.
        let previousRoots: [String: String]?
        let members: [ChatHistoryArchiveGroupMember]
        // Decrypted plaintext message history (optional; older archives omit it). Lets history
        // survive an indexer prune - the importer stores these under a negative-epoch sentinel.
        let messages: [ChatHistoryArchiveGroupMessage]?
        // Admin-set group photo (hex of a compressed JPEG); nil = none. Cross-platform field.
        let photo: String?
        // Edits and reactions that went out (optional, as a private chat's).
        var edits: [ChatHistoryArchiveEdit]? = nil
        var reactions: [ChatHistoryArchiveReaction]? = nil
    }

    struct ChatHistoryArchiveGroupMember: Codable {
        let address: String
        let xOnlyPubKeyHex: String?
        let isAdmin: Bool
    }

    // Cross-platform decrypted group message. Field names match desktop/Android exactly.
    struct ChatHistoryArchiveGroupMessage: Codable {
        let msgIdHex: String?
        let txId: String?
        let senderAddress: String?
        let senderIdHex: String?
        let content: String
        let blockTime: UInt64
        let isOutgoing: Bool
    }

/// Result from resolving transaction info from REST API
struct TransactionResolveInfo {
    let sender: String
    let blockTimeMs: UInt64
    let payload: String?
}

struct KaspaTransactionResponse: Codable {
    let outputs: [KaspaTransactionOutput]
}

struct KaspaTransactionOutput: Codable {
    let scriptPublicKeyAddress: String?

    enum CodingKeys: String, CodingKey {
        case scriptPublicKeyAddress = "script_public_key_address"
    }
}

struct DecryptedHandshake: Codable {
    let alias: String?
    let type: String?
    let timestamp: UInt64?
    let version: Int?
    let conversationId: String?
    let recipientAddress: String?
    let sendToRecipient: Bool?
    let isResponse: Bool?

    enum CodingKeys: String, CodingKey {
        case alias
        case type
        case timestamp
        case version
        case conversationId
        case recipientAddress
        case sendToRecipient
        case isResponse
    }

    init(alias: String?, type: String? = nil, timestamp: UInt64? = nil, version: Int? = nil, conversationId: String? = nil, recipientAddress: String? = nil, sendToRecipient: Bool? = nil, isResponse: Bool? = nil) {
        self.alias = alias
        self.type = type
        self.timestamp = timestamp
        self.version = version
        self.conversationId = conversationId
        self.recipientAddress = recipientAddress
        self.sendToRecipient = sendToRecipient
        self.isResponse = isResponse
    }

    /// Dynamic coding key for dual camelCase/snake_case interop
    struct DynKey: CodingKey {
        var stringValue: String
        var intValue: Int?
        init(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
        init?(intValue: Int) { self.stringValue = "\(intValue)"; self.intValue = intValue }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let dyn = try decoder.container(keyedBy: DynKey.self)
        self.alias = try container.decodeIfPresent(String.self, forKey: .alias)
        self.type = try container.decodeIfPresent(String.self, forKey: .type)
        self.timestamp = try container.decodeIfPresent(UInt64.self, forKey: .timestamp)
        self.version = try container.decodeIfPresent(Int.self, forKey: .version)
        // Dual-key: try camelCase then snake_case
        self.conversationId = try container.decodeIfPresent(String.self, forKey: .conversationId)
            ?? dyn.decodeIfPresent(String.self, forKey: DynKey(stringValue: "conversation_id"))
        self.recipientAddress = try container.decodeIfPresent(String.self, forKey: .recipientAddress)
            ?? dyn.decodeIfPresent(String.self, forKey: DynKey(stringValue: "recipient_address"))
        self.sendToRecipient = try container.decodeIfPresent(Bool.self, forKey: .sendToRecipient)
            ?? dyn.decodeIfPresent(Bool.self, forKey: DynKey(stringValue: "send_to_recipient"))
        self.isResponse = try container.decodeIfPresent(Bool.self, forKey: .isResponse)
            ?? dyn.decodeIfPresent(Bool.self, forKey: DynKey(stringValue: "is_response"))
    }
}

struct PendingSelfStash: Codable, Identifiable, Equatable {
    let id: UUID
    let partnerAddress: String
    let ourAlias: String
    let theirAlias: String?
    let isResponse: Bool
    /// A contact-only note for a chat with no handshake (`buildContactSelfStashTx`) rather than
    /// a handshake's. Optional so queues saved before it existed still decode.
    var contactOnly: Bool?
    /// The account that queued it: the queue is one key, so a pass sends and notes only its own
    /// account's jobs (audit 2026-12-10-5 L3). Nil on jobs saved before it existed.
    var owner: String?

    init(partnerAddress: String, ourAlias: String, theirAlias: String?, isResponse: Bool, contactOnly: Bool? = nil, owner: String? = nil) {
        self.id = UUID()
        self.partnerAddress = partnerAddress
        self.ourAlias = ourAlias
        self.theirAlias = theirAlias
        self.isResponse = isResponse
        self.contactOnly = contactOnly
        self.owner = owner
    }
}

// MARK: - Kaspa API Transaction Models (for fetching payments directly)

struct KaspaFullTransactionResponse: Codable {
    let transactionId: String
    let inputs: [KaspaFullTxInput]?
    let outputs: [KaspaFullTxOutput]
    let subnetworkId: String?
    let payload: String?
    let blockTime: UInt64?
    let blockHash: [String]?
    let isAccepted: Bool?
    let acceptingBlockHash: String?
    let acceptingBlockBlueScore: UInt64?
    let acceptingBlockTime: UInt64?
    let mass: String?  // API returns as String
    let hash: String?
    let version: UInt16?
    let lockTime: FlexibleUInt64?
    let gas: FlexibleUInt64?

    enum CodingKeys: String, CodingKey {
        case transactionId = "transaction_id"
        case inputs
        case outputs
        case subnetworkId = "subnetwork_id"
        case payload
        case blockTime = "block_time"
        case blockHash = "block_hash"
        case isAccepted = "is_accepted"
        case acceptingBlockHash = "accepting_block_hash"
        case acceptingBlockBlueScore = "accepting_block_blue_score"
        case acceptingBlockTime = "accepting_block_time"
        case mass
        case hash
        case version
        case lockTime = "lock_time"
        case gas
    }
}

extension KaspaFullTransactionResponse {
    nonisolated static let coinbaseSubnetworkId = "0100000000000000000000000000000000000000"

    /// A block reward: the coinbase subnetwork, and no inputs.
    var isCoinbase: Bool {
        if let subnetwork = subnetworkId?.lowercased(), !subnetwork.isEmpty {
            return subnetwork == Self.coinbaseSubnetworkId
        }
        return (inputs ?? []).isEmpty
    }

    /// Whether an address's history lists it. A block reward counts only once the chain accepted
    /// it: every block carries a coinbase paying its miner, but only those the selected chain
    /// accepts are ever applied - the rest never paid anything (a live mining address, checked
    /// 2026-10-20: 149 of its last 200 coinbases were not accepted). Everything else is listed
    /// as before: a payment just sent is briefly unaccepted too, and must still show.
    var belongsInHistory: Bool {
        !isCoinbase || isAccepted == true
    }
}

struct KaspaFullTxInput: Codable {
    // Flat structure - API returns fields directly, not nested
    let transactionId: String?
    let index: Int?
    let previousOutpointHash: String?
    let previousOutpointIndex: String?  // String in API
    let previousOutpointAddress: String? // Resolved address when using resolve_previous_outpoints
    let previousOutpointAmount: UInt64?
    let signatureScript: String?
    let sequence: FlexibleUInt64?
    let sigOpCount: FlexibleUInt8?
    /// The covenant of the coin it spends (kUSDT's, its pool's), when there is one.
    var covenantId: String? = nil

    enum CodingKeys: String, CodingKey {
        case covenantId = "covenant_id"
        case transactionId = "transaction_id"
        case index
        case previousOutpointHash = "previous_outpoint_hash"
        case previousOutpointIndex = "previous_outpoint_index"
        case previousOutpointAddress = "previous_outpoint_address"
        case previousOutpointAmount = "previous_outpoint_amount"
        case signatureScript = "signature_script"
        case sequence
        case sigOpCount = "sig_op_count"
    }
}

/// Flexible decoder that handles both numeric and string representations of UInt64
struct FlexibleUInt64: Codable {
    let value: UInt64

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intVal = try? container.decode(UInt64.self) {
            value = intVal
        } else if let strVal = try? container.decode(String.self), let parsed = UInt64(strVal) {
            value = parsed
        } else {
            value = 0
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

/// Flexible decoder that handles both numeric and string representations of UInt8
struct FlexibleUInt8: Codable {
    let value: UInt8

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intVal = try? container.decode(UInt8.self) {
            value = intVal
        } else if let strVal = try? container.decode(String.self), let parsed = UInt8(strVal) {
            value = parsed
        } else {
            value = 1
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

struct KaspaFullTxOutput: Codable {
    let transactionId: String?
    let index: Int?
    let amount: UInt64
    let scriptPublicKey: String?  // Simple hex string, not an object
    let scriptPublicKeyAddress: String?
    let scriptPublicKeyType: String?
    /// Version 1 transactions: the output's covenant binding (both nil without one). Part of
    /// the v1 signature hash.
    var covenantAuthorizingInput: UInt16? = nil
    var covenantId: String? = nil

    enum CodingKeys: String, CodingKey {
        case transactionId = "transaction_id"
        case index
        case amount
        case scriptPublicKey = "script_public_key"
        case scriptPublicKeyAddress = "script_public_key_address"
        case scriptPublicKeyType = "script_public_key_type"
        case covenantAuthorizingInput = "covenant_authorizing_input"
        case covenantId = "covenant_id"
    }
}

extension KaspaFullTransactionResponse {
    /// Direction + KAS amount relevant to `address`, for plain per-address transaction history
    /// lists (not chat/contact resolution — no sender/receiver naming). Uses the same
    /// input/output heuristics as ChatService's payment detection (see CLAUDE.md "Payment
    /// detection logic"): outgoing if `address` appears among the inputs (it signed the tx),
    /// incoming if it only appears among the outputs. Amount is the total sent to `address` for
    /// incoming, or the smallest non-`address` output for outgoing (the non-change output is
    /// usually the actual payment; change back to the sender is usually larger). Returns nil for
    /// a transaction with no clear relevance to `address` at all (shouldn't normally occur for a
    /// transaction that was fetched for this exact address in the first place).
    /// The transaction's fee: inputs minus outputs. Known only when the API resolved every
    /// input's amount (`resolve_previous_outpoints=light`, which the history fetches ask for);
    /// nil for a coinbase or when an input amount is missing.
    var feeSompi: UInt64? {
        guard let inputs, !inputs.isEmpty else { return nil }
        var totalIn: UInt64 = 0
        for input in inputs {
            guard let amount = input.previousOutpointAmount else { return nil }
            // REST's amounts: a sum past UInt64.max is no fee at all, not a crash (R6)
            let (sum, overflow) = totalIn.addingReportingOverflow(amount)
            if overflow { return nil }
            totalIn = sum
        }
        var totalOut: UInt64 = 0
        for output in outputs {
            let (sum, overflow) = totalOut.addingReportingOverflow(output.amount)
            if overflow { return nil }
            totalOut = sum
        }
        return totalIn >= totalOut ? totalIn - totalOut : nil
    }

    /// "Fee 0.0001 KAS" for a history row, or nil when the fee cannot be known.
    func feeText() -> String? {
        guard let fee = feeSompi else { return nil }
        let kas = Double(fee) / 100_000_000.0
        let text = kas >= 0.001 ? String(format: "%.4f", kas) : String(format: "%.8f", kas)
        return "Fee \(text) \(KaspaUnit.symbol)"
    }

    func direction(for address: String) -> (isOutgoing: Bool, amountSompi: UInt64)? {
        let weAreSender = (inputs ?? []).contains { $0.previousOutpointAddress == address }

        var totalToUs: UInt64 = 0
        var totalToOthers: UInt64 = 0
        var recipientAmount: UInt64 = 0
        var haveRecipient = false

        for output in outputs {
            guard let addr = output.scriptPublicKeyAddress, !addr.isEmpty else { continue }
            // REST's amounts: a sum past UInt64.max is a made-up transaction, not a crash (R6)
            if addr == address {
                let (sum, overflow) = totalToUs.addingReportingOverflow(output.amount)
                if overflow { return nil }
                totalToUs = sum
            } else {
                let (sum, overflow) = totalToOthers.addingReportingOverflow(output.amount)
                if overflow { return nil }
                totalToOthers = sum
                if !haveRecipient || output.amount < recipientAmount {
                    recipientAmount = output.amount
                    haveRecipient = true
                }
            }
        }

        if weAreSender && totalToOthers > 0 {
            return (isOutgoing: true, amountSompi: haveRecipient ? recipientAmount : totalToOthers)
        } else if !weAreSender && totalToUs > 0 {
            return (isOutgoing: false, amountSompi: totalToUs)
        }
        return nil
    }

    /// An outgoing history row's amount when this transaction also spent coins that aren't this
    /// address's: a kUSDT swap spends Trestly's pool, which pays its whole balance back to
    /// itself, and that output counted as "Sent" (-367,808 KAS for a swap of a few KAS, owner
    /// 2026-11-25). Works from what left this wallet instead: its inputs, less what came back to
    /// it (this address and the change to this wallet's other addresses, `ownChange`) and its
    /// part of the network fee, never more than went to others (`toOthers`). When the wallet
    /// came out ahead (a swap that paid it Kaspa) the row is Received, by that much. Nil when an
    /// input of this wallet has no known amount, so the caller keeps its own figure.
    ///
    /// Why the wallet and not this address alone (audit 2026-11-25 L2): coins aren't tied to
    /// outputs, so when two of this wallet's addresses fund one send nothing says which paid
    /// what. Splitting it by amount would make up figures the change lines under the row don't
    /// match; the old per-address sum took the whole fee and all the change off each funding
    /// address, so the smaller one read "Moved" (or "Received") when it paid. Each funding
    /// address's row shows the same, whole-transaction figure instead, which is what the
    /// caller's own figure is for a send with no outside inputs. `isOwnAddress` says which other
    /// input addresses are this wallet's (lowercased); left out, only `address` counts.
    ///
    /// The fee: with only this wallet's coins in, it paid all of it. With another party's coins
    /// in too (a swap pool), the wallet is charged its share by amount (its inputs over all
    /// inputs). The pool's coins dwarf ours, so that share is near nothing and the row is what
    /// left the wallet less what came back; that over-counts by at most the fee, where taking
    /// the whole fee off under-counted by the part the pool paid. With an outside input of
    /// unknown amount the share can't be worked out, so no fee is taken off.
    func ownHistoryAmount(
        for address: String,
        toOthers: UInt64,
        ownChange: UInt64,
        isOwnAddress: (String) -> Bool = { _ in false }
    ) -> (isOutgoing: Bool, amountSompi: UInt64)? {
        let this = address.lowercased()
        var spentHere: UInt64 = 0
        var spentByWallet: UInt64 = 0
        var inputTotal: UInt64 = 0
        var allInputsKnown = true
        var outsideInputs = false
        for input in inputs ?? [] {
            let inputAddress = input.previousOutpointAddress?.lowercased() ?? ""
            let here = inputAddress == this
            let ours = here || (!inputAddress.isEmpty && isOwnAddress(inputAddress))
            if !ours { outsideInputs = true }
            guard let amount = input.previousOutpointAmount else {
                if ours { return nil }
                allInputsKnown = false
                continue
            }
            inputTotal &+= amount
            if here { spentHere &+= amount }
            if ours { spentByWallet &+= amount }
        }
        guard spentHere > 0 else { return nil }
        let outputTotal = outputs.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        let returnedHere = outputs
            .filter { $0.scriptPublicKeyAddress?.lowercased() == this }
            .reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        let returnedToWallet = returnedHere &+ ownChange
        guard returnedToWallet < spentByWallet else {
            // came out ahead (or even): what it gained
            return returnedToWallet > spentByWallet ? (false, returnedToWallet - spentByWallet) : nil
        }
        var paid = spentByWallet - returnedToWallet
        let fee = allInputsKnown && inputTotal >= outputTotal ? inputTotal - outputTotal : 0
        let walletFee: UInt64
        if !outsideInputs || inputTotal == 0 {
            walletFee = fee
        } else {
            // fee × ours / all, in full width: the pool's balance times a fee can pass UInt64
            let product = fee.multipliedFullWidth(by: spentByWallet)
            walletFee = inputTotal.dividingFullWidth(product).quotient
        }
        paid -= min(paid, walletFee)
        return (true, min(paid, toOthers))
    }
}

actor InFlightResolveTracker {
    var ids = Set<String>()

    func contains(_ id: String) -> Bool {
        ids.contains(id)
    }

    func insert(_ id: String) {
        ids.insert(id)
    }

    func remove(_ id: String) {
        ids.remove(id)
    }
}
