import Foundation
import Combine

/// A post saved for later: the whole composer state, not just its text.
///
/// Stored per wallet and never sent anywhere - a draft is a private note to yourself until you
/// deliberately post it, so it has no on-chain footprint at all.
struct KaPostSavedDraft: Codable, Identifiable, Equatable {
    let id: UUID
    /// The in-progress text, i.e. what was in the editor when it was saved.
    var text: String
    /// Earlier segments of a thread, in order. Empty for a single post.
    var threadSegments: [String]
    /// The post being quoted, if the draft was written as a quote. Only the remote id is kept -
    /// the quoted post itself is re-fetched on open, so a draft never carries a stale copy.
    var quotedRemoteId: String?
    /// The post being REPLIED to, if the draft was written as a reply. Kept separate from
    /// `quotedRemoteId` rather than as one id plus a kind, so drafts saved before replies had a
    /// composer of their own still decode as the quotes they were - and a missing key decodes to
    /// nil, so nothing stored earlier is disturbed.
    var replyRemoteId: String?
    /// A poll's options and how long its voting stays open (audit 2026-12-28: only its question was kept).
    var pollOptions: [String]?
    var pollHours: Int?
    var savedAt: Date

    /// One line for the drafts list: the first segment that has anything in it.
    var preview: String {
        let first = ([text] + threadSegments).first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return (first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Everything this draft would post, for the "3 posts" count on its row.
    var segmentCount: Int {
        ([text] + threadSegments).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
    }
}

/// Local, per-wallet storage for saved post drafts.
///
/// Deliberately local-only and unsynced. A draft is unfinished writing; putting it on chain or in
/// a backup would publish something the author never chose to publish.
@MainActor
final class KaPostsDraftStore: ObservableObject {
    static let shared = KaPostsDraftStore()

    @Published private(set) var drafts: [KaPostSavedDraft] = []

    private let baseKey = "kachat_kaposts_drafts"
    /// The account `drafts` was read for. Every write goes under THIS account's key, and a write
    /// first reloads if the open account has changed, so one account's drafts never land under
    /// another's key.
    private var loadedWallet: String?
    private var walletCancellable: AnyCancellable?

    private init() {
        reload(for: Self.currentAddress)
        // Log Out, sign-in, import and switches all change `currentWallet`. `@Published` fires
        // before the value is stored, so the new address comes from the sink.
        walletCancellable = WalletManager.shared.$currentWallet
            .map { $0?.publicAddress ?? "" }
            .removeDuplicates()
            .sink { [weak self] address in
                guard let self else { return }
                let next: String? = address.isEmpty ? nil : address
                guard next != self.loadedWallet else { return }
                self.reload(for: next)
            }
    }

    private static var currentAddress: String? {
        guard let address = WalletManager.shared.currentWallet?.publicAddress, !address.isEmpty else { return nil }
        return address
    }

    private func key(for address: String) -> String {
        "\(baseKey)_\(address.replacingOccurrences(of: ":", with: "_"))"
    }

    /// A deleted wallet's drafts go with it.
    func deleteDrafts(forWalletAddress address: String) {
        UserDefaults.standard.removeObject(forKey: key(for: address))
        // and the copy set aside unreadable (audit 2026-12-10-5 L3)
        UserDefaults.standard.removeObject(forKey: key(for: address) + "_unreadable")
        if loadedWallet == address {
            drafts = []
            unreadableDrafts = []
            loadedWallet = nil
        }
    }

    /// Re-reads for whichever wallet is active now. Cheap and idempotent, so callers can just
    /// call it when a drafts surface appears rather than tracking wallet changes themselves.
    func reloadForCurrentWallet() {
        let address = Self.currentAddress
        if address != nil, loadedWallet == address, !drafts.isEmpty { return }
        reload(for: address)
    }

    /// Saved drafts of the loaded wallet this build couldn't read, written back unchanged (audit 2026-12-10-4 M1).
    private var unreadableDrafts: [Data] = []

    private func reload(for address: String?) {
        loadedWallet = address
        unreadableDrafts = []
        guard let address,
              let data = UserDefaults.standard.data(forKey: key(for: address)) else {
            drafts = []
            return
        }
        // One entry at a time; a blob that isn't a list is set aside, never written over (audit 2026-12-10-4 M1)
        let saved = SavedList.read(KaPostSavedDraft.self, from: data, key: key(for: address))
        unreadableDrafts = saved.unreadable
        drafts = saved.items.sorted { $0.savedAt > $1.savedAt }
    }

    /// Makes sure `drafts` belongs to the open account before it is changed and written.
    /// Returns false when no account is open (nothing may be written then).
    private func syncToCurrentWallet() -> Bool {
        let address = Self.currentAddress
        if address != loadedWallet { reload(for: address) }
        return address != nil
    }

    /// Saves a new draft, or updates `id` when re-saving one that was opened for editing.
    @discardableResult
    func save(
        id: UUID? = nil,
        text: String,
        threadSegments: [String],
        quotedRemoteId: String?,
        replyRemoteId: String? = nil,
        pollOptions: [String]? = nil,
        pollHours: Int? = nil
    ) -> KaPostSavedDraft? {
        let hasContent = !([text] + threadSegments)
            .allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard hasContent, syncToCurrentWallet() else { return nil }

        let draft = KaPostSavedDraft(
            id: id ?? UUID(),
            text: text,
            threadSegments: threadSegments,
            quotedRemoteId: quotedRemoteId,
            replyRemoteId: replyRemoteId,
            pollOptions: pollOptions,
            pollHours: pollHours,
            savedAt: Date()
        )
        drafts.removeAll { $0.id == draft.id }
        drafts.insert(draft, at: 0)
        persist()
        return draft
    }

    /// Saves `text` as a new draft of `address`, whichever account is open now: the words of a
    /// scheduled post's edit that couldn't be scheduled, kept with the account the post belonged
    /// to after a switch (audit 2026-12-01 M5). False, nothing written, when there's no text or
    /// that account is no longer on this phone.
    @discardableResult
    func saveRescued(text: String, forWallet address: String) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !address.isEmpty else { return false }
        if address == Self.currentAddress {
            return save(text: text, threadSegments: [], quotedRemoteId: nil) != nil
        }
        guard WalletManager.shared.savedAccounts.contains(where: { WalletManager.isSameAccount($0.publicAddress, address) }) else { return false }
        let storeKey = key(for: address)
        let saved = UserDefaults.standard.data(forKey: storeKey)
            .map { SavedList.read(KaPostSavedDraft.self, from: $0, key: storeKey) }
        var stored = saved?.items ?? []
        stored.insert(KaPostSavedDraft(
            id: UUID(), text: text, threadSegments: [], quotedRemoteId: nil, replyRemoteId: nil, savedAt: Date()
        ), at: 0)
        // what this build can't read is written back as it was (audit 2026-12-10-4 M1)
        return SavedList.save(stored, keeping: saved?.unreadable ?? [], key: storeKey)
    }

    func delete(_ id: UUID) {
        guard syncToCurrentWallet(), drafts.contains(where: { $0.id == id }) else { return }
        drafts.removeAll { $0.id == id }
        persist()
    }

    private func persist() {
        // Written under the account the list was read for, never whatever is current now.
        guard let address = loadedWallet, address == Self.currentAddress else { return }
        SavedList.save(drafts, keeping: unreadableDrafts, key: key(for: address))
    }
}
