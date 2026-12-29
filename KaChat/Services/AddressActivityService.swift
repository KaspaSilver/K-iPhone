import Foundation

/// "Has this address ever been used, and when" - for a whole list of addresses in one request.
///
/// Both address scans in the app used to answer that question one address at a time, and both were
/// slow and shallow because of it. Cold Storage probed KNS sequentially for the first 200 indices,
/// at roughly a third of a second each; the spending-address scan walked a gap limit that a run of
/// empty addresses could end early, which is how a funded address at index 291 stayed invisible.
///
/// `POST /addresses/active` on the Kaspa REST API answers the question in bulk, which removes the
/// reason to walk at all: ask about the whole window at once, and only the handful of addresses the
/// chain says were ever touched cost anything further. A balance or a KNS domain cannot exist on an
/// address that has never been touched, so nothing is lost by using it as a pre-filter.
///
/// Measured against api.kaspa.org while building this: a 1000-address window answers in about
/// 0.65 seconds across four requests.
enum AddressActivityService {
    /// Addresses per request, and how many requests to keep in flight.
    ///
    /// From measurement, not taste: 250 addresses answer in ~350ms and 300 in ~315ms, but 500 in a
    /// single body stalls past 25 seconds. The ceiling is real and it is well under 500.
    ///
    /// Mainnet since 2026-12-28: 100 at a time, one after another. The server lets a request through on whatever is left of the
    /// allowance and then has everything wait until it's made up for, about half a second an address, so two of 250 at once
    /// could hold up all of K for four minutes. Testnet's answers too slowly for that.
    static var batchSize: Int { AppSettings.activeNetwork == .mainnet ? 100 : 250 }
    static var concurrency: Int { AppSettings.activeNetwork == .mainnet ? 1 : 2 }
    /// A stalled request must not hold a scan open indefinitely - the caller has a fallback.
    /// Testnet's server takes 13 to 27 seconds over 100 different addresses, mainnet's about 1 (measured 2026-12-17).
    static var timeout: TimeInterval { AppSettings.activeNetwork == .mainnet ? 20 : 45 }

    /// The subset of `addresses` the chain has ever seen, mapped to the block time of their last
    /// transaction (0 when the server reports activity without a timestamp).
    ///
    /// Returns nil when the configured REST server does not serve the route, or could not be
    /// reached. That is deliberately distinct from "an empty result": an empty map means every
    /// address is genuinely unused, and nil means we do not know, which is the caller's signal to
    /// fall back rather than to report emptiness it never confirmed.
    static func lastActivity(for addresses: [String]) async -> [String: Int64]? {
        guard !addresses.isEmpty else { return [:] }
        let batches = stride(from: 0, to: addresses.count, by: batchSize).map {
            Array(addresses[$0..<min($0 + batchSize, addresses.count)])
        }

        var merged: [String: Int64] = [:]
        var unavailable = false

        // Two requests in flight at a time, a pair at a time. Simple on purpose: the batch count
        // is single digits, so a hand-rolled sliding window would be machinery for nothing.
        for chunk in stride(from: 0, to: batches.count, by: concurrency) {
            let slice = Array(batches[chunk..<min(chunk + concurrency, batches.count)])
            let results = await withTaskGroup(of: [String: Int64]?.self) { group -> [[String: Int64]?] in
                for batch in slice { group.addTask { await requestBatch(batch) } }
                var collected: [[String: Int64]?] = []
                for await result in group { collected.append(result) }
                return collected
            }
            for result in results {
                guard let result else { unavailable = true; continue }
                merged.merge(result) { current, _ in current }
            }
            // One unreadable batch makes the whole answer untrustworthy: a request that failed is
            // not evidence that its addresses are unused, and reporting them as unused would hide
            // real balances. Stop and let the caller fall back.
            if unavailable { break }
        }

        return unavailable ? nil : merged
    }

    // MARK: - Asked before

    /// By the address's last 16 characters (its checksum covers the network), 0 for used, else when it was said to be unused.
    @MainActor private static var remembered: [String: Double] = [:]
    @MainActor private static var loadedOwners: Set<String> = []
    private static let unusedGoodFor: TimeInterval = 86_400

    /// Goes with the account: `removeSpendingData` takes every kachat_spending_ key of it.
    private static func askedKey(_ owner: String) -> String { "kachat_spending_askedBefore_\(owner)" }

    /// Which of these were ever used, asking the server only about ones it hasn't answered for: it counts every address
    /// against an allowance the whole internet connection shares, 3,000 that fill back up at about 2 a second, and each pull
    /// down of Wallet asked about 1,450, after which nothing could be read for minutes (owner, 2026-12-28). A used address
    /// stays used; "never used" is good for a day. nil when it couldn't be asked.
    /// `isFromMemory`: some "never used" were remembered, so what landed there since is for a node to say.
    @MainActor static func everUsed(_ addresses: [String], owner: String?) async -> (used: Set<String>, isFromMemory: Bool)? {
        if let owner, loadedOwners.insert(owner).inserted,
           let saved = UserDefaults.standard.dictionary(forKey: askedKey(owner)) as? [String: Double] {
            remembered.merge(saved) { $0 == 0 || $1 == 0 ? 0 : max($0, $1) }
        }
        let now = Date().timeIntervalSince1970
        func answer(_ address: String) -> Bool? {
            guard let said = remembered[String(address.suffix(16))] else { return nil }
            return said == 0 ? true : now - said < unusedGoodFor && said <= now ? false : nil
        }
        let isFromMemory = addresses.contains { answer($0) == false }
        let unasked = addresses.filter { answer($0) == nil }
        var isComplete = true
        // a part at a time, each kept: a refusal halfway doesn't have the first part asked, and counted, again
        for start in stride(from: 0, to: unasked.count, by: batchSize * concurrency) {
            let part = Array(unasked[start..<min(start + batchSize * concurrency, unasked.count)])
            guard let said = await inTurn(part) else {
                isComplete = false
                break
            }
            for address in part { remembered[String(address.suffix(16))] = said[address] != nil ? 0 : now }
        }
        if let owner, !unasked.isEmpty {
            var saved = UserDefaults.standard.dictionary(forKey: askedKey(owner)) as? [String: Double] ?? [:]
            for address in unasked {
                let key = String(address.suffix(16))
                if let said = remembered[key] { saved[key] = said }
            }
            UserDefaults.standard.set(saved, forKey: askedKey(owner))
        }
        guard isComplete else { return nil }
        return (Set(addresses.filter { answer($0) == true }), isFromMemory)
    }

    /// Mainnet's server refuses an address too many at once: two scans side by side (Wallet's and the other wallets') each lost
    /// part of their answer. One part after another, whoever asks (audit 2026-12-28 M9). Testnet's is only slow.
    @MainActor private static var lastInLine: Task<Void, Never>?

    @MainActor private static func inTurn(_ part: [String]) async -> [String: Int64]? {
        guard AppSettings.activeNetwork == .mainnet else { return await lastActivity(for: part) }
        let before = lastInLine
        let task = Task { () -> [String: Int64]? in
            await before?.value
            return await lastActivity(for: part)
        }
        lastInLine = Task { _ = await task.value }
        return await task.value
    }

    // MARK: - Wire

    private static func requestBatch(_ addresses: [String]) async -> [String: Int64]? {
        guard var components = URLComponents(string: AppSettings.load().kaspaRestAPIURL) else { return nil }
        // A trailing slash on a custom URL would otherwise produce "//addresses".
        if components.path.hasSuffix("/") { components.path.removeLast() }
        components.path += "/addresses/active"
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = timeout
        request.httpBody = try? JSONEncoder().encode(RequestBody(addresses: addresses))
        guard request.httpBody != nil else { return nil }

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let rows = try? JSONDecoder().decode([Row].self, from: data) else {
            return nil
        }
        var result: [String: Int64] = [:]
        for row in rows where row.active {
            result[row.address] = row.lastTxBlockTime ?? 0
        }
        return result
    }

    private struct RequestBody: Encodable {
        let addresses: [String]
    }

    private struct Row: Decodable {
        let address: String
        let active: Bool
        let lastTxBlockTime: Int64?
    }
}
