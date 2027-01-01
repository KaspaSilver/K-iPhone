import SwiftUI
import UIKit
import AVKit
import PDFKit

/// Rich link-preview card shown below a chat bubble's text when the message contains a link -
/// mirrors iMessage. Renders nothing while the fetch is in flight and nothing if no preview data
/// was found and no [fallbackText] was given, rather than a placeholder that could flash or look
/// broken. Used by 1:1 (`MessageBubbleView`) and group (`GroupChatDetailView`) bubbles.
struct LinkPreviewCardView: View {
    let url: URL
    /// The owning message's transaction id, for the "View in Explorer" long-press action -
    /// matches every other bubble type's identical action (`MessageBubbleView`'s
    /// `settingsViewModel.settings.kaspaExplorer.txURL(for:)` call sites).
    let txId: String
    /// Non-nil only when this card is standing in for the *entire* message (nothing but a bare
    /// link, no separate text bubble shown alongside it) - shown as a plain tappable-link bubble
    /// if the fetch finds no preview data, so the message doesn't render as nothing at all. Nil
    /// when used alongside a real text bubble, where showing nothing on failure is correct since
    /// the message's own text is already visible.
    var fallbackText: String?
    /// Enters the chat's message multi-select mode with this message pre-selected - nil disables
    /// the "Select" context-menu action entirely, matching every other bubble type's convention.
    var onSelect: (() -> Void)?
    /// Double-tapping the preview card opens the owning message's quick-reaction menu (reactions +
    /// reply), exactly like double-tapping a normal message bubble. Nil disables it. A single tap
    /// shows the link's choices, as holding it does (audit 2026-12-06 M9).
    var onDoubleTap: (() -> Void)?
    /// Reply among the card's choices, as a link's choices have it in a text bubble. Nil leaves it out.
    var onReply: (() -> Void)?
    /// Whether the owning message is ours - only the inline voice-note bubble cares (it takes
    /// the sent/received bubble colours like an on-chain voice note); the cards are neutral.
    var isOutgoing: Bool = false
    /// Whether the preview fetch may start on render. True (the default) for accepted 1:1
    /// contacts and for group chats (members chose each other); false for non-accepted senders,
    /// where the card renders as a
    /// "Tap to load preview" placeholder and only fetches - and therefore only touches the
    /// link's server - when the user explicitly taps it. A URL that already resolved this
    /// session shows its cached result either way, since no new fetch is involved.
    var autoFetch: Bool = true
    /// The 1:1 photos rule (`ContactsManager.photosUnlockDate`): a card can show the linked
    /// site's picture, or the shared photo itself, so until that unlocks nothing is fetched and
    /// the card is the same tile a hidden photo gets.
    var photosBlocked: Bool = false
    var blockedSenderName: String = ""
    /// KaPost: the card fills the post's column, as on X, instead of a chat bubble's 260 pt
    /// (owner, 2026-11-25: the card sat short of the edge on an opened post).
    var fillsWidth: Bool = false

    @State private var preview: LinkPreviewData?
    @State private var hasFinishedLoading: Bool
    /// The link `preview` is of: an edit can change the link of a card already drawn (audit 2026-12-31-2 M2).
    @State private var loadedURL: URL
    private var isLoaded: Bool { hasFinishedLoading && loadedURL == url }
    /// Set when the user taps the tap-to-load placeholder of a non-`autoFetch` card - flips the
    /// `.task(id:)` below so the gated fetch runs exactly once, on demand.
    @State private var loadRequested = false
    /// Tapped open while the 1:1 photos rule holds it (`HeldPhotoReveals`).
    @State private var revealedHeld = false
    private var photoHeld: Bool {
        photosBlocked && !revealedHeld && !HeldPhotoReveals.isRevealed(txId)
    }
    /// Non-nil while the full-screen Nextcloud media viewer is up (tap on a Nextcloud card).
    @State private var nextcloudViewerTarget: NextcloudViewerTarget?
    /// Set by a tap on a link card: its choices lift, as a hold's do, instead of the link opening
    /// straight away (the owner's rule, audit 2026-12-06 M9).
    @State private var linkMenuURL: URL?
    /// Chats show a link's choices on a tap (owner, 2026-12-06); Posts open it, as the feed always has.
    var tapShowsChoices = true
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var settingsViewModel: SettingsViewModel

    init(url: URL, txId: String, fallbackText: String? = nil, onSelect: (() -> Void)? = nil, onDoubleTap: (() -> Void)? = nil, onReply: (() -> Void)? = nil, isOutgoing: Bool = false, autoFetch: Bool = true, photosBlocked: Bool = false, blockedSenderName: String = "", fillsWidth: Bool = false, tapShowsChoices: Bool = true) {
        self.fillsWidth = fillsWidth
        self.tapShowsChoices = tapShowsChoices
        self.onReply = onReply
        self.url = url
        self.txId = txId
        self.fallbackText = fallbackText
        self.onSelect = onSelect
        self.onDoubleTap = onDoubleTap
        self.isOutgoing = isOutgoing
        // Low Data Mode: a tap loads it (audit 2026-12-26)
        self.autoFetch = autoFetch && !NetworkEpochMonitor.shared.isConstrained
        self.photosBlocked = photosBlocked
        self.blockedSenderName = blockedSenderName
        _loadedURL = State(initialValue: url)
        // If this exact URL was already resolved earlier (e.g. scrolled past once already, or
        // another row with the same link), seed state with the final result immediately instead
        // of starting in the "loading" state and waiting for `.task` to come back - avoids a
        // late height change on rows that are already off in older, scrolled-past history, which
        // is what was breaking pagination scroll-restoration.
        if let cached = LinkPreviewService.shared.cachedResultIfKnown(for: url) {
            _preview = State(initialValue: cached)
            _hasFinishedLoading = State(initialValue: true)
        } else {
            _preview = State(initialValue: nil)
            _hasFinishedLoading = State(initialValue: false)
        }
    }

    private static let videoHosts: Set<String> = ["youtube.com", "www.youtube.com", "youtu.be", "m.youtube.com"]

    private var isVideoLink: Bool {
        guard let host = url.host?.lowercased() else { return false }
        return Self.videoHosts.contains(host)
    }

    var body: some View {
        Group {
            // Always some real, concrete content here (never a bare `EmptyView` from an `if`
            // with no `else`) - a `Group`/container whose content is *entirely* conditional and
            // starts out empty doesn't reliably run an attached `.task` in SwiftUI (confirmed:
            // this exact view stopped fetching once its only content was the conditional
            // `cardBody`, and started again the moment *any* unconditional view - even a plain
            // debug label - was added). `Color.clear` sized to zero keeps a stable, real view
            // identity for `.task` to attach to without taking up any visible space.
            if photoHeld {
                HeldPhotoTile(senderName: blockedSenderName, size: CGSize(width: 220, height: 160)) {
                    HeldPhotoReveals.reveal(txId)
                    revealedHeld = true
                }
            } else if isLoaded, let preview {
                cardBody(preview)
            } else if isLoaded, let fallbackText {
                fallbackBubble(fallbackText)
            } else if !autoFetch && !loadRequested {
                tapToLoadCard
            } else {
                Color.clear
                    .frame(width: 0, height: 0)
            }
        }
        // `loadRequested` is part of the id so tapping the gated placeholder re-runs this task
        // and performs the on-demand fetch (a `.task(id:)` body only re-executes when its id
        // changes).
        .task(id: "\(url.absoluteString)|\(loadRequested)|\(photoHeld)") {
            // Already seeded synchronously from the cache in `init` - skip re-running the fetch
            // (which would flip `hasFinishedLoading` false then true again, causing exactly the
            // late height-change flicker this seeding exists to avoid). Non-`autoFetch` cards
            // additionally wait for an explicit tap before fetching anything. Blocked photos
            // fetch nothing until tapped open; that, or the rule lifting, re-runs this (it's in
            // the id).
            if loadedURL != url {
                // another link now: the old one's card, and the tap that loaded it, aren't this one's
                let known = LinkPreviewService.shared.cachedResultIfKnown(for: url)
                preview = known ?? nil
                hasFinishedLoading = known != nil
                loadedURL = url
                if loadRequested { loadRequested = false }
            }
            guard !photoHeld, !hasFinishedLoading, autoFetch || loadRequested else { return }
            let found = await LinkPreviewService.shared.preview(for: url)
            guard loadedURL == url else { return }
            preview = found
            hasFinishedLoading = true
        }
        .fullScreenCover(item: $nextcloudViewerTarget) { target in
            NextcloudMediaViewerView(target: target)
        }
    }

    /// Tapping a Nextcloud media card opens the in-app full-quality viewer (photo zoom /
    /// streaming video) instead of bouncing out to Safari; any other link shows its choices, as
    /// holding it does, and opens only from there (audit 2026-12-06 M9).
    private func handleTap(_ data: LinkPreviewData) {
        if !openViewer(data) {
            if tapShowsChoices { linkMenuURL = url } else { openURL(url) }
        }
    }

    /// The in-app viewer for a Nextcloud photo, video or PDF; false for anything else.
    private func openViewer(_ data: LinkPreviewData) -> Bool {
        guard let kind = data.nextcloudMedia,
              kind != .file, // Office docs & co. have no native renderer — Nextcloud's web viewer does
              let downloadString = data.mediaDownloadURLString,
              let downloadURL = URL(string: downloadString) else { return false }
        nextcloudViewerTarget = NextcloudViewerTarget(kind: kind, downloadURL: downloadURL, shareURL: url, title: data.title ?? "Nextcloud")
        return true
    }

    @ViewBuilder
    private func cardBody(_ data: LinkPreviewData) -> some View {
        // A plain tappable view rather than a Button, so a double-tap can open the quick-reaction
        // menu while a single tap shows the link's choices (audit 2026-12-06 M9). The double-tap
        // (`onDoubleTapIfSet`) is listed first so a double-tap is claimed by that handler instead
        // of also firing the single tap.
        // Matches a normal message bubble's double-tap. Only installed when there is one: a
        // waiting double-tap holds every single tap back about 300 ms.
        if data.nextcloudShareRevoked {
            // The server says this share is gone. Showing the dead URL would leave the sender's
            // server address in the transcript for a link nobody can open, which is the opposite
            // of why they shared through their own cloud - so the row says only that it is gone.
            revokedShareTile
                .onDoubleTapIfSet(onDoubleTap)
                .messageActions { menuActions(hideLink: true) }
        } else if let kind = data.nextcloudMedia, kind == .image || kind == .video {
            // Nextcloud media renders as a bare photo/video bubble (like a sent photo), not a
            // titled link card — the media IS the message. Tap opens the in-app viewer, which is
            // the only way this app renders the share: it never hands the link to a browser.
            nextcloudMediaBubble(data, kind: kind)
                .onDoubleTapIfSet(onDoubleTap)
                .onTapGesture { handleTap(data) }
                .messageActions(cornerRadius: 18, link: $linkMenuURL, linkActions: { _ in menuActions() }) { menuActions() }
        } else if data.nextcloudMedia == .audio,
                  let downloadString = data.mediaDownloadURLString,
                  let downloadURL = URL(string: downloadString) {
            // A voice note sent through Nextcloud plays right here, like an on-chain one -
            // no file card, no separate screen.
            NextcloudAudioBubble(
                downloadURL: downloadURL,
                shareURL: url,
                fileName: data.title ?? "voice.m4a",
                isOutgoing: isOutgoing,
                txId: txId,
                onCopy: nil,
                onReply: nil,
                onSelect: onSelect
            )
            .onDoubleTapIfSet(onDoubleTap)
            .messageActions { menuActions() }
        } else if let kind = data.nextcloudMedia {
            // PDF/other files: an attachment card (icon, filename, type · size). PDF opens the
            // in-app viewer; anything else shows its choices, whose Open Link is Nextcloud's own
            // web viewer, the only thing that can actually render an Office doc.
            nextcloudAttachmentCard(data, kind: kind)
                .onDoubleTapIfSet(onDoubleTap)
                .onTapGesture { handleTap(data) }
                .messageActions(link: $linkMenuURL, linkActions: { _ in
                    menuActions(open: { if !openViewer(data) { openURL(url) } })
                }) {
                    menuActions(open: { if !openViewer(data) { openURL(url) } })
                }
        } else {
            cardContent(data)
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .onDoubleTapIfSet(onDoubleTap)
                .onTapGesture { handleTap(data) }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .frame(maxWidth: fillsWidth ? .infinity : 260, alignment: .leading)
                .messageActions(cornerRadius: 14, link: $linkMenuURL, linkActions: { _ in
                    menuActions(open: { openURL(url) })
                }) {
                    menuActions(open: { openURL(url) })
                }
        }
    }

    /// Stand-in for a Nextcloud share the server no longer serves. Deliberately carries no URL,
    /// no host and no tap target.
    private var revokedShareTile: some View {
        HStack(spacing: 8) {
            Image(systemName: "eye.slash")
                .foregroundColor(.secondary)
            Text("This file is no longer shared")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
    }

    @ViewBuilder
    private func nextcloudMediaBubble(_ data: LinkPreviewData, kind: NextcloudMediaKind) -> some View {
        ZStack {
            NextcloudPosterImage(
                previewURL: data.imageURLString.flatMap(URL.init(string:)),
                downloadURL: data.mediaDownloadURLString.flatMap(URL.init(string:)),
                kind: kind,
                referer: url
            )
            if kind == .video {
                Image(systemName: "play.circle.fill")
                    .font(.scaled(size: 44))
                    .foregroundStyle(.white, .black.opacity(0.45))
                    .shadow(color: .black.opacity(0.3), radius: 4)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    @ViewBuilder
    private func nextcloudAttachmentCard(_ data: LinkPreviewData, kind: NextcloudMediaKind) -> some View {
        HStack(spacing: 12) {
            Image(systemName: {
                switch kind {
                case .audio: return "waveform.circle.fill"
                case .pdf: return "doc.richtext.fill"
                default: return "doc.fill"
                }
            }())
            .font(.scaled(size: 34))
            .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: 3) {
                Text(data.title ?? "File")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(2)
                Text(attachmentCaption(data, kind: kind))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(12)
        .frame(maxWidth: 260, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.regularMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(KPalette.hairline, lineWidth: 0.8)
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func attachmentCaption(_ data: LinkPreviewData, kind: NextcloudMediaKind) -> String {
        let label: String
        switch kind {
        case .audio: label = "AUDIO"
        case .pdf: label = "PDF"
        default:
            // Show the real extension when we have a filename ("DOCX", "ZIP", …).
            let ext = (data.title as NSString?)?.pathExtension.uppercased() ?? ""
            label = ext.isEmpty ? "FILE" : ext
        }
        if let bytes = data.mediaByteSize, bytes > 0 {
            return "\(label) · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
        }
        return label
    }

    @ViewBuilder
    private func cardContent(_ data: LinkPreviewData) -> some View {
            VStack(alignment: .leading, spacing: 0) {
                if let imageURLString = data.imageURLString, let imageURL = URL(string: imageURLString) {
                    ZStack {
                        // The picture takes the card's width, never its own: a wide image's
                        // natural size pushed the whole post past the screen's edge once the
                        // card could grow (`fillsWidth`).
                        LinkPreviewImageSpace(height: fillsWidth ? 190 : 140, aspect: data.imageAspect)
                            .overlay {
                                LinkPreviewImage(imageURL: imageURL, referer: url)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                            .clipped()

                        if isVideoLink || data.nextcloudMedia == .video {
                            Image(systemName: "play.circle.fill")
                                .font(.scaled(size: 40))
                                .foregroundStyle(.white, .black.opacity(0.45))
                                .shadow(color: .black.opacity(0.3), radius: 4)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    if let title = data.title, !title.isEmpty {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    if let description = data.description, !description.isEmpty {
                        Text(description)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    if let siteName = data.siteName, !siteName.isEmpty {
                        Text(siteName.uppercased())
                            .font(.caption2.weight(.medium))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(10)
                // in a post the card is as wide as the post, never a small box round a short title (owner, 2026-12-25)
                .frame(maxWidth: fillsWidth ? .infinity : nil, alignment: .leading)
            }
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.regularMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(KPalette.hairline, lineWidth: 0.8)
                    )
            )
    }

    @ViewBuilder
    private func fallbackBubble(_ text: String) -> some View {
        Text(text)
            .font(.body)
            .foregroundColor(.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.systemGray5))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .contentShape(RoundedRectangle(cornerRadius: 16))
            .onDoubleTapIfSet(onDoubleTap)
            // its choices, never the link straight away (audit 2026-12-06 M9)
            .onTapGesture { if tapShowsChoices { linkMenuURL = url } else { openURL(url) } }
            .messageActions(link: $linkMenuURL, linkActions: { _ in
                menuActions(open: { openURL(url) })
            }) {
                menuActions(open: { openURL(url) })
            }
    }

    /// Shown instead of an automatic fetch when `autoFetch` is false (non-accepted 1:1 senders):
    /// a neutral card naming the link's host, fetched only on tap. The
    /// long-press menu still offers Copy Link / View in Explorer / Select, so the message stays
    /// fully usable without ever loading the preview.
    @ViewBuilder
    private var tapToLoadCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "link")
                .font(.scaled(size: 20))
                .foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("Tap to load preview")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.primary)
                if let host = url.host {
                    Text(host)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: fillsWidth ? .infinity : 260, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.regularMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(KPalette.hairline, lineWidth: 0.8)
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onDoubleTapIfSet(onDoubleTap)
        .onTapGesture { loadRequested = true }
        .messageActions(cornerRadius: 14) { menuActions(open: { openURL(url) }) }
    }

    /// `hideLink` drops Copy Link, for a share the server says is revoked - the whole point of
    /// that tile is that the URL stops travelling any further.
    ///
    /// Every Nextcloud share hides it, revoked or not, and the menu decides that itself from the
    /// URL rather than trusting each card state to pass the flag. A share link is the address of
    /// someone's photo or file: the preview exists so the recipient can SEE it, and a long-press
    /// that hands them the URL to forward defeats the sender's choice to share it in one place.
    /// The check is a pure URL classification, so it holds for the tap-to-load placeholder too,
    /// before anything about the share has been fetched.
    ///
    /// `open` adds Open Link first: the only way a link card opens since a tap shows these
    /// choices (audit 2026-12-06 M9). Nextcloud photos, videos and voice notes leave it out;
    /// their own tap is the viewer.
    private func menuActions(hideLink: Bool = false, open: (() -> Void)? = nil) -> [MessageAction] {
        var actions: [MessageAction] = []
        if !hideLink, let open {
            actions.append(.openLink(open))
        }
        if !hideLink, LinkPreviewService.nextcloudShareEndpoints(for: url) == nil {
            actions.append(.copyLink { UIPasteboard.general.string = url.absoluteString })
        }
        if let onReply { actions.append(.reply(onReply)) }
        if let explorerURL = settingsViewModel.settings.kaspaExplorer.txURL(for: txId) {
            actions.append(.explorer(explorerURL))
        }
        if let onSelect { actions.append(.select(onSelect)) }
        return actions
    }
}

/// The media-bubble poster: shows the share's actual image at its real aspect ratio (no crop,
/// no text chrome). Load order: the server's small `/preview` thumbnail; if the server can't
/// render one (MOV without ffmpeg), grab a stream frame from the PUBLIC `/download` endpoint
/// for videos, which needs no credentials. An image with no thumbnail stays a placeholder: its
/// original is only fetched when tapped (`NextcloudMediaViewerView`), so an unopened message
/// can't pull 25 MB down just by being on screen.
private struct NextcloudPosterImage: View {
    let previewURL: URL?
    let downloadURL: URL?
    let kind: NextcloudMediaKind
    let referer: URL

    @State private var uiImage: UIImage?
    @State private var finished = false

    var body: some View {
        Group {
            if let uiImage {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 240, maxHeight: 320)
            } else {
                ZStack {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.15))
                        .frame(width: 240, height: 180)
                    if finished {
                        Image(systemName: kind == .video ? "film" : "photo")
                            .font(.title2)
                            .foregroundColor(.secondary)
                    } else {
                        ProgressView()
                    }
                }
            }
        }
        .task(id: previewURL?.absoluteString ?? downloadURL?.absoluteString ?? "") {
            guard !finished, uiImage == nil else { return }
            defer { finished = true }

            if let previewURL,
               let data = await LinkPreviewService.shared.imageData(previewURL, referer: referer),
               let image = await decodedPreviewImage(data, maxPixelSize: 1_024) {
                uiImage = image
                return
            }
            // Nothing more with no tap. A video's poster is the server's preview image above, never a frame AVFoundation reads
            // (it follows any redirect, so a link could reach the reader's own network: audit 2026-12-20 M7); an image's
            // original waits for a tap; attachment-card kinds never mount this poster view.
        }
    }
}

/// Off the main thread: whatever the bytes turn out to be, the chat keeps scrolling.
private func decodedPreviewImage(_ data: Data, maxPixelSize: Int) async -> UIImage? {
    await Task.detached(priority: .userInitiated) {
        ImageDownsampler.image(from: data, maxPixelSize: maxPixelSize)
    }.value
}

/// What the full-screen Nextcloud viewer should show — set when a Nextcloud media card is tapped.
private struct NextcloudViewerTarget: Identifiable {
    let kind: NextcloudMediaKind
    let downloadURL: URL
    let shareURL: URL
    let title: String
    var id: String { downloadURL.absoluteString }
}

/// Full-quality viewer for a tapped Nextcloud share (docs:
/// KaChat-Desktop/docs/NEXTCLOUD_MEDIA_PREVIEW.md). Photos fetch the original file through
/// `LinkPreviewService.imageData` with a raised byte cap; videos stream the `/download` URL
/// through AVPlayer (native range-request streaming, handles HEVC/.mov). This full fetch is
/// deliberately tap-gated — only the small `/preview` poster loads with the card.
private struct NextcloudMediaViewerView: View {
    let target: NextcloudViewerTarget
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var pdfData: Data?
    @State private var loadFailed = false
    @StateObject private var playback = NextcloudMediaPlayback()
    @State private var isZoomed = false

    /// Original-quality photos are the point of this viewer — far above the card cap.
    private static let fullImageMaxBytes = 50_000_000

    var body: some View {
        NavigationStack {
            Group {
                switch target.kind {
                case .video, .audio:
                    // VideoPlayer handles audio-only streams too (transport controls over a
                    // black stage) — one player path for both.
                    VideoPlayer(player: playback.player)
                        .ignoresSafeArea(edges: .bottom)
                        .overlay {
                            // refused, or its server not found: said, never a black screen (audit 2026-12-29)
                            if playback.isRefused {
                                VStack(spacing: 12) {
                                    Image(systemName: "exclamationmark.triangle")
                                        .font(.scaled(size: 32))
                                    Text("Could not load this file.")
                                }
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(Color.black)
                            }
                        }
                        .onAppear { playback.play(target.downloadURL) }
                        .onDisappear { playback.stop() }
                case .pdf:
                    if let pdfData {
                        PDFKitView(data: pdfData)
                    } else if loadFailed {
                        VStack(spacing: 12) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.scaled(size: 32))
                                .foregroundColor(.secondary)
                            // No "Open in Nextcloud" escape hatch. A file that fails to load
                            // here has almost always lost its share, and that link opened a
                            // browser onto the same dead share - a second failure dressed as
                            // an option.
                            Text("Could not load this file.")
                                .foregroundColor(.secondary)
                        }
                    } else {
                        ProgressView().tint(.white)
                    }
                case .file:
                    // Never presented (handleTap routes .file to the browser) - safe fallback.
                    Text("Could not load this file.")
                        .foregroundColor(.secondary)
                case .image:
                    if let image {
                        // Same pinch-zoom/pan component as the local chat-photo preview.
                        ZoomableImageView(image: image, isZoomed: $isZoomed)
                    } else if loadFailed {
                        VStack(spacing: 12) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.scaled(size: 32))
                                .foregroundColor(.secondary)
                            // No "Open in Nextcloud" escape hatch. A file that fails to load
                            // here has almost always lost its share, and that link opened a
                            // browser onto the same dead share - a second failure dressed as
                            // an option.
                            Text("Could not load this file.")
                                .foregroundColor(.secondary)
                        }
                    } else {
                        ProgressView()
                            .tint(.white)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.ignoresSafeArea())
            .navigationTitle(target.title)
            .navigationBarTitleDisplayMode(.inline)
            .darkViewer()  // (audit 2026-12-10-6 UI2)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Close") { dismiss() }
                }
            }
            .task {
                guard !loadFailed else { return }
                switch target.kind {
                case .image where image == nil:
                    if let data = await LinkPreviewService.shared.imageData(
                        target.downloadURL,
                        referer: target.shareURL,
                        maxBytes: Self.fullImageMaxBytes
                    ), let loaded = await decodedPreviewImage(data, maxPixelSize: 4_096) {
                        image = loaded
                    } else {
                        loadFailed = true
                    }
                case .pdf where pdfData == nil:
                    // Same authenticated-less public fetch as images — it's just bytes.
                    if let data = await LinkPreviewService.shared.imageData(
                        target.downloadURL,
                        referer: target.shareURL,
                        maxBytes: Self.fullImageMaxBytes
                    ), PDFDocument(data: data) != nil {
                        pdfData = data
                    } else {
                        loadFailed = true
                    }
                default:
                    break
                }
            }
        }
    }
}

/// The Nextcloud viewer's player, playing through `VoicePlaybackCoordinator` like the voice notes
/// (audit 2026-11-25 M1). Without it the video played with no category of its own: silent with
/// the ring switch on, over a voice note, and the session never given back, so music another app
/// was playing didn't resume. The player's own controls can play and pause it too, so the session
/// follows `timeControlStatus` rather than only this viewer's appear and disappear. Main thread
/// only, as the coordinator.
private final class NextcloudMediaPlayback: NSObject, ObservableObject, @unchecked Sendable {
    @Published private(set) var player: AVPlayer?
    /// The link's server isn't one the player may be sent to.
    @Published private(set) var isRefused = false
    /// True while the coordinator counts this viewer as the one playing.
    private var ownsSession = false
    private var statusObservation: NSKeyValueObservation?
    /// The host found public, and whether the viewer is still up when that look answers.
    /// The URL the player was cleared to use, for the link it was asked to play (`mediaURLSafeForPlayer`).
    private var clearedURL: (asked: URL, play: URL)?
    private var visible = false

    deinit {
        statusObservation?.invalidate()
        player?.pause()
        if ownsSession { VoicePlaybackCoordinator.shared.didStop(self) }
    }

    /// The viewer appeared: take the session (stopping any voice note), then play.
    func play(_ url: URL) {
        visible = true
        if player == nil {
            // AVFoundation follows any redirect and any name: a link's server must be a public one before it
            // gets the URL, so a shared link can't reach the reader's own network (audit 2026-12-20 M7)
            guard let cleared = clearedURL, cleared.asked == url else {
                Task { @MainActor [weak self] in
                    let playable = await LinkPreviewService.shared.mediaURLSafeForPlayer(url)
                    guard let self else { return }
                    self.isRefused = playable == nil
                    guard let playable else { return }
                    self.clearedURL = (url, playable)
                    if self.visible { self.play(url) }
                }
                return
            }
            let player = AVPlayer(url: cleared.play)
            // KVO can report on another thread; the coordinator is main-thread only.
            statusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in self?.statusChanged() }
            }
            self.player = player
        }
        guard claimSession() else { return }
        player?.play()
    }

    /// The viewer closed: stop, and give the session back so other audio resumes.
    func stop() {
        visible = false
        player?.pause()
        releaseSession()
    }

    /// Played or paused from the player's own controls, finished (it pauses at the end) or
    /// paused by a call: take or give back the session to match.
    private func statusChanged() {
        guard let player else { return }
        if player.timeControlStatus == .paused {
            releaseSession()
        } else if !ownsSession, !claimSession() {
            // A recording holds the session: nothing plays over it.
            player.pause()
        }
    }

    private func claimSession() -> Bool {
        let started = VoicePlaybackCoordinator.shared.willStart(self, stop: { [weak self] in
            // Another note started: the coordinator already moved on, so no didStop here.
            self?.ownsSession = false
            self?.player?.pause()
        })
        ownsSession = started
        return started
    }

    private func releaseSession() {
        guard ownsSession else { return }
        ownsSession = false
        VoicePlaybackCoordinator.shared.didStop(self)
    }
}

/// PDFKit host for the Nextcloud viewer's inline PDF rendering.
private struct PDFKitView: UIViewRepresentable {
    let data: Data

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.backgroundColor = .black
        view.document = PDFDocument(data: data)
        return view
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        if uiView.document == nil { uiView.document = PDFDocument(data: data) }
    }
}

/// The room a card gives its picture: the card's width, and a set height unless the picture has to be seen whole.
private struct LinkPreviewImageSpace: View {
    let height: CGFloat
    let aspect: CGFloat?

    var body: some View {
        if let aspect {
            Color.clear.frame(maxWidth: .infinity).aspectRatio(aspect, contentMode: .fit)
        } else {
            Color.clear.frame(maxWidth: .infinity).frame(height: height)
        }
    }
}

/// Loads a link-preview image through `LinkPreviewService.imageData` (browser User-Agent + Referer)
/// instead of a bare `AsyncImage`, so CDNs like cdninstagram/fbcdn that 403 header-less requests
/// serve the image. Shows a neutral placeholder until loaded or on failure.
private struct LinkPreviewImage: View {
    let imageURL: URL
    /// The page the image belongs to, sent as the `Referer` header.
    let referer: URL
    @State private var uiImage: UIImage?
    @State private var finished = false

    var body: some View {
        Group {
            if let uiImage {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle().fill(Color.secondary.opacity(0.15))
            }
        }
        .task(id: imageURL) {
            guard !finished else { return }
            if let data = await LinkPreviewService.shared.imageData(imageURL, referer: referer),
               let image = await decodedPreviewImage(data, maxPixelSize: 1_024) {
                uiImage = image
            }
            finished = true
        }
    }
}

private extension View {
    /// The double-tap only when there's something for it to do: installed, it makes every single
    /// tap on the card wait to see whether a second one follows.
    @ViewBuilder
    func onDoubleTapIfSet(_ action: (() -> Void)?) -> some View {
        if let action {
            onTapGesture(count: 2, perform: action)
        } else {
            self
        }
    }
}

/// A photo from someone you only just started talking to (the 1:1 photos rule,
/// `ContactsManager.photosUnlockDate`): until 10 minutes after you have both sent a message,
/// each photo waits behind this tile and shows once tapped (owner, 2026-11-26; before, it stayed
/// hidden with no way to see it early).
struct HeldPhotoTile: View {
    let senderName: String
    let size: CGSize
    let onReveal: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "eye.slash")
                .font(.scaled(size: 24, weight: .regular))
                .foregroundColor(.secondary)
            Text("\(senderName) sent a photo")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Text("Tap to view")
                .font(.caption.weight(.semibold))
                .foregroundColor(.accentColor)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.accentColor.opacity(0.16)))
        }
        .padding(12)
        .frame(width: size.width, height: size.height)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture {
            Haptics.selection()
            onReveal()
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(Text("Tap to view"))
    }
}

/// Held photos (`HeldPhotoTile`) tapped open, by txId, for as long as K runs. Once the 10
/// minutes are up every photo shows anyway, so nothing needs saving.
@MainActor
enum HeldPhotoReveals {
    private static var revealed = Set<String>()
    static func isRevealed(_ txId: String) -> Bool { revealed.contains(txId) }
    static func reveal(_ txId: String) { revealed.insert(txId) }
}
