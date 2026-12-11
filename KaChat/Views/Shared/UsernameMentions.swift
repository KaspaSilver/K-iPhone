import Combine
import SwiftUI

// @mentions by .kachat username (owner, 2026-11-24): in group chats, public chats and KaPost you
// can @ someone only if they have a username. One set of rules for all three:
// - group chats keep their wire format: the mention goes out as `@<address>` (GroupMentionCodec),
//   so it survives a rename, and shows as the member's current @username;
// - public chats and KaPost are public text: the mention is the plain `@username` (KaPost also signs
//   the mentioned keys, `mentionedPubkeys(in:)`);
// - a token is only a mention when it is a valid username (`a-z 0-9 -`, 1-32, an optional
//   `.kachat` ending); `@word` that can't be a username stays text.

enum UsernameMention {
    /// `@alice` / `@alice.kachat` after a start of text, a space or an opening bracket or quote.
    private static let tokenRegex = try? NSRegularExpression(
        pattern: #"(^|[\s(\[{<"'])@([A-Za-z0-9-]{1,32})(\.kachat)?(?![A-Za-z0-9-])"#,
        options: [.caseInsensitive]
    )

    struct Token {
        /// Where `@name` (with any ending) sits in the text.
        let range: NSRange
        /// The bare username, lowercased.
        let name: String
    }

    private final class TokensBox {
        let tokens: [Token]
        init(_ tokens: [Token]) { self.tokens = tokens }
    }

    /// Per text: a room's bubbles ask on every redraw (the outline, the styled text), and the
    /// regex ran each time (2026-11-25 smoothness sweep). NSCache is thread-safe.
    private static let tokenMemo: NSCache<NSString, TokensBox> = {
        let cache = NSCache<NSString, TokensBox>()
        cache.countLimit = 1_000
        return cache
    }()

    /// Every username-shaped @token in `text`. Cheap when there's no "@".
    static func tokens(in text: String) -> [Token] {
        guard text.contains("@") else { return [] }
        let key = text as NSString
        if let cached = tokenMemo.object(forKey: key) { return cached.tokens }
        let found = scanTokens(in: text)
        tokenMemo.setObject(TokensBox(found), forKey: key)
        return found
    }

    private static func scanTokens(in text: String) -> [Token] {
        guard let regex = tokenRegex else { return [] }
        let ns = text as NSString
        let found: [Token] = regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let nameRange = match.range(at: 2)
            let name = ns.substring(with: nameRange).lowercased()
            guard KachatNames.Codec.isValid(name) else { return nil }
            let start = nameRange.location - 1  // the "@"
            let end = match.range(at: 3).location != NSNotFound ? NSMaxRange(match.range(at: 3)) : NSMaxRange(nameRange)
            return Token(range: NSRange(location: start, length: end - start), name: name)
        }
        guard !found.isEmpty else { return found }
        // Links first: an @name inside a web address (mastodon.social/@bob) is part of the link,
        // not a mention (audit 2026-12-06 L19). Memoized with the tokens, so it runs once per text.
        let links = webLinkRanges(in: text)
        guard !links.isEmpty else { return found }
        return found.filter { token in
            !links.contains { NSIntersectionRange($0, token.range).length > 0 }
        }
    }

    /// Where http(s) links sit in `text`, as the link detector finds them.
    private static func webLinkRanges(in text: String) -> [NSRange] {
        guard let detector = SharedDetectors.link else { return [] }
        let ns = text as NSString
        return detector.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length)).compactMap { match in
            guard let scheme = match.url?.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
            return match.range
        }
    }

    /// The username someone is @'d by, as the app shows names (with or without the ending): nil
    /// when they have none, so they can't be mentioned.
    @MainActor
    static func handle(for address: String) -> String? {
        guard let label = KachatNamesRegistry.shared.cachedIdentity(for: address)?.label,
              KachatNames.Codec.isValid(KachatNames.Codec.normalize(label)) else { return nil }
        return KachatNameLabel.display(KachatNames.Codec.normalize(label))
    }

    /// As `handle(for:)`, but asks the network only for an address never looked up: a cached name is used as it is, so
    /// a room's @ list doesn't queue a lookup per sender on every keystroke (audit 2026-12-10-2 L13).
    @MainActor
    static func handleLookingUpOnlyUncached(for address: String) -> String? {
        let registry = KachatNamesRegistry.shared
        guard let label = (registry.cachedIdentityWithoutLookup(for: address) ?? registry.cachedIdentity(for: address))?.label,
              KachatNames.Codec.isValid(KachatNames.Codec.normalize(label)) else { return nil }
        return KachatNameLabel.display(KachatNames.Codec.normalize(label))
    }

    /// The bare username of the signed-in account, if it has one.
    @MainActor
    static var myName: String? {
        guard let me = WalletManager.shared.currentWallet?.publicAddress,
              let label = KachatNamesRegistry.shared.cachedIdentity(for: me)?.label else { return nil }
        return KachatNames.Codec.normalize(label)
    }

    /// Whether public text @'s the signed-in account by its username.
    @MainActor
    static func mentionsMe(_ text: String) -> Bool {
        guard let me = myName else { return false }
        return tokens(in: text).contains { $0.name == me }
    }

    /// Opens the profile of whoever `name` belongs to (KaPost's profile sheet; your own name, the
    /// Profile tab). Unknown names do nothing.
    @MainActor
    static func openProfile(name: String) {
        Task { @MainActor in
            guard let resolution = NameServicesClient.primary(of: await NameServicesClient.shared.resolveEverywhere(name), typed: name),
                  let address = resolution.address else { return }
            KaPostsDeepLink.openProfile(address: address)
        }
    }
}

extension UsernameMention {
    /// The URL scheme a mention run links to; `UsernameMention.handle(url:)` opens it.
    static let linkScheme = "kachat-username"

    private final class AttributedBox {
        let value: AttributedString?
        init(_ value: AttributedString?) { self.value = value }
    }

    /// Per text and side: a room's rows build this on every redraw, and it runs the link detector
    /// (audit 2026-12-06 M8). NSCache is thread-safe.
    private static let attributedMemo: [Bool: NSCache<NSString, AttributedBox>] = {
        func make() -> NSCache<NSString, AttributedBox> {
            let cache = NSCache<NSString, AttributedBox>()
            cache.countLimit = 500
            return cache
        }
        return [true: make(), false: make()]
    }()

    /// Public text (a room message) with each @username styled and tappable (opens the
    /// profile through `linkScheme`). nil when the text mentions nobody, so plain text stays plain.
    static func attributed(_ text: String, isOutgoing: Bool) -> AttributedString? {
        guard text.contains("@") else { return nil }
        let key = text as NSString
        if let cached = attributedMemo[isOutgoing]?.object(forKey: key) { return cached.value }
        let built = buildAttributed(text, isOutgoing: isOutgoing)
        attributedMemo[isOutgoing]?.setObject(AttributedBox(built), forKey: key)
        return built
    }

    private static func buildAttributed(_ text: String, isOutgoing: Bool) -> AttributedString? {
        let found = tokens(in: text)
        guard !found.isEmpty else { return nil }
        let ns = text as NSString
        var out = AttributedString()
        var cursor = 0
        for token in found {
            if token.range.location > cursor {
                out += AttributedString(ns.substring(with: NSRange(location: cursor, length: token.range.location - cursor)))
            }
            // shown as "@alice", never with the ending, whatever the sender typed (owner,
            // 2026-11-26); the link still names the username
            var mention = AttributedString("@\(token.name)")
            mention.font = .body.weight(.semibold)
            mention.foregroundColor = isOutgoing ? .white : .accentColor
            mention.link = URL(string: "\(linkScheme)://\(token.name)")
            out += mention
            cursor = NSMaxRange(token.range)
        }
        if cursor < ns.length {
            out += AttributedString(ns.substring(from: cursor))
        }
        linkWebAddresses(in: &out, isOutgoing: isOutgoing)
        return out
    }

    /// Web links in a mention message, tappable as in any other message (owner, 2026-12-06).
    private static func linkWebAddresses(in out: inout AttributedString, isOutgoing: Bool) {
        guard let detector = SharedDetectors.link else { return }
        let plain = String(out.characters)
        let ns = plain as NSString
        for match in detector.matches(in: plain, options: [], range: NSRange(location: 0, length: ns.length)) {
            guard let url = match.url,
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let range = Range(match.range, in: plain) else { continue }
            let startOffset = plain.distance(from: plain.startIndex, to: range.lowerBound)
            let length = plain.distance(from: range.lowerBound, to: range.upperBound)
            let start = out.characters.index(out.startIndex, offsetBy: startOffset)
            let end = out.characters.index(start, offsetBy: length)
            // never over an @username run
            guard out[start..<end].runs.allSatisfy({ $0.link == nil }) else { continue }
            out[start..<end].link = url
            out[start..<end].underlineStyle = .single
            out[start..<end].foregroundColor = isOutgoing ? .white : .blue
        }
    }

    /// A web link tapped in mention text waits a moment, so the double-tap that opens the
    /// reactions doesn't open the link's choices on its first tap (audit 2026-12-06 L18).
    @MainActor
    enum LinkTapDelay {
        private static var pending: Task<Void, Never>?
        private static var lastDoubleTap = Date.distantPast

        /// Runs `action` in 0.3 s unless a double-tap comes first.
        static func schedule(_ action: @escaping @MainActor () -> Void) {
            pending?.cancel()
            pending = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                pending = nil
                guard Date().timeIntervalSince(lastDoubleTap) > 0.5 else { return }
                action()
            }
        }

        /// The bubble was double-tapped: a link tap waiting is dropped.
        static func noteDoubleTap() {
            lastDoubleTap = Date()
            pending?.cancel()
            pending = nil
        }
    }

    /// Opens a `linkScheme` URL's profile; false for any other URL.
    @MainActor
    static func handle(url: URL) -> Bool {
        guard url.scheme == linkScheme, let name = url.host, KachatNames.Codec.isValid(name) else { return false }
        openProfile(name: name)
        return true
    }
}

/// Someone who can be @'d: their address and the username the @ inserts.
struct MentionCandidate: Identifiable, Hashable {
    let address: String
    let handle: String
    var id: String { address.lowercased() }
}

/// The list of people to @ above a composer: tap one to insert their username. Worked out in the
/// list itself, which watches names and pictures (`IdentityChangeTicker`, one publish per quarter second rather than
/// every registry change; audit 2026-12-10-2 L13), so people show as their usernames arrive.
struct MentionSuggestionList: View {
    @ObservedObject private var identities = IdentityChangeTicker.shared
    let source: () -> [MentionCandidate]
    let onPick: (MentionCandidate) -> Void

    private static let rowHeight: CGFloat = 44
    private static let visibleRows = 5

    var body: some View {
        let candidates = source()
        if !candidates.isEmpty {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(candidates) { candidate in
                        Button {
                            Haptics.selection()
                            onPick(candidate)
                        } label: {
                            HStack(spacing: 10) {
                                KNSAvatarView(avatarURLString: nil, fallbackText: candidate.handle, size: 28,
                                              contactAddress: candidate.address)
                                Text(verbatim: "@\(candidate.handle)")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 12)
                            .frame(height: Self.rowHeight)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(verbatim: "@\(candidate.handle)"))
                        if candidate.id != candidates.last?.id { Divider().padding(.leading, 50) }
                    }
                }
            }
            .frame(height: Self.rowHeight * CGFloat(min(candidates.count, Self.visibleRows)))
            .background(RoundedRectangle(cornerRadius: 14).fill(Color(.secondarySystemBackground)))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.08), lineWidth: 1))
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
        }
    }
}

/// Who KaPost's @ suggests (2026-11-24: it offered chat contacts only, so one person): the people
/// you follow, people whose posts you've seen lately, then your contacts - only those with a
/// username, never you - plus a name looked up as you type.
enum KaPostMentionSources {
    private static let lock = NSLock()
    private static var recent: [String] = []
    /// The account `recent` was gathered for: another account starts with none of its names
    /// (audit 2026-12-10-5 L3: the last account's posters were offered after a switch).
    private static var recentOwner: String?

    /// Forgets the posters read under another account; the first owner seen is adopted.
    private static func forgetIfAccountChanged(_ owner: String?) {
        lock.lock(); defer { lock.unlock() }
        guard recentOwner != owner else { return }
        if recentOwner != nil { recent.removeAll() }
        recentOwner = owner
    }

    @MainActor private static var accountWatch: AnyCancellable?

    /// Clears the posters the moment the account changes (sign-out, a switch), so the new
    /// account's own reads are kept. Called by Posts as it shows and by `handles`.
    @MainActor
    static func watchAccount() {
        guard accountWatch == nil else { return }
        forgetIfAccountChanged(WalletManager.shared.currentWallet?.publicAddress.lowercased())
        accountWatch = WalletManager.shared.$currentWallet
            .map { $0?.publicAddress.lowercased() }
            .removeDuplicates()
            .sink { owner in forgetIfAccountChanged(owner) }
    }

    /// A poster whose post was read (the feed, threads, profiles): offered by the @.
    static func notePoster(_ address: String) {
        let key = address.lowercased()
        lock.lock(); defer { lock.unlock() }
        if let index = recent.firstIndex(of: key) { recent.remove(at: index) }
        recent.insert(key, at: 0)
        if recent.count > 300 { recent.removeLast(recent.count - 300) }
    }

    private static var recentPosters: [String] {
        lock.lock(); defer { lock.unlock() }
        return recent
    }

    /// The usernames to offer for `query` (what's typed after the "@"), as K shows names.
    @MainActor
    static func handles(query: String, extra: String?) -> [String] {
        let me = WalletManager.shared.currentWallet?.publicAddress.lowercased()
        watchAccount()
        forgetIfAccountChanged(me)
        let typed = KachatNames.Codec.normalize(query)
        var seen = Set<String>()
        var out: [String] = []
        func consider(_ address: String) {
            let key = address.lowercased()
            guard key != me, seen.insert(key).inserted, let handle = UsernameMention.handle(for: address),
                  typed.isEmpty || KachatNames.Codec.normalize(handle).hasPrefix(typed),
                  !out.contains(handle) else { return }
            out.append(handle)
        }
        for address in KaPostsFollowStore.shared.following.sorted() { consider(address) }
        for address in recentPosters.prefix(200) { consider(address) }
        for contact in ContactsManager.shared.activeContacts { consider(contact.address) }
        var result = Array(out.prefix(30))
        if let extra = extra.map({ KachatNameLabel.display(KachatNames.Codec.normalize($0)) }),
           !result.contains(extra), typed.isEmpty || KachatNames.Codec.normalize(extra).hasPrefix(typed) {
            result.insert(extra, at: 0)
        }
        return result
    }
}
