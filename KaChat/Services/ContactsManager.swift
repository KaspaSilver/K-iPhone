import Foundation
import UIKit

@MainActor
final class ContactsManager: ObservableObject {
    static let shared = ContactsManager()

    @Published var contacts: [Contact] = [] {
        didSet { rebuildAddressIndex() }
    }

    /// Address -> contact, rebuilt whenever `contacts` changes.
    ///
    /// `getContact(byAddress:)` used to be a linear scan of `contacts`, and it is called from 27
    /// view bodies - three times per avatar per render pass - and once per ingested message. With
    /// a few hundred contacts that was tens of thousands of string compares on every publish
    /// burst, multiplying the cost of everything that renders a person. Contacts change rarely
    /// and are looked up constantly, so the index is rebuilt on write and free on read. Keeps the
    /// first occurrence of an address, matching what `first(where:)` returned.
    private var contactsByAddress: [String: Contact] = [:]

    /// The saved entries of `key` this build couldn't read, written back unchanged with every save (audit 2026-12-10-4 M1).
    private var unreadableContacts: (key: String?, entries: [Data]) = (nil, [])

    /// Saves `list` under `key` with that key's unreadable entries kept (audit 2026-12-10-4 M1).
    private func writeContacts(_ list: [Contact], key: String) {
        let kept = unreadableContacts.key == key ? unreadableContacts.entries : []
        SavedList.save(list, keeping: kept, key: key, defaults: userDefaults)
    }

    private func rebuildAddressIndex() {
        var index: [String: Contact] = [:]
        index.reserveCapacity(contacts.count)
        for contact in contacts where index[contact.address] == nil {
            index[contact.address] = contact
        }
        contactsByAddress = index
    }
    @Published private(set) var contactBalances: [String: UInt64] = [:]

    private let userDefaults = UserDefaults.standard
    private let legacyContactsKey = "kachat_contacts"
    private let contactsKeyPrefix = "kachat_contacts_wallet_"
    private let deletedAddressesKeyPrefix = "kachat_deleted_contacts_wallet_"
    private let deletedTxIdsKeyPrefix = "kachat_deleted_contact_txids_wallet_"
    private let deletedAtKeyPrefix = "kachat_deleted_contacts_at_wallet_"
    /// Addresses of permanently-deleted contacts for the active wallet, kept even after the
    /// `Contact` itself is gone - matches Android's `DeletedContactEntity` tombstone, so an
    /// incoming message or handshake from a deleted address never silently recreates the contact.
    private var deletedAddresses: Set<String> = []
    /// Address -> the txIds mined at exactly `deletedAtByAddress[address]`.
    ///
    /// Kaspa's per-sender block_time is not strictly monotonic, so two different transactions can
    /// share the deletion instant: the last one we had before deleting, and a genuinely new
    /// handshake that happens to land in the same millisecond. `blockTime <= deletedAt` alone
    /// cannot tell them apart and drops the new one. These are the ids that were already ours at
    /// that instant, so anything else sharing it is new. Android has always carried this
    /// (DeletedContactEntity.deletedAtTxIds); iOS was the one comparing on time alone.
    private var deletedTxIdsByAddress: [String: Set<String>] = [:]

    /// Address -> when it was tombstoned (ms). See `isDeletedAsOf(_:txId:blockTime:)`.
    private var deletedAtByAddress: [String: Int64] = [:]
    private var activeWalletAddress: String?
    private var lastMessageSaveWorkItem: DispatchWorkItem?
    private let lastMessageSaveDelay: TimeInterval = 0.6
    private var sharedSyncWorkItem: DispatchWorkItem?
    private var pushUpdateWorkItem: DispatchWorkItem?
    private let sharedSyncDelay: TimeInterval = 0.8
    private let pushUpdateDelay: TimeInterval = 0.8
    private var lastSharedSyncAt: Date?
    private var lastPushUpdateAt: Date?
    private let minSharedSyncInterval: TimeInterval = 5.0
    private let minPushUpdateInterval: TimeInterval = 5.0
    private var balanceFetchInFlight: Set<String> = []
    private var balanceLastFetch: [String: Date] = [:]
    private let balanceMinInterval: TimeInterval = 30.0

    private init() {
        contacts = []
        Task.detached(priority: .utility) { CacheManager.removeRetiredContactPhotos() }
    }

    var activeContacts: [Contact] {
        contacts
    }

    /// True when `address` is tombstoned at all - use this only for "should this address appear
    /// in a list", never to decide whether incoming on-chain activity may land. For that, use
    /// `isDeletedAsOf(_:blockTime:)`, which lets genuinely NEW activity through.
    func isAddressDeleted(_ address: String) -> Bool {
        deletedAddresses.contains(address)
    }

    /// Lifts the tombstone - the conversation is live again - but keeps the deletion instant as
    /// a history floor.
    ///
    /// Called when a handshake that post-dates the deletion is accepted: the other side has
    /// re-initiated contact and we let it through, so every later message from them must land
    /// normally rather than hitting the tombstone again. What came BEFORE the deletion stays
    /// deleted: re-fetching it brought back the old chat, your own old messages included, and
    /// those made the new request look like a chat you had already accepted - it skipped
    /// Message Requests (`isDeletedAsOf` still suppresses below the floor). A deliberate add
    /// (`addContact`) clears the floor too.
    ///
    /// `startingNow` (a bot added back) moves the floor up to now: what came while it was deleted stays out too. Two minutes
    /// back, so a phone clock running ahead of the network's doesn't hold off the first answers.
    func clearDeletionTombstone(_ address: String, startingNow: Bool = false) {
        guard deletedAddresses.remove(address) != nil else { return }
        if startingNow {
            let floor = Int64(Date().timeIntervalSince1970 * 1000) - 120_000
            if floor > deletedAtByAddress[address] ?? 0 {
                deletedAtByAddress[address] = floor
                deletedTxIdsByAddress[address] = []
            }
        }
        saveDeletedAddresses()
    }

    /// Whether activity mined at `blockTime` should be suppressed for `address`.
    ///
    /// A tombstone exists to stop a DELETED conversation silently coming back when the indexer
    /// re-serves its history - not to blacklist the person. A handshake or message sent AFTER the
    /// deletion is a new request, and blocking it meant deleting a chat quietly made you
    /// unreachable to that person forever, with nothing on either end to show why. Matches
    /// Android's `isTombstoned`, which has always compared against `deletedAt`.
    ///
    /// `blockTime` of 0/nil means "no time in hand" and is treated as pre-deletion, i.e. still
    /// suppressed - the conservative choice, since that is the re-serve case.
    func isDeletedAsOf(_ address: String, txId: String?, blockTime: Int64?) -> Bool {
        let tombstoned = deletedAddresses.contains(address)
        // a chat reopened after a deletion keeps its deletion instant as a floor
        guard tombstoned || deletedAtByAddress[address] != nil else { return false }
        guard let blockTime, blockTime > 0, let deletedAt = deletedAtByAddress[address] else { return tombstoned }
        if blockTime < deletedAt { return true }
        // Same instant as the deletion: suppress only what was already ours then. See
        // `deletedTxIdsByAddress` for why time alone is not enough.
        if blockTime == deletedAt {
            guard let txId, !txId.isEmpty else { return true }
            return deletedTxIdsByAddress[address]?.contains(txId) ?? true
        }
        return false
    }

    /// Snapshot of every deletion tombstone, carried in chat-history backups so a restore on
    /// any device (fresh install included) skips chats the user deleted.
    var deletedAddressSnapshot: [String] {
        Array(deletedAddresses)
    }

    func refreshBalance(for address: String, force: Bool = false) async {
        if !force, let last = balanceLastFetch[address], Date().timeIntervalSince(last) < balanceMinInterval {
            return
        }
        guard !balanceFetchInFlight.contains(address) else { return }
        balanceFetchInFlight.insert(address)
        defer { balanceFetchInFlight.remove(address) }

        do {
            let read = try await NodePoolService.shared.getUtxosByAddressesSourced([address])
            // an empty answer from the REST API alone isn't their 0 (audit 2026-12-08-5 L35)
            if read.fromRest, read.utxos.isEmpty { return }
            let utxos = read.utxos
            let total = utxos.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
            contactBalances[address] = total
            balanceLastFetch[address] = Date()
            WalletManager.shared.updateBalanceIfCurrentWallet(address: address, utxos: utxos)
        } catch {
            // Ignore balance fetch failures
        }
    }

    // MARK: - Public Methods

    func setActiveWalletAddress(_ walletAddress: String?) {
        let normalizedAddress = normalizeWalletAddress(walletAddress)
        guard activeWalletAddress != normalizedAddress else {
            return
        }

        cancelPendingSaves()
        activeWalletAddress = normalizedAddress
        contactBalances = [:]
        balanceLastFetch = [:]
        balanceFetchInFlight = []
        loadContacts()
        // Right after the contacts load: its one-time migration reads their old phone-contact names.
        AddressBookManager.shared.setActiveWalletAddress(normalizedAddress)
        // The coins scheduled KaPosts hold, for every builder from launch on - not first when
        // the KaPosts page renders, and never the previous wallet's (from KaPost).
        KaPostsScheduledStore.shared.reloadForCurrentWallet()
        loadDeletedAddresses()

        if normalizedAddress == nil {
            SharedDataManager.syncContactsForExtension()
        }
        // The hourly profile rescan belongs to the signed-in account (audit 2026-11-25 B19: it
        // used to tick on the sign-in screen): it stops with the account and starts with the next
        // one while the app is open. Foregrounding starts it as before (`KaChatApp`).
        stopProfileRescans()
        if normalizedAddress != nil, UIApplication.shared.applicationState == .active {
            startProfileRescans()
        }
    }

    func clearInMemoryContacts(syncShared: Bool = true, updatePush: Bool = false) {
        cancelPendingSaves()
        contacts = []
        contactBalances = [:]
        balanceLastFetch = [:]
        balanceFetchInFlight = []
        if syncShared {
            SharedDataManager.syncContactsForExtension()
        }
        if updatePush {
            Task {
                await PushNotificationManager.shared.updateWatchedAddresses()
            }
        }
    }

    func deletePersistedContacts(forWalletAddress walletAddress: String) {
        guard let normalizedAddress = normalizeWalletAddress(walletAddress) else { return }
        let key = contactsKey(forNormalizedWalletAddress: normalizedAddress)
        userDefaults.removeObject(forKey: key)
        // the copy set aside unreadable goes too (audit 2026-12-10-5 L3)
        userDefaults.removeObject(forKey: key + "_unreadable")
        userDefaults.removeObject(forKey: deletedAddressesKey(forNormalizedWalletAddress: normalizedAddress))
        userDefaults.removeObject(forKey: deletedAtKey(forNormalizedWalletAddress: normalizedAddress))
        userDefaults.removeObject(forKey: deletedTxIdsKey(forNormalizedWalletAddress: normalizedAddress))
        // `profileRescanKey` files it under the address as the wallet holds it
        for address in Set([walletAddress, normalizedAddress]) {
            userDefaults.removeObject(forKey: "kachat_contact_profile_rescan_\(address)")
        }

        if activeWalletAddress == normalizedAddress {
            clearInMemoryContacts(syncShared: true, updatePush: false)
            deletedAddresses = []
            deletedAtByAddress = [:]
            deletedTxIdsByAddress = [:]
        }
    }

    /// Whether a wallet has contacts saved on this device, the active one or not. A list that
    /// can't be decoded counts as having some, so nobody treats it as nothing to lose.
    func hasPersistedContacts(forWalletAddress walletAddress: String) -> Bool {
        guard let normalizedAddress = normalizeWalletAddress(walletAddress),
              let data = userDefaults.data(forKey: contactsKey(forNormalizedWalletAddress: normalizedAddress)) else {
            return false
        }
        guard let contacts = try? JSONDecoder().decode([Contact].self, from: data) else { return true }
        return !contacts.isEmpty
    }

    func loadContacts() {
        guard let contactsKey = activeContactsKey else {
            contacts = []
            return
        }

        // Read one entry at a time: an entry this build can't read is kept as it was and written
        // back with every save, never dropped; a blob that isn't a list is set aside (audit 2026-12-10-4 M1).
        unreadableContacts = (contactsKey, [])
        if let scopedData = userDefaults.data(forKey: contactsKey) {
            let saved = SavedList.read(Contact.self, from: scopedData, key: contactsKey, defaults: userDefaults)
            unreadableContacts = (contactsKey, saved.unreadable)
            let migrated = migrateLegacyDefaultAliases(saved.items, contactsKey: contactsKey)
            // Contacts of the other network (created for mainnet senders whose pushes reached
            // this account after a switch to testnet) are not this account's - drop them.
            let onNetwork = migrated.filter { NetworkType.isOnActiveNetwork($0.address) }
            if onNetwork.count < migrated.count {
                writeContacts(onNetwork, key: contactsKey)
                AppLog.log("[ContactsManager] Removed %d contacts that belong to the other network",
                      migrated.count - onNetwork.count)
            }
            contacts = sortContacts(clearKasDomainAliases(onNetwork, contactsKey: contactsKey))
            return
        }

        // One-time migration from the legacy single-account key to the active wallet-scoped key.
        //
        // ONLY when no wallet-scoped key exists yet. The legacy blob predates per-wallet scoping,
        // so it belongs to whichever account was in use before the upgrade - and nothing in the
        // blob says which one that was. Handing it to "whichever account happens to load first"
        // is a coin flip, and on a device with more than one account it is a cross-account leak:
        // load an empty account first and it absorbs the other account's contacts, which is
        // exactly the symptom reported after a rebuild.
        //
        // With exactly one account on the device, that account IS the owner and the migration is
        // safe. With more than one it is unassignable, so the blob is left alone - untouched
        // rather than given to the wrong account.
        //
        // The test is the ACCOUNT COUNT, not "has any wallet written contacts yet". The latter
        // reads the same most of the time and is wrong in one case that matters: a second account
        // that saves an empty list writes a scoped key of its own, which would then block the
        // first account from ever collecting the contacts that are genuinely its.
        guard WalletManager.shared.savedAccounts.count <= 1 else {
            contacts = []
            return
        }
        if let legacyData = userDefaults.data(forKey: legacyContactsKey),
           let decodedLegacy = SavedList.decodeEach(Contact.self, from: legacyData) {
            let migrated = migrateLegacyDefaultAliases(decodedLegacy.items, contactsKey: nil)
            contacts = sortContacts(migrated)
            // unreadable legacy entries move with the rest (audit 2026-12-10-4 M1)
            unreadableContacts = (contactsKey, decodedLegacy.unreadable)
            if SavedList.save(migrated, keeping: decodedLegacy.unreadable, key: contactsKey, defaults: userDefaults) {
                userDefaults.removeObject(forKey: legacyContactsKey)
            }
            return
        }

        contacts = []
    }

    /// One-time upgrade for contacts created before the default-alias format changed from a raw
    /// last-8-characters fallback (e.g. "a1b2c3d4") to Android's "kaspa:xxxx....xxxx" style —
    /// only touches aliases that still exactly match the OLD auto-generated value, leaving
    /// anything the user typed or a resolved KNS domain set alone. Persists the rewrite back to
    /// `contactsKey` (when given) so this only actually runs once per device.
    private func migrateLegacyDefaultAliases(_ input: [Contact], contactsKey: String?) -> [Contact] {
        var didMigrate = false
        let migrated = input.map { contact -> Contact in
            guard contact.address.count > 8, contact.alias == String(contact.address.suffix(8)) else {
                return contact
            }
            var updated = contact
            updated.alias = Contact.generateDefaultAlias(from: contact.address)
            didMigrate = true
            return updated
        }
        if didMigrate, let contactsKey {
            writeContacts(migrated, key: contactsKey)
        }
        return migrated
    }

    /// 5.2, once per account: a contact whose name is just a .kas domain - which is how every
    /// automatically named contact got its name before - goes back to unnamed, so it shows as
    /// its address like everyone without a .kachat name (`KNSService.showsDomainNamesAsIdentity`).
    /// A name linked from the Contacts app is left alone. Flagged per account rather than
    /// re-checked every launch, so a .kas-looking name typed after the update stays.
    /// Every load, not once: a `.kas` name can come back later - from an old backup or an older
    /// build - and it must not stay (a removed one kept
    /// reappearing). The person is then shown by their .kachat name or address until named.
    private func clearKasDomainAliases(_ input: [Contact], contactsKey: String) -> [Contact] {
        var didClear = false
        let cleared = input.map { contact -> Contact in
            guard Contact.isKasDomainName(contact.alias) else {
                return contact
            }
            var updated = contact
            updated.alias = Contact.generateDefaultAlias(from: contact.address)
            didClear = true
            return updated
        }
        if didClear {
            writeContacts(cleared, key: contactsKey)
            // The notification extension names senders from its own copy - refresh it too.
            scheduleSharedSync()
        }
        return cleared
    }

    func addContact(address: String, alias: String = "", isAutoAdded: Bool = false) throws -> Contact {
        // Validate address format
        guard isValidKaspaAddress(address) else {
            throw KasiaError.invalidAddress
        }
        // A deliberate add is of the network the app runs on: a chat with the other network's
        // address is never read and is dropped on the next launch (IOS-063).
        guard isAutoAdded || KaspaAddress.isValidOnActiveNetwork(address) else {
            throw KasiaError.invalidAddress
        }

        // Never the account itself - there is no one to talk to. Another of the user's OWN
        // accounts is refused only for the auto-add paths: a message from your second
        // account would otherwise add it silently, which is how a
        // blank account turned up among the contacts of a real one, reading as a stranger.
        // A deliberate add is different: chatting between your own accounts is a real thing
        // to do (moving funds, trying the app from a fresh account), and the person typing the
        // address knows whose it is.
        let refused = isAutoAdded ? isOwnAccountAddress(address) : isActiveWalletAddress(address)
        guard !refused else {
            // Its own error, not `invalidAddress`: the address is perfectly valid, and telling
            // someone their own address is malformed sends them looking for a typo that is not
            // there. The auto-add callers use `try?`, so for them this is simply a silent skip.
            throw KasiaError.ownAccountAddress
        }

        // A deliberate (non-auto) add explicitly un-does a prior permanent delete's tombstone -
        // the block on auto-recreation is only meant to stop silent resurrection from incoming
        // activity, not to stop the user from choosing to message this address again.
        if !isAutoAdded, deletedAddresses.contains(address) || deletedAtByAddress[address] != nil {
            deletedAddresses.remove(address)
            deletedAtByAddress.removeValue(forKey: address)
            deletedTxIdsByAddress.removeValue(forKey: address)
            saveDeletedAddresses()
        }

        // Check for duplicates
        if let existingIndex = contacts.firstIndex(where: { $0.address == address }) {
            if !isAutoAdded && contacts[existingIndex].isAutoAdded {
                contacts[existingIndex].isAutoAdded = false
                let trimmedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedAlias.isEmpty {
                    contacts[existingIndex].alias = trimmedAlias
                }
                saveContacts(publishContacts: true)
            }
            return contacts[existingIndex]
        }

        let contact = Contact(
            address: address,
            alias: alias,
            addedAt: Date(),
            isAutoAdded: isAutoAdded
        )

        contacts.append(contact)
        saveContacts()

        return contact
    }

    func updateContact(_ contact: Contact) {
        if let index = contacts.firstIndex(where: { $0.id == contact.id }) {
            contacts[index] = contact
            saveContacts()
        }
    }

    func updateContactLastMessage(_ contactId: UUID, at date: Date) {
        if let index = contacts.firstIndex(where: { $0.id == contactId }) {
            contacts[index].lastMessageAt = date
            scheduleLastMessageSave()
        }
    }

    /// Permanently deletes a contact: purges every local message with them and tombstones their
    /// address so a future incoming message or handshake can't silently recreate the conversation.
    /// Matches Android's `ChatRepository.deleteChat` - not reversible, unlike the old archive.
    func deleteContact(_ contact: Contact) {
        // Your own address is your chat with yourself, which cannot be deleted (see
        // `ChatService.ensureSelfConversation`). A backstop behind the UI, which never offers it.
        if let mine = WalletManager.shared.currentWallet?.publicAddress,
           contact.address.lowercased() == mine.lowercased() {
            return
        }
        deletedAddresses.insert(contact.address)
        // Stamped in the indexer's BLOCK-TIME clock, not the wall clock, and the two are not
        // interchangeable. Mixing them is what Android hit first: a device whose clock runs ahead
        // of the chain stamps a tombstone in the future, and a genuinely new re-handshake arriving
        // before the clocks converge gets dropped as history. So the stamp is the newest block
        // time actually seen in this conversation, and the wall clock is only the fallback for a
        // conversation with nothing in it - where there is no history to suppress anyway.
        let conversationMessages = ChatService.shared.conversations
            .first(where: { $0.contact.address == contact.address })?
            .messages ?? []
        let newestSeen = conversationMessages.map { Int64(clamping: $0.blockTime) }.max() ?? 0
        let deletedAt = newestSeen > 0 ? newestSeen : Int64(Date().timeIntervalSince1970 * 1000)
        deletedAtByAddress[contact.address] = deletedAt
        // The ids already ours at that instant, so a new transaction sharing it is recognisable.
        deletedTxIdsByAddress[contact.address] = Set(
            conversationMessages.filter { Int64(clamping: $0.blockTime) == deletedAt }.map(\.txId).filter { !$0.isEmpty }
        )
        saveDeletedAddresses()
        // A deleted chat is no longer one you accepted: if they start a new one, it's a Message
        // Request like any stranger's.
        ChatService.shared.forgetChatAcceptance(contact.address)
        // The contact leaves the list immediately; the store delete runs off the main thread. The
        // `deletedAtByAddress` marker above is what keeps the old history from being re-fetched
        // in the meantime, so nothing depends on the delete having finished first.
        let address = contact.address
        Task { await MessageStore.shared.deleteConversation(contactAddress: address) }
        contacts.removeAll { $0.id == contact.id }
        saveContacts()
    }

    func deleteAllContacts() {
        contacts.removeAll()
        unreadableContacts = (nil, [])
        if let contactsKey = activeContactsKey {
            userDefaults.removeObject(forKey: contactsKey)
        } else {
            userDefaults.removeObject(forKey: legacyContactsKey)
        }
        saveContacts()
    }

    func getContact(byAddress address: String) -> Contact? {
        contactsByAddress[address]
    }

    /// The one display-name rule for any Kaspa address, used everywhere a person is named:
    /// the name the user assigned this contact, else their KNS domain, else the short address.
    /// Nothing auto-populates a contact's name, so an address with a domain shows the domain
    /// until the user deliberately renames it. Since 5.2 the KNS step is always empty
    /// (`KNSService.showsDomainNamesAsIdentity`): no assigned name means the address, until
    /// .kachat names exist.
    func displayName(for address: String) -> String {
        if let bot = KaChatBot.name(for: address) { return bot }
        if isOwnChattingAddress(address) { return identityName(for: address) }
        if let assigned = getContact(byAddress: address)?.assignedName { return assigned }
        if let saved = AddressBookManager.shared.entry(for: address)?.customName { return saved }
        return identityName(for: address)
    }

    /// Same rule, when the caller already has the `Contact` in hand. A name you gave the chat
    /// wins; then the address's Address Book name; then who it is on chain.
    func displayName(for contact: Contact) -> String {
        if isOwnChattingAddress(contact.address) { return identityName(for: contact.address) }
        if let assigned = contact.assignedName { return assigned }
        if let saved = AddressBookManager.shared.entry(for: contact.address)?.customName { return saved }
        return identityName(for: contact.address)
    }

    /// Your own chatting address goes by who you are on chain - your .kachat domain, else the
    /// short address - never a contact or Address Book name (the chat LIST names that chat
    /// "Your Address" itself). So the self chat's header reads kaspero.kachat the moment the
    /// domain exists, and the plain address before it.
    private func isOwnChattingAddress(_ address: String) -> Bool {
        address.lowercased() == WalletManager.shared.currentWallet?.publicAddress.lowercased()
    }

    /// Who an address is when you haven't named it yourself. On testnet that is its `.kachat`
    /// name (KACHAT_NAMES.md section 7) - KNS is not consulted there; elsewhere the KNS domain
    /// as before. Otherwise the short address.
    private func identityName(for address: String) -> String {
        if KachatNamesService.isEnabled {
            if let label = KachatNamesRegistry.shared.cachedIdentity(for: address)?.label {
                return KachatNameLabel.display(label)
            }
            return Contact.generateDefaultAlias(from: address)
        }
        return Contact.generateDefaultAlias(from: address)
    }

    /// The accepted/established-contact predicate shared by the stranger-gating features:
    /// true for contacts the user added themselves, or ones the user has ever sent a message
    /// to (which includes accepting their handshake - the handshake response IS an outgoing
    /// message). False only for auto-added, never-replied-to strangers. Used by the photo
    /// auto-display gate below and by link-preview auto-fetch gating (Decision 5A).
    func isAcceptedContact(_ contact: Contact) -> Bool {
        !contact.isAutoAdded || contact.hasSentOutgoingMessage
    }

    private static let photoUnlockDelay: TimeInterval = 600

    /// The one rule for photos from someone, with no setting to change it: until you have both
    /// sent a message and 10 minutes have passed, each photo waits behind a Tap to View tile
    /// (`HeldPhotoTile`; owner, 2026-11-26), then they show by themselves. nil until both of you
    /// have.
    func photosUnlockDate(for address: String, messages: [ChatMessage]) -> Date? {
        if let stored = getContact(byAddress: address)?.photosUnlockDate { return stored }
        let sent = messages.filter {
            $0.messageType != .handshake && $0.deliveryStatus != .failed && $0.deliveryStatus != .pending
        }
        guard let firstOutgoing = sent.filter({ $0.isOutgoing }).map(\.timestamp).min(),
              let firstIncoming = sent.filter({ !$0.isOutgoing }).map(\.timestamp).min() else { return nil }
        return max(firstOutgoing, firstIncoming).addingTimeInterval(Self.photoUnlockDelay)
    }

    func storePhotosUnlockDate(_ date: Date, for address: String) {
        guard let index = contacts.firstIndex(where: { $0.address == address }),
              contacts[index].photosUnlockDate == nil else { return }
        contacts[index].photosUnlockDate = date
        saveContacts()
    }

    // MARK: - Hourly profile rescan

    private static let profileRescanInterval: TimeInterval = 3600
    private var profileRescanTask: Task<Void, Never>?

    /// While the app is open: everyone's profile looked up again once an hour, so a new name,
    /// avatar, banner or bio shows without anyone asking for it.
    func startProfileRescans() {
        guard profileRescanTask == nil, activeWalletAddress != nil else { return }
        profileRescanTask = Task { @MainActor [weak self] in
            // Launch and foregrounding have enough to do first.
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            while !Task.isCancelled {
                guard let self else { return }
                // signed out meanwhile: nothing to rescan until the next account starts it again
                guard WalletManager.shared.currentWallet != nil else {
                    self.profileRescanTask = nil
                    return
                }
                let wait = self.secondsUntilProfileRescan()
                if wait > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    continue
                }
                // not while K isn't in front: the turn waits (audit 2026-12-10 M8)
                guard UIApplication.shared.applicationState == .active else {
                    try? await Task.sleep(nanoseconds: 60_000_000_000)
                    continue
                }
                await self.rescanProfiles()
            }
        }
    }

    func stopProfileRescans() {
        profileRescanTask?.cancel()
        profileRescanTask = nil
    }

    private var profileRescanKey: String {
        "kachat_contact_profile_rescan_\(WalletManager.shared.currentWallet?.publicAddress ?? "")"
    }

    private func secondsUntilProfileRescan() -> TimeInterval {
        guard WalletManager.shared.currentWallet != nil else { return 60 }
        let last = UserDefaults.standard.double(forKey: profileRescanKey)
        return last + Self.profileRescanInterval - Date().timeIntervalSince1970
    }

    private func rescanProfiles() async {
        let key = profileRescanKey
        // Stamped first, so one that's cut off waits for its turn rather than restarting at once.
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
        var addresses = Set(activeContacts.map(\.address))
        addresses.formUnion(AddressBookManager.shared.entries.map(\.address))
        guard !addresses.isEmpty else { return }
        if KachatNamesService.isEnabled, await rescanProfilesInBatch(Array(addresses)) { return }
        for address in addresses {
            guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { return }
            await rescanProfile(address: address)
            // One at a time, with room between them: this runs alongside everything else.
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    /// Everyone's profile in one request per 200 (`/identity/batch`), not one per contact (audit 2026-12-10 M8). The
    /// social pictures are looked up afresh only where the profile's links changed; the rest come from the resolver's
    /// cache (which asks again once its answer is old), and the pictures held get their conditional check as before.
    /// False when the batch isn't served: the caller asks one by one.
    private func rescanProfilesInBatch(_ addresses: [String]) async -> Bool {
        let registry = KachatNamesRegistry.shared
        var before: [String: (avatar: String?, banner: String?, bio: String?)] = [:]
        for address in addresses {
            let key = address.lowercased()
            guard let links = registry.cachedIdentityWithoutLookup(for: key)?.profile else { continue }
            before[key] = (links.avatar, links.banner, links.bio)
        }
        guard let found = await registry.refreshIdentities(addresses: addresses) else { return false }
        let resolver = KachatSocialImageResolver.shared
        for (address, identity) in found {
            guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { return true }
            guard let links = identity.profile else { continue }
            let old = before[address]
            let linksChanged = old?.avatar != links.avatar || old?.banner != links.banner || old?.bio != links.bio
            var pictures: [String] = []
            if linksChanged {
                let answers = await resolver.rescan([links.avatar, links.banner, links.bio])
                if let link = links.avatar, let url = answers[link]?.avatar { pictures.append(url) }
                if let link = links.banner, let url = answers[link]?.banner { pictures.append(url) }
            } else {
                if let url = resolver.profile(for: links.avatar, address: address, allowLookUp: true)?.avatar { pictures.append(url) }
                if let url = resolver.profile(for: links.banner, address: address, allowLookUp: true)?.banner { pictures.append(url) }
            }
            guard !pictures.isEmpty else { continue }
            await KNSProfileImageCacheControl.refreshIfChanged(pictures)
            // room between them: this runs alongside everything else
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return true
    }

    /// The on-chain profile (which links it uses) asked for again, each link's avatar, banner and
    /// bio looked up again, and both pictures checked - so a change shows everywhere this person
    /// appears. A picture is downloaded again only when it changed (a new link downloads when it
    /// next shows; the same link gets a conditional check), not every hour (audit 2026-11-25 B17).
    private func rescanProfile(address: String) async {
        var pictures: [String] = []
        if KachatNamesService.isEnabled {
            if let links = await KachatNamesRegistry.shared.refreshIdentity(address: address)?.profile {
                let answers = await KachatSocialImageResolver.shared.rescan([links.avatar, links.banner, links.bio])
                if let link = links.avatar, let url = answers[link]?.avatar { pictures.append(url) }
                if let link = links.banner, let url = answers[link]?.banner { pictures.append(url) }
            }
        }
        await KNSProfileImageCacheControl.refreshIfChanged(pictures)
    }

    /// Marks that the user has sent at least one outgoing message to this contact, which
    /// establishes trust for features like photo auto-display even if they were auto-added.
    func markHasSentOutgoingMessage(address: String) {
        guard let index = contacts.firstIndex(where: { $0.address == address }),
              !contacts[index].hasSentOutgoingMessage else { return }
        contacts[index].hasSentOutgoingMessage = true
        saveContacts()
    }

    func getOrCreateContact(address: String, alias: String = "") -> Contact {
        if let existing = getContact(byAddress: address) {
            return existing
        }

        // Auto-add new contact
        let contact = Contact(
            address: address,
            alias: alias,
            addedAt: Date(),
            isAutoAdded: true
        )

        contacts.append(contact)
        saveContacts()

        return contact
    }

    func searchContacts(_ query: String) -> [Contact] {
        guard !query.isEmpty else { return contacts }

        let lowercasedQuery = query.lowercased()
        return contacts.filter {
            $0.alias.lowercased().contains(lowercasedQuery) ||
            $0.address.lowercased().contains(lowercasedQuery)
        }
    }

    // MARK: - Validation

    func isValidKaspaAddress(_ address: String) -> Bool {
        // Use proper Kaspa bech32 validation
        return KaspaAddress.isValid(address)
    }

    // MARK: - Private Methods

    private func saveContacts(
        syncShared: Bool = true,
        updatePush: Bool = true,
        publishContacts: Bool = false
    ) {
        if publishContacts {
            // Force a @Published emission for in-place element mutations.
            contacts = Array(contacts)
        }

        if let contactsKey = activeContactsKey {
            writeContacts(contacts, key: contactsKey)
        }

        // Sync contacts to shared container for notification extension
        if syncShared {
            scheduleSharedSync()
        }

        // Update push notification watched addresses
        if updatePush {
            schedulePushUpdate()
        }
    }

    /// True when this address belongs to the user themselves: the wallet in use, or any account
    /// saved on this device.
    ///
    /// Both halves matter. The active wallet is the obvious one; the saved list is the one that
    /// was missing, and it is the one that leaks - a second account is still "you", and adding it
    /// as a contact both clutters the list and invites messaging yourself by a route the app does
    /// not otherwise offer.
    private func isOwnAccountAddress(_ address: String) -> Bool {
        guard let normalized = normalizeWalletAddress(address) else { return false }
        if let activeWalletAddress, activeWalletAddress == normalized { return true }
        return WalletManager.shared.savedAccounts.contains {
            normalizeWalletAddress($0.publicAddress) == normalized
        }
    }

    /// The account in use right now - the one address that can never be a contact of itself.
    private func isActiveWalletAddress(_ address: String) -> Bool {
        guard let normalized = normalizeWalletAddress(address), let activeWalletAddress else { return false }
        return activeWalletAddress == normalized
    }

    private var activeContactsKey: String? {
        guard let activeWalletAddress else { return nil }
        return contactsKey(forNormalizedWalletAddress: activeWalletAddress)
    }

    private func normalizeWalletAddress(_ walletAddress: String?) -> String? {
        guard let walletAddress = walletAddress?.trimmingCharacters(in: .whitespacesAndNewlines),
              !walletAddress.isEmpty else {
            return nil
        }
        return walletAddress.lowercased()
    }

    private func contactsKey(forNormalizedWalletAddress walletAddress: String) -> String {
        let sanitized = walletAddress.replacingOccurrences(of: ":", with: "_")
        return "\(contactsKeyPrefix)\(sanitized)"
    }

    private func deletedAddressesKey(forNormalizedWalletAddress walletAddress: String) -> String {
        let sanitized = walletAddress.replacingOccurrences(of: ":", with: "_")
        return "\(deletedAddressesKeyPrefix)\(sanitized)"
    }

    private func loadDeletedAddresses() {
        guard let activeWalletAddress else {
            deletedAddresses = []
            deletedAtByAddress = [:]
            deletedTxIdsByAddress = [:]
            return
        }
        let key = deletedAddressesKey(forNormalizedWalletAddress: activeWalletAddress)
        deletedAddresses = Set(userDefaults.stringArray(forKey: key) ?? [])

        let atKey = deletedAtKey(forNormalizedWalletAddress: activeWalletAddress)
        var stamps = (userDefaults.dictionary(forKey: atKey) as? [String: NSNumber])?
            .mapValues { $0.int64Value } ?? [:]
        // Tombstones written before deletion times existed carry no timestamp. Stamping them
        // "now" preserves exactly today's behaviour for everything already on chain, while
        // letting anything sent from here on through - which is the whole point.
        var didBackfill = false
        for address in deletedAddresses where stamps[address] == nil {
            stamps[address] = Int64(Date().timeIntervalSince1970 * 1000)
            didBackfill = true
        }
        deletedAtByAddress = stamps

        // Tombstones written before the tie-breaker existed have no entry here at all, and
        // `isDeletedAsOf` suppresses on the deletion instant when that is the case. Those stamps
        // were `max(wall clock, newest block time)`, so the instant can genuinely BE a message of
        // ours - suppressing it is the correct reading. An entry that exists but is empty means
        // the conversation had nothing in it, and anything sharing that instant is new.
        let txKey = deletedTxIdsKey(forNormalizedWalletAddress: activeWalletAddress)
        deletedTxIdsByAddress = (userDefaults.dictionary(forKey: txKey) as? [String: [String]])?
            .mapValues { Set($0) } ?? [:]

        if didBackfill { saveDeletedAddresses() }
    }

    private func saveDeletedAddresses() {
        guard let activeWalletAddress else { return }
        let key = deletedAddressesKey(forNormalizedWalletAddress: activeWalletAddress)
        userDefaults.set(Array(deletedAddresses), forKey: key)
        let atKey = deletedAtKey(forNormalizedWalletAddress: activeWalletAddress)
        userDefaults.set(deletedAtByAddress.mapValues { NSNumber(value: $0) }, forKey: atKey)
        let txKey = deletedTxIdsKey(forNormalizedWalletAddress: activeWalletAddress)
        userDefaults.set(deletedTxIdsByAddress.mapValues { Array($0) }, forKey: txKey)
    }

    private func deletedTxIdsKey(forNormalizedWalletAddress walletAddress: String) -> String {
        let sanitized = walletAddress.replacingOccurrences(of: ":", with: "_")
        return "\(deletedTxIdsKeyPrefix)\(sanitized)"
    }

    private func deletedAtKey(forNormalizedWalletAddress walletAddress: String) -> String {
        let sanitized = walletAddress.replacingOccurrences(of: ":", with: "_")
        return "\(deletedAtKeyPrefix)\(sanitized)"
    }

    private func sortContacts(_ list: [Contact]) -> [Contact] {
        list.sorted { ($0.lastMessageAt ?? $0.addedAt) > ($1.lastMessageAt ?? $1.addedAt) }
    }

    private func cancelPendingSaves() {
        lastMessageSaveWorkItem?.cancel()
        lastMessageSaveWorkItem = nil
        sharedSyncWorkItem?.cancel()
        sharedSyncWorkItem = nil
        pushUpdateWorkItem?.cancel()
        pushUpdateWorkItem = nil
    }

    private func scheduleLastMessageSave() {
        lastMessageSaveWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.saveContacts(syncShared: false, updatePush: false)
        }
        lastMessageSaveWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + lastMessageSaveDelay, execute: workItem)
    }

    /// A name the extensions show changed without the contact list changing (a .kachat name
    /// landed): re-sync the shared copy, debounced like every other sync.
    func scheduleSharedNameSync() {
        scheduleSharedSync()
    }

    private func scheduleSharedSync() {
        sharedSyncWorkItem?.cancel()
        let now = Date()
        let timeSinceLast = lastSharedSyncAt.map { now.timeIntervalSince($0) } ?? .greatestFiniteMagnitude
        let minDelay = max(sharedSyncDelay, minSharedSyncInterval - timeSinceLast)
        let delay = max(sharedSyncDelay, minDelay)
        let workItem = DispatchWorkItem { [weak self] in
            self?.lastSharedSyncAt = Date()
            SharedDataManager.syncContactsForExtension()
        }
        sharedSyncWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func schedulePushUpdate() {
        pushUpdateWorkItem?.cancel()
        let now = Date()
        let timeSinceLast = lastPushUpdateAt.map { now.timeIntervalSince($0) } ?? .greatestFiniteMagnitude
        let minDelay = max(pushUpdateDelay, minPushUpdateInterval - timeSinceLast)
        let delay = max(pushUpdateDelay, minDelay)
        let workItem = DispatchWorkItem { [weak self] in
            self?.lastPushUpdateAt = Date()
            Task {
                await PushNotificationManager.shared.updateWatchedAddresses()
            }
        }
        pushUpdateWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }
}
