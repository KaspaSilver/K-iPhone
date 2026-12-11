import Foundation
import CryptoKit

enum ChatListSnapshotStore {
    private struct Snapshot: Codable {
        let version: Int
        let conversations: [SnapshotConversation]
    }

    private struct SnapshotConversation: Codable {
        let id: UUID
        let contact: Contact
        let lastMessage: ChatMessage?
        let unreadCount: Int
    }

    /// 2 since media stubs (audit 2026-12-10-4 M12): an older build reads only 1, so it never loads a stub and saves it over
    /// the real message (audit 2026-12-10-5 U1). This build reads both.
    private static let currentVersion = 2
    private static let readableVersions: Set<Int> = [1, 2]
    /// The UserDefaults key the snapshot lived under until 2026-10-20 (see `dropFromUserDefaults`).
    private static let keyPrefix = "kachat_chat_list_snapshot_"
    /// The files from before they were sealed (see `removePlaintextSnapshots`).
    private static let plaintextExtension = "json"

    /// The wallet whose snapshot can be read and written, and the key that seals it - the wallet's
    /// at-rest message key, set by `WalletManager` as its private key comes and goes. Behind a
    /// lock because saves run off the main actor (`ChatService.chatListSnapshotQueue`).
    private static var sealing: (walletAddress: String, key: SymmetricKey)?
    private static let sealingLock = NSLock()

    static func setSealing(_ newValue: (walletAddress: String, key: SymmetricKey)?) {
        sealingLock.lock()
        defer { sealingLock.unlock() }
        sealing = newValue
    }

    private static func sealingKey(for walletAddress: String) -> SymmetricKey? {
        sealingLock.lock()
        defer { sealingLock.unlock() }
        guard let sealing, sealing.walletAddress == walletAddress else { return nil }
        return sealing.key
    }

    /// Where the snapshots live: one file per account under Application Support. They were in
    /// UserDefaults, where a photo or voice last message carries its whole base64 payload - one
    /// account's snapshot ran to hundreds of KB, and together with the other accounts' it pushed
    /// UserDefaults past iOS's 4 MB limit, past which iOS refuses every write the app makes.
    static var defaultDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ChatListSnapshots", isDirectory: true)
    }

    static func load(walletAddress: String, directory: URL? = defaultDirectory) -> [Conversation] {
        guard let key = sealingKey(for: walletAddress),
              let url = fileURL(walletAddress, directory),
              let sealed = try? Data(contentsOf: url),
              let data = try? CryptoUtils.decrypt(sealed, using: key),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              readableVersions.contains(snapshot.version) else {
            return []
        }
        // the stubs this file holds: only these count as stubs, never a message someone sent that carries the marker
        // (audit 2026-12-10-5 U2)
        noteLoadedStubs(snapshot.conversations.compactMap { $0.lastMessage?.content }.filter(isStubShaped))

        return snapshot.conversations.map { cached in
            Conversation(
                id: cached.id,
                contact: cached.contact,
                messages: cached.lastMessage.map { [$0] } ?? [],
                unreadCount: cached.unreadCount
            )
        }
    }

    /// Writes nothing without the wallet's key: this file holds each chat's last message, so it
    /// is sealed or it isn't written.
    static func save(
        _ conversations: [Conversation],
        walletAddress: String,
        directory: URL? = defaultDirectory
    ) {
        guard let key = sealingKey(for: walletAddress) else { return }
        // A preview, not the chat (audit 2026-12-10-4 M12): a photo or voice note's file is left
        // out and the contact's backup photo too, so the file stays small and decodes fast at launch.
        let cachedConversations = conversations.map { conversation in
            var contact = conversation.contact
            contact.backupPhoto = nil
            return SnapshotConversation(
                id: conversation.id,
                contact: contact,
                lastMessage: conversation.lastMessage.map(previewOnly),
                unreadCount: conversation.unreadCount
            )
        }
        let snapshot = Snapshot(version: currentVersion, conversations: cachedConversations)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        // nothing changed since the last write: no seal, no write (audit 2026-12-10-4 M12)
        let digest = Data(SHA256.hash(data: data))
        let digestKey = walletAddress + "|" + (directory?.path ?? "")
        digestLock.lock()
        let unchanged = lastWrittenDigest[digestKey] == digest
        digestLock.unlock()
        guard !unchanged, let sealed = try? CryptoUtils.encrypt(data, using: key) else { return }
        // a write that failed (disk full, the phone locked) is tried again next time (audit 2026-12-10-5 L1)
        guard write(sealed, walletAddress: walletAddress, directory: directory) else { return }
        digestLock.lock()
        lastWrittenDigest[digestKey] = digest
        digestLock.unlock()
    }

    /// The digest of what each account's snapshot last wrote (audit 2026-12-10-4 M12).
    private static var lastWrittenDigest: [String: Data] = [:]
    private static let digestLock = NSLock()

    /// Marks a snapshot's media message whose file was left out. Such a row is only ever a preview:
    /// the store's copy wins every merge (`ChatService.preferMessage`), the store never takes it
    /// (`MessageStore`), and a copy read again replaces it (audit 2026-12-10-4 M12).
    private static let stubMarker = "\"kSnapshotStub\":true"

    /// The stub contents the snapshot loaded this run. A message carrying the marker is a stub only if it came from the
    /// snapshot: a sender can put the marker in their own text (audit 2026-12-10-5 U2).
    private static var loadedStubs: Set<String> = []
    private static let stubsLock = NSLock()

    /// Only what `previewOnly` writes: a file message whose content was emptied, carrying the marker. A v1
    /// snapshot's real message whose text holds the marker isn't one (audit 2026-12-10-6 R8).
    private static func isStubShaped(_ content: String) -> Bool {
        guard content.first == "{", content.utf8.count < 8192, content.contains(stubMarker),
              let data = content.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        return object["type"] as? String == "file"
            && object["content"] as? String == ""
            && object["kSnapshotStub"] as? Bool == true
    }

    private static func noteLoadedStubs(_ contents: [String]) {
        guard !contents.isEmpty else { return }
        stubsLock.lock()
        defer { stubsLock.unlock() }
        if loadedStubs.count > 2_000 { loadedStubs.removeAll() }
        loadedStubs.formUnion(contents)
    }

    /// True for a snapshot media message whose file was left out (`previewOnly`), loaded from the snapshot this run.
    static func isStub(_ content: String) -> Bool {
        guard content.first == "{", content.utf8.count < 8192, content.contains(stubMarker) else { return false }
        stubsLock.lock()
        defer { stubsLock.unlock() }
        return loadedStubs.contains(content)
    }

    /// `message` with a media file's bytes left out: its JSON keeps every other key (type, name,
    /// mimeType, the part tag), so the list's preview reads the same. Anything else as it was.
    private static func previewOnly(_ message: ChatMessage) -> ChatMessage {
        let content = message.content
        guard content.first == "{", content.utf8.count > 2048,
              let data = content.data(using: .utf8),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["type"] as? String == "file", object["content"] != nil else { return message }
        object["content"] = ""
        guard let slim = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
              var text = String(data: slim, encoding: .utf8), text.hasSuffix("}") else { return message }
        text.removeLast()
        text += (text.hasSuffix("{") ? "" : ",") + stubMarker + "}"
        return message.replacingContent(text)
    }

    /// The pinned groups and public chats as last shown, so their circles are there the moment K
    /// opens: both come from stores that take a second to open (chats are in the snapshot above, bots
    /// are always known). Sealed like it, since it holds group names.
    struct Pins: Codable, Equatable {
        struct Pin: Codable, Equatable {
            /// The group's id, or the room's name.
            let id: String
            let name: String
            let unread: Int
        }
        var groups: [Pin] = []
        var rooms: [Pin] = []
    }

    static func loadPins(walletAddress: String) -> Pins {
        guard let key = sealingKey(for: walletAddress),
              let url = pinsURL(walletAddress, defaultDirectory),
              let sealed = try? Data(contentsOf: url),
              let data = try? CryptoUtils.decrypt(sealed, using: key),
              let pins = try? JSONDecoder().decode(Pins.self, from: data) else { return Pins() }
        return pins
    }

    static func savePins(_ pins: Pins, walletAddress: String) {
        guard let key = sealingKey(for: walletAddress),
              let directory = defaultDirectory, let url = pinsURL(walletAddress, directory),
              let data = try? JSONEncoder().encode(pins),
              let sealed = try? CryptoUtils.encrypt(data, using: key) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? sealed.write(to: url, options: .atomic)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excluded = url
        try? excluded.setResourceValues(values)
    }

    private static func pinsURL(_ walletAddress: String, _ directory: URL?) -> URL? {
        fileURL(walletAddress, directory)?.deletingPathExtension().appendingPathExtension("pins")
    }

    static func clear(walletAddress: String, directory: URL? = defaultDirectory) {
        digestLock.lock()
        lastWrittenDigest = lastWrittenDigest.filter { !$0.key.hasPrefix(walletAddress + "|") }
        digestLock.unlock()
        if let pins = pinsURL(walletAddress, directory) { try? FileManager.default.removeItem(at: pins) }
        if let url = fileURL(walletAddress, directory) {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension(plaintextExtension))
        }
        UserDefaults.standard.removeObject(forKey: keyPrefix + walletAddress)
    }

    /// Removes every account's snapshot still in UserDefaults. Run once at launch before anything
    /// else writes (`WalletManager.init`). They were plaintext, and rebuilt from the message store
    /// at any time, so they aren't kept. Returns how many went.
    @discardableResult
    static func dropFromUserDefaults() -> Int {
        let defaults = UserDefaults.standard
        guard let id = Bundle.main.bundleIdentifier, let domain = defaults.persistentDomain(forName: id) else { return 0 }
        var dropped = 0
        for key in domain.keys where key.hasPrefix(keyPrefix) {
            defaults.removeObject(forKey: key)
            dropped += 1
        }
        return dropped
    }

    /// Deletes the snapshot files written before they were sealed, each chat's last message in
    /// plaintext, signed-in account or not. The message store rebuilds the list on the next load.
    static func removePlaintextSnapshots(directory: URL? = defaultDirectory) {
        guard let directory,
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == plaintextExtension {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func fileURL(_ walletAddress: String, _ directory: URL?) -> URL? {
        directory?.appendingPathComponent(walletAddress.replacingOccurrences(of: ":", with: "_") + ".sealed")
    }

    @discardableResult
    private static func write(_ data: Data, walletAddress: String, directory: URL?) -> Bool {
        guard let directory, let url = fileURL(walletAddress, directory) else { return false }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard (try? data.write(to: url, options: .atomic)) != nil else { return false }
        // rebuilt from the message store at any time: kept out of device backups
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = url
        try? target.setResourceValues(values)
        return true
    }
}
