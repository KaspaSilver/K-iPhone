import Foundation
import CryptoKit
import ImageIO
import UIKit

// MARK: - Internal KaChat links

/// A link that points back INSIDE KaChat rather than out at the web. Recognized anywhere a
/// message body is rendered so it previews as a native in-app card and opens the target screen
/// on tap, instead of leaving the app (or, for the universal-link form, being scraped over the
/// network like any stranger's URL - see `LinkPreviewService`).
///
/// Wire contract, shared with the Android client (both platforms emit AND accept both forms):
///
/// | Target         | Custom scheme                  | Universal link                                    |
/// |----------------|--------------------------------|---------------------------------------------------|
/// | Profile          | `kachat://profile/<address>`   | `https://share.kdigitalfreedom.app/u/<address>`                  |
/// | KaPost post      | `kachat://kapost/<txid>` (or `kaposts://kapost/<txid>`) | `https://share.kdigitalfreedom.app/post/<txid>` |
/// | Payment request  | `kachat://pay/<address>?amount=<KAS>&memo=<text>[&chat=1]&by=<address>&sig=<hex>` | `https://share.kdigitalfreedom.app/pay/<address>?…` |
///
/// `<address>` is a full Kaspa address; in the universal form a mainnet address may drop its
/// `kaspa:` prefix (the app writes it without, so the link reads cleanly), and a missing
/// prefix means mainnet.
/// Everything a pasted link carries is attacker-controlled, so `parse` re-validates every
/// address from scratch rather than trusting the URL's text.
///
/// A KaPost post link opens the post in KaPosts, and a Public Chat room link (`/broadcast/`,
/// `kachat://broadcast/`) the room (both back in KaChat since 2026-11-21). Room names are
/// re-validated from scratch (`normalizeAndValidateChannel`): a malformed or hostile name is
/// rejected outright, never joined.
enum KaChatInternalLink: Equatable {
    /// Someone's KaChat profile: opens their User Info (yours too, for your own link).
    case profile(address: String)
    /// A post on KaPosts: opens it in the feed.
    case kaPost(txId: String)
    /// A Public Chats room: opens it (joining it first, once asked).
    case publicChatRoom(channel: String)
    /// A request to be paid: opens Send Kaspa with the address, amount and memo filled in
    /// (`PaymentRequest`).
    case paymentRequest(PaymentRequest)
    /// A Kaspa Hub card (Explorer, KaPlay, Portfolio...): opens that section, wherever it lives
    /// (2026-11-25: a hold on a Hub card copies it). `https://share.kdigitalfreedom.app/hub/<AppTab.linkSlug>`.
    case hubSection(AppTab)
    /// A Kaspa Gift anyone with the link can open: `https://share.kdigitalfreedom.app/gift/open#<code>`.
    case gift(KaspaGiftLink)
    /// An invite for someone new (`InviteLink`): the gift's link and page, told apart by its code.
    case invite(InviteLink)
    /// Someone's gift request link (`GiftAskLink`): someone new asks them for a gift. The look only for now
    /// (`GiftRequests.isPreview`). `https://share.kdigitalfreedom.app/ask/<address>`.
    case giftAsk(GiftAskLink)

    /// The universal-link host - the only host the app ever writes into a share (owner, 2026-12-04;
    /// `kachat.app` before). With K installed iOS opens these links in the app; without it, the site shows the profile or
    /// request with the download buttons, and unfurls a preview in every chat app
    /// (see KACHAT_APP_LINKS.md).
    static let universalLinkHost = "share.kdigitalfreedom.app"

    /// Read and opened as ours: `kachat.app` too, for every link shared before and the other apps' until they move.
    static let linkHosts: Set<String> = [universalLinkHost, "kachat.app"]

    /// The one profile link every share button hands out - your own (Profile, beside the title)
    /// and anyone else's (User Info > Share) - so the two can never drift apart:
    /// `https://share.kdigitalfreedom.app/u/<address without kaspa:>`, lowercased and trimmed.
    static func profileShareURL(for address: String) -> URL? {
        let normalized = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        return URL(string: KaChatInternalLink.profile(address: normalized).universalLinkString)
    }

    /// The https form of the link - survives apps that strip unknown schemes, and
    /// falls back to the web/App Store for people who don't have KaChat installed.
    var universalLinkString: String {
        switch self {
        case .profile(let address):
            let path = address.hasPrefix("kaspa:") ? String(address.dropFirst("kaspa:".count)) : address
            return "https://\(Self.universalLinkHost)/u/\(path)"
        case .paymentRequest(let request):
            return "https://\(Self.universalLinkHost)/pay/\(request.linkTail)"
        case .kaPost(let txId):
            return "https://\(Self.universalLinkHost)/post/\(txId)"
        case .publicChatRoom(let channel):
            return "https://\(Self.universalLinkHost)/broadcast/\(channel)"
        case .hubSection(let tab):
            return "https://\(Self.universalLinkHost)/hub/\(tab.linkSlug ?? "")"
        case .gift(let link):
            return link.url?.absoluteString ?? ""
        case .invite(let link):
            return link.url?.absoluteString ?? ""
        case .giftAsk(let link):
            return link.url?.absoluteString ?? ""
        }
    }

    /// The link a hold on a Kaspa Hub card copies: `https://share.kdigitalfreedom.app/hub/<slug>`. Nil for a tab
    /// that isn't a Hub card (the dock's).
    static func hubSectionShareURL(for tab: AppTab) -> URL? {
        guard tab.linkSlug != nil else { return nil }
        return URL(string: KaChatInternalLink.hubSection(tab).universalLinkString)
    }

    /// What sharing a public chat room copies: the https link alone, whose preview already says
    /// "Join #room on K" (owner, 2026-12-06; a line saying so came first before). Only the https form
    /// goes out: it previews everywhere and opens the app when it is installed, and a bare
    /// `kachat://` line previews nowhere. Single definition so the room screen's Share button and
    /// the list row's share menu can't drift apart.
    static func publicChatRoomShareText(channel: String) -> String {
        // Through the same gate an INCOMING link goes through, so a share can never emit a link
        // this app would refuse to open (and a stray leading "#" is stripped, not doubled).
        let normalized = normalizeAndValidateChannel(channel) ?? PublicChatChannelName.normalize(channel)
        let link = KaChatInternalLink.publicChatRoom(channel: normalized)
        return link.universalLinkString
    }

    // MARK: Parsing

    /// Both link forms -> a validated target, or nil for anything else (including a
    /// well-formed-looking link whose payload fails validation).
    static func parse(_ url: URL) -> KaChatInternalLink? {
        guard let scheme = url.scheme?.lowercased() else { return nil }
        // `pathComponents` percent-decodes for us, and drops the leading "/" marker below.
        let parts = url.pathComponents.filter { $0 != "/" }
        switch scheme {
        case "kachat":
            // kachat://<target>/<payload> - exactly one payload component, so a link with extra
            // path segments (kachat://profile/a/b) is rejected rather than silently truncated.
            guard let host = url.host?.lowercased(), parts.count == 1, let payload = parts.first else { return nil }
            switch host {
            case "profile": return profileLink(rawAddress: payload)
            case "pay": return PaymentRequest(rawAddress: payload, url: url).map { .paymentRequest($0) }
            case "kapost": return kaPostLink(rawTxId: payload)
            case "broadcast": return publicChatLink(rawChannel: payload)
            case "hub": return AppTab(linkSlug: payload).map { .hubSection($0) }
            case "gift": return giftLink(url)
            case "ask": return giftAskLink(rawAddress: payload)
            default: return nil
            }
        case "kapay", "kachatwallet":
            // KaPay's own schemes (kachatwallet:// was its name before KaPay): registered here
            // since KaPay retired (2026-11-21), so its profile and payment request links open
            // in KaChat. The targets are the same as kachat://.
            guard let host = url.host?.lowercased(), parts.count == 1, let payload = parts.first else { return nil }
            switch host {
            case "profile": return profileLink(rawAddress: payload)
            case "pay": return PaymentRequest(rawAddress: payload, url: url).map { .paymentRequest($0) }
            default: return nil
            }
        case "kaposts":
            // KaPost's own scheme (registered here since KaPost retired, 2026-11-21): its post
            // and room links are ours to recognize.
            guard let host = url.host?.lowercased(), parts.count == 1, let payload = parts.first else { return nil }
            switch host {
            case "kapost": return kaPostLink(rawTxId: payload)
            case "broadcast": return publicChatLink(rawChannel: payload)
            default: return nil
            }
        case "http", "https":
            var host = url.host?.lowercased() ?? ""
            if host.hasPrefix("www.") { host.removeFirst(4) }
            guard linkHosts.contains(host), parts.count == 2 else { return nil }
            switch parts[0].lowercased() {
            case "u": return profileLink(rawAddress: parts[1])
            case "pay": return PaymentRequest(rawAddress: parts[1], url: url).map { .paymentRequest($0) }
            case "post": return kaPostLink(rawTxId: parts[1])
            case "broadcast": return publicChatLink(rawChannel: parts[1])
            case "hub": return AppTab(linkSlug: parts[1]).map { .hubSection($0) }
            case "gift": return giftLink(url)
            case "ask": return giftAskLink(rawAddress: parts[1])
            default: return nil
            }
        default:
            return nil
        }
    }

    private static func giftAskLink(rawAddress: String) -> KaChatInternalLink? {
        guard GiftRequests.isPreview else { return nil }
        return GiftAskLink(rawAddress: rawAddress).map { .giftAsk($0) }
    }

    private static func giftLink(_ url: URL) -> KaChatInternalLink? {
        // Only where the link says `/gift/open#` as written (any case): that's what
        // `KaspaGiftLink.isIn` hides from previews and banners, so a percent-encoded path or
        // another last segment can't open a gift whose secret shows in a list.
        guard url.absoluteString.range(of: "/gift/open#", options: .caseInsensitive) != nil,
              let code = url.fragment else { return nil }
        return KaspaGiftLink(code: code).map { .gift($0) } ?? InviteLink(code: code).map { .invite($0) }
    }

    /// A post id is attacker-controlled too: letters, digits, "-" and "_" only, of a sane length
    /// (KaPost's own rule), so nothing else rides into the `kaposts://` link it opens.
    private static func kaPostLink(rawTxId: String) -> KaChatInternalLink? {
        let id = rawTxId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id.count >= 8, id.count <= 128 else { return nil }
        guard id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        return .kaPost(txId: id)
    }

    private static func publicChatLink(rawChannel: String) -> KaChatInternalLink? {
        guard let channel = normalizeAndValidateChannel(rawChannel) else { return nil }
        return .publicChatRoom(channel: channel)
    }

    /// The single gate every pasted/scanned room name passes through before it can be joined or
    /// opened. Beyond `PublicChatChannelName`'s own rules (non-empty, <= 36 chars, no whitespace,
    /// no colon) this rejects:
    /// - URL-structural characters (`/ \ ? # % @`), which can only come from a malformed link;
    /// - `..`, so no path-traversal-looking name ever reaches the store's file/key paths;
    /// - control characters and Unicode bidi/zero-width formatting, the classic way to make a
    ///   room invite *render* as a different room than the one it actually joins.
    /// A leading `#` is tolerated and stripped (people paste "#kaspa").
    /// A retired room's name comes back as the room that replaced it
    /// (`PublicChatService.retiredChannels`: "kachat-bugs" is "report-bugs"), so an old link, a
    /// push or a typed name opens the live room on every path (audit 2026-11-25 C2). The move off
    /// the old room and leaving it use `PublicChatChannelName.normalize`, which keeps the old name.
    static func normalizeAndValidateChannel(_ rawChannel: String) -> String? {
        var raw = rawChannel.trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasPrefix("#") { raw.removeFirst() }
        let normalized = PublicChatChannelName.normalize(raw)
        guard PublicChatChannelName.isValid(normalized) else { return nil }
        guard !normalized.contains("..") else { return nil }
        let structural: Set<Character> = ["/", "\\", "?", "#", "%", "@", "\"", "'", "<", ">"]
        guard !normalized.contains(where: { structural.contains($0) }) else { return nil }
        guard !normalized.unicodeScalars.contains(where: isDisallowedScalar) else { return nil }
        // the machinery rooms (chess, the bots, the arcade) are never a chat anyone joins, from a link or by name
        // (audit 2026-12-07-2 L24)
        guard !PublicChatService.isReservedRoom(normalized) else { return nil }
        return PublicChatService.retiredChannels[normalized] ?? normalized
    }

    /// `kaposts://compose?text=...`: a pre-written post from another app (KaPost's link), for the
    /// KaPosts composer. The text is cleaned like a link payload and cut to a post's length.
    static func composeText(from url: URL) -> String? {
        guard url.scheme?.lowercased() == "kaposts", url.host?.lowercased() == "compose",
              url.pathComponents.filter({ $0 != "/" }).isEmpty,
              let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "text" })?.value else { return nil }
        let kept = raw.unicodeScalars.filter { $0 == "\n" || !isDisallowedScalar($0) }
        let text = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(KaPostsView.postCharacterLimit))
    }

    /// `kapay://market` (or `kachatwallet://market`): KaPay's .kachat Marketplace, the .kachat
    /// tab's Marketplace page here.
    static func isMarketLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "kapay" || scheme == "kachatwallet" else { return false }
        return url.host?.lowercased() == "market" && url.pathComponents.allSatisfy { $0 == "/" }
    }

    private static func isDisallowedScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format {
            return true
        }
        switch scalar.value {
        case 0x200B...0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF: return true
        default: return false
        }
    }

    /// A pasted address is attacker-controlled like everything else in a link: it has to be a
    /// valid Kaspa address, checksum and all, or the link is not ours.
    /// The address opens on the network the app runs on: a link without a prefix (or shared
    /// from the other network) names the same key, so it becomes that key's address here -
    /// a `kaspa:` contact on testnet could never be reached (IOS-003).
    private static func profileLink(rawAddress: String) -> KaChatInternalLink? {
        let raw = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.count <= 100, let address = KaspaAddress.onActiveNetwork(raw) else { return nil }
        return .profile(address: address)
    }

    // MARK: Detection inside message text

    /// One internal link found inside a message body.
    struct Match: Equatable {
        let link: KaChatInternalLink
        let url: URL
        /// The exact substring matched, so the caller can tell "the message IS this link" from
        /// "the message mentions this link".
        let matchedText: String
        /// True when the trimmed message consists of nothing but this link - the card then
        /// replaces the text bubble entirely (matching how a bare http link already renders).
        let coversWholeMessage: Bool
    }

    /// Both link forms, anywhere in free text. `NSDataDetector` (what `MessageTextRenderPlan`
    /// uses) only ever yields http(s) URLs, so the `kachat://` form needs its own scan; the
    /// universal form is matched here too so it is claimed as INTERNAL before the generic
    /// preview path can fetch it over the network.
    private static let pattern =
        #"(?:kachat://(?:profile|pay|kapost|broadcast|hub|gift|ask)/|kapay://(?:profile|pay)/|kaposts://(?:kapost|broadcast)/|https?://(?:(?:www\.)?kachat\.app|share\.kdigitalfreedom\.app)/(?:u|pay|post|broadcast|hub|gift|ask)/)[^\s<>"']+"#

    private static let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)

    /// Trailing prose punctuation is not part of the link ("... open kachat://profile/<address>.").
    private static let trailingTrim = CharacterSet(charactersIn: ".,;:!?)]}'\"")

    private final class MatchBox: NSObject {
        let value: Match?
        init(_ value: Match?) { self.value = value }
    }

    /// Same caching convention (and reason) as `MessageTextRenderPlan.firstLinkCache`: this runs
    /// from message-row bodies, several times per row per frame while scrolling.
    private static let matchCache: NSCache<NSString, MatchBox> = {
        let cache = NSCache<NSString, MatchBox>()
        cache.countLimit = 2_048
        // costed by the key's length, so long texts can't pile up (audit 2026-12-10 M14)
        cache.totalCostLimit = 1_000_000
        return cache
    }()

    /// Past this a text is a photo, voice note or other payload. Above a post's 25,000 bytes, so long
    /// posts keep their K-link cards (audit 2026-12-10-2 L1).
    static let maxLinkTextBytes = 32_768

    static func match(in text: String) -> Match? {
        // Photos, voice notes and other payloads are JSON (or hundreds of KB): never lowercase, scan or
        // cache them, since bubbles ask on every compare (audit 2026-12-10 M14). `utf8.count` is O(1).
        guard text.utf8.count <= maxLinkTextBytes else { return nil }
        if let firstVisible = text.first(where: { !$0.isWhitespace }), firstVisible == "{" { return nil }
        let key = text as NSString
        if let cached = matchCache.object(forKey: key) { return cached.value }
        let result = uncachedMatch(in: text)
        matchCache.setObject(MatchBox(result), forKey: key, cost: key.length)
        return result
    }

    private static func uncachedMatch(in text: String) -> Match? {
        // Cheap bail-out before paying for the regex: neither form can appear without one of
        // these two literals, and the overwhelming majority of messages contain neither.
        let lowered = text.lowercased()
        guard lowered.contains("kachat://") || lowered.contains("kapay://") || lowered.contains("kaposts://") || linkHosts.contains(where: { lowered.contains($0) }) else { return nil }
        guard let regex else { return nil }
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        var found: Match?
        regex.enumerateMatches(in: text, options: [], range: full) { result, _, stop in
            guard let result else { return }
            var candidate = ns.substring(with: result.range)
            while let last = candidate.unicodeScalars.last, trailingTrim.contains(last) {
                candidate.removeLast()
            }
            guard let url = URL(string: candidate), let link = parse(url) else { return }
            found = Match(
                link: link,
                url: url,
                matchedText: candidate,
                coversWholeMessage: text.trimmingCharacters(in: .whitespacesAndNewlines) == candidate
            )
            stop.pointee = true
        }
        return found
    }
}

/// A request to be paid, carried in a link (`KaChatInternalLink.paymentRequest`): who to pay, the
/// exact amount and what it's for. Made from Profile's send / receive button > Request Payment; pasting one anywhere in
/// KaChat, or tapping one, opens Send Kaspa with it filled in.
///
/// `https://share.kdigitalfreedom.app/pay/<address>?amount=<KAS>&memo=<text>&chat=1` (or `kachat://pay/...`):
/// - the address without `kaspa:` on mainnet (like profile links), with `kaspatest:` on testnet;
/// - `amount` in KAS, at most 8 decimals, "." as the separator; left out, the payer picks the amount (Any Amount,
///   owner 2026-12-14: `amountSompi` 0; K before 5.6 doesn't read such a link as a request);
/// - `memo` optional, at most `memoLimit` characters;
/// - `chat=1` when the address is the requester's chatting address: then the payment goes as a
///   chat payment, with the memo encrypted to them in it. A spending address can't read a memo,
///   so there the memo only tells the payer what it is for.
/// - `by` + `sig`: who made it - the maker's chatting address, which has an identity (a
///   `.kachat` name, a profile) where a spending address has none - and a Schnorr signature by
///   that address's key over everything above (`signingDigest`). A request is shown as "from"
///   someone only when the signature checks out; a link whose signature doesn't is refused
///   outright, since that is a link someone changed. Requests without them (none are made that
///   way) show no maker.
/// Everything in it is attacker-controlled: the address must be valid on the network the app runs
/// on, the amount positive and exact, and the memo is cleaned of control and direction marks.
struct PaymentRequest: Equatable, Identifiable {
    let address: String
    let amountSompi: UInt64
    let memo: String
    let toChattingAddress: Bool
    /// The chatting address that signed the request - verified, or nil.
    let creator: String?
    /// The creator's Schnorr signature over `signingDigest(creator:)`.
    let signature: Data?
    /// Each opening is its own sheet, even for the same request.
    let id = UUID()

    /// No amount asked: whoever pays picks it (owner, 2026-12-14).
    var isAnyAmount: Bool { amountSompi == 0 }

    /// "12.5 KAS", or "Any Amount".
    var amountLabel: String {
        isAnyAmount ? AppLocalization.string("Any Amount") : "\(amountText) \(KaspaUnit.symbol)"
    }

    static let memoLimit = 140
    private static let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    static func == (lhs: PaymentRequest, rhs: PaymentRequest) -> Bool {
        lhs.address == rhs.address && lhs.amountSompi == rhs.amountSompi
            && lhs.memo == rhs.memo && lhs.toChattingAddress == rhs.toChattingAddress
            && lhs.creator == rhs.creator && lhs.signature == rhs.signature
    }

    init(address: String, amountSompi: UInt64, memo: String, toChattingAddress: Bool,
         creator: String? = nil, signature: Data? = nil) {
        self.address = address
        self.amountSompi = amountSompi
        self.memo = Self.cleanMemo(memo)
        self.toChattingAddress = toChattingAddress
        self.creator = creator
        self.signature = signature
    }

    /// What the maker signs: every field of the request and the maker's own address, under a
    /// domain tag so the signature can't be passed off as anything else. SHA-256 of
    /// "kachat-payment-request:v1" and the fields, one per line: address, amount in sompi, memo,
    /// "1"/"0" for chat, creator.
    func signingDigest(creator: String) -> Data {
        let text = ["kachat-payment-request:v1", address.lowercased(), String(amountSompi), memo,
                    toChattingAddress ? "1" : "0", creator.lowercased()].joined(separator: "\n")
        return Data(SHA256.hash(data: Data(text.utf8)))
    }

    /// This request signed by `creator` (the wallet's chatting address) with its key.
    func signed(by creator: String, privateKey: Data) -> PaymentRequest? {
        guard let signature = try? GroupCipher.sign(signingDigest(creator: creator), privateKey: privateKey) else { return nil }
        return PaymentRequest(address: address, amountSompi: amountSompi, memo: memo,
                              toChattingAddress: toChattingAddress, creator: creator.lowercased(), signature: signature)
    }

    /// True when `signature` is `creator`'s over this request.
    static func verify(_ signature: Data, creator: String, request: PaymentRequest) -> Bool {
        guard let key = KaspaAddress.publicKey(from: creator), key.count == 32 else { return false }
        return GroupCipher.verify(signature, message: request.signingDigest(creator: creator), xOnlyPublicKey: key)
    }

    /// From a link's address segment and its query; nil unless every part is valid.
    init?(rawAddress: String, url: URL) {
        let raw = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard raw.count <= 100 else { return nil }
        let full = raw.contains(":") ? raw : "kaspa:" + raw
        // the request names an address on one network: a payment can't cross networks
        guard KaspaAddress.isValidOnActiveNetwork(full) else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name.lowercased() == name }?.value }
        // no amount: Any Amount (0); one given must be exact and positive
        let sompi: UInt64
        if let amountText = value("amount") {
            guard amountText.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
                  let parsed = KaspaUnit.sompi(fromUserText: amountText), parsed > 0 else { return nil }
            sompi = parsed
        } else {
            sompi = 0
        }
        let unsigned = PaymentRequest(address: full, amountSompi: sompi, memo: value("memo") ?? "", toChattingAddress: value("chat") == "1")
        switch (value("by"), value("sig")) {
        case (nil, nil):
            self = unsigned
        case let (by?, sig?):
            let rawBy = by.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let creator = rawBy.contains(":") ? rawBy : "kaspa:" + rawBy
            // a maker is shown only when the signature is theirs; one that isn't is a changed link
            guard rawBy.count <= 100, KaspaAddress.isValidOnActiveNetwork(creator),
                  let signature = Data(hexString: sig), signature.count == 64,
                  Self.verify(signature, creator: creator, request: unsigned) else { return nil }
            self.init(address: full, amountSompi: sompi, memo: unsigned.memo, toChattingAddress: unsigned.toChattingAddress,
                      creator: creator, signature: signature)
        default:
            return nil
        }
    }

    /// The first payment request in `text` - a pasted link, or a message holding one.
    static func found(in text: String) -> PaymentRequest? {
        guard let match = KaChatInternalLink.match(in: text), case .paymentRequest(let request) = match.link else { return nil }
        return request
    }

    /// The amount in KAS, exact: "12.5", "0.00000001".
    var amountText: String {
        let whole = amountSompi / 100_000_000
        let frac = amountSompi % 100_000_000
        guard frac > 0 else { return String(whole) }
        var fracText = String(format: "%08llu", frac)
        while fracText.hasSuffix("0") { fracText.removeLast() }
        return "\(whole).\(fracText)"
    }

    /// The link's address segment and query, shared by both forms.
    var linkTail: String {
        let path = address.hasPrefix("kaspa:") ? String(address.dropFirst("kaspa:".count)) : address
        // Any Amount leaves `amount` out
        var parts: [String] = isAnyAmount ? [] : ["amount=\(amountText)"]
        // Only unreserved characters stay as they are: "&", "=", "+", "#" and spaces in a memo are
        // all escaped, so it reads back exactly as written whatever decodes it.
        if !memo.isEmpty, let encoded = memo.addingPercentEncoding(withAllowedCharacters: Self.unreserved) {
            parts.append("memo=\(encoded)")
        }
        if toChattingAddress { parts.append("chat=1") }
        if let creator, let signature {
            let by = creator.hasPrefix("kaspa:") ? String(creator.dropFirst("kaspa:".count)) : creator
            parts.append("by=\(by)&sig=\(signature.hexString)")
        }
        return parts.isEmpty ? path : "\(path)?\(parts.joined(separator: "&"))"
    }

    /// The link the Copy button gives out.
    var shareURLString: String { KaChatInternalLink.paymentRequest(self).universalLinkString }

    /// True when the address is one of this wallet's: your own request pastes as text (to send it
    /// to someone) instead of opening Send.
    ///
    /// Cheap enough for a view body (the request card asks on every draw): one you signed is yours
    /// at once, and the wallet's addresses are worked out once per account and address count -
    /// listing the spending addresses reads the seed and derives each of them, which on every
    /// redraw made a chat holding a request crawl.
    @MainActor
    var isOwn: Bool {
        let wallet = WalletManager.shared.currentWallet?.publicAddress.lowercased()
        if let creator, creator.lowercased() == wallet { return true }
        return Self.ownAddresses().contains(address.lowercased())
    }

    @MainActor private static var ownAddressCache: (key: String, addresses: Set<String>)?

    @MainActor
    private static func ownAddresses() -> Set<String> {
        let manager = WalletManager.shared
        guard let wallet = manager.currentWallet?.publicAddress.lowercased() else { return [] }
        let key = "\(wallet)|\(manager.maxSpendingAddressIndex)|q\(manager.maxQuantumAddressIndex)"
        if let cached = ownAddressCache, cached.key == key { return cached.addresses }
        var addresses: Set<String> = [wallet]
        addresses.formUnion(manager.allSpendingAddresses().map { $0.lowercased() })
        ownAddressCache = (key, addresses)
        return addresses
    }

    static func cleanMemo(_ memo: String) -> String {
        // Unicode's own line breaks too: a memo made of them pushed what's under it off the screen
        let oneLine = memo.replacingOccurrences(of: "\u{2028}", with: " ").replacingOccurrences(of: "\u{2029}", with: " ")
        let scalars = oneLine.unicodeScalars.filter { scalar in
            let category = scalar.properties.generalCategory
            if category == .control || category == .format { return false }
            switch scalar.value {
            case 0x200B...0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF: return false
            default: return true
            }
        }
        let cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(cleaned.prefix(memoLimit))
    }
}

/// What a KaPost link's card shows once the post is found: who posted it and what it says.
struct KaPostPreview: Equatable {
    /// The poster's address on the network the app runs on, nil if their key didn't read.
    let authorAddress: String?
    let text: String
}

/// Looks the post a KaPost link names up on the KaChat indexer (`get-post?id=`, the lookup KaPost
/// itself uses), for the link's card in a chat. One answer per post per run, shared by every card;
/// a post not found is asked again after five minutes at most.
@MainActor
enum KaPostPreviewLoader {
    private static var cache: [String: KaPostPreview] = [:]
    /// Insertion order of `cache`, oldest first: it's capped (audit 2026-11-29), as the link
    /// preview cache is, so a long session scrolling past many links doesn't grow it for good.
    private static var cacheOrder: [String] = []
    private static let cacheLimit = 1_000
    private static var misses: [String: Date] = [:]
    private static let missesLimit = 500
    private static var inFlight: [String: Task<KaPostPreview?, Never>] = [:]
    /// The indexer wants a requester key, which only marks per-reader fields (your vote). A fixed
    /// placeholder keeps who is reading the link out of the request.
    private nonisolated static let placeholderRequester = "02" + String(repeating: "0", count: 64)
    /// As much as the card can show, and what the link site puts in its preview.
    private nonisolated static let textLimit = 300
    /// The most of a `get-post` answer read (audit 2026-11-24 #22): far past any real post.
    private nonisolated static let maxResponseBytes = 1_000_000
    /// One ephemeral session for every card, the reader set per task (audit 2026-12-10-2 M11).
    private nonisolated static let session = URLSession(configuration: .ephemeral)

    static func cached(_ txId: String) -> KaPostPreview? { cache[txId] }

    static func load(_ txId: String) async -> KaPostPreview? {
        if let hit = cache[txId] { return hit }
        if let missed = misses[txId], Date().timeIntervalSince(missed) < 300 { return nil }
        if let running = inFlight[txId] { return await running.value }
        let base = kaPostIndexerBase()
        let task = Task { () -> KaPostPreview? in
            guard let found = await fetch(txId, base: base) else { return nil }
            return KaPostPreview(authorAddress: found.authorKey.flatMap(authorAddress), text: found.text)
        }
        inFlight[txId] = task
        let result = await task.value
        inFlight[txId] = nil
        if let result { remember(result, for: txId) } else { rememberMiss(txId) }
        return result
    }

    /// The KaPost indexer, resolved as `KaPostsAPIClient` does: a blank setting is the shipped
    /// default on mainnet and none on testnet, never the mainnet indexer there (audit 2026-12-10-2 L13).
    private static func kaPostIndexerBase() -> String {
        let settings = AppSettings.load()
        let raw = settings.kaPostIndexerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.isEmpty { return raw }
        return settings.networkType == .mainnet ? AppSettings.defaultKaPostIndexerURL : ""
    }

    private static func remember(_ preview: KaPostPreview, for txId: String) {
        misses[txId] = nil
        if cache[txId] == nil { cacheOrder.append(txId) }
        cache[txId] = preview
        if cacheOrder.count > cacheLimit {
            let dropped = cacheOrder.prefix(cacheOrder.count - cacheLimit)
            dropped.forEach { cache[$0] = nil }
            cacheOrder.removeFirst(dropped.count)
        }
    }

    /// A miss is only worth keeping for its five minutes; past the cap, expired ones go first,
    /// then the oldest.
    private static func rememberMiss(_ txId: String) {
        let now = Date()
        misses[txId] = now
        guard misses.count > missesLimit else { return }
        misses = misses.filter { now.timeIntervalSince($0.value) < 300 }
        if misses.count > missesLimit {
            let oldest = misses.sorted { $0.value < $1.value }.prefix(misses.count - missesLimit)
            oldest.forEach { misses[$0.key] = nil }
        }
    }

    private struct Response: Decodable {
        struct Post: Decodable {
            let userPublicKey: String?
            let postContent: String
        }
        let post: Post
    }

    private nonisolated static func fetch(_ txId: String, base: String) async -> (authorKey: String?, text: String)? {
        guard !base.isEmpty, var components = URLComponents(string: base) else { return nil }
        let path = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = path + "/get-post"
        components.queryItems = [
            URLQueryItem(name: "id", value: txId),
            URLQueryItem(name: "requesterPubkey", value: placeholderRequester),
        ]
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        // Read no further than `maxResponseBytes`, like the other indexer reads: one post is a
        // transaction's payload, so a bigger answer is broken or hostile (audit 2026-11-24 #22).
        let reader = CappedResponseReader(limit: maxResponseBytes, onOverflow: .fail)
        guard let (data, response) = try? await reader.read(request, using: session),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let post = try? JSONDecoder().decode(Response.self, from: data).post,
              let bytes = Data(base64Encoded: post.postContent),
              let raw = String(data: bytes, encoding: .utf8) else { return nil }
        let text = cleanText(raw)
        guard !text.isEmpty else { return nil }
        return (post.userPublicKey, text)
    }

    /// Someone else's text, shown in a small card: one paragraph (line breaks become spaces), no
    /// control or direction marks (KaPost's invisible marker among them), at most `textLimit`.
    private nonisolated static func cleanText(_ raw: String) -> String {
        let flattened = raw.components(separatedBy: .newlines).joined(separator: " ")
        let scalars = flattened.unicodeScalars.filter { scalar in
            let category = scalar.properties.generalCategory
            if category == .control || category == .format { return false }
            switch scalar.value {
            case 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2069, 0xFEFF: return false
            default: return true
            }
        }
        let cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.count > textLimit ? String(cleaned.prefix(textLimit)) + "…" : cleaned
    }

    /// A poster's compressed public key (66 hex) as their address: posts are signed with the key
    /// a chatting address is made of.
    private static func authorAddress(_ hex: String) -> String? {
        guard hex.count == 66, let key = Data(hexString: hex), key.count == 33 else { return nil }
        // The active network's prefix, not always mainnet's (audit 2026-12-10-2 L13).
        let hrp = AppSettings.activeNetwork == .testnet ? "kaspatest" : "kaspa"
        let address = KaspaAddress(hrp: hrp, type: .pubKey, payload: Data(Array(key.dropFirst()))).address
        return address.isEmpty ? nil : address
    }
}

/// The payment request waiting to be shown: `MainTabView` presents Send Kaspa for it.
@MainActor
final class PaymentRequestRouter: ObservableObject {
    static let shared = PaymentRequestRouter()
    @Published var pending: PaymentRequest?
    private init() {}
}

/// Which web links in a KaPost may draw a preview card (owner's call, 2026-11-18): only popular, mainstream sites on this
/// list, whoever posted it (a username isn't needed since 2026-12-25), so a preview never fetches from an unknown server or shows adult content. Anything
/// else stays a plain link. A host matches itself and its subdomains (www., m., mobile.).
/// The same list holds for every hop: a redirect is followed only to an allowed https page
/// (`allowsRedirect`), and a preview's image loads only from the site or a known image server of
/// it (`allowsImage`).
enum KaPostLinkPreviewPolicy {
    static let allowedDomains: Set<String> = [
        // social and video
        "x.com", "twitter.com", "youtube.com", "youtu.be", "instagram.com", "facebook.com",
        "linkedin.com", "tiktok.com", "threads.net",
        // code, reference and writing
        "github.com", "wikipedia.org", "medium.com", "substack.com", "apple.com",
        // news
        "bbc.com", "bbc.co.uk", "reuters.com", "bloomberg.com", "cnbc.com", "cnn.com",
        "nytimes.com", "theguardian.com", "forbes.com", "apnews.com",
        // crypto news and data
        "coindesk.com", "cointelegraph.com", "decrypt.co", "theblock.co",
        "coingecko.com", "coinmarketcap.com",
        // Kaspa and KaChat
        "kaspa.org", "kas.fyi", "kaspa.stream", "kachat.app", "kdigitalfreedom.app",
    ]

    // Every endpoint a preview fetches is on `allowedDomains` itself, so there is no list of
    // extra endpoints: YouTube's oEmbed (`https://www.youtube.com/oembed`,
    // `LinkPreviewService.fetchYouTubeOEmbed`) is youtube.com; Instagram and Facebook are scraped
    // at the link itself, only with Meta's crawler User-Agent; X's (`https://publish.x.com/oembed`,
    // `https://jf.x.com/images/post/`, `fetchXPreview`) are x.com. A new
    // special endpoint may only be the platform's own domain, listed here explicitly.

    /// The image servers of the allowed sites, for a preview's `og:image` (and the YouTube
    /// thumbnail). Each matches itself and its subdomains. Subdomains of an allowed site need no
    /// entry (miro.medium.com, media.cnn.com, imageio.forbes.com, dims.apnews.com,
    /// images.cointelegraph.com, img.decrypt.co, coin-images.coingecko.com, s2.coinmarketcap.com).
    /// Left out on purpose: shared hosting that serves anyone's files (S3 buckets, sanity.io,
    /// arcpublishing.com, raw.githubusercontent.com, googleusercontent.com beyond YouTube's).
    static let imageCDNDomains: Set<String> = [
        // X, YouTube, Meta (Instagram, Facebook, Threads), LinkedIn, TikTok
        "twimg.com", "ytimg.com", "ggpht.com", "yt3.googleusercontent.com",
        "cdninstagram.com", "fbcdn.net", "licdn.com", "tiktokcdn.com", "tiktokcdn-us.com",
        // GitHub, Substack, Wikipedia, Apple
        "githubassets.com", "avatars.githubusercontent.com", "repository-images.githubusercontent.com",
        "substackcdn.com", "wikimedia.org", "mzstatic.com",
        // BBC, New York Times, Guardian, CNBC, Bloomberg, The Block
        "bbci.co.uk", "nyt.com", "guim.co.uk", "cnbcfm.com", "bwbx.io", "tbstat.com",
    ]

    /// Words that keep a link on an allowed site from previewing anyway (a path or query on a
    /// mainstream host can still point at adult content). Matched anywhere in the decoded,
    /// lowercased URL: none of them sits inside an ordinary word.
    private static let blockedSubstrings = ["porn", "xxx", "nsfw", "nude", "hentai", "onlyfans"]
    /// Matched only as a whole word (between non-letters), so Sussex, Essex and unisex pass.
    private static let blockedTokens: Set<String> = ["sex", "sexy"]

    struct Match {
        let url: URL
        /// The exact substring matched, which the post leaves out of its text: the card shows it.
        let matchedText: String
    }

    private final class MatchBox: NSObject {
        let value: Match?
        init(_ value: Match?) { self.value = value }
    }

    /// Same caching as `KaChatSiteLink.match`: this runs from post cell bodies.
    private static let matchCache: NSCache<NSString, MatchBox> = {
        let cache = NSCache<NSString, MatchBox>()
        cache.countLimit = 2_048
        return cache
    }()

    /// The first http(s) link in `text` that is written as a link (`isExplicitLink`), with the
    /// text it was written as. A bare domain in prose ("I left facebook.com") is skipped, so it
    /// stays a word in the text and draws no card.
    static func firstLink(in text: String) -> Match? {
        let key = text as NSString
        if let cached = matchCache.object(forKey: key) { return cached.value }
        var found: Match?
        if let detector = SharedDetectors.link {
            let ns = text as NSString
            detector.enumerateMatches(in: text, options: [], range: NSRange(location: 0, length: ns.length)) { match, _, stop in
                guard let match, let url = match.url, let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https" else { return }
                let matchedText = ns.substring(with: match.range)
                guard isExplicitLink(matchedText) else { return }
                found = Match(url: url, matchedText: matchedText)
                stop.pointee = true
            }
        }
        matchCache.setObject(MatchBox(found), forKey: key)
        return found
    }

    /// True when a link detector's match was written as a link: it starts with http://, https://
    /// or www. (any case). `NSDataDetector` also turns bare domains ("x.com") into URLs; those
    /// never preview.
    static func isExplicitLink(_ matchedText: String) -> Bool {
        let lowered = matchedText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lowered.hasPrefix("http://") || lowered.hasPrefix("https://") || lowered.hasPrefix("www.")
    }

    static func allows(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.user == nil, url.password == nil, url.port == nil,
              let host = url.host?.lowercased(), !host.isEmpty else { return false }
        guard matches(host, in: allowedDomains) else { return false }
        return !hasBlockedWords(url)
    }

    /// A page a preview may fetch: an allowed site or KaChat's own.
    static func allowsPage(_ url: URL) -> Bool {
        allows(url) || KaChatSiteLink.isSiteLink(url)
    }

    /// A redirect a page fetch may follow: https, to a page `allowsPage` takes.
    static func allowsRedirect(to url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && allowsPage(url)
    }

    /// An image a preview of `page` may load: https only (no http:, file: or data:), no
    /// credentials or port, no adult words, from an allowed site, KaChat's own or one of their
    /// image servers (`imageCDNDomains`), for a page that is itself allowed. Anything else draws
    /// the card without its image. Redirects of an image fetch are held to the same rule.
    static func allowsImage(_ url: URL, forPage page: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, url.port == nil,
              let host = url.host?.lowercased(), !host.isEmpty,
              allowsPage(page), !hasBlockedWords(url) else { return false }
        return matches(host, in: allowedDomains) || matches(host, in: imageCDNDomains)
    }

    private static func matches(_ host: String, in domains: Set<String>) -> Bool {
        domains.contains(where: { host == $0 || host.hasSuffix("." + $0) })
    }

    /// Links a KaPost card is drawing. `LinkPreviewService` holds these to this policy on every
    /// hop: the page must pass `allowsPage`, a redirect `allowsRedirect`, and the card's image
    /// `allowsImage` (audit 2026-11-21 #25). Links in 1:1 chats and groups keep their own rules.
    private static let marked = MarkedLinkSet()

    /// Called where a KaPost decides to draw a link as a card, before the card fetches it.
    static func markForPreview(_ url: URL) { marked.insert(url.absoluteString) }

    static func isMarkedForPreview(_ url: URL) -> Bool { marked.contains(url.absoluteString) }

    /// The URL decoded (twice-encoded too, "%2570orn"), lowercased, then checked: the
    /// unambiguous words anywhere, the rest only as whole words.
    private static func hasBlockedWords(_ url: URL) -> Bool {
        var text = url.absoluteString
        for _ in 0..<3 {
            guard let decoded = text.removingPercentEncoding, decoded != text else { break }
            text = decoded
        }
        text = text.lowercased()
        if blockedSubstrings.contains(where: text.contains) { return true }
        let tokens = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return tokens.contains(where: { blockedTokens.contains(String($0)) })
    }
}

/// A link to KaChat's own site (`home.kachat.app`, any page). Unlike a stranger's link it previews
/// by itself: fetching it tells nobody but us who is reading, so a post draws it as a card, and a
/// public chat room previews it for a sender with a `.kachat` name (see `LinkPreviewCardView`).
enum KaChatSiteLink {
    static let host = "home.kachat.app"

    /// Exactly this host over the web. `home.kachat.app.evil.com` and `home.kachat.app@evil.com`
    /// are other hosts, and so is any port.
    static func isSiteLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return url.host?.lowercased() == host && url.user == nil && url.port == nil
    }

    struct Match: Equatable {
        let url: URL
        /// The exact substring matched, which a post leaves out of its text.
        let matchedText: String
    }

    /// With or without a scheme, as "home.kachat.app/news/" is how people write it. The lookbehind
    /// and lookahead keep it from matching inside a longer host, an email or another site's path.
    private static let regex = try? NSRegularExpression(
        pattern: #"(?<![\w.@/-])(?:https?://)?home\.kachat\.app(?![\w@:-]|\.\w)(?:[/?#][^\s<>"']*)?"#,
        options: .caseInsensitive
    )
    /// Trailing prose punctuation is not part of the link ("... home.kachat.app/news/.").
    private static let trailingTrim = CharacterSet(charactersIn: ".,;:!?)]}'\"*")

    private final class MatchBox: NSObject {
        let value: Match?
        init(_ value: Match?) { self.value = value }
    }

    /// Same caching convention (and reason) as `KaChatInternalLink.match`: this runs from post
    /// cell bodies, several times per cell per frame while scrolling.
    private static let matchCache: NSCache<NSString, MatchBox> = {
        let cache = NSCache<NSString, MatchBox>()
        cache.countLimit = 2_048
        return cache
    }()

    /// The first link to the site in a post's text.
    static func match(in text: String) -> Match? {
        let key = text as NSString
        if let cached = matchCache.object(forKey: key) { return cached.value }
        let result = uncachedMatch(in: text)
        matchCache.setObject(MatchBox(result), forKey: key)
        return result
    }

    private static func uncachedMatch(in text: String) -> Match? {
        guard text.lowercased().contains(host), let regex else { return nil }
        let ns = text as NSString
        var found: Match?
        regex.enumerateMatches(in: text, options: [], range: NSRange(location: 0, length: ns.length)) { result, _, stop in
            guard let result else { return }
            var candidate = ns.substring(with: result.range)
            while let last = candidate.unicodeScalars.last, trailingTrim.contains(last) {
                candidate.removeLast()
            }
            let hasScheme = candidate.lowercased().hasPrefix("http")
            guard let url = URL(string: hasScheme ? candidate : "https://" + candidate), isSiteLink(url) else { return }
            found = Match(url: url, matchedText: candidate)
            stop.pointee = true
        }
        return found
    }
}

/// Open Graph metadata scraped from a message link, for rendering a rich preview card.
struct LinkPreviewData: Equatable {
    let url: URL
    let title: String?
    let description: String?
    let imageURLString: String?
    let siteName: String?
    /// Width over height of a picture that has to be seen whole (X's picture of a post), never cropped to the card.
    var imageAspect: CGFloat? = nil
    /// Set only for Nextcloud public-share media links (see
    /// KaChat-Desktop/docs/NEXTCLOUD_MEDIA_PREVIEW.md): tells the card this link is directly
    /// viewable media and which kind, so tapping opens the in-app viewer instead of Safari.
    var nextcloudMedia: NextcloudMediaKind? = nil
    /// The share's raw-file `/download` URL (streams via range requests) — the viewer's source.
    var mediaDownloadURLString: String? = nil
    /// Content-Length from the type-detection HEAD — shown on attachment cards.
    var mediaByteSize: Int64? = nil
    /// The Nextcloud server answered that this public share no longer exists (404/410), so the
    /// sender revoked it or it expired. The card renders a neutral "no longer shared" tile and,
    /// crucially, stops showing the share URL - a link nobody can open is just the sender's
    /// server address sitting in the transcript. Only ever set on a definite answer FROM the
    /// server; a network failure leaves this false and the card simply renders nothing.
    var nextcloudShareRevoked: Bool = false
}

enum NextcloudMediaKind: String, Equatable {
    case image
    case video
    case audio
    case pdf
    /// Anything else (Office docs, archives, …) — rendered as an attachment card that opens
    /// in Nextcloud's own web viewer; no native inline rendering exists for these.
    case file
}

/// Fetches Open Graph preview metadata for links sent in chat messages. Auto-fetch on render is
/// gated by sender trust (see `LinkPreviewCardView.autoFetch`): accepted 1:1 contacts and group
/// chats fetch automatically; non-accepted senders fetch only when the user
/// taps the placeholder card. Each recipient's own device does this fetch when the message
/// renders, rather than the sender embedding preview data in the encrypted message payload, so
/// link previews never bloat the on-chain/indexer payload. Mirrors `KNSService`'s async-fetch
/// shape (`KNSService.swift` `fetchPrimaryNameResult`) and `MessageTextRenderPlan`'s `NSCache`
/// sizing convention (`countLimit = 2_048`).
actor LinkPreviewService {
    /// What a log line may say about a link: its host, never the path or query. Logs are
    /// public (`AppLog`) and ship in the diagnostics export, and a Nextcloud share link's path
    /// IS its access token - logging it handed the user's private photos and voice notes to
    /// anyone who read the export.
    nonisolated static func logLabel(_ url: URL) -> String {
        url.host ?? "(no host)"
    }

    static let shared = LinkPreviewService()

    /// `nil` value = "fetched, but no preview data found" (still worth caching so a bad/plain link
    /// isn't refetched on every scroll). Bounded FIFO eviction, not LRU - simplicity over
    /// optimality for a cosmetic, cheap-to-refetch-on-relaunch cache. Entries also expire after
    /// `cacheTTL`: a link whose page changed (or whose preview image URL was a short-lived
    /// signed one) would otherwise stay stale for the whole process lifetime.
    private var cache: [String: LinkPreviewData?] = [:]
    private var cacheStoredAt: [String: Date] = [:]
    private var cacheOrder: [String] = []
    private let cacheLimit = 2_048
    static let cacheTTL: TimeInterval = 24 * 60 * 60

    /// In-flight fetches keyed by URL, so concurrent callers for the same not-yet-cached link
    /// (e.g. the message row and a re-render both mounting a `LinkPreviewCardView` for the same
    /// URL at once) await the *same* network request instead of each firing their own - avoids
    /// hammering a link's host with duplicate requests, which is a plausible way to trip a site's
    /// rate limiting.
    private var inFlight: [String: Task<LinkPreviewData?, Never>] = [:]

    /// Same two mechanisms for image bytes as `preview(for:)` has for metadata. Without them
    /// every card remount re-downloaded its image and N rows sharing one image fired N
    /// requests. `NSCache` (cost = byte count) so the bytes are bounded and shed under memory
    /// pressure; a `Data` body is only kept below the cost limit, an oversized one is served
    /// once and not retained.
    private let imageCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 256
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()
    private var imageInFlight: [String: Task<Data?, Never>] = [:]

    private let fetchTimeout: TimeInterval = 8
    private let maxBodyBytes = 1_000_000
    private let maxImageBytes = 5_000_000

    /// Fetches a preview image's bytes using the same browser User-Agent as the scrape, plus a
    /// `Referer` (the page the image belongs to). Image CDNs like cdninstagram/fbcdn reject bare
    /// requests (no browser UA / no Referer) with a 403, which is why `AsyncImage` - which sends
    /// neither - silently failed for Instagram. Returns nil on any failure (card shows no image).
    /// `maxBytes` overrides the default 5 MB cap — the Nextcloud full-quality photo viewer
    /// passes a much higher limit since it deliberately fetches the original file.
    func imageData(_ url: URL, referer: URL, maxBytes: Int? = nil) async -> Data? {
        // A KaPost card's image: only from the site or its image servers, and every redirect
        // held to the same rule (`KaPostLinkPreviewPolicy.allowsImage`).
        let kaPostPage = KaPostLinkPreviewPolicy.isMarkedForPreview(referer)
        if kaPostPage, !KaPostLinkPreviewPolicy.allowsImage(url, forPage: referer) {
            AppLog.log("[LinkPreview] KaPost image refused for %@", Self.logLabel(url))
            return nil
        }
        let redirectPolicy: (@Sendable (URL) -> Bool)?
        if kaPostPage {
            redirectPolicy = { @Sendable (next: URL) -> Bool in KaPostLinkPreviewPolicy.allowsImage(next, forPage: referer) }
        } else {
            redirectPolicy = nil
        }
        // Keyed by URL and cap: the full-quality Nextcloud fetch must not be answered from a
        // capped request's bytes (or vice versa).
        let key = "\(url.absoluteString)|\(maxBytes ?? maxImageBytes)" + (kaPostPage ? "|kapost" : "")
        if let cached = imageCache.object(forKey: key as NSString) {
            return cached as Data
        }
        if let existing = imageInFlight[key] {
            return await existing.value
        }
        if let failed = imageFailedAt[key] {
            if Date().timeIntervalSince(failed) < 180 { return nil }
            imageFailedAt[key] = nil
        }

        // A picture on another host than its page's: a public one only (audit 2026-12-03 L8).
        guard let imageHost = url.host?.lowercased(),
              imageHost == referer.host?.lowercased() || Self.isPublicHost(imageHost) else { return nil }

        let task = Task<Data?, Never> { [weak self] in
            guard let self else { return nil }
            // Wherever the picture is, it's on a public address.
            if !(await Self.resolvesToPublicAddresses(imageHost)) { return nil }
            // First: browser UA (session default) + Referer. Fallback: Meta's crawler UA with no Referer -
            // some cdninstagram/fbcdn image URLs 403 the browser-UA/Referer combo but serve that crawler.
            // The page's address goes only to the page's own site: an image on another server
            // never learns which link was opened.
            let sameSiteReferer = Self.isSameSite(url, referer) ? referer : nil
            if let data = await self.fetchImageBytes(url, userAgentOverride: nil, referer: sameSiteReferer, maxBytes: maxBytes, redirectPolicy: redirectPolicy) { return data }
            guard Self.isMetaImageHost(url) else { return nil }
            return await self.fetchImageBytes(url, userAgentOverride: Self.facebookExternalHitUserAgent, referer: nil, maxBytes: maxBytes, redirectPolicy: redirectPolicy)
        }
        imageInFlight[key] = task
        let data = await task.value
        imageInFlight.removeValue(forKey: key)

        // only one a server refused: a phone with no signal asks again at once
        if data == nil, refusedImages.remove(url) != nil {
            if imageFailedAt.count > 500 { imageFailedAt.removeAll() }
            imageFailedAt[key] = Date()
        }
        if let data, data.count <= imageCache.totalCostLimit {
            imageCache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
        }
        return data
    }

    private func fetchImageBytes(_ url: URL, userAgentOverride: String?, referer: URL?, maxBytes: Int? = nil, redirectPolicy: (@Sendable (URL) -> Bool)? = nil) async -> Data? {
        var request = URLRequest(url: url)
        if let userAgentOverride { request.setValue(userAgentOverride, forHTTPHeaderField: "User-Agent") }
        if let referer { request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer") }
        request.setValue("image/avif,image/webp,image/png,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await fetchCapped(request, limit: maxBytes ?? maxImageBytes, onOverflow: .fail, redirectPolicy: redirectPolicy)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                refusedImages.insert(url)
                return nil
            }
            refusedImages.remove(url)
            return data
        } catch {
            // too large, or redirected where it may not go
            if !(error is URLError) { refusedImages.insert(url) }
            return nil
        }
    }

    /// The URL AVFoundation may be given for a shared video, after a tap (audit 2026-12-20 M7): one ranged read through the capped
    /// reader, whose redirects stay on public names, then the final URL's host must resolve to public addresses. AVFoundation follows
    /// redirects itself, so it gets the URL the redirects ended at. nil when any of that fails.
    func mediaURLSafeForPlayer(_ url: URL) async -> URL? {
        guard let host = url.host?.lowercased(), await Self.resolvesToPublicAddresses(host) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        guard let (_, response) = try? await fetchCapped(request, limit: 4_096, onOverflow: .truncate),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let final = http.url, let finalHost = final.host?.lowercased(),
              await Self.resolvesToPublicAddresses(finalHost) else { return nil }
        return final
    }

    private static let mostAtOnce = 6
    private var reading = 0
    private var turns: [CheckedContinuation<Void, Never>] = []

    private func takeTurn() async {
        if reading < Self.mostAtOnce { reading += 1; return }
        await withCheckedContinuation { turns.append($0) }
    }

    /// The next one waiting takes this one's place.
    private func giveTurn() {
        if turns.isEmpty { reading -= 1 } else { turns.removeFirst().resume() }
    }

    /// Pictures that didn't come, with when: not asked for again for a few minutes, every time their card is scrolled past
    /// (audit 2026-12-26).
    private var imageFailedAt: [String: Date] = [:]
    /// Set by `fetchImageBytes` when a server answered without the picture, read once by `imageData`.
    private var refusedImages: Set<URL> = []

    /// A body read no further than `limit` bytes, on the shared session with the reader as the
    /// task's delegate (audit 2026-12-10-2 M11). See `CappedResponseReader`.
    private func fetchCapped(_ request: URLRequest, limit: Int, onOverflow: CappedResponseReader.Overflow, redirectPolicy: (@Sendable (URL) -> Bool)? = nil) async throws -> (Data, URLResponse) {
        let reader = CappedResponseReader(limit: limit, onOverflow: onOverflow, redirectPolicy: redirectPolicy)
        // a room or feed full of links asked for all of them at once (audit 2026-12-26)
        await takeTurn()
        defer { giveTurn() }
        return try await reader.read(request, using: session)
    }

    /// A real desktop-browser User-Agent. A self-identifying bot UA (the old value) makes sites like
    /// Instagram serve a login/consent wall with no post-specific `og:image`; a browser UA gets the
    /// real page with usable Open Graph tags. Shared with the preview image loader so image CDNs
    /// (e.g. cdninstagram/fbcdn) that reject non-browser requests don't 403.
    static let browserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"

    /// Meta's own link-scraper User-Agent. Instagram/Facebook serve full Open Graph tags - including
    /// `og:image` - to this crawler, whereas a plain browser UA increasingly gets a login wall whose
    /// HTML has the page title/description but no post-specific image (why the preview showed text but
    /// no picture). Used for the scrape on Meta hosts, and as the image-load fallback everywhere.
    static let facebookExternalHitUserAgent = "facebookexternalhit/1.1 (+http://www.facebook.com/externalhit_uatext.php)"

    /// Meta's image servers, the only ones the crawler-UA image retry goes to.
    nonisolated static func isMetaImageHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return ["fbcdn.net", "cdninstagram.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// One site: the same host, or one a subdomain of the other (www.x.com and x.com,
    /// cdn.x.com and x.com).
    nonisolated static func isSameSite(_ a: URL, _ b: URL) -> Bool {
        guard let ha = a.host?.lowercased(), let hb = b.host?.lowercased(), !ha.isEmpty, !hb.isEmpty else { return false }
        return ha == hb || ha.hasSuffix("." + hb) || hb.hasSuffix("." + ha)
    }

    /// Where a preview fetch may be redirected: back to the same host (an http-only server
    /// moving a path), or to an https URL on a public name. Never to plain http elsewhere, an
    /// IP address or a local name, so a link can't bounce the reader's phone onto another
    /// server in the clear or into their own network.
    nonisolated static func isAllowedRedirect(from old: URL?, to new: URL) -> Bool {
        guard let host = new.host?.lowercased(), !host.isEmpty else { return false }
        if let oldHost = old?.host?.lowercased(), oldHost == host,
           let scheme = new.scheme?.lowercased(), scheme == "https" || scheme == "http" {
            return true
        }
        guard new.scheme?.lowercased() == "https" else { return false }
        return isPublicHost(host)
    }

    /// Not a machine on the person's own network: a link, or the picture a page names, can come from anyone.
    private nonisolated static func isPublicHost(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") || !host.contains(".") {
            return false
        }
        // IP literals: IPv6 carries colons, IPv4 is digits and dots only
        if host.contains(":") || host.allSatisfy({ $0.isNumber || $0 == "." }) { return false }
        return true
    }

    /// Whether `host` is a public name AND every address it resolves to is public: a name
    /// anyone can register can point at 192.168.1.1, a Tailscale 100.64/10 machine or the phone
    /// itself, and `isPublicHost` only reads the name (K Android's audit). Resolved off the
    /// calling thread. Not proof against a name that changes its answer between this look and
    /// the fetch's own, but it keeps an ordinary link from reaching the person's own network.
    nonisolated static func resolvesToPublicAddresses(_ host: String) async -> Bool {
        guard isPublicHost(host) else { return false }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: allResolvedAddressesArePublic(host))
            }
        }
    }

    /// Blocking: `getaddrinfo`, then every answer checked. No answer counts as not public.
    nonisolated static func allResolvedAddressesArePublic(_ host: String) -> Bool {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return false }
        defer { freeaddrinfo(first) }
        var sawAny = false
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            if let sockaddrPointer = info.pointee.ai_addr {
                switch Int32(sockaddrPointer.pointee.sa_family) {
                case AF_INET:
                    let raw = sockaddrPointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                    let value = UInt32(bigEndian: raw)
                    let bytes = [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
                    guard isPublicIPv4(bytes) else { return false }
                    sawAny = true
                case AF_INET6:
                    var address = sockaddrPointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                    let bytes = withUnsafeBytes(of: &address) { Array($0) }
                    guard bytes.count == 16, isPublicIPv6(bytes) else { return false }
                    sawAny = true
                default:
                    break
                }
            }
            cursor = info.pointee.ai_next
        }
        return sawAny
    }

    /// Not this-network (0/8), private (10/8, 172.16/12, 192.168/16), carrier-grade NAT and
    /// Tailscale (100.64/10), loopback (127/8), link-local (169.254/16), multicast or reserved
    /// (224/4, 240/4), benchmarking (198.18/15) or the IETF block (192.0.0/24).
    nonisolated static func isPublicIPv4(_ b: [UInt8]) -> Bool {
        guard b.count == 4 else { return false }
        switch b[0] {
        case 0, 10, 127: return false
        case 100 where (b[1] & 0xC0) == 64: return false
        case 169 where b[1] == 254: return false
        case 172 where (b[1] & 0xF0) == 16: return false
        case 192 where b[1] == 168: return false
        case 192 where b[1] == 0 && b[2] == 0: return false
        case 198 where (b[1] & 0xFE) == 18: return false
        case 224...255: return false
        default: return true
        }
    }

    /// Not unspecified or loopback (and the deprecated IPv4-compatible ::/96), link-local
    /// (fe80::/10), unique local (fc00::/7) or multicast (ff00::/8). An IPv4-mapped address
    /// (::ffff:0:0/96) or a NAT64 one (64:ff9b::/96, what an IPv6-only network makes of a
    /// v4 site) is judged by the IPv4 address inside it.
    nonisolated static func isPublicIPv6(_ b: [UInt8]) -> Bool {
        guard b.count == 16 else { return false }
        if b[0..<12].allSatisfy({ $0 == 0 }) { return false }
        if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xFF && b[11] == 0xFF { return isPublicIPv4(Array(b[12..<16])) }
        if b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xFF && b[3] == 0x9B && b[4..<12].allSatisfy({ $0 == 0 }) {
            return isPublicIPv4(Array(b[12..<16]))
        }
        if b[0] == 0xFE && (b[1] & 0xC0) == 0x80 { return false }
        if (b[0] & 0xFE) == 0xFC { return false }
        if b[0] == 0xFF { return false }
        return true
    }

    private static let metaScrapeHosts: Set<String> = [
        "instagram.com", "www.instagram.com", "m.instagram.com",
        "facebook.com", "www.facebook.com", "m.facebook.com", "fb.watch"
    ]

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = fetchTimeout
        config.timeoutIntervalForResource = fetchTimeout
        config.httpAdditionalHeaders = [
            "User-Agent": Self.browserUserAgent,
            "Accept-Language": "en-US,en;q=0.9"
        ]
        return URLSession(configuration: config)
    }()

    private init() {}

    /// Non-actor-isolated mirror of `cache`, synchronously readable. Lets a view for an
    /// already-known URL initialize its `@State` with the final result on its very first render -
    /// zero async gap, so no late height change after the fact (the root cause of link previews
    /// disrupting scroll position when a row's height pops in after the fact).
    nonisolated func cachedResultIfKnown(for url: URL) -> LinkPreviewData?? {
        Self.syncCache.value(for: Self.cacheKey(for: url))
    }

    private static let syncCache = SyncCacheMirror()

    /// Pre-seeds the cache with preview data the caller already knows to be true — the media
    /// send paths use this right after uploading, so the sender's own bubble renders instantly
    /// with zero network instead of waiting on the type probe.
    func seed(_ data: LinkPreviewData) {
        store(data, forKey: data.url.absoluteString)
    }

    /// A KaPost link (`KaPostLinkPreviewPolicy.isMarkedForPreview`) is cached apart from the same
    /// link in a chat, since it's fetched under stricter rules.
    nonisolated static func cacheKey(for url: URL) -> String {
        KaPostLinkPreviewPolicy.isMarkedForPreview(url) ? "kapost|" + url.absoluteString : url.absoluteString
    }

    func preview(for url: URL) async -> LinkPreviewData? {
        let key = Self.cacheKey(for: url)
        if let cached = cache[key] {
            if let storedAt = cacheStoredAt[key], Date().timeIntervalSince(storedAt) >= Self.cacheTTL {
                // Expired: drop it entirely and fall through to a fresh fetch, which re-stores
                // it at the back of the FIFO like any new entry.
                evict(key)
            } else {
                AppLog.log("[LinkPreview] cache hit for %@ -> %@", Self.logLabel(url), cached == nil ? "no data" : "has data")
                return cached
            }
        }
        // Failed share probes wait out the cooldown before re-hitting the server.
        if let failedAt = nextcloudFailureAt[key], Date().timeIntervalSince(failedAt) < nextcloudRetryCooldown {
            return nil
        }
        // A passing failure is held off for a minute, never a day (audit 2026-12-10-5 L6).
        if let failedAt = transientFailureAt[key], Date().timeIntervalSince(failedAt) < transientRetryCooldown {
            return nil
        }

        if let existing = inFlight[key] {
            AppLog.log("[LinkPreview] joining in-flight fetch for %@", Self.logLabel(url))
            return await existing.value
        }

        AppLog.log("[LinkPreview] fetching %@", Self.logLabel(url))
        let task = Task<LinkPreviewData?, Never> { [weak self] in
            await self?.fetchPreview(for: url)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight.removeValue(forKey: key)
        AppLog.log("[LinkPreview] result for %@ -> %@", Self.logLabel(url), result == nil ? "no preview" : "preview")
        // offline, a timeout, a 429 or 5xx: tried again in a minute, not cached as "no preview" for a day
        // (audit 2026-12-10-5 L6)
        if lastFetchTransient.remove(key) != nil, result == nil {
            noteTransientFailure(key)
            return nil
        }
        transientFailureAt.removeValue(forKey: key)
        store(result, forKey: key)
        // an X post without its picture: asked again in ten minutes, not tomorrow (audit 2026-12-26)
        if let result, result.imageURLString == nil, result.siteName == "x.com", url.path.contains("/status") {
            let then = Date().addingTimeInterval(600 - Self.cacheTTL)
            cacheStoredAt[key] = then
            Self.syncCache.set(result, for: key, at: then)
        }
        return result
    }

    /// Links whose last fetch failed for a reason that passes (no connection, a timeout, a DNS
    /// failure, a 408, 429 or 5xx answer), with when: held off `transientRetryCooldown`, never
    /// cached as "no preview" (audit 2026-12-10-5 L6).
    private var transientFailureAt: [String: Date] = [:]
    /// Set by `fetchPreview` for a fetch that failed that way, read once by `preview(for:)`.
    private var lastFetchTransient: Set<String> = []
    private let transientRetryCooldown: TimeInterval = 60

    private func noteTransientFailure(_ key: String) {
        let now = Date()
        transientFailureAt[key] = now
        if transientFailureAt.count > nextcloudFailureLimit {
            transientFailureAt = transientFailureAt.filter { now.timeIntervalSince($0.value) < transientRetryCooldown }
            if transientFailureAt.count > nextcloudFailureLimit {
                let oldest = transientFailureAt.sorted { $0.value < $1.value }
                    .prefix(transientFailureAt.count - nextcloudFailureLimit)
                oldest.forEach { transientFailureAt[$0.key] = nil }
            }
        }
    }

    /// Share URLs whose probe recently failed, with the failure time — retried after a
    /// cooldown rather than on every render. Unbounded caching of the failure would pin the
    /// message to a bare link forever; retrying every render hammers the server anonymously,
    /// which can trip Nextcloud's brute-force throttle and take ALL previews down with it.
    private var nextcloudFailureAt: [String: Date] = [:]
    private let nextcloudRetryCooldown: TimeInterval = 60
    private let nextcloudFailureLimit = 500

    private func store(_ value: LinkPreviewData?, forKey key: String) {
        if let url = URL(string: key), Self.nextcloudShareEndpoints(for: url) != nil {
            if value == nil {
                let now = Date()
                nextcloudFailureAt[key] = now
                // Capped (audit 2026-11-29): a failure only matters for its cooldown, so past
                // the cap the expired ones go, then the oldest.
                if nextcloudFailureAt.count > nextcloudFailureLimit {
                    nextcloudFailureAt = nextcloudFailureAt.filter { now.timeIntervalSince($0.value) < nextcloudRetryCooldown }
                    if nextcloudFailureAt.count > nextcloudFailureLimit {
                        let oldest = nextcloudFailureAt.sorted { $0.value < $1.value }
                            .prefix(nextcloudFailureAt.count - nextcloudFailureLimit)
                        oldest.forEach { nextcloudFailureAt[$0.key] = nil }
                    }
                }
                return
            }
            nextcloudFailureAt.removeValue(forKey: key)
        }
        if cache[key] == nil {
            cacheOrder.append(key)
        }
        cache[key] = value
        cacheStoredAt[key] = Date()
        if cacheOrder.count > cacheLimit, !cacheOrder.isEmpty {
            let oldest = cacheOrder.removeFirst()
            cache.removeValue(forKey: oldest)
            cacheStoredAt.removeValue(forKey: oldest)
            // The mirror has to follow, or it grows past the limit the main cache enforces
            // (it was only ever written, never evicted from).
            Self.syncCache.remove(for: oldest)
        }
        Self.syncCache.set(value, for: key)
    }

    /// Removes one key from the main cache, its FIFO position, and the mirror; used for TTL
    /// expiry (the FIFO overflow path in `store` does its own removal from the front).
    private func evict(_ key: String) {
        cache.removeValue(forKey: key)
        cacheStoredAt.removeValue(forKey: key)
        cacheOrder.removeAll { $0 == key }
        Self.syncCache.remove(for: key)
    }

    private static let youTubeHosts: Set<String> = ["youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be"]

    // MARK: - Nextcloud public shares (docs: KaChat-Desktop/docs/NEXTCLOUD_MEDIA_PREVIEW.md)

    struct NextcloudShareEndpoints: Equatable {
        let downloadURL: URL
        let previewURL: URL
    }

    /// `https://host/s/TOKEN` (or `/index.php/s/TOKEN`, token 10+ url-safe chars) -> the share's
    /// raw-file `/download` and thumbnail `/preview` endpoints; nil for any other URL.
    nonisolated static func nextcloudShareEndpoints(for url: URL) -> NextcloudShareEndpoints? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        let path = url.path
        guard let regex = try? NSRegularExpression(pattern: #"^(/index\.php)?/s/([A-Za-z0-9_-]{10,})/?$"#) else { return nil }
        let range = NSRange(path.startIndex..<path.endIndex, in: path)
        guard let match = regex.firstMatch(in: path, options: [], range: range),
              let tokenRange = Range(match.range(at: 2), in: path),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let prefix = match.range(at: 1).location != NSNotFound ? "/index.php" : ""
        components.path = "\(prefix)/s/\(path[tokenRange])"
        components.query = nil
        components.fragment = nil
        guard let base = components.url else { return nil }
        return NextcloudShareEndpoints(
            downloadURL: base.appendingPathComponent("download"),
            previewURL: base.appendingPathComponent("preview")
        )
    }

    /// What a Nextcloud server answers for a public share that was deleted, expired, or had its
    /// link removed. Anything else (403 password prompt, 5xx, a proxy error) is NOT treated as
    /// revoked - the link stays intact and the card just does not render.
    private static let shareGoneStatuses: Set<Int> = [404, 410]

    /// The share link itself carries no file type, so `HEAD` the `/download` URL (native HTTP,
    /// no CORS constraints) and branch on `Content-Type`. Non-media shares return nil, which
    /// renders as a plain link. The card's poster is the share's `/preview` thumbnail; the
    /// full-quality fetch/stream only happens when the user taps the card.
    private func fetchNextcloudPreview(for url: URL, endpoints: NextcloudShareEndpoints) async -> LinkPreviewData? {
        do {
            // HEAD first (cheapest); some servers/reverse proxies reject HEAD on public
            // downloads, so fall back to a 2-byte ranged GET — either way we only need the
            // response headers, never the body.
            // A 2-byte ranged GET is the primary probe — universally supported and exactly one
            // round trip (HEAD-then-GET doubled the wait on servers that dislike HEAD). HEAD
            // remains as the rare fallback for servers that mishandle Range.
            var http: HTTPURLResponse?
            // A status the SERVER returned saying the share is gone, as opposed to a request
            // that never got an answer. Only the former justifies hiding the link.
            var revokedStatus: Int?
            var rangeRequest = URLRequest(url: endpoints.downloadURL)
            rangeRequest.setValue("bytes=0-1", forHTTPHeaderField: "Range")
            // Capped: a server that ignores Range sends the whole file.
            if let (_, rangeResponse) = try? await fetchCapped(rangeRequest, limit: 64_000, onOverflow: .truncate),
               let rangeHTTP = rangeResponse as? HTTPURLResponse {
                if (200..<300).contains(rangeHTTP.statusCode) {
                    http = rangeHTTP
                } else if Self.shareGoneStatuses.contains(rangeHTTP.statusCode) {
                    revokedStatus = rangeHTTP.statusCode
                }
            }
            if http == nil, revokedStatus == nil {
                var headRequest = URLRequest(url: endpoints.downloadURL)
                headRequest.httpMethod = "HEAD"
                // through the capped reader, whose redirects stay off the phone's own network (audit 2026-12-20 M7)
                let (_, headResponse) = try await fetchCapped(headRequest, limit: 64_000, onOverflow: .truncate)
                if let headHTTP = headResponse as? HTTPURLResponse {
                    if (200..<300).contains(headHTTP.statusCode) {
                        http = headHTTP
                    } else if Self.shareGoneStatuses.contains(headHTTP.statusCode) {
                        revokedStatus = headHTTP.statusCode
                    }
                }
            }
            if let revokedStatus {
                AppLog.log("[LinkPreview] Nextcloud share gone (HTTP %d) for %@", revokedStatus, LinkPreviewService.logLabel(url))
                return LinkPreviewData(
                    url: url,
                    title: nil,
                    description: nil,
                    imageURLString: nil,
                    siteName: nil,
                    nextcloudShareRevoked: true
                )
            }
            guard let http else {
                AppLog.log("[LinkPreview] Nextcloud HEAD+ranged-GET both failed for %@", LinkPreviewService.logLabel(url))
                return nil
            }
            let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            let kind: NextcloudMediaKind
            if contentType.hasPrefix("image/") { kind = .image }
            else if contentType.hasPrefix("video/") { kind = .video }
            else if contentType.hasPrefix("audio/") { kind = .audio }
            else if contentType.contains("pdf") { kind = .pdf }
            else { kind = .file }
            let filename = Self.filename(fromContentDisposition: http.value(forHTTPHeaderField: "Content-Disposition"))
            let fallbackTitle: String
            switch kind {
            case .image: fallbackTitle = "Photo"
            case .video: fallbackTitle = "Video"
            case .audio: fallbackTitle = "Audio"
            case .pdf: fallbackTitle = "PDF"
            case .file: fallbackTitle = "File"
            }
            // Via the ranged-GET fallback, Content-Length is the 2-byte slice — the real size
            // lives in Content-Range ("bytes 0-1/12345").
            let byteSize: Int64?
            if let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
               let totalPart = contentRange.split(separator: "/").last, let total = Int64(totalPart) {
                byteSize = total
            } else {
                byteSize = http.value(forHTTPHeaderField: "Content-Length").flatMap { Int64($0) }
            }
            return LinkPreviewData(
                url: url,
                title: filename ?? fallbackTitle,
                description: nil,
                imageURLString: endpoints.previewURL.absoluteString,
                siteName: url.host.map { "Nextcloud · \($0)" } ?? "Nextcloud",
                nextcloudMedia: kind,
                mediaDownloadURLString: endpoints.downloadURL.absoluteString,
                mediaByteSize: byteSize
            )
        } catch {
            AppLog.log("[LinkPreview] Nextcloud HEAD failed for %@: %@", LinkPreviewService.logLabel(url), error.localizedDescription)
            return nil
        }
    }

    /// Pulls the shared file's name out of `Content-Disposition: attachment; filename="x.jpg"`
    /// (or the RFC 5987 `filename*=UTF-8''x.jpg` form) for the card title.
    private nonisolated static func filename(fromContentDisposition header: String?) -> String? {
        guard let header else { return nil }
        if let range = header.range(of: #"filename\*=UTF-8''([^;]+)"#, options: .regularExpression) {
            let raw = String(header[range]).replacingOccurrences(of: "filename*=UTF-8''", with: "")
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            return trimmed.removingPercentEncoding ?? trimmed
        }
        if let range = header.range(of: #"filename="([^"]+)""#, options: .regularExpression) {
            var raw = String(header[range]).replacingOccurrences(of: "filename=\"", with: "")
            if raw.hasSuffix("\"") { raw.removeLast() }
            return raw.isEmpty ? nil : raw
        }
        return nil
    }

    private func fetchPreview(for url: URL) async -> LinkPreviewData? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            AppLog.log("[LinkPreview] rejected non-http(s) scheme for %@", LinkPreviewService.logLabel(url))
            return nil
        }
        // A link to the person's own network is never opened by itself.
        // A public-looking name is resolved too: it may point into that network.
        let cacheKey = Self.cacheKey(for: url)
        if let host = url.host?.lowercased() {
            if !(await Self.resolvesToPublicAddresses(host)) {
                AppLog.log("[LinkPreview] refused a link that isn't on a public address: %@", LinkPreviewService.logLabel(url))
                // A public-looking name that didn't resolve may only be offline: checked again in a
                // minute (audit 2026-12-10-5 L6). A private name or address is refused for good.
                if Self.isPublicHost(host) { lastFetchTransient.insert(cacheKey) }
                return nil
            }
        }

        // A KaPost card: the page must be on the allow-list, and so must every redirect.
        let kaPostLink = KaPostLinkPreviewPolicy.isMarkedForPreview(url)
        if kaPostLink, !KaPostLinkPreviewPolicy.allowsPage(url) {
            AppLog.log("[LinkPreview] KaPost page refused for %@", LinkPreviewService.logLabel(url))
            return nil
        }
        let redirectPolicy: (@Sendable (URL) -> Bool)?
        if kaPostLink {
            redirectPolicy = { @Sendable (next: URL) -> Bool in KaPostLinkPreviewPolicy.allowsRedirect(to: next) }
        } else {
            redirectPolicy = nil
        }

        // Nextcloud public shares are media files, not pages — no Open Graph to scrape. Type
        // comes from a HEAD on the raw-file endpoint instead (see fetchNextcloudPreview).
        if !kaPostLink, let endpoints = Self.nextcloudShareEndpoints(for: url) {
            return await fetchNextcloudPreview(for: url, endpoints: endpoints)
        }

        // YouTube serves a cookie-consent-wall page (no Open Graph tags at all) to plain scraper
        // requests instead of the real video page - confirmed in testing: other sites (e.g.
        // Instagram) return usable og: tags via the generic path below, YouTube consistently
        // didn't. YouTube's own oEmbed endpoint is built exactly for this (no consent wall, no
        // API key needed) and is what most link-preview implementations use for YouTube URLs.
        if let host = url.host?.lowercased(), Self.youTubeHosts.contains(host) {
            if let oEmbedResult = await fetchYouTubeOEmbed(for: url) {
                return oEmbedResult
            }
            // Fall through to the generic scrape below only if oEmbed itself failed (e.g. a
            // private/deleted video) - unlikely to succeed either, but no harm trying.
        }

        // X's own page says nothing but "X" to anyone not signed in, so the card was a small box reading "X"
        // (owner, 2026-12-25).
        if let host = url.host?.lowercased(), Self.xHosts.contains(host) {
            return await fetchXPreview(for: url, cacheKey: cacheKey)
        }

        do {
            var request = URLRequest(url: url)
            request.setValue("text/html", forHTTPHeaderField: "Accept")
            // Instagram/Facebook serve a login wall (title/description but no post `og:image`) to a
            // plain browser UA; their own crawler UA gets the full Open Graph including the image.
            if let host = url.host?.lowercased(), Self.metaScrapeHosts.contains(host) {
                request.setValue(Self.facebookExternalHitUserAgent, forHTTPHeaderField: "User-Agent")
            }

            // Stops reading at the cap and keeps what it has (Open Graph tags are in the head):
            // the link comes from whoever sent the message, and its server decides how much
            // would come down otherwise. Delivered in chunks through the task's delegate, not
            // a `URLSession.AsyncBytes` loop - reading up to a million individual `UInt8` awaits
            // turned out unreliable in practice (device-dependent slowness compounding with the
            // 8s timeout, silently yielding no preview).
            let (data, response) = try await fetchCapped(request, limit: maxBodyBytes, onOverflow: .truncate, redirectPolicy: redirectPolicy)
            guard let httpResponse = response as? HTTPURLResponse else {
                AppLog.log("[LinkPreview] non-HTTP response for %@", LinkPreviewService.logLabel(url))
                lastFetchTransient.insert(cacheKey)
                return nil
            }
            AppLog.log("[LinkPreview] HTTP %d, %d bytes for %@", httpResponse.statusCode, data.count, LinkPreviewService.logLabel(url))
            guard (200..<300).contains(httpResponse.statusCode) else {
                // Only a timeout, rate limit or server error is tried again in a minute; a page
                // that's gone or refused (404, 410, 403…) is "no preview" for the usual time
                // (audit 2026-12-10-5 L6, 2026-12-10-6 R3).
                let status = httpResponse.statusCode
                if status == 408 || status == 429 || status >= 500 {
                    lastFetchTransient.insert(cacheKey)
                }
                return nil
            }

            guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                AppLog.log("[LinkPreview] could not decode response body as text for %@", LinkPreviewService.logLabel(url))
                return nil
            }

            let parsed = parse(html: html, url: url)
            if let host = url.host?.lowercased(), Self.metaScrapeHosts.contains(host), host.contains("instagram") {
                return Self.instagramFallback(for: url, scraped: parsed)
            }
            return parsed
        } catch {
            AppLog.log("[LinkPreview] fetch failed for %@: %@", LinkPreviewService.logLabel(url), error.localizedDescription)
            if let host = url.host?.lowercased(), host.contains("instagram") {
                return Self.instagramFallback(for: url, scraped: nil)
            }
            // offline or a timeout: tried again in a minute (audit 2026-12-10-5 L6)
            lastFetchTransient.insert(cacheKey)
            return nil
        }
    }

    /// Instagram stopped serving Open Graph data - title, description and above all
    /// `og:image` - to anyone not logged in, whatever the User-Agent (checked 2026-09-22 with a
    /// browser UA, Meta's own crawler UA and Twitterbot: every post, reel and profile page
    /// comes back as a bare "Instagram" shell, and the oEmbed endpoint now needs a Meta API
    /// token). So an Instagram link cannot show the post's picture without a logged-in
    /// session. Rather than an empty image box, the card names what the link is from the URL
    /// itself: the account, and whether it is a post, a reel or a profile.
    private static func instagramFallback(for url: URL, scraped: LinkPreviewData?) -> LinkPreviewData? {
        if let scraped, scraped.imageURLString != nil { return scraped }
        let parts = url.pathComponents.filter { $0 != "/" }
        let title: String
        switch parts.first?.lowercased() {
        case "p": title = AppLocalization.string("Instagram post")
        case "reel", "reels": title = AppLocalization.string("Instagram reel")
        case "stories": title = AppLocalization.string("Instagram story")
        case let handle? where !handle.isEmpty && !["explore", "accounts", "direct"].contains(handle):
            title = String(format: AppLocalization.string("%@ on Instagram"), "@\(handle)")
        default: title = "Instagram"
        }
        return LinkPreviewData(
            url: url,
            title: scraped?.title.flatMap { $0 == "Instagram" ? nil : $0 } ?? title,
            description: scraped?.description ?? AppLocalization.string("Open in Instagram."),
            imageURLString: nil,
            siteName: "Instagram"
        )
    }

    private static let xHosts: Set<String> = [
        "x.com", "www.x.com", "mobile.x.com", "twitter.com", "www.twitter.com", "mobile.twitter.com"
    ]

    private struct XOEmbedResponse: Decodable {
        let authorName: String?
        let authorURL: String?
        let html: String?

        enum CodingKeys: String, CodingKey {
            case authorName = "author_name"
            case authorURL = "author_url"
            case html
        }
    }

    /// A post on X: who wrote it and what it says, from X's own open oEmbed endpoint, with the picture X makes of every
    /// post for previews (its author, words and photo). Any other X link, or a post X doesn't show, is named from the
    /// link itself. Only the post's number and author are asked for, never what else the link carries (`?s=20&t=…`).
    private func fetchXPreview(for url: URL, cacheKey: String) async -> LinkPreviewData? {
        let parts = url.pathComponents.filter { $0 != "/" }
        let reserved: Set<String> = ["i", "home", "explore", "search", "hashtag", "intent", "share", "settings",
                                     "messages", "notifications", "jobs", "tos", "privacy", "login", "signup"]
        let handle = parts.first.flatMap { name -> String? in
            let isHandle = !name.isEmpty && name.count <= 15 && name.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "_" }
            return isHandle && !reserved.contains(name.lowercased()) ? name : nil
        }
        let named = LinkPreviewData(url: url, title: handle.map { "@\($0) on X" } ?? "X", description: nil,
                                    imageURLString: nil, siteName: "x.com")
        guard let marker = parts.firstIndex(where: { $0 == "status" || $0 == "statuses" }), marker + 1 < parts.count else { return named }
        let id = parts[marker + 1]
        guard !id.isEmpty, id.count <= 20, id.allSatisfy({ $0.isASCII && $0.isNumber }),
              var components = URLComponents(string: "https://publish.x.com/oembed") else { return named }
        components.queryItems = [
            URLQueryItem(name: "url", value: "https://x.com/\(handle ?? "i")/status/\(id)"),
            URLQueryItem(name: "omit_script", value: "1"),
            URLQueryItem(name: "dnt", value: "true")
        ]
        guard let oEmbedURL = components.url else { return named }
        do {
            let onX: @Sendable (URL) -> Bool = { next in
                guard next.scheme?.lowercased() == "https", let host = next.host?.lowercased() else { return false }
                return ["x.com", "twitter.com"].contains { host == $0 || host.hasSuffix("." + $0) }
            }
            let (data, response) = try await fetchCapped(URLRequest(url: oEmbedURL), limit: 200_000, onOverflow: .fail, redirectPolicy: onX)
            guard let status = (response as? HTTPURLResponse)?.statusCode else { return named }
            AppLog.log("[LinkPreview] X oEmbed HTTP %d, %d bytes", status, data.count)
            if status == 408 || status == 429 || status >= 500 {
                lastFetchTransient.insert(cacheKey)
                return nil
            }
            guard (200..<300).contains(status),
                  let post = try? JSONDecoder().decode(XOEmbedResponse.self, from: data) else { return named }
            let author = post.authorURL.flatMap { URL(string: $0)?.lastPathComponent } ?? handle
            let name = post.authorName.flatMap { $0.isEmpty ? nil : $0 }
            let title: String
            if let name, let author { title = "\(name) (@\(author))" } else { title = name ?? named.title ?? "X" }
            let picture = "https://jf.x.com/images/post/\(id).png"
            // The picture has the words on it already; without it, the card says them.
            var hasPicture = false
            if let pictureURL = URL(string: picture) { hasPicture = await imageData(pictureURL, referer: url) != nil }
            return LinkPreviewData(
                url: url,
                title: title,
                description: hasPicture ? nil : post.html.flatMap(Self.xPostText),
                imageURLString: hasPicture ? picture : nil,
                siteName: "x.com",
                imageAspect: hasPicture ? 1200.0 / 630.0 : nil
            )
        } catch {
            AppLog.log("[LinkPreview] X oEmbed failed: %@", error.localizedDescription)
            lastFetchTransient.insert(cacheKey)
            return nil
        }
    }

    /// The words of a post in X's embed code: what its first paragraph holds, without the tags.
    static func xPostText(_ html: String) -> String? {
        guard let start = html.range(of: "<p"),
              let open = html.range(of: ">", range: start.upperBound..<html.endIndex),
              let end = html.range(of: "</p>", range: open.upperBound..<html.endIndex) else { return nil }
        var text = ""
        var inTag = false
        for character in html[open.upperBound..<end.lowerBound].replacingOccurrences(of: "<br>", with: "\n") {
            if character == "<" { inTag = true } else if character == ">" { inTag = false } else if !inTag { text.append(character) }
        }
        // a photo's own short link says nothing here
        let words = text.htmlEntityDecoded.components(separatedBy: " ").filter { !$0.hasPrefix("pic.twitter.com/") && !$0.hasPrefix("pic.x.com/") }
        let said = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return said.isEmpty ? nil : said
    }

    private struct YouTubeOEmbedResponse: Decodable {
        let title: String?
        let authorName: String?
        let thumbnailURL: String?

        enum CodingKeys: String, CodingKey {
            case title
            case authorName = "author_name"
            case thumbnailURL = "thumbnail_url"
        }
    }

    private func fetchYouTubeOEmbed(for url: URL) async -> LinkPreviewData? {
        guard var components = URLComponents(string: "https://www.youtube.com/oembed") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "url", value: url.absoluteString),
            URLQueryItem(name: "format", value: "json")
        ]
        guard let oEmbedURL = components.url else { return nil }

        do {
            let (data, response) = try await session.data(from: oEmbedURL)
            guard let httpResponse = response as? HTTPURLResponse else { return nil }
            AppLog.log("[LinkPreview] YouTube oEmbed HTTP %d, %d bytes for %@", httpResponse.statusCode, data.count, LinkPreviewService.logLabel(url))
            guard (200..<300).contains(httpResponse.statusCode) else { return nil }

            let decoded = try JSONDecoder().decode(YouTubeOEmbedResponse.self, from: data)
            guard decoded.title != nil || decoded.thumbnailURL != nil else { return nil }

            return LinkPreviewData(
                url: url,
                title: decoded.title,
                description: nil,
                imageURLString: decoded.thumbnailURL.flatMap { URL(string: $0)?.scheme?.lowercased() == "https" ? $0 : nil },
                siteName: "YouTube"
            )
        } catch {
            AppLog.log("[LinkPreview] YouTube oEmbed failed for %@: %@", LinkPreviewService.logLabel(url), error.localizedDescription)
            return nil
        }
    }

    private func parse(html: String, url: URL) -> LinkPreviewData? {
        let page = PageHead(html)
        let title = page.meta["og:title"] ?? page.title
        let description = page.meta["og:description"] ?? page.meta["description"]
        // Entities decoded BEFORE the URL is used: an HTML attribute writes `&` as `&amp;`, and a
        // signed CDN link (Instagram's cdninstagram `...&oh=...&oe=...`) left as `&amp;oh=` loses
        // its signature - the CDN answered 403 to every Instagram preview image (checked
        // 2026-10-22: raw 403, decoded 200). Desktop always decoded it, so it showed the picture.
        let imageURLString = page.meta["og:image"]
            .map { resolveURLString($0.htmlEntityDecoded, relativeTo: url) }
            // https only: a file:, data: or plain http: image never loads
            .flatMap { URL(string: $0)?.scheme?.lowercased() == "https" ? $0 : nil }
        let siteName = page.meta["og:site_name"] ?? url.host

        guard title != nil || description != nil || imageURLString != nil else {
            AppLog.log("[LinkPreview] no og: tags found in %d chars of HTML for %@", html.count, LinkPreviewService.logLabel(url))
            return nil
        }

        return LinkPreviewData(
            url: url,
            title: title?.htmlEntityDecoded,
            description: description?.htmlEntityDecoded,
            imageURLString: imageURLString,
            siteName: siteName
        )
    }

    /// What a page says about itself: its `<meta>` tags and title, read in one pass. The patterns used before took time
    /// growing with the square of the page, so a page made for it stopped every preview (audit 2026-12-04 M12).
    struct PageHead {
        /// By `property` or `name`, in lower case: the first of each.
        private(set) var meta: [String: String] = [:]
        private(set) var title: String?

        private static let maxTag = 8_192
        private static let maxTags = 400

        init(_ html: String) {
            let bytes = Array(html.utf8)
            let metaName = Array("meta".utf8)
            let titleName = Array("title".utf8)
            let bodyName = Array("body".utf8)
            var at = 0
            var tags = 0
            while at < bytes.count, tags < Self.maxTags {
                guard bytes[at] == UInt8(ascii: "<") else {
                    at += 1
                    continue
                }
                if Self.hasName(metaName, bytes, at + 1) {
                    tags += 1
                    at = readMeta(bytes, from: at + 5)
                } else if title == nil, Self.hasName(titleName, bytes, at + 1) {
                    tags += 1
                    at = readTitle(bytes, from: at + 6)
                } else if title != nil, !meta.isEmpty, Self.hasName(bodyName, bytes, at + 1) {
                    break
                } else {
                    at += 1
                }
            }
        }

        private static func hasName(_ name: [UInt8], _ bytes: [UInt8], _ start: Int) -> Bool {
            guard start + name.count < bytes.count else { return false }
            for (offset, byte) in name.enumerated() where bytes[start + offset] | 0x20 != byte { return false }
            return isSpace(bytes[start + name.count]) || bytes[start + name.count] == UInt8(ascii: ">")
        }

        private static func isSpace(_ byte: UInt8) -> Bool { byte == 32 || (9...13).contains(byte) }

        private static func text(_ bytes: ArraySlice<UInt8>) -> String {
            String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        /// Its attributes, up to its `>`; where reading goes on.
        private mutating func readMeta(_ bytes: [UInt8], from start: Int) -> Int {
            let end = min(bytes.count, start + Self.maxTag)
            var at = start
            var key: String?
            var content: String?
            while at < end, bytes[at] != UInt8(ascii: ">") {
                if Self.isSpace(bytes[at]) || bytes[at] == UInt8(ascii: "/") {
                    at += 1
                    continue
                }
                let nameStart = at
                while at < end, !Self.isSpace(bytes[at]), bytes[at] != UInt8(ascii: "="), bytes[at] != UInt8(ascii: ">") { at += 1 }
                let name = Self.text(bytes[nameStart..<at]).lowercased()
                while at < end, Self.isSpace(bytes[at]) { at += 1 }
                guard at < end, bytes[at] == UInt8(ascii: "=") else {
                    if at == nameStart { at += 1 }
                    continue
                }
                at += 1
                while at < end, Self.isSpace(bytes[at]) { at += 1 }
                guard at < end else { break }
                let quote = bytes[at]
                let valueStart: Int
                let valueEnd: Int
                if quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") {
                    at += 1
                    valueStart = at
                    while at < end, bytes[at] != quote { at += 1 }
                    valueEnd = at
                    if at < end { at += 1 }
                } else {
                    valueStart = at
                    while at < end, !Self.isSpace(bytes[at]), bytes[at] != UInt8(ascii: ">") { at += 1 }
                    valueEnd = at
                }
                switch name {
                case "property", "name": key = key ?? Self.text(bytes[valueStart..<valueEnd]).lowercased()
                case "content": content = content ?? Self.text(bytes[valueStart..<valueEnd])
                default: break
                }
            }
            if let key, let content, !key.isEmpty, !content.isEmpty, meta[key] == nil { meta[key] = content }
            return at
        }

        private mutating func readTitle(_ bytes: [UInt8], from start: Int) -> Int {
            let end = min(bytes.count, start + Self.maxTag)
            var at = start
            while at < end, bytes[at] != UInt8(ascii: ">") { at += 1 }
            guard at < end else { return at }
            let textStart = at + 1
            at = textStart
            while at < end, bytes[at] != UInt8(ascii: "<") { at += 1 }
            let found = Self.text(bytes[min(textStart, at)..<at])
            if !found.isEmpty { title = found }
            return at
        }
    }

    private func resolveURLString(_ raw: String, relativeTo base: URL) -> String {
        guard let resolved = URL(string: raw, relativeTo: base)?.absoluteURL else {
            return raw
        }
        return resolved.absoluteString
    }
}

/// Thread-safe, non-actor-isolated cache mirror so `LinkPreviewCardView.init` can synchronously
/// check for an already-known result before the view's first render, without needing `await`.
/// The links KaPost cards are drawing (`KaPostLinkPreviewPolicy.markForPreview`), readable from
/// any thread. Bounded: the oldest fall out past `limit`, and a forgotten link is only fetched
/// under the chat rules' own checks plus `KaPostLinkPreviewPolicy.allows`, which the card ran.
final class MarkedLinkSet: @unchecked Sendable {
    private let lock = NSLock()
    private var members: Set<String> = []
    private var order: [String] = []
    private let limit = 4_096

    func insert(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        guard members.insert(key).inserted else { return }
        order.append(key)
        if order.count > limit {
            let dropped = order.removeFirst()
            members.remove(dropped)
        }
    }

    func contains(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return members.contains(key)
    }
}

private final class SyncCacheMirror: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: (value: LinkPreviewData?, storedAt: Date)] = [:]

    /// Returns `nil` (outer) if the URL has never been resolved; `.some(nil)` if it resolved to
    /// "no preview data"; `.some(.some(data))` if it resolved to real preview data. An entry
    /// past `LinkPreviewService.cacheTTL` reads as never-resolved so the view goes through
    /// `preview(for:)`, which is where the expired entry actually gets dropped and refetched.
    func value(for key: String) -> LinkPreviewData?? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = storage[key] else { return nil }
        guard Date().timeIntervalSince(entry.storedAt) < LinkPreviewService.cacheTTL else { return nil }
        return .some(entry.value)
    }

    func set(_ value: LinkPreviewData?, for key: String, at: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        storage[key] = (value, at)
    }

    func remove(for key: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: key)
    }
}

private extension String {
    /// The entities that show up in page titles and descriptions: the named ones below and every numeric one (`&#8217;`,
    /// `&#x2019;`: shown raw before the audit of 2026-12-29). One pass, so nothing is decoded twice.
    var htmlEntityDecoded: String {
        guard contains("&") else { return self }
        var out = ""
        out.reserveCapacity(count)
        var rest = self[...]
        while let amp = rest.firstIndex(of: "&") {
            out += rest[..<amp]
            rest = rest[amp...]
            if let end = rest.prefix(12).firstIndex(of: ";"), let decoded = Self.htmlEntity(rest[rest.index(after: amp)..<end]) {
                out.append(decoded)
                rest = rest[rest.index(after: end)...]
            } else {
                out.append("&")
                rest = rest.dropFirst()
            }
        }
        return out + rest
    }

    private static func htmlEntity(_ name: Substring) -> Character? {
        if name.first == "#" {
            let digits = name.dropFirst()
            let isHex = digits.first == "x" || digits.first == "X"
            guard let code = isHex ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits), code >= 32,
                  let scalar = Unicode.Scalar(code) else { return nil }
            return Character(scalar)
        }
        switch name {
        case "amp": return "&"
        case "quot": return "\""
        case "apos": return "'"
        case "lt": return "<"
        case "gt": return ">"
        case "nbsp": return " "
        case "ndash": return "\u{2013}"
        case "mdash": return "\u{2014}"
        case "lsquo": return "\u{2018}"
        case "rsquo": return "\u{2019}"
        case "ldquo": return "\u{201C}"
        case "rdquo": return "\u{201D}"
        case "hellip": return "\u{2026}"
        default: return nil
        }
    }
}

/// Reads one response into memory and stops once it passes `limit`: `.truncate` keeps the first
/// `limit` bytes (a page), `.fail` gives up (an image is useless cut short, and a declared
/// Content-Length past the limit ends it before a byte of the body comes down). Set as its task's
/// own delegate (`task.delegate`), so the check runs on each chunk as it arrives rather than after
/// the whole body has landed in memory, on a long-lived session shared by every read: a new
/// session per read paid a TLS handshake each time (audit 2026-12-10-2 M11). The task holds the
/// reader only until it ends. The delegate callbacks are serial; `continuation` is set before the
/// task starts and cleared once it has been resumed. One reader per request.
final class CappedResponseReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Overflow { case truncate, fail }

    private let limit: Int
    private let onOverflow: Overflow
    /// A stricter rule for redirects on top of `isAllowedRedirect` (a KaPost card's allow-list).
    private let redirectPolicy: (@Sendable (URL) -> Bool)?
    private var buffer = Data()
    private var response: URLResponse?
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?

    init(limit: Int, onOverflow: Overflow, redirectPolicy: (@Sendable (URL) -> Bool)? = nil) {
        self.limit = limit
        self.onOverflow = onOverflow
        self.redirectPolicy = redirectPolicy
    }

    func read(_ request: URLRequest, using session: URLSession) async throws -> (Data, URLResponse) {
        let task = session.dataTask(with: request)
        // Data, response, redirect and completion callbacks all come here, not to the session
        // (audit 2026-12-10-2 M11).
        task.delegate = self
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func finish(_ result: Result<(Data, URLResponse), Error>) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        self.response = response
        if onOverflow == .fail, response.expectedContentLength > Int64(limit) {
            completionHandler(.cancel)
            finish(.failure(URLError(.dataLengthExceedsMaximum)))
        } else {
            completionHandler(.allow)
        }
    }

    /// A redirect is followed only where `LinkPreviewService.isAllowedRedirect` says; refused, the
    /// task ends with the 3xx, which no caller takes as a preview. The Referer is dropped when the
    /// redirect leaves the referring site.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let current = task.currentRequest?.url ?? task.originalRequest?.url
        guard let url = request.url,
              LinkPreviewService.isAllowedRedirect(from: current, to: url),
              redirectPolicy?(url) ?? true else {
            completionHandler(nil)
            return
        }
        var next = request
        if let referer = next.value(forHTTPHeaderField: "Referer").flatMap(URL.init(string:)),
           !LinkPreviewService.isSameSite(url, referer) {
            next.setValue(nil, forHTTPHeaderField: "Referer")
        }
        // The same host was checked before its first request; a new one is resolved first, so
        // a redirect can't lead into the person's own network either.
        guard let host = url.host?.lowercased(), host != current?.host?.lowercased() else {
            completionHandler(next)
            return
        }
        let checked = next
        DispatchQueue.global(qos: .utility).async {
            completionHandler(LinkPreviewService.allResolvedAddressesArePublic(host) ? checked : nil)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard continuation != nil else { return }
        let room = limit - buffer.count
        guard data.count > room else {
            buffer.append(data)
            return
        }
        dataTask.cancel()
        switch onOverflow {
        case .fail:
            finish(.failure(URLError(.dataLengthExceedsMaximum)))
        case .truncate:
            buffer.append(data.prefix(room))
            if let response {
                finish(.success((buffer, response)))
            } else {
                finish(.failure(URLError(.badServerResponse)))
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
        } else if let response {
            finish(.success((buffer, response)))
        } else {
            finish(.failure(URLError(.badServerResponse)))
        }
    }
}

/// Decodes an image straight to the size it's shown at, through an ImageIO thumbnail, rather than
/// materialising a full bitmap: `UIImage(data:)` on a few megabytes of highly compressed pixels
/// can ask for gigabytes. Nil (the caller's placeholder) when it can't, never a full-size decode.
enum ImageDownsampler {
    /// Past this the source isn't a real picture: a 48 MP camera photo is about the largest there
    /// is, and even a thumbnail of a bigger one can decode it whole first. Matches chat photos
    /// (`MediaFile.downsampledImage`).
    private static let maxSourcePixels: Double = 50_000_000

    static func image(from data: Data, maxPixelSize: Int) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0,
              Double(width) * Double(height) <= maxSourcePixels else {
            return nil
        }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize)
        ] as CFDictionary
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}


// MARK: - Kaspa Hub card links

extension AppTab {
    /// A Hub card's name in its link (`https://share.kdigitalfreedom.app/hub/<slug>`). Fixed words, never the
    /// enum's raw value, so renaming a case can't break links already shared. Nil for the dock's
    /// tabs, which aren't Hub cards.
    var linkSlug: String? {
        switch self {
        case .addressBook: return "contacts"
        case .portfolio: return "portfolio"
        case .coldStorage: return "cold-storage"
        case .kachatNames: return "usernames"
        case .kaposts: return "kapost"
        case .games: return "kaplay"
        case .apps: return "websites"
        case .explorer: return "explorer"
        case .kasshi: return "kasshi"
        case .covenants: return "covenants"
        case .trestly: return "trestly"
        case .chats, .wallet, .profile, .settings, .hub, .notifications: return nil
        }
    }

    /// The tab a link names, case-insensitively; nil for anything unknown.
    init?(linkSlug: String) {
        let slug = linkSlug.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !slug.isEmpty, let tab = AppTab.allCases.first(where: { $0.linkSlug == slug }) else { return nil }
        self = tab
    }

    /// One line on what the card holds, for its link's preview card.
    var hubBlurb: String {
        switch self {
        case .addressBook: return "Your saved Kaspa addresses."
        case .portfolio: return "Track your coins and their value."
        case .coldStorage: return "Watch and sign for your cold wallets."
        case .kachatNames: return "Claim, buy and sell usernames."
        case .kaposts: return "Posts and replies on Kaspa."
        case .games: return "Chess, Snake, 2048 and Blocks, scores on chain."
        case .apps: return "Kaspa based websites."
        case .explorer: return "Blocks, transactions and addresses, live."
        case .kasshi: return "Watch and listen, and pay the creator in KAS."
        case .covenants: return "Rules for your Kaspa that Kaspa's network itself keeps, so nobody can get around them."
        case .trestly: return "Trestly's kUSDT website."
        case .chats, .wallet, .profile, .settings, .hub, .notifications: return ""
        }
    }
}
