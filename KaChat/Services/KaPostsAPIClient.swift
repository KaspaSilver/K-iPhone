import Foundation
import Combine
import P256K
import UIKit
import UserNotifications

/// REST client for the K social-network indexer (Settings > Advanced > Connection Settings > Notifications
/// Indexer URL, default mainnet.kaspatalk.net) - the read side of KaPosts wiring.
///
/// Division of responsibilities (deliberate):
/// - The K indexer supplies SOCIAL data only: posts, replies, votes, follows, counts.
/// - KNS supplies ALL identity: names/avatars/profiles. Responses' `userNickname` /
///   `userProfileImage` fields are ignored entirely - a poster's identity is derived by mapping
///   their pubkey to a Kaspa address and resolving through the app's existing KNS/contacts chain.
/// - Writes never touch this API: every K action is an on-chain Kaspa self-send transaction
///   whose payload the indexer ingests from the chain (Phase B - see KaPostsProtocol notes).
///
/// EXCLUSIVITY: KaPosts is KaChat-only. KaChat-authored posts carry an invisible marker
/// (word-joiner) prefixed to the message content, and every feed read here filters to marked
/// posts - so K-website content never appears in KaPosts. (Full two-way exclusivity - K users
/// not seeing KaChat posts - requires running our own indexer fork later.)
@MainActor
final class KaPostsAPIClient: ObservableObject {
    static let shared = KaPostsAPIClient()
    private init() {}

    /// The last page read came from what's saved on the phone (offline, or the indexer down), not
    /// the indexer: screens say so instead of showing it as live (audit 2026-12-10-5 L6). A live
    /// page turns it off.
    @Published private(set) var servingSavedPages = false

    /// The indexer's clock less the phone's (seconds), from its last answer's Date header, and
    /// when that answer came (`indexerAwareNow`, audit 2026-12-01-2 L15).
    private var indexerClock: (offset: TimeInterval, at: Date)?

    // MARK: - KaChat exclusivity marker

    /// U+2060 WORD JOINER: invisible everywhere, survives base64 round-trips, and comes back in
    /// `postContent` so feeds can filter on it (the raw tx payload is NOT exposed by the API,
    /// which is why the marker must live inside the message itself).
    /// `nonisolated` because these three are pure string work on a constant, and the payload
    /// parser that reads a shared post off the chain (`KaPostsProtocol.parseChainPayload`) is not
    /// on the main actor - the class is only `@MainActor` for the published API state around it.
    nonisolated static let kaChatMarker = "\u{2060}"

    nonisolated static func isKaChatContent(_ text: String) -> Bool {
        text.hasPrefix(kaChatMarker)
    }

    nonisolated static func stripMarker(_ text: String) -> String {
        text.hasPrefix(kaChatMarker) ? String(text.dropFirst(kaChatMarker.count)) : text
    }

    // MARK: - Errors

    enum KaPostsAPIError: LocalizedError {
        case badURL
        case api(code: String, message: String)
        case badResponse
        case missingWallet
        /// No KaPost indexer on this network (testnet has none yet).
        case noIndexer
        /// The payload can't fit one transaction (`payloadFitsOneTransaction`).
        case tooLong
        /// The action was made as another account than the one open now: never signed or sent.
        case accountChanged
        /// An edited scheduled post: a coin the original spends is gone, so it has gone out.
        case scheduledAlreadySent
        /// Posts is turned off: nothing is scheduled with the indexer (audit 2026-12-01 L13).
        case postsOff
        /// An edited scheduled post: a coin the original spends isn't listed right now, but no
        /// version of the post is in a mempool or on chain (an unconfirmed split coin, a lagging
        /// REST fallback). Nothing was changed (audit 2026-12-01-2 L16).
        case scheduledCoinsUnavailable

        /// The indexer's own "nothing like that here" answer (`NOT_FOUND`): for a cancel, it
        /// holds no still-scheduled post with that id. Every other answer (rate limit, bad
        /// signature, storage error) says nothing about whether it will still send it.
        var isNotFound: Bool {
            if case .api(let code, _) = self { return code == "NOT_FOUND" }
            return false
        }

        var errorDescription: String? {
            switch self {
            case .noIndexer: return AppLocalization.string("Posts aren't available on Testnet yet")
            case .tooLong: return AppLocalization.string("This post is too long for one transaction. Shorten it and try again.")
            case .badURL: return AppLocalization.string("Invalid indexer URL")
            case .api(_, let message): return message
            case .badResponse: return AppLocalization.string("Unexpected response from the indexer")
            case .missingWallet: return AppLocalization.string("No active wallet")
            case .accountChanged: return AppLocalization.string("The account changed, so this wasn't sent.")
            case .scheduledAlreadySent: return AppLocalization.string("This post has already gone out, so it can't be edited.")
            case .postsOff: return AppLocalization.string("Posts is turned off.")
            case .scheduledCoinsUnavailable: return AppLocalization.string("This post's coins aren't available right now, so your changes weren't saved. Try again in a moment.")
            }
        }
    }

    // MARK: - Wire models (verbatim K field names; identity fields deliberately ignored)

    /// Embedded reference the indexer attaches to quote posts - the quoted post's id, content
    /// and author, so feeds can render the quote card without a second fetch.
    struct KQuoteRef: Decodable {
        let referencedContentId: String?
        let referencedMessage: String?
        let referencedSenderPubkey: String?

        var decodedMessage: String? {
            guard let referencedMessage,
                  let data = Data(base64Encoded: referencedMessage),
                  let text = String(data: data, encoding: .utf8) else { return nil }
            return text
        }
    }

    struct KPost: Decodable {
        let id: String
        let userPublicKey: String
        let postContent: String
        let timestamp: Int64
        let repliesCount: Int?
        let quotesCount: Int?
        let upVotesCount: Int?
        let downVotesCount: Int?
        /// How many times it was tipped (KAPOSTS_INDEXER.md 5.11); absent on an older indexer.
        let tipsCount: Int?
        let parentPostId: String?
        let mentionedPubkeys: [String]?
        let isUpvoted: Bool?
        let isDownvoted: Bool?
        let blockedUser: Bool?
        let contentType: String?
        let isQuote: Bool?
        let quote: KQuoteRef?
        /// Set by the KaChat indexer when the content shown is an accepted edit (ms). The
        /// `postContent` is then the edited text; `timestamp` stays the original's.
        let editedAt: Int64?
        /// Present when this post is a poll (KAPOSTS_INDEXER.md §5.9): options, current counts,
        /// the requester's vote, and when voting closes.
        let poll: KPoll?

        /// Base64 -> plain text (K encodes all content fields).
        var decodedContent: String? {
            guard let data = Data(base64Encoded: postContent),
                  let text = String(data: data, encoding: .utf8) else { return nil }
            return text
        }
    }

    /// The indexer's poll object (§5.9). `options` are base64, like every content field.
    struct KPoll: Decodable {
        let options: [String]
        let counts: [Int]?
        let total: Int?
        let closesAt: Int64
        let myVote: Int?

        var decodedOptions: [String] {
            options.map { Data(base64Encoded: $0).flatMap { String(data: $0, encoding: .utf8) } ?? "" }
        }
    }

    /// One row of `GET /scheduled-posts` (§5.10).
    struct KScheduledPost: Decodable {
        let txId: String
        let notBefore: Int64
        let status: String
        let submittedAt: Int64?
        let error: String?
        let postContent: String?
    }

    struct KPagination: Decodable {
        let hasMore: Bool
        let nextCursor: String?
        let prevCursor: String?
    }

    private struct PostsResponse: Decodable {
        let posts: [KPost]
        let pagination: KPagination?
    }

    /// `get-post?id=` - one post, any age, any author.
    private struct PostResponse: Decodable {
        let post: KPost
    }

    /// `get-thread?id=` - the post plus its ancestor chain, ROOT FIRST, excluding the post itself.
    private struct ThreadResponse: Decodable {
        let ancestors: [KPost]?
        let post: KPost
    }

    private struct RepliesResponse: Decodable {
        let replies: [KPost]
        let pagination: KPagination?
    }

    /// One row per action (its txid, `id`), as the bell shows them. A K reply signs the parent's author as a mention, so
    /// the indexer lists it twice, as a reply and as a mention: the reply's push came, then the mention row rang again
    /// once K opened (owner, 2026-12-09). The row that isn't the mention is kept; order is otherwise unchanged.
    static func oneRowPerAction(_ rows: [KNotification]) -> [KNotification] {
        var preferred: [String: Int] = [:]
        for (index, row) in rows.enumerated() {
            guard let kept = preferred[row.id] else { preferred[row.id] = index; continue }
            if rows[kept].contentType == "mention", row.contentType != "mention" { preferred[row.id] = index }
        }
        return rows.enumerated().compactMap { preferred[$0.element.id] == $0.offset ? $0.element : nil }
    }

    struct KNotification: Decodable {
        let id: String
        let userPublicKey: String
        let postContent: String?
        let timestamp: Int64
        let contentType: String?
        let voteType: String?
        let contentId: String?
        /// contentType "tip" only: what the tip paid you, in sompi (contentId = the tipped post).
        let tipAmountSompi: UInt64?

        var decodedContent: String? {
            guard let postContent, let data = Data(base64Encoded: postContent),
                  let text = String(data: data, encoding: .utf8) else { return nil }
            return text
        }
    }

    private struct NotificationsResponse: Decodable {
        let notifications: [KNotification]
        /// Present on the K webserver's paginated notifications response; optional so older
        /// deployments (no pagination block) simply read as "one page, no more".
        let pagination: KPagination?
    }

    /// One actor row from get-post-engagement (KaChat indexer fork): who did what to a post,
    /// with the ACTION's txid for explorer deep-links.
    struct KEngagementEntry: Decodable {
        let actorPubkey: String
        let actionTxId: String
        let timestamp: Int64
        let kind: String    // upvote | downvote | repost | quote
    }

    private struct EngagementResponse: Decodable {
        let engagement: [KEngagementEntry]
        let pagination: KPagination?
    }

    struct KFollowUser: Decodable, Identifiable {
        let userPublicKey: String
        let timestamp: Int64?
        var id: String { userPublicKey }
    }

    /// The users-list endpoints wrap their items under "posts" (verified live) - keep the other
    /// plausible keys as fallbacks in case deployments differ.
    private struct FollowListResponse: Decodable {
        let posts: [KFollowUser]?
        let users: [KFollowUser]?
        let following: [KFollowUser]?
        let followers: [KFollowUser]?
        let pagination: KPagination?
        var items: [KFollowUser] { posts ?? users ?? following ?? followers ?? [] }
    }

    struct KUserDetails: Decodable {
        let userPublicKey: String?
        let followersCount: Int?
        let followingCount: Int?
        let followedUser: Bool?
    }

    private struct APIErrorBody: Decodable {
        let error: String
        let code: String
    }

    // MARK: - Sanity checks on indexer answers (audit 2026-11-21 #19)
    //
    // The indexer's rows are believed for display, but only once they look like what the chain
    // could hold: ids are txids, authors are pubkeys, times are not far in the future, amounts
    // are within Kaspa's supply and counts are clamped. Its answers carry no signatures (the
    // KPost shape has no `signature` field), so the indexer is still trusted for authorship;
    // only the chain fallback (`KaPostsChainFallback`) verifies signatures.

    /// Largest answer read from the indexer. A page of 100 posts is well under 1 MB.
    nonisolated static let maxResponseBytes = 8 * 1024 * 1024
    /// Largest base64 post content accepted (a post fits one transaction, about 100 KB).
    nonisolated static let maxContentCharacters = 200_000
    /// Largest count (likes, replies, tips, followers...) shown from the indexer.
    nonisolated static let maxCount = 1_000_000_000
    /// All the KAS there will ever be, in sompi: a bigger amount is not a real tip.
    nonisolated static let maxSupplySompi: UInt64 = 28_700_000_000 * 100_000_000
    /// Rows past this in one answer are dropped (the indexer caps `limit` at 100).
    nonisolated static let maxRowsPerPage = 200

    /// The `requesterPubkey` sent where the answer has no per-viewer fields (engagement and
    /// follow lists, the health probe): the indexer takes the parameter on every endpoint, but
    /// only feeds, threads, replies, polls, notifications and user details need it to be the
    /// reader (liked by me, my vote, followed by me). Elsewhere it would only tell the indexer
    /// who is looking (audit 2026-11-21 #24).
    nonisolated static let anonymousRequester = "02" + String(repeating: "0", count: 64)

    nonisolated static func clampedCount(_ count: Int?) -> Int? {
        count.map { min(max($0, 0), maxCount) }
    }

    nonisolated static func isHex(_ text: String, lengths: Set<Int>) -> Bool {
        lengths.contains(text.utf8.count) && text.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
        }
    }

    nonisolated static func isTxId(_ text: String) -> Bool { isHex(text, lengths: [64]) }

    /// A compressed (66 hex) or x-only (64 hex) pubkey.
    nonisolated static func isPubkey(_ text: String) -> Bool { isHex(text, lengths: [64, 66]) }

    /// A time in ms that could be real: after Kaspa's launch year, at most a day ahead.
    nonisolated static func isPlausibleTimestamp(_ ms: Int64) -> Bool {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        return ms > 1_600_000_000_000 && ms <= nowMs + 86_400_000
    }

    nonisolated static func isWellFormed(_ post: KPost) -> Bool {
        guard isTxId(post.id), isPubkey(post.userPublicKey),
              post.postContent.utf8.count <= maxContentCharacters,
              isPlausibleTimestamp(post.timestamp) else { return false }
        if let parent = post.parentPostId, !parent.isEmpty, !isTxId(parent) { return false }
        if let poll = post.poll {
            guard (1...32).contains(poll.options.count), (poll.counts?.count ?? 0) <= 64 else { return false }
        }
        if let quoted = post.quote?.referencedMessage, quoted.utf8.count > maxContentCharacters { return false }
        return true
    }

    /// The post with every count clamped to `0...maxCount`, so nothing downstream overflows.
    nonisolated static func clamped(_ post: KPost) -> KPost {
        KPost(
            id: post.id,
            userPublicKey: post.userPublicKey,
            postContent: post.postContent,
            timestamp: post.timestamp,
            repliesCount: clampedCount(post.repliesCount),
            quotesCount: clampedCount(post.quotesCount),
            upVotesCount: clampedCount(post.upVotesCount),
            downVotesCount: clampedCount(post.downVotesCount),
            tipsCount: clampedCount(post.tipsCount),
            parentPostId: post.parentPostId,
            mentionedPubkeys: post.mentionedPubkeys.map { keys in Array(keys.filter { isPubkey($0) }.prefix(50)) },
            isUpvoted: post.isUpvoted,
            isDownvoted: post.isDownvoted,
            blockedUser: post.blockedUser,
            contentType: post.contentType,
            isQuote: post.isQuote,
            quote: post.quote,
            editedAt: post.editedAt,
            poll: post.poll.map { poll in
                KPoll(
                    options: poll.options,
                    counts: poll.counts.map { $0.map { min(max($0, 0), maxCount) } },
                    total: clampedCount(poll.total),
                    closesAt: poll.closesAt,
                    myVote: poll.myVote.flatMap { (0..<poll.options.count).contains($0) ? $0 : nil }
                )
            }
        )
    }

    /// Well-formed posts only, counts clamped, at most `maxRowsPerPage`.
    nonisolated static func sanitized(_ posts: [KPost]) -> [KPost] {
        posts.prefix(maxRowsPerPage).filter { isWellFormed($0) }.map { clamped($0) }
    }

    nonisolated static func isWellFormed(_ notification: KNotification) -> Bool {
        guard isTxId(notification.id), isPubkey(notification.userPublicKey),
              isPlausibleTimestamp(notification.timestamp),
              (notification.postContent?.utf8.count ?? 0) <= maxContentCharacters else { return false }
        if let amount = notification.tipAmountSompi, amount > maxSupplySompi { return false }
        return true
    }

    // MARK: - Requester identity (own compressed pubkey, derived once per wallet)

    private var cachedRequesterPubkey: String?
    private var cachedRequesterAddress: String?

    /// K identifies users by 66-hex COMPRESSED secp256k1 pubkey. The wallet stores x-only, so
    /// derive compressed from the private key and cache per wallet address.
    func requesterPubkey() throws -> String {
        guard let wallet = WalletManager.shared.currentWallet else { throw KaPostsAPIError.missingWallet }
        if let cached = cachedRequesterPubkey, cachedRequesterAddress == wallet.publicAddress {
            return cached
        }
        guard let privateKeyData = WalletManager.shared.getPrivateKey() else {
            throw KaPostsAPIError.missingWallet
        }
        let signingKey = try P256K.Schnorr.PrivateKey(dataRepresentation: privateKeyData)
        // P256K Schnorr public keys expose the x-only bytes; compressed = parity prefix + x.
        // Recover the full compressed form via the ECDSA key view of the same scalar.
        let ecdsaKey = try P256K.Signing.PrivateKey(dataRepresentation: privateKeyData, format: .compressed)
        let compressed = ecdsaKey.publicKey.dataRepresentation.hexString
        _ = signingKey // same scalar; kept for clarity that Schnorr signing uses this key later
        cachedRequesterPubkey = compressed
        cachedRequesterAddress = wallet.publicAddress
        return compressed
    }

    // MARK: - Identity mapping (K pubkey -> Kaspa address, so KNS owns display)

    /// Compressed (02/03 + x) or raw x-only pubkey hex -> Kaspa address for the current network.
    /// This is THE bridge that keeps identity in KNS: every K pubkey is mapped to an address and
    /// then resolved through the app's normal contacts/KNS chain.
    /// Remembered per network: feed rows ("Replying to", tips, notifications) map the same
    /// pubkeys on every redraw while scrolling, and each mapping was a hex decode and a bech32
    /// encode (CLAUDE.md, "Smooth scrolling"). NSCache is safe from any thread and drops entries
    /// under memory pressure; misses (bad hex) aren't kept, they're rare and cheap to refuse.
    private static let addressByPubkey: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 4096
        return cache
    }()

    static func kaspaAddress(fromPubkey pubkeyHex: String) -> String? {
        // the network is part of the key: the same pubkey is a different address on testnet
        let hrp = AppSettings.activeNetwork == .mainnet ? "kaspa" : "kaspatest"
        let key = "\(hrp)|\(pubkeyHex)" as NSString
        if let cached = addressByPubkey.object(forKey: key) { return cached as String }
        guard let raw = Data(hexString: pubkeyHex) else { return nil }
        let xOnly: Data
        if raw.count == 33 {
            xOnly = raw.dropFirst()
        } else if raw.count == 32 {
            xOnly = raw
        } else {
            return nil
        }
        let address = KaspaAddress(hrp: hrp, type: .pubKey, payload: xOnly).address
        addressByPubkey.setObject(address as NSString, forKey: key)
        return address
    }

    // MARK: - Requests

    /// Whether this network has a KaPost indexer to talk to. A blank setting means the shipped
    /// default on mainnet and "none" on testnet - never the mainnet indexer, which would serve
    /// mainnet posts under testnet addresses and never see testnet posts.
    static var hasIndexer: Bool {
        let settings = AppSettings.load()
        return settings.networkType == .mainnet
            || !settings.kaPostIndexerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func baseURL() throws -> URL {
        let settings = AppSettings.load()
        let raw = settings.kaPostIndexerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty && settings.networkType != .mainnet { throw KaPostsAPIError.noIndexer }
        guard let url = URL(string: raw.isEmpty ? AppSettings.defaultKaPostIndexerURL : raw) else {
            throw KaPostsAPIError.badURL
        }
        return url
    }

    private func get<T: Decodable & SendableMetatype>(_ path: String, query: [String: String]) async throws -> T {
        let base = try baseURL()
        var components = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        components?.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components?.url else { throw KaPostsAPIError.badURL }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        let pageKey = KaPostsPageCache.key(base: base, path: path, query: query)
        let health = KaPostsIndexerHealth.shared
        // Confirmed down: the saved page at once, not after a timeout. The probe looks for its
        // return. With nothing saved it's still asked, briefly: any answer ends the outage.
        if health.isDown {
            if let saved: T = await savedPage(pageKey) { return saved }
            request.timeoutInterval = 6
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            health.note(error)
            // A saved page only for a confirmed outage or a phone with no connection. Any other
            // failure throws as it always did, so the caller asks the indexer again.
            if health.isDown || KaPostsIndexerHealth.meansOffline(error), let saved: T = await savedPage(pageKey) { return saved }
            throw error
        }
        guard let http = response as? HTTPURLResponse else { throw KaPostsAPIError.badResponse }
        noteIndexerClock(http)
        // A huge answer isn't decoded (or saved): no real page comes near the cap.
        guard data.count <= Self.maxResponseBytes else {
            health.noteUnreadableAnswer()
            throw KaPostsAPIError.badResponse
        }
        guard http.statusCode == 200 else {
            if KaPostsIndexerHealth.meansDown(statusCode: http.statusCode) {
                health.noteFailure()
                if health.isDown, let saved: T = await savedPage(pageKey) { return saved }
            } else {
                health.noteAnswered()
            }
            if let body = try? JSONDecoder().decode(APIErrorBody.self, from: data) {
                throw KaPostsAPIError.api(code: body.code, message: body.error)
            }
            throw KaPostsAPIError.badResponse
        }
        do {
            let decoded = try await Self.decodeOffMain(T.self, from: data)
            health.noteAnswered()
            if let pageKey { KaPostsPageCache.save(data, key: pageKey) }
            if servingSavedPages { servingSavedPages = false }
            return decoded
        } catch {
            // The indexer answered, with something this build can't read: no outage.
            health.noteUnreadableAnswer()
            throw error
        }
    }

    private func savedPage<T: Decodable & SendableMetatype>(_ key: String?) async -> T? {
        guard let key, let data = await KaPostsPageCache.load(key: key),
              let page = try? await Self.decodeOffMain(T.self, from: data) else { return nil }
        // served from the phone, not live (audit 2026-12-10-5 L6)
        if !servingSavedPages { servingSavedPages = true }
        return page
    }

    /// Whether the indexer answers. A placeholder key, since the answer isn't read for anyone.
    func probeIndexer() async -> Bool {
        guard let base = try? baseURL(),
              var components = URLComponents(url: base.appendingPathComponent("get-posts-watching"), resolvingAgainstBaseURL: false) else { return false }
        components.queryItems = [
            URLQueryItem(name: "requesterPubkey", value: Self.anonymousRequester),
            URLQueryItem(name: "limit", value: "1"),
        ]
        guard let url = components.url else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        // Any answer of its own ends the outage: a 4xx is an answer, about this request.
        return !KaPostsIndexerHealth.meansDown(statusCode: http.statusCode)
    }

    /// A first page while the indexer is down: what the read saved (or nothing), with what `chain`
    /// adds. No cursor, since one is only good with the indexer. Any other time, just the read.
    private func withChain(
        before: String?,
        read: () async throws -> (posts: [KPost], pagination: KPagination?),
        chain: () async -> [KPost]
    ) async throws -> (posts: [KPost], pagination: KPagination?) {
        // Deletes and edits the block stream saw during the outage apply to the saved page and
        // the chain rows alike (`KaPostsLiveChainFeed.amended`); otherwise a post deleted while
        // it's down came back on every refresh.
        let live = KaPostsLiveChainFeed.shared
        do {
            let page = try await read()
            guard before == nil, KaPostsIndexerHealth.shared.isDown else { return page }
            return (live.amended(Self.mergedNewestFirst(page.posts, await chain())), nil)
        } catch {
            guard before == nil, KaPostsIndexerHealth.shared.isDown else { throw error }
            let rows = await chain()
            if rows.isEmpty { throw error }
            return (live.amended(Self.mergedNewestFirst([], rows)), nil)
        }
    }

    /// The indexer's copy wins a tie: it has the counts and the viewer's own votes.
    private static func mergedNewestFirst(_ saved: [KPost], _ chain: [KPost]) -> [KPost] {
        let known = Set(saved.map(\.id))
        return (saved + chain.filter { !known.contains($0.id) }).sorted { $0.timestamp > $1.timestamp }
    }

    /// The people this account follows, as their posts on chain: the first 20, a few at a time.
    private func followedPostsFromChain() async -> [KPost] {
        let pubkeys = KaPostsFollowStore.shared.following.sorted().prefix(20).compactMap { Self.kapostPubkey(fromAddress: $0) }
        var found: [KPost] = []
        for start in stride(from: 0, to: pubkeys.count, by: 4) {
            await withTaskGroup(of: [KPost]?.self) { group in
                for pubkey in pubkeys[start..<min(start + 4, pubkeys.count)] {
                    group.addTask { await KaPostsChainPosts.posts(ofPubkey: pubkey) }
                }
                for await posts in group { found += posts ?? [] }
            }
        }
        // On x-only: `pubkeys` is built from addresses as "02" + x, and a real post carries true parity.
        let live = Set(pubkeys.map(KaPostsChainPosts.xOnly))
        var seen = Set<String>()
        return (found + KaPostsLiveChainFeed.shared.posts.filter { live.contains(KaPostsChainPosts.xOnly($0.userPublicKey)) })
            .filter { seen.insert($0.id).inserted }
    }

    /// The feed decode, off the main actor. This client is `@MainActor`, so the plain
    /// `JSONDecoder().decode` here ran on the main thread - a 50-post page with nested
    /// profiles and pagination is enough to drop frames while the feed is scrolling.
    nonisolated private static func decodeOffMain<T: Decodable & SendableMetatype>(_ type: T.Type, from data: Data) async throws -> T {
        try await Task.detached(priority: .userInitiated) {
            try JSONDecoder().decode(T.self, from: data)
        }.value
    }

    // MARK: - Reads (KaChat-filtered)

    /// Global feed (K "watching" = all posts). Filtered to KaChat-marked posts.
    func fetchGlobalFeed(limit: Int = 50, before: String? = nil) async throws -> (posts: [KPost], pagination: KPagination?) {
        var query = ["requesterPubkey": try requesterPubkey(), "limit": "\(limit)"]
        if let before { query["before"] = before }
        return try await withChain(before: before) {
            let response: PostsResponse = try await get("get-posts-watching", query: query)
            return (Self.filterKaChat(response.posts), response.pagination)
        } chain: {
            // nothing lists every post but the indexer: what's new since it went away
            KaPostsLiveChainFeed.shared.posts.filter { $0.parentPostId == nil }
        }
    }

    /// Content (posts+replies+quotes) from accounts the requester follows on K.
    func fetchFollowingFeed(limit: Int = 50, before: String? = nil) async throws -> (posts: [KPost], pagination: KPagination?) {
        var query = ["requesterPubkey": try requesterPubkey(), "limit": "\(limit)"]
        if let before { query["before"] = before }
        return try await withChain(before: before) {
            let response: PostsResponse = try await get("get-contents-following", query: query)
            // Top-level content only in the feed - replies live under their post's thread.
            return (Self.filterKaChat(response.posts).filter { ($0.contentType ?? "post") != "reply" }, response.pagination)
        } chain: {
            await followedPostsFromChain().filter { $0.parentPostId == nil }
        }
    }

    /// One user's posts (by K pubkey). NOTE: the deployed indexer ignores includeReplies
    /// (get-posts serves content_type post/quote only) - use fetchUserReplies for replies.
    func fetchUserPosts(pubkey: String, limit: Int = 50, before: String? = nil, includeReplies: Bool = false) async throws -> (posts: [KPost], pagination: KPagination?) {
        var query = ["user": pubkey, "requesterPubkey": try requesterPubkey(), "limit": "\(limit)"]
        if includeReplies { query["includeReplies"] = "true" }
        if let before { query["before"] = before }
        return try await withChain(before: before) {
            let response: PostsResponse = try await get("get-posts", query: query)
            return (Self.filterKaChat(response.posts), response.pagination)
        } chain: {
            let posts = await KaPostsChainPosts.posts(ofPubkey: pubkey) ?? []
            return includeReplies ? posts : posts.filter { $0.parentPostId == nil }
        }
    }

    /// One user's replies across ALL threads: get-replies with `user` instead of `post`
    /// (verified live). The indexer's get-posts only serves content_type post/quote and
    /// ignores includeReplies, so the profile Replies tab must read this endpoint.
    /// Items carry parentPostId. KaChat-filtered like everything else.
    func fetchUserReplies(pubkey: String, limit: Int = 50, before: String? = nil) async throws -> (posts: [KPost], pagination: KPagination?) {
        var query = ["user": pubkey, "requesterPubkey": try requesterPubkey(), "limit": "\(limit)"]
        if let before { query["before"] = before }
        return try await withChain(before: before) {
            let response: RepliesResponse = try await get("get-replies", query: query)
            return (Self.filterKaChat(response.replies), response.pagination)
        } chain: {
            (await KaPostsChainPosts.posts(ofPubkey: pubkey) ?? []).filter { $0.parentPostId != nil }
        }
    }

    /// Replies to a post. KaChat-filtered like everything else.
    func fetchReplies(postId: String, limit: Int = 100, before: String? = nil) async throws -> (posts: [KPost], pagination: KPagination?) {
        var query = ["post": postId, "requesterPubkey": try requesterPubkey(), "limit": "\(limit)"]
        if let before { query["before"] = before }
        return try await withChain(before: before) {
            let response: RepliesResponse = try await get("get-replies", query: query)
            return (Self.filterKaChat(response.replies), response.pagination)
        } chain: {
            KaPostsLiveChainFeed.shared.posts.filter { $0.parentPostId == postId }
        }
    }

    /// One post by id, any age, any author (`get-post?id=`).
    ///
    /// This is what makes a reply thread complete. A reply's parent is on chain, but every other
    /// read endpoint is a feed or a list, so an ancestor chain could only ever show the levels
    /// that happened to be loaded - which is none of them for a reply opened from a profile.
    ///
    /// Deliberately NOT run through `filterKaChat`: the feeds drop posts without the KaChat
    /// marker because they are someone else's client's content, but a parent IS the context the
    /// reader asked for, and a hole in a thread is worse than a Kasia-origin post in it.
    /// An unknown id throws `.api` carrying the indexer's 404, so callers can `try?` and fall back.
    func fetchPost(id: String) async throws -> KPost {
        let response: PostResponse = try await get("get-post", query: [
            "id": id,
            "requesterPubkey": try requesterPubkey(),
        ])
        guard Self.isWellFormed(response.post) else { throw KaPostsAPIError.badResponse }
        return Self.clamped(response.post)
    }

    /// One post plus its whole ancestor chain, root first (`get-thread?id=`).
    ///
    /// Preferred over walking `parentPostId` upward with `fetchPost`: that is a round trip per
    /// level, and the chain renders above the post the reader is already reading, so five levels
    /// deep on a slow connection is a visible stall.
    func fetchThread(id: String) async throws -> (ancestors: [KPost], post: KPost) {
        let response: ThreadResponse = try await get("get-thread", query: [
            "id": id,
            "requesterPubkey": try requesterPubkey(),
        ])
        guard Self.isWellFormed(response.post) else { throw KaPostsAPIError.badResponse }
        return (Self.sanitized(response.ancestors ?? []), Self.clamped(response.post))
    }

    /// The requester's notification stream - votes/replies/quotes on OUR content. This is the
    /// only documented source of per-action actor identity + action txid (the notification id),
    /// which is why the engagement screen can list actors for your own posts only.
    func fetchNotifications(limit: Int = 100, before: String? = nil) async throws -> (notifications: [KNotification], pagination: KPagination?) {
        var query = ["requesterPubkey": try requesterPubkey(), "limit": "\(limit)"]
        if let before { query["before"] = before }
        let response: NotificationsResponse = try await get("get-notifications", query: query)
        return (response.notifications.prefix(Self.maxRowsPerPage).filter { Self.isWellFormed($0) }, response.pagination)
    }

    /// Per-post actor lists from the KaChat indexer fork - works for ANY post, unlike the
    /// notifications stream (own posts only).
    func fetchPostEngagement(postId: String, type: String = "all", limit: Int = 100, before: String? = nil) async throws -> (entries: [KEngagementEntry], pagination: KPagination?) {
        var query = [
            "postId": postId,
            "type": type,
            "requesterPubkey": Self.anonymousRequester,
            "limit": "\(limit)"
        ]
        if let before { query["before"] = before }
        let response: EngagementResponse = try await get("get-post-engagement", query: query)
        let entries = response.engagement.prefix(Self.maxRowsPerPage).filter {
            Self.isPubkey($0.actorPubkey) && Self.isTxId($0.actionTxId)
        }
        return (entries, response.pagination)
    }

    /// Who `pubkey` follows (followers=false) or who follows them (followers=true).
    func fetchFollowList(ofPubkey pubkey: String, followers: Bool, limit: Int = 100, before: String? = nil) async throws -> (users: [KFollowUser], pagination: KPagination?) {
        let path = followers ? "get-users-followers" : "get-users-following"
        var query = [
            "requesterPubkey": Self.anonymousRequester,
            "userPubkey": pubkey,
            "limit": "\(limit)"
        ]
        if let before { query["before"] = before }
        let response: FollowListResponse = try await get(path, query: query)
        return (response.items.prefix(Self.maxRowsPerPage).filter { Self.isPubkey($0.userPublicKey) }, response.pagination)
    }

    /// One tip of a post: who, how much, when (`get-post-tippers`, KAPOSTS_INDEXER.md 5.11).
    struct KTip: Decodable, Identifiable {
        /// The tip's txid.
        let id: String
        let userPublicKey: String
        let amountSompi: UInt64
        let timestamp: Int64
    }

    private struct TippersResponse: Decodable {
        let tippers: [KTip]
        let pagination: KPagination?
    }

    /// Who tipped a post, newest first.
    func fetchTippers(postId: String, limit: Int = 50, before: String? = nil) async throws -> (tips: [KTip], pagination: KPagination?) {
        var query = ["postId": postId, "limit": "\(limit)"]
        if let before { query["before"] = before }
        let response: TippersResponse = try await get("get-post-tippers", query: query)
        let tips = response.tippers.prefix(Self.maxRowsPerPage).filter {
            Self.isTxId($0.id) && Self.isPubkey($0.userPublicKey) && $0.amountSompi <= Self.maxSupplySompi
        }
        return (tips, response.pagination)
    }

    /// Follower/following counts etc. for an address's K identity.
    func fetchUserDetails(pubkey: String) async throws -> KUserDetails {
        let details: KUserDetails = try await get("get-user-details", query: ["user": pubkey, "requesterPubkey": try requesterPubkey()])
        return KUserDetails(
            userPublicKey: details.userPublicKey,
            followersCount: Self.clampedCount(details.followersCount),
            followingCount: Self.clampedCount(details.followingCount),
            followedUser: details.followedUser
        )
    }

    /// KaChat-only filter: keep posts whose decoded content carries the invisible marker, and
    /// drop content the indexer masked for blocked users.
    private static func filterKaChat(_ posts: [KPost]) -> [KPost] {
        sanitized(posts).filter { post in
            guard post.blockedUser != true, let content = post.decodedContent else { return false }
            return isKaChatContent(content)
        }
    }
}


// MARK: - Endless-scroll driver (server cursors + client-filter shrinkage)

/// Shared pagination engine for every KaPosts list.
///
/// The problem it solves: KaPosts filters everything the indexer returns down to KaChat-marked
/// content and then drops muted/blocked authors, so a server page of 50 can collapse to 2
/// visible rows. A naive one-request-per-scroll pager would stall on those pages and look
/// broken. `collect` therefore keeps following the server's `nextCursor` until it has
/// accumulated `target` rows that actually survive filtering, the server says there is nothing
/// left, or it hits `maxRequests` (so a single scroll trigger can never hammer the indexer).
///
/// Cursors are the server's own opaque `pagination.nextCursor` values - no client-side offset
/// math anywhere. A missing/empty cursor, or `hasMore == false`, means the surface is exhausted;
/// endpoints on older deployments that return no pagination block degrade to a single page.
@MainActor
enum KaPostsPaginator {
    /// Server page size. The indexer caps `limit` at 100 on every endpoint.
    /// (`nonisolated` so the tuning constants can be used as default arguments, which are
    /// evaluated outside the enum's main-actor isolation.)
    nonisolated static let pageSize = 50
    /// How many post-filter rows one scroll trigger tries to add.
    nonisolated static let targetNewRows = 18
    /// Hard cap on requests per trigger.
    nonisolated static let maxRequestsPerTrigger = 5

    /// Everything a surface needs to append a page and update its own paging state.
    /// `Row` is the VIEW's model (already mapped), not the wire type.
    struct Batch<Row> {
        /// Rows that survived mapping + filtering + dedup, in server order.
        var items: [Row] = []
        /// Cursor to pass as `before` on the NEXT trigger (nil once exhausted).
        var cursor: String?
        var hasMore = false
        var requests = 0
        /// True when the loop burned its whole request budget and NOTHING survived filtering.
        /// The surface then shows an explicit "Load more" instead of auto-firing again, so a
        /// heavily-filtered stretch of history can't turn into an API hammer loop. (A partial
        /// batch - some rows, just fewer than `target` - is progress, so it keeps auto-loading.)
        var stalled = false
    }

    /// - Parameters:
    ///   - startCursor: `nil` for a first page / refresh, otherwise the surface's stored cursor.
    ///   - fetch: performs ONE request for the given cursor and page size.
    ///   - keep: maps + filters a server page down to the rows the surface will actually show
    ///     (dedup by id belongs here - the server can repeat items across pages).
    static func collect<Item, Row>(
        from startCursor: String?,
        pageSize: Int = pageSize,
        target: Int = targetNewRows,
        maxRequests: Int = maxRequestsPerTrigger,
        fetch: (_ before: String?, _ limit: Int) async throws -> (items: [Item], pagination: KaPostsAPIClient.KPagination?),
        keep: ([Item]) -> [Row]
    ) async throws -> Batch<Row> {
        var batch = Batch<Row>(cursor: startCursor, hasMore: true)
        while batch.requests < maxRequests {
            let page = try await fetch(batch.cursor, pageSize)
            batch.requests += 1
            batch.items.append(contentsOf: keep(page.items))
            guard let pagination = page.pagination,
                  pagination.hasMore,
                  let next = pagination.nextCursor, !next.isEmpty else {
                // End of the line: no cursor to continue with.
                batch.cursor = nil
                batch.hasMore = false
                return batch
            }
            batch.cursor = next
            if batch.items.count >= target { return batch }
            if Task.isCancelled { return batch }
        }
        batch.stalled = batch.items.isEmpty
        return batch
    }
}


// MARK: - K protocol writes (Phase B: on-chain self-send transactions)

/// Builds K protocol payloads exactly as the indexer's parser/verifier expects
/// (K-transaction-processor/k_protocol.rs). Every write is a colon-delimited payload on a Kaspa
/// self-send transaction; the signature is Kaspa personal-message signing
/// (schnorr(blake2b256(key: "PersonalMessageSigningHash", msg))) over the action's canonical
/// field string - the app's WalletManager.signArbitraryMessage(.kaspaPersonalMessage) scheme.
enum KaPostsProtocol {
    // `kchat:` migration: KaPosts now writes the `kchat:1:<action>:` root (was `k:1:`). Reads come
    // pre-parsed from the K indexer, which indexes `kchat:1:` only (pre-migration `k:1:` posts
    // aren't served; the owner accepted that loss, XP-006).
    static let prefix = "kchat:1:"

    static func b64(_ text: String) -> String {
        Data(text.utf8).base64EncodedString()
    }

    // Signed strings (canonical field joins, verified server-side):
    static func postSigningString(b64Message: String, mentionsJSON: String) -> String {
        "\(b64Message):\(mentionsJSON)"
    }
    static func replySigningString(postId: String, b64Message: String, mentionsJSON: String) -> String {
        "\(postId):\(b64Message):\(mentionsJSON)"
    }
    static func voteSigningString(postId: String, vote: String, authorPubkey: String) -> String {
        "\(postId):\(vote):\(authorPubkey)"
    }
    static func followSigningString(action: String, followedPubkey: String) -> String {
        "\(action):\(followedPubkey)"
    }
    static func quoteSigningString(contentId: String, b64Message: String, quotedAuthorPubkey: String) -> String {
        "\(contentId):\(b64Message):\(quotedAuthorPubkey)"
    }
    static func unquoteSigningString(contentId: String) -> String {
        contentId
    }
    /// Edits carry the action name in what is signed - a reply's signature covers the very
    /// same three fields, and without the prefix a reply to your own post could be replayed
    /// as an edit of it.
    static func editSigningString(postId: String, b64Message: String, mentionsJSON: String) -> String {
        "edit:\(postId):\(b64Message):\(mentionsJSON)"
    }
    /// Same domain separation as `edit`: an unquote signs a bare content id, and a delete must
    /// not be forgeable from one.
    static func deleteSigningString(postId: String) -> String {
        "delete:\(postId)"
    }
    /// Polls (KAPOSTS_INDEXER.md §5.9): the question is the post's message, the options ride as
    /// base64 joined by commas, and the closing time is unix ms.
    static func pollSigningString(b64Question: String, optionsCSV: String, closesAtMs: Int64, mentionsJSON: String) -> String {
        "poll:\(b64Question):\(optionsCSV):\(closesAtMs):\(mentionsJSON)"
    }
    /// A tip (§5.11): the sealed note is in what is signed, so two tips of one post never share
    /// a signature.
    static func tipSigningString(postId: String, authorPubkey: String, sealedHex: String) -> String {
        "tip:\(postId):\(authorPubkey):\(sealedHex)"
    }
    static func tipPayload(pubkey: String, signature: String, postId: String, authorPubkey: String, sealedHex: String) -> String {
        "\(prefix)tip:\(pubkey):\(signature):\(postId):\(authorPubkey):\(sealedHex)"
    }
    static func pollVoteSigningString(pollId: String, optionIndex: Int) -> String {
        "pollvote:\(pollId):\(optionIndex)"
    }
    /// Scheduled posts (§5.10): what the phone signs to hand a signed transaction to the
    /// indexer for later submission, and to take it back.
    static func scheduleSigningString(txId: String, notBeforeMs: Int64) -> String {
        "schedule:\(txId):\(notBeforeMs)"
    }
    static func cancelScheduleSigningString(txId: String) -> String {
        "cancel-schedule:\(txId)"
    }
    /// The options field: each option base64 (no `,` or `:` in the alphabet), comma-joined.
    static func pollOptionsCSV(_ options: [String]) -> String {
        options.map { b64($0) }.joined(separator: ",")
    }

    /// The on-chain record behind one post id, read straight off the transaction payload.
    ///
    /// `get-post?id=` exists on the indexer now and is tried first (see `fetchPost`), so this is
    /// the LAST resort rather than the only one. It still earns its place: a post published
    /// seconds ago is not indexed yet, and the chain has every post that has ever existed,
    /// because a post IS a transaction and its id IS the transaction id - the Kaspa REST API
    /// returns the same bytes the indexer itself read.
    struct ChainPost: Equatable {
        /// "post", "reply" or "quote" - the three actions that carry a message.
        let action: String
        let authorPubkey: String
        /// Decoded, with the KaChat exclusivity marker stripped.
        let message: String
        /// What this one points at: the parent for a reply, the quoted post for a quote.
        let referencedId: String?
    }

    /// Parses a decoded transaction payload. Returns nil for anything that is not a KaPosts
    /// message - votes, follows and unquotes carry no text, and other apps' payloads share the
    /// chain.
    ///
    /// Reads the legacy `k:1:` root as well as today's `kchat:1:`: a post written before the
    /// migration and opened by txId still reads. (The indexer indexes `kchat:1:` only - see
    /// KAPOSTS_INDEXER.md "Root migration".)
    static func parseChainPayload(_ payload: String) -> ChainPost? {
        let roots = [prefix, "k:1:"]
        guard let root = roots.first(where: { payload.hasPrefix($0) }) else { return nil }
        // Base64 has no ":" in its alphabet and neither do pubkeys, signatures or ids, so the
        // fields split cleanly however long the message is.
        let fields = payload.dropFirst(root.count).components(separatedBy: ":")
        guard fields.count >= 4 else { return nil }
        let action = fields[0]
        let pubkey = fields[1]
        // post:  <pubkey>:<signature>:<b64message>:<mentions>
        // reply: <pubkey>:<signature>:<postId>:<b64message>:<mentions>
        // quote: <pubkey>:<signature>:<contentId>:<b64message>:<quotedAuthorPubkey>
        let messageIndex: Int
        switch action {
        case "post", "poll": messageIndex = 3
        case "reply", "quote": messageIndex = 4
        default: return nil
        }
        guard fields.count > messageIndex,
              let data = Data(base64Encoded: fields[messageIndex]),
              let decoded = String(data: data, encoding: .utf8) else { return nil }
        // A payload can name anyone as its author, so the signature must verify against the key
        // it names - the same check the indexer makes before it shows a post. Without it, a
        // shared link to a forged transaction would open as someone else's post, with their
        // name, avatar, Tip and Follow. Only KaPost messages count, as in the feed fallback.
        guard KaPostsAPIClient.isKaChatContent(decoded),
              let signingString = chainSigningString(action: action, fields: fields),
              KaPostsChainPosts.signatureIsValid(fields[2], signingString: signingString, pubkey: pubkey) else { return nil }
        // An empty message is legitimate - a quote with no added comment is just a repost - so
        // this returns the record and lets the caller decide what to show for it.
        let text = KaPostsAPIClient.stripMarker(decoded).trimmingCharacters(in: .whitespacesAndNewlines)
        return ChainPost(
            action: action,
            authorPubkey: pubkey,
            message: text,
            // Field 2 for both shapes that have one; a plain post references nothing.
            referencedId: action == "post" || action == "poll" ? nil : (fields[3].isEmpty ? nil : fields[3])
        )
    }

    /// What the author signed for a message-carrying payload, rebuilt from its fields; nil when
    /// the fields don't have the shape the action needs.
    private static func chainSigningString(action: String, fields: [String]) -> String? {
        switch action {
        case "post":
            guard fields.count >= 5 else { return nil }
            return postSigningString(b64Message: fields[3], mentionsJSON: fields[4])
        case "reply":
            guard fields.count >= 6 else { return nil }
            return replySigningString(postId: fields[3], b64Message: fields[4], mentionsJSON: fields[5])
        case "quote":
            guard fields.count >= 6 else { return nil }
            return quoteSigningString(contentId: fields[3], b64Message: fields[4], quotedAuthorPubkey: fields[5])
        case "poll":
            guard fields.count >= 7, let closesAtMs = Int64(fields[5]) else { return nil }
            return pollSigningString(b64Question: fields[3], optionsCSV: fields[4], closesAtMs: closesAtMs, mentionsJSON: fields[6])
        default:
            return nil
        }
    }

    // Full payloads:
    static func postPayload(pubkey: String, signature: String, b64Message: String, mentionsJSON: String) -> String {
        "\(prefix)post:\(pubkey):\(signature):\(b64Message):\(mentionsJSON)"
    }
    static func replyPayload(pubkey: String, signature: String, postId: String, b64Message: String, mentionsJSON: String) -> String {
        "\(prefix)reply:\(pubkey):\(signature):\(postId):\(b64Message):\(mentionsJSON)"
    }
    static func votePayload(pubkey: String, signature: String, postId: String, vote: String, authorPubkey: String) -> String {
        "\(prefix)vote:\(pubkey):\(signature):\(postId):\(vote):\(authorPubkey)"
    }
    static func followPayload(pubkey: String, signature: String, action: String, followedPubkey: String) -> String {
        "\(prefix)follow:\(pubkey):\(signature):\(action):\(followedPubkey)"
    }
    static func quotePayload(pubkey: String, signature: String, contentId: String, b64Message: String, quotedAuthorPubkey: String) -> String {
        "\(prefix)quote:\(pubkey):\(signature):\(contentId):\(b64Message):\(quotedAuthorPubkey)"
    }
    static func unquotePayload(pubkey: String, signature: String, contentId: String) -> String {
        "\(prefix)unquote:\(pubkey):\(signature):\(contentId)"
    }
    /// Replaces the text of `postId` (a post, reply or quote by the same pubkey) - honoured by
    /// the indexer only within `KaPostsAPIClient.editWindow` of the original.
    static func editPayload(pubkey: String, signature: String, postId: String, b64Message: String, mentionsJSON: String) -> String {
        "\(prefix)edit:\(pubkey):\(signature):\(postId):\(b64Message):\(mentionsJSON)"
    }
    /// Removes `postId` (a post, reply or quote by the same pubkey) from every feed - any time.
    static func deletePayload(pubkey: String, signature: String, postId: String) -> String {
        "\(prefix)delete:\(pubkey):\(signature):\(postId)"
    }
    static func pollPayload(pubkey: String, signature: String, b64Question: String, optionsCSV: String, closesAtMs: Int64, mentionsJSON: String) -> String {
        "\(prefix)poll:\(pubkey):\(signature):\(b64Question):\(optionsCSV):\(closesAtMs):\(mentionsJSON)"
    }
    static func pollVotePayload(pubkey: String, signature: String, pollId: String, optionIndex: Int) -> String {
        "\(prefix)pollvote:\(pubkey):\(signature):\(pollId):\(optionIndex)"
    }
}

/// Reads a KaPost straight off the transaction it was published as.
///
/// The indexer answers single ids now (`get-post?id=`, see `fetchPost`), which is what "Post not
/// found - it may be older than the current feed" used to be: a post outside the feed window and
/// outside the fetched profiles was unanswerable by the API. This remains the fallback behind that
/// lookup, for the window where a post exists on chain but the indexer has not caught up yet. The
/// chain has every post that has ever existed: the post id IS the transaction id.
///
/// Deliberately nonisolated - the callers are a chat bubble and a feed, and none of this touches
/// actor state.
enum KaPostChainReader {
    struct Record: Equatable {
        let txId: String
        let action: String
        let authorPubkey: String
        let message: String
        /// Parent for a reply, quoted post for a quote.
        let referencedId: String?
        let blockTimeMillis: UInt64?

        /// Minutes old, or not in a block yet: the indexer may not have read it, so its "no such post" isn't a delete.
        var isNew: Bool {
            guard let blockTimeMillis else { return true }
            return Date().timeIntervalSince1970 * 1000 - Double(blockTimeMillis) < 10 * 60_000
        }
    }

    /// The same, but nil for one the indexer says isn't there: deleted by its author, which the chain never shows.
    @MainActor
    static func fetchUnlessDeleted(txId: String) async -> Record? {
        var isMissing = false
        do { _ = try await KaPostsAPIClient.shared.fetchPost(id: txId) } catch {
            isMissing = (error as? KaPostsAPIClient.KaPostsAPIError)?.isNotFound == true
        }
        guard let record = await fetch(txId: txId), !isMissing || record.isNew else { return nil }
        return record
    }

    /// Nil when the REST API has no such transaction, when it carries no payload, or when the
    /// payload is not a KaPosts message (a vote, a follow, or another app's transaction).
    static func fetch(txId: String) async -> Record? {
        guard !txId.isEmpty, var components = URLComponents(string: AppSettings.load().kaspaRestAPIURL) else { return nil }
        components.path += "/transactions/\(txId)"
        components.queryItems = [
            // Nothing but the payload is wanted, and skipping input resolution keeps this the
            // cheapest form of the call.
            URLQueryItem(name: "inputs", value: "false"),
            URLQueryItem(name: "outputs", value: "false"),
            URLQueryItem(name: "resolve_previous_outpoints", value: "no")
        ]
        guard let url = components.url else { return nil }
        do {
            // Same 20s cap as `get` above rather than the session's 60s default.
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            let tx = try JSONDecoder().decode(ChainTx.self, from: data)
            guard let hex = tx.payload, !hex.isEmpty,
                  let bytes = CryptoUtils.hexToData(hex),
                  let payload = String(data: bytes, encoding: .utf8),
                  let parsed = KaPostsProtocol.parseChainPayload(payload) else { return nil }
            return Record(
                txId: txId,
                action: parsed.action,
                authorPubkey: parsed.authorPubkey,
                message: parsed.message,
                referencedId: parsed.referencedId,
                blockTimeMillis: tx.blockTime
            )
        } catch {
            return nil
        }
    }

    /// Only the two fields this needs, so an unrelated shape change upstream cannot break it.
    private struct ChainTx: Decodable {
        let payload: String?
        let blockTime: UInt64?

        enum CodingKeys: String, CodingKey {
            case payload
            case blockTime = "block_time"
        }
    }
}

extension KaPostsAPIClient {
    /// Publishes a KaChat post on-chain. The KaChat exclusivity marker is prepended INSIDE the
    /// message (the only channel the read API surfaces). Returns the transaction id = post id.
    func submitPost(text: String, mentionedPubkeys: [String] = [], expectedOwner: String? = nil) async throws -> String {
        // Posts off: nothing posts (audit 2026-12-01-2 L13).
        guard KaPostsFeature.isEnabled else { throw KaPostsAPIError.postsOff }
        try Self.checkOwner(expectedOwner)
        let marked = Self.kaChatMarker + text
        let b64 = KaPostsProtocol.b64(marked)
        let pubkey = try requesterPubkey()
        // Client-resolved @mentions: dedupe, drop bad shapes and self, then serialize into the
        // signed mentioned_pubkeys array. The indexer turns each into a `mention` notification.
        let mentions = Self.mentionsJSON(mentionedPubkeys, me: pubkey)
        let signature = try WalletManager.shared.signArbitraryMessage(
            KaPostsProtocol.postSigningString(b64Message: b64, mentionsJSON: mentions),
            mode: .kaspaPersonalMessage
        )
        return try await submitPayloadTx(
            KaPostsProtocol.postPayload(pubkey: pubkey, signature: signature, b64Message: b64, mentionsJSON: mentions),
            expectedOwner: expectedOwner, feeScaleFor: text
        )
    }

    /// Publishes a poll: the question is the post text (marker inside, like any post), the
    /// options and closing time ride in the payload (KAPOSTS_INDEXER.md §5.9).
    func submitPoll(question: String, options: [String], closesAt: Date, mentionedPubkeys: [String] = [], expectedOwner: String? = nil) async throws -> String {
        // Posts off: nothing posts (audit 2026-12-01-2 L13).
        guard KaPostsFeature.isEnabled else { throw KaPostsAPIError.postsOff }
        try Self.checkOwner(expectedOwner)
        let b64 = KaPostsProtocol.b64(Self.kaChatMarker + question)
        let csv = KaPostsProtocol.pollOptionsCSV(options)
        let closesAtMs = Int64(closesAt.timeIntervalSince1970 * 1000)
        let pubkey = try requesterPubkey()
        let mentions = Self.mentionsJSON(mentionedPubkeys, me: pubkey)
        let signature = try WalletManager.shared.signArbitraryMessage(
            KaPostsProtocol.pollSigningString(b64Question: b64, optionsCSV: csv, closesAtMs: closesAtMs, mentionsJSON: mentions),
            mode: .kaspaPersonalMessage
        )
        return try await submitPayloadTx(
            KaPostsProtocol.pollPayload(pubkey: pubkey, signature: signature, b64Question: b64, optionsCSV: csv, closesAtMs: closesAtMs, mentionsJSON: mentions),
            expectedOwner: expectedOwner, feeScaleFor: question
        )
    }

    /// Votes in a poll - one vote per pubkey, the latest counts (§5.9).
    func submitPollVote(pollId: String, optionIndex: Int, expectedOwner: String? = nil) async throws -> String {
        try Self.checkOwner(expectedOwner)
        let pubkey = try requesterPubkey()
        let signature = try WalletManager.shared.signArbitraryMessage(
            KaPostsProtocol.pollVoteSigningString(pollId: pollId, optionIndex: optionIndex),
            mode: .kaspaPersonalMessage
        )
        return try await submitPayloadTx(
            KaPostsProtocol.pollVotePayload(pubkey: pubkey, signature: signature, pollId: pollId, optionIndex: optionIndex),
            expectedOwner: expectedOwner
        )
    }

    /// The mentions array a post, reply, edit or poll signs: valid shapes only, in order, one per
    /// person, never self. Both checks are on the x-only key: a key worked out from an address is
    /// "02" + x, so with exact matching an author holding an 03 key slipped past the self check,
    /// and one person could be listed under both spellings.
    static func mentionsJSON(_ mentionedPubkeys: [String], me: String) -> String {
        let mine = KaPostsChainPosts.xOnly(me)
        var seen = Set<String>()
        let clean = mentionedPubkeys
            .map { $0.lowercased() }
            .filter {
                $0.range(of: "^0[23][0-9a-f]{64}$", options: .regularExpression) != nil
                    && KaPostsChainPosts.xOnly($0) != mine
                    && seen.insert(KaPostsChainPosts.xOnly($0)).inserted
            }
        return "[" + clean.map { "\"\($0)\"" }.joined(separator: ",") + "]"
    }

    // MARK: - Scheduled posts (§5.10)

    /// A post transaction built and signed NOW for submission later: the id it will have, the
    /// coins it spends (kept reserved until then), and the REST-shaped JSON the indexer submits.
    struct ScheduledTransaction {
        let txId: String
        let payload: String
        let spentOutpoints: [String]
        let restJSON: [String: Any]
        let transaction: KaspaRpcTransaction
    }

    /// Builds and signs the post transaction for `text` without submitting it. `expectedOwner`
    /// is the account the post was scheduled as: checked here, after the caller's mention lookup
    /// waited, and again in the send queue, so another account never signs it (audit 2026-11-29).
    /// `reusing` (an edit, owner 2026-12-01) is the original's coins: the new version spends only
    /// those, so at most one of the two can ever go out; `avoidingIds` is the id of every version
    /// so far (`KaPostScheduledEntry.allIds`), none of which the new one may have.
    func buildScheduledPost(text: String, mentionedPubkeys: [String] = [], expectedOwner: String? = nil, reusing: [String]? = nil, avoidingIds: Set<String> = []) async throws -> ScheduledTransaction {
        // Posts off: nothing posts (audit 2026-12-01-2 L13).
        guard KaPostsFeature.isEnabled else { throw KaPostsAPIError.postsOff }
        try Self.checkOwner(expectedOwner)
        let marked = Self.kaChatMarker + text
        let b64 = KaPostsProtocol.b64(marked)
        let pubkey = try requesterPubkey()
        let mentions = Self.mentionsJSON(mentionedPubkeys, me: pubkey)
        let signature = try WalletManager.shared.signArbitraryMessage(
            KaPostsProtocol.postSigningString(b64Message: b64, mentionsJSON: mentions),
            mode: .kaspaPersonalMessage
        )
        let payload = KaPostsProtocol.postPayload(pubkey: pubkey, signature: signature, b64Message: b64, mentionsJSON: mentions)
        guard let wallet = WalletManager.shared.currentWallet,
              let privateKey = WalletManager.shared.getPrivateKey() else {
            throw KaPostsAPIError.missingWallet
        }
        if let script = KaspaAddress.scriptPublicKey(from: wallet.publicAddress),
           !Self.payloadFitsOneTransaction(payload, scriptPubKey: script) {
            throw KaPostsAPIError.tooLong
        }
        // Through the send queue, like every other send: built outside it, a like or tip made
        // at the same moment could pick the same coin, and the scheduled post would then fail at
        // its time. Its coins are held before the queue moves on; the scheduled store holds them
        // for good once `add` records the entry, right after.
        return try await ChatService.shared.enqueueOutgoingTxOperation {
            // The queue may have waited behind other sends.
            try Self.checkOwner(expectedOwner ?? wallet.publicAddress)
            guard KaPostsFeature.isEnabled else { throw KaPostsAPIError.postsOff }
            let scheduled = try await Self.buildScheduledTransaction(
                payload: payload, address: wallet.publicAddress, privateKey: privateKey, reusing: reusing, avoidingIds: avoidingIds
            )
            ChatService.shared.reserveOutpointKeys(scheduled.spentOutpoints)
            return scheduled
        }
    }

    /// A coin set aside for one scheduled post when the wallet would otherwise have to hand it
    /// every coin it has: 1 KAS, well over any post's fee and big enough that its storage mass
    /// stays small.
    private static let scheduledPostCoinSompi: UInt64 = 100_000_000

    @MainActor
    private static func buildScheduledTransaction(payload: String, address: String, privateKey: Data, reusing: [String]? = nil, avoidingIds: Set<String> = []) async throws -> ScheduledTransaction {
        let payloadData = Data(payload.utf8)
        if let reusing {
            // An edit: exactly the original's coins, still reserved for it, so no reservation
            // filter. One missing means the original was spent: it has gone out.
            let wanted = Set(reusing)
            // a node's answer: coins the REST API alone read are never signed (audit 2026-12-08-6 L14)
            let read = try await NodePoolService.shared.getUtxosByAddressesSourced([address])
            if read.fromRest { throw KaPostsAPIError.scheduledCoinsUnavailable }
            let coins = read.utxos
                .filter { wanted.contains("\($0.outpoint.transactionId):\($0.outpoint.index)") }
            guard !wanted.isEmpty, Set(coins.map { "\($0.outpoint.transactionId):\($0.outpoint.index)" }) == wanted else {
                // A missing coin means it went out only when a version of the post is in a
                // mempool or on chain; an unconfirmed split coin or a lagging REST fallback leaves
                // one out too, and that's "try again", not "already gone" (audit 2026-12-01-2 L16).
                for id in avoidingIds {
                    if await NodePoolService.shared.getMempoolEntry(txId: id) != nil {
                        throw KaPostsAPIError.scheduledAlreadySent
                    }
                }
                for id in avoidingIds {
                    if await KaPostChainReader.fetch(txId: id) != nil {
                        throw KaPostsAPIError.scheduledAlreadySent
                    }
                }
                throw KaPostsAPIError.scheduledCoinsUnavailable
            }
            // In the original's order. Signatures are deterministic, so the same text on the same
            // coins builds an earlier version's id again, and the indexer answers "scheduled" for
            // an id it already holds as cancelled, so the post would never go out (audit
            // 2026-12-01 H1). 1, 2, 3... sompi more fee until the id is one no version had: each
            // fee gives another id, so at most `avoidingIds.count` bumps.
            let ordered = reusing.compactMap { key in coins.first { "\($0.outpoint.transactionId):\($0.outpoint.index)" == key } }
            for extraFee in 0...UInt64(avoidingIds.count) {
                let tx = try KasiaTransactionBuilder.buildPayloadSelfSendTxSpendingAll(
                    from: address, senderPrivateKey: privateKey, utxos: ordered, payload: payloadData, extraFeeSompi: extraFee
                )
                if !avoidingIds.contains(KasiaTransactionBuilder.computeTransactionId(tx)) {
                    return scheduledTransaction(tx, payload: payload)
                }
            }
            // Not reached: count + 1 different fees give count + 1 different ids.
            throw KaPostsAPIError.badResponse
        }
        // Nor coins a send still in flight spent.
        let utxos = ChatService.shared.unreservedUtxos(KaPostsScheduledStore.shared.excludingReserved(
            await ChatService.shared.ripened(try await NodePoolService.shared.getUtxosByAddresses([address]))
        ))
        // Confirmed coins only: a transaction that will sit for hours must not chain on an
        // unconfirmed change output. And the SMALLEST single coin that can carry it: the
        // coins it spends stay reserved until it goes out, so it must not tie up the wallet's
        // biggest one (the builder's own choice is largest-first).
        let confirmed = utxos.filter { $0.blockDaaScore > 0 && !$0.isCoinbase && $0.isPlainSpendable }.sorted { $0.amount < $1.amount }
        var single: KaspaRpcTransaction?
        var singleCoin: UTXO?
        for candidate in confirmed {
            if let tx = try? KasiaTransactionBuilder.buildPayloadSelfSendTx(
                from: address, senderPrivateKey: privateKey, utxos: [candidate], payload: payloadData
            ) {
                single = tx
                singleCoin = candidate
                break
            }
        }

        // The only way to carry it would hold every confirmed coin until the post's time - one
        // coin, or all of them together: the whole balance frozen for hours. Split a small coin
        // off first and schedule on that; the rest comes straight back as change.
        let holdsEverything = single == nil || (confirmed.count == 1 && singleCoin != nil)
        let total = confirmed.reduce(UInt64(0)) { ChatService.shared.addSompiSafely($0, $1.amount) }
        if holdsEverything, total > scheduledPostCoinSompi * 2 {
            let coin: UTXO?
            do {
                coin = try await splitOffScheduledPostCoin(from: confirmed, address: address, privateKey: privateKey)
            } catch let unknown as SendOutcomeUnknownError {
                // The split may have gone out, spending `confirmed`: nothing is built on those
                // coins now (audit 2026-12-17-2).
                throw unknown
            } catch {
                // Not sent: the coins are as they were, so the post is built on them below.
                coin = nil
            }
            if let coin {
                // The split went out and spent `confirmed`: the post is built on its coin or not
                // at all, never on the coins it just spent (audit 2026-12-17-2).
                let tx = try KasiaTransactionBuilder.buildPayloadSelfSendTx(
                    from: address, senderPrivateKey: privateKey, utxos: [coin], payload: payloadData
                )
                return scheduledTransaction(tx, payload: payload)
            }
        }

        let signedTx: KaspaRpcTransaction
        if let single {
            signedTx = single
        } else {
            signedTx = try KasiaTransactionBuilder.buildPayloadSelfSendTx(
                from: address, senderPrivateKey: privateKey, utxos: confirmed, payload: payloadData
            )
        }
        return scheduledTransaction(signedTx, payload: payload)
    }

    private static func scheduledTransaction(_ signedTx: KaspaRpcTransaction, payload: String) -> ScheduledTransaction {
        let txId = KasiaTransactionBuilder.computeTransactionId(signedTx)
        let spent = signedTx.inputs.map { "\($0.previousOutpoint.transactionId):\($0.previousOutpoint.index)" }
        return ScheduledTransaction(txId: txId, payload: payload, spentOutpoints: spent, restJSON: restJSON(for: signedTx), transaction: signedTx)
    }

    /// Sends `scheduledPostCoinSompi` to this wallet's own address and returns that output as a
    /// coin. It is unconfirmed for a second or so, which is fine: the post spending it goes out
    /// hours later. Nil when the split couldn't be built or sent.
    @MainActor
    private static func splitOffScheduledPostCoin(from confirmed: [UTXO], address: String, privateKey: Data) async throws -> UTXO? {
        guard let script = KaspaAddress.scriptPublicKey(from: address) else { return nil }
        let split = try KasiaTransactionBuilder.buildPlainTransferTx(
            from: address, to: address, amount: scheduledPostCoinSompi,
            senderPrivateKey: privateKey, utxos: confirmed
        )
        guard let index = split.outputs.firstIndex(where: { $0.value == scheduledPostCoinSompi && $0.scriptPublicKey.script == script }) else {
            return nil
        }
        let (txId, _) = try await NodePoolService.shared.submitTransaction(split, allowOrphan: false)
        AppLog.log("[KaPosts] Split a coin off for a scheduled post: %@", String(txId.prefix(12)))
        // Recorded as any send is: its coins aren't picked again and its change is offered to
        // the next send (audit 2026-12-17-2). The post's own coin leaves that offer once the
        // post reserves it (`reserveOutpointKeys`).
        ChatService.shared.recordPlainSend(split, spent: confirmed, txId: txId, changeScriptPubKey: script)
        return UTXO(
            address: address,
            outpoint: UTXO.Outpoint(transactionId: txId, index: UInt32(index)),
            amount: scheduledPostCoinSompi,
            scriptPublicKey: script,
            blockDaaScore: 0,
            isCoinbase: false
        )
    }

    /// The Kaspa REST `POST /transactions` body for a signed transaction - what the indexer
    /// submits on the phone's behalf (§5.10).
    static func restJSON(for tx: KaspaRpcTransaction) -> [String: Any] {
        [
            "transaction": [
                "version": Int(tx.version),
                "inputs": tx.inputs.map { input in
                    [
                        "previousOutpoint": ["transactionId": input.previousOutpoint.transactionId, "index": Int(input.previousOutpoint.index)],
                        "signatureScript": input.signatureScript.hexString,
                        "sequence": Int(input.sequence),
                        "sigOpCount": Int(input.sigOpCount)
                    ] as [String: Any]
                },
                "outputs": tx.outputs.map { output in
                    [
                        "amount": Int(output.value),
                        "scriptPublicKey": ["version": Int(output.scriptPublicKey.version), "scriptPublicKey": output.scriptPublicKey.script.hexString]
                    ] as [String: Any]
                },
                "lockTime": Int(tx.lockTime),
                "subnetworkId": tx.subnetworkId.hexString,
                "payload": tx.payload.hexString
            ] as [String: Any]
        ]
    }

    /// Hands a signed post to the indexer for submission at `notBefore`.
    func scheduleOnServer(_ scheduled: ScheduledTransaction, notBefore: Date) async throws {
        // Owed cancels are the only scheduled-post calls made with Posts off (audit 2026-12-01 L13). A wallet-only or chat-only account still
        // hands over what its words scheduled, as it has no Posts screen to send it from (audit 2026-12-21 review of M5).
        guard KaPostsFeature.isEnabled || !AccountKind.isWhole else { throw KaPostsAPIError.postsOff }
        let pubkey = try requesterPubkey()
        let notBeforeMs = Int64(notBefore.timeIntervalSince1970 * 1000)
        let signature = try WalletManager.shared.signArbitraryMessage(
            KaPostsProtocol.scheduleSigningString(txId: scheduled.txId, notBeforeMs: notBeforeMs),
            mode: .kaspaPersonalMessage
        )
        let body: [String: Any] = [
            "pubkey": pubkey, "txId": scheduled.txId, "notBefore": notBeforeMs,
            "signature": signature, "transaction": scheduled.restJSON
        ]
        _ = try await postJSON("schedule-post", body: body)
    }

    func cancelScheduledOnServer(txId: String) async throws {
        let pubkey = try requesterPubkey()
        let signature = try WalletManager.shared.signArbitraryMessage(
            KaPostsProtocol.cancelScheduleSigningString(txId: txId),
            mode: .kaspaPersonalMessage
        )
        _ = try await postJSON("cancel-scheduled-post", body: ["pubkey": pubkey, "txId": txId, "signature": signature])
    }

    func fetchScheduledPosts() async throws -> [KScheduledPost] {
        struct Page: Decodable { let posts: [KScheduledPost] }
        // a wallet-only account still sends what its words scheduled, so it reads what the indexer did with them (audit 2026-12-21 M5)
        guard KaPostsFeature.isEnabled || !AccountKind.isWhole else { throw KaPostsAPIError.postsOff }
        let pubkey = try requesterPubkey()
        let page: Page = try await get("scheduled-posts", query: ["pubkey": pubkey])
        return page.posts
    }

    /// "Now" for a scheduled post's edit cutoff (audit 2026-12-01-2 L15): the indexer sends on
    /// its own clock, so when its last answer's Date header says it runs ahead of the phone, its
    /// time is used. Never earlier than the phone's own clock (a cached answer carries an old
    /// Date), and only from an answer in the last 30 minutes.
    func indexerAwareNow(_ phoneNow: Date = Date()) -> Date {
        guard let clock = indexerClock,
              phoneNow.timeIntervalSince(clock.at) < 30 * 60,
              clock.offset > 0 else { return phoneNow }
        // The header has whole seconds and left the indexer before the trip back: a second more.
        return phoneNow.addingTimeInterval(clock.offset + 1)
    }

    private func noteIndexerClock(_ http: HTTPURLResponse) {
        guard let header = http.value(forHTTPHeaderField: "Date"),
              let serverDate = Self.httpDateFormatter.date(from: header) else { return }
        let offset = serverDate.timeIntervalSinceNow
        // A day or more apart is a broken header, not a clock.
        guard abs(offset) < 24 * 3600 else { return }
        // A cached answer carries an old Date: it never replaces a fresh reading that ran ahead.
        if offset <= 0, let clock = indexerClock, clock.offset > 0, Date().timeIntervalSince(clock.at) < 30 * 60 { return }
        indexerClock = (offset, Date())
    }

    private static let httpDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    /// Submits a previously built transaction from the phone itself - the fallback when the
    /// indexer could not be reached to schedule it, run once its time has come.
    func submitScheduledLocally(_ transaction: KaspaRpcTransaction) async throws -> String {
        let (txId, _) = try await NodePoolService.shared.submitTransaction(transaction, allowOrphan: false)
        return txId
    }

    private func postJSON(_ path: String, body: [String: Any]) async throws -> Data {
        var request = URLRequest(url: try baseURL().appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            KaPostsIndexerHealth.shared.note(error)
            throw error
        }
        guard let http = response as? HTTPURLResponse else { throw KaPostsAPIError.badResponse }
        noteIndexerClock(http)
        if KaPostsIndexerHealth.meansDown(statusCode: http.statusCode) {
            KaPostsIndexerHealth.shared.noteFailure()
        } else {
            KaPostsIndexerHealth.shared.noteAnswered()
        }
        guard (200..<300).contains(http.statusCode) else {
            if let body = try? JSONDecoder().decode(APIErrorBody.self, from: data) {
                throw KaPostsAPIError.api(code: body.code, message: body.error)
            }
            throw KaPostsAPIError.badResponse
        }
        return data
    }

    /// The compressed KaPost pubkey (even-Y convention) for a Kaspa address, or nil. The whole
    /// KaChat/Kasia stack is address-derived, so this mirrors desktop's kapostPubkeyForAddress and
    /// lets us fill mentioned_pubkeys from a KNS-domain contact's address alone.
    static func kapostPubkey(fromAddress address: String) -> String? {
        guard let xOnly = KaspaAddress.publicKey(from: address), xOnly.count == 32 else { return nil }
        return "02" + xOnly.hexString
    }

    /// Replies to a post (its K txid). mentioned_pubkeys carries the parent author (the spec's
    /// reply-notification hook) PLUS any @mentions the comment text resolved to - same dedupe/
    /// validate/self-drop rules as submitPost, so @someone works in comments exactly like in
    /// top-level posts.
    func submitReply(text: String, postId: String, parentAuthorPubkey: String?, mentionedPubkeys: [String] = [], expectedOwner: String? = nil) async throws -> String {
        try Self.checkOwner(expectedOwner)
        let marked = Self.kaChatMarker + text
        let b64 = KaPostsProtocol.b64(marked)
        let pubkey = try requesterPubkey()
        let mentions = Self.mentionsJSON([parentAuthorPubkey].compactMap { $0 } + mentionedPubkeys, me: pubkey)
        let signature = try WalletManager.shared.signArbitraryMessage(
            KaPostsProtocol.replySigningString(postId: postId, b64Message: b64, mentionsJSON: mentions),
            mode: .kaspaPersonalMessage
        )
        return try await submitPayloadTx(
            KaPostsProtocol.replyPayload(pubkey: pubkey, signature: signature, postId: postId, b64Message: b64, mentionsJSON: mentions),
            expectedOwner: expectedOwner, feeScaleFor: text
        )
    }

    /// How long after posting a post, reply or quote can still be edited. The indexer enforces
    /// the same window on chain time; after it the text is permanent.
    nonisolated static let editWindow: TimeInterval = 2 * 60 * 60

    /// Replaces the text of one of our own posts/replies/quotes (KAPOSTS_INDEXER.md §5.7).
    /// Same mention rules as a post, so an @mention added in the edit notifies.
    func submitEdit(text: String, postId: String, mentionedPubkeys: [String] = [], expectedOwner: String? = nil) async throws -> String {
        try Self.checkOwner(expectedOwner)
        let marked = Self.kaChatMarker + text
        let b64 = KaPostsProtocol.b64(marked)
        let pubkey = try requesterPubkey()
        let mentions = Self.mentionsJSON(mentionedPubkeys, me: pubkey)
        let signature = try WalletManager.shared.signArbitraryMessage(
            KaPostsProtocol.editSigningString(postId: postId, b64Message: b64, mentionsJSON: mentions),
            mode: .kaspaPersonalMessage
        )
        return try await submitPayloadTx(
            KaPostsProtocol.editPayload(pubkey: pubkey, signature: signature, postId: postId, b64Message: b64, mentionsJSON: mentions),
            expectedOwner: expectedOwner
        )
    }

    /// Deletes one of our own posts/replies/quotes (KAPOSTS_INDEXER.md §5.8). The chain keeps
    /// the bytes; the indexer stops serving the post.
    func submitDelete(postId: String, expectedOwner: String? = nil) async throws -> String {
        try Self.checkOwner(expectedOwner)
        let pubkey = try requesterPubkey()
        let signature = try WalletManager.shared.signArbitraryMessage(
            KaPostsProtocol.deleteSigningString(postId: postId),
            mode: .kaspaPersonalMessage
        )
        return try await submitPayloadTx(
            KaPostsProtocol.deletePayload(pubkey: pubkey, signature: signature, postId: postId),
            expectedOwner: expectedOwner
        )
    }

    /// Casts an upvote/downvote on a post. `submitUnvote` withdraws one.
    func submitVote(postId: String, upvote: Bool, authorPubkey: String, expectedOwner: String? = nil) async throws -> String {
        try await submitVoteAction(postId: postId, vote: upvote ? "upvote" : "downvote", authorPubkey: authorPubkey, expectedOwner: expectedOwner)
    }

    /// Removal counter-action (KaChat indexer fork): withdraws our existing up/down vote on a
    /// post. The chain keeps both transactions; the indexer's interpretation nets them out.
    func submitUnvote(postId: String, authorPubkey: String, expectedOwner: String? = nil) async throws -> String {
        try await submitVoteAction(postId: postId, vote: "unvote", authorPubkey: authorPubkey, expectedOwner: expectedOwner)
    }

    private func submitVoteAction(postId: String, vote: String, authorPubkey: String, expectedOwner: String?) async throws -> String {
        try Self.checkOwner(expectedOwner)
        let pubkey = try requesterPubkey()
        let signature = try WalletManager.shared.signArbitraryMessage(
            KaPostsProtocol.voteSigningString(postId: postId, vote: vote, authorPubkey: authorPubkey),
            mode: .kaspaPersonalMessage
        )
        return try await submitPayloadTx(
            KaPostsProtocol.votePayload(pubkey: pubkey, signature: signature, postId: postId, vote: vote, authorPubkey: authorPubkey),
            expectedOwner: expectedOwner
        )
    }

    /// Removal counter-action: withdraws our quote/repost of `contentId` (the quoted post's
    /// id, same field meaning as in the quote payload).
    func submitUnquote(contentId: String, expectedOwner: String? = nil) async throws -> String {
        try Self.checkOwner(expectedOwner)
        let pubkey = try requesterPubkey()
        let signature = try WalletManager.shared.signArbitraryMessage(
            KaPostsProtocol.unquoteSigningString(contentId: contentId),
            mode: .kaspaPersonalMessage
        )
        return try await submitPayloadTx(
            KaPostsProtocol.unquotePayload(pubkey: pubkey, signature: signature, contentId: contentId),
            expectedOwner: expectedOwner
        )
    }

    /// Follows/unfollows a K identity (66-hex compressed pubkey - only available from post data,
    /// which is why profile-sheet follows without a pubkey stay local-only).
    func submitFollow(_ follow: Bool, followedPubkey: String, expectedOwner: String? = nil) async throws -> String {
        try Self.checkOwner(expectedOwner)
        let action = follow ? "follow" : "unfollow"
        let pubkey = try requesterPubkey()
        let signature = try WalletManager.shared.signArbitraryMessage(
            KaPostsProtocol.followSigningString(action: action, followedPubkey: followedPubkey),
            mode: .kaspaPersonalMessage
        )
        return try await submitPayloadTx(
            KaPostsProtocol.followPayload(pubkey: pubkey, signature: signature, action: action, followedPubkey: followedPubkey),
            expectedOwner: expectedOwner
        )
    }

    /// Quotes a post - K's repost mechanism (there is no separate repost action; quotesCount is
    /// the live counter). A PLAIN repost is a quote whose message is just the KaChat marker; a
    /// quote-with-commentary carries marker + text.
    func submitQuote(text: String?, contentId: String, quotedAuthorPubkey: String, expectedOwner: String? = nil) async throws -> String {
        try Self.checkOwner(expectedOwner)
        let marked = Self.kaChatMarker + (text ?? "")
        let b64 = KaPostsProtocol.b64(marked)
        let pubkey = try requesterPubkey()
        let signature = try WalletManager.shared.signArbitraryMessage(
            KaPostsProtocol.quoteSigningString(contentId: contentId, b64Message: b64, quotedAuthorPubkey: quotedAuthorPubkey),
            mode: .kaspaPersonalMessage
        )
        return try await submitPayloadTx(
            KaPostsProtocol.quotePayload(pubkey: pubkey, signature: signature, contentId: contentId, b64Message: b64, quotedAuthorPubkey: quotedAuthorPubkey),
            expectedOwner: expectedOwner, feeScaleFor: text ?? ""
        )
    }

    /// Live fee estimate for a post of `text` - builds the exact payload shape (dummy sig/pubkey
    /// of the real fixed lengths, marker included) so the size-driven estimate matches what the
    /// actual submit will pay with the typical single input.
    static func estimatePostFee(text: String) -> UInt64? {
        guard let wallet = WalletManager.shared.currentWallet,
              let script = KaspaAddress.scriptPublicKey(from: wallet.publicAddress) else { return nil }
        let b64 = KaPostsProtocol.b64(kaChatMarker + text)
        let dummySignature = String(repeating: "0", count: 128)
        let dummyPubkey = String(repeating: "0", count: 66)
        let payload = KaPostsProtocol.postPayload(
            pubkey: dummyPubkey, signature: dummySignature, b64Message: b64, mentionsJSON: "[]"
        )
        // No fee for a post no node would take.
        guard payloadFitsOneTransaction(payload, scriptPubKey: script) else { return nil }
        return KasiaTransactionBuilder.estimateContextualMessageFee(
            payload: Data(payload.utf8), inputCount: 1, senderScriptPubKey: script
        )
    }

    /// Whether `payload` fits one transaction with one input: its fee mass (2 grams a byte,
    /// `KaspaFeePolicy`) within the node's 100,000-gram limit. The composer's byte cap
    /// (`KaPostsView.postLength`) keeps posts well inside it; this stops anything that got past
    /// it before a fee is shown or a coin is spent, with a reason instead of "too many coins".
    static func payloadFitsOneTransaction(_ payload: String, scriptPubKey: Data) -> Bool {
        let fee = KasiaTransactionBuilder.estimateContextualMessageFee(
            payload: Data(payload.utf8), inputCount: 1, senderScriptPubKey: scriptPubKey
        )
        return fee / KaspaFeePolicy.minimumRelayFeePerGramSompi <= KasiaTransactionBuilder.maxStandardMass
    }

    /// Shared write core: build the self-send tx from the chatting address's UTXOs with the K
    /// payload attached, sign, submit. The indexer ingests it from the chain (no REST submit).
    /// When this account last put a post action on chain: your profile's pages loaded before it
    /// are out of date (a new post, a delete, an edit).
    private(set) static var ownActivityAt: Date?

    /// Throws `accountChanged` when the action was made as `expectedOwner` and another account
    /// is open now. nil skips the check (callers that don't track who made the action).
    static func checkOwner(_ expectedOwner: String?) throws {
        guard let expectedOwner else { return }
        guard WalletManager.shared.currentWallet?.publicAddress == expectedOwner else {
            throw KaPostsAPIError.accountChanged
        }
    }

    /// `feeScaleFor`: the post's text, whose speed the composer's fee panel picked (`KaPostFeeChoice`).
    private func submitPayloadTx(_ payload: String, expectedOwner: String? = nil, feeScaleFor text: String? = nil) async throws -> String {
        try Self.checkOwner(expectedOwner)
        guard let wallet = WalletManager.shared.currentWallet,
              let privateKey = WalletManager.shared.getPrivateKey() else {
            throw KaPostsAPIError.missingWallet
        }
        if let script = KaspaAddress.scriptPublicKey(from: wallet.publicAddress),
           !Self.payloadFitsOneTransaction(payload, scriptPubKey: script) {
            throw KaPostsAPIError.tooLong
        }
        let chatService = ChatService.shared
        // One outgoing transaction at a time, in line with rooms and sends: picking coins and
        // recording what was spent can't interleave with another action's.
        let txId: String = try await chatService.enqueueOutgoingTxOperation {
            // The wait may have outlasted the account that signed this payload.
            guard WalletManager.shared.currentWallet?.publicAddress == wallet.publicAddress else {
                throw KaPostsAPIError.accountChanged
            }
            // its speed read in its turn: two posts of the same words each take their own, in order (audit 2026-12-08-4
            // L17), and whatever happens to it, its pick is used up
            // kept through a failed try, so its retry pays it too; used up once it went or may have (audit 2026-12-08-5 M8)
            let feeScale = text.map { KaPostFeeChoice.scale(for: $0) } ?? 1
            // The coins rooms and sends draw from too: ones a scheduled post is waiting for (§5.10),
            // or that a send still in flight spent, are left out, and the change of the last post
            // or room message is offered, so two quick likes don't pick the same coin.
            // the REST API alone, empty or not: "No Kaspa node answered", never "not enough" (audit 2026-12-08-5 L9)
            let utxos = chatService.prepareMessageUtxos(
                confirmed: try await chatService.nodeAnsweredUtxos([wallet.publicAddress])
            )
            // a faster speed: this transaction's own fee times it (the builder keeps it within the message fee's limits;
            // audit 2026-12-08-4 L21: a one-input estimate lost it on more inputs)
            var feeOverride: UInt64?
            if feeScale > 1.0001 {
                let plain = try KasiaTransactionBuilder.buildPayloadSelfSendTx(
                    from: wallet.publicAddress, senderPrivateKey: privateKey, utxos: utxos, payload: Data(payload.utf8), feeOverride: nil
                )
                let inputs = chatService.spentMessageUtxos(from: plain, candidates: utxos).reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
                let outputs = plain.outputs.reduce(UInt64(0)) { $0.addingSaturated($1.value) }
                if inputs > outputs { feeOverride = FeeSpeed.scaled(inputs - outputs, feeScale) }
            }
            let signedTx = try KasiaTransactionBuilder.buildPayloadSelfSendTx(
                from: wallet.publicAddress,
                senderPrivateKey: privateKey,
                utxos: utxos,
                payload: Data(payload.utf8),
                feeOverride: feeOverride
            )
            let usesUnconfirmedInputs = chatService.spentMessageUtxos(from: signedTx, candidates: utxos)
                .contains { $0.blockDaaScore == 0 }
            let submitted: String
            do {
                (submitted, _) = try await NodePoolService.shared.submitTransaction(signedTx, allowOrphan: usesUnconfirmedInputs)
            } catch let unknown as SendOutcomeUnknownError {
                // It may land: its coins stay held, and its speed is used up.
                chatService.recordPlainSend(signedTx, spent: utxos, txId: nil, changeScriptPubKey: nil)
                if let text { KaPostFeeChoice.done(for: text) }
                throw unknown
            }
            // gone: its speed isn't another post's (audit 2026-12-08 L2)
            if let text { KaPostFeeChoice.done(for: text) }
            chatService.recordPlainSend(signedTx, spent: utxos, txId: submitted,
                                        changeScriptPubKey: KaspaAddress.scriptPublicKey(from: wallet.publicAddress))
            // The id a scheduled post is keyed on (§5.10) is computed before submission; every real
            // submit is a free check that the computation still agrees with the node.
            let computed = KasiaTransactionBuilder.computeTransactionId(signedTx)
            if computed != submitted {
                AppLog.log("[KaPosts] computeTransactionId MISMATCH: computed %@, node %@", String(computed.prefix(12)), String(submitted.prefix(12)))
            }
            return submitted
        }
        // Only what shows on your profile: a post, reply, quote, edit, delete or poll.
        let action = payload.split(separator: ":", maxSplits: 4).dropFirst(2).first.map(String.init)
        if let action, ["post", "reply", "quote", "unquote", "edit", "delete", "poll"].contains(action) {
            Self.ownActivityAt = Date()
        }
        AppLog.log("[KaPosts] Submitted %@ action tx %@", String(payload.prefix(12)), String(txId.prefix(12)))
        // Refresh the wallet balance so the header updates live with the fee just spent - once
        // immediately, once after the UTXO change settles (Kaspa blocks are ~1s, so the second
        // pass reliably catches it).
        Task { @MainActor in
            _ = try? await WalletManager.shared.refreshBalance(force: true)
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            _ = try? await WalletManager.shared.refreshBalance(force: true)
        }
        return txId
    }
}


// MARK: - KaPosts notification poll (the bell's count)

/// Posts can't be turned off (owner, 2026-12-03; it could from 2026-11-28), so this is always true:
/// `DockLayout.hiddenSet` never holds Posts. The paths that asked still ask, and refuse if it were off.
enum KaPostsFeature {
    nonisolated static var isEnabled: Bool { !DockLayout.isHidden(.kaposts) && AccountKind.isWhole }
}

/// While the app is active this polls the indexer's notification stream on the shared foreground
/// beat (`ForegroundBeat`: every 30 s on Wi-Fi, 60 s on cellular; audit 2026-11-25 B4; every 5
/// minutes while push is registered, as a safety net: the push asks for a poll itself), keeps the
/// bell's unseen count and shows a banner for new activity on your posts (owner, 2026-11-22: "when
/// I'm in the app and someone likes my post ... I should see a banner"), so a banner shows even
/// when the push service misses one. `KaPostsBannerLedger` keeps it to one banner per action when
/// the push comes too. A KaPost push that arrives while the app is open asks for a poll at once
/// (`pollSoon()`). It stops in the background (`KaChatApp` calls `stop()`), where pushes alone
/// bring the banners.
@MainActor
final class KaPostsNotificationService {
    static let shared = KaPostsNotificationService()

    private var pollTask: Task<Void, Never>?
    /// When the last poll started, so a burst of pushes asks the indexer once.
    private var lastPollAt: Date?
    /// Whether the running poll task has polled yet. A task started while K wasn't active (a
    /// cold launch is `.inactive` at first) skips its first poll and sleeps to the next beat;
    /// the `start()` when K turns active then found the task and returned, so the first poll
    /// waited a beat (audit 2026-12-01-3 P5).
    private var polledSinceStart = false
    /// Activity older than this when a poll finds it gets no banner (it is in the bell): a
    /// return after a long absence doesn't replay a stack of banners.
    private static let bannerMaxAgeSeconds: Double = 10 * 60
    /// The most banners one poll shows; the rest are only counted in the bell.
    private static let maxBannersPerPoll = 3
    /// How far back one poll follows the bell's count (50 a page).
    private static let maxUnseenCountPages = 10

    /// True while KaPostsNotificationsView is on screen - mirrors the open-conversation rule:
    /// no banner for the very stream the user is looking at (set from that view's
    /// onAppear/onDisappear; consulted by `AppDelegate.willPresent`).
    var isNotificationsScreenVisible = false

    /// Follows the signed-in account (audit 2026-11-25 B19): the poll stops on Log Out, Delete
    /// Account and a switch, and starts again for the next account while the app is open.
    private var walletObserver: AnyCancellable?

    private init() {
        walletObserver = WalletManager.shared.$currentWallet
            .map { $0?.publicAddress }
            .removeDuplicates()
            .dropFirst()
            // after the assignment lands: `@Published` sends before the property changes
            .receive(on: DispatchQueue.main)
            .sink { [weak self] address in
                guard let self else { return }
                self.stop()
                if address != nil, UIApplication.shared.applicationState == .active {
                    self.start()
                }
            }
    }

    /// Last notification timestamp already surfaced (banner or Notifications screen), per
    /// wallet - anything at or before this never pings.
    private var lastSeenKey: String? {
        guard let address = WalletManager.shared.currentWallet?.publicAddress else { return nil }
        return "kaposts_notifications_last_seen_\(address)"
    }

    /// The ids of the notifications polls have already read, per wallet, newest last (audit
    /// 2026-12-10-3 L9): the timestamp cursor alone never counted an action the indexer listed
    /// late, under a newer one already seen.
    private func seenIdsKey(forLastSeenKey key: String) -> String { key + "_ids" }
    /// The cursor the id list was last written against: a build that moves the cursor without the
    /// list (an older one after a downgrade) leaves them apart, and the list then isn't trusted
    /// until a poll writes both again (audit 2026-12-10-5 L2).
    private static func seenIdsCursorKey(forLastSeenKey key: String) -> String { key + "_ids_cursor" }
    private static let maxSeenIds = 500

    /// Delete Account: the cursor, the id list and its stamp go with the account (audit 2026-12-10-5 L2).
    static func removeSeenState(forWallet address: String) {
        let key = "kaposts_notifications_last_seen_\(address)"
        for name in [key, key + "_ids", seenIdsCursorKey(forLastSeenKey: key)] {
            UserDefaults.standard.removeObject(forKey: name)
        }
    }
    /// How far under the timestamp cursor a late-listed action still counts: the banner window.
    private static let lateListedWindowSeconds: Double = bannerMaxAgeSeconds

    func start() {
        // No KaPost indexer on this network (testnet): nothing to poll.
        guard KaPostsAPIClient.hasIndexer else { return }
        // Posts switched off: none of its notifications
        guard KaPostsFeature.isEnabled else { return }
        // signed out (the sign-in screen): nothing to poll for
        guard WalletManager.shared.currentWallet != nil else { return }
        // A launch into the background (a push, background fetch) must not poll: K starts it
        // again when it becomes active (audit 2026-12-01-2 L18).
        guard UIApplication.shared.applicationState != .background else { return }
        if pollTask != nil {
            // Running and already polled, or still not active: nothing to do. A task that hasn't
            // polled yet is restarted now that K is active, so the poll runs at once (P5).
            guard !polledSinceStart, UIApplication.shared.applicationState == .active else { return }
            stop()
        }
        polledSinceStart = false
        pollTask = Task { [weak self] in
            // At once: K just opened or came back (or a push asked, `pollSoon`).
            if UIApplication.shared.applicationState == .active {
                self?.polledSinceStart = true
                self?.lastPollAt = Date()
                await self?.pollOnce()
            }
            while !Task.isCancelled {
                // On the shared beat, so a poll never wakes the radio by itself. With push
                // working, the push is the notice and asks for a poll itself (`pollSoon`); the
                // poll is only a safety net then, every 5 minutes (owner, 2026-11-25: "do it like
                // X"). Without push, every beat, since nothing else brings the banner. Checked
                // each beat, so registering or losing push takes effect at once.
                await ForegroundBeat.sleepUntilNextBeat(offset: 0.8)
                guard let self, !Task.isCancelled else { return }
                // Only while K is active (audit 2026-12-01-2 L18): a beat while it's inactive or
                // in the background asks nothing.
                guard UIApplication.shared.applicationState == .active else { continue }
                if Self.pushBringsActivity,
                   let lastPollAt = self.lastPollAt,
                   Date().timeIntervalSince(lastPollAt) < Self.pushSafetyNetInterval - 5 {
                    continue
                }
                self.polledSinceStart = true
                self.lastPollAt = Date()
                await self.pollOnce()
            }
        }
    }

    /// With push registered, how often the poll runs anyway, in case a push went missing.
    private static let pushSafetyNetInterval: TimeInterval = 5 * 60

    /// Push is on and this device is registered: KaPost activity arrives as pushes.
    private static var pushBringsActivity: Bool {
        let settings = AppSettings.load()
        return settings.notificationsEnabled
            && settings.notificationMode == .remotePush
            && PushNotificationManager.shared.isRegistered
    }

    /// Profile's bell opened: its count and banners catch up now, unless a poll ran in the last
    /// 15 s (the list itself loads on its own).
    func pollForBell() {
        pollSoon()
    }

    /// A KaPost push arrived while the app is open: poll now (the bell's count comes from the
    /// poll), unless one ran in the last 15 s. Does nothing while the poller is stopped.
    func pollSoon() {
        guard pollTask != nil else { return }
        if let lastPollAt, Date().timeIntervalSince(lastPollAt) < 15 { return }
        stop()
        start()
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// The Notifications screen calls this with the newest timestamp it displayed - what the
    /// user has seen on screen shouldn't ping later.
    func markSeen(upTo timestamp: Int64) {
        ChatService.clearDeliveredNotifications(threadIdentifier: "kaposts")
        guard let key = lastSeenKey else { return }
        let current = (UserDefaults.standard.object(forKey: key) as? NSNumber)?.int64Value ?? 0
        if timestamp > current {
            UserDefaults.standard.set(NSNumber(value: timestamp), forKey: key)
            // the id list still matches the cursor this build moved (audit 2026-12-10-5 L2)
            let stampKey = Self.seenIdsCursorKey(forLastSeenKey: key)
            if (UserDefaults.standard.object(forKey: stampKey) as? NSNumber)?.int64Value == current {
                UserDefaults.standard.set(NSNumber(value: timestamp), forKey: stampKey)
            }
        }
    }

    private func pollOnce() async {
        let settings = AppSettings.load()
        guard let pollAddress = WalletManager.shared.currentWallet?.publicAddress,
              let key = lastSeenKey else { return }
        // Asked with notifications off too: the poll is what keeps Profile's bell counting while
        // K is open, and only its banners belong to the switch (audit 2026-11-24 notifications).
        do {
            var page = try await KaPostsAPIClient.shared.fetchNotifications(limit: 50)
            var notifications = page.notifications
            // A long absence runs past the first page: the bell counts all of it, within reason.
            if let seenUpTo = (UserDefaults.standard.object(forKey: key) as? NSNumber)?.int64Value {
                var pages = 1
                while pages < Self.maxUnseenCountPages,
                      page.pagination?.hasMore == true, let cursor = page.pagination?.nextCursor, !cursor.isEmpty,
                      let oldest = notifications.map(\.timestamp).min(), oldest > seenUpTo,
                      let next = try? await KaPostsAPIClient.shared.fetchNotifications(limit: 50, before: cursor) {
                    page = next
                    notifications += next.notifications
                    pages += 1
                }
            }
            // The account may have changed while the pages loaded: these rows (and `key`) belong
            // to the old one, and counting them now would add them to the new account's bell.
            guard WalletManager.shared.currentWallet?.publicAddress == pollAddress else { return }
            // Remote-push mode: the push service delivers KaPosts pings (registered via
            // kaposts_pubkey) while the app is backgrounded or closed.
            if settings.notificationMode == .remotePush,
               UIApplication.shared.applicationState != .active { return }
            // a tip is a payment too: in Your Address as soon as it's in the bell (owner, 2027-01-01)
            for tip in notifications where tip.contentType == "tip" {
                ChatService.shared.followReceivedTip(txId: tip.id, at: UInt64(exactly: Self.milliseconds(tip.timestamp).rounded()))
            }
            guard let newest = notifications.map(\.timestamp).max() else { return }
            let idsKey = seenIdsKey(forLastSeenKey: key)
            let stampKey = Self.seenIdsCursorKey(forLastSeenKey: key)
            let savedIds = UserDefaults.standard.array(forKey: idsKey) as? [String]
            // Every id read this time joins the seen list (newest 500), whatever is counted below.
            func rememberIds() {
                var ids = savedIds ?? []
                let known = Set(ids)
                ids.append(contentsOf: notifications.map(\.id).filter { !$0.isEmpty && !known.contains($0) })
                if ids.count > Self.maxSeenIds { ids.removeFirst(ids.count - Self.maxSeenIds) }
                UserDefaults.standard.set(ids, forKey: idsKey)
            }
            // The cursor and the stamp saying the id list was written against it (audit 2026-12-10-5 L2).
            func saveCursor(_ value: Int64) {
                UserDefaults.standard.set(NSNumber(value: value), forKey: key)
                UserDefaults.standard.set(NSNumber(value: value), forKey: stampKey)
            }
            guard let lastSeen = (UserDefaults.standard.object(forKey: key) as? NSNumber)?.int64Value else {
                // First run for this wallet: baseline silently instead of replaying history.
                rememberIds()
                saveCursor(newest)
                return
            }
            // Trusted only when written against this very cursor: else the cursor alone, this once
            // (audit 2026-12-10-5 L2).
            let storedIds = (UserDefaults.standard.object(forKey: stampKey) as? NSNumber)?.int64Value == lastSeen ? savedIds : nil
            // Newer than the cursor, or a late-listed action under it within the banner window
            // whose id no poll has read (audit 2026-12-10-3 L9). With no id list yet (the first
            // poll of this build), the cursor alone, so nothing counts twice.
            let seenIds = Set(storedIds ?? [])
            let lateFloorMs = Self.milliseconds(lastSeen) - Self.lateListedWindowSeconds * 1000
            func isUnseen(_ notification: KaPostsAPIClient.KNotification) -> Bool {
                if notification.timestamp > lastSeen { return storedIds == nil || !seenIds.contains(notification.id) }
                guard storedIds != nil, !notification.id.isEmpty, !seenIds.contains(notification.id) else { return false }
                return Self.milliseconds(notification.timestamp) >= lateFloorMs
            }
            // Per-type toggles (Settings > Notifications > KaPosts): disabled kinds are
            // dropped HERE, after lastSeen already advanced past them above - silently
            // skipped for good, never counted later.
            let fresh = KaPostsAPIClient.oneRowPerAction(notifications).filter {
                isUnseen($0) &&
                settings.shouldNotifyKaPostsAction(contentType: $0.contentType, voteType: $0.voteType)
            }
            rememberIds()
            guard !fresh.isEmpty else {
                saveCursor(max(newest, lastSeen))
                return
            }
            saveCursor(max(newest, lastSeen))
            // The bell's unseen count: what arrived, less your own actions and hidden people.
            // Nothing is unseen while the notifications screen is open.
            let me = WalletManager.shared.currentWallet?.publicAddress
            let arrivals = fresh.filter { notification in
                guard let address = KaPostsAPIClient.kaspaAddress(fromPubkey: notification.userPublicKey) else { return false }
                return address != me && !KaPostsModerationStore.shared.isHidden(address)
            }
            if isNotificationsScreenVisible {
                KaPostsNotificationCenter.shared.markAllSeen()
            } else {
                KaPostsNotificationCenter.shared.recordArrivals(arrivals.count)
                if settings.notificationsEnabled, UIApplication.shared.applicationState == .active {
                    await postBanners(for: arrivals, account: pollAddress)
                }
            }
        } catch {
            AppLog.log("[KaPosts] Notification poll failed: %@", error.localizedDescription)
        }
    }

    // MARK: In-app banners

    /// Banners for the newest few recent arrivals, each once (`KaPostsBannerLedger`: not when its
    /// push already showed, and the push is held back if it comes later).
    private func postBanners(for arrivals: [KaPostsAPIClient.KNotification], account: String) async {
        let nowMs = Date().timeIntervalSince1970 * 1000
        let recent = arrivals
            .filter { nowMs - Self.milliseconds($0.timestamp) <= Self.bannerMaxAgeSeconds * 1000 }
            .sorted { $0.timestamp > $1.timestamp }
            .prefix(Self.maxBannersPerPoll)
        for notification in recent.reversed() {
            // Each banner waits on the last: an account switched meanwhile gets none of the
            // previous account's activity (audit 2026-12-01-2 L17).
            guard !isNotificationsScreenVisible,
                  UIApplication.shared.applicationState == .active,
                  WalletManager.shared.currentWallet?.publicAddress == account else { return }
            await postBanner(notification)
        }
    }

    /// Indexer timestamps are milliseconds; a seconds value is scaled up.
    private static func milliseconds(_ timestamp: Int64) -> Double {
        let value = Double(timestamp)
        return value < 100_000_000_000 ? value * 1000 : value
    }

    private func postBanner(_ notification: KaPostsAPIClient.KNotification) async {
        guard let address = KaPostsAPIClient.kaspaAddress(fromPubkey: notification.userPublicKey) else { return }
        let text = KaPostsAPIClient.stripMarker(notification.decodedContent ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = KaPostsBannerLedger.kind(contentType: notification.contentType, voteType: notification.voteType, hasText: !text.isEmpty)
        // A tip is a Posts notice (owner, 2026-12-14: never the tipper's chat). Its payment push, if it came, is the
        // same tip by its txid: no second banner.
        if kind == "tip", InAppBanner.pushArrived(notification.id.lowercased()) { return }
        let ledgerKey = KaPostsBannerLedger.key(actorPubkey: notification.userPublicKey, postId: notification.contentId, kind: kind)
        // Its push already came (maybe the one you tapped to open K): no second banner.
        guard !InAppBanner.pushArrived("kaposts:" + ledgerKey), KaPostsBannerLedger.claim(ledgerKey) else { return }

        // In the app's language (audit 2026-11-27 M10), one key per action with the name in it,
        // so each language puts the name where its word order wants it (audit 2026-12-01 L35).
        let L = AppLocalization.string
        let name = actorName(for: address)
        let locale = AppLocalization.locale
        func line(_ key: String) -> String { String(format: L(key), locale: locale, name) }
        let headline: String
        switch kind {
        case "like": headline = line("%@ liked your post")
        case "dislike": headline = line("%@ disliked your post")
        case "tip":
            if let sompi = notification.tipAmountSompi, sompi > 0 {
                headline = String(format: L("%1$@ tipped your post: %2$@"), locale: locale, name,
                                  "\(KaspaUnit.plain(sompi)) \(KaspaUnit.symbol)")
            } else {
                headline = line("%@ tipped your post")
            }
        case "reply": headline = line("%@ replied to your post")
        case "quote": headline = line("%@ quoted your post")
        case "repost": headline = line("%@ reposted your post")
        case "follow": headline = line("%@ followed you")
        case "mention": headline = line("%@ mentioned you in a post")
        default: headline = line("%@ interacted with your post")
        }

        let content = UNMutableNotificationContent()
        content.title = AppLocalization.string("Posts")
        content.body = headline + (text.isEmpty ? "" : ": \(String(text.prefix(200)))")
        content.threadIdentifier = "kaposts"
        // Sounds (and so vibrates) as the other in-app banners do (`InAppBanner.post`); it was
        // always silent (audit 2026-11-24 notifications).
        content.sound = AppSettings.load().incomingNotificationSoundEnabled ? .default : nil
        // A tap opens what the bell's row opens: the reply or quote itself, the post for a vote,
        // a mention's post, nothing for a follow (KaChatApp reads userInfo["postId"]).
        let targetTxId: String?
        switch kind {
        case "reply", "quote": targetTxId = notification.id
        case "follow": targetTxId = nil
        case "mention": targetTxId = (notification.contentId?.isEmpty == false) ? notification.contentId : notification.id
        default: targetTxId = notification.contentId
        }
        var userInfo: [String: Any] = ["actor_pubkey": notification.userPublicKey]
        // The push's own kind names, so `willPresent` (the Settings switches, the ledger) reads
        // the kind instead of guessing from the body: a reply saying "I liked your take" was
        // dropped as a like (audit 2026-11-24 notifications).
        if let pushKind = KaPostsBannerLedger.pushKind(for: kind) { userInfo["kaposts_kind"] = pushKind }
        if let targetTxId, !targetTxId.isEmpty { userInfo["postId"] = targetTxId }
        content.userInfo = userInfo

        let request = UNNotificationRequest(
            identifier: KaPostsBannerLedger.localIdentifierPrefix + notification.id,
            content: NotificationPrivacy.inApp(content),
            trigger: nil
        )
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            AppLog.log("[KaPosts] In-app banner failed: %@", error.localizedDescription)
        }
    }

    /// Your name for them, else their `.kachat` name, else a short address - as the feed shows them.
    private func actorName(for address: String) -> String {
        if let assigned = ContactsManager.shared.getContact(byAddress: address)?.assignedName {
            return KaPostsView.displayKasName(assigned)
        }
        if let name = KachatLive.identityName(address) { return name }
        return Contact.generateDefaultAlias(from: address)
    }
}

/// One banner per KaPost action while the app is open: the in-app banner from the poll and the
/// push for the same action (same actor, post and kind, within 15 minutes) never both show.
/// Whichever comes first claims the action; `AppDelegate.willPresent` holds back a push whose
/// action already showed.
@MainActor
enum KaPostsBannerLedger {
    /// Identifiers of the banners the poll posts, so `willPresent` lets its own through.
    static let localIdentifierPrefix = "kaposts-inapp-"
    private static let window: TimeInterval = 15 * 60
    private static var claimed: [String: Date] = [:]

    /// True the first time an action is claimed in the window; false when it already showed.
    static func claim(_ key: String) -> Bool {
        let now = Date()
        claimed = claimed.filter { now.timeIntervalSince($0.value) < window }
        guard claimed[key] == nil else { return false }
        claimed[key] = now
        return true
    }

    static func key(actorPubkey: String?, postId: String?, kind: String) -> String {
        var actor = (actorPubkey ?? "").lowercased()
        // A compressed key and its x-only form are the same person.
        if actor.count == 66 { actor = String(actor.dropFirst(2)) }
        return "\(actor)|\((postId ?? "").lowercased())|\(kind)"
    }

    /// The kind from the indexer's notification row.
    static func kind(contentType: String?, voteType: String?, hasText: Bool) -> String {
        switch contentType {
        case "vote": return voteType == "downvote" ? "dislike" : "like"
        case "tip": return "tip"
        case "reply": return "reply"
        case "quote": return hasText ? "quote" : "repost"
        case "follow": return "follow"
        case "mention": return "mention"
        default: return "other"
        }
    }

    /// The push's `kaposts_kind` for a ledger kind (the inverse of `kind(pushKind:body:)`), for
    /// the poll's own banners. Nil for a kind no push names.
    static func pushKind(for kind: String) -> String? {
        switch kind {
        case "like": return "vote_up"
        case "dislike": return "vote_down"
        case "reply", "quote", "repost", "follow", "mention", "tip": return kind
        default: return nil
        }
    }

    /// The kind from a push: its `kaposts_kind`, else read from the body's wording.
    static func kind(pushKind: String?, body: String) -> String {
        switch pushKind {
        case "vote_up": return "like"
        case "vote_down": return "dislike"
        case "reply": return "reply"
        case "quote": return "quote"
        case "repost": return "repost"
        case "follow": return "follow"
        case "mention": return "mention"
        case "tip": return "tip"
        default: break
        }
        let lowered = body.lowercased()
        if lowered.contains("disliked your") { return "dislike" }
        if lowered.contains("liked your") { return "like" }
        if lowered.contains("replied to your") { return "reply" }
        if lowered.contains("quoted your") { return "quote" }
        if lowered.contains("reposted your") { return "repost" }
        if lowered.contains("followed you") { return "follow" }
        if lowered.contains("mentioned you") { return "mention" }
        if lowered.contains("tipped your") { return "tip" }
        return "other"
    }
}

/// The speed a post's composer picked (owner, 2026-12-08: its fee line opens the Network Fee panel), kept by the post's text
/// until it goes out, through the undo countdown and a retry.
@MainActor
enum KaPostFeeChoice {
    /// By account and text, with when it was picked: another account's post, or the same words written later (from a
    /// thread's reply bar, an hour on), never pay it (audit 2026-12-08 L2). It goes once the post has gone.
    /// Each post of these words still to go, in the order they were posted, with its speed (Normal too): one waiting
    /// keeps its own when the same words are posted again at another (audit 2026-12-08-3 L5).
    private static var scales: [String: [(scale: Double, at: Date)]] = [:]

    private static func key(_ text: String) -> String {
        let account = WalletManager.shared.currentWallet?.publicAddress.lowercased() ?? ""
        return account + "|" + text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func prune() {
        // only old picks go: the undo countdown and a retry are well within 15 minutes
        scales = scales.compactMapValues { list in
            let kept = list.filter { Date().timeIntervalSince($0.at) < 15 * 60 }
            return kept.isEmpty ? nil : kept
        }
    }

    /// A post of these words is on its way at `scale` (two posts of a thread with the same words each pay theirs,
    /// audit 2026-12-08-2 L5).
    static func set(_ scale: Double, for text: String) {
        prune()
        scales[key(text), default: []].append((FeeSpeed.clamp(scale), Date()))
    }

    /// The speed of the oldest post of these words still to go.
    static func scale(for text: String) -> Double {
        prune()
        return scales[key(text)]?.first?.scale ?? 1
    }

    /// The oldest post of these words went.
    static func done(for text: String) {
        let key = key(text)
        guard var list = scales[key], !list.isEmpty else { return }
        list.removeFirst()
        scales[key] = list.isEmpty ? nil : list
    }

    /// A post of these words failed for good: its pick leaves the queue, so the next post of the same words never takes
    /// it, and goes with the failed post for its Retry (audit 2026-12-08-6 M3).
    static func failed(for text: String) -> Double? {
        let key = key(text)
        guard var list = scales[key], !list.isEmpty else { return nil }
        let first = list.removeFirst()
        scales[key] = list.isEmpty ? nil : list
        return first.scale
    }

    /// The speed of the newest post of these words still to go (taken by an undo toast when it shows).
    static func latest(for text: String) -> Double? {
        scales[key(text)]?.last?.scale
    }

    /// A post of these words taken back before it went: its own speed goes with it, the newest one of that speed when
    /// known (audit 2026-12-08-5 L11), else the newest.
    static func undone(for text: String, scale: Double? = nil) {
        let key = key(text)
        guard var list = scales[key], !list.isEmpty else { return }
        if let scale, let index = list.lastIndex(where: { abs($0.scale - scale) < 0.001 }) {
            list.remove(at: index)
        } else {
            list.removeLast()
        }
        scales[key] = list.isEmpty ? nil : list
    }

    /// Words posted with no speed picked (a thread's reply bar, the quick composer): they go at Normal, in their turn.
    static func clear(for text: String) {
        set(1, for: text)
    }
}
