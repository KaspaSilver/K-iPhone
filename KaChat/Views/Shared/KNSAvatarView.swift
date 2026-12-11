import Combine
import CryptoKit
import Foundation
import ImageIO
import SwiftUI
import UIKit

/// One redraw signal for what names and pictures depend on: the `.kachat` registry, the social
/// pictures and the Address Book, batched to at most one publish per quarter second, always after
/// the change. Views that only read those stores to draw a name or a picture observe this instead
/// of the stores, so a burst of lookups landing while a list scrolls costs one redraw, not one per
/// name.
@MainActor
final class IdentityChangeTicker: ObservableObject {
    static let shared = IdentityChangeTicker()
    private var cancellable: AnyCancellable?

    private init() {
        cancellable = Publishers.Merge3(
            KachatNamesRegistry.shared.objectWillChange.map { _ in () },
            KachatSocialImageResolver.shared.objectWillChange.map { _ in () },
            AddressBookManager.shared.objectWillChange.map { _ in () }
        )
        .collect(.byTime(RunLoop.main, .milliseconds(250)))
        .sink { [weak self] _ in self?.objectWillChange.send() }
    }
}

/// The one avatar view in the app. Resolution order, applied here so no call site ever
/// re-implements it: the photo you assigned in Contacts -> KNS / `.kachat` avatar -> the photo
/// carried in the chat backup -> person glyph. (KaChat no longer reads the phone's Contacts, so there is no Contacts-app photo.)
///
/// Pass `contactAddress` wherever the avatar stands for a person with a Kaspa address (chat
/// rows, chat header, chat info, message bubbles, group member lists, pickers, share targets).
struct KNSAvatarView: View {
    let avatarURLString: String?
    let fallbackText: String
    var size: CGFloat = 44
    /// Caller-resolved image that wins over everything else (rare).
    var overrideImage: UIImage? = nil
    /// Kaspa address this avatar represents: your Contacts photo, its `.kachat` avatar and its
    /// backup photo.
    var contactAddress: String? = nil
    /// False shows only what the address set as its own avatar (`AddressBookAvatar`, which works
    /// out the Contacts photo itself and passes it in), never a photo carried in the chat backup
    /// for the chat contact.
    var includeBackupPhoto: Bool = true

    @State private var loadedImage: UIImage?
    @State private var isLoading = false
    @State private var lastLoadedIdentity: String?
    /// On testnet an address's avatar is its `.kachat` one (looked up from its profile's social
    /// link on this device); the KNS URL the caller passes is not used for an address there.
    // Read directly, redrawn through `IdentityChangeTicker` (a quarter-second batch): observing
    // the three stores made every avatar on screen redraw several times per registry refresh,
    // and once per name or picture landing while a list scrolled (2026-11-25 smoothness sweep).
    @ObservedObject private var identityTicker = IdentityChangeTicker.shared
    private var kachatRegistry: KachatNamesRegistry { .shared }
    private var socialImages: KachatSocialImageResolver { .shared }
    private var addressBook: AddressBookManager { .shared }
    /// Set inside Posts: any author's avatar may be looked up there (`avatarLooksUpAnyone`).
    @Environment(\.avatarLooksUpAnyone) private var looksUpAnyone

    /// The URL this avatar shows: the caller's, except for an address on testnet, where it is
    /// the `.kachat` profile's avatar (or none).
    private var effectiveAvatarURLString: String? {
        guard KachatNamesService.isEnabled, let contactAddress else { return avatarURLString }
        let link = kachatRegistry.cachedIdentity(for: contactAddress)?.profile?.avatar
        // outside Posts only your own, your contacts' and opened profiles are looked up (audit
        // 2026-11-21, #17); inside Posts anyone (owner, 2026-11-30); a saved answer shows anywhere
        return socialImages.profile(for: link, address: contactAddress, allowLookUp: looksUpAnyone)?.avatar
    }
    /// The photo you assigned to this address in Contacts. Your own choice, so it wins over the
    /// avatar the address set for itself, as it does on the Contacts screen.
    private var assignedPhoto: UIImage? {
        guard includeBackupPhoto, overrideImage == nil else { return nil }
        return addressBook.photo(for: contactAddress)
    }
    /// Decoded cache so a base64 backup photo is turned into a UIImage once, not on every
    /// body pass while scrolling. Keyed by CONTACT ADDRESS, not the base64 itself: the old
    /// key allocated and hashed a multi-KB NSString from the photo blob on every body pass,
    /// and the cache had no bounds. Cost-limited so hundreds of contacts can't grow it forever.
    private static let backupPhotoCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 256
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()
    /// The cross-platform backup photo (base64 JPEG on the Contact), decoded lazily. Only the
    /// final fallback before the glyph, so it is evaluated only for contacts with no KNS photo.
    private var backupPhotoImage: UIImage? {
        guard includeBackupPhoto, overrideImage == nil, let contactAddress,
              let base64 = ContactsManager.shared.getContact(byAddress: contactAddress)?.backupPhoto,
              !base64.isEmpty else { return nil }
        let key = contactAddress as NSString
        if let cached = Self.backupPhotoCache.object(forKey: key) { return cached }
        guard let data = Data(base64Encoded: base64), let image = UIImage(data: data) else { return nil }
        Self.backupPhotoCache.setObject(image, forKey: key, cost: data.count)
        return image
    }

    var body: some View {
        let descriptor = KNSProfileImageDescriptor.from(raw: effectiveAvatarURLString)
        // already decoded in memory: shown on this very frame, no glyph flash while the task runs
        let memoryImage = descriptor.flatMap {
            KNSProfileImageCache.memoryImage(for: $0, maxPixelSize: KNSProfileImageCache.thumbnailPixelSize(forPointSize: size))
        }
        Group {
            if let resolved = overrideImage {
                Image(uiImage: resolved)
                    .resizable()
                    .scaledToFill()
            } else if let assigned = assignedPhoto {
                Image(uiImage: assigned)
                    .resizable()
                    .scaledToFill()
            } else if let shown = memoryImage ?? loadedImage {
                Image(uiImage: shown)
                    .resizable()
                    .scaledToFill()
            } else if let backupPhoto = backupPhotoImage {
                // A photo carried in the cross-platform backup (e.g. set on desktop): the last
                // photo fallback before the glyph.
                Image(uiImage: backupPhoto)
                    .resizable()
                    .scaledToFill()
            } else {
                fallbackAvatar
                    .overlay {
                        if isLoading, descriptor != nil {
                            ProgressView()
                                .scaleEffect(0.8)
                        }
                    }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
        .task(id: descriptor?.cacheIdentity) {
            await loadAvatarIfNeeded()
        }
        // The hourly profile rescan downloaded this picture again: show the new one
        .onReceive(NotificationCenter.default.publisher(for: .knsProfileImageRefetched)) { note in
            guard let identity = note.object as? String, identity == descriptor?.cacheIdentity else { return }
            lastLoadedIdentity = nil
            Task { await loadAvatarIfNeeded() }
        }
    }

    private var fallbackAvatar: some View {
        // Person glyph instead of initials for anyone without a photo/KNS avatar.
        Circle()
            .fill(Color.accentColor.opacity(0.2))
            .overlay(
                Image(systemName: "person.fill")
                    .font(.scaled(size: max(12, size * 0.42), weight: .medium))
                    .foregroundColor(.accentColor)
            )
    }

    @MainActor
    private func loadAvatarIfNeeded() async {
        guard let descriptor = KNSProfileImageDescriptor.from(raw: effectiveAvatarURLString) else {
            loadedImage = nil
            lastLoadedIdentity = nil
            isLoading = false
            return
        }

        if lastLoadedIdentity == descriptor.cacheIdentity, loadedImage != nil {
            return
        }

        if lastLoadedIdentity != descriptor.cacheIdentity {
            loadedImage = nil
        }

        isLoading = true
        // Rows only ever draw this at `size` points, so ask for a thumbnail-sized decode - a
        // full-resolution avatar bitmap for a 32pt circle is where the memory went.
        let image = await KNSProfileImageCache.shared.image(
            for: descriptor,
            maxPixelSize: KNSProfileImageCache.thumbnailPixelSize(forPointSize: size)
        )
        guard !Task.isCancelled else { return }

        loadedImage = image
        lastLoadedIdentity = image == nil ? nil : descriptor.cacheIdentity
        isLoading = false
    }
}

struct KNSBannerImageView: View {
    let bannerURLString: String?
    var height: CGFloat = 110
    var cornerRadius: CGFloat = 10
    /// Show the whole banner: the full width, at the picture's own proportions (no crop).
    /// `height` is then only the placeholder's while it loads. Shapes outside 1.5:1 to 8:1 are
    /// held to those bounds and shown whole inside them.
    var fitsWidth: Bool = false

    @State private var loadedImage: UIImage?
    @State private var isLoading = false
    @State private var didFail = false
    @State private var lastLoadedIdentity: String?

    var body: some View {
        // Already decoded in memory: shown on this very frame. A Form or List rebuilds its rows
        // on scroll, so without this the banner flashed its placeholder every time one came back.
        let memoryImage = KNSProfileImageDescriptor.from(raw: bannerURLString).flatMap {
            KNSProfileImageCache.memoryImage(for: $0, maxPixelSize: nil)
        }
        Group {
            if let loadedImage = loadedImage ?? memoryImage {
                // The image is an OVERLAY on a fixed-size canvas, never a laid-out child.
                //
                // `.scaledToFill()` scales the image until it covers the frame, which for a wide
                // banner means a rendered width far beyond the screen. As a child it reported that
                // width up the tree, and since the Profile screen is a vertical ScrollView - which
                // sizes its content to the content's own width rather than clamping it - the whole
                // page became as wide as the image. Every sibling using `maxWidth: .infinity` then
                // stretched to match, so the rows and the round launcher buttons grew with it and
                // the page looked zoomed in, clipped on both edges. Uploading one large banner was
                // enough to do it.
                //
                // An overlay is laid out against its base's size and can never change it, so the
                // canvas below is the only thing that decides how much room this takes.
                if fitsWidth {
                    // Same overlay rule; the canvas just takes the picture's proportions, so the
                    // whole banner shows at the full width.
                    Color.clear
                        .aspectRatio(Self.fitRatio(loadedImage), contentMode: .fit)
                        .frame(maxWidth: .infinity)
                        .overlay {
                            Image(uiImage: loadedImage)
                                .resizable()
                                .scaledToFit()
                        }
                        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                } else {
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: height)
                        .overlay {
                            Image(uiImage: loadedImage)
                                .resizable()
                                .scaledToFill()
                        }
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                }
            } else if KNSProfileImageDescriptor.from(raw: bannerURLString) != nil {
                if isLoading || !didFail {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .fill(Color.secondary.opacity(0.15))
                        .frame(height: height)
                        .overlay {
                            ProgressView().scaleEffect(0.8)
                        }
                }
            }
        }
        .task(id: KNSProfileImageDescriptor.from(raw: bannerURLString)?.cacheIdentity) {
            await loadBannerIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .knsProfileImageRefetched)) { note in
            guard let identity = note.object as? String,
                  identity == KNSProfileImageDescriptor.from(raw: bannerURLString)?.cacheIdentity else { return }
            lastLoadedIdentity = nil
            Task { await loadBannerIfNeeded() }
        }
    }

    /// Width / height of the canvas for a fitted banner, held to 1.5...8.
    private static func fitRatio(_ image: UIImage) -> CGFloat {
        guard image.size.height > 0 else { return 3 }
        return min(8, max(1.5, image.size.width / image.size.height))
    }

    @MainActor
    private func loadBannerIfNeeded() async {
        guard let descriptor = KNSProfileImageDescriptor.from(raw: bannerURLString) else {
            loadedImage = nil
            didFail = false
            lastLoadedIdentity = nil
            isLoading = false
            return
        }

        if lastLoadedIdentity == descriptor.cacheIdentity, loadedImage != nil {
            return
        }
        if lastLoadedIdentity != descriptor.cacheIdentity {
            loadedImage = nil
            didFail = false
        }

        isLoading = true
        let image = await KNSProfileImageCache.shared.image(for: descriptor)
        guard !Task.isCancelled else { return }

        loadedImage = image
        didFail = image == nil
        lastLoadedIdentity = image == nil ? nil : descriptor.cacheIdentity
        isLoading = false
    }
}

/// A profile banner full screen (owner, 2026-12-01: tapped on a Posts profile): the whole picture
/// on black, the X and the name at the top, as `KNSAvatarFullscreenView`.
struct KNSBannerFullscreenView: View {
    let bannerURLString: String?
    var title: String = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            KNSBannerImageView(bannerURLString: bannerURLString, height: 160, cornerRadius: 0, fitsWidth: true)
                .padding(.horizontal, 12)
        }
        .overlay(alignment: .top) {
            HStack(spacing: 12) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.headline)
                        .foregroundColor(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.18))
                        .clipShape(Circle())
                }
                .accessibilityLabel(Text("Close"))
                Text(verbatim: title)
                    .font(.headline)
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
        }
        // over black whatever the theme: no dark status bar on it in Light (audit 2026-12-10-6 UI2)
        .environment(\.colorScheme, .dark)
        .statusBarHidden(true)
    }
}

struct KNSAvatarFullscreenView: View {
    let avatarURLString: String?
    let fallbackText: String
    var title: String = "Avatar"
    /// Kaspa address behind this avatar, so the placeholder falls back the same way as
    /// everywhere else while/if the KNS image isn't available.
    var contactAddress: String? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var loadedImage: UIImage?
    @State private var isLoading = false
    @State private var showShareSheet = false
    @State private var lastLoadedIdentity: String?

    private var avatarURL: URL? {
        KNSProfileLinkBuilder.websiteURL(from: avatarURLString)
    }

    private var canShare: Bool {
        loadedImage != nil || avatarURL != nil
    }

    private var shareItems: [Any] {
        if let loadedImage {
            return [loadedImage]
        }
        if let avatarURL {
            return [avatarURL]
        }
        return []
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            Group {
                if let loadedImage {
                    Image(uiImage: loadedImage)
                        .resizable()
                        .scaledToFit()
                } else {
                    KNSAvatarView(
                        avatarURLString: avatarURLString,
                        fallbackText: fallbackText,
                        size: 220,
                        contactAddress: contactAddress
                    )
                }
            }
            .padding(20)

            if isLoading && loadedImage == nil {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.1)
            }
        }
        .overlay(alignment: .top) {
            HStack(spacing: 12) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.headline)
                        .foregroundColor(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.18))
                        .clipShape(Circle())
                }
                .accessibilityLabel(AppLocalization.string("Close"))  // (audit 2026-12-10-3 L11)

                Text(title)
                    .font(.headline)
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    showShareSheet = true
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.headline)
                        .foregroundColor(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.18))
                        .clipShape(Circle())
                }
                .accessibilityLabel(AppLocalization.string("Share"))
                .disabled(!canShare)
                .opacity(canShare ? 1 : 0.45)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
        }
        // over black whatever the theme (audit 2026-12-10-6 UI2)
        .environment(\.colorScheme, .dark)
        .statusBarHidden(true)
        .task(id: avatarURL?.absoluteString) {
            await loadRemoteAvatarIfNeeded()
        }
        .sheet(isPresented: $showShareSheet) {
            if shareItems.isEmpty {
                EmptyView()
            } else {
                KNSAvatarShareSheet(activityItems: shareItems)
            }
        }
    }

    @MainActor
    private func loadRemoteAvatarIfNeeded() async {
        // The same picture the small avatar was showing: your Contacts photo comes first.
        if let assigned = AddressBookManager.shared.photo(for: contactAddress) {
            loadedImage = assigned
            lastLoadedIdentity = nil
            isLoading = false
            return
        }
        guard let descriptor = KNSProfileImageDescriptor.from(raw: avatarURLString) else {
            loadedImage = nil
            lastLoadedIdentity = nil
            isLoading = false
            return
        }

        if lastLoadedIdentity == descriptor.cacheIdentity, loadedImage != nil {
            return
        }

        if lastLoadedIdentity != descriptor.cacheIdentity {
            loadedImage = nil
        }

        isLoading = true
        let image = await KNSProfileImageCache.shared.image(for: descriptor)
        guard !Task.isCancelled else { return }

        loadedImage = image
        lastLoadedIdentity = image == nil ? nil : descriptor.cacheIdentity
        isLoading = false
    }
}

private struct KNSProfileImageDescriptor {
    let requestURL: URL
    let cacheIdentity: String
    let fileName: String

    private static let ignoredQueryKeys: Set<String> = [
        "expires",
        "expiration",
        "exp",
        "sig",
        "signature",
        "token",
        "x-amz-algorithm",
        "x-amz-credential",
        "x-amz-date",
        "x-amz-expires",
        "x-amz-security-token",
        "x-amz-signature",
        "x-amz-signedheaders"
    ]

    private final class Box: NSObject {
        let value: KNSProfileImageDescriptor?
        init(_ value: KNSProfileImageDescriptor?) { self.value = value }
    }

    /// Every avatar asks on every redraw, and building one parses the URL and hashes it: the
    /// answer per raw string is kept.
    private static let parsed: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 1_024
        return cache
    }()

    static func from(raw: String?) -> KNSProfileImageDescriptor? {
        guard let raw, !raw.isEmpty else { return nil }
        if let hit = parsed.object(forKey: raw as NSString) { return hit.value }
        let descriptor = KNSProfileLinkBuilder.websiteURL(from: raw).flatMap { from(url: $0) }
        parsed.setObject(Box(descriptor), forKey: raw as NSString)
        return descriptor
    }

    static func from(url: URL) -> KNSProfileImageDescriptor? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let host = components.host?.lowercased() ?? ""
        let path = normalizedPath(from: components.percentEncodedPath)
        var identityParts = ["host=\(host)", "path=\(path)"]

        let queryPairs = (components.queryItems ?? [])
            .compactMap { item -> String? in
                let key = item.name.lowercased()
                guard !ignoredQueryKeys.contains(key),
                      let value = item.value?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !value.isEmpty else {
                    return nil
                }
                return "\(key)=\(value)"
            }
            .sorted()
        if !queryPairs.isEmpty {
            identityParts.append("query=\(queryPairs.joined(separator: "&"))")
        }

        let identity = identityParts.joined(separator: "|")
        let fileName = "\(sha256Hex(identity)).bin"
        return KNSProfileImageDescriptor(
            requestURL: url,
            cacheIdentity: identity,
            fileName: fileName
        )
    }

    private static func normalizedPath(from rawPath: String) -> String {
        var value = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            value = "/"
        }
        while value.count > 1, value.hasSuffix("/") {
            value.removeLast()
        }
        return value
    }
}

/// The one thing outside this file needs from the image cache: a way to say "the files are gone".
///
/// A seam rather than making the actor itself internal - its methods take
/// `KNSProfileImageDescriptor`, which is private, and an internal method cannot expose a private
/// type. Widening both to satisfy one call would put the whole caching mechanism into the app's
/// API surface for no reason.
enum KNSProfileImageCacheControl {
    /// Call after deleting the image directory (Settings > Storage > Cache). Without it the
    /// in-memory cache and the manifest keep describing files that are gone, so the app shows
    /// avatars that no longer exist on disk until the next launch and never re-downloads them.
    static func resetAfterExternalPurge() async {
        await KNSProfileImageCache.shared.resetAfterExternalPurge()
    }

    /// The hourly profile rescan's look at these pictures (audit 2026-11-25 B17: it used to
    /// download every contact's avatar and banner again each hour). A picture whose link changed
    /// has a new cache identity, so it downloads by itself the next time it shows; one this phone
    /// already holds gets a HEAD with its stored validators, and only a changed one comes down
    /// again and redraws. Returns how many changed.
    @discardableResult
    static func refreshIfChanged(_ urlStrings: [String]) async -> Int {
        var changed = 0
        for raw in Set(urlStrings) {
            guard let descriptor = KNSProfileImageDescriptor.from(raw: raw) else { continue }
            guard await KNSProfileImageCache.shared.refreshIfChanged(descriptor) else { continue }
            changed += 1
            let identity = descriptor.cacheIdentity
            await MainActor.run {
                NotificationCenter.default.post(name: .knsProfileImageRefetched, object: identity)
            }
        }
        return changed
    }
}

extension Notification.Name {
    /// A profile picture was downloaded again (`KNSProfileImageCacheControl.refetch`); the object
    /// is its cache identity.
    static let knsProfileImageRefetched = Notification.Name("KNSProfileImageRefetched")
}

/// The decoded avatars in memory, outside the actor: `NSCache` is thread-safe, and a view
/// reads it synchronously on its first render (`KNSProfileImageCache.memoryImage`), so a row
/// that scrolls back in shows its avatar at once instead of the glyph for a frame.
private enum KNSProfileImageMemory {
    static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 48 * 1024 * 1024
        cache.countLimit = 256
        return cache
    }()

    static func key(for identity: String, maxPixelSize: Int?) -> NSString {
        (identity + (maxPixelSize.map { "|thumb\($0)" } ?? "")) as NSString
    }
}

private actor KNSProfileImageCache {
    static let shared = KNSProfileImageCache()

    /// The decoded image already in memory, synchronously - nil when it has to be loaded.
    static func memoryImage(for descriptor: KNSProfileImageDescriptor, maxPixelSize: Int?) -> UIImage? {
        KNSProfileImageMemory.cache.object(forKey: KNSProfileImageMemory.key(for: descriptor.cacheIdentity, maxPixelSize: maxPixelSize))
    }

    /// See `KNSProfileImageCacheControl.refreshIfChanged`. Nothing for a picture not on disk; a
    /// conditional check (`revalidate`) for one that is, unless it was checked within the last
    /// `rescanRevalidateMinAge`. True when new bytes replaced the old file.
    func refreshIfChanged(_ descriptor: KNSProfileImageDescriptor) async -> Bool {
        await loadManifestIfNeeded()
        let identity = descriptor.cacheIdentity
        guard let entry = manifest[identity],
              Date().timeIntervalSince(entry.lastValidatedAt) >= Self.rescanRevalidateMinAge,
              revalidating.insert(identity).inserted else { return false }
        defer { finishedRevalidating(identity) }
        // The returned image isn't used: whether the file changed is read from the manifest.
        _ = await revalidate(entry: entry, descriptor: descriptor, cachedImage: UIImage(), maxPixelSize: nil)
        return manifest[identity]?.updatedAt != entry.updatedAt
    }

    /// The hourly rescan doesn't check a picture again sooner than this.
    private static let rescanRevalidateMinAge: TimeInterval = 50 * 60

    /// See `KNSProfileImageCacheControl.resetAfterExternalPurge`.
    func resetAfterExternalPurge() {
        memoryCache.removeAllObjects()
        manifest = [:]
        manifestLoaded = false
    }

    private struct ManifestEntry: Codable {
        let fileName: String
        var requestURL: String
        var eTag: String?
        var lastModified: String?
        var contentLength: Int64?
        var contentDigest: String?
        var updatedAt: Date
        var lastValidatedAt: Date
        /// Optional so manifests written before it existed still decode; those entries fall
        /// back to `updatedAt` for eviction ordering until they are next read.
        var lastAccessedAt: Date?
    }

    /// Row avatars (32-56pt) decode at this many pixels on the long edge; the on-disk file
    /// stays full resolution for the banner and the fullscreen viewer, which pass `nil`.
    static let rowThumbnailMaxPixelSize = 160
    static let mediumThumbnailMaxPixelSize = 320

    /// Bucketed rather than exact so a handful of memory-cache variants cover every row size
    /// in the app instead of one per distinct point size. Above the medium bucket the caller
    /// gets the full-resolution decode.
    static func thumbnailPixelSize(forPointSize size: CGFloat) -> Int? {
        if size <= 56 { return rowThumbnailMaxPixelSize }
        if size <= 112 { return mediumThumbnailMaxPixelSize }
        return nil
    }

    private let fileManager = FileManager.default
    private let session: URLSession
    private let imageDirectoryURL: URL
    private let manifestURL: URL
    private var memoryCache: NSCache<NSString, UIImage> { KNSProfileImageMemory.cache }
    /// Identities being revalidated in the background (one HEAD each, not one per row).
    private var revalidating: Set<String> = []
    private let manifestEncoder = JSONEncoder()
    private let manifestDecoder = JSONDecoder()
    /// Avatars and banners are fetched afresh once their copy is this old, so someone's new
    /// picture reaches everyone eventually (the copy on disk keeps showing meanwhile).
    private let revalidationInterval: TimeInterval = 5 * 24 * 60 * 60

    /// Disk budget: once the files described by the manifest pass the high-water mark, the
    /// least-recently-read entries go until the total is back under the low-water mark. Two
    /// marks so one oversized download doesn't trigger a prune on every subsequent write.
    private let diskHighWaterBytes: Int64 = 64 * 1024 * 1024
    private let diskLowWaterBytes: Int64 = 48 * 1024 * 1024
    /// `lastAccessedAt` bumps are batched: rewriting the manifest on every disk read would
    /// turn a scroll through the chat list into a stream of file writes, so a read only
    /// persists when the last write is older than the interval (any other write picks up the
    /// pending bumps for free).
    private var manifestAccessPersistedAt = Date.distantPast
    private let manifestAccessPersistInterval: TimeInterval = 60
    /// The memory cache can't be enumerated, so pruning an identity from disk needs to know
    /// which size variants it may have been cached under.
    private var knownVariantSuffixes: Set<String> = [""]

    private var manifestLoaded = false
    private var manifest: [String: ManifestEntry] = [:]

    /// In-flight downloads keyed by cache identity: many rows showing the same avatar await one
    /// download instead of each firing their own (mirrors `LinkPreviewService.inFlight`). The
    /// tasks are unstructured so a row scrolling away (its `.task` gets cancelled) can't kill a
    /// download other rows are waiting on - the bytes always land in the cache.
    private var inFlightDownloads: [String: Task<UIImage?, Never>] = [:]

    /// Failed downloads retry after a cooldown instead of on every row remount - a dead avatar
    /// URL would otherwise be re-requested on every scroll (negative-cache-with-cooldown, same
    /// pattern as LinkPreviewService's Nextcloud probe failures). Bounded by periodic pruning.
    private var downloadFailureAt: [String: Date] = [:]
    private let downloadFailureCooldown: TimeInterval = 60
    private let maxFailureEntries = 512

    private init() {
        // no cookies and no shared URL cache: a picture's host learns nothing it could tie to the last
        // one (audit 2026-12-10-4 L4). Its own disk cache below keeps the pictures.
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        session = URLSession(configuration: config)

        let base = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        imageDirectoryURL = base.appendingPathComponent("KNSProfileImages", isDirectory: true)
        manifestURL = imageDirectoryURL.appendingPathComponent("manifest_v1.json")
    }

    /// The picture as it's on this phone, with what tells it apart from an earlier one; nothing is
    /// downloaded or checked. `unless`: the version already had, answered without decoding.
    func pictureOnDisk(for descriptor: KNSProfileImageDescriptor, unless known: String?) async -> (version: String, image: UIImage?)? {
        await loadManifestIfNeeded()
        guard let entry = manifest[descriptor.cacheIdentity] else { return nil }
        let version = "\(descriptor.cacheIdentity)|\(Int(entry.updatedAt.timeIntervalSince1970))"
        if version == known { return (version, nil) }
        guard let image = await decodeFromDisk(fileName: entry.fileName, maxPixelSize: Self.mediumThumbnailMaxPixelSize) else { return nil }
        return (version, image)
    }

    /// `maxPixelSize` selects a decode variant, not a different file: the bytes on disk are
    /// always the original, and each variant is memory-cached under its own key.
    func image(for descriptor: KNSProfileImageDescriptor, maxPixelSize: Int? = nil) async -> UIImage? {
        let key = memoryKey(for: descriptor.cacheIdentity, maxPixelSize: maxPixelSize)
        if let cached = memoryCache.object(forKey: key) {
            return cached
        }

        await loadManifestIfNeeded()

        if let entry = manifest[descriptor.cacheIdentity],
           let diskImage = await decodeFromDisk(fileName: entry.fileName, maxPixelSize: maxPixelSize) {
            memoryCache.setObject(diskImage, forKey: key, cost: Self.cacheCost(for: diskImage))
            touchAccess(identity: descriptor.cacheIdentity)

            // The picture on disk shows now; checking whether it changed happens behind it. The
            // row used to wait for that request (up to 12 s) before showing anything, every 12 h.
            if shouldRevalidate(entry: entry, descriptor: descriptor),
               revalidating.insert(descriptor.cacheIdentity).inserted {
                Task {
                    _ = await self.revalidate(entry: entry, descriptor: descriptor, cachedImage: diskImage, maxPixelSize: maxPixelSize)
                    self.finishedRevalidating(descriptor.cacheIdentity)
                }
                return diskImage
            }

            if entry.requestURL != descriptor.requestURL.absoluteString {
                var updated = entry
                updated.requestURL = descriptor.requestURL.absoluteString
                updated.lastValidatedAt = Date()
                manifest[descriptor.cacheIdentity] = updated
                persistManifest()
            }
            return diskImage
        }

        return await coalescedDownload(descriptor: descriptor, maxPixelSize: maxPixelSize)
    }

    private func memoryKey(for identity: String, maxPixelSize: Int?) -> NSString {
        knownVariantSuffixes.insert(maxPixelSize.map { "|thumb\($0)" } ?? "")
        return KNSProfileImageMemory.key(for: identity, maxPixelSize: maxPixelSize)
    }

    private func removeMemoryVariants(for identity: String) {
        for suffix in knownVariantSuffixes {
            memoryCache.removeObject(forKey: (identity + suffix) as NSString)
        }
    }

    /// Decoded bitmap bytes - what the image actually occupies - so `totalCostLimit` means
    /// something. The old zero-cost inserts made the 48MB limit a no-op and left only the
    /// count limit doing any work.
    private static func cacheCost(for image: UIImage) -> Int {
        if let cgImage = image.cgImage {
            return cgImage.width * cgImage.height * 4
        }
        let scale = max(1, image.scale)
        return Int(image.size.width * scale * image.size.height * scale * 4)
    }

    /// Records a disk read for LRU pruning; the write to disk is batched (see
    /// `manifestAccessPersistedAt`).
    private func touchAccess(identity: String) {
        guard var entry = manifest[identity] else { return }
        entry.lastAccessedAt = Date()
        manifest[identity] = entry
        if Date().timeIntervalSince(manifestAccessPersistedAt) >= manifestAccessPersistInterval {
            persistManifest()
        }
    }

    /// Cold download path: joins an in-flight download for the same identity when one exists,
    /// respects the failure cooldown, and runs the download detached from the caller's task so
    /// view cancellation (row scrolled offscreen) can't abort it mid-flight.
    private func coalescedDownload(descriptor: KNSProfileImageDescriptor, maxPixelSize: Int?) async -> UIImage? {
        let identity = descriptor.cacheIdentity

        if let existing = inFlightDownloads[identity] {
            // The in-flight task decoded at ITS caller's size; if ours differs, the file is on
            // disk by now, so decode our variant from there rather than hand back the wrong one.
            guard let image = await existing.value else { return nil }
            let key = memoryKey(for: identity, maxPixelSize: maxPixelSize)
            if let cached = memoryCache.object(forKey: key) { return cached }
            if let entry = manifest[identity],
               let variant = imageFromDisk(fileName: entry.fileName, maxPixelSize: maxPixelSize) {
                memoryCache.setObject(variant, forKey: key, cost: Self.cacheCost(for: variant))
                return variant
            }
            return image
        }
        if let failedAt = downloadFailureAt[identity],
           Date().timeIntervalSince(failedAt) < downloadFailureCooldown {
            return nil
        }

        let existingEntry = manifest[identity]
        let task = Task<UIImage?, Never> {
            await self.downloadAndStore(descriptor: descriptor, existingEntry: existingEntry, maxPixelSize: maxPixelSize)
        }
        inFlightDownloads[identity] = task
        let image = await task.value
        inFlightDownloads.removeValue(forKey: identity)

        if image == nil {
            downloadFailureAt[identity] = Date()
            pruneFailureEntriesIfNeeded()
        } else {
            downloadFailureAt.removeValue(forKey: identity)
        }
        return image
    }

    private func pruneFailureEntriesIfNeeded() {
        guard downloadFailureAt.count > maxFailureEntries else { return }
        // Expired cooldowns are dead weight; drop them first, then oldest overflow if needed.
        let now = Date()
        downloadFailureAt = downloadFailureAt.filter {
            now.timeIntervalSince($0.value) < downloadFailureCooldown
        }
        if downloadFailureAt.count > maxFailureEntries {
            let overflow = downloadFailureAt.count - maxFailureEntries
            let oldestKeys = downloadFailureAt.sorted { $0.value < $1.value }.prefix(overflow).map(\.key)
            for key in oldestKeys {
                downloadFailureAt.removeValue(forKey: key)
            }
        }
    }

    /// Every 5 days, whatever the server says about caching: a host that sends no validators
    /// (no ETag / Last-Modified / length) used to be never checked again, so a changed picture
    /// at the same URL stayed old forever.
    private func shouldRevalidate(entry: ManifestEntry, descriptor: KNSProfileImageDescriptor) -> Bool {
        if entry.requestURL != descriptor.requestURL.absoluteString {
            return true
        }
        return Date().timeIntervalSince(entry.lastValidatedAt) >= revalidationInterval
    }

    private func revalidate(
        entry: ManifestEntry,
        descriptor: KNSProfileImageDescriptor,
        cachedImage: UIImage,
        maxPixelSize: Int?
    ) async -> UIImage? {
        // Nothing to compare against: fetch it afresh.
        let hasValidators = entry.eTag != nil || entry.lastModified != nil || entry.contentLength != nil
        guard hasValidators else {
            return await downloadAndStore(descriptor: descriptor, existingEntry: entry, maxPixelSize: maxPixelSize) ?? cachedImage
        }
        var request = URLRequest(url: descriptor.requestURL)
        request.httpMethod = "HEAD"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 12
        if let eTag = entry.eTag {
            request.setValue(eTag, forHTTPHeaderField: "If-None-Match")
        }
        if let lastModified = entry.lastModified {
            request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }

        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return cachedImage
            }

            if http.statusCode == 304 {
                var updated = entry
                updated.requestURL = descriptor.requestURL.absoluteString
                updated.lastValidatedAt = Date()
                manifest[descriptor.cacheIdentity] = updated
                persistManifest()
                return cachedImage
            }

            guard (200...299).contains(http.statusCode) else {
                return cachedImage
            }

            let responseETag = header(named: "ETag", in: http)
            let responseLastModified = header(named: "Last-Modified", in: http)
            let responseLength = contentLength(from: http)
            let validatorsMatch =
                validatorMatches(stored: entry.eTag, received: responseETag) &&
                validatorMatches(stored: entry.lastModified, received: responseLastModified) &&
                validatorMatches(stored: entry.contentLength, received: responseLength)

            if validatorsMatch {
                var updated = entry
                updated.requestURL = descriptor.requestURL.absoluteString
                updated.eTag = responseETag ?? entry.eTag
                updated.lastModified = responseLastModified ?? entry.lastModified
                updated.contentLength = responseLength ?? entry.contentLength
                updated.lastValidatedAt = Date()
                manifest[descriptor.cacheIdentity] = updated
                persistManifest()
                return cachedImage
            }
        } catch {
            return cachedImage
        }

        return await downloadAndStore(descriptor: descriptor, existingEntry: entry, maxPixelSize: maxPixelSize) ?? cachedImage
    }

    private func downloadAndStore(
        descriptor: KNSProfileImageDescriptor,
        existingEntry: ManifestEntry?,
        maxPixelSize: Int?
    ) async -> UIImage? {
        var request = URLRequest(url: descriptor.requestURL)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        if let eTag = existingEntry?.eTag {
            request.setValue(eTag, forHTTPHeaderField: "If-None-Match")
        }
        if let lastModified = existingEntry?.lastModified {
            request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }

        do {
            // The URL is whatever the profile's owner set, so the size is theirs too.
            // On the loader's own session, the reader set as the task's delegate: no new session
            // (and TLS handshake) per picture (audit 2026-12-10-2 M11).
            let reader = CappedResponseReader(limit: Self.maxDownloadBytes, onOverflow: .fail)
            let (data, response) = try await reader.read(request, using: session)
            guard let http = response as? HTTPURLResponse else {
                return nil
            }

            if http.statusCode == 304,
               let existingEntry,
               let cached = imageFromDisk(fileName: existingEntry.fileName, maxPixelSize: maxPixelSize) {
                var updated = existingEntry
                updated.requestURL = descriptor.requestURL.absoluteString
                updated.lastValidatedAt = Date()
                updated.lastAccessedAt = Date()
                manifest[descriptor.cacheIdentity] = updated
                persistManifest()
                memoryCache.setObject(
                    cached,
                    forKey: memoryKey(for: descriptor.cacheIdentity, maxPixelSize: maxPixelSize),
                    cost: Self.cacheCost(for: cached)
                )
                return cached
            }

            guard (200...299).contains(http.statusCode),
                  let image = Self.decodeImage(data, maxPixelSize: maxPixelSize) else {
                return nil
            }

            try ensureDirectory()
            let fileURL = imageDirectoryURL.appendingPathComponent(descriptor.fileName, isDirectory: false)
            try data.write(to: fileURL, options: .atomic)

            if let existingEntry, existingEntry.fileName != descriptor.fileName {
                let oldFile = imageDirectoryURL.appendingPathComponent(existingEntry.fileName, isDirectory: false)
                try? fileManager.removeItem(at: oldFile)
            }

            // A fresh download is the previous variants' expiry: they were decoded from the
            // bytes just overwritten.
            removeMemoryVariants(for: descriptor.cacheIdentity)

            let entry = ManifestEntry(
                fileName: descriptor.fileName,
                requestURL: descriptor.requestURL.absoluteString,
                eTag: header(named: "ETag", in: http),
                lastModified: header(named: "Last-Modified", in: http),
                contentLength: Int64(data.count),
                contentDigest: sha256Hex(data),
                updatedAt: Date(),
                lastValidatedAt: Date(),
                lastAccessedAt: Date()
            )
            manifest[descriptor.cacheIdentity] = entry
            pruneDiskIfNeeded()
            persistManifest()

            memoryCache.setObject(
                image,
                forKey: memoryKey(for: descriptor.cacheIdentity, maxPixelSize: maxPixelSize),
                cost: Self.cacheCost(for: image)
            )
            return image
        } catch {
            return nil
        }
    }

    /// LRU prune of the on-disk store, run after every write (on this actor, never the main
    /// thread). Nothing pruned this directory before: every avatar ever shown stayed in Caches
    /// until the user cleared it by hand in Settings > Storage.
    private func pruneDiskIfNeeded() {
        var total = manifest.values.reduce(Int64(0)) { $0 + diskSize(of: $1) }
        guard total > diskHighWaterBytes else { return }

        let leastRecentFirst = manifest.sorted { lhs, rhs in
            (lhs.value.lastAccessedAt ?? lhs.value.updatedAt) < (rhs.value.lastAccessedAt ?? rhs.value.updatedAt)
        }
        for (identity, entry) in leastRecentFirst {
            guard total > diskLowWaterBytes else { break }
            // An identity mid-download is about to be rewritten; skipping it avoids deleting a
            // file another caller is decoding from.
            guard inFlightDownloads[identity] == nil else { continue }
            let fileURL = imageDirectoryURL.appendingPathComponent(entry.fileName, isDirectory: false)
            try? fileManager.removeItem(at: fileURL)
            manifest.removeValue(forKey: identity)
            removeMemoryVariants(for: identity)
            total -= diskSize(of: entry)
        }
    }

    private func diskSize(of entry: ManifestEntry) -> Int64 {
        if let length = entry.contentLength { return length }
        let fileURL = imageDirectoryURL.appendingPathComponent(entry.fileName, isDirectory: false)
        let attributes = try? fileManager.attributesOfItem(atPath: fileURL.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// A profile picture or banner is never drawn larger than the screen.
    private static let maxDecodedPixelSize = 2_048
    /// The most a profile picture or banner downloads: past this it's not one.
    private static let maxDownloadBytes = 10_000_000

    /// An ImageIO thumbnail, which decodes straight to the target size instead of materialising
    /// the full bitmap and scaling it (same approach as `MessageBubbleView`'s photo thumbnails).
    /// Nil `maxPixelSize` is the full-size image, still held to `maxDecodedPixelSize`.
    private static func decodeImage(_ data: Data, maxPixelSize: Int?) -> UIImage? {
        ImageDownsampler.image(from: data, maxPixelSize: maxPixelSize ?? maxDecodedPixelSize)
    }

    private func loadManifestIfNeeded() async {
        guard !manifestLoaded else { return }
        manifestLoaded = true

        do {
            try ensureDirectory()
            let data = try Data(contentsOf: manifestURL)
            let decoded = try manifestDecoder.decode([String: ManifestEntry].self, from: data)

            var cleaned = decoded
            for (identity, entry) in decoded {
                let fileURL = imageDirectoryURL.appendingPathComponent(entry.fileName, isDirectory: false)
                if !fileManager.fileExists(atPath: fileURL.path) {
                    cleaned.removeValue(forKey: identity)
                }
            }
            manifest = cleaned
            if cleaned.count != decoded.count {
                persistManifest()
            }
        } catch {
            manifest = [:]
        }
    }

    private func persistManifest() {
        do {
            try ensureDirectory()
            let data = try manifestEncoder.encode(manifest)
            try data.write(to: manifestURL, options: .atomic)
            manifestAccessPersistedAt = Date()
        } catch {
            // Best-effort cache persistence.
        }
    }

    private func finishedRevalidating(_ identity: String) {
        revalidating.remove(identity)
    }

    /// Reads and decodes off the actor (a nonisolated async function runs on the shared pool),
    /// so a screen of avatars decodes side by side instead of one after another.
    private nonisolated func decodeFromDisk(fileName: String, maxPixelSize: Int?) async -> UIImage? {
        imageFromDisk(fileName: fileName, maxPixelSize: maxPixelSize)
    }

    private nonisolated func imageFromDisk(fileName: String, maxPixelSize: Int?) -> UIImage? {
        let fileURL = imageDirectoryURL.appendingPathComponent(fileName, isDirectory: false)
        guard let data = try? Data(contentsOf: fileURL),
              let image = Self.decodeImage(data, maxPixelSize: maxPixelSize) else {
            return nil
        }
        return image
    }

    private func ensureDirectory() throws {
        if !fileManager.fileExists(atPath: imageDirectoryURL.path) {
            try fileManager.createDirectory(at: imageDirectoryURL, withIntermediateDirectories: true)
        }
    }

    private func header(named name: String, in response: HTTPURLResponse) -> String? {
        for (key, value) in response.allHeaderFields {
            guard let keyString = (key as? String)?.lowercased(),
                  keyString == name.lowercased(),
                  let valueString = value as? String else {
                continue
            }
            let trimmed = valueString.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    private func contentLength(from response: HTTPURLResponse) -> Int64? {
        if let value = header(named: "Content-Length", in: response),
           let parsed = Int64(value),
           parsed >= 0 {
            return parsed
        }
        return nil
    }

    private func validatorMatches<T: Equatable>(stored: T?, received: T?) -> Bool {
        guard let received else {
            return true
        }
        guard let stored else {
            return false
        }
        return stored == received
    }
}

private func sha256Hex(_ text: String) -> String {
    sha256Hex(Data(text.utf8))
}

private func sha256Hex(_ data: Data) -> String {
    let digest = SHA256.hash(data: data)
    return digest.map { String(format: "%02x", $0) }.joined()
}

private struct KNSAvatarShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

enum KNSProfileLinkBuilder {
    static func websiteURL(from raw: String?) -> URL? {
        guard let value = normalizedValue(raw) else { return nil }
        if let url = URL(string: value), let scheme = url.scheme?.lowercased() {
            // A profile field is anyone's text: only a web link becomes tappable. Any other
            // scheme (shortcuts://, a wallet's deep link) would run on one tap.
            return (scheme == "http" || scheme == "https") ? url : nil
        }
        return URL(string: "https://\(value)")
    }

    private static func normalizedValue(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - Dock avatar

/// Your own avatar, drawn small and round for the dock's Profile tab (owner's call, 2026-11-21:
/// "have it actually show your avatar"). It picks the same picture the Profile screen shows
/// (`KNSAvatarView`): the photo you gave your own address in Contacts, else your `.kachat` avatar
/// (testnet) or KNS avatar. nil until there is one, and the dock keeps the person glyph.
///
/// Its own object so the root TabView only redraws when the finished picture changes, not on
/// every KNS, `.kachat` or address book update.
@MainActor
final class DockAvatar: ObservableObject {
    static let shared = DockAvatar()

    /// Ready for a tab item: round, dock-sized, drawn as is (not tinted like a template).
    @Published private(set) var image: UIImage?

    /// The tab bar draws its icons at about 25 points.
    private static let side: CGFloat = 26

    /// Names the picture in `image` (nil with no picture): the dock's composite is cached by it.
    private(set) var shownKey: String?
    private var loadTask: Task<Void, Never>?
    /// The key `loadTask` is loading: any other shown stops it (audit 2026-12-10-5 L3).
    private var loadingKey: String?
    private var cancellables = Set<AnyCancellable>()

    private init() {
        // Anything that can change which picture is yours. Coalesced: these fire in bursts
        // during a sync, and working it out again is cheap but not free.
        Publishers.MergeMany(
            WalletManager.shared.$currentWallet.map { _ in () }.eraseToAnyPublisher(),
            KachatNamesRegistry.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            KachatSocialImageResolver.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            AddressBookManager.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: .knsProfileImageRefetched).map { _ in () }.eraseToAnyPublisher()
        )
        .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
        .sink { [weak self] in self?.refresh() }
        .store(in: &cancellables)
        refresh()
    }

    private func refresh() {
        guard let address = WalletManager.shared.currentWallet?.publicAddress, !address.isEmpty else {
            show(nil, key: nil)
            return
        }
        // your own photo for your address in Contacts wins, as on the Profile screen
        if let assigned = AddressBookManager.shared.photo(for: address) {
            // the photo's version, not its object address, which a new photo can reuse
            // (audit 2026-11-24 #29)
            let key = "assigned:\(address):\(AddressBookManager.shared.photoVersion)"
            guard key != shownKey else { return }
            show(Self.dockIcon(from: assigned), key: key)
            rememberForSignIn(assigned)
            return
        }
        let raw: String?
        if KachatNamesService.isEnabled {
            let link = KachatNamesRegistry.shared.cachedIdentity(for: address)?.profile?.avatar
            raw = KachatSocialImageResolver.shared.profile(for: link, address: address)?.avatar
        } else {
            raw = nil
        }
        guard let descriptor = KNSProfileImageDescriptor.from(raw: raw) else {
            show(nil, key: nil)
            // the profile is known and has no picture: the sign-in screen's copy goes too (not
            // while the profile is still loading, which also reads as no picture)
            if KachatNamesService.isEnabled, KachatNamesRegistry.shared.cachedIdentity(for: address) != nil,
               let publicKey = WalletManager.shared.currentWallet?.publicKey {
                SavedAccountAvatars.shared.remove(publicKey: publicKey)
            }
            return
        }
        let key = descriptor.cacheIdentity
        guard key != shownKey else { return }
        let pixels = KNSProfileImageCache.thumbnailPixelSize(forPointSize: Self.side)
        if let cached = KNSProfileImageCache.memoryImage(for: descriptor, maxPixelSize: pixels) {
            show(Self.dockIcon(from: cached), key: key)
            rememberForSignIn(descriptor: descriptor)
            return
        }
        // The account it's for, checked again when it answers: a load that outlives a switch never shows (or saves for
        // the sign-in screen) A's picture as B's (audit 2026-12-10-5 L3).
        let publicKey = WalletManager.shared.currentWallet?.publicKey
        loadTask?.cancel()
        loadingKey = key
        loadTask = Task { [weak self] in
            let loaded = await KNSProfileImageCache.shared.image(for: descriptor, maxPixelSize: pixels)
            guard !Task.isCancelled, let self, let loaded,
                  WalletManager.shared.currentWallet?.publicAddress == address,
                  WalletManager.shared.currentWallet?.publicKey == publicKey else { return }
            self.show(Self.dockIcon(from: loaded), key: key)
            self.rememberForSignIn(descriptor: descriptor)
        }
    }

    /// Keeps the signed-in account's picture for the sign-in screen and the account switcher
    /// (`SavedAccountAvatars`), at a size those rows can use.
    private func rememberForSignIn(_ image: UIImage) {
        guard let publicKey = WalletManager.shared.currentWallet?.publicKey else { return }
        SavedAccountAvatars.shared.save(image, publicKey: publicKey)
    }

    private func rememberForSignIn(descriptor: KNSProfileImageDescriptor) {
        guard let publicKey = WalletManager.shared.currentWallet?.publicKey else { return }
        Task { [weak self] in
            let pixels = KNSProfileImageCache.thumbnailPixelSize(forPointSize: 48)
            guard let large = await KNSProfileImageCache.shared.image(for: descriptor, maxPixelSize: pixels),
                  self != nil, WalletManager.shared.currentWallet?.publicKey == publicKey else { return }
            SavedAccountAvatars.shared.save(large, publicKey: publicKey)
        }
    }

    private func show(_ newImage: UIImage?, key: String?) {
        // any other picture (none, another account's, a new photo) stops a load still under way (audit 2026-12-10-5 L3)
        if key == nil || key != loadingKey {
            loadTask?.cancel()
            loadTask = nil
            loadingKey = nil
        }
        // Only a real change publishes: with no avatar every identity batch, avatar or Address
        // Book change set `nil` again and redrew the whole TabView (audit 2026-11-24 #25).
        guard key != shownKey else { return }
        shownKey = key
        image = newImage
    }

    /// The picture cropped to a circle at the dock's size, as an original-colour image (a tab
    /// item otherwise draws it as a one-colour template).
    private static func dockIcon(from source: UIImage) -> UIImage {
        let size = CGSize(width: side, height: side)
        let rendered = UIGraphicsImageRenderer(size: size).image { _ in
            let rect = CGRect(origin: .zero, size: size)
            UIBezierPath(ovalIn: rect).addClip()
            // fill the circle, cropping the longer side
            let scale = max(side / max(source.size.width, 1), side / max(source.size.height, 1))
            let w = source.size.width * scale, h = source.size.height * scale
            source.draw(in: CGRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h))
        }
        return rendered.withRenderingMode(.alwaysOriginal)
    }
}

/// Keeps `SenderPictures` (the App Group, for the notification extension) as the app shows people: the photo you
/// gave them, else the avatar they set, else the one carried in the chat backup. Contacts, group members and
/// everyone whose .kachat name K has seen. Only what this phone already holds: nothing is looked up or downloaded.
@MainActor
final class SenderPictureSync {
    static let shared = SenderPictureSync()

    private var cancellable: AnyCancellable?
    private var running: Task<Void, Never>?
    private var againAfter = false
    /// What each written picture was, by file name, for the account in `account`. A photo you gave someone is
    /// written again once per run.
    private var versions: [String: String] = [:]
    private var account: String?
    private static let maxPeople = 1_000

    private enum Source {
        /// Decoded only once its version is known to differ (audit 2026-12-10-2 L10).
        case image(version: String, load: () -> UIImage?)
        case remote(KNSProfileImageDescriptor)
        /// Known to have none: an old picture goes.
        case noPicture
    }

    /// From then on: some seconds after anything that can change a picture, and when K leaves the screen.
    func start() {
        guard cancellable == nil else { return }
        cancellable = Publishers.MergeMany(
            Just(()).eraseToAnyPublisher(),
            WalletManager.shared.$currentWallet.map { _ in () }.eraseToAnyPublisher(),
            IdentityChangeTicker.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            // Only who they are and their backup photo: every message batch republishes the contacts
            // (`lastMessageAt`), which used to set off a run each time (audit 2026-12-10-2 L10).
            ContactsManager.shared.$contacts.map(Self.contactsSignature).removeDuplicates()
                .map { _ in () }.eraseToAnyPublisher(),
            GroupChatService.shared.$groups.map(Self.groupsSignature).removeDuplicates()
                .map { _ in () }.eraseToAnyPublisher()
        )
        .debounce(for: .seconds(5), scheduler: DispatchQueue.main)
        .sink { [weak self] _ in self?.syncNow() }
    }

    /// What in the contacts can change a written picture: each address and its backup photo.
    private nonisolated static func contactsSignature(_ contacts: [Contact]) -> Int {
        var hasher = Hasher()
        for contact in contacts {
            hasher.combine(contact.address.lowercased())
            if let photo = contact.backupPhoto {
                hasher.combine(photo.utf8.count)
                hasher.combine(photo.suffix(32))
            } else {
                hasher.combine(-1)
            }
        }
        return hasher.finalize()
    }

    /// Who is in the groups.
    private nonisolated static func groupsSignature(_ groups: [GroupChat]) -> Int {
        var hasher = Hasher()
        for group in groups {
            for member in group.members { hasher.combine(member.address.lowercased()) }
            hasher.combine(0)
        }
        return hasher.finalize()
    }

    /// One person's picture for a banner K posts itself: as the app shows it now, else as last written.
    func picture(of address: String) async -> Data? {
        switch source(for: address) {
        case .image(_, let load):
            if let image = load() { return SenderPictures.prepared(image) }
        case .remote(let descriptor):
            if let found = await KNSProfileImageCache.shared.pictureOnDisk(for: descriptor, unless: nil)?.image {
                return SenderPictures.prepared(found)
            }
        case .noPicture, nil:
            break
        }
        return SenderPictures.data(for: address, account: WalletManager.shared.currentWallet?.publicAddress)
    }

    func syncNow() {
        guard running == nil else { againAfter = true; return }
        running = Task { [weak self] in
            await self?.sync()
            guard let self else { return }
            self.running = nil
            if self.againAfter {
                self.againAfter = false
                self.syncNow()
            }
        }
    }

    private func sync() async {
        guard let wallet = WalletManager.shared.currentWallet?.publicAddress, !wallet.isEmpty,
              let folder = SenderPictures.folder(account: wallet) else { return }
        let index = folder.appendingPathComponent("index.json")
        if account != wallet {
            account = wallet
            versions = (try? Data(contentsOf: index)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
            // whose photo changed while another run wrote them isn't known from here
            versions = versions.mapValues { $0.hasPrefix("own:") ? "own:before" : $0 }
        }
        let before = versions
        var people: [String] = []
        var seen: Set<String> = [wallet.lowercased()]
        let known = ContactsManager.shared.contacts.map(\.address)
            + GroupChatService.shared.groups.flatMap { $0.members.map(\.address) }
            + KachatNamesRegistry.shared.knownIdentityNames(limit: 500).keys
        for address in known where people.count < Self.maxPeople && seen.insert(address.lowercased()).inserted {
            people.append(address)
        }
        for (position, address) in people.enumerated() {
            // a long list doesn't hold the main actor in one go
            if position > 0, position.isMultiple(of: 50) { await Task.yield() }
            guard account == wallet, WalletManager.shared.currentWallet?.publicAddress == wallet else { return }
            let name = SenderPictures.fileName(address)
            let url = folder.appendingPathComponent(name)
            switch source(for: address) {
            case nil:
                // a photo you gave them, taken off again
                if versions[name]?.hasPrefix("own:") == true {
                    versions[name] = nil
                    try? FileManager.default.removeItem(at: url)
                }
            case .noPicture:
                // only what was written from one that's gone: `versions` holds every name written,
                // so no file is looked at for the rest (audit 2026-12-10-2 L10)
                if versions.removeValue(forKey: name) != nil {
                    try? FileManager.default.removeItem(at: url)
                }
            case .image(let version, let load):
                guard versions[name] != version, let image = load() else { continue }
                if await Self.write(image, to: url) { versions[name] = version }
            case .remote(let descriptor):
                guard let found = await KNSProfileImageCache.shared.pictureOnDisk(for: descriptor, unless: versions[name]),
                      let image = found.image else { continue }
                if await Self.write(image, to: url) { versions[name] = found.version }
            }
        }
        guard account == wallet else { return }
        // people no longer in chats, groups or names
        if people.count < Self.maxPeople {
            let kept = Set(people.map(SenderPictures.fileName)).union(["index.json"])
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !kept.contains(name) {
                versions[name] = nil
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
        }
        guard versions != before, let data = try? JSONEncoder().encode(versions) else { return }
        try? data.write(to: index, options: .atomic)
    }

    /// Delete Account: its pictures go, and are written again if it comes back.
    func forget(wallet: String) {
        if account?.lowercased() == wallet.lowercased() {
            account = nil
            versions = [:]
        }
        if let folder = SenderPictures.folder(account: wallet) { try? FileManager.default.removeItem(at: folder) }
    }

    /// nil: not known yet, so what was written stays.
    private func source(for address: String) -> Source? {
        if let photo = AddressBookManager.shared.photo(for: address) {
            return .image(version: "own:\(AddressBookManager.shared.photoVersion)", load: { photo })
        }
        if let bot = KaChatBot.bot(for: address) {
            let symbol = bot.systemImage
            return .image(version: "own:bot:\(symbol)", load: { SenderPictures.symbol(symbol) })
        }
        let identity = KachatNamesRegistry.shared.cachedIdentityWithoutLookup(for: address)
        // no address passed: the answer already saved, never a lookup
        let avatar = KachatSocialImageResolver.shared.profile(for: identity?.profile?.avatar, address: nil)?.avatar
        if let descriptor = KNSProfileImageDescriptor.from(raw: avatar) { return .remote(descriptor) }
        if let base64 = ContactsManager.shared.getContact(byAddress: address)?.backupPhoto, !base64.isEmpty {
            // The version (the decoded size) is worked out from the text; the photo is decoded only
            // when it has to be written (audit 2026-12-10-2 L10).
            let length = base64.utf8.count
            guard length.isMultiple(of: 4) else { return nil }
            let padding = base64.hasSuffix("==") ? 2 : (base64.hasSuffix("=") ? 1 : 0)
            return .image(version: "own:backup:\(length / 4 * 3 - padding)", load: {
                Data(base64Encoded: base64).flatMap(UIImage.init(data:))
            })
        }
        guard let identity, identity.profile?.avatar?.isEmpty ?? true else { return nil }
        return .noPicture
    }

    private nonisolated static func write(_ image: UIImage, to url: URL) async -> Bool {
        guard let data = SenderPictures.prepared(image) else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // read with the phone locked, as a message comes in
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            AppLog.log("[SenderPictures] write failed: %@", error.localizedDescription)
            return false
        }
    }
}

/// Inside Posts (owner, 2026-11-30, as K Android build 13): every author's avatar may be looked
/// up, not only yours, your contacts', your chats' and profiles you opened. Platforms (X, GitHub
/// and the rest) then see the viewer's IP for each author whose avatar loads; the owner accepted
/// that. Outside Posts the gate stays, though a picture already saved shows.
private struct AvatarLooksUpAnyoneKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var avatarLooksUpAnyone: Bool {
        get { self[AvatarLooksUpAnyoneKey.self] }
        set { self[AvatarLooksUpAnyoneKey.self] = newValue }
    }
}
