import CryptoKit
import Foundation
import SwiftUI
import UIKit

// MARK: - Encrypted backup envelope

/// At-rest encryption for exported chat archives (and the retired Nextcloud `kachat-contacts.json`) - the exact cross-platform
/// format specified in MESSAGING.md ("Encrypted Backup Envelope"). AES-256-GCM via CryptoKit.
/// **Version 2** (owner, 2027-01-01) is what K writes: its key comes from the account's words (`QuantumSafeKeys.archiveKey`), so a
/// quantum computer can't work it out from the address. Version 1's is SHA-256(chatting private key || "kachat-backup-v1"), which
/// one could: only read, for files made before, and by K Android and K Desktop. Never write version 1 again.
enum BackupEnvelope {
    struct Envelope: Codable {
        let kachatEncryptedBackup: Int
        let cipher: String
        let nonce: String
        let ciphertext: String
        let walletHint: String?
    }

    enum EnvelopeError: LocalizedError {
        case decryptFailed
        case keyUnavailable
        /// A chat archive that isn't an encrypted KaChat export. Nothing in a plaintext file is
        /// checked against the chain or a key, so anyone could write one.
        case notEncrypted

        var errorDescription: String? {
            switch self {
            case .decryptFailed:
                return AppLocalization.string("Could not decrypt the backup. It may belong to a different account.")
            case .keyUnavailable:
                return AppLocalization.string("The wallet key needed to encrypt the backup is not available.")
            case .notEncrypted:
                return AppLocalization.string("This file isn't an encrypted KaChat archive, so it can't be imported.")
            }
        }
    }

    /// Version 1's, for reading only: key = SHA-256(identity_private_key_bytes || UTF8("kachat-backup-v1")) - the identity key
    /// is the chatting address's raw 32-byte private key (`WalletManager.getPrivateKey()`).
    static func key(identityPrivateKey: Data) -> SymmetricKey {
        var material = identityPrivateKey
        material.append(Data("kachat-backup-v1".utf8))
        return SymmetricKey(data: Data(SHA256.hash(data: material)))
    }

    /// The key an envelope of the signed-in account opens with. Nil while its words or key can't be read.
    @MainActor
    static func key(forVersion version: Int) -> SymmetricKey? {
        if version == 1 { return WalletManager.shared.getPrivateKey().map { key(identityPrivateKey: $0) } }
        return QuantumSafeAccount.keys().map { SymmetricKey(data: $0.archiveKey) }
    }

    /// First 8 bytes of SHA-256(walletAddress) as hex - identical to
    /// `KeychainService.walletHashSuffix`, restated here so this codec stays self-contained.
    static func walletHint(for walletAddress: String) -> String {
        SHA256.hash(data: Data(walletAddress.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Wraps the plaintext archive in a version 2 envelope: fresh random 12-byte nonce per write,
    /// ciphertext carries the 16-byte GCM tag appended, both base64.
    static func encrypt(_ plaintext: Data, key: SymmetricKey, walletAddress: String) throws -> Data {
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: AES.GCM.Nonce())
        let envelope = Envelope(
            kachatEncryptedBackup: 2,
            cipher: "aes-256-gcm",
            nonce: Data(sealed.nonce).base64EncodedString(),
            ciphertext: (sealed.ciphertext + sealed.tag).base64EncodedString(),
            walletHint: walletHint(for: walletAddress)
        )
        return try JSONEncoder().encode(envelope)
    }

    /// Detects the envelope. The literal-marker scan keeps legacy multi-MB archives cheap
    /// (no full JSON decode attempt); a legacy archive that happens to CONTAIN the marker text
    /// inside a message simply fails the decode and is treated as plaintext.
    static func parse(_ data: Data) -> Envelope? {
        guard data.range(of: Data("\"kachatEncryptedBackup\"".utf8)) != nil,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.kachatEncryptedBackup == 1 || envelope.kachatEncryptedBackup == 2 else { return nil }
        return envelope
    }

    /// Off-main variant of `encrypt` - AES-GCM plus base64 over a multi-MB archive is real CPU
    /// work and every caller in this file is `@MainActor`, so hop to a detached task for it.
    static func encryptDetached(_ plaintext: Data, key: SymmetricKey, walletAddress: String) async throws -> Data {
        try await Task.detached(priority: .utility) {
            try encrypt(plaintext, key: key, walletAddress: walletAddress)
        }.value
    }

    /// Off-main variant of `decryptIfEnveloped` - same rationale as `encryptDetached`.
    static func decryptIfEnvelopedDetached(_ data: Data, key: SymmetricKey?, walletAddress: String?) async throws -> Data {
        try await Task.detached(priority: .utility) {
            try decryptIfEnveloped(data, key: key, walletAddress: walletAddress)
        }.value
    }

    /// Envelope-aware read: legacy plaintext passes through untouched; an envelope is
    /// decrypted (after a cheap walletHint check that skips a foreign wallet's file without
    /// attempting the decrypt). Any failure throws `decryptFailed` - callers abort BEFORE any
    /// upload, so a wrong-seed or corrupt file can never overwrite the server copy.
    static func decryptIfEnveloped(_ data: Data, key: SymmetricKey?, walletAddress: String?) throws -> Data {
        guard let envelope = parse(data) else { return data }
        if let hint = envelope.walletHint, let walletAddress, hint != walletHint(for: walletAddress) {
            throw EnvelopeError.decryptFailed
        }
        guard let key,
              envelope.cipher == "aes-256-gcm",
              let nonceData = Data(base64Encoded: envelope.nonce),
              let combined = Data(base64Encoded: envelope.ciphertext),
              combined.count > 16,
              let nonce = try? AES.GCM.Nonce(data: nonceData),
              let sealed = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: combined.dropLast(16), tag: combined.suffix(16)),
              let plaintext = try? AES.GCM.open(sealed, using: key) else {
            throw EnvelopeError.decryptFailed
        }
        return plaintext
    }
}

// MARK: - Backup restore coordinator (blocking progress modal)

/// Owns a chat-history restore from tap to terminal state, independent of any view's lifetime.
/// Interrupting a restore midway can leave local state partially written, so the Settings screens
/// only OBSERVE this singleton: the restore `Task` is held here, never by a view, and view
/// teardown can never cancel it. While `phase == .running` the Settings hierarchy presents a
/// full-screen modal (`ChatRestoreProgressModal` in SettingsView.swift) that cannot be dismissed;
/// the only exits are the modal's own Done / Try Again / Close buttons, which call back into
/// `dismiss()` / `retry()` here, and `dismiss()` refuses to fire while a restore is running.
@MainActor
final class BackupRestoreCoordinator: ObservableObject {
    static let shared = BackupRestoreCoordinator()
    private init() {}

    enum Phase: Equatable {
        case idle
        case running
        case success(conversations: Int, messages: Int, filledSent: Int)
        case failure(String)
    }

    @Published private(set) var phase: Phase = .idle
    /// 0...1, monotonic. Stage weights: validate/prepare up to 40%, Core Data import 40-90% (advances per
    /// conversation inside MessageStore.syncFromConversations), finalize 90-100%.
    @Published private(set) var fraction: Double = 0
    @Published private(set) var stageText: String = ""

    var isRunning: Bool { phase == .running }
    var isPresentingModal: Bool { phase != .idle }

    /// The archive the user picked with the file importer (Settings > Storage > Import Chat
    /// History), kept so Try Again after a failure reruns the exact same restore.
    private var lastArchive: Data?
    /// Held by the singleton (not a view) so navigation or sheet dismissal cannot cancel it.
    private var restoreTask: Task<Void, Never>?

    func startLocalRestore(data: Data) { start(data) }

    /// Reruns the failed restore. Only valid from the failure state.
    func retry() {
        guard case .failure = phase, let lastArchive else { return }
        phase = .idle
        start(lastArchive)
    }

    /// Leaves the modal. Only honored from a terminal state; a running restore cannot be dismissed.
    func dismiss() {
        guard !isRunning else { return }
        phase = .idle
        fraction = 0
        stageText = ""
    }

    private func start(_ data: Data) {
        guard !isRunning else { return }
        lastArchive = data
        fraction = 0
        stageText = "Reading archive..."
        phase = .running
        restoreTask = Task { [weak self] in
            await self?.run(data)
        }
    }

    private func run(_ data: Data) async {
        do {
            advance(to: 0.05, stage: "Validating backup...")

            // Only an encrypted export, which is all KaChat writes: a plaintext file's messages,
            // contacts and groups would be taken as they are, from anyone who sent it. A failed
            // decrypt lands in the catch below with the clear "different account" message.
            guard let envelope = BackupEnvelope.parse(data) else { throw BackupEnvelope.EnvelopeError.notEncrypted }
            guard let key = BackupEnvelope.key(forVersion: envelope.kachatEncryptedBackup) else {
                throw BackupEnvelope.EnvelopeError.keyUnavailable
            }
            let archive = try await BackupEnvelope.decryptIfEnvelopedDetached(
                data,
                key: key,
                walletAddress: WalletManager.shared.currentWallet?.publicAddress
            )

            let summary = try await ChatService.shared.importChatHistoryArchive(archive) { [weak self] event in
                guard let self else { return }
                switch event {
                case .validating:
                    self.advance(to: 0.32, stage: "Validating backup...")
                case .preparing:
                    self.advance(to: 0.36, stage: "Preparing messages...")
                case .importing(let done, let total):
                    let f = total > 0 ? Double(done) / Double(total) : 1.0
                    self.advance(
                        to: 0.40 + 0.50 * f,
                        stage: String(format: AppLocalization.string("Restoring messages... %d of %d conversations"), locale: AppLocalization.locale, done, total)
                    )
                case .finalizing:
                    self.advance(to: 0.92, stage: "Finishing up...")
                }
            }
            fraction = 1.0
            stageText = "Done"
            // Retry is only offered after a failure; drop the retained archive bytes on success.
            lastArchive = nil
            phase = .success(
                conversations: summary.conversationCount,
                messages: summary.messageCount,
                filledSent: summary.filledSentContentCount
            )
        } catch {
            phase = .failure(error.localizedDescription)
        }
    }

    /// Monotonic progress: overlapping async reports can never move the bar backwards.
    private func advance(to value: Double, stage: String) {
        fraction = max(fraction, min(value, 1.0))
        stageText = stage
    }
}

