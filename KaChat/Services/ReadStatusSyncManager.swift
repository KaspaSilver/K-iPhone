import Foundation

/// Writes a chat's read position to its CDConversation row (`MessageStore.updateReadStatus*`),
/// the only read state anything reads.
///
/// It used to also write per-device CDReadMarker rows on a 15 s idle timer, which nothing ever
/// read (audit 2026-12-10-2 L13): those writes, their timers and their migration are gone. The
/// entity stays in the store's model, since dropping it would migrate every store.
@MainActor
final class ReadStatusSyncManager: ObservableObject {
    static let shared = ReadStatusSyncManager()

    /// Reads whose store write hasn't finished yet, by contact address: a store reload in that
    /// moment mustn't see the chat as unread.
    private var inFlightReads: [String: (txId: String?, blockTime: Int64)] = [:]

    private init() {}

    /// A read whose store write is still under way, if any.
    func pendingReadCursor(for contactAddress: String) -> (txId: String?, blockTime: Int64)? {
        inFlightReads[contactAddress]
    }

    func markAsRead(contactAddress: String, lastReadTxId: String?, lastReadBlockTime: UInt64) {
        let blockTime = Int64(clamping: lastReadBlockTime)
        noteInFlight(contactAddress: contactAddress, txId: lastReadTxId, blockTime: blockTime)
        Task { @MainActor in
            await MessageStore.shared.updateReadStatusAndWait(
                contactAddress: contactAddress,
                lastReadTxId: lastReadTxId,
                lastReadBlockTime: blockTime,
                lastReadAt: Date()
            )
            self.clearInFlight(contactAddress: contactAddress, blockTime: blockTime)
        }
    }

    /// Resumes once the read position is saved, so a force-quit can't lose it.
    func markAsReadAndWait(contactAddress: String, lastReadTxId: String?, lastReadBlockTime: UInt64) async {
        let blockTime = Int64(clamping: lastReadBlockTime)
        noteInFlight(contactAddress: contactAddress, txId: lastReadTxId, blockTime: blockTime)
        await MessageStore.shared.updateReadStatusAndWait(
            contactAddress: contactAddress,
            lastReadTxId: lastReadTxId,
            lastReadBlockTime: blockTime,
            lastReadAt: Date()
        )
        clearInFlight(contactAddress: contactAddress, blockTime: blockTime)
    }

    private func noteInFlight(contactAddress: String, txId: String?, blockTime: Int64) {
        if let existing = inFlightReads[contactAddress], existing.blockTime >= blockTime { return }
        inFlightReads[contactAddress] = (txId, blockTime)
    }

    /// Only the entry this write put there: a newer read still under way stays.
    private func clearInFlight(contactAddress: String, blockTime: Int64) {
        if let existing = inFlightReads[contactAddress], existing.blockTime <= blockTime {
            inFlightReads.removeValue(forKey: contactAddress)
        }
    }
}
