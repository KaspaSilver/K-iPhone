import Combine
import CryptoKit
import SwiftUI
import UIKit

// MARK: - Endless scroll: per-surface paging state + footer

/// Paging bookkeeping for ONE list surface (a feed tab, a profile tab, a thread's replies, the
/// notifications list, ...). Every surface owns its own instance - loads never bleed across
/// surfaces, and exactly one request per surface is ever in flight (`isLoading`).
struct KaPostsPageState {
    /// Server cursor for the NEXT page (`pagination.nextCursor`); nil = start / exhausted.
    var cursor: String?
    /// False once the server reports no further pages - the surface stops trying.
    var hasMore = true
    var isLoading = false
    /// Set when a load-more fails. The already-loaded rows stay on screen; the footer offers
    /// a retry instead of wiping the list.
    var errorMessage: String?
    /// A whole request budget produced zero new visible rows (heavily filtered stretch of
    /// history). The footer switches from auto-loading to an explicit "Load more" so one
    /// scroll can't turn into an endless request loop.
    var stalled = false
    /// Bumped by refresh / tab switch / wallet change. In-flight loads capture it and drop
    /// their results if it moved on - that's how stale responses are ignored.
    var epoch = 0

    /// Back to page one: what pull-to-refresh, a tab switch or an account change does.
    mutating func reset() {
        cursor = nil
        hasMore = true
        isLoading = false
        errorMessage = nil
        stalled = false
        epoch += 1
    }

    /// Clears the two states that stop AUTOMATIC loading (a failed page, a request budget spent
    /// on nothing visible). Call this from an explicit user tap - "Load more" / "Tap to retry" -
    /// so the surface can move again while scroll-driven triggers stay blocked.
    mutating func prepareManualRetry() {
        stalled = false
        errorMessage = nil
    }

    /// Folds a completed batch's paging result back in.
    mutating func apply<Item>(_ batch: KaPostsPaginator.Batch<Item>) {
        cursor = batch.cursor
        hasMore = batch.hasMore
        stalled = batch.stalled
        errorMessage = nil
        isLoading = false
    }
}

/// Bottom-of-list affordance shared by every paginated KaPosts surface: a spinner while a page
/// is loading, a tappable retry when one failed, an invisible sentinel that auto-loads the next
/// page when it scrolls into view, or nothing once the end is reached.
struct KaPostsLoadMoreFooter: View {
    let state: KaPostsPageState
    let onLoadMore: () -> Void

    var body: some View {
        Group {
            if state.isLoading {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading more...")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
            } else if let error = state.errorMessage {
                Button(action: onLoadMore) {
                    VStack(spacing: 4) {
                        Text("Couldn't load more")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                        Text(error)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                        Text("Tap to retry")
                            .font(.caption.weight(.bold))
                            .foregroundColor(.accentColor)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else if state.hasMore {
                if state.stalled {
                    // A full request budget yielded nothing visible - hand control back to
                    // the user rather than looping on the indexer.
                    Button(action: onLoadMore) {
                        Text("Load more")
                            .font(.subheadline.weight(.bold))
                            .foregroundColor(.accentColor)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    // Invisible sentinel: entering the render window pulls the next page.
                    Color.clear
                        .frame(height: 1)
                        .onAppear(perform: onLoadMore)
                }
            }
        }
    }
}

/// A first page that failed, drawn instead of the list's "nothing here" text, which read as if
/// there were nothing to load (audit 2026-12-10-5 M9).
struct KaPostsLoadFailedView: View {
    let message: String
    let onRetry: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "wifi.exclamationmark")
                .font(.scaled(size: 40))
                .foregroundColor(.secondary)
            Text(message)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            Button(action: onRetry) {
                Text("Try Again")
                    .font(.subheadline.weight(.bold))
                    .foregroundColor(.accentColor)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
    }
}

/// "Offline: showing saved posts" while the feed's pages come from the phone, not the indexer
/// (audit 2026-12-10-5 L6, M9). Observes the client itself, so only this line redraws.
struct KaPostsOfflineNote: View {
    @ObservedObject private var client = KaPostsAPIClient.shared

    var body: some View {
        if client.servingSavedPages {
            Label("Offline: showing saved posts", systemImage: "icloud.slash")
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
    }
}

/// Prefetch trigger id: the row ~5 from the end, so loading starts BEFORE the user hits bottom.
/// Returns nil for lists too short to have a distinct trigger row (their footer sentinel
/// handles it).
func kaPostsPrefetchTriggerId<T: Identifiable>(_ items: [T]) -> T.ID? {
    guard items.count > 5 else { return items.last?.id }
    return items[items.count - 5].id
}

/// KaPosts main screen: three feeds along the top (Following | Feed | Popular, ranked by likes,
/// reposts, dislikes and comments), and a floating create-post button.
///
/// Deliberately has NO NavigationStack around the whole view: the Feed tab wraps it in one at
/// the call site (`KaPostsPageView`), and the Profile tab's `KaPostsView(rootMode: .myProfile)`
/// gets its stack from `myProfileSheet`. Nesting two wrapped navigation controllers in a dock
/// tab is a UIKit crash.

/// KaPosts on a network with no KaPost indexer (testnet, for now).
private struct KaPostsUnavailableView: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "text.bubble")
                .font(.system(size: 34, weight: .semibold))
                .foregroundColor(.secondary)
            Text("Posts aren't available on Testnet yet")
                .font(.headline)
                .multilineTextAlignment(.center)
            Text("There is no Posts indexer for testnet. Turn off Testnet in Settings > Advanced to read and post on mainnet.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
    }
}

/// Profile on such a network: the same, with Settings and the bell where they always are, and Log
/// Out (audit 2026-12-05 L21: Profile is the only place for them).
private struct KaPostsUnavailableProfile: View {
    @State private var showSettings = false
    @State private var showAllNotifications = false
    @State private var showLogOutConfirm = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                KaPostsUnavailableView()
                Button {
                    showLogOutConfirm = true
                } label: {
                    Label("Log Out", systemImage: "rectangle.portrait.and.arrow.right")
                        .font(.body.weight(.semibold))
                        .foregroundColor(.red)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.plain)
                .padding(.bottom, 24)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            // asked in the app's panel (owner, 2026-12-05; a half sheet before)
            .panelQuestion("Log Out", note: "Signs out of this account. Wallet and message data stay on this device.",
                           isPresented: $showLogOutConfirm, choices: [
                               .init(title: "Log Out", icon: "rectangle.portrait.and.arrow.right", isDestructive: true) {
                                   Task { await WalletManager.shared.logout() }
                               },
                               .init(title: "Cancel", hint: "Leave everything as it is.", icon: "xmark"),
                           ])
                .navigationTitle("Profile")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    // a chat-only account has Settings on its dock and no notifications screen (owner, 2026-12-31)
                    ToolbarItem(placement: .navigationBarLeading) {
                        if !ChatOnly.isOn { AllNotificationsBell { showAllNotifications = true } }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        if !ChatOnly.isOn { ProfileSettingsButton { showSettings = true } }
                    }
                }
                .navigationDestination(isPresented: $showSettings) { SettingsView(embedded: true) }
                .sheet(isPresented: $showAllNotifications) { AllNotificationsView() }
        }
    }
}

struct KaPostsView: View {
    /// Kaspa Hub's switched-off sections (Settings > Appearance > Kaspa Hub): with Posts off,
    /// Profile keeps only who you are (owner, 2026-11-28).
    @AppStorage(DockLayout.hiddenKey) private var hubHiddenRaw = ""
    private var postsOn: Bool { AccountKind.isWhole && !DockLayout.hiddenSet(from: hubHiddenRaw).contains(.kaposts) }
    /// `.kachat` names, banners and bios (`KachatLive.identityName` and friends) land on their own.
    // Names and pictures redraw the screen through `IdentityChangeTicker` (one batch per quarter
    // second): observing the stores redrew the whole KaPost screen, all three feeds, once per
    // name or picture landing while the feed scrolled (2026-11-25 smoothness sweep).
    @ObservedObject private var identityTicker = IdentityChangeTicker.shared
    private enum FeedTab: CaseIterable {
        case following
        case feed
        case popular

        var title: String {
            switch self {
            case .following: return "Following"
            case .feed: return "Feed"
            case .popular: return "Popular"
            }
        }

        var icon: String {
            switch self {
            case .following: return "person.2"
            case .feed: return "newspaper"
            case .popular: return "flame"
            }
        }
    }

    /// In-memory only - a post is PLAIN TEXT, nothing else. No links (rendered inert), no photos.
    /// X-matching post/reply length cap, counted by `postLength`.
    static let postCharacterLimit = 25_000

    /// How much of the limit `text` uses: its UTF-8 bytes. A post is paid for and capped by its
    /// bytes (base64 in the payload, 2 grams a byte against the node's 100,000-gram limit), and a
    /// character can be 2-4 bytes, so counting characters let through long Russian, Arabic or
    /// Chinese posts no node would take. English is one byte a character, so 25,000 still means
    /// 25,000 letters there; at the cap a post's transaction stays near 70,000 grams.
    static func postLength(_ text: String) -> Int { text.utf8.count }

    /// `text` cut to the limit at a character boundary (no half characters).
    static func clampedToPostLimit(_ text: String) -> String {
        guard postLength(text) > postCharacterLimit else { return text }
        var bytes = 0
        var end = text.startIndex
        for character in text {
            bytes += character.utf8.count
            if bytes > postCharacterLimit { break }
            end = text.index(after: end)
        }
        return String(text[..<end])
    }

    struct DraftPost: Identifiable, Equatable {
        /// Local session posts get a random id; indexer-fetched posts get a STABLE id derived
        /// from their txid (see mapRemotePost) - refreshing a feed must not hand every row a
        /// new identity, or LazyVStack rebuilds the whole feed (scroll jumps + a beefy hang,
        /// seen on resume when an in-flight load completed).
        var id = UUID()
        /// Mutable for the two-hour edit window (`canEdit`); otherwise what was posted.
        var text: String
        let timestamp: Date
        /// Kaspa address of the author - drives KNS avatar/name resolution and follow state.
        let posterAddress: String
        /// When the text shown is an edit (ours this session, or one the indexer accepted).
        var editedAt: Date? = nil
        /// The speed a post that failed for good was going at: out of `KaPostFeeChoice` (the next post of the same words
        /// never takes it), back in on its Retry (audit 2026-12-08-6 M3).
        var feeScale: Double? = nil
        /// When this session last put the post on the network (an edit's transaction landing);
        /// the sent checkmark counts its minute from here, not from the original post time.
        var sentAt: Date? = nil
        /// Delete pressed and its five-second undo running: the card dims but stays, so Undo has
        /// nothing to put back. Removed for good once the delete transaction is on chain.
        var pendingDeletion = false
        /// Seconds left to edit, or nil once the post is permanent.
        var editTimeRemaining: TimeInterval? {
            let left = timestamp.addingTimeInterval(KaPostsAPIClient.editWindow).timeIntervalSinceNow
            return left > 0 ? left : nil
        }
        /// On chain, settled, and still inside the edit window. Whether it is OURS is the
        /// caller's check (the wallet is main-actor state this value type must not touch).
        var isStillEditable: Bool {
            remoteId != nil && deliveryStatus == .sent && editTimeRemaining != nil
        }
        /// K transaction id when this post came from the indexer (nil = local session post that
        /// hasn't been wired on-chain yet). Used to fetch replies and (Phase B) target votes.
        var remoteId: String? = nil
        /// Author's K pubkey (needed for Phase B write targeting); nil for local session posts.
        var posterPubkey: String? = nil
        /// The pubkeys the author signed as this post's mentions: who each @token meant when it
        /// was written - a tap opens one of these (IOS-068), not whoever owns the name today.
        var mentionedPubkeys: [String] = []
        var likes: Int = 0
        var dislikes: Int = 0
        var reposts: Int = 0
        /// How many times it was tipped (KAPOSTS_INDEXER.md 5.11).
        var tips: Int = 0
        var likedByMe = false
        var dislikedByMe = false
        var repostedByMe = false
        /// From `KaPostsBookmarkStore` (per account, kept on the phone) for anything on chain;
        /// a post not on chain yet keeps it in memory only.
        var bookmarkedByMe = false
        /// On-chain delivery state, mirroring chat messages: pending while the K transaction is
        /// submitting, sent once it's on the network, failed -> Retry. Remote-fetched posts are
        /// sent by definition.
        /// `unconfirmed`: the network never answered, so the post may have landed. It offers no
        /// Retry, which could post and pay twice (`SendOutcomeUnknownError`).
        enum Delivery: Equatable { case pending, sent, failed, unconfirmed }
        var deliveryStatus: Delivery = .sent
        /// The indexer's reply count for this post - feed cells show it before any replies
        /// have actually been fetched (they load lazily on opening the thread).
        var remoteReplyCount: Int = 0
        /// True for a thread root WE posted this session (scheduleThread) - shows the feed's
        /// "View thread" affordance immediately, before any probe could discover it remotely.
        var isLocalThreadRoot = false
        /// Replies, X-style. Comments are themselves DraftPosts so the cell (avatar/KNS
        /// name/follow/engagement) is reused wholesale - and they nest: a comment carries its
        /// own comments, opened as its own thread.
        var comments: [DraftPost] = []
        /// X-style quote embed: set when this post quotes another (locally at compose time, or
        /// from the indexer's embedded quote reference). Renders as a bordered mini card under
        /// the post text.
        struct QuotedRef: Equatable {
            let remoteId: String?
            let text: String
            let posterAddress: String
            let timestamp: Date?
            /// The quoted author's K pubkey, when known (our own quotes): a retry of a failed
            /// quote needs it to post the quote again.
            var posterPubkey: String? = nil
        }
        var quoted: QuotedRef? = nil
        /// Set for replies fetched from the indexer - splits profile feeds into Posts/Replies -
        /// and for this session's: what a Retry answers even if the parent has left memory.
        var parentRemoteId: String? = nil
        /// The parent's author, for a retried reply's mention of them.
        var parentPosterPubkey: String? = nil
        /// Set when this post is a poll: its options, the current counts, our vote, and when
        /// voting closes (KAPOSTS_INDEXER.md §5.9).
        var poll: KaPostPoll? = nil
        /// Who reposted this row's post, when the row is a plain repost drawn as X draws one (owner, 2026-12-09:
        /// `presentingReposts`): the post reposted, its own counts and actions, with "Alice reposted" above it.
        struct RepostContext: Equatable {
            let address: String
            let pubkey: String?
            let repostId: String?
            let at: Date
        }
        var repostedBy: RepostContext? = nil
    }

    @State private var selectedFeed: FeedTab = .feed
    /// Settings, pushed on your profile (its gear).
    @State private var showSettings = false
    /// The title's feed menu.
    @State private var titleMenu = PanelMenu()
    /// This session's posts (composer output), merged into the feed by time. A card still held,
    /// going out or failed exists only here; its words are kept by `KaPostsHeldPostStore`.
    @State private var posts: [DraftPost] = []
    /// Posts fetched from the K indexer (already KaChat-marker-filtered by the client).
    @State private var remotePosts: [DraftPost] = []
    /// Posts read off the chain because the indexer could not answer for them (see `chainPost`).
    ///
    /// They belong to no feed and are never rendered as one - they live here only so the thread
    /// opened onto them can FIND them. `openDetail` hands the sheet an id, not a post, and the
    /// sheet resolves it against these collections; a post that was in none of them presented as
    /// a blank sheet.
    @State private var chainResolvedPosts: [DraftPost] = []
    /// Ids in `chainResolvedPosts` only because a screen was opened on them (`pinOpenedPost`).
    @State private var pinnedOpenedIds: Set<UUID> = []
    /// The thread cover (`detailTarget`) is actually up (audit 2026-12-06 M17).
    @State private var detailCoverOnScreen = false
    /// When the feed tab's `.task` last finished its loads (audit 2026-12-06 L27).
    @State private var feedTaskLoadedAt: Date?
    /// Endless-scroll state for the feed currently on screen (see `feedSource`).
    @State private var feedPage = KaPostsPageState()
    /// Which endpoint `remotePosts` was filled from. Feed and Popular share the global feed, so
    /// switching between them keeps every page already loaded (Popular just re-sorts it);
    /// switching to/from Following swaps the source (`switchFeedSource`).
    @State private var loadedFeedSource: FeedSource?
    /// The source not on screen, as it was left: its posts, paging and new-posts pill. Switching
    /// Following <-> Feed used to throw the loaded feed away and load page one again, inside the
    /// cycle button's animation, under a scroll offset left over the other list (audit
    /// 2026-11-27 P1). Now each source keeps its own, and comes back as it was.
    @State private var stashedFeeds: [FeedSource: StashedFeed] = [:]
    private struct StashedFeed {
        var posts: [DraftPost]
        var page: KaPostsPageState
        var pendingNewPosts: [DraftPost]
        var pendingNewPostsHaveGap: Bool
        var loadedAt: Date?
    }
    /// A KaPosts action that failed after its countdown (delete, edit), shown as an alert. Its
    /// predecessor `feedError` was set and never displayed, so these failures were silent.
    @State private var actionError: String?
    /// The thread behind the alert offering what's left of it as a draft (`continueThread`).
    @State private var unconfirmedThreadId: UUID?
    /// True while the Popular tab is pulling its deep ranking window (see `deepenPopularRanking`).
    @State private var isDeepeningPopular = false
    /// Posts that arrived since the feed was last loaded, held back rather than inserted.
    ///
    /// Splicing new rows in under a reader moves everything they were looking at. X's answer -
    /// hold them and offer them - is better: nothing shifts until the reader asks for it, and the
    /// count tells them whether it is worth asking.
    @State private var pendingNewPosts: [DraftPost] = []
    /// More than a page arrived, so splicing `pendingNewPosts` in would leave a hole below them:
    /// the pill refreshes the feed instead.
    @State private var pendingNewPostsHaveGap = false
    /// Set when the pill is tapped; the feed's ScrollViewReader consumes it to jump to the top.
    @State private var pendingScrollToFeedTop = false
    /// The feeds scrolled away from their top: their back-to-top button shows (owner, 2026-11-27,
    /// as a chat's jump to the newest message does at the bottom).
    @State private var feedsAwayFromTop: Set<FeedTab> = []
    /// The new-post composer on screen, carrying what it opens with. An item rather than a flag,
    /// so the text travels with the presentation itself: a flag's cover read the text from
    /// whichever body pass built it, and a link's post could open empty.
    struct NewPostComposerItem: Identifiable {
        let id = UUID()
        /// A link's post, or what Undo handed back.
        var text = ""
        /// Thread segments handed back by Undo, stacked above the text.
        var segments: [String] = []
        /// An undone poll's options.
        var pollOptions: [String] = []
    }
    @State private var newPostComposer: NewPostComposerItem?
    private var showComposer: Bool { newPostComposer != nil }
    /// Text handed back by Undo, for the quote or reply composer about to open. Cleared as soon
    /// as it has been consumed, so a later ordinary Reply or Quote opens empty.
    @State private var restoredComposerText: String?
    /// Edit Profile on your KaPosts profile: KaChat's profile editor.
    @State private var showProfileEditor = false
    /// Share Profile on your profile: your Chatting Address's QR and Copy Share Link.
    @State private var showShareProfile = false
    @State private var showLogOutConfirm = false
    /// Profile's bell: the Notifications screen.
    @State private var showAllNotifications = false
    /// Poster being tipped via the quick-tip sheet (amount + direct send).
    @State private var tipTarget: TipTarget?
    /// A Posts profile's Tip (owner, 2026-12-01): a tip to the person, from their profile, and
    /// (audit 2026-12-01-3 P1) the tip sheet for a post tapped on that profile.
    @State private var profileTipTarget: TipTarget?
    /// The tip sheet for the open post and its comments, and for Bookmarks: the feed's
    /// `$tipTarget` sheet can't present while those covers are up, so nothing showed until
    /// they closed (audit 2026-12-01-3 P1). Each surface presents its own, one per tap.
    @State private var threadTipTarget: TipTarget?
    @State private var menuTipTarget: TipTarget?
    /// A Posts profile's top-right QR (owner, 2026-12-01): their Chatting Address to copy.
    @State private var profileQRAddress: String?
    /// A Posts profile's avatar or banner, tapped to see it full screen (owner, 2026-12-01).
    @State private var profilePhotoPreview: ProfilePhotoPreview?
    /// Your own, opened from the Profile tab: a state of its own, as someone's profile can be up over it.
    @State private var myPhotoPreview: ProfilePhotoPreview?
    /// Zero-balance interception for the new-post entry point: with a CONFIRMED 0 KAS chatting
    /// balance (never on unknown/still-loading - see
    /// `WalletManager.hasConfirmedZeroChattingBalance`) the pencil button presents the shared
    /// funding card instead of the composer.
    @State private var showComposeFundingSheet = false
    /// Same interception for the thread view's reply bar - separate flag because that bar
    /// lives inside the `detailTarget` sheet, so its funding card must present as a nested
    /// sheet from in there (a single shared flag bound to two `.sheet` modifiers at different
    /// presentation levels would fight over who presents).
    @State private var showReplyFundingSheet = false
    @State private var profileTarget: PosterProfileTarget?
    /// The one whose cover really came up: iOS can drop one, and nothing opens over a profile that isn't there.
    @State private var shownProfileId: UUID?
    /// Post whose comment thread is open - the sheet looks the post up live by id, so new
    /// comments/likes appear immediately.
    @State private var detailTarget: PostDetailTarget?
    /// Every thread opened on the way to the one on screen, oldest first.
    ///
    /// Opening a reply used to REPLACE `detailTarget`, so Done was the only way out and it
    /// closed the whole thing - there was no walking back up to the post you started from.
    /// Android has had a stack for this; X keeps one too, which is what makes a deep thread
    /// readable: you go down into a reply and come back the way you came.
    ///
    /// `detailTarget` stays the presentation trigger (a fullScreenCover needs an Identifiable
    /// item); this decides WHICH post that cover renders.
    @State private var threadStack: [UUID] = []
    /// Comment thread opened from WITHIN the poster-profile sheet. Separate from `detailTarget`
    /// because the profile is itself a sheet: the thread must present from inside the profile's
    /// own NavigationStack (a view can only present one sheet at a time), not the top-level presenter.
    @State private var profileDetailTarget: PostDetailTarget?
    /// The profile thread cover's OWN navigation stack.
    ///
    /// `threadStack` cannot serve it: that cover is presented by the profile sheet's own
    /// NavigationStack and drew a fixed id, so every deeper tap inside a profile thread - a
    /// comment, an ancestor, Show more - mutated state the view never read, and nothing happened.
    @State private var profileThreadStack: [UUID] = []
    /// The profiles under the one on screen, lowest first (`ProfileLevel`).
    @State private var profilesBelow: [ProfileLevel] = []
    /// Posts deleted while a profile was open over them: they close once it does.
    @State private var deletedUnderneath: Set<UUID> = []

    /// A profile with a post of its feed open, and another profile opened from that post over it: kept as it was, so Back goes
    /// to the post, then to the profile. With one profile for all, the new one took the old one's place under the post, which
    /// came straight back over it (audit 2026-12-31 M2). `target` nil: your own, at the bottom of the Profile tab.
    private struct ProfileLevel {
        let target: PosterProfileTarget?
        var detail: PostDetailTarget?
        var stack: [UUID]
        var posts: [DraftPost]
        var replies: [DraftPost]
        let tab: ProfileFeedTab
        let postsPage: KaPostsPageState
        let repliesPage: KaPostsPageState
        let pubkey: String?
        let resolvedPubkey: String?
        let loadedId: UUID?
        let followers: Int?
        let following: Int?
    }
    /// "Post Activity" tapped from a feed/profile/bookmark cell: engagement screen first
    /// (likes/dislikes/reposts/quotes).
    @State private var engagementTarget: DraftPost?
    /// "Post Activity" tapped from INSIDE an open thread. Separate from `engagementTarget`
    /// because the thread is itself a sheet: the top-level `$engagementTarget` sheet hangs off
    /// `feedLayer`, which cannot present a second sheet while the thread is up - the screen
    /// only appeared after the thread was closed. This one presents from the thread's own
    /// hierarchy instead.
    @State private var threadEngagementTarget: DraftPost?
    /// And on someone's profile and in Bookmarks, covers themselves: nothing came up there (audit 2026-12-28 M14).
    @State private var profileEngagementTarget: DraftPost?
    @State private var menuEngagementTarget: DraftPost?
    /// Set when a reply notification opens the PARENT post's thread: once the thread's
    /// comment list contains this reply txid, the list scrolls it into view.
    @State private var pendingThreadScrollRemoteId: String?
    /// The inline reply box under the post you opened (`KaPostThreadReplyBar`, which holds its
    /// text). Bumped when the thread closes, so the box starts empty next time.
    @State private var replyBarGeneration = 0
    /// What's half typed under each open post, kept while its thread is left for another.
    @State private var unsentReplies = KaPostUnsentReplies()
    /// Ancestor chains from `get-thread`, keyed by the post's txid and held root-first. What the
    /// in-memory walk cannot know: for a reply opened from a profile, nothing above it was ever
    /// loaded, so there was no chain to walk at all.
    @State private var fetchedAncestors: [String: [DraftPost]] = [:]
    @State private var profileFollowListKind: KaPostsFollowListView.Kind?
    @State private var myFollowersCount: Int?
    /// Your on-chain posts fetched from the indexer for the profile feed - local session posts
    /// alone would make the profile forget everything on relaunch.
    @State private var myProfileRemotePosts: [DraftPost] = []
    @State private var isLoadingMyProfilePosts = false
    @State private var myProfileRemoteReplies: [DraftPost] = []
    @State private var myProfileFeedTab: ProfileFeedTab = .posts
    @State private var posterProfileReplies: [DraftPost] = []
    @State private var posterProfileFeedTab: ProfileFeedTab = .posts
    /// Paging state for the four profile feeds (own Posts/Replies, poster Posts/Replies) and
    /// for every open reply thread (keyed by the thread root's local id - the detail sheet's
    /// comment list and each inline "View N replies" chain each get their own).
    @State private var myPostsPage = KaPostsPageState()
    @State private var myRepliesPage = KaPostsPageState()
    @State private var posterPostsPage = KaPostsPageState()
    @State private var posterRepliesPage = KaPostsPageState()
    @State private var threadPages: [UUID: KaPostsPageState] = [:]
    /// Replies posted in this session, by local id. They sit at the top of their thread until
    /// the indexer returns them; a reset fetch that does not yet include one keeps it there
    /// instead of dropping it for the seconds the indexer takes to catch up.
    @State private var sessionReplyIds: Set<UUID> = []

    /// The two feed backends behind the three tabs.
    /// Equatable stated rather than relied on: `.task(id: loadedFeedSource)` drives the new-post
    /// poll, and that constraint should be visible at the declaration.
    enum FeedSource: Hashable {
        case global
        case following
    }
    /// Comments whose reply chains are expanded inline in the thread view (X-style).
    @State private var expandedCommentIds: Set<UUID> = []

    enum ProfileFeedTab: String, CaseIterable {
        case posts = "Posts"
        case replies = "Replies"
    }
    /// One self-unfollow scrub per session at most (indexer lag would otherwise resubmit).
    @State private var selfUnfollowScrubbed = false
    /// The tapped poster's on-chain posts + counts for the full-profile sheet.
    @State private var posterProfilePosts: [DraftPost] = []
    /// K pubkey of the profile currently open, so its feeds can page without the sheet's target.
    @State private var posterProfilePubkey: String?
    /// The pubkey a profile opened without one was resolved to (02 or 03 + x-only, whichever
    /// the indexer has data for); nil when neither has any - Follow then stays local.
    @State private var posterProfileResolvedPubkey: String?
    /// The opened profile whose posts, replies and counts are loaded (`PosterProfileTarget.id`, new each time one is opened).
    @State private var posterProfileLoadedId: UUID?
    @State private var posterProfileFollowers: Int?
    @State private var posterProfileFollowing: Int?
    /// Followers/Following list opened from the OPEN poster profile's counts.
    @State private var posterProfileFollowListKind: KaPostsFollowListView.Kind?
    @State private var isLoadingPosterProfile = false
    @State private var quoteComposerTarget: DraftPost?
    /// Quote tapped from INSIDE the poster-profile sheet, and from INSIDE an open thread.
    /// A view can only present one sheet at a time, so `feedLayer`'s `$quoteComposerTarget`
    /// sheet is stuck behind whichever sheet is already up: the composer only appeared after
    /// the profile/thread was closed. These present from those sheets' own hierarchies.
    /// Same rule (and same fix) as `profileDetailTarget` and `threadEngagementTarget`.
    @State private var profileQuoteComposerTarget: DraftPost?
    @State private var threadQuoteComposerTarget: DraftPost?
    /// Quote tapped inside the side-menu sheet (Bookmarks / my Profile), which is presented by
    /// `body`'s ZStack - a level above `feedLayer`, so it needs its own composer too.
    @State private var menuQuoteComposerTarget: DraftPost?
    /// Reply composer targets, one per presentation level - the same rule the quote composers
    /// above follow: only the hierarchy already on screen can present over what the user is
    /// looking at, so each surface owns its own.
    @State private var replyComposerTarget: DraftPost?
    @State private var profileReplyComposerTarget: DraftPost?
    @State private var threadReplyComposerTarget: DraftPost?
    @State private var menuReplyComposerTarget: DraftPost?
    /// Caret / highlighted range in the thread's reply bar, in character offsets - what its
    /// formatting toolbar acts on.

    /// Which presentation level a quote action came from - i.e. which view has to own the
    /// composer sheet so it can actually appear over what the user is looking at.
    private enum QuoteComposerLevel {
        case feed
        case profile
        case thread
        case menu
    }

    struct PostDetailTarget: Identifiable {
        let id: UUID
    }

    /// Full screen from the feed: Search (its button, top right), and Bookmarks, Drafts or Scheduled
    /// (the action button, `SavedPage`). Your profile and the settings have their own dock tabs, and
    /// notifications are behind Profile's bell (owner's calls, 2026-11-21).
    /// The page rides in the item (owner, 2026-12-12): set beside it in state, the cover was built from the copy before
    /// it landed, and Drafts and Scheduled opened on Bookmarks.
    enum SideMenuItem: Identifiable, Hashable {
        case search
        case saved(SavedPage)
        var id: String {
            switch self {
            case .search: return "search"
            case .saved(let page): return "saved-\(page.rawValue)"
            }
        }
    }

    /// The action button's screens besides New Post.
    enum SavedPage: String, CaseIterable {
        case bookmarks = "Bookmarks"
        case drafts = "Drafts"
        case scheduled = "Scheduled"

        var icon: String {
            switch self {
            case .bookmarks: return "bookmark"
            case .drafts: return "square.and.pencil"
            case .scheduled: return "clock"
            }
        }
    }

    @State private var menuSheet: SideMenuItem?
    /// The draft currently open in the composer, presented from the drafts sheet.
    @State private var editingDraft: KaPostSavedDraft?
    /// The post a reopened draft was replying to or quoting, once resolved from its stored id.
    @State private var draftSourcePost: DraftPost?
    /// The stored id that could not be resolved, so Post stays off and the composer says why.
    @State private var draftSourceFailedId: String?
    /// Why the Scheduled screen's Cancel didn't, with the post still scheduled.
    @State private var scheduledCancelError: String?
    /// A scheduled post opened to edit (owner, 2026-12-01).
    @State private var editingScheduledEntry: KaPostScheduledEntry?
    // Two KaPostsView roots stay alive (Profile and the KaPost feed), so everything observed
    // here re-runs both whole bodies when it changes (audit 2026-11-21 #32). Stores only one
    // sheet shows are read through `KaPostsObserving` in that sheet instead, and the wallet
    // (whose balance changes often) is read without observing it.
    private var draftStore: KaPostsDraftStore { .shared }
    private var scheduledStore: KaPostsScheduledStore { .shared }
    @ObservedObject private var followStore = KaPostsFollowStore.shared
    @ObservedObject private var bookmarkStore = KaPostsBookmarkStore.shared
    @ObservedObject private var moderationStore = KaPostsModerationStore.shared
    /// Not observed: every balance refresh re-ran both roots. The reply bar's zero-balance look
    /// observes it alone (`KaPostZeroBalanceGate`), account switches arrive through
    /// `KaPostsWalletSwitchWatcher`, and the rest only read it inside actions.
    private var walletManager: WalletManager { WalletManager.shared }
    @EnvironmentObject private var settingsViewModel: SettingsViewModel
    @Environment(\.openURL) private var openURL

    /// Transient confirmation that an on-chain action landed, with a link to the tx.
    struct ActionToast: Identifiable, Equatable {
        let id = UUID()
        let message: String
        let txId: String
        /// Something didn't go through: the warning mark instead of the check.
        var isFailure = false
    }
    @State private var actionToast: ActionToast?

    /// 5-second undo window for a just-composed post/quote: the optimistic card is already in
    /// the feed, but the on-chain submit is held until the countdown expires. Undo pulls the
    /// card and nothing ever touches the network.
    struct UndoPostToast: Identifiable, Equatable {
        let id = UUID()
        let key: String
        let postId: UUID
        let deadline: Date
        let label: String
        /// What was typed, so Undo can hand it back rather than throw it away.
        ///
        /// The five seconds exist for the moment you spot a typo as the toast appears. Undoing
        /// and losing the text means retyping it, which is a worse outcome than the mistake -
        /// so Undo reopens the composer with the words still in it. Nil for the reactions
        /// (like / dislike / repost), which have nothing composed to restore.
        var draftText: String? = nil
        /// Each text's speed when it was posted, so Undo takes back its own (audit 2026-12-08-5 L11).
        var feeScales: [Double] = []
        /// The post a quote was aimed at, so Undo reopens the quote composer still pointed at it.
        var quoteTarget: DraftPost? = nil
        /// Every segment of a thread, in order, so Undo rebuilds the whole chain and not just
        /// its first post. `allSegments` in the composer is `threadSegments + [current text]`,
        /// so restoring splits it back that way.
        var draftSegments: [String]? = nil
        /// An undone new poll's options, so its composer reopens as the poll it was.
        var pollOptions: [String]? = nil
        /// The post a reply answers, so Undo reopens the composer still pointed at it.
        var replyParent: DraftPost? = nil
    }
    /// One per held action, each with its own Undo, oldest first.
    @State private var undoToasts: [UndoPostToast] = []
    private static let visibleUndoToasts = 4
    // Not observed: the root only calls it and reads a deadline inside handlers. Observing it
    // re-ran the feed and profile roots twice per like, repost or vote (audit 2026-11-27 P4);
    // the countdowns watch it in their own small views (`KaPostCountdownSwitch`).
    private var scheduler: KaPostsActionScheduler { .shared }
    @ObservedObject private var indexerHealth = KaPostsIndexerHealth.shared
    @Environment(\.hubSectionHidden) private var hubHidden

    struct PosterProfileTarget: Identifiable {
        let id = UUID()
        let address: String
        var pubkey: String? = nil
    }

    /// What this KaPostsView is the root of: the feed (Feed tab) or your own profile (Profile
    /// tab). Both share every handler and presenter below, so a post tapped on your profile
    /// opens, quotes and replies exactly as it does in the feed.
    enum RootMode { case feed, myProfile }
    private let rootMode: RootMode

    init(rootMode: RootMode = .feed) {
        self.rootMode = rootMode
    }

    var body: some View {
        // Inside Posts every author's avatar may be looked up (owner, 2026-11-30, as K Android
        // build 13): feed, threads, profiles, search, notifications.
        postsBody.environment(\.avatarLooksUpAnyone, true)
            // the @'s recent posters are this account's only (audit 2026-12-10-5 L3)
            .onAppear { KaPostMentionSources.watchAccount() }
    }

    @ViewBuilder
    private var postsBody: some View {
        // No KaPost indexer on this network (testnet has none yet): say so, rather than run a
        // feed that can only spin. The feed's tasks live on `feedBody`, so none of them start.
        if KaPostsAPIClient.hasIndexer {
            feedBody
        } else if rootMode == .myProfile {
            // Profile is the way into Settings, where Testnet is switched off again
            KaPostsUnavailableProfile()
        } else {
            KaPostsUnavailableView()
        }
    }

    private var feedBody: some View {
        ZStack(alignment: .leading) {
            feedLayer
        }
        // Full screen, not a sheet: these are places you navigate to inside KaPosts, and each
        // carries the feed's own dot/balance header. A card sheet leaves that header parked an
        // inch lower than the one it replaces, which reads as the chrome moving every time you
        // open something. Android runs these as full-screen windows for the same reason.
        .fullScreenCover(item: $menuSheet) { item in
            Group {
                switch item {
                case .saved(let page):
                    savedScreen(page)
                case .search:
                    KaPostsSearchView(
                        onOpenPost: { txId in
                            // The same route a shared link takes: a search result can be older
                            // than the loaded feed, and openSharedPost is what knows how to go
                            // and find one that is not already in memory.
                            Task { await openSharedPost(txId: txId) }
                        },
                        onOpenProfile: { address, pubkey in
                            // the pubkey from the author's posts: without it the profile can't
                            // load their posts, replies or counts, nor follow on chain
                            openPosterProfile(address: address, pubkey: pubkey)
                        }
                    )
                }
            }
            // Quote from a Bookmarks / my-Profile cell: presented from INSIDE this sheet,
            // since the presenter of this sheet is already busy presenting it.
            .fullScreenCover(item: $menuQuoteComposerTarget, onDismiss: { clearRestoredComposerDraft() }) { target in
                quoteComposerSheet(for: target)
            }
            .fullScreenCover(item: $menuReplyComposerTarget, onDismiss: { clearRestoredComposerDraft() }) { target in
                replyComposerSheet(for: target)
            }
            // Tip on a Bookmarks post, from inside this cover too (audit 2026-12-01-3 P1).
            .sheet(item: $menuTipTarget) { target in
                tipSheet(target)
            }
            .fullScreenCover(item: $menuEngagementTarget) { target in
                KaPostEngagementView(post: target)
                    .kaPostsSlideCover { menuEngagementTarget = nil }
            }
            .kaPostsSlideCover { menuSheet = nil }
        }
        // A tab tapped on the dock copy over one of these screens (`KaPostsDockCopy`).
        .onReceive(NotificationCenter.default.publisher(for: .kaPostsCloseCovers)) { note in
            closeAllCovers()
            // Profile's bell, Share and Edit Profile go too: the route switched tabs under them, and the tap
            // seemed to do nothing. The bell's own route keeps it (audit 2026-12-07 L16).
            if rootMode == .myProfile {
                closeProfileSheets(keepingBell: note.userInfo?[Self.closeCoversKeepsBell] as? Bool == true)
            }
        }
        // Feed tapped on the dock: back to the top of the feed.
        .onReceive(NotificationCenter.default.publisher(for: .kaPostsScrollFeedToTop)) { _ in
            guard rootMode == .feed else { return }
            pendingScrollToFeedTop = true
        }
    }

    /// Every full-screen KaPosts screen this view presents, closed at once and without the
    /// slide: the dock copy was tapped, and the tab underneath is what should show. A reply
    /// typed under a thread is kept, as it is when the thread is closed with Back.
    private func closeAllCovers() {
        // a sheet that can't be swiped away (a tip going out) is never closed under it: what's below waits (audit
        // 2026-12-08-4 M2)
        guard TabSheets.canClose else { return }
        // iOS still slid the screens down when they were stacked (a post opened from a profile,
        // a menu screen), whatever the transaction said: leaving KaPost for another dock tab
        // looked like the screen falling away (owner, 2026-11-25: "it should just take me to the
        // chat with the same transition as going from chat to profile"). So when one of KaPost's
        // screens is up, UIKit closes the whole stack first, without animation, and the state
        // below follows it.
        // the feed's own composers too (New Post, a quote, a reply, a tip, the funding sheet): left up, the route
        // switched tabs under them and the tap looked dead (audit 2026-12-07-3 M7)
        let anyCoverOpen = menuSheet != nil || profileTarget != nil
            || engagementTarget != nil || threadEngagementTarget != nil
            || profileEngagementTarget != nil || menuEngagementTarget != nil
            || detailTarget != nil || profileDetailTarget != nil || myPhotoPreview != nil
            || newPostComposer != nil || quoteComposerTarget != nil || replyComposerTarget != nil
            || tipTarget != nil || showComposeFundingSheet
            // and those over Profile and a thread or menu screen (audit 2026-12-07-4 M4)
            || profileQuoteComposerTarget != nil || profileReplyComposerTarget != nil
            || threadQuoteComposerTarget != nil || threadReplyComposerTarget != nil
            || menuQuoteComposerTarget != nil || menuReplyComposerTarget != nil
        if anyCoverOpen {
            // A reply or quote being written over them goes to Drafts first, as its X's Save Draft
            // would (audit 2026-12-07 M13).
            NotificationCenter.default.post(name: .kaPostsComposersKeepDrafts, object: nil)
            Self.dismissPresentedStackWithoutAnimation()
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            menuSheet = nil
            profileTarget = nil
            profileQRAddress = nil
            posterProfileFollowListKind = nil
            isLoadingPosterProfile = false
            engagementTarget = nil
            threadEngagementTarget = nil
            profileEngagementTarget = nil
            menuEngagementTarget = nil
            threadStack = []
            profileThreadStack = []
            profilesBelow = []
            deletedUnderneath = []
            detailTarget = nil
            profileDetailTarget = nil
            myPhotoPreview = nil
            profilePhotoPreview = nil
            newPostComposer = nil
            quoteComposerTarget = nil
            replyComposerTarget = nil
            tipTarget = nil
            showComposeFundingSheet = false
            profileQuoteComposerTarget = nil
            profileReplyComposerTarget = nil
            threadQuoteComposerTarget = nil
            threadReplyComposerTarget = nil
            menuQuoteComposerTarget = nil
            menuReplyComposerTarget = nil
            // and the tip and funding sheets those screens show (audit 2026-12-08 L28)
            profileTipTarget = nil
            threadTipTarget = nil
            menuTipTarget = nil
            showReplyFundingSheet = false
        }
        KaPostsSlideSnapshot.reset()
        releaseClosedPins()
    }

    /// The bell, from a notification: over Profile itself, so Settings or a follow list open on it goes first
    /// (audit 2026-12-03 L10), as does a post.
    private func openBellFromRoute() {
        // Settings or a sheet holding something that can't be swiped away (the backup steps, an NFC backup, a wipe): the
        // bell waits for it, never popping it (audit 2026-12-08-6 M11)
        guard TabSheets.canClose else {
            TabSheets.whenFree("bellRoute") { openBellFromRoute() }
            return
        }
        NotificationsRoute.pending = false
        // Share or Edit Profile up: SwiftUI shows no second sheet, and the bell was lost (audit 2026-12-07 L16)
        let covered = showSettings || profileFollowListKind != nil || showShareProfile || showProfileEditor || myPhotoPreview != nil
        myPhotoPreview = nil
        showSettings = false
        profileFollowListKind = nil
        showShareProfile = false
        showProfileEditor = false
        DispatchQueue.main.asyncAfter(deadline: .now() + (covered ? 0.55 : 0.35)) { showAllNotifications = true }
    }

    /// `kaPostsCloseCovers`' userInfo key: true for the bell's own route (`openBellFromRoute`).
    static let closeCoversKeepsBell = "keepsBell"

    /// Profile's sheets, closed for a route opening something elsewhere, with no slide. The bell's own
    /// route leaves them to `openBellFromRoute`, which waits for them.
    private func closeProfileSheets(keepingBell: Bool) {
        guard !keepingBell, TabSheets.canClose else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            showAllNotifications = false
            showShareProfile = false
            showProfileEditor = false
        }
    }

    /// For a link opened from outside: whatever this view has full screen closes. False with nothing open.
    private func closedCoversForLink() -> Bool {
        guard menuSheet != nil || profileTarget != nil || engagementTarget != nil || threadEngagementTarget != nil
                || profileEngagementTarget != nil || menuEngagementTarget != nil
                || detailTarget != nil || profileDetailTarget != nil || myPhotoPreview != nil else { return false }
        closeAllCovers()
        return true
    }

    /// Closes everything presented over the app's root at once, with no slide.
    private static func dismissPresentedStackWithoutAnimation() {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        guard let root = (windows.first(where: \.isKeyWindow) ?? windows.first)?.rootViewController,
              root.presentedViewController != nil else { return }
        UIView.performWithoutAnimation {
            root.dismiss(animated: false)
        }
    }

    /// Someone's profile, over the post it was opened from when there is one, else over the feed. Always over the feed, iOS
    /// put the post away for it and brought it back once the profile closed: the feed flashed and the post slid up again
    /// (2026-12-30).
    private func profileOver(post: Bool) -> Binding<PosterProfileTarget?> {
        Binding(get: { (detailTarget != nil) == post ? profileTarget(at: 0) : nil }, set: { if $0 == nil { closeProfile(at: 0) } })
    }

    private func profileTarget(at level: Int) -> PosterProfileTarget? {
        level < profilesBelow.count ? profilesBelow[level].target : (level == profilesBelow.count ? profileTarget : nil)
    }

    private func profileDetail(at level: Int) -> PostDetailTarget? {
        level < profilesBelow.count ? profilesBelow[level].detail : (level == profilesBelow.count ? profileDetailTarget : nil)
    }

    private func profileThread(at level: Int) -> [UUID] {
        level < profilesBelow.count ? profilesBelow[level].stack : (level == profilesBelow.count ? profileThreadStack : [])
    }

    /// Someone's profile, over whatever is on screen. From a post opened from a profile, that profile and its post stay under it.
    private func openPosterProfile(address: String, pubkey: String?) {
        kaPostsPresent {
            if profileDetailTarget != nil {
                // what's still loading for the one below is dropped (the epochs), and may start over once it's back
                posterPostsPage.isLoading = false
                posterRepliesPage.isLoading = false
                profilesBelow.append(ProfileLevel(
                    target: profileTarget, detail: profileDetailTarget, stack: profileThreadStack,
                    posts: posterProfilePosts, replies: posterProfileReplies, tab: posterProfileFeedTab,
                    postsPage: posterPostsPage, repliesPage: posterRepliesPage,
                    pubkey: posterProfilePubkey, resolvedPubkey: posterProfileResolvedPubkey, loadedId: posterProfileLoadedId,
                    followers: posterProfileFollowers, following: posterProfileFollowing
                ))
                profileDetailTarget = nil
                profileThreadStack = []
                posterProfilePosts = []
                posterProfileReplies = []
                posterProfileFeedTab = .posts
                posterProfileFollowers = nil
                posterProfileFollowing = nil
                posterProfileResolvedPubkey = nil
                posterProfilePubkey = nil
                posterProfileLoadedId = nil
                isLoadingPosterProfile = true
                posterPostsPage.reset()
                posterRepliesPage.reset()
            }
            profileTarget = PosterProfileTarget(address: address, pubkey: pubkey)
        }
    }

    /// Closes the profile at `level` and what's over it: what's under it comes back as it was.
    private func closeProfile(at level: Int) {
        guard profileTarget(at: level) != nil else { return }
        // its QR code and list of follows go with it, never onto the next one
        profileQRAddress = nil
        posterProfileFollowListKind = nil
        isLoadingPosterProfile = false
        profileDetailTarget = nil
        profileThreadStack = []
        if level > 0 {
            let below = profilesBelow[level - 1]
            profilesBelow.removeLast(profilesBelow.count - (level - 1))
            // past the epochs of the one that closed, so nothing of its late answers lands here
            let epochs = (posterPostsPage.epoch + 1, posterRepliesPage.epoch + 1)
            profileTarget = below.target
            profileDetailTarget = below.detail
            profileThreadStack = below.stack
            posterProfilePosts = below.posts
            posterProfileReplies = below.replies
            posterProfileFeedTab = below.tab
            posterPostsPage = below.postsPage
            posterRepliesPage = below.repliesPage
            posterPostsPage.epoch = epochs.0
            posterRepliesPage.epoch = epochs.1
            posterProfilePubkey = below.pubkey
            posterProfileResolvedPubkey = below.resolvedPubkey
            posterProfileLoadedId = below.loadedId
            posterProfileFollowers = below.followers
            posterProfileFollowing = below.following
            shownProfileId = below.target?.id
        } else {
            profilesBelow = []
            profileTarget = nil
        }
        // the post under it was deleted meanwhile: nothing left to read there
        if let shown = visibleThreadStack.last, deletedUnderneath.contains(shown) { closeThread() }
        releaseClosedPins()
    }

    /// The post opened from the profile at `level` (`mine`: from your own, at the bottom of the Profile tab).
    private func threadOver(level: Int, mine: Bool) -> Binding<PostDetailTarget?> {
        Binding(get: { (profileTarget(at: level) == nil) == mine ? profileDetail(at: level) : nil }, set: { new in
            guard new == nil, profileDetail(at: level) != nil else { return }
            if level < profilesBelow.count { closeProfile(at: level + 1) }
            profileDetailTarget = nil
            profileThreadStack = []
        })
    }

    /// Its cover, with the next profile over it.
    private func profileThreadCover(_ target: PostDetailTarget, level: Int) -> some View {
        // The TOP of this surface's stack, not the item that presented it - pushing a
        // comment or jumping to an ancestor swaps what is drawn without re-presenting.
        let stack = profileThread(at: level)
        return postDetailSheet(postId: stack.contains(target.id) ? (stack.last ?? target.id) : target.id, level: level)
            .kaPostsSlideCover(closes: { popThreadCloses }) { popThread() }
            .fullScreenCover(item: Binding(get: { profileTarget(at: level + 1) },
                                           set: { if $0 == nil { closeProfile(at: level + 1) } })) {
                posterProfileCover($0, level: level + 1)
            }
    }

    private func posterProfileCover(_ target: PosterProfileTarget, level: Int = 0) -> AnyView {
        AnyView(
            posterProfileSheet(for: target, level: level)
                .kaPostsSlideCover { closeProfile(at: level) }
                .onAppear { if profileTarget?.id == target.id { shownProfileId = target.id } }
        )
    }

    /// `state` for the screen on top alone: the same one under it, presenting already, would try to show it too.
    private func onlyOnTop<Value>(_ isTop: @escaping () -> Bool, _ state: Binding<Value?>) -> Binding<Value?> {
        Binding(get: { isTop() ? state.wrappedValue : nil }, set: { if isTop() { state.wrappedValue = $0 } })
    }

    /// Whether the profile at `level` (your own: `mine`) is the one its actions are for.
    private func isTopProfile(_ level: Int, mine: Bool = false) -> Bool {
        level == profilesBelow.count && (profileTarget == nil) == mine
    }

    /// Whether the open post at `level` (nil: over the feed) is.
    private func isTopThread(_ level: Int?) -> Bool {
        if let level { return level == profilesBelow.count && profileDetailTarget != nil }
        return profilesBelow.isEmpty && profileTarget == nil && profileDetailTarget == nil
    }

    private var feedLayer: some View {
        VStack(spacing: 0) {
            if rootMode == .myProfile {
                myProfileSheet
            } else {
                feedTabBar
                // Following, Feed and Popular stacked, the one picked by the feed button beside the
                // title shown, fading in (owner's call, 2026-11-23: no sideways slide or swipe). The
                // others stay alive underneath, so each keeps its place and its loaded posts.
                ZStack {
                    ForEach(FeedTab.allCases, id: \.self) { tab in
                        let shown = selectedFeed == tab
                        // A hidden feed isn't redrawn until it's picked again (`KaPostsHiddenFreeze`):
                        // every update to the screen rebuilt all three (2026-11-25 smoothness sweep).
                        // Frozen too while Posts is kept alive behind another Hub section (P8).
                        KaPostsHiddenFreeze(shown: shown && !hubHidden) { feedContent(for: tab) }
                            .equatable()
                            .safeAreaInset(edge: .top, spacing: 0) { indexerDownNotice }
                            .opacity(shown ? 1 : 0)
                            .allowsHitTesting(shown)
                            .accessibilityHidden(!shown)
                            .zIndex(shown ? 1 : 0)
                    }
                }
            }
        }
        .overlay(alignment: .bottom) {
            if rootMode == .feed {
                createPostButton
            }
        }
        .overlay { if rootMode == .feed { PanelMenuOverlay(menu: titleMenu) } }
        .overlay(alignment: .bottom) {
            toastOverlay
        }
        // Full screen like every other KaPosts screen. As a card sheet it started below the
        // status bar with rounded top corners, which clipped the connection dot in its own
        // header into a crescent and left the composer looking like a panel over the feed
        // rather than the screen it is.
        .fullScreenCover(item: $newPostComposer, onDismiss: { composerClosed() }) { item in
            KaPostComposerView(
                onPost: { text in
                    schedulePost(text: text)
                },
                onPostThread: { segments in
                    scheduleThread(segments)
                },
                onPostPoll: { question, options, closesAt in
                    schedulePoll(question: question, options: options, closesAt: closesAt)
                },
                onSchedulePost: { text, date in
                    scheduleDelayedPost(text: text, at: date)
                },
                initialText: item.text,
                initialThreadSegments: item.segments,
                initialPollOptions: item.pollOptions
            )
        }
        .sheet(item: $tipTarget) { target in
            tipSheet(target)
        }
        // the app's panels, never a system alert (audit 2026-12-10-6 UI4)
        .panelNotice("Posts", actionNoticeBinding)
        .panelQuestion("Posts", note: actionError ?? "", isPresented: unconfirmedThreadQuestionShown, choices: [
            .init(title: "Save as Draft", icon: "doc.text") { settleUnconfirmedThread(saveDraft: true) },
            .init(title: "Not Now", icon: "xmark", startsGroup: true) { settleUnconfirmedThread(saveDraft: false) },
        ])
        .sheet(isPresented: $showComposeFundingSheet) {
            // Zero-balance gate: presented INSTEAD of the post composer (see
            // `createPostButton`) - auto-dismisses once the chatting balance turns positive.
            ZeroBalanceFundingSheetView()
        }
        .fullScreenCover(item: profileOver(post: false)) { posterProfileCover($0) }
        .fullScreenCover(item: $detailTarget) { target in
            // The TOP of the stack, not the item that triggered presentation - pushing a reply
            // changes the stack without re-presenting the cover. But the cover's first frame
            // can read the stack as it was before the tap (empty, or the last thread's): then
            // it's the post that was tapped, or it flashed "This post could not be loaded" for a
            // frame or two on every open (owner, 2026-11-25).
            postDetailSheet(postId: threadStack.contains(target.id) ? (threadStack.last ?? target.id) : target.id)
                .kaPostsSlideCover(closes: { popThreadCloses }) { popThread() }
                // set once it has appeared, not cleared by a screen over it: that isn't a dropped cover
                .onAppear { detailCoverOnScreen = true }
                .fullScreenCover(item: profileOver(post: true)) { posterProfileCover($0) }
        }
        .fullScreenCover(item: $engagementTarget) { target in
            KaPostEngagementView(post: target)
                .kaPostsSlideCover { engagementTarget = nil }
        }
        .fullScreenCover(item: $quoteComposerTarget, onDismiss: { composerClosed() }) { target in
            quoteComposerSheet(for: target)
        }
        .fullScreenCover(item: $replyComposerTarget, onDismiss: { composerClosed() }) { target in
            replyComposerSheet(for: target)
        }
        // Tapping an @mention anywhere in KaPosts (feed, thread detail, profiles - sheets
        // inherit this environment) resolves the KNS domain and opens that user's profile.
        // Every other link keeps the system behavior.
        .environment(\.openURL, OpenURLAction { url in
            // every other link goes through K's router: kasshi.io opens in K, K's own links stay in K (audit 2026-12-10-6)
            guard url.scheme == "kachat-mention" else { KaChatLinkRouter.openAnywhere(url); return .handled }
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let domain = url.host ?? url.absoluteString
                .replacingOccurrences(of: "kachat-mention://", with: "")
            let signed = components?.queryItems?.first { $0.name == "pk" }?.value?
                .split(separator: ",").map(String.init) ?? []
            let signedForToken = components?.queryItems?.first { $0.name == "one" }?.value
            openMentionProfile(domain: domain, signed: signed, signedForToken: signedForToken)
            return .handled
        })
        .task {
            // What the translation service can actually serve, so a reader whose language this
            // deployment does not carry is never offered a Translate link that can only fail.
            // No-op after the first answer unless the service URL changed.
            PostTranslationService.shared.refreshSupportedLanguages()
            // The profile tab loads its own posts (myProfileSheet's tasks); the feed, the
            // scheduled posts and the deep links are the Feed tab's.
            guard rootMode == .feed else { return }
            // Posts a kill left unfinished are drafts now.
            heldPosts.recover()
            // Cold-start compose link: first, so the composer doesn't wait on the feed loading.
            presentPendingComposeLink()
            // The same for a profile asked for while Posts wasn't running (User Info's See All
            // Posts, an @mention): this view mounts after `.openKaPostsProfile` was posted, so it
            // was missed and the feed stayed up (owner, 2026-12-02).
            presentPendingProfile()
            // Cold-start shared-post link: consume whatever arrived before this view existed,
            // first and in its own Task, so it neither waits on the feed nor ends with this task
            // cancelled (audit 2026-12-06 L24). After the tab switch has landed, as the other links.
            if let pending = KaPostsDeepLink.pendingPostTxId {
                KaPostsDeepLink.pendingPostTxId = nil
                Task {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    await openSharedPost(txId: pending)
                }
            }
            if let myAddress = WalletManager.shared.currentWallet?.publicAddress {
                followStore.removeIfPresent(myAddress)
            }
            // Closing a post (any full-screen cover) brings the feed back on screen and runs this
            // task again: the loads below run at most every 30 s while the feed has posts
            // (audit 2026-12-06 L27).
            let loadedMoment = feedTaskLoadedAt.map { Date().timeIntervalSince($0) < 30 } ?? false
            if remotePosts.isEmpty || !loadedMoment {
                // Coming back to the tab keeps the pages already scrolled in (a reset threw them
                // away, and the reader's place with them): page one is re-pulled only when nothing is
                // loaded or it has gone stale, otherwise just the newer posts are looked for.
                if remotePosts.isEmpty || !FeedLoadGates.isFresh(loadGates.feedLoadedAt) {
                    // Restore the local follow set from the on-chain graph (survives reinstalls).
                    followStore.syncFromChain()
                    await loadFeed()
                } else {
                    await checkForNewPosts()
                }
                // Popular ranked in the background (on Wi-Fi, or with Popular open), so switching to
                // it shows the finished order.
                Task { await deepenPopularRanking() }
                scheduledStore.reloadForCurrentWallet()
                await scheduledStore.sendDueLocally()
                await scheduledStore.refreshFromServer()
                if !Task.isCancelled { feedTaskLoadedAt = Date() }
            }
            if KaPostsDeepLink.pendingOpenScheduled {
                KaPostsDeepLink.pendingOpenScheduled = false
                openSaved(.scheduled)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .openKaPost)) { notification in
            guard rootMode == .feed else { return }
            // Open over a thread it's the next page of it; over a profile, Search or Bookmarks it can't come up
            // from under them, so those close first (audit 2026-12-03 M8). With no thread open it waits as the
            // other links do: a cover presented from a tab still coming on screen is dropped (audit 2026-12-06 M17).
            // A feed composer up: SwiftUI drops a second cover, so the post or Scheduled waits for it to
            // close (`composerClosed`), as a compose link does (audit 2026-12-07 M14).
            if !composerFreeForLink {
                if let txId = notification.userInfo?["txId"] as? String { KaPostsDeepLink.pendingPostTxId = txId }
                return
            }
            let threadOpen = detailTarget != nil || profileDetailTarget != nil
            // Push-tap variants: a pending post id or the Scheduled screen (notifications are
            // behind Profile's bell, `NotificationsRoute`).
            if let txId = notification.userInfo?["txId"] as? String ?? KaPostsDeepLink.pendingPostTxId {
                if !threadOpen { _ = closedCoversForLink() }
                let wait: UInt64 = threadOpen ? 0 : 350_000_000
                KaPostsDeepLink.pendingPostTxId = nil
                Task {
                    if wait > 0 { try? await Task.sleep(nanoseconds: wait) }
                    await openSharedPost(txId: txId)
                }
                return
            }
            // Scheduled and a compose link never open over a thread: it closes first and they wait, as with
            // anything else open (audit 2026-12-07 L15).
            let closed = closedCoversForLink()
            if KaPostsDeepLink.pendingOpenScheduled {
                openPendingScheduled(after: closed ? 0.35 : 0)
            } else {
                presentPendingComposeLink()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .openKaPostsProfile)) { _ in
            guard rootMode == .feed else { return }
            // waits for a feed composer to close, as a post does (audit 2026-12-07 M14)
            guard composerFreeForLink else { return }
            _ = closedCoversForLink()
            presentPendingProfile()
        }
        .onChange(of: selectedFeed) { tab in
            // Feed <-> Popular share the global feed: keep every page already scrolled in
            // (Popular is just a re-sort of the same set). Only a real source change - to or
            // from Following - swaps the source, back to what it had when left.
            let source = feedSource(for: tab)
            guard source != loadedFeedSource || remotePosts.isEmpty else {
                // Already have the feed; Popular still needs its window deepened before its
                // order is meaningful.
                Task { await deepenPopularRanking() }
                return
            }
            // Outside the cycle button's animation: only the fade between the feeds animates,
            // never a diff of the lists.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            let fresh = withTransaction(transaction) { switchFeedSource(to: source) }
            Task {
                // Back to a source left a moment ago: only the newer posts are looked for, as
                // coming back to the tab does. First visit or gone stale: page one.
                if fresh {
                    await checkForNewPosts()
                } else {
                    await loadFeed()
                }
                await deepenPopularRanking()
            }
        }
        // Popular's sweep pages only while the feed is on screen in the Feed tab
        // (`popularSweepAllowed`, checked between passes).
        .onAppear { popularSweep.feedOnScreen = true }
        .onDisappear { popularSweep.feedOnScreen = false }
        .onReceive(KaPostsDockRouter.shared.kaPostsOnScreen) { onScreen in
            popularSweep.dockOnFeed = onScreen
        }
        .onReceive(KaPostsLiveChainFeed.shared.$posts) { mergeLivePosts($0) }
        .onReceive(KaPostsLiveChainFeed.shared.$amendments) { applyLiveAmendments($0) }
        // Bookmarks and reposts are shared by every KaPostsView (Feed and Profile): a change
        // made in one shows on every copy of the post in the others.
        .onReceive(KaPostsBookmarkStore.shared.changes) { change in
            mutatePosts(remoteId: change.postId) { $0.bookmarkedByMe = change.isOn }
        }
        .onReceive(NotificationCenter.default.publisher(for: KaPostRepostOrigins.originFound)) { _ in
            repostOriginsSeen &+= 1
            // a repost of a repost now names its post: fetch that post's full copy
            fetchRepostOriginals(remotePosts + posterProfilePosts + myProfileRemotePosts)
        }
        .onReceive(KaPostsRepostStore.shared.changes) { change in
            // a plain repost's row stands for the post it reposted (`repostSubject`)
            mutatePosts(where: { Self.repostSubject($0)?.id == change.postId }) { post in
                guard post.repostedByMe != change.isOn else { return }
                post.repostedByMe = change.isOn
                post.reposts = max(0, post.reposts + (change.isOn ? 1 : -1))
            }
        }
        // The indexer's back: the real feed, with counts and everything it missed.
        .onReceive(NotificationCenter.default.publisher(for: .kaPostsIndexerAvailabilityChanged)) { _ in
            guard !indexerHealth.isDown else { return }
            // Everything loaded during the outage counts as stale, so each screen asks again.
            loadGates.reset()
            stashedFeeds = [:]
            Task {
                await loadFeed()
                if !myProfileRemotePosts.isEmpty { await reloadMyProfileIfStale() }
            }
        }
        // Account switches, watched by a tiny view of their own so the wallet's other changes
        // (the balance) don't re-run this body.
        .background(KaPostsWalletSwitchWatcher {
            // Account switch: every surface's cursor belongs to the old identity (K responses
            // are decorated per requesterPubkey), so drop the lot and start over. The epoch
            // bumps make any in-flight page drop its result instead of appending.
            PostTranslationService.shared.reset()
            // Popular's frozen order (and every memoised feed) belonged to the old account.
            feedMemos.reset()
            // Held 5-second actions were the old account's: dropped, with their Undo toast.
            scheduler.cancelAll()
            undoToasts = []
            if rootMode == .feed { heldPosts.recover() }
            loadGates.reset()
            pendingNewPosts = []
            chainResolvedPosts = []
            pinnedOpenedIds = []
            repostOriginals = [:]
            repostOriginalsFetching = []
            feedTaskLoadedAt = nil
            feedPage.reset()
            myPostsPage.reset()
            myRepliesPage.reset()
            posterPostsPage.reset()
            posterRepliesPage.reset()
            threadPages.removeAll()
            remotePosts = []
            stashedFeeds = [:]
            myProfileRemotePosts = []
            myProfileRemoteReplies = []
            posterProfilePosts = []
            posterProfileReplies = []
            for level in profilesBelow.indices {
                profilesBelow[level].posts = []
                profilesBelow[level].replies = []
            }
            loadedFeedSource = nil
            if rootMode == .feed {
                Task { await loadFeed() }
            }
        })
    }

    // MARK: - Feed header (the title and the feed button)


    private var feedTabBar: some View {
        VStack(spacing: 0) {
            // The title is drawn here as fixed chrome rather than by the nav bar. A system
            // .large title belongs to the scroll view underneath it, so a pull-to-refresh
            // stretched it down through the chrome below. Above the scroll view, nothing but
            // the feed moves. The hamburger sits before it.
            HStack(spacing: 12) {
                feedPickerTitle
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
            Divider()
        }
        // Search top right (owner, 2026-12-02: no menu up here). Bookmarks, Drafts and Scheduled are in
        // the action button (`createPostButton`), Muted and Blocked in Settings > Chats & Posts.
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Haptics.impact(.light)
                    kaPostsPresent { menuSheet = .search }
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel(Text("Search"))
            }
        }
    }

    private func openSaved(_ page: SavedPage) {
        kaPostsPresent { menuSheet = .saved(page) }
    }

    /// Bookmarks, Drafts or Scheduled, whichever the action button opened, under its own title.
    private func savedScreen(_ savedPage: SavedPage) -> some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text(LocalizedStringKey(savedPage.rawValue))
                    .font(.largeTitle.weight(.bold))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
                Divider()
                Group {
                    switch savedPage {
                    case .bookmarks: bookmarksPage
                    case .drafts: draftsPage
                    case .scheduled: scheduledPage
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle(LocalizedStringKey(savedPage.rawValue))
            .navigationBarTitleDisplayMode(.inline)
            .kaPostsStatusChrome()
        }
    }

    /// The title is the way to the other feeds (owner, 2026-12-02; a cycle button beside it before):
    /// tap it and pick Following, Feed or Popular. The tab beside it says which one you're in.
    private var feedPickerTitle: some View {
        TitlePicker(title: "Posts", options: FeedTab.allCases, selection: $selectedFeed,
                    name: { $0.title }, icon: { $0.icon }, menu: titleMenu)
    }

    // MARK: - Feed content

    /// The indexer is what lists posts: while it's away the feed says why it isn't complete.
    @ViewBuilder
    private var indexerDownNotice: some View {
        if indexerHealth.isDown {
            Text("Posts' server isn't answering. Showing saved posts and new ones from the network.")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color(UIColor.systemBackground))
        }
    }

    /// New posts off the block stream while the indexer is down, into whichever feed is showing.
    /// The feed set aside gets them too (release audit), so it doesn't come back without them.
    private func mergeLivePosts(_ live: [KaPostsAPIClient.KPost]) {
        if let merged = livePostsMerged(live, into: remotePosts, source: loadedFeedSource) {
            remotePosts = merged
            fetchRepostOriginals(merged)
        }
        for (source, stashed) in stashedFeeds {
            if let merged = livePostsMerged(live, into: stashed.posts, source: source) {
                stashedFeeds[source]?.posts = merged
            }
        }
    }

    /// `list` with the new live posts on top, or nil when none are new to it.
    private func livePostsMerged(_ live: [KaPostsAPIClient.KPost], into list: [DraftPost],
                                 source: FeedSource?) -> [DraftPost]? {
        let known = Set(list.compactMap(\.remoteId))
        let following = KaPostsFollowStore.shared.following
        let fresh = live.filter { $0.parentPostId == nil && !known.contains($0.id) }.compactMap { post -> DraftPost? in
            guard let mapped = Self.mapRemotePost(post), !moderationStore.isHidden(mapped.posterAddress),
                  source != .following || following.contains(mapped.posterAddress) else { return nil }
            return mapped
        }
        guard !fresh.isEmpty else { return nil }
        return fresh.sorted { $0.timestamp > $1.timestamp } + list
    }

    /// Deletes and edits the block stream saw while the indexer is down, applied to the feed on
    /// screen (a saved page): without this a post deleted during the outage stayed until the
    /// indexer came back. Same rule as `KaPostsLiveChainFeed.amended`: only the post's own key
    /// counts, and an edit only inside the edit window and never on a poll. `@Published` sends
    /// the new value before storing it, so this works from the value given.
    /// Everywhere a copy of the post is held, not only the feeds: the open post's pin, comment
    /// trees, profile lists and `threadChains`, through `removePostEverywhere` and
    /// `mutatePosts(remoteId:)`. One read walk finds what changes; only those posts are written
    /// (Desktop's audit 2026-12-07 M12).
    private func applyLiveAmendments(_ amendments: [String: KaPostsLiveChainFeed.LiveAmendment]) {
        guard !amendments.isEmpty else { return }
        func amendment(for post: DraftPost) -> KaPostsLiveChainFeed.LiveAmendment? {
            guard let id = post.remoteId, let pubkey = post.posterPubkey else { return nil }
            return amendments[KaPostsLiveChainFeed.amendmentKey(postId: id, authorPubkey: pubkey)]
        }
        var deleted: [String: UUID] = [:]
        var edited: Set<String> = []
        func walk(_ list: [DraftPost]) {
            for post in list {
                if let remoteId = post.remoteId, let found = amendment(for: post) {
                    if let edit = found.edit {
                        var probe = post
                        if Self.applyLiveEdit(edit, to: &probe) { edited.insert(remoteId) }
                    } else if deleted[remoteId] == nil {
                        deleted[remoteId] = post.id
                    }
                }
                walk(post.comments)
            }
        }
        walk(posts)
        walk(remotePosts)
        // and the feed set aside, so a post deleted during the outage doesn't come back with it
        for stashed in stashedFeeds.values { walk(stashed.posts) }
        walk(posterProfilePosts)
        walk(posterProfileReplies)
        for below in profilesBelow { walk(below.posts); walk(below.replies) }
        walk(myProfileRemotePosts)
        walk(myProfileRemoteReplies)
        walk(chainResolvedPosts)
        for chain in threadChains.values { walk(chain) }
        for (remoteId, id) in deleted {
            removePostEverywhere(id: id, remoteId: remoteId)
        }
        for remoteId in edited where deleted[remoteId] == nil {
            mutatePosts(remoteId: remoteId) { post in
                guard let edit = amendment(for: post)?.edit else { return }
                _ = Self.applyLiveEdit(edit, to: &post)
            }
        }
    }

    /// A live edit put on `post` when it may be (not a poll, inside the edit window, newer than
    /// the text shown); false when it changed nothing.
    private static func applyLiveEdit(_ edit: (b64: String, mentions: [String], timestampMs: Int64),
                                      to post: inout DraftPost) -> Bool {
        guard post.poll == nil else { return false }
        let editedAt = Date(timeIntervalSince1970: TimeInterval(edit.timestampMs) / 1000)
        let sinceOriginal = editedAt.timeIntervalSince(post.timestamp)
        guard sinceOriginal >= 0, sinceOriginal <= KaPostsAPIClient.editWindow,
              editedAt > (post.editedAt ?? .distantPast),
              let bytes = Data(base64Encoded: edit.b64), let text = String(data: bytes, encoding: .utf8) else { return false }
        post.text = KaPostsAPIClient.stripMarker(text)
        post.editedAt = editedAt
        post.mentionedPubkeys = edit.mentions
        return true
    }

    @ViewBuilder
    private func feedContent(for tab: FeedTab) -> some View {
        let visiblePosts = posts(for: tab)
        if visiblePosts.isEmpty {
            // Wrapped in a ScrollView purely so pull-to-refresh works on an empty tab too -
            // the common bootstrap case while feeds are sparse.
            ScrollView {
                KaPostsOfflineNote()
                // A first page that failed says so, with a retry, instead of "No posts yet"
                // (audit 2026-12-10-5 M9).
                if let failure = feedPage.errorMessage, !feedPage.isLoading {
                    KaPostsLoadFailedView(message: failure) {
                        feedPage.prepareManualRetry()
                        Task { await loadFeed() }
                    }
                    .frame(maxWidth: .infinity, minHeight: 460)
                } else {
                    emptyState(for: tab)
                        .frame(maxWidth: .infinity, minHeight: 460)
                }
                // Everything fetched so far was filtered away (all muted, or - on Following -
                // none of it from accounts you follow locally) while the server still has
                // older pages. No auto-sentinel here: with nothing on screen it would walk the
                // whole history unattended, so this stays an explicit tap.
                if !feedPage.isLoading, feedPage.hasMore, feedPage.cursor != nil {
                    Button {
                        feedPage.prepareManualRetry()
                        Task { await loadFeedPage(reset: false) }
                    } label: {
                        Text("Load older posts")
                            .font(.subheadline.weight(.bold))
                            .foregroundColor(.accentColor)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else if feedPage.isLoading {
                    ProgressView()
                        .padding(.vertical, 12)
                }
            }
            .refreshable { await loadFeed() }
        } else {
            let triggerId = kaPostsPrefetchTriggerId(visiblePosts)
            ScrollViewReader { feedProxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    // Anchor for the "show new posts" jump - the pill's whole point is landing
                    // the reader on what just arrived.
                    Color.clear
                        .frame(height: 0)
                        .id(Self.feedTopAnchor)
                        // The lazy stack drops it once the top has scrolled out of view, and
                        // draws it again on the way back: the back-to-top button follows that.
                        .onAppear { if feedsAwayFromTop.contains(tab) { feedsAwayFromTop.remove(tab) } }
                        .onDisappear { if !feedsAwayFromTop.contains(tab) { feedsAwayFromTop.insert(tab) } }
                    KaPostsOfflineNote()
                    ForEach(visiblePosts) { post in
                        let posterName = posterDisplayName(post.posterAddress)
                        KaPostCellView(
                            post: post,
                            displayName: posterName,
                            avatarURLString: nil,
                            isFollowing: followStore.isFollowing(post.posterAddress),
                            commentCount: commentCount(of: post),
                            truncatesLongText: true,
                            repostLine: repostLine(for: post),
                            onOpenReposter: post.repostedBy.map { by in
                                { openPosterProfile(address: by.address, pubkey: by.pubkey) }
                            },
                            quotedDisplayName: post.quoted.map { posterDisplayName($0.posterAddress) },
                            quotedAvatarURLString: quotedAvatarURL(post),
                            onComment: { if canReply(to: post) { replyComposerTarget = post } },
                            onOpenThread: { openDetail(post) },
                            onMute: { moderationStore.mute(post.posterAddress) },
                            onBlock: { moderationStore.block(post.posterAddress) },
                            onBookmark: { toggleBookmark(post) },
                            onRetry: { retryPost(post) },
                            onViewEngagement: { kaPostsPresent { engagementTarget = post } },
                            onFollowToggle: { toggleFollowSubmitting(address: post.posterAddress, pubkey: post.posterPubkey) },
                            onOpenProfile: { openPosterProfile(address: post.posterAddress, pubkey: post.posterPubkey) },
                            onTip: { tip(post) },
                            onLike: { toggleLike(post) },
                            onDislike: { toggleDislike(post) },
                            onRepost: { handleRepostTap(post) },
                            onRepostAction: { handleRepostAction(post, $0) },
                            onOpenQuoted: { txId in Task { await openSharedPost(txId: txId) } },
                            onEdit: { editPost(post, newText: $0) },
                            onDelete: { deletePost(post) },
                            onPollVote: { votePoll(post, option: $0) }
                        )
                        .equatable()
                        // Thread-root probe: once per commented post, so the "View thread"
                        // affordance below can appear for other people's threads too.
                        // Only in the feed being read: the pages beside it are drawn too.
                        .task(id: "\(post.remoteId ?? "")|\(selectedFeed == tab)") {
                            guard selectedFeed == tab else { return }
                            await probeThreadRoot(post)
                        }
                        // Endless scroll: the row ~5 from the end pulls the next pages in,
                        // well before the user reaches the bottom.
                        .onAppear {
                            // The pages beside the one on screen are drawn too; only the feed
                            // being read pulls in more.
                            guard post.id == triggerId, selectedFeed == tab else { return }
                            Task { await loadFeedPage(reset: false) }
                        }
                        // X-style "View thread" under a thread root - opens the detail, where
                        // the full continuation renders as a connected Thread section.
                        if isThreadRoot(post) {
                            Button {
                                openDetail(post)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "text.append")
                                        .font(.caption2.weight(.semibold))
                                    Text("View thread")
                                        .font(.caption.weight(.semibold))
                                }
                                .foregroundColor(.accentColor)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(.leading, 68)
                            .padding(.top, 2)
                            .padding(.bottom, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Divider()
                            .padding(.leading, 68)
                    }
                    KaPostsLoadMoreFooter(state: feedPage) {
                        feedPage.prepareManualRetry()
                        Task { await loadFeedPage(reset: false) }
                    }
                    // room to scroll the last post and Load More out from under Post Actions
                    Color.clear.frame(height: 80)
                }
            }
            .refreshable { await loadFeed() }
            .overlay(alignment: .top) { newPostsPill }
            .overlay(alignment: .bottomTrailing) { backToTopButton(for: tab, using: feedProxy) }
            .onChange(of: pendingScrollToFeedTop) { shouldScroll in
                guard shouldScroll else { return }
                pendingScrollToFeedTop = false
                withAnimation(.easeOut(duration: 0.25)) {
                    feedProxy.scrollTo(Self.feedTopAnchor, anchor: .top)
                }
            }
            // Only while this feed is actually on screen: the task is torn down on a tab switch,
            // so nothing polls in the background.
            .task(id: loadedFeedSource) {
                // On the shared foreground beat (release audit B5), so the radio wakes once per
                // beat; on Wi-Fi's 30 s beat every other one, keeping the 60 s check.
                var lastCheck = Date()
                while !Task.isCancelled {
                    await ForegroundBeat.sleepUntilNextBeat(offset: 1.1)
                    guard !Task.isCancelled else { return }
                    guard Date().timeIntervalSince(lastCheck) >= Self.newPostsCheckInterval - 5 else { continue }
                    // The task survives backgrounding (the view is still "on screen" to SwiftUI),
                    // so this is the foreground half of the promise above: no network from a
                    // feed nobody is looking at. The next tick after resume picks it up.
                    guard UIApplication.shared.applicationState == .active else { continue }
                    // Each feed page carries this task; only the one on screen asks.
                    guard selectedFeed == tab else { continue }
                    // Kaspa Hub keeps KaPost alive (hidden) once left, so the task isn't torn
                    // down there: it asks only while KaPost is the screen showing.
                    guard rootMode != .feed || popularSweep.dockOnFeed else { continue }
                    lastCheck = Date()
                    await checkForNewPosts()
                }
            }
            }
        }
    }

    private static let feedTopAnchor = "kaPostsFeedTop"

    /// Back to the top of the feed (owner, 2026-11-27): the chat's jump-to-newest button turned
    /// up, beside Post Actions, once the top has scrolled away.
    @ViewBuilder
    private func backToTopButton(for tab: FeedTab, using proxy: ScrollViewProxy) -> some View {
        if feedsAwayFromTop.contains(tab) {
            Button {
                Haptics.impact(.light)
                withAnimation(.easeOut(duration: 0.3)) {
                    proxy.scrollTo(Self.feedTopAnchor, anchor: .top)
                }
                // The lazy feed only estimates the height of posts it hasn't drawn, so a long jump
                // can land short of the top: jump again until the top is really there.
                func settle(_ attempt: Int) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        guard attempt < 3, feedsAwayFromTop.contains(tab) else { return }
                        proxy.scrollTo(Self.feedTopAnchor, anchor: .top)
                        settle(attempt + 1)
                    }
                }
                settle(0)
            } label: {
                Circle()
                    .fill(.regularMaterial)
                    .overlay(Circle().stroke(KPalette.hairline, lineWidth: 0.8))
                    .shadow(color: Color.black.opacity(0.12), radius: 10, x: 0, y: 5)
                    .frame(width: 40, height: 40)
                    .overlay(
                        Image(systemName: "chevron.up")
                            .font(.scaled(size: 15, weight: .semibold))
                            .foregroundColor(.primary)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Back to Top"))
            // at the right, just above the 56 pt Post Actions pill (16 pt off the bottom): level
            // with it, a long language's pill title ran under this (audit 2026-12-17-2)
            .padding(.trailing, 20)
            .padding(.bottom, 16 + 56 + 12)
            .transition(.opacity.combined(with: .scale(scale: 0.8)))
        }
    }

    // MARK: - New posts

    /// How often the visible feed asks whether anything newer exists.
    ///
    /// One page, and only while the feed is actually on screen and the app is in the foreground -
    /// this is the same cadence as the app's fallback message poll, chosen so a social feed still
    /// feels current without becoming a background data drain on cellular.
    private static let newPostsCheckInterval: TimeInterval = 60

    /// The floating "Show N new posts" pill, X-style.
    ///
    /// Floating rather than a row in the list: a row only exists where it was inserted, so a
    /// reader who has scrolled past it never learns there is anything new. This stays put.
    @ViewBuilder
    private var newPostsPill: some View {
        if !pendingNewPosts.isEmpty {
            Button {
                Haptics.impact(.light)
                showPendingNewPosts()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.up")
                        .font(.caption.weight(.bold))
                    // One Text per form, each its own key (audit 2026-11-24 #31).
                    (pendingNewPosts.count == 1
                     ? Text("Show 1 new post")
                     : Text("Show \(pendingNewPosts.count) new posts"))
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundColor(.black) // black on the accent (audit 2026-12-10-6 UI3)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(Capsule().fill(Color.accentColor))
                .shadow(color: Color.black.opacity(0.25), radius: 8, x: 0, y: 3)
            }
            .buttonStyle(.plain)
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    /// Asks whether anything newer than the top of the loaded feed exists, without touching what
    /// is on screen.
    ///
    /// Deliberately page ONE only: this answers "is there anything new", not "fetch everything I
    /// missed". Pulling the gap in full would be a lot of requests for a question with a yes/no
    /// answer, and tapping the pill refreshes properly anyway.
    private func checkForNewPosts() async {
        guard !loadGates.checkingForNewPosts, !feedPage.isLoading, !remotePosts.isEmpty else { return }
        loadGates.checkingForNewPosts = true
        defer { loadGates.checkingForNewPosts = false }

        let source = feedSource(for: selectedFeed)
        guard source == loadedFeedSource else { return }
        let known = Set(remotePosts.compactMap(\.remoteId))
        guard !known.isEmpty else { return }
        // A refresh, tab switch or account change while this is out bumps the epoch: what this
        // check found belongs to a feed that is gone.
        let epoch = feedPage.epoch

        do {
            let page: (posts: [KaPostsAPIClient.KPost], pagination: KaPostsAPIClient.KPagination?)
            switch source {
            case .following:
                page = try await KaPostsAPIClient.shared.fetchFollowingFeed(limit: KaPostsPaginator.pageSize, before: nil)
            case .global:
                page = try await KaPostsAPIClient.shared.fetchGlobalFeed(limit: KaPostsPaginator.pageSize, before: nil)
            }
            // The feed may have been refreshed or switched while this was in flight.
            guard feedPage.epoch == epoch, source == loadedFeedSource, !feedPage.isLoading else { return }
            let fresh = page.posts
                .filter { !known.contains($0.id) }
                .compactMap { Self.mapRemotePost($0) }
                .filter { !moderationStore.isHidden($0.posterAddress) }
            guard !fresh.isEmpty else { return }
            pendingNewPostsHaveGap = page.pagination?.hasMore == true && !page.posts.contains { known.contains($0.id) }
            withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                pendingNewPosts = fresh
            }
        } catch {
            // A failed check is silent: it is a background question, and the feed on screen is
            // still perfectly usable.
            AppLog.log("%@", "[KaPosts] New-post check failed: \(error.localizedDescription)")
        }
    }

    /// Splices the held posts in at the top, on request.
    private func showPendingNewPosts() {
        guard !pendingNewPosts.isEmpty else { return }
        // The whole page was new: posts between it and the feed were never fetched.
        if pendingNewPostsHaveGap {
            pendingNewPostsHaveGap = false
            pendingScrollToFeedTop = true
            Task { await loadFeedPage(reset: true) }
            return
        }
        let known = Set(remotePosts.compactMap(\.remoteId))
        let additions = pendingNewPosts.filter { post in
            guard let id = post.remoteId else { return true }
            return !known.contains(id)
        }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
            remotePosts = additions + remotePosts
            pendingNewPosts = []
        }
        resolveIdentities(for: additions)
        fetchRepostOriginals(additions)
        pendingScrollToFeedTop = true
    }

    /// How many ranked posts Popular wants under it before its top row means anything.
    ///
    /// The indexer has no popularity endpoint - every feed comes back reverse-chronological - so
    /// Popular can only rank what the client has actually pulled. Ranking one 50-row page made
    /// "most popular" mean "the most-liked of the last few dozen posts", and a genuinely big post
    /// from last week never appeared. Popular therefore sweeps this far back before it trusts its
    /// own order.
    private static let popularRankingDepth = 300
    /// Request budget for one sweep pass. `KaPostsPaginator` follows the server's cursors, so
    /// each pass is up to this many round-trips; the loop below runs passes until it reaches
    /// `popularRankingDepth`, the feed is exhausted, or the user leaves the tab.
    private static let popularSweepRequestsPerPass = 6
    /// Hard ceiling on passes. Heavily-filtered stretches of history (a run of non-KaChat posts,
    /// a muted author) can return two visible rows for a whole pass, so depth alone is not a
    /// bound - without this, one tab tap could spend dozens of requests on cellular.
    private static let popularSweepMaxPasses = 4

    /// A post's popularity score. Every interaction counts - a post people argue with is popular
    /// in the same sense a post people like is - including comments, which the feed cell already
    /// shows but the old ordering ignored entirely.
    private func popularityScore(of post: DraftPost) -> Int {
        post.likes + post.reposts + post.dislikes + commentCount(of: post)
    }

    /// Session bookkeeping for the loads that are worth NOT repeating. A reference box rather
    /// than @State: these are written from async load paths and read from other load paths,
    /// never by body, so a change must not cost a render.
    private final class FeedLoadGates {
        /// Anything loaded from page one within this window is current enough to search in
        /// place of re-fetching it - a reader's scrolled pages survive a shared link.
        static let staleAfter: TimeInterval = 5 * 60
        var feedLoadedAt: Date?
        var popularSweptAt: Date?
        var myProfileLoadedAt: Date?
        var posterProfileLoaded: (pubkey: String, at: Date)?
        /// Guards the new-posts check so a slow poll and a manual one cannot run together. Here,
        /// not @State: nothing draws it, so setting it must not cost a render (P10).
        var checkingForNewPosts = false

        /// Account switch: nothing loaded belongs to the new identity.
        func reset() {
            feedLoadedAt = nil
            popularSweptAt = nil
            myProfileLoadedAt = nil
            posterProfileLoaded = nil
        }

        static func isFresh(_ date: Date?) -> Bool {
            guard let date else { return false }
            return Date().timeIntervalSince(date) < staleAfter
        }
    }
    @State private var loadGates = FeedLoadGates()

    /// Pulls the global feed until Popular has `popularRankingDepth` posts to rank, so its top
    /// row is the most popular post in a real window of history rather than the most popular of
    /// whatever page one happened to contain. Runs with Popular open, and in the background on
    /// Feed (both show the global feed) only on an unmetered network (`popularSweepAllowed`), so
    /// on Wi-Fi Popular is usually ranked before it is opened. Following, leaving the Feed tab or
    /// this screen, a refresh or an account change stops it (checked between passes); a refresh
    /// starts it again. Feed is newest first, so the older pages this adds land below the reader.
    ///
    /// At most once per `FeedLoadGates.staleAfter` unless the feed was refreshed from page one
    /// in between: a heavily-filtered stretch of history never reaches the ranking depth, and
    /// without this every return to the tab re-spent the full request budget chasing it.
    private func deepenPopularRanking() async {
        guard popularSweepAllowed else { return }
        // One sweep at a time. A call that lands while one runs (a refresh mid-sweep) is kept
        // and run once that sweep stops, since the refresh threw away the window it was ranking.
        guard !isDeepeningPopular else {
            popularSweep.rearmed = true
            return
        }
        guard !FeedLoadGates.isFresh(loadGates.popularSweptAt) else { return }
        loadGates.popularSweptAt = Date()
        isDeepeningPopular = true
        let cutShort = await runPopularSweep()
        isDeepeningPopular = false
        // Stopped because the reader left (or Feed went onto cellular): the window isn't done,
        // so the next visit carries on from the pages already in, without waiting out the gate.
        if cutShort { loadGates.popularSweptAt = nil }
        if popularSweep.rearmed {
            popularSweep.rearmed = false
            await deepenPopularRanking()
        }
    }

    /// The sweep's passes. True when it stopped because it may no longer page
    /// (`popularSweepAllowed`) rather than because it finished.
    private func runPopularSweep() async -> Bool {
        var passes = 0
        while remotePosts.count < Self.popularRankingDepth, passes < Self.popularSweepMaxPasses {
            passes += 1
            let epoch = feedPage.epoch
            // Following, the Feed tab or this screen left, or Feed on cellular: stop paging.
            guard popularSweepAllowed else { return true }
            guard feedPage.hasMore,
                  !feedPage.stalled,
                  feedPage.errorMessage == nil else { return false }
            let before = remotePosts.count
            await loadFeedPage(reset: false, maxRequests: Self.popularSweepRequestsPerPass)
            // Tab switch, refresh or account change landed mid-pass - that load's result was
            // already discarded, and continuing would page a feed the user has left.
            guard feedPage.epoch == epoch else { return false }
            // A pass that added nothing (all filtered out, or an error) would loop forever.
            guard remotePosts.count > before else { return false }
        }
        return false
    }

    /// Whether Popular's sweep may page now: only while this feed is on screen in the Feed tab
    /// and showing the global feed. With Popular open it always may; on Feed (the same posts,
    /// ranked in the background) only on Wi-Fi or another unmetered path, so opening Feed on
    /// cellular or in Low Data Mode never spends a sweep.
    private var popularSweepAllowed: Bool {
        guard rootMode == .feed,
              popularSweep.feedOnScreen,
              popularSweep.dockOnFeed,
              feedSource(for: selectedFeed) == .global else { return false }
        return selectedFeed == .popular || !NetworkEpochMonitor.shared.isExpensivePath
    }

    /// Where the Popular sweep stands. A reference box like `FeedLoadGates`: written from the
    /// appear/disappear and dock callbacks and read by the sweep between passes, never by body.
    private final class PopularSweepState {
        /// The feed view is on screen (between its onAppear and onDisappear).
        var feedOnScreen = false
        /// The dock has the Feed tab selected.
        var dockOnFeed = true
        /// A sweep was asked for while one ran; it runs once that one stops.
        var rearmed = false
    }
    @State private var popularSweep = PopularSweepState()

    /// The last `posts(for:)` answer with the inputs it was computed from.
    ///
    /// A reference type held in @State: SwiftUI forbids writing @State from inside body, but
    /// replacing the CONTENTS of a box it holds is invisible to it, which is exactly what a memo
    /// needs. Validity is checked by comparing the inputs rather than by a version counter the
    /// two dozen mutation sites would each have to remember to bump: `Array ==` short-circuits
    /// on shared storage, so an untouched input costs one pointer compare, and a changed one
    /// costs the compare we would have paid many times over in the rebuild anyway.
    ///
    /// One memo per tab: the three feeds are pages side by side, so all of them can be drawn in
    /// the same pass, and a single shared memo would miss on every one of them.
    private final class FeedMemo {
        var filled = false
        var posts: [DraftPost] = []
        var remotePosts: [DraftPost] = []
        var muted: Set<String> = []
        var blocked: Set<String> = []
        var following: Set<String> = []
        /// `repostOriginsSeen` when `result` was worked out: a repost's original found since can fold a row.
        var originsSeen = -1
        /// `repostOriginals` when `result` was worked out: a reposted post's full copy landing redraws its row.
        var originals: [String: DraftPost] = [:]
        var result: [DraftPost] = []
        /// Popular's row order while its sweep runs (post ids, as on screen when it started).
        /// Only the ORDER is frozen: each pass maps these ids through the current posts, so a
        /// like or delete acts on the live post and a muted or blocked author still leaves.
        var frozenOrder: [UUID]?
        /// Whether `result` was laid out in `frozenOrder`.
        var resultFrozen = false
    }
    private final class FeedMemos {
        private var byTab: [FeedTab: FeedMemo] = [:]
        func memo(for tab: FeedTab) -> FeedMemo {
            if let memo = byTab[tab] { return memo }
            let memo = FeedMemo()
            byTab[tab] = memo
            return memo
        }
        /// Account switch: the old account's rows and Popular's frozen order go.
        func reset() {
            byTab = [:]
        }
    }
    @State private var feedMemos = FeedMemos()

    /// Your profile's Posts list and the inputs it was built from, as `FeedMemo` (a box, so
    /// filling it never costs a render; `Array ==` is a pointer compare when nothing changed).
    private final class ProfilePostsMemo {
        private var filled = false
        private var remote: [DraftPost] = []
        private var local: [DraftPost] = []
        private var address = ""
        private var result: [DraftPost] = []

        func value(remote: [DraftPost], local: [DraftPost], address: String, compute: () -> [DraftPost]) -> [DraftPost] {
            if filled, address == self.address, remote == self.remote, local == self.local { return result }
            result = compute()
            self.remote = remote
            self.local = local
            self.address = address
            filled = true
            return result
        }
    }
    @State private var myPostsMemo = ProfilePostsMemo()

    /// A profile's Posts as drawn (`presentingReposts`), by list, and what each was worked out from.
    private final class RepostPresentationMemos {
        private struct Entry {
            let input: [DraftPost]
            let originals: [String: DraftPost]
            let seen: Int
            let muted: Set<String>
            let blocked: Set<String>
            let result: [DraftPost]
        }
        private var entries: [String: Entry] = [:]

        func value(_ key: String, input: [DraftPost], originals: [String: DraftPost], seen: Int,
                   muted: Set<String>, blocked: Set<String>, compute: () -> [DraftPost]) -> [DraftPost] {
            if let entry = entries[key], entry.seen == seen, entry.input == input, entry.originals == originals,
               entry.muted == muted, entry.blocked == blocked {
                return entry.result
            }
            let result = compute()
            entries[key] = Entry(input: input, originals: originals, seen: seen, muted: muted, blocked: blocked, result: result)
            return result
        }
    }

    /// A profile's Posts with its reposts drawn as X draws them (`presentingReposts`).
    private func presentedProfilePosts(_ key: String, _ list: [DraftPost]) -> [DraftPost] {
        repostPresentationMemos.value(key, input: list, originals: repostOriginals, seen: repostOriginsSeen,
                                      muted: moderationStore.muted, blocked: moderationStore.blocked) {
            Self.presentingReposts(list, originals: repostOriginals, isHidden: { moderationStore.isHidden($0) })
        }
    }
    /// Counts reposts of reposts followed to their post, so the feeds fold repeat reposts as soon as one is known.
    @State private var repostOriginsSeen = 0
    /// Full copies of reposted posts the lists don't hold themselves, by transaction id (`presentingReposts`):
    /// fetched once each (`fetchRepostOriginals`), kept current by `mutatePosts`, at most `repostOriginalsLimit`.
    @State private var repostOriginals: [String: DraftPost] = [:]
    @State private var repostOriginalsFetching: Set<String> = []
    private static let repostOriginalsLimit = 600
    /// Each profile list as drawn (`presentingReposts`), worked out again only when its inputs change.
    @State private var repostPresentationMemos = RepostPresentationMemos()

    /// Your own session posts show in Feed and Following; Popular ranks by engagement across the
    /// whole swept window (see `deepenPopularRanking`), newest first among equal scores.
    ///
    /// Memoised (see `FeedMemo`): body asks for this on every pass, and the old shape rescanned,
    /// re-filtered and - on Popular - re-sorted the whole window each time.
    private func posts(for tab: FeedTab) -> [DraftPost] {
        let memo = feedMemos.memo(for: tab)
        // While the sweep pulls older pages, Popular keeps the order it has: re-ranking after each
        // page reshuffled the list under the reader, which looked like the tab reloading. It
        // re-ranks once when the sweep ends (`isDeepeningPopular` going false redraws it). Only
        // the order is kept, never the posts themselves (see `FeedMemo.frozenOrder`).
        if tab == .popular, isDeepeningPopular {
            if memo.frozenOrder == nil, memo.filled, !memo.result.isEmpty {
                memo.frozenOrder = memo.result.map(\.id)
            }
        } else {
            memo.frozenOrder = nil
        }
        let remote = feedRemotePosts(for: tab)
        if memo.filled,
           memo.resultFrozen == (memo.frozenOrder != nil),
           memo.posts == posts,
           memo.remotePosts == remote,
           memo.muted == moderationStore.muted,
           memo.originsSeen == repostOriginsSeen,
           memo.originals == repostOriginals,
           memo.blocked == moderationStore.blocked,
           tab != .following || memo.following == followStore.following {
            return memo.result
        }
        var result = computePosts(for: tab, remotePosts: remote)
        if let order = memo.frozenOrder {
            result = Self.inFrozenOrder(order, result)
        }
        memo.resultFrozen = memo.frozenOrder != nil
        memo.filled = true
        memo.posts = posts
        memo.remotePosts = remote
        memo.muted = moderationStore.muted
        memo.blocked = moderationStore.blocked
        memo.following = followStore.following
        memo.originsSeen = repostOriginsSeen
        memo.originals = repostOriginals
        memo.result = result
        return result
    }

    /// The remote posts a feed shows: the loaded source's, or for the other source what it held
    /// when it was left (`stashedFeeds`), so a hidden feed never draws the other source's posts.
    private func feedRemotePosts(for tab: FeedTab) -> [DraftPost] {
        let source = feedSource(for: tab)
        guard let loadedFeedSource, source != loadedFeedSource else { return remotePosts }
        return stashedFeeds[source]?.posts ?? []
    }

    private func computePosts(for tab: FeedTab, remotePosts: [DraftPost]) -> [DraftPost] {
        // Session posts merged into the remote feed by time (deduped by remote id once our own
        // posts round-trip). They used to be stacked on top of the whole feed, which pinned a
        // just-sent post above everything posted after it until the session ended.
        let localRemoteIds = Set(posts.compactMap(\.remoteId))
        // A poll we posted this session keeps its local card, but takes the indexer's counts
        // (and our recorded vote) once the feed carries them.
        let remoteById = Dictionary(remotePosts.compactMap { post in post.remoteId.map { ($0, post) } }, uniquingKeysWith: { a, _ in a })
        let local = posts.map { post -> DraftPost in
            guard post.poll != nil, let remoteId = post.remoteId, let remote = remoteById[remoteId], let remotePoll = remote.poll else { return post }
            var merged = post
            merged.poll = remotePoll
            return merged
        }
        let combined = Self.mergeNewestFirst(local: local, remote: remotePosts.filter { remote in
            guard let remoteId = remote.remoteId else { return true }
            return !localRemoteIds.contains(remoteId)
        })
        // Muted and blocked authors' content is hidden EVERYWHERE (the difference between the
        // two is interaction rights, which only matters once real wiring lands).
        // Reposts are drawn as the posts they reposted (`presentingReposts`), after Following's filter: there the
        // reposter is who you follow.
        let unhidden = combined.filter { !moderationStore.isHidden($0.posterAddress) }
        let present = { (list: [DraftPost]) in
            Self.presentingReposts(list, originals: repostOriginals, isHidden: { moderationStore.isHidden($0) })
        }
        let visible = tab == .following ? [] : present(unhidden)
        switch tab {
        case .following:
            // Only posts from accounts you follow - the Follow toggle drives this live.
            return present(unhidden.filter { followStore.isFollowing($0.posterAddress) })
        case .feed:
            return visible
        case .popular:
            // Ties broken by recency so equal-scoring posts (very common at 0-1 interactions,
            // deep in the window) keep a stable, sensible order instead of the sort's whim.
            // Scored once per post up front: the score walks the post's comments, and scoring
            // inside the comparator did that for both operands on every compare.
            // A named struct rather than a labelled tuple, and a comparator in two statements
            // rather than a ternary over two comparisons: the tuple shape made the type-checker
            // give up on this expression ("unable to type-check in reasonable time").
            let scored = visible.map { ScoredPost(score: popularityScore(of: $0), post: $0) }
            let ranked = scored.sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.post.timestamp > rhs.post.timestamp
            }
            return ranked.map(\.post)
        }
    }

    private struct ScoredPost {
        let score: Int
        let post: DraftPost
    }

    /// `current` (the live, filtered posts) laid out in `order`: posts that have gone (deleted,
    /// muted, blocked) drop out, and any not in `order` follow at the end in their own order.
    private static func inFrozenOrder(_ order: [UUID], _ current: [DraftPost]) -> [DraftPost] {
        let byId = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var placed = Set<UUID>()
        var result: [DraftPost] = []
        result.reserveCapacity(current.count)
        for id in order {
            guard let post = byId[id], placed.insert(id).inserted else { continue }
            result.append(post)
        }
        for post in current where !placed.contains(post.id) {
            result.append(post)
        }
        return result
    }

    /// Interleaves session posts into the remote feed, newest first. The remote list keeps the
    /// server's order exactly (it is already reverse-chronological, and re-sorting it could
    /// shuffle rows the server ordered by block); each local post goes in just above the first
    /// remote post older than it. A local post older than the whole loaded window goes last.
    private static func mergeNewestFirst(local: [DraftPost], remote: [DraftPost]) -> [DraftPost] {
        guard !local.isEmpty else { return remote }
        let localSorted = local.sorted { $0.timestamp > $1.timestamp }
        var merged: [DraftPost] = []
        merged.reserveCapacity(localSorted.count + remote.count)
        var li = 0
        for post in remote {
            while li < localSorted.count, localSorted[li].timestamp >= post.timestamp {
                merged.append(localSorted[li])
                li += 1
            }
            merged.append(post)
        }
        merged.append(contentsOf: localSorted[li...])
        return merged
    }

    /// A post's comments minus muted/blocked authors - used for both display and counts.
    private func visibleComments(of post: DraftPost) -> [DraftPost] {
        post.comments.filter { !moderationStore.isHidden($0.posterAddress) }
    }

    /// Comment count for a cell: the indexer's reply count until the thread has been opened
    /// and replies actually loaded (locally-added comments can exceed the stale remote count).
    private func commentCount(of post: DraftPost) -> Int {
        max(post.remoteReplyCount, visibleComments(of: post).count)
    }

    private func emptyState(for tab: FeedTab) -> some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: emptyStateIcon(for: tab))
                .font(.scaled(size: 52))
                .foregroundColor(.secondary)
            Text(emptyStateTitle(for: tab))
                .font(.headline)
                .foregroundColor(.primary)
            Text(emptyStateBody(for: tab))
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 44)
            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func emptyStateIcon(for tab: FeedTab) -> String {
        switch tab {
        case .following: return "person.2"
        case .feed: return "square.and.pencil"
        case .popular: return "flame"
        }
    }

    // Keys, not Strings: `Text(String)` skips the lookup, so these showed in English in every
    // language (audit 2026-11-24 #31).
    private func emptyStateTitle(for tab: FeedTab) -> LocalizedStringKey {
        switch tab {
        case .following: return "Nothing from people you follow"
        case .feed: return "No posts yet"
        case .popular: return "Nothing trending yet"
        }
    }

    private func emptyStateBody(for tab: FeedTab) -> LocalizedStringKey {
        switch tab {
        case .following: return "Posts from accounts you follow will show up here."
        case .feed: return "Be the first - tap the pencil to write a post."
        case .popular: return "The most liked, reposted and talked-about posts will show up here."
        }
    }

    // MARK: - The action button

    /// New Post, Bookmarks, Drafts and Scheduled (owner, 2026-12-02), out of Post Actions, a pill at the bottom center
    /// (owner, 2026-12-17; a button in the corner before).
    private var createPostButton: some View {
        FloatingActionMenu(
            icon: "square.and.pencil",
            label: "Post Actions",
            width: 280,
            pillTitle: "Post Actions",
            items: [.init(title: "New Post", icon: "plus") { composeNewPost() }]
                + SavedPage.allCases.map { page in
                    .init(title: page.rawValue, icon: page.icon) { openSaved(page) }
                }
        )
    }

    private func composeNewPost() {
        // Zero-balance gate: a confirmed 0 KAS chatting balance can't fund a post
        // transaction, so offer the funding card instead of a composer that would
        // dead-end at submit. Unknown/still-loading balances open the composer normally.
        if walletManager.hasConfirmedZeroChattingBalance {
            showComposeFundingSheet = true
        } else {
            newPostComposer = NewPostComposerItem()
        }
    }

    /// Fetches the selected feed from the K indexer and maps it into the UI model. Identity
    /// stays KNS-side: only the pubkey->address bridge is taken from K, names/avatars resolve
    /// through the app's normal chain. Errors surface inline; the local session posts always
    /// remain visible regardless.
    private func loadFeed() async {
        await loadFeedPage(reset: true)
    }

    private func feedSource(for tab: FeedTab) -> FeedSource {
        tab == .following ? .following : .global
    }

    /// Puts the feed on screen aside and makes `source` the loaded one: what it held when it was
    /// left, or, on its first visit, the outgoing posts until page one lands (as before). True
    /// when what came back is fresh enough to keep (`FeedLoadGates.staleAfter`).
    @discardableResult
    private func switchFeedSource(to source: FeedSource) -> Bool {
        // Any load still out for the outgoing source is dropped by this epoch, and no epoch is
        // ever reused across the two sources' page states.
        let nextEpoch = feedPage.epoch + 1
        if let outgoing = loadedFeedSource, outgoing != source {
            var page = feedPage
            page.isLoading = false
            // A pager still at page one (a refresh in flight, or one that failed) hasn't
            // delivered the posts on screen: they and `feedLoadedAt` are the previous load's.
            // Stashed as fresh, coming back skipped `loadFeed()` and Load More fetched page one
            // again, appending newer posts at the bottom (audit 2026-11-29). No `loadedAt`, so
            // the way back reloads.
            let pageOneDelivered = page.cursor != nil || !page.hasMore
            stashedFeeds[outgoing] = StashedFeed(
                posts: remotePosts,
                page: page,
                pendingNewPosts: pendingNewPosts,
                pendingNewPostsHaveGap: pendingNewPostsHaveGap,
                loadedAt: pageOneDelivered ? loadGates.feedLoadedAt : nil
            )
        }
        guard let saved = stashedFeeds.removeValue(forKey: source) else {
            // First visit: the page state starts over; `loadFeed` fills it. Not loaded yet, so
            // left before page one lands, it's loaded again on the way back.
            feedPage.reset()
            pendingNewPosts = []
            pendingNewPostsHaveGap = false
            loadGates.feedLoadedAt = nil
            loadedFeedSource = source
            return false
        }
        var page = saved.page
        page.epoch = max(nextEpoch, page.epoch + 1)
        page.isLoading = false
        remotePosts = saved.posts
        fetchRepostOriginals(saved.posts)
        feedPage = page
        pendingNewPosts = saved.pendingNewPosts
        pendingNewPostsHaveGap = saved.pendingNewPostsHaveGap
        loadGates.feedLoadedAt = saved.loadedAt
        loadedFeedSource = source
        return !saved.posts.isEmpty && FeedLoadGates.isFresh(saved.loadedAt)
    }

    /// One page-load for the visible feed. `reset: true` is a refresh (pull-to-refresh, tab
    /// source change, account change): back to the first page with the end-reached state
    /// cleared. `reset: false` is the endless-scroll append.
    ///
    /// Because the client filters hard (KaChat marker, muted/blocked, dedup), one trigger may
    /// need several server pages - `KaPostsPaginator.collect` follows the server's cursor until
    /// it has enough VISIBLE rows, or the feed is exhausted, or it hits its request cap.
    private func loadFeedPage(reset: Bool, maxRequests: Int = KaPostsPaginator.maxRequestsPerTrigger) async {
        // A refresh starts over even while a page is loading: switching feeds mid-load must load
        // the new feed, and the old load's answer is dropped by its epoch.
        guard reset || !feedPage.isLoading else { return }
        guard reset || (feedPage.hasMore && feedPage.errorMessage == nil && !feedPage.stalled) else { return }
        let source = feedSource(for: selectedFeed)
        // more pages only for the source loaded (the other one's page state is set aside)
        guard reset || loadedFeedSource == nil || source == loadedFeedSource else { return }
        if reset {
            feedPage.reset()
            loadedFeedSource = source
        }
        let epoch = feedPage.epoch
        let startCursor = reset ? nil : feedPage.cursor
        feedPage.isLoading = true
        feedPage.errorMessage = nil
        do {
            // Dedup set seeded with what's already on screen - the indexer can repeat items
            // across pages, and a refresh must not double up either.
            var seen: Set<String> = reset ? [] : Set(remotePosts.compactMap(\.remoteId))
            let batch = try await KaPostsPaginator.collect(
                from: startCursor,
                maxRequests: maxRequests,
                fetch: { (before: String?, limit: Int) -> (items: [KaPostsAPIClient.KPost], pagination: KaPostsAPIClient.KPagination?) in
                    switch source {
                    case .following:
                        let page = try await KaPostsAPIClient.shared.fetchFollowingFeed(limit: limit, before: before)
                        return (page.posts, page.pagination)
                    case .global:
                        let page = try await KaPostsAPIClient.shared.fetchGlobalFeed(limit: limit, before: before)
                        return (page.posts, page.pagination)
                    }
                },
                keep: { (posts: [KaPostsAPIClient.KPost]) -> [DraftPost] in
                    posts.compactMap { post in
                        guard !seen.contains(post.id),
                              let mapped = Self.mapRemotePost(post),
                              !moderationStore.isHidden(mapped.posterAddress) else { return nil }
                        seen.insert(post.id)
                        return mapped
                    }
                }
            )
            // Stale response (tab switched, refreshed, or the wallet changed under us): drop it
            // rather than appending to a list the user has moved on from.
            guard feedPage.epoch == epoch else { return }
            if reset {
                remotePosts = Self.carryingUnsentComments(from: remotePosts, into: batch.items)
                // A refresh just delivered whatever the pill was offering; leaving it up would
                // promise posts that are already on screen.
                pendingNewPosts = []
                pendingNewPostsHaveGap = false
                // Page one is fresh again, and a refresh re-arms Popular's deep sweep: the
                // window it ranked was just thrown away.
                loadGates.feedLoadedAt = Date()
                loadGates.popularSweptAt = nil
            } else {
                remotePosts.append(contentsOf: batch.items)
            }
            refreshPins(from: batch.items)   // Desktop's audit 2026-12-07 M12
            feedPage.apply(batch)
            resolveIdentities(for: batch.items)
            fetchRepostOriginals(batch.items)
            // A pull-to-refresh or the pill's gap refresh on the global feed: Popular's sweep
            // starts again (after the one running, if any - see `deepenPopularRanking`).
            if reset, source == .global {
                Task { await deepenPopularRanking() }
            }
        } catch {
            guard feedPage.epoch == epoch else { return }
            feedPage.isLoading = false
            // shown in the feed's footer, with a retry
            feedPage.errorMessage = UserFacingError.message(for: error)
            AppLog.log("[KaPosts] Feed fetch failed: %@", error.localizedDescription)
        }
    }

    /// A page-one reset replaces its rows, whose comment trees only this device has: this carries
    /// over the replies that aren't on chain yet, pending or failed, with the replies above them.
    private static func carryingUnsentComments(from old: [DraftPost], into fresh: [DraftPost]) -> [DraftPost] {
        let previous = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return fresh.map { post in
            guard let prior = previous[post.id] else { return post }
            let unsent = unsentComments(of: prior)
            guard !unsent.isEmpty else { return post }
            var merged = post
            merged.comments = unsent + post.comments
            return merged
        }
    }

    private static func unsentComments(of post: DraftPost) -> [DraftPost] {
        post.comments.compactMap { comment in
            if comment.remoteId == nil { return comment }
            let below = unsentComments(of: comment)
            guard !below.isEmpty else { return nil }
            var kept = comment
            kept.comments = below
            return kept
        }
    }

    /// Batch-refresh poster identities through KNSService's debounced/backed-off path (bounded
    /// concurrency, per-address debounce) for a freshly appended page. Besides warming
    /// names/avatars ahead of row mounts, this refreshes stale cached entries - including old
    /// permanently cached failed lookups - which per-row tasks never retouch because they only
    /// fetch when the cache has no entry at all. Every appended page goes through here, so
    /// endless scroll never degrades into one KNS request per row.
    private func resolveIdentities(for newPosts: [DraftPost]) {
        let addresses = Array(Set(newPosts.map(\.posterAddress).filter { !$0.isEmpty }))
        guard !addresses.isEmpty else { return }
    }

    /// K wire post -> UI model. Content arrives base64-decoded with the KaChat marker stripped;
    /// counts map 1:1 (K "reposts" are quotes - quotesCount is the live counter).
    /// Deterministic UUID from a txid so re-fetches keep row identity stable.
    static func stableId(forTxId txId: String) -> UUID {
        let digest = SHA256.hash(data: Data(txId.utf8))
        let bytes = Array(digest.prefix(16))
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    static func mapRemotePost(_ post: KaPostsAPIClient.KPost) -> DraftPost? {
        guard let content = post.decodedContent,
              let address = KaPostsAPIClient.kaspaAddress(fromPubkey: post.userPublicKey) else { return nil }
        KaPostMentionSources.notePoster(address)
        var mapped = DraftPost(
            text: KaPostsAPIClient.stripMarker(content),
            timestamp: Date(timeIntervalSince1970: TimeInterval(post.timestamp) / 1000),
            posterAddress: address
        )
        mapped.id = Self.stableId(forTxId: post.id)
        mapped.parentRemoteId = post.parentPostId
        mapped.remoteId = post.id
        mapped.posterPubkey = post.userPublicKey
        mapped.mentionedPubkeys = post.mentionedPubkeys ?? []
        mapped.likes = post.upVotesCount ?? 0
        mapped.remoteReplyCount = post.repliesCount ?? 0
        mapped.dislikes = post.downVotesCount ?? 0
        mapped.reposts = post.quotesCount ?? 0
        mapped.tips = post.tipsCount ?? 0
        mapped.likedByMe = post.isUpvoted ?? false
        mapped.dislikedByMe = post.isDownvoted ?? false
        // The indexer says nothing about our own reposts, and bookmarks never leave the phone:
        // both come from this account's stores, so a refresh doesn't forget them.
        mapped.bookmarkedByMe = KaPostsBookmarkStore.shared.contains(post.id)
        mapped.editedAt = post.editedAt.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
        if let poll = post.poll {
            let options = poll.decodedOptions
            var counts = poll.counts ?? Array(repeating: 0, count: options.count)
            if counts.count < options.count { counts += Array(repeating: 0, count: options.count - counts.count) }
            mapped.poll = KaPostPoll(
                options: options, counts: Array(counts.prefix(options.count)).map(KaPostPoll.clampedCount),
                closesAt: Date(timeIntervalSince1970: TimeInterval(poll.closesAt) / 1000),
                myVote: poll.myVote.flatMap { (0..<options.count).contains($0) ? $0 : nil }
            )
        }
        if let quote = post.quote,
           let quotedText = quote.decodedMessage,
           let quotedPubkey = quote.referencedSenderPubkey,
           let quotedAddress = KaPostsAPIClient.kaspaAddress(fromPubkey: quotedPubkey) {
            mapped.quoted = DraftPost.QuotedRef(
                remoteId: quote.referencedContentId,
                text: KaPostsAPIClient.stripMarker(quotedText),
                posterAddress: quotedAddress,
                timestamp: nil,
                // a repost on a repost's row reposts this post, which needs its author's key
                posterPubkey: quotedPubkey
            )
        }
        // Nothing left to show: a repost of a post that was deleted (audit 2027-01-01).
        guard mapped.quoted != nil || mapped.poll != nil
                || !mapped.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        // The indexer says nothing about our own reposts: from this account's store, so a refresh doesn't forget
        // them. A plain repost's row shows whether you reposted the post it reposted (`repostSubject`).
        mapped.repostedByMe = Self.repostSubject(mapped).map { KaPostsRepostStore.shared.contains($0.id) } ?? false
        return mapped
    }

    /// What Repost acts on for a row (owner, 2026-12-09: two reposts of one post by the same person showed as two
    /// rows). A plain repost (no words, no poll) stands for the post it reposted, followed past reposts of reposts
    /// as far as `KaPostRepostOrigins` knows, as X does: reposting it reposts that post, and undoing undoes yours of
    /// it. Before, it reposted the repost itself, which K didn't count as having reposted the post, so the same post
    /// could be reposted again. Any other row is itself.
    static func repostSubject(_ post: DraftPost) -> (id: String, pubkey: String?)? {
        guard post.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, post.poll == nil,
              let quoted = post.quoted, let quotedId = quoted.remoteId, !quotedId.isEmpty else {
            return post.remoteId.map { ($0, post.posterPubkey) }
        }
        let origin = KaPostRepostOrigins.shared.cached(quoted) ?? quoted
        guard let originId = origin.remoteId, !originId.isEmpty else { return (quotedId, quoted.posterPubkey) }
        return (originId, origin.posterPubkey ?? (originId == quotedId ? quoted.posterPubkey : nil))
    }

    /// Fetches the full copy of each post `list`'s reposts reposted that isn't held yet (`repostOriginals`), four at a
    /// time, so their rows show its own counts, poll and time. A repost of a repost is followed first; its post is
    /// fetched when `KaPostRepostOrigins.originFound` comes back. A post that can't be read keeps the copy built from
    /// the repost's quote, and is asked for again with the next page.
    private func fetchRepostOriginals(_ list: [DraftPost]) {
        var wanted: [String] = []
        let inList = Set(list.filter { !Self.isPlainRepost($0) }.compactMap(\.remoteId))
        for post in list where Self.isPlainRepost(post) {
            guard let quoted = post.quoted else { continue }
            let origin: DraftPost.QuotedRef
            if let cached = KaPostRepostOrigins.shared.cached(quoted) {
                origin = cached
            } else if KaPostRepostOrigins.isPlainRepost(quoted) {
                Task { _ = await KaPostRepostOrigins.shared.original(of: quoted) }
                continue
            } else {
                origin = quoted
            }
            guard let id = origin.remoteId, !id.isEmpty, !inList.contains(id), repostOriginals[id] == nil,
                  !repostOriginalsFetching.contains(id), !wanted.contains(id) else { continue }
            wanted.append(id)
        }
        guard !wanted.isEmpty else { return }
        repostOriginalsFetching.formUnion(wanted)
        let account = WalletManager.shared.currentWallet?.publicAddress
        Task {
            var index = 0
            while index < wanted.count {
                let chunk = Array(wanted[index..<min(index + 4, wanted.count)])
                index += chunk.count
                let fetched = await withTaskGroup(of: (String, KaPostsAPIClient.KPost?).self) { group in
                    for id in chunk {
                        group.addTask { @MainActor in (id, try? await KaPostsAPIClient.shared.fetchPost(id: id)) }
                    }
                    var answers: [(String, KaPostsAPIClient.KPost?)] = []
                    for await answer in group { answers.append(answer) }
                    return answers
                }
                // the account changed under the fetch: its answers belonged to the old one
                guard WalletManager.shared.currentWallet?.publicAddress == account else { return }
                var updated = repostOriginals
                for (id, post) in fetched {
                    repostOriginalsFetching.remove(id)
                    guard let post, post.id == id, let mapped = Self.mapRemotePost(post) else { continue }
                    updated[id] = mapped
                }
                if updated.count > Self.repostOriginalsLimit {
                    for key in updated.keys.prefix(updated.count - Self.repostOriginalsLimit) where !chunk.contains(key) {
                        updated[key] = nil
                    }
                }
                if updated != repostOriginals { repostOriginals = updated }
            }
        }
    }

    /// A row with no words and no poll that quotes a post: a repost.
    static func isPlainRepost(_ post: DraftPost) -> Bool {
        post.repostedBy == nil && post.poll == nil && post.quoted?.remoteId?.isEmpty == false
            && post.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Reposts as X draws them (owner, 2026-12-09: "It should do what X does"). A plain repost's row becomes the post
    /// it reposted (followed past reposts of reposts, `repostSubject`): its author, words, counts and time, every action
    /// acting on it, with "Alice reposted" above (`DraftPost.repostedBy`). Its full copy is the list's own when the
    /// list holds it, else the one fetched for it (`repostOriginals`, `fetchRepostOriginals`), else one built from the
    /// repost's quote until that lands. Each post shows once, where its newest appearance is (the list is in the
    /// order it's shown): the post itself further down, or anyone's other repost of it, goes. A repost of a repost
    /// whose post isn't known yet stays as it is until `KaPostRepostOrigins` finds it.
    static func presentingReposts(_ list: [DraftPost], originals: [String: DraftPost],
                                  isHidden: (String) -> Bool) -> [DraftPost] {
        var byRemoteId: [String: DraftPost] = [:]
        for post in list where !isPlainRepost(post) {
            if let id = post.remoteId, byRemoteId[id] == nil { byRemoteId[id] = post }
        }
        var seen = Set<String>()
        var result: [DraftPost] = []
        result.reserveCapacity(list.count)
        for post in list {
            guard isPlainRepost(post), let quoted = post.quoted else {
                if let id = post.remoteId, !seen.insert(id).inserted { continue }
                result.append(post)
                continue
            }
            let origin = KaPostRepostOrigins.shared.cached(quoted) ?? quoted
            guard let originId = origin.remoteId, !originId.isEmpty,
                  !origin.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                // a repost of a repost not followed yet: drawn as before, folded once its post is known
                result.append(post)
                continue
            }
            guard seen.insert(originId).inserted else { continue }
            var shown: DraftPost
            if let full = byRemoteId[originId] ?? originals[originId] {
                shown = full
            } else {
                shown = DraftPost(text: origin.text, timestamp: origin.timestamp ?? post.timestamp,
                                  posterAddress: origin.posterAddress)
                shown.id = stableId(forTxId: originId)
                shown.remoteId = originId
                shown.posterPubkey = origin.posterPubkey
                shown.repostedByMe = KaPostsRepostStore.shared.contains(originId)
                shown.bookmarkedByMe = KaPostsBookmarkStore.shared.contains(originId)
            }
            // someone muted or blocked wrote it: gone, as their own posts are
            guard !isHidden(shown.posterAddress) else { continue }
            shown.repostedBy = DraftPost.RepostContext(
                address: post.posterAddress, pubkey: post.posterPubkey, repostId: post.remoteId, at: post.timestamp
            )
            result.append(shown)
        }
        return result
    }

    // MARK: - Profile feed paging (own + tapped poster, Posts and Replies tabs)

    /// Fetch/filter core shared by the four profile feeds. Follows the server cursor until it
    /// has enough rows that survive filtering (see `KaPostsPaginator`); the caller owns the
    /// @State it lands in.
    private func fetchProfileBatch(
        pubkey: String,
        replies: Bool,
        cursor: String?,
        knownIds: Set<String>
    ) async throws -> KaPostsPaginator.Batch<DraftPost> {
        var seen = knownIds
        return try await KaPostsPaginator.collect(
            from: cursor,
            fetch: { (before: String?, limit: Int) -> (items: [KaPostsAPIClient.KPost], pagination: KaPostsAPIClient.KPagination?) in
                if replies {
                    let page = try await KaPostsAPIClient.shared.fetchUserReplies(pubkey: pubkey, limit: limit, before: before)
                    return (page.posts, page.pagination)
                }
                let page = try await KaPostsAPIClient.shared.fetchUserPosts(pubkey: pubkey, limit: limit, before: before)
                return (page.posts, page.pagination)
            },
            keep: { (posts: [KaPostsAPIClient.KPost]) -> [DraftPost] in
                posts.compactMap { post in
                    guard !seen.contains(post.id), let mapped = Self.mapRemotePost(post) else { return nil }
                    // The Posts tab is top-level content only - replies have their own tab.
                    if !replies, mapped.parentRemoteId != nil { return nil }
                    seen.insert(post.id)
                    return mapped
                }
            }
        )
    }

    /// Your own profile > Posts.
    private func loadMyProfilePosts(pubkey: String, reset: Bool) async {
        guard !myPostsPage.isLoading else { return }
        guard reset || (myPostsPage.hasMore && myPostsPage.errorMessage == nil && !myPostsPage.stalled) else { return }
        if reset { myPostsPage.reset() }
        let epoch = myPostsPage.epoch
        let cursor = reset ? nil : myPostsPage.cursor
        let known = Set(reset ? [] : myProfileRemotePosts.compactMap(\.remoteId))
        myPostsPage.isLoading = true
        myPostsPage.errorMessage = nil
        do {
            let batch = try await fetchProfileBatch(pubkey: pubkey, replies: false, cursor: cursor, knownIds: known)
            guard myPostsPage.epoch == epoch else { return }
            if reset {
                myProfileRemotePosts = Self.carryingUnsentComments(from: myProfileRemotePosts, into: batch.items)
                loadGates.myProfileLoadedAt = Date()
            } else {
                myProfileRemotePosts.append(contentsOf: batch.items)
            }
            refreshPins(from: batch.items)   // Desktop's audit 2026-12-07 M12
            myPostsPage.apply(batch)
            resolveIdentities(for: batch.items)
            fetchRepostOriginals(batch.items)
        } catch {
            guard myPostsPage.epoch == epoch else { return }
            myPostsPage.isLoading = false
            myPostsPage.errorMessage = UserFacingError.message(for: error)
            AppLog.log("[KaPosts] Profile posts page failed: %@", error.localizedDescription)
        }
    }

    /// Your own profile > Replies.
    private func loadMyProfileReplies(pubkey: String, reset: Bool) async {
        guard !myRepliesPage.isLoading else { return }
        guard reset || (myRepliesPage.hasMore && myRepliesPage.errorMessage == nil && !myRepliesPage.stalled) else { return }
        if reset { myRepliesPage.reset() }
        let epoch = myRepliesPage.epoch
        let cursor = reset ? nil : myRepliesPage.cursor
        let known = Set(reset ? [] : myProfileRemoteReplies.compactMap(\.remoteId))
        myRepliesPage.isLoading = true
        myRepliesPage.errorMessage = nil
        do {
            let batch = try await fetchProfileBatch(pubkey: pubkey, replies: true, cursor: cursor, knownIds: known)
            guard myRepliesPage.epoch == epoch else { return }
            if reset {
                myProfileRemoteReplies = Self.carryingUnsentComments(from: myProfileRemoteReplies, into: batch.items)
            } else {
                myProfileRemoteReplies.append(contentsOf: batch.items)
            }
            refreshPins(from: batch.items)   // Desktop's audit 2026-12-07 M12
            myRepliesPage.apply(batch)
            resolveIdentities(for: batch.items)
            fetchRepostOriginals(batch.items)
        } catch {
            guard myRepliesPage.epoch == epoch else { return }
            myRepliesPage.isLoading = false
            myRepliesPage.errorMessage = UserFacingError.message(for: error)
            AppLog.log("[KaPosts] Profile replies page failed: %@", error.localizedDescription)
        }
    }

    /// A tapped poster's profile > Posts.
    /// The K pubkey behind an address: "02" or "03" + its x-only key, as the indexer's DATA names
    /// it - the stored key on the person's posts, else replies - checked against the address. Never the probe:
    /// the indexer answers a probe in either parity form (12543eb), so returning whichever probe
    /// "had data" handed back the 02 guess for an 03 user, and Follow posted it on chain
    /// (IOS-099). Not get-user-details either: it ECHOES the key it was asked with (verified
    /// live 2026-10-21: asked with 02 it answers 02 for an 03 user). Nil when no post names the
    /// key; Follow then stays local-only.
    static func resolveKaPostsPubkey(address: String) async -> String? {
        guard let even = KaPostsAPIClient.kapostPubkey(fromAddress: address) else { return nil }
        let xOnly = String(even.dropFirst(2)).lowercased()
        func named(_ key: String?) -> String? {
            guard let key = key?.lowercased(), key.count == 66,
                  key.hasPrefix("02") || key.hasPrefix("03"), key.dropFirst(2) == xOnly else { return nil }
            return key
        }
        let candidates = [even.lowercased(), "03" + xOnly]
        for candidate in candidates {
            if let posts = try? await KaPostsAPIClient.shared.fetchUserPosts(pubkey: candidate, limit: 1).posts,
               let key = posts.lazy.compactMap({ named($0.userPublicKey) }).first {
                return key
            }
        }
        // The deployed get-posts ignores includeReplies, so someone who has only ever replied is
        // read from get-replies - which, like get-posts, carries the STORED key (verified live).
        for candidate in candidates {
            if let replies = try? await KaPostsAPIClient.shared.fetchUserReplies(pubkey: candidate, limit: 1).posts,
               let key = replies.lazy.compactMap({ named($0.userPublicKey) }).first {
                return key
            }
        }
        return nil
    }

    private func loadPosterProfilePosts(pubkey: String, reset: Bool) async {
        guard !posterPostsPage.isLoading else { return }
        guard reset || (posterPostsPage.hasMore && posterPostsPage.errorMessage == nil && !posterPostsPage.stalled) else { return }
        if reset { posterPostsPage.reset() }
        let epoch = posterPostsPage.epoch
        let cursor = reset ? nil : posterPostsPage.cursor
        let known = Set(reset ? [] : posterProfilePosts.compactMap(\.remoteId))
        posterPostsPage.isLoading = true
        posterPostsPage.errorMessage = nil
        do {
            let batch = try await fetchProfileBatch(pubkey: pubkey, replies: false, cursor: cursor, knownIds: known)
            guard posterPostsPage.epoch == epoch else { return }
            if reset {
                posterProfilePosts = Self.carryingUnsentComments(from: posterProfilePosts, into: batch.items)
                loadGates.posterProfileLoaded = (pubkey, Date())
            } else {
                posterProfilePosts.append(contentsOf: batch.items)
            }
            refreshPins(from: batch.items)   // Desktop's audit 2026-12-07 M12
            posterPostsPage.apply(batch)
            resolveIdentities(for: batch.items)
            fetchRepostOriginals(batch.items)
        } catch {
            guard posterPostsPage.epoch == epoch else { return }
            posterPostsPage.isLoading = false
            posterPostsPage.errorMessage = UserFacingError.message(for: error)
            AppLog.log("[KaPosts] Poster posts page failed: %@", error.localizedDescription)
        }
    }

    /// A tapped poster's profile > Replies.
    private func loadPosterProfileReplies(pubkey: String, reset: Bool) async {
        guard !posterRepliesPage.isLoading else { return }
        guard reset || (posterRepliesPage.hasMore && posterRepliesPage.errorMessage == nil && !posterRepliesPage.stalled) else { return }
        if reset { posterRepliesPage.reset() }
        let epoch = posterRepliesPage.epoch
        let cursor = reset ? nil : posterRepliesPage.cursor
        let known = Set(reset ? [] : posterProfileReplies.compactMap(\.remoteId))
        posterRepliesPage.isLoading = true
        posterRepliesPage.errorMessage = nil
        do {
            let batch = try await fetchProfileBatch(pubkey: pubkey, replies: true, cursor: cursor, knownIds: known)
            guard posterRepliesPage.epoch == epoch else { return }
            if reset {
                posterProfileReplies = Self.carryingUnsentComments(from: posterProfileReplies, into: batch.items)
            } else {
                posterProfileReplies.append(contentsOf: batch.items)
            }
            refreshPins(from: batch.items)   // Desktop's audit 2026-12-07 M12
            posterRepliesPage.apply(batch)
            resolveIdentities(for: batch.items)
            fetchRepostOriginals(batch.items)
        } catch {
            guard posterRepliesPage.epoch == epoch else { return }
            posterRepliesPage.isLoading = false
            posterRepliesPage.errorMessage = UserFacingError.message(for: error)
            AppLog.log("[KaPosts] Poster replies page failed: %@", error.localizedDescription)
        }
    }

    /// Scroll trigger for your own profile. Tab-explicit (not "whichever tab is selected"):
    /// with the profile pager both tabs' lists stay alive, so each page asks for ITS OWN
    /// next batch regardless of which page is fronted.
    private func loadMoreMyProfile(_ tab: ProfileFeedTab) {
        guard let pubkey = try? KaPostsAPIClient.shared.requesterPubkey() else { return }
        Task {
            if tab == .posts {
                await loadMyProfilePosts(pubkey: pubkey, reset: false)
            } else {
                await loadMyProfileReplies(pubkey: pubkey, reset: false)
            }
        }
    }

    /// Same for the tapped poster's profile (its pubkey is remembered when the sheet loads).
    private func loadMorePosterProfile(_ tab: ProfileFeedTab) {
        guard let pubkey = posterProfilePubkey else { return }
        Task {
            if tab == .posts {
                await loadPosterProfilePosts(pubkey: pubkey, reset: false)
            } else {
                await loadPosterProfileReplies(pubkey: pubkey, reset: false)
            }
        }
    }

    // MARK: - Thread reply paging (detail sheet + inline "View N replies" chains)

    /// Loads (or appends) a post's replies. Every thread - the detail sheet's root thread and
    /// each inline reply chain - has its own paging state keyed by the parent's local id, so
    /// two open threads never share a cursor or an in-flight request.
    private func loadThreadReplies(for post: DraftPost, reset: Bool) async {
        guard let remoteId = post.remoteId else { return }
        let key = post.id
        var page = threadPages[key] ?? KaPostsPageState()
        guard !page.isLoading else { return }
        guard reset || (page.hasMore && page.errorMessage == nil && !page.stalled) else { return }
        if reset { page.reset() }
        let epoch = page.epoch
        let cursor = reset ? nil : page.cursor
        page.isLoading = true
        page.errorMessage = nil
        threadPages[key] = page
        // Replies already on screen - the server can repeat rows across pages.
        let known: Set<String> = reset ? [] : Set(findPost(id: key)?.comments.compactMap(\.remoteId) ?? [])
        do {
            var seen = known
            let batch = try await KaPostsPaginator.collect(
                from: cursor,
                fetch: { (before: String?, limit: Int) -> (items: [KaPostsAPIClient.KPost], pagination: KaPostsAPIClient.KPagination?) in
                    let result = try await KaPostsAPIClient.shared.fetchReplies(postId: remoteId, limit: limit, before: before)
                    return (result.posts, result.pagination)
                },
                keep: { (posts: [KaPostsAPIClient.KPost]) -> [DraftPost] in
                    posts.compactMap { reply in
                        guard !seen.contains(reply.id),
                              let mapped = Self.mapRemotePost(reply),
                              !moderationStore.isHidden(mapped.posterAddress) else { return nil }
                        seen.insert(reply.id)
                        return mapped
                    }
                }
            )
            guard threadPages[key]?.epoch == epoch else { return }
            mutatePost(id: key) { target in
                // This session's replies stay on top, newest first, until the indexer returns
                // them - then the server copy takes over. Everything else is the server's order.
                let fetched = reset ? [] : target.comments.filter { $0.remoteId != nil && !sessionReplyIds.contains($0.id) }
                let indexed = Set((fetched + batch.items).compactMap(\.remoteId))
                let local = target.comments.filter { comment in
                    guard let remoteId = comment.remoteId else { return true }
                    return sessionReplyIds.contains(comment.id) && !indexed.contains(remoteId)
                }
                target.comments = local + fetched + batch.items
            }
            var updated = threadPages[key] ?? KaPostsPageState()
            updated.apply(batch)
            threadPages[key] = updated
            resolveIdentities(for: batch.items)
            fetchRepostOriginals(batch.items)
        } catch {
            guard threadPages[key]?.epoch == epoch else { return }
            threadPages[key]?.isLoading = false
            threadPages[key]?.errorMessage = UserFacingError.message(for: error)
            AppLog.log("[KaPosts] Replies page failed: %@", error.localizedDescription)
        }
    }

    /// Poster name resolution, in priority order: the alias YOU set for a saved contact wins,
    /// else the poster's .kachat name, else a shortened Kaspa address.
    private func posterDisplayName(_ address: String) -> String {
        guard !address.isEmpty else { return AppLocalization.string("Unknown") }
        if let assigned = ContactsManager.shared.getContact(byAddress: address)?.assignedName {
            return Self.displayKasName(assigned)
        }
        // Who they are: their .kachat name (a .kas domain isn't identity since 5.2).
        if let name = KachatLive.identityName(address) { return name }
        return Contact.generateDefaultAlias(from: address)
    }

    /// "Alice reposted", or "You reposted" for your own, over a repost drawn as X draws it.
    private func repostLine(for post: DraftPost) -> String? {
        guard let by = post.repostedBy else { return nil }
        let me = WalletManager.shared.currentWallet?.publicAddress ?? ""
        if !me.isEmpty, by.address.lowercased() == me.lowercased() { return AppLocalization.string("You reposted") }
        return String(format: AppLocalization.string("%@ reposted"), posterDisplayName(by.address))
    }

    /// A name as it is SHOWN: as the user wrote it, trimmed.
    static func displayKasName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Local-only engagement toggles (pure UI state, no wiring)

    /// Applies a mutation to a post OR any of its comments, found by id - one code path for
    /// engagement on both levels of the thread.
    /// Mutates EVERY node with this id, in every tree and at any depth. Remote posts carry a
    /// DETERMINISTIC id (stableId from the txid), so the same post routinely exists as several
    /// nodes at once - e.g. a reply is both a top-level feed card in `remotePosts` AND a
    /// comment node inside its parent's thread. The old first-match-and-return version updated
    /// only whichever twin the search order hit first (usually the newer feed card, which
    /// sits BEFORE its parent in the newest-first feed), so a like/dislike/repost/bookmark
    /// made inside an open thread landed on the twin and the thread kept rendering the
    /// untouched node until it was closed and reopened.
    /// The post a screen is opened on stays findable while it shows. It was found in a feed or
    /// profile list, and the feed's reload as the Posts tab came up replaced that list, so the
    /// screen read "This post could not be loaded" on the first tap of a notification (owner,
    /// 2026-12-06; the second tap found the copy the first had fetched). `chainResolvedPosts`
    /// is emptied only on an account switch, and `mutatePosts` keeps every copy current.
    /// Opened again while pinned (a bookmark, an ancestor kept for good, one opened earlier),
    /// the copy handed in replaces the pin, which could be minutes old; the replies the pin
    /// already loaded stay when the new copy has none (Desktop's audit 2026-12-07 M12).
    private func pinOpenedPost(_ post: DraftPost) {
        if let index = chainResolvedPosts.firstIndex(where: { $0.id == post.id }) {
            var fresh = post
            if fresh.comments.isEmpty { fresh.comments = chainResolvedPosts[index].comments }
            if fresh != chainResolvedPosts[index] { chainResolvedPosts[index] = fresh }
            return
        }
        chainResolvedPosts.append(post)
        pinnedOpenedIds.insert(post.id)
    }

    /// A feed or profile reload, carried to the pins with the same transaction id: the open
    /// post reads its pin first (`findPost`), so without this its counts, `*ByMe` flags and an
    /// edit made on another device stayed as they were when it was opened. Only those: the
    /// pin's loaded replies and its thread are its own. A vote still going out keeps its counts,
    /// and an edit of ours not yet confirmed keeps its text. Once per reload, top-level pins
    /// only (Desktop's audit 2026-12-07 M12).
    private func refreshPins(from reloaded: [DraftPost]) {
        guard !chainResolvedPosts.isEmpty || !posts.isEmpty, !reloaded.isEmpty else { return }
        let byRemoteId = Dictionary(reloaded.compactMap { post in post.remoteId.map { ($0, post) } },
                                    uniquingKeysWith: { first, _ in first })
        if let pins = Self.refreshed(chainResolvedPosts, from: byRemoteId) { chainResolvedPosts = pins }
        // a post made since K opened keeps its own card: its likes, reposts and replies stood still until K was closed
        // (audit 2026-12-28 M13)
        if let own = Self.refreshed(posts, from: byRemoteId) { posts = own }
    }

    /// `held` with what the reloaded copies say now; nil when nothing changed.
    private static func refreshed(_ held: [DraftPost], from byRemoteId: [String: DraftPost]) -> [DraftPost]? {
        var pins = held
        var changed = false
        for index in pins.indices {
            let pin = pins[index]
            guard let remoteId = pin.remoteId, let fresh = byRemoteId[remoteId],
                  pin.deliveryStatus == .sent, !pin.pendingDeletion else { continue }
            var updated = pin
            if !KaPostsActionHolds.shared.isVoting(remoteId) {
                updated.likes = fresh.likes
                updated.dislikes = fresh.dislikes
                updated.likedByMe = fresh.likedByMe
                updated.dislikedByMe = fresh.dislikedByMe
            }
            updated.reposts = fresh.reposts
            updated.tips = fresh.tips
            updated.remoteReplyCount = fresh.remoteReplyCount
            updated.repostedByMe = fresh.repostedByMe
            updated.bookmarkedByMe = fresh.bookmarkedByMe
            if (fresh.editedAt ?? .distantPast) > (pin.editedAt ?? .distantPast) {
                updated.text = fresh.text
                updated.editedAt = fresh.editedAt
                updated.mentionedPubkeys = fresh.mentionedPubkeys
            }
            if updated != pin {
                pins[index] = updated
                changed = true
            }
        }
        return changed ? pins : nil
    }

    /// The pins `pinOpenedPost` added, let go once their post is off both thread stacks, so
    /// `chainResolvedPosts` doesn't keep every post opened this session (audit 2026-12-06 L22).
    /// A beat later, after the cover's own close, and checked again then: a post opened again
    /// meanwhile is on a stack and stays.
    private func releaseClosedPins() {
        guard !pinnedOpenedIds.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            let shown = Set(threadStack).union(profileThreadStack).union(profilesBelow.flatMap(\.stack))
            // A bookmarked one may be all the Bookmarks screen has of it.
            let bookmarked = Set(chainResolvedPosts.filter(\.bookmarkedByMe).map(\.id))
            let released = pinnedOpenedIds.subtracting(shown).subtracting(bookmarked)
            guard !released.isEmpty else { return }
            pinnedOpenedIds.subtract(released)
            chainResolvedPosts.removeAll { released.contains($0.id) }
        }
    }

    private func mutatePost(id: UUID, _ transform: (inout DraftPost) -> Void) {
        mutatePosts(where: { $0.id == id }, transform)
    }

    /// Every node carrying this transaction id, local cards included (they keep their own ids).
    private func mutatePosts(remoteId: String, _ transform: (inout DraftPost) -> Void) {
        mutatePosts(where: { $0.remoteId == remoteId }, transform)
    }

    private func mutatePosts(where matches: (DraftPost) -> Bool, _ transform: (inout DraftPost) -> Void) {
        func mutate(_ list: inout [DraftPost]) {
            for index in list.indices {
                if matches(list[index]) {
                    transform(&list[index])
                }
                mutate(&list[index].comments)
            }
        }
        mutate(&posts)
        mutate(&remotePosts)
        // the source set aside too, so a like or bookmark made here shows when it comes back
        for (source, stashed) in stashedFeeds {
            var updated = stashed.posts
            mutate(&updated)
            if updated != stashed.posts { stashedFeeds[source]?.posts = updated }
        }
        mutate(&posterProfilePosts)
        mutate(&posterProfileReplies)
        for level in profilesBelow.indices {
            mutate(&profilesBelow[level].posts)
            mutate(&profilesBelow[level].replies)
        }
        mutate(&myProfileRemotePosts)
        mutate(&myProfileRemoteReplies)
        mutate(&chainResolvedPosts)
        // reposted posts drawn from their fetched copies (`presentingReposts`)
        if !repostOriginals.isEmpty {
            var updated = repostOriginals
            for key in Array(updated.keys) {
                guard var post = updated[key], matches(post) else { continue }
                transform(&post)
                updated[key] = post
            }
            if updated != repostOriginals { repostOriginals = updated }
        }
        // The open thread's "Thread" section renders from threadChains COPIES (and segments
        // beyond the first exist ONLY there), so keep them in step too - otherwise an action
        // on a chain segment never renders while the thread stays open.
        for (rootId, chain) in threadChains {
            var updated = chain
            mutate(&updated)
            if updated != chain { threadChains[rootId] = updated }
        }
    }

    /// Whether this post is open, on screen or under what is.
    private func isOpenThread(_ id: UUID) -> Bool {
        threadStack.contains(id) || profileThreadStack.contains(id) || profilesBelow.contains { $0.stack.contains(id) }
    }

    /// Recursive lookup mirroring mutatePost's coverage (mutatePost updates every twin, so any
    /// match renders the same state). Thread-chain copies are searched LAST: segments beyond
    /// the first live only in `threadChains`, and without that fallback opening one of them
    /// as its own thread came up empty.
    private func findPost(id: UUID) -> DraftPost? {
        func search(_ list: [DraftPost]) -> DraftPost? {
            for post in list {
                if post.id == id { return post }
                if let hit = search(post.comments) { return hit }
            }
            return nil
        }
        // A post on screen in a thread is read from its pinned copy, which holds the replies
        // fetched for it: a feed reload puts a copy with none in front of it in `remotePosts`,
        // and the notified reply and its scroll target went with it (audit 2026-12-06 M15).
        if isOpenThread(id),
           let pinned = chainResolvedPosts.first(where: { $0.id == id }) {
            return pinned
        }
        if let hit = search(posts) ?? search(remotePosts) ?? search(posterProfilePosts)
            ?? search(posterProfileReplies) ?? search(profilesBelow.flatMap { $0.posts + $0.replies })
            ?? search(myProfileRemotePosts) ?? search(myProfileRemoteReplies)
            ?? search(chainResolvedPosts) ?? search(Array(repostOriginals.values)) {
            return hit
        }
        for chain in threadChains.values {
            if let hit = search(chain) { return hit }
        }
        return nil
    }

    /// findPost by the on-chain txid instead of the local UUID, same recursive coverage.
    private func findPost(byRemoteId remoteId: String) -> DraftPost? {
        func search(_ list: [DraftPost]) -> DraftPost? {
            for post in list {
                if post.remoteId == remoteId { return post }
                if let hit = search(post.comments) { return hit }
            }
            return nil
        }
        if let hit = search(posts) ?? search(remotePosts) ?? search(posterProfilePosts)
            ?? search(posterProfileReplies) ?? search(profilesBelow.flatMap { $0.posts + $0.replies })
            ?? search(myProfileRemotePosts) ?? search(myProfileRemoteReplies)
            ?? search(chainResolvedPosts) ?? search(Array(repostOriginals.values)) {
            return hit
        }
        for chain in threadChains.values {
            if let hit = search(chain) { return hit }
        }
        return nil
    }

    /// Bottom toast stack: the post-undo countdown (while a submit is being held) above the
    /// on-chain confirmation capsule.
    private var toastOverlay: some View {
        VStack(spacing: 8) {
            ForEach(undoToasts.suffix(Self.visibleUndoToasts)) { undo in
                HStack(spacing: 8) {
                    TimelineView(.periodic(from: .now, by: 0.25)) { context in
                        let remaining = max(0, Int(ceil(undo.deadline.timeIntervalSince(context.date))))
                        Text("\(AppLocalization.string(undo.label)) in \(remaining)s")
                            .font(.footnote.weight(.semibold))
                            .monospacedDigit()
                    }
                    Button {
                        Haptics.impact(.light)
                        undoPendingPost(undo)
                    } label: {
                        Text("Undo")
                            .font(.footnote.weight(.bold))
                            .foregroundColor(.orange)
                            .underline()
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(toastCapsule)
                .padding(.horizontal, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let toast = actionToast {
                HStack(spacing: 8) {
                    Image(systemName: toast.isFailure ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundColor(toast.isFailure ? .red : .green)
                    // Localized where it is made (`showActionToast`'s callers).
                    Text(verbatim: toast.message)
                        .font(.footnote.weight(.semibold))
                        // a long message wraps inside the screen instead of running off it
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if !toast.txId.isEmpty {
                        Button {
                            if let url = settingsViewModel.settings.kaspaExplorer.txURL(for: toast.txId) {
                                openURL(url)
                            }
                        } label: {
                            Text("View")
                                .font(.footnote.weight(.bold))
                                .foregroundColor(.accentColor)
                                .underline()
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(toastCapsule)
                .padding(.horizontal, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.bottom, 84)
    }

    /// A capsule on one line; a rounded card when the message wraps, so a two-line toast's
    /// ends aren't cut off by a capsule's half circles.
    private var toastCapsule: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return shape
            .fill(.regularMaterial)
            .overlay(shape.stroke(KPalette.hairline, lineWidth: 0.8))
            .shadow(color: Color.black.opacity(0.15), radius: 10, x: 0, y: 4)
    }

    /// Inserts the optimistic post immediately, then holds the on-chain submit behind the 5s
    /// Undo toast - Undo pulls the card before anything touches the network.
    /// Resolve the @domain tokens in a post to the pubkeys the indexer needs in mentioned_pubkeys.
    /// Tapped @mention: resolve the KNS domain to its owner and open that user's profile.
    /// Works for ANY KNS domain, contact or not. No key is handed over: the address gives only
    /// the x-only key, and a K key starts with 02 or 03 - the profile resolves which (XP-034), so
    /// Follow never posts for a guessed key (9fe4dd3).
    /// Any sheet currently up (thread detail, etc.) is dismissed first - only one sheet can
    /// present at a time, so the profile waits for the dismissal animation.
    private func openMentionProfile(domain: String, signed: [String] = [], signedForToken: String? = nil) {
        Task {
            guard let address = await Self.mentionAddress(domain, signed: signed, signedForToken: signedForToken) else { return }
            // your own @: the dock's Profile tab (owner, 2026-11-25), not a visitor's copy
            if let me = WalletManager.shared.currentWallet?.publicAddress, me.lowercased() == address.lowercased() {
                detailTarget = nil
                KaPostsDeepLink.openProfile(address: address)
                return
            }
            // from the feed, a post or a profile: straight over it, so Back returns there (audit 2026-12-31)
            if menuSheet == nil, quoteComposerTarget == nil, threadQuoteComposerTarget == nil, profileQuoteComposerTarget == nil,
               replyComposerTarget == nil, threadReplyComposerTarget == nil, profileReplyComposerTarget == nil, !showComposer {
                guard profileDetailTarget != nil || profileTarget?.address.lowercased() != address.lowercased() else { return }
                openPosterProfile(address: address, pubkey: nil)
                return
            }
            // Bookmarks and Search too: the profile is the feed's, which can't show over them (audit 2026-12-29)
            let hadSheetUp = menuSheet != nil || detailTarget != nil || quoteComposerTarget != nil
                || threadQuoteComposerTarget != nil || profileQuoteComposerTarget != nil
                || menuQuoteComposerTarget != nil || replyComposerTarget != nil
                || threadReplyComposerTarget != nil || profileReplyComposerTarget != nil
                || menuReplyComposerTarget != nil || showComposer
            menuSheet = nil
            closeThread()
            quoteComposerTarget = nil
            threadQuoteComposerTarget = nil
            profileQuoteComposerTarget = nil
            menuQuoteComposerTarget = nil
            // The reply composers dismiss with the rest: only one sheet can present at a time, so
            // one left up would swallow the profile this is opening.
            replyComposerTarget = nil
            threadReplyComposerTarget = nil
            profileReplyComposerTarget = nil
            menuReplyComposerTarget = nil
            newPostComposer = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + (hadSheetUp ? 0.45 : 0)) {
                openPosterProfile(address: address, pubkey: nil)
            }
        }
    }

    /// The bare @domain tokens in `text`, in order, deduped.
    /// The owner address of an @mention token. Mentions have their own rule (IOS-068/069), not
    /// the address fields' .kachat-only one:
    /// - with the post's signed mentions (`signed`), the answer whose owner the author signed -
    ///   who the token meant when it was written, whoever holds the name today;
    /// - otherwise its .kachat owner (the only name service K reads since 2026-11-23).
    /// - `signedForToken`: the one key the post signed for its one @token (`KaPostCellView`), opened
    ///   when no signed key is the name's holder today; nil opens nothing then.
    static func mentionAddress(_ token: String, signed: [String] = [], signedForToken: String? = nil) async -> String? {
        let results = await NameServicesClient.shared.resolveEverywhere(token)
        if !signed.isEmpty {
            // On the x-only key: an address gives only x, and the signed key may start 03.
            let keys = Set(signed.map(KaPostsChainPosts.xOnly))
            let typed = NameServiceTLD.splitTypedName(token).tld
            let ordered = results.filter { $0.tld == typed } + results.filter { $0.tld != typed }
            if let match = ordered.first(where: { r in
                guard let address = r.address, let pk = KaPostsAPIClient.kapostPubkey(fromAddress: address) else { return false }
                return keys.contains(KaPostsChainPosts.xOnly(pk))
            }) {
                return match.address
            }
            // None is today's holder: the name changed hands since it was written. Who the author
            // signed is opened, never today's holder (audit 2026-12-17-2): the key signed for this
            // token when the post makes that plain (`signedForToken`), else nothing.
            guard let signedForToken else { return nil }
            return KaPostsAPIClient.kaspaAddress(fromPubkey: signedForToken)
        }
        return NameServicesClient.primary(of: results, typed: token)?.address
    }

    /// The @mention tokens in `text`, each with the ending it was typed with (".kas" kept).
    static func mentionTokens(in text: String) -> [String] {
        let ns = text as NSString
        guard let regex = try? NSRegularExpression(
            pattern: "(^|[\\s(\\[{<\"'])@([a-z0-9-]+(?:\\.[a-z0-9-]+)*)",
            options: [.caseInsensitive]
        ) else { return [] }
        var seen = Set<String>()
        var out: [String] = []
        regex.enumerateMatches(in: text, options: [], range: NSRange(location: 0, length: ns.length)) { match, _, _ in
            guard let match = match, match.numberOfRanges >= 3 else { return }
            let token = ns.substring(with: match.range(at: 2)).lowercased()
            if !token.isEmpty, seen.insert(token).inserted { out.append(token) }
        }
        return out
    }

    /// Resolves every @domain in `text` to a compressed pubkey for mentioned_pubkeys. Chatted
    /// contacts resolve from the local KNS cache; ANYONE else with a KNS domain resolves live
    /// through resolveDomain (owner address -> pubkey). Unresolvable tokens stay plain text.
    @MainActor static func mentionedPubkeys(in text: String) async -> [String] {
        guard MentionsFeature.enabled else { return [] }
        // Scanned on the RENDERED text, not the source. The @ token has to start a word, so
        // "**@alice.kas**" hides the mention behind the bold markers: the reader would see a
        // highlighted, tappable mention (the cell renders the same rendered text) while the
        // signed mentions array went out empty and @alice was never notified.
        let tokens = Self.mentionTokens(in: KaPostsMarkdown.render(text).text)
        guard !tokens.isEmpty else { return [] }
        var found = Set<String>()
        var out: [String] = []
        for token in tokens {
            // the token's .kachat owner
            if let address = await Self.mentionAddress(token),
               let pubkey = KaPostsAPIClient.kapostPubkey(fromAddress: address) {
                let real = await Self.mentionPubkey(guessed: pubkey)
                if found.insert(KaPostsChainPosts.xOnly(real)).inserted { out.append(real) }
            }
        }
        return out
    }

    /// Mentioned people's real keys, by x-only key, for this run: a key never changes parity.
    /// Capped (audit 2026-11-29): past the cap it starts over; a dropped key is looked up again.
    @MainActor private static var mentionKeyCache: [String: String] = [:]
    private static let mentionKeyCacheLimit = 1_000

    /// The key a mention signs: the person's real "02"/"03" key, worked out the way Follow does
    /// (`resolveKaPostsPubkey`), since an address gives only x and about half of keys start 03.
    /// Someone who has never posted keeps the "02" guess, which only an indexer matching on the
    /// x-only key can notify.
    @MainActor private static func mentionPubkey(guessed: String) async -> String {
        let xOnly = KaPostsChainPosts.xOnly(guessed)
        if let cached = mentionKeyCache[xOnly] { return cached }
        guard let address = KaPostsAPIClient.kaspaAddress(fromPubkey: guessed),
              let real = await resolveKaPostsPubkey(address: address) else { return guessed }
        if mentionKeyCache.count >= mentionKeyCacheLimit { mentionKeyCache.removeAll() }
        mentionKeyCache[xOnly] = real
        return real
    }

    /// Unposted work for an in-flight or failed thread, keyed by the root post's LOCAL id.
    /// `rootText` is non-nil until the root actually posts; `parentTxId` is the txid the next
    /// segment must chain to. Kept until every segment lands, so Retry RESUMES the chain from
    /// exactly where it failed instead of reposting only the root.
    struct ThreadRemainder {
        var rootText: String?
        var segments: [String]
        var parentTxId: String?
    }
    @State private var threadRemainders: [UUID: ThreadRemainder] = [:]

    /// X-style thread: the first segment becomes a top-level post, each following segment a
    /// reply to the PREVIOUS one. Threads submit sequentially right away (each segment needs
    /// the previous txid) - no 5s undo window; the optimistic root post carries the pending/
    /// sent/failed state for the whole chain.
    private func scheduleThread(_ segments: [String]) {
        guard let first = segments.first else { return }
        guard segments.count > 1 else {
            schedulePost(text: first)
            return
        }
        let myAddress = WalletManager.shared.currentWallet?.publicAddress ?? ""
        var rootPost = DraftPost(text: first, timestamp: Date(), posterAddress: myAddress)
        rootPost.posterPubkey = try? KaPostsAPIClient.shared.requesterPubkey()
        rootPost.deliveryStatus = .pending
        rootPost.isLocalThreadRoot = true
        let localId = rootPost.id
        posts.insert(rootPost, at: 0)
        heldPosts.holdThread(localId, segments: segments)
        // A thread used to submit the instant it was composed - the one compose action with no
        // undo window at all, and the one where a mistake costs the most to fix, since every
        // segment is its own transaction. Same 5s hold as a single post now.
        //
        // threadRemainders is written INSIDE the scheduled block on purpose: it is the resume
        // ledger, and an undone thread must leave nothing behind for a later retry to pick up.
        let key = "post:\(localId)"
        showUndoToast(
            key: key,
            postId: localId,
            label: "Posting thread",
            draftText: segments.last,
            draftSegments: segments
        )
        scheduler.schedule(key: key) {
            clearUndoToast(key: key)
            threadRemainders[localId] = ThreadRemainder(rootText: first, segments: Array(segments.dropFirst()), parentTxId: nil)
            continueThread(localId: localId)
        }
    }

    /// Sequential, RESUMABLE chain submitter. Consecutive payload txs spend each other's change
    /// before the node has indexed it, so every segment gets a settle delay plus a retry loop -
    /// and progress persists to `threadRemainders` after every landed segment, so a mid-chain
    /// failure retried later continues from the next unposted segment.
    private func continueThread(localId: UUID) {
        guard threadRemainders[localId] != nil else { return }
        mutatePost(id: localId) { $0.deliveryStatus = .pending }
        // The account that wrote the thread (its root card's author, so a Retry after a switch
        // can't sign it as the next account): after a switch, the rest would be signed by another.
        let owner = findPost(id: localId)?.posterAddress ?? WalletManager.shared.currentWallet?.publicAddress ?? ""
        func stillOwner() -> Bool { WalletManager.shared.currentWallet?.publicAddress == owner }
        Task {
            do {
                let myPubkey = try? KaPostsAPIClient.shared.requesterPubkey()
                if let rootText = threadRemainders[localId]?.rootText {
                    let rootTxId = try await submitWithUtxoRetry(owner: owner) {
                        try await KaPostsAPIClient.shared.submitPost(
                            text: rootText, mentionedPubkeys: await Self.mentionedPubkeys(in: rootText),
                            expectedOwner: owner
                        )
                    }
                    mutatePost(id: localId) { $0.remoteId = rootTxId }
                    threadRemainders[localId]?.rootText = nil
                    threadRemainders[localId]?.parentTxId = rootTxId
                    holdThreadRemainder(localId)
                }
                while let remainder = threadRemainders[localId],
                      let segment = remainder.segments.first,
                      let parentTxId = remainder.parentTxId {
                    // Let the previous tx's change land in the node's UTXO index (~1s blocks).
                    try await Task.sleep(nanoseconds: 1_500_000_000)
                    guard stillOwner() else {
                        AppLog.log("[KaPosts] Thread stopped: the account changed mid-chain")
                        return
                    }
                    let segmentMentions = await Self.mentionedPubkeys(in: segment)
                    let txId = try await submitWithUtxoRetry(owner: owner) {
                        try await KaPostsAPIClient.shared.submitReply(
                            text: segment, postId: parentTxId, parentAuthorPubkey: myPubkey,
                            mentionedPubkeys: segmentMentions, expectedOwner: owner
                        )
                    }
                    threadRemainders[localId]?.segments.removeFirst()
                    threadRemainders[localId]?.parentTxId = txId
                    holdThreadRemainder(localId)
                }
                threadRemainders[localId] = nil
                heldPosts.release(localId)
                mutatePost(id: localId) { $0.deliveryStatus = .sent }
            } catch {
                let status = Self.failureStatus(for: error)
                mutatePost(id: localId) { $0.deliveryStatus = status }
                AppLog.log("[KaPosts] Thread submit failed (resumable): %@", error.localizedDescription)
                // Not confirmed has no Retry, so nothing would ever send the rest.
                if status == .unconfirmed, threadRemainders[localId] != nil {
                    unconfirmedThreadId = localId
                    actionError = AppLocalization.string("The network didn't confirm part of your thread, so the rest wasn't sent. Save what's left as a draft? Its first post may have gone through, so check before posting it again.")
                }
            }
        }
    }

    /// What's left of a thread going out: all a kill would lose. A single reply left keeps its
    /// link to the post before it; several go back as a thread of their own.
    private func holdThreadRemainder(_ localId: UUID) {
        guard let remainder = threadRemainders[localId] else { return }
        let rest = (remainder.rootText.map { [$0] } ?? []) + remainder.segments
        guard !rest.isEmpty else { return }
        heldPosts.holdThread(localId, segments: rest, replyRemoteId: rest.count == 1 ? remainder.parentTxId : nil)
    }

    /// A plain error: the notice (UI4).
    private var actionNoticeBinding: Binding<String?> {
        Binding(get: { unconfirmedThreadId == nil ? actionError : nil },
                set: { if $0 == nil { actionError = nil } })
    }

    /// A thread that may not have gone out: Save as Draft or Not Now (UI4). Put back with no choice picked (another
    /// panel was up, the section hidden), its text is kept as a draft, never lost.
    private var unconfirmedThreadQuestionShown: Binding<Bool> {
        Binding(get: { actionError != nil && unconfirmedThreadId != nil },
                set: { shown in
                    guard !shown else { return }
                    DispatchQueue.main.async {
                        if unconfirmedThreadId != nil { settleUnconfirmedThread(saveDraft: true) }
                    }
                })
    }

    private func settleUnconfirmedThread(saveDraft: Bool) {
        if let id = unconfirmedThreadId {
            if saveDraft { heldPosts.saveAsDraft(id) } else { heldPosts.release(id) }
        }
        unconfirmedThreadId = nil
        actionError = nil
    }

    private var heldPosts: KaPostsHeldPostStore { .shared }

    // MARK: - Thread reading (X-style "View thread")

    /// The author's own continuation chain for an opened root post, keyed by the root's local
    /// id: [segment2, segment3, ...]. Loaded by walking self-authored replies link by link.
    @State private var threadChains: [UUID: [DraftPost]] = [:]
    /// The order an open post's replies are shown in, kept while it's open (audit 2026-11-25
    /// L4). A plain box: writing it while a body is drawn starts no new pass.
    @State private var commentOrderMemo = CommentOrderMemo()

    /// Each open post's reply order, by reply key (its txid, or its local id before it has one).
    /// Ranked once, when the replies first show: re-sorting on every pass (three per body, with a
    /// follow lookup in each comparison) cost time while scrolling, and moved rows under the
    /// reader each time a page or a like landed. Rows already shown keep their place; replies
    /// that arrive later (the next page) are ranked among themselves and go below, except your
    /// own fresh reply, which goes up with the poster's and yours as X shows it.
    private final class CommentOrderMemo {
        private var orders: [UUID: [String]] = [:]

        static func key(_ reply: DraftPost) -> String { reply.remoteId ?? reply.id.uuidString }

        /// Closed: the next opening ranks afresh, with the likes as they are then.
        func forget(_ postId: UUID) { orders[postId] = nil }

        func ordered(
            _ replies: [DraftPost],
            for postId: UUID,
            rank: ([DraftPost]) -> [DraftPost],
            goesUp: (DraftPost) -> Bool,
            isTopTier: (DraftPost) -> Bool
        ) -> [DraftPost] {
            var byKey: [String: DraftPost] = [:]
            byKey.reserveCapacity(replies.count)
            for reply in replies where byKey[Self.key(reply)] == nil {
                byKey[Self.key(reply)] = reply
            }
            let previous = orders[postId] ?? []
            var shown = previous.compactMap { byKey[$0] }
            let known = Set(previous)
            var seenNew = Set<String>()
            let arrived = replies.filter { reply in
                let key = Self.key(reply)
                return !known.contains(key) && seenNew.insert(key).inserted
            }
            if arrived.isEmpty && shown.count == previous.count { return shown }
            let ranked = rank(arrived)
            if previous.isEmpty {
                shown = ranked
            } else {
                let up = ranked.filter(goesUp)
                // after the replies already shown at the top (the poster's own and yours)
                let insertAt = shown.firstIndex { !isTopTier($0) } ?? shown.count
                shown.insert(contentsOf: up, at: insertAt)
                shown.append(contentsOf: ranked.filter { !goesUp($0) })
            }
            orders[postId] = shown.map(Self.key)
            return shown
        }
    }
    /// Probe bookkeeping that must NOT touch SwiftUI state: claims and negative results live in
    /// a plain reference box, so the write every NEW ROW makes as it scrolls in is invisible to
    /// the render loop. Keeping these in @State invalidated the entire feed twice per revealed
    /// post (once for the claim, once for the - usually negative - result), which is exactly the
    /// scroll jank the Android port hit with its observable probe-claim maps. Only a POSITIVE
    /// "this is a thread root" changes pixels, so only that lands in @State below.
    ///
    /// Claims (and the roots they found) persist across launches: relaunching the app and
    /// re-asking for every commented post in the feed was pure waste. FIFO-capped so the store
    /// cannot grow without bound; the oldest claims fall off and simply get probed again someday.
    ///
    /// A root is for good, but "no thread here" is not: the author can add a self-reply later,
    /// and a thread's root is often probed before its second part is indexed. Kept for good, that
    /// answer hid "View thread" until 2,048 newer claims pushed it out. It now expires
    /// (`noThreadAnswerLifetime`), soon for a new post, after a day at most.
    ///
    /// One box for the whole app: the Feed and Profile tabs each have a KaPostsView, and each
    /// with its own box saved its claims over the other's under the same keys.
    private final class ThreadProbeClaims {
        static let shared = ThreadProbeClaims()
        private init() {
            for key in Self.legacyKeys { UserDefaults.standard.removeObject(forKey: key) }
            // A save still waiting goes out before the app can be suspended.
            backgroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.saveNow() }
        }
        private var backgroundObserver: NSObjectProtocol?

        // v2 (2026-11-25): opening a post used to record it as a thread root when its only reply
        // was someone else's, and those roots were kept for good. New keys ask every post again
        // under the poster-only rule; the old ones are removed once (`dropLegacyKeys`).
        private static let claimedKey = "kachat_kaposts_thread_probe_claimed_v2"
        private static let rootsKey = "kachat_kaposts_thread_probe_roots_v2"
        private static let expiryKey = "kachat_kaposts_thread_probe_expiry_v2"
        private static let legacyKeys = [
            "kachat_kaposts_thread_probe_claimed",
            "kachat_kaposts_thread_probe_roots",
            "kachat_kaposts_thread_probe_expiry",
        ]
        private static let capacity = 2048

        /// How long "no thread" holds for a post this old: as long as the post has existed,
        /// from 10 minutes to a day.
        static func noThreadAnswerLifetime(postAge: TimeInterval) -> TimeInterval {
            min(max(postAge, 600), 86_400)
        }
        /// How many probes may be on the wire at once. One flick through a fresh feed reveals
        /// dozens of rows, and each used to fire its request immediately.
        static let maxInFlight = 4
        /// How long a row must stay on screen before its probe is sent.
        static let probeDwellNanos: UInt64 = 600_000_000

        /// Loaded lazily, on first use: reading a couple of thousand ids out of UserDefaults
        /// before any probe needs them would be a cost of its own.
        private lazy var order: [String] = UserDefaults.standard.stringArray(forKey: Self.claimedKey) ?? []
        private lazy var claimedSet: Set<String> = Set(order)
        private lazy var rootsSet: Set<String> = Set(UserDefaults.standard.stringArray(forKey: Self.rootsKey) ?? [])
        /// When each claim's "no thread" answer stops counting (seconds since 1970).
        private lazy var expiry: [String: Double] =
            (UserDefaults.standard.dictionary(forKey: Self.expiryKey) as? [String: Double]) ?? [:]
        var inFlight = 0
        private var saveScheduled = false

        /// Persisted positive results - the roots `threadRootIds` starts from.
        var persistedRoots: Set<String> { rootsSet }

        /// Whether `id` was asked and its answer still holds: a root for good, "no thread" until
        /// it expires. A claim saved before answers expired has no time and is asked once more.
        func isSettled(_ id: String) -> Bool {
            guard claimedSet.contains(id) else { return false }
            if rootsSet.contains(id) { return true }
            guard let until = expiry[id] else { return false }
            return until > Date().timeIntervalSince1970
        }

        /// `answerLifetime`: how long a "no thread" answer to this claim holds.
        func claim(_ id: String, answerLifetime: TimeInterval = 86_400) {
            expiry[id] = Date().timeIntervalSince1970 + answerLifetime
            guard claimedSet.insert(id).inserted else {
                scheduleSave()
                return
            }
            order.append(id)
            if order.count > Self.capacity {
                let dropped = order.removeFirst()
                claimedSet.remove(dropped)
                rootsSet.remove(dropped)
                expiry[dropped] = nil
            }
            scheduleSave()
        }

        /// A probe that was cancelled before it asked anything should be asked again later.
        func unclaim(_ id: String) {
            expiry[id] = nil
            guard claimedSet.remove(id) != nil else { return }
            order.removeAll { $0 == id }
            scheduleSave()
        }

        func markRoot(_ id: String) {
            rootsSet.insert(id)
            scheduleSave()
        }

        /// A root whose poster's own reply is gone (deleted, or a mark from before the
        /// poster-only rule): back to "no thread", held as long as a fresh probe's answer.
        func unmarkRoot(_ id: String, answerLifetime: TimeInterval) {
            guard rootsSet.remove(id) != nil else { return }
            claim(id, answerLifetime: answerLifetime)
        }

        /// One UserDefaults write per burst of claims, not one per revealed row. Every 10 s at
        /// most: a second apart, scrolling a feed kept writing the three 2,048-entry lists (P10).
        private func scheduleSave() {
            guard !saveScheduled else { return }
            saveScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                self?.saveNow()
            }
        }

        private func saveNow() {
            guard saveScheduled else { return }
            saveScheduled = false
            UserDefaults.standard.set(order, forKey: Self.claimedKey)
            UserDefaults.standard.set(Array(rootsSet), forKey: Self.rootsKey)
            UserDefaults.standard.set(expiry, forKey: Self.expiryKey)
        }
    }
    /// The shared box: mutating its contents never triggers a body pass.
    private var threadProbeClaims: ThreadProbeClaims { .shared }
    /// Confirmed thread roots (post txids) found THIS session - the only probe outcome the UI
    /// shows. Earlier sessions' roots are read from the claims box.
    @State private var threadRootIds: Set<String> = []

    private func isThreadRoot(_ post: DraftPost) -> Bool {
        if post.isLocalThreadRoot { return true }
        guard let remoteId = post.remoteId else { return false }
        return threadRootIds.contains(remoteId) || threadProbeClaims.persistedRoots.contains(remoteId)
    }

    /// Cheap feed probe, run once per commented post as its cell appears: fetch the first reply
    /// page and check for a self-authored reply (X's own "Show this thread" heuristic).
    /// Deduped and cached across launches (`ThreadProbeClaims`: one ask per post, its answer kept
    /// for as long as the post has existed, up to a day), at most `maxInFlight` at once, and only
    /// for a row that stays on screen `probeDwellNanos`: a fling past fifty rows asks nothing.
    /// The indexer has no batched replies read to fold these into one request.
    private func probeThreadRoot(_ post: DraftPost) async {
        guard let remoteId = post.remoteId,
              !post.isLocalThreadRoot,
              commentCount(of: post) > 0,
              !threadProbeClaims.isSettled(remoteId) else { return }
        // A row scrolled past (its `.task` cancelled) during the wait asks nothing.
        try? await Task.sleep(nanoseconds: ThreadProbeClaims.probeDwellNanos)
        guard !Task.isCancelled, !threadProbeClaims.isSettled(remoteId) else { return }
        // claim, so one post isn't probed twice while its answer holds
        threadProbeClaims.claim(remoteId, answerLifetime: ThreadProbeClaims.noThreadAnswerLifetime(
            postAge: Date().timeIntervalSince(post.timestamp)
        ))
        // Wait for a slot rather than firing at once. Polling instead of a continuation queue
        // so a row that scrolls back out while waiting (its `.task` is cancelled) just leaves,
        // and gives its claim back so the next appearance asks the question it never got to.
        while threadProbeClaims.inFlight >= ThreadProbeClaims.maxInFlight {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if Task.isCancelled {
                threadProbeClaims.unclaim(remoteId)
                return
            }
        }
        threadProbeClaims.inFlight += 1
        defer { threadProbeClaims.inFlight -= 1 }
        guard let page = try? await KaPostsAPIClient.shared.fetchReplies(postId: remoteId, limit: 10, before: nil) else {
            // Cancelled (the row scrolled away) or failed: no answer, so the claim, which
            // persists, mustn't stop the next appearance from asking.
            threadProbeClaims.unclaim(remoteId)
            return
        }
        if page.posts.contains(where: { reply in
            KaPostsAPIClient.kaspaAddress(fromPubkey: reply.userPublicKey) == post.posterAddress
        }) {
            threadRootIds.insert(remoteId)
            threadProbeClaims.markRoot(remoteId)
        }
    }

    /// Walks the author's self-reply chain from an opened root: segment 2 comes from the
    /// already-loaded direct replies, each further segment from fetching the previous one's
    /// replies (a thread is root <- seg2 <- seg3 ... by the same author). Capped defensively.
    private func loadSelfThreadChain(rootId: UUID) async {
        guard let root = findPost(id: rootId), root.remoteId != nil else { return }
        var chain: [DraftPost] = []
        var candidates = visibleComments(of: root).filter { $0.remoteId != nil }
        var hops = 0
        while hops < 25 {
            // A thread is the poster's own posts, each under their previous one, as on X (owner,
            // 2026-11-25): someone else's reply is a comment, never part of the thread, even when
            // it's the only reply. Following any lone reply made a post with one comment from
            // someone else show "View thread" and put that comment in the Thread section.
            let next = candidates
                .filter { $0.posterAddress == root.posterAddress }
                .sorted { $0.timestamp < $1.timestamp }
                .first
            guard let segment = next, let segmentRemoteId = segment.remoteId else { break }
            chain.append(segment)
            hops += 1
            guard let page = try? await KaPostsAPIClient.shared.fetchReplies(postId: segmentRemoteId, limit: 25, before: nil) else { break }
            candidates = page.posts
                .compactMap { Self.mapRemotePost($0) }
                .filter { !moderationStore.isHidden($0.posterAddress) && $0.remoteId != nil }
                .sorted { $0.timestamp < $1.timestamp }
        }
        threadChains[rootId] = chain
        guard let remoteId = root.remoteId else { return }
        if !chain.isEmpty {
            // Walking the chain answered the probe's question for this post, so it is claimed
            // and recorded as a root the same way a positive probe result is.
            threadProbeClaims.claim(remoteId)
            threadProbeClaims.markRoot(remoteId)
            threadRootIds.insert(remoteId)
        } else if threadRootIds.contains(remoteId) || threadProbeClaims.persistedRoots.contains(remoteId) {
            // Marked as a root, but no reply of the poster's was found: the root would show
            // "View thread" for good (audit 2026-11-25 L6). The loaded comments may be only part
            // of the replies, or failed to load, so the indexer's first page is asked once more,
            // as the probe asked it; only an answer with no reply by the poster unmarks it.
            guard let page = try? await KaPostsAPIClient.shared.fetchReplies(postId: remoteId, limit: 25, before: nil),
                  !page.posts.contains(where: { reply in
                      KaPostsAPIClient.kaspaAddress(fromPubkey: reply.userPublicKey) == root.posterAddress
                  }) else { return }
            threadRootIds.remove(remoteId)
            threadProbeClaims.unmarkRoot(remoteId, answerLifetime: ThreadProbeClaims.noThreadAnswerLifetime(
                postAge: Date().timeIntervalSince(root.timestamp)
            ))
        }
    }

    /// The root's comments with thread segments removed - a thread's segment 2 IS a direct
    /// reply, but it belongs to the Thread section, not the Comments list.
    ///
    /// In X's order (owner, 2026-11-25: "match X"): the poster's own replies first, then yours,
    /// then people you follow, then everyone else; within each, the most liked first, then the
    /// oldest. Ranked when the replies first show and then kept while the post is open
    /// (`CommentOrderMemo`), so rows don't move as pages and likes land.
    private func commentsExcludingThread(of post: DraftPost) -> [DraftPost] {
        let chainRemoteIds = Set((threadChains[post.id] ?? []).compactMap(\.remoteId))
        let me = WalletManager.shared.currentWallet?.publicAddress ?? ""
        let replies = visibleComments(of: post).filter { comment in
            guard let remoteId = comment.remoteId else { return true }
            return !chainRemoteIds.contains(remoteId)
        }
        // who you follow, looked up here on the main actor rather than inside the ranking
        let followed = Set(replies.map(\.posterAddress).filter { followStore.isFollowing($0) })
        return commentOrderMemo.ordered(
            replies,
            for: post.id,
            rank: { arrived in
                // the tier worked out once per reply, not in every comparison
                func tier(_ reply: DraftPost) -> Int {
                    if reply.posterAddress == post.posterAddress { return 0 }
                    if !me.isEmpty, reply.posterAddress == me { return 1 }
                    if followed.contains(reply.posterAddress) { return 2 }
                    return 3
                }
                return arrived
                    .map { reply -> (reply: DraftPost, tier: Int) in (reply, tier(reply)) }
                    .sorted { a, b in
                        if a.tier != b.tier { return a.tier < b.tier }
                        if a.reply.likes != b.reply.likes { return a.reply.likes > b.reply.likes }
                        return a.reply.timestamp < b.reply.timestamp
                    }
                    .map { $0.reply }
            },
            // Your reply sent while the post is open (not sent yet, or within ten minutes)
            // goes up where you'd look for it; a later page's older ones stay below.
            goesUp: { reply in
                !me.isEmpty && reply.posterAddress == me
                    && (reply.remoteId == nil || Date().timeIntervalSince(reply.timestamp) < 600)
            },
            isTopTier: { reply in
                reply.posterAddress == post.posterAddress || (!me.isEmpty && reply.posterAddress == me)
            }
        )
    }

    /// How a post that didn't go through is shown: failed with Retry, or not confirmed with none.
    static func failureStatus(for error: Error) -> DraftPost.Delivery {
        error is SendOutcomeUnknownError ? .unconfirmed : .failed
    }

    /// Retries an action tx a few times with settle delays - rapid sequential sends routinely
    /// hit "UTXO already spent / none spendable" until the node indexes the previous change.
    /// Never after an unknown outcome: the first one may have landed. Never once the account
    /// that made the action (`owner`) isn't the open one: the retry would be signed by another.
    /// A post that failed: its status, and unless it may have gone, its speed taken out of the queue and kept with it
    /// for its Retry (audit 2026-12-08-6 M3).
    private func failPost(_ id: UUID, text: String, error: Error) {
        let status = Self.failureStatus(for: error)
        let scale = status == .unconfirmed ? nil : KaPostFeeChoice.failed(for: text)
        mutatePost(id: id) {
            $0.deliveryStatus = status
            if let scale { $0.feeScale = scale }
        }
    }

    private func submitWithUtxoRetry(owner: String, _ op: () async throws -> String) async throws -> String {
        var attempt = 0
        while true {
            try KaPostsAPIClient.checkOwner(owner)
            do {
                return try await op()
            } catch let unknown as SendOutcomeUnknownError {
                throw unknown
            } catch KaPostsAPIClient.KaPostsAPIError.tooLong {
                // The same text never fits on a later try.
                throw KaPostsAPIClient.KaPostsAPIError.tooLong
            } catch KaPostsAPIClient.KaPostsAPIError.accountChanged {
                throw KaPostsAPIClient.KaPostsAPIError.accountChanged
            } catch {
                attempt += 1
                guard attempt <= 4 else { throw error }
                AppLog.log("[KaPosts] Thread segment retry %d: %@", attempt, error.localizedDescription)
                try await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    private func schedulePost(text: String) {
        let myAddress = WalletManager.shared.currentWallet?.publicAddress ?? ""
        var newPost = DraftPost(text: text, timestamp: Date(), posterAddress: myAddress)
        newPost.posterPubkey = try? KaPostsAPIClient.shared.requesterPubkey()
        newPost.deliveryStatus = .pending
        let localId = newPost.id
        posts.insert(newPost, at: 0)
        heldPosts.hold(localId, text: text)
        let key = "post:\(localId)"
        showUndoToast(key: key, postId: localId, label: "Posting", draftText: text)
        scheduler.schedule(key: key) {
            clearUndoToast(key: key)
            // On-chain publish (Phase B): submit the K post tx; stamp the optimistic local
            // post with the returned txid so it dedupes against the feed once indexed.
            Task {
                do {
                    let txId = try await KaPostsAPIClient.shared.submitPost(
                        text: text, mentionedPubkeys: await Self.mentionedPubkeys(in: text), expectedOwner: myAddress
                    )
                    heldPosts.release(localId)
                    mutatePost(id: localId) {
                        $0.remoteId = txId
                        $0.deliveryStatus = .sent
                    }
                } catch {
                    failPost(localId, text: text, error: error)
                    AppLog.log("[KaPosts] Post submit failed: %@", error.localizedDescription)
                }
            }
        }
    }

    /// A post still sending, failed or not confirmed has nothing on chain to reply to: a comment kept on this phone only,
    /// shown as sent, would never reach anyone. Says so, before the composer opens: asked only at Post, the words were lost.
    private func canReply(to post: DraftPost) -> Bool {
        if post.remoteId != nil { return true }
        // over the window: a line on the feed was under the post it was asked on (audit 2027-01-01)
        KaPostPanel.shared.ask("Can't Reply Yet",
                               note: AppLocalization.string("This post isn't on the network yet, so it can't be replied to. Try again once it has posted."),
                               choices: [.init(title: "OK", icon: "checkmark")])
        return false
    }

    /// Same 5s undo window for quotes: the optimistic quote card is in the feed but the quote
    /// tx (and the target's repost bump) wait for the countdown.
    /// Posts a reply to `post`, behind the same 5s undo window as every other action.
    ///
    /// ONE implementation for both entry points - the thread's Reply button and the reply
    /// composer - because this owns the optimistic comment, the undo toast and the on-chain
    /// send, and two copies of that would drift apart the first time one of them changed.
    ///
    /// False when it wasn't taken, so the reply bar keeps the words.
    @discardableResult
    private func scheduleReply(to post: DraftPost, text: String, fromComposer: Bool = false) -> Bool {
        // the reply bar picks no speed: an earlier pick for the same words isn't this reply's (audit 2026-12-08-2 L5); the
        // full reply composer noted its own, kept (audit 2026-12-08-3 L4)
        if !fromComposer { KaPostFeeChoice.clear(for: text) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { KaPostFeeChoice.undone(for: text); return false }
        guard canReply(to: post), let parentRemoteId = post.remoteId else {
            // nothing goes: its speed isn't the next post's of these words (audit 2026-12-08-4 L17)
            KaPostFeeChoice.undone(for: text)
            return false
        }
        let myAddress = WalletManager.shared.currentWallet?.publicAddress ?? ""
        var reply = DraftPost(text: trimmed, timestamp: Date(), posterAddress: myAddress)
        reply.posterPubkey = try? KaPostsAPIClient.shared.requesterPubkey()
        reply.deliveryStatus = .pending
        reply.parentRemoteId = parentRemoteId
        reply.parentPosterPubkey = post.posterPubkey
        let localReplyId = reply.id
        sessionReplyIds.insert(localReplyId)
        heldPosts.hold(localReplyId, text: trimmed, replyRemoteId: parentRemoteId)
        // Newest first, like the indexer orders replies - so the comment appears right under
        // the post, not at the far end of a long thread.
        mutatePost(id: post.id) { target in
            target.comments.insert(reply, at: 0)
        }
        // Answering a reply inside an open thread (someone's reply to your post): open its
        // replies, so yours shows right under it instead of behind "View 1 reply". The reload
        // that comes with it keeps this session's reply (see loadThreadReplies).
        let openThreadId = visibleThreadStack.last
        if let openThreadId, openThreadId != post.id, !expandedCommentIds.contains(post.id) {
            expandReplies(for: post)
        }
        let parentAuthor = post.posterPubkey
        let key = "comment:\(localReplyId)"
        showUndoToast(key: key, postId: localReplyId, label: "Posting comment", draftText: trimmed, replyParent: post)
        scheduler.schedule(key: key) {
            clearUndoToast(key: key)
            Task {
                do {
                    // @mentions work in replies exactly as in posts: resolved client-side.
                    let txId = try await KaPostsAPIClient.shared.submitReply(
                        text: trimmed, postId: parentRemoteId, parentAuthorPubkey: parentAuthor,
                        mentionedPubkeys: await Self.mentionedPubkeys(in: trimmed), expectedOwner: myAddress
                    )
                    heldPosts.release(localReplyId)
                    mutatePost(id: localReplyId) {
                        $0.remoteId = txId
                        $0.deliveryStatus = .sent
                    }
                    if !myAddress.isEmpty, post.posterAddress == myAddress {
                        extendSelfThreadChain(parentId: post.id, replyId: localReplyId)
                    }
                } catch {
                    failPost(localReplyId, text: trimmed, error: error)
                    AppLog.log("[KaPosts] Reply submit failed: %@", error.localizedDescription)
                }
            }
        }
        return true
    }

    /// Your reply to your own post, once sent, joins the post's thread as an indexed self-reply
    /// does (release audit T4): the chain was walked only when the post opened, so the reply
    /// showed as a comment with no thread line until the post was opened again. It continues
    /// the chain when it answers the root with no chain yet, or the chain's last post.
    private func extendSelfThreadChain(parentId: UUID, replyId: UUID) {
        guard let reply = findPost(id: replyId), reply.remoteId != nil else { return }
        let rootId: UUID? = threadChains.first(where: { $0.value.last?.id == parentId })?.key
            ?? ((threadChains[parentId] ?? []).isEmpty ? parentId : nil)
        guard let rootId, let root = findPost(id: rootId), let rootRemoteId = root.remoteId,
              root.posterAddress == reply.posterAddress else { return }
        var chain = threadChains[rootId] ?? []
        guard !chain.contains(where: { $0.id == reply.id }) else { return }
        chain.append(reply)
        threadChains[rootId] = chain
        // a root now, as when walking the chain finds one
        threadProbeClaims.claim(rootRemoteId)
        threadProbeClaims.markRoot(rootRemoteId)
        threadRootIds.insert(rootRemoteId)
    }

    /// What an edit replaced, kept for the five seconds Undo can put it back.
    @State private var pendingEditOriginals: [UUID: (text: String, editedAt: Date?)] = [:]

    /// Deletes one of our posts (or comments) - allowed at any age. The card dims behind the
    /// 5s undo countdown; after it the delete goes on chain and the post leaves every list.
    private func deletePost(_ post: DraftPost) {
        guard let remoteId = post.remoteId, post.deliveryStatus == .sent, !post.pendingDeletion,
              post.posterAddress == WalletManager.shared.currentWallet?.publicAddress else { return }
        // A second Delete while this post's delete is going out would send a second one.
        let holds = KaPostsActionHolds.shared
        guard !holds.isDeleting(remoteId) else { return }
        mutatePost(id: post.id) { $0.pendingDeletion = true }
        let key = "delete:\(post.id)"
        showUndoToast(key: key, postId: post.id, label: "Deleting post")
        scheduler.schedule(key: key) {
            clearUndoToast(key: key)
            guard !holds.isDeleting(remoteId) else { return }
            holds.beginDelete(remoteId)
            Task {
                defer { holds.endDelete(remoteId) }
                do {
                    _ = try await KaPostsAPIClient.shared.submitDelete(postId: remoteId, expectedOwner: post.posterAddress)
                    withAnimation(.easeInOut(duration: 0.25)) {
                        // its post counts one reply less, when the count had this one in it (audit 2026-12-28)
                        if let parentId = post.parentRemoteId {
                            mutatePosts(remoteId: parentId) {
                                if $0.remoteReplyCount >= max($0.comments.count, 1) { $0.remoteReplyCount -= 1 }
                            }
                        }
                        removePostEverywhere(id: post.id, remoteId: remoteId)
                    }
                    // Deleted the post the open thread is about: nothing left to read there.
                    if visibleThreadStack.last == post.id {
                        closeThread()
                    } else if isOpenThread(post.id) {
                        // under someone's profile: it closes when that does, never that instead (audit 2026-12-31)
                        deletedUnderneath.insert(post.id)
                    }
                } catch is SendOutcomeUnknownError {
                    // It may have landed: the card stays dimmed, with no second Delete on offer.
                    mutatePost(id: post.id) { $0.deliveryStatus = .unconfirmed }
                    actionError = SendOutcomeUnknownError.message
                    AppLog.log("[KaPosts] Delete outcome unknown")
                } catch {
                    mutatePost(id: post.id) { $0.pendingDeletion = false }
                    actionError = String(format: AppLocalization.string("Couldn't delete the post: %@"),
                                         locale: AppLocalization.locale, UserFacingError.message(for: error))
                    AppLog.log("[KaPosts] Delete submit failed: %@", error.localizedDescription)
                }
            }
        }
    }

    /// Drops every node with this id from every list and every comment tree (a post can be a
    /// feed card and a comment node at once - see `mutatePost`). With `remoteId`, every copy of
    /// that transaction too: a local card was hiding its feed twin, which has an id of its own.
    private func removePostEverywhere(id: UUID, remoteId: String? = nil) {
        let twinId = remoteId.map { Self.stableId(forTxId: $0) }
        func strip(_ list: inout [DraftPost]) {
            list.removeAll { $0.id == id || $0.id == twinId || (remoteId != nil && $0.remoteId == remoteId) }
            for index in list.indices { strip(&list[index].comments) }
        }
        strip(&posts)
        strip(&remotePosts)
        for (source, stashed) in stashedFeeds {
            var updated = stashed.posts
            strip(&updated)
            if updated != stashed.posts { stashedFeeds[source]?.posts = updated }
        }
        strip(&posterProfilePosts)
        strip(&posterProfileReplies)
        for level in profilesBelow.indices {
            strip(&profilesBelow[level].posts)
            strip(&profilesBelow[level].replies)
        }
        strip(&myProfileRemotePosts)
        strip(&myProfileRemoteReplies)
        strip(&chainResolvedPosts)
        for (rootId, chain) in threadChains {
            var updated = chain
            strip(&updated)
            if updated != chain { threadChains[rootId] = updated }
        }
        strip(&pendingNewPosts)
    }

    /// Replaces the text of one of our posts (or comments): shown at once, behind the same 5s
    /// undo countdown as every other action, then put on chain. Undo restores the old text; a
    /// failed transaction does the same.
    private func editPost(_ post: DraftPost, newText: String) {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        // the two hours ended while it was being written: said, and its words kept (audit 2026-12-31)
        if !trimmed.isEmpty, trimmed != post.text, post.editTimeRemaining == nil {
            _ = KaPostsDraftStore.shared.saveRescued(text: trimmed, forWallet: post.posterAddress)
            actionError = AppLocalization.string("A post can be edited for two hours, and they're over for this one. Your text is in Drafts.")
            return
        }
        guard !trimmed.isEmpty, trimmed != post.text, post.isStillEditable, let remoteId = post.remoteId,
              post.posterAddress == WalletManager.shared.currentWallet?.publicAddress else { return }
        let key = "edit:\(post.id)"
        // A second edit while the first is still held replaces it unsent (same key). Undo or a
        // failure must then go back to the text before the first edit, the one on chain, not to
        // the first edit's text, which never left the phone.
        if scheduler.deadlines[key] == nil || pendingEditOriginals[post.id] == nil {
            pendingEditOriginals[post.id] = (post.text, post.editedAt)
        }
        mutatePost(id: post.id) {
            $0.text = trimmed
            $0.editedAt = Date()
            $0.deliveryStatus = .pending
        }
        showUndoToast(key: key, postId: post.id, label: "Saving edit")
        scheduler.schedule(key: key) {
            clearUndoToast(key: key)
            let original = pendingEditOriginals.removeValue(forKey: post.id)
            Task {
                do {
                    _ = try await KaPostsAPIClient.shared.submitEdit(
                        text: trimmed, postId: remoteId, mentionedPubkeys: await Self.mentionedPubkeys(in: trimmed),
                        expectedOwner: post.posterAddress
                    )
                    mutatePost(id: post.id) {
                        $0.deliveryStatus = .sent
                        $0.sentAt = Date()
                    }
                } catch is SendOutcomeUnknownError {
                    // It may have landed, so the new text stays up, marked as unconfirmed.
                    mutatePost(id: post.id) { $0.deliveryStatus = .unconfirmed }
                    actionError = SendOutcomeUnknownError.message
                    AppLog.log("[KaPosts] Edit outcome unknown")
                } catch {
                    mutatePost(id: post.id) {
                        $0.text = original?.text ?? post.text
                        $0.editedAt = original?.editedAt ?? post.editedAt
                        $0.deliveryStatus = .sent
                    }
                    // the words typed aren't lost with it (audit 2026-12-31-2 L)
                    let isKept = KaPostsDraftStore.shared.saveRescued(text: trimmed, forWallet: post.posterAddress)
                    actionError = String(format: AppLocalization.string("Couldn't save the edit: %@"),
                                         locale: AppLocalization.locale, UserFacingError.message(for: error))
                        + (isKept ? "\n" + AppLocalization.string("Your text is in Drafts.") : "")
                    AppLog.log("[KaPosts] Edit submit failed: %@", error.localizedDescription)
                }
            }
        }
    }

    private func scheduleQuote(target: DraftPost, text: String) {
        let myAddress = WalletManager.shared.currentWallet?.publicAddress ?? ""
        var quotePost = DraftPost(text: text, timestamp: Date(), posterAddress: myAddress)
        quotePost.posterPubkey = try? KaPostsAPIClient.shared.requesterPubkey()
        quotePost.deliveryStatus = .pending
        quotePost.quoted = DraftPost.QuotedRef(
            remoteId: target.remoteId,
            text: target.text,
            posterAddress: target.posterAddress,
            timestamp: target.timestamp,
            posterPubkey: target.posterPubkey
        )
        let localId = quotePost.id
        posts.insert(quotePost, at: 0)
        heldPosts.hold(localId, text: text, quotedRemoteId: target.remoteId)
        let key = "post:\(localId)"
        showUndoToast(key: key, postId: localId, label: "Posting quote", draftText: text, quoteTarget: target)
        scheduler.schedule(key: key) {
            clearUndoToast(key: key)
            performRepost(target: target, text: text, localQuoteId: localId)
        }
    }

    private func showUndoToast(
        key: String,
        postId: UUID,
        label: String,
        draftText: String? = nil,
        quoteTarget: DraftPost? = nil,
        draftSegments: [String]? = nil,
        pollOptions: [String]? = nil,
        replyParent: DraftPost? = nil
    ) {
        // No cool down: the action goes at once, so there is nothing to undo.
        guard KaPostsActionScheduler.cooldownEnabled else { return }
        withAnimation(.easeOut(duration: 0.25)) {
            undoToasts.removeAll { $0.key == key }
            undoToasts.append(UndoPostToast(
                key: key, postId: postId,
                deadline: Date().addingTimeInterval(KaPostsActionScheduler.undoDelay),
                label: label,
                draftText: draftText,
                quoteTarget: quoteTarget,
                draftSegments: draftSegments,
                pollOptions: pollOptions,
                replyParent: replyParent
            ))
            // each text's speed as it was posted (L11)
            let texts = draftSegments ?? draftText.map { [$0] } ?? []
            if let last = undoToasts.indices.last {
                undoToasts[last].feeScales = texts.map { KaPostFeeChoice.latest(for: $0) ?? 1 }
            }
        }
    }

    private func clearUndoToast(key: String) {
        guard undoToasts.contains(where: { $0.key == key }) else { return }
        withAnimation(.easeIn(duration: 0.25)) { undoToasts.removeAll { $0.key == key } }
    }

    private func undoPendingPost(_ toast: UndoPostToast) {
        scheduler.cancel(key: toast.key)
        withAnimation(.easeIn(duration: 0.25)) {
            // Only compose-style actions have an optimistic CARD to remove; a cancelled
            // like/dislike/repost simply never happens (their mutation fires post-countdown),
            // and a cancelled comment removes its optimistic reply from the thread.
            if toast.key.hasPrefix("post:") || toast.key.hasPrefix("poll:") {
                // an undone new poll's optimistic card goes too (it stayed "pending" forever)
                posts.removeAll { $0.id == toast.postId }
            } else if toast.key.hasPrefix("comment:") {
                removeReply(withId: toast.postId)
            } else if toast.key.hasPrefix("delete:") {
                mutatePost(id: toast.postId) { $0.pendingDeletion = false }
            } else if toast.key.hasPrefix("edit:"),
                      let original = pendingEditOriginals.removeValue(forKey: toast.postId) {
                // An undone edit puts the previous text back exactly as it was.
                mutatePost(id: toast.postId) {
                    $0.text = original.text
                    $0.editedAt = original.editedAt
                    $0.deliveryStatus = .sent
                }
            }
            undoToasts.removeAll { $0.key == toast.key }
        }
        // A composed post taken back: its text is the composer's again.
        if toast.key.hasPrefix("post:") || toast.key.hasPrefix("poll:") || toast.key.hasPrefix("comment:") {
            heldPosts.release(toast.postId)
            // its speed isn't the next post of the same words' (audit 2026-12-08-3 L5)
            let texts = toast.draftSegments ?? toast.draftText.map { [$0] } ?? []
            for (offset, text) in texts.enumerated() {
                KaPostFeeChoice.undone(for: text, scale: toast.feeScales.indices.contains(offset) ? toast.feeScales[offset] : nil)
            }
        }
        restoreDraft(from: toast)
    }

    private func clearRestoredComposerDraft() {
        restoredComposerText = nil
    }

    private func composerClosed() {
        clearRestoredComposerDraft()
        // closed by a route out of Posts: what waited for the composer is dropped, never opened over the chat or tab
        // just routed to (audit 2026-12-07-4 L18)
        let router = KaPostsDockRouter.shared
        let onScreen = rootMode == .myProfile ? router.selectedTab == .profile
            : router.selectedTab == .kaposts || (router.selectedTab == .hub && HubRouter.shared.openSection == .kaposts)
        // a route out (Received KAS keeps the tab), or this screen off it: what waited goes. Only the feed's own screen
        // drops them: they're the feed's (audit 2026-12-08 L29)
        guard onScreen, !KaPostsDeepLink.routedOut else {
            if rootMode == .feed {
                KaPostsDeepLink.pendingPostTxId = nil
                KaPostsDeepLink.pendingProfileAddress = nil
                KaPostsDeepLink.pendingOpenScheduled = false
                // a compose link too, never opened over what the route showed (audit 2026-12-08-2 L27)
                KaPostsDeepLink.pendingComposeText = nil
            }
            return
        }
        presentPendingComposeLink()
        // a post, profile or Scheduled asked for while it was up (audit 2026-12-07 M14)
        presentPendingAfterComposer()
    }

    /// What a link or a push left waiting while a feed composer was up: a post, a profile or Scheduled.
    private func presentPendingAfterComposer() {
        // a compose link opens first; these wait for its composer in turn
        guard rootMode == .feed, composerFreeForLink, KaPostsDeepLink.pendingComposeText == nil else { return }
        if let txId = KaPostsDeepLink.pendingPostTxId {
            KaPostsDeepLink.pendingPostTxId = nil
            Task {
                try? await Task.sleep(nanoseconds: 350_000_000)
                await openSharedPost(txId: txId)
            }
        } else if KaPostsDeepLink.pendingProfileAddress != nil {
            presentPendingProfile()
        } else if KaPostsDeepLink.pendingOpenScheduled {
            openPendingScheduled(after: 0.35)
        }
    }

    /// The Scheduled screen a reminder asked for, once whatever was closing for it has gone (audit 2026-12-07 L15).
    private func openPendingScheduled(after delay: Double) {
        guard delay > 0 else {
            KaPostsDeepLink.pendingOpenScheduled = false
            openSaved(.scheduled)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard KaPostsDeepLink.pendingOpenScheduled, composerFreeForLink else { return }
            KaPostsDeepLink.pendingOpenScheduled = false
            openSaved(.scheduled)
        }
    }

    /// A pre-written post from another app (`kaposts://compose`) opens the new-post composer,
    /// after the tab switch has landed: a cover presented from a tab still coming on screen is
    /// dropped. A composer already open keeps what is being written, and the link's post opens
    /// when it closes. A confirmed 0 KAS gets the funding card, as the compose button does.
    ///
    /// The link stays pending until its composer is actually presented: the checks run again
    /// after the delay, since a composer opened meanwhile would otherwise swallow it, and a
    /// second call in that time finds it taken.
    private func presentPendingComposeLink() {
        guard composerFreeForLink, KaPostsDeepLink.pendingComposeText != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard composerFreeForLink, let text = KaPostsDeepLink.pendingComposeText else { return }
            KaPostsDeepLink.pendingComposeText = nil
            if walletManager.hasConfirmedZeroChattingBalance {
                showComposeFundingSheet = true
            } else {
                newPostComposer = NewPostComposerItem(text: text)
            }
        }
    }

    /// Someone's profile asked for from outside Posts (`KaPostsDeepLink.openProfile`), after the
    /// tab switch has landed: a cover presented from a tab still coming on screen is dropped.
    private func presentPendingProfile() {
        guard let address = KaPostsDeepLink.pendingProfileAddress else { return }
        KaPostsDeepLink.pendingProfileAddress = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            openPosterProfile(address: address, pubkey: nil)
        }
    }

    /// No composer of this view's is up: a link's post can open (or waits for `composerClosed`).
    private var composerFreeForLink: Bool {
        newPostComposer == nil && quoteComposerTarget == nil && replyComposerTarget == nil
    }

    /// Puts an undone draft back where it was written, so the five seconds are a chance to fix
    /// something rather than a chance to lose it.
    ///
    /// Every kind reopens its composer - deferred a beat, because the toast's own dismissal
    /// animation is running and presenting a sheet into that lands on nothing.
    private func restoreDraft(from toast: UndoPostToast) {
        guard let text = toast.draftText, !text.isEmpty else { return }
        if toast.key.hasPrefix("comment:") {
            // An undone reply reopens the reply composer with its parent attached, on whichever
            // screen it was written from. The parent comes from the toast: the reply has already
            // left its tree by now.
            guard let parent = toast.replyParent else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                restoredComposerText = text
                switch composerLevelOnScreen {
                case .feed: replyComposerTarget = parent
                case .profile: profileReplyComposerTarget = parent
                case .thread: threadReplyComposerTarget = parent
                case .menu: menuReplyComposerTarget = parent
                }
            }
            return
        }
        if toast.key.hasPrefix("poll:") {
            // an undone poll reopens the composer as the poll: question and options
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                newPostComposer = NewPostComposerItem(text: text, pollOptions: toast.pollOptions ?? [])
            }
            return
        }
        guard toast.key.hasPrefix("post:") else { return }
        // Split a thread back the way the composer holds it: every segment but the last is a
        // stacked segment, the last is what was in the editor when Post All was pressed.
        let segments = toast.draftSegments ?? []
        let stacked = segments.count > 1 ? Array(segments.dropLast()) : []
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            if let target = toast.quoteTarget {
                restoredComposerText = text
                switch composerLevelOnScreen {
                case .feed: quoteComposerTarget = target
                case .profile: profileQuoteComposerTarget = target
                case .thread: threadQuoteComposerTarget = target
                case .menu: menuQuoteComposerTarget = target
                }
            } else {
                newPostComposer = NewPostComposerItem(text: text, segments: stacked)
            }
        }
    }

    /// The screen on top, which is the only one that can present a composer: where an action was
    /// taken, unless the person has since moved on in its five seconds.
    private var composerLevelOnScreen: QuoteComposerLevel {
        if profileDetailTarget != nil { return .thread }
        // a profile opened from a post is over it (audit 2026-12-31)
        if detailTarget != nil { return profileTarget == nil ? .thread : .profile }
        if menuSheet != nil { return .menu }
        if profileTarget != nil || rootMode == .myProfile { return .profile }
        return .feed
    }

    /// Removes an optimistic comment from every tree holding a copy of its parent: a reply is
    /// inserted into each twin (`mutatePost`), thread chains included.
    private func removeReply(withId id: UUID) {
        removePostEverywhere(id: id)
    }

    /// Shows the on-chain confirmation toast for ~4s with a tappable explorer link, or what
    /// didn't go through for ~6s (a reason takes longer to read). `message` is shown as given,
    /// so callers pass it already localized.
    private func showActionToast(_ message: String, txId: String, isFailure: Bool = false) {
        let toast = ActionToast(message: message, txId: txId, isFailure: isFailure)
        withAnimation(.easeOut(duration: 0.25)) { actionToast = toast }
        DispatchQueue.main.asyncAfter(deadline: .now() + (isFailure ? 6 : 4)) {
            if actionToast?.id == toast.id {
                withAnimation(.easeIn(duration: 0.25)) { actionToast = nil }
            }
        }
    }

    /// Both directions are held for 5s behind the in-icon countdown (tap it to cancel):
    /// liking submits an upvote, un-liking submits the fork's `unvote` counter-action.
    private func toggleLike(_ post: DraftPost) {
        // A vote on this post is still going out: a second one now could land before it.
        guard !KaPostsActionHolds.shared.isVoting(post.remoteId) else { return }
        if post.likedByMe, post.remoteId == nil {
            performLike(post)   // local-only unlike, instant
            return
        }
        // Every interaction gets an always-visible undo TOAST (the in-icon countdown
        // alone could scroll out of view).
        let key = "like:\(post.id)"
        showUndoToast(key: key, postId: post.id, label: post.likedByMe ? "Removing like" : "Liking")
        scheduler.schedule(key: key) {
            clearUndoToast(key: key)
            performLike(post)
        }
    }

    private func performLike(_ post: DraftPost) {
        let holds = KaPostsActionHolds.shared
        // The account the vote is made as: never signed by one signed in meanwhile.
        let owner = WalletManager.shared.currentWallet?.publicAddress ?? ""
        // Held through a cool-down, and another vote went out meanwhile: this one would race it.
        if post.remoteId != nil, post.posterPubkey != nil, holds.isVoting(post.remoteId) { return }
        if !post.likedByMe, let remoteId = post.remoteId, let author = post.posterPubkey {
            holds.beginVote(remoteId)
            Task {
                defer { holds.endVote(remoteId) }
                do {
                    let txId = try await KaPostsAPIClient.shared.submitVote(postId: remoteId, upvote: true, authorPubkey: author, expectedOwner: owner)
                    showActionToast(AppLocalization.string("Like posted to the network"), txId: txId)
                } catch { voteFailed(post, error, message: AppLocalization.string("Couldn't post your like")) }
            }
        } else if post.likedByMe, let remoteId = post.remoteId, let author = post.posterPubkey {
            holds.beginVote(remoteId)
            Task {
                defer { holds.endVote(remoteId) }
                do {
                    let txId = try await KaPostsAPIClient.shared.submitUnvote(postId: remoteId, authorPubkey: author, expectedOwner: owner)
                    showActionToast(AppLocalization.string("Like removed on the network"), txId: txId)
                } catch { voteFailed(post, error, message: AppLocalization.string("Couldn't remove your like")) }
            }
        }
        mutatePost(id: post.id) { target in
            if target.likedByMe {
                target.likedByMe = false
                target.likes -= 1
            } else {
                target.likedByMe = true
                target.likes += 1
                if target.dislikedByMe {
                    target.dislikedByMe = false
                    target.dislikes -= 1
                }
            }
        }
    }

    /// A vote that didn't go through: `before` (the post as it was when tapped) comes back, and
    /// the person is told. Not after an unknown outcome, which may have landed.
    private func voteFailed(_ before: DraftPost, _ error: Error, message: String) {
        AppLog.log("[KaPosts] Vote submit failed: %@", error.localizedDescription)
        guard !(error is SendOutcomeUnknownError) else { return }
        mutatePost(id: before.id) { target in
            if target.likedByMe != before.likedByMe {
                target.likes += before.likedByMe ? 1 : -1
                target.likedByMe = before.likedByMe
            }
            if target.dislikedByMe != before.dislikedByMe {
                target.dislikes += before.dislikedByMe ? 1 : -1
                target.dislikedByMe = before.dislikedByMe
            }
        }
        showActionToast(Self.failureText(message, error), txId: "", isFailure: true)
    }

    /// "<what failed>: <why>", for a failure toast. `action` is already localized; the colon and
    /// its spacing come from the translation (`%@: %@`).
    private static func failureText(_ action: String, _ error: Error) -> String {
        String(format: AppLocalization.string("%@: %@"), action, UserFacingError.message(for: error))
    }

    /// Same 5s countdown-then-submit as toggleLike, un-dislike included.
    private func toggleDislike(_ post: DraftPost) {
        guard !KaPostsActionHolds.shared.isVoting(post.remoteId) else { return }
        if post.dislikedByMe, post.remoteId == nil {
            performDislike(post)
            return
        }
        let key = "dislike:\(post.id)"
        showUndoToast(key: key, postId: post.id, label: post.dislikedByMe ? "Removing dislike" : "Disliking")
        scheduler.schedule(key: key) {
            clearUndoToast(key: key)
            performDislike(post)
        }
    }

    private func performDislike(_ post: DraftPost) {
        let holds = KaPostsActionHolds.shared
        // The account the vote is made as: never signed by one signed in meanwhile.
        let owner = WalletManager.shared.currentWallet?.publicAddress ?? ""
        if post.remoteId != nil, post.posterPubkey != nil, holds.isVoting(post.remoteId) { return }
        if !post.dislikedByMe, let remoteId = post.remoteId, let author = post.posterPubkey {
            holds.beginVote(remoteId)
            Task {
                defer { holds.endVote(remoteId) }
                do {
                    let txId = try await KaPostsAPIClient.shared.submitVote(postId: remoteId, upvote: false, authorPubkey: author, expectedOwner: owner)
                    showActionToast(AppLocalization.string("Dislike posted to the network"), txId: txId)
                } catch { voteFailed(post, error, message: AppLocalization.string("Couldn't post your dislike")) }
            }
        } else if post.dislikedByMe, let remoteId = post.remoteId, let author = post.posterPubkey {
            holds.beginVote(remoteId)
            Task {
                defer { holds.endVote(remoteId) }
                do {
                    let txId = try await KaPostsAPIClient.shared.submitUnvote(postId: remoteId, authorPubkey: author, expectedOwner: owner)
                    showActionToast(AppLocalization.string("Dislike removed on the network"), txId: txId)
                } catch { voteFailed(post, error, message: AppLocalization.string("Couldn't remove your dislike")) }
            }
        }
        mutatePost(id: post.id) { target in
            if target.dislikedByMe {
                target.dislikedByMe = false
                target.dislikes -= 1
            } else {
                target.dislikedByMe = true
                target.dislikes += 1
                if target.likedByMe {
                    target.likedByMe = false
                    target.likes -= 1
                }
            }
        }
    }

    /// Repost tap: on-chain posts offer the Repost/Quote chooser; local unpublished posts keep
    /// the demo-era local toggle.
    private func handleRepostTap(_ post: DraftPost) {
        if post.remoteId != nil, post.posterPubkey != nil {
            askRepost(post)
        } else {
            toggleRepost(post)
        }
    }

    /// Repost as it is (or take it back), or quote it: the app's panel in the middle of the screen
    /// (owner, 2026-12-05; a half sheet before).
    private func askRepost(_ target: DraftPost) {
        let reposted = target.repostedByMe
        KaPostPanel.shared.ask(reposted ? "Reposted" : "Repost", note: "", choices: [
            .init(title: reposted ? "Undo Repost" : "Repost",
                  hint: reposted ? "Removes it from your profile." : "Shares it to your followers as-is.",
                  icon: reposted ? "arrow.uturn.backward" : "arrow.2.squarepath",
                  isDestructive: reposted, showsHint: true) {
                // Held for 5s with an always-visible undo TOAST (plus the icon countdown).
                let key = "repost:\(target.id)"
                if reposted {
                    showUndoToast(key: key, postId: target.id, label: "Removing repost")
                    scheduler.schedule(key: key) {
                        clearUndoToast(key: key)
                        // The fork's `unquote` counter-action nets the repost out on the
                        // indexer (the chain keeps both transactions).
                        performUnrepost(target)
                    }
                } else {
                    showUndoToast(key: key, postId: target.id, label: "Reposting")
                    scheduler.schedule(key: key) {
                        clearUndoToast(key: key)
                        performRepost(target: target, text: nil, localQuoteId: nil)
                    }
                }
            },
            .init(title: "Quote", hint: "Adds your own words above it.", icon: "quote.bubble", showsHint: true) {
                quoteComposerTarget = target
            },
            .init(title: "Cancel", icon: "xmark"),
        ])
    }

    /// X-style anchored repost menu actions (the cell shows the popover; this runs the choice).
    /// Same 5s undo toast + scheduler behavior as the old confirmation dialog.
    /// `level` says which hierarchy must own the quote composer sheet - see QuoteComposerLevel.
    private func handleRepostAction(_ post: DraftPost, _ action: KaPostRepostAction, level: QuoteComposerLevel = .feed) {
        // A repost or removal still going out on this post: more taps are ignored, so rapid
        // taps can't send (and pay for) several.
        if action != .quote, KaPostsActionHolds.shared.isReposting(post.remoteId) { return }
        switch action {
        case .repost:
            let key = "repost:\(post.id)"
            showUndoToast(key: key, postId: post.id, label: "Reposting")
            scheduler.schedule(key: key) {
                clearUndoToast(key: key)
                performRepost(target: post, text: nil, localQuoteId: nil)
            }
        case .removeRepost:
            let key = "repost:\(post.id)"
            showUndoToast(key: key, postId: post.id, label: "Removing repost")
            scheduler.schedule(key: key) {
                clearUndoToast(key: key)
                performUnrepost(post)
            }
        case .quote:
            switch level {
            case .feed: quoteComposerTarget = post
            case .profile: profileQuoteComposerTarget = post
            case .thread: threadQuoteComposerTarget = post
            case .menu: menuQuoteComposerTarget = post
            }
        }
    }

    /// A saved draft, reopened as whatever it was written as.
    ///
    /// A reply or quote draft stores only the ID of the post it was about (a draft must never
    /// carry a stale copy of someone else's post), so that post is resolved here - from memory
    /// first, then the indexer, then the chain - and handed to the composer. Until this, the
    /// stored id was never read at all: a quote draft reopened as a plain post and quietly lost
    /// what it was quoting.
    @ViewBuilder
    private func draftComposer(for draft: KaPostSavedDraft) -> some View {
        let sourceId = draft.replyRemoteId ?? draft.quotedRemoteId
        let isReplyDraft = draft.replyRemoteId != nil
        let hasSource = sourceId?.isEmpty == false
        // Only the post this draft names: the previous draft's can linger for a moment.
        let source = hasSource && draftSourcePost?.remoteId == sourceId ? draftSourcePost : nil
        // A reply or quote is never posted as a plain post: Post stays off until its source loads.
        let sourceNotice: String? = !hasSource || source != nil ? nil
            : (draftSourceFailedId == sourceId
               ? AppLocalization.string("The post this draft is about couldn't be found right now, so it can't be posted yet. It stays in your drafts.")
               : AppLocalization.string("Loading the post this draft is about..."))
        let postThread: (([String]) -> Void)? = hasSource ? nil : { segments in
            draftStore.delete(draft.id)
            scheduleThread(segments)
        }
        KaPostComposerView(
            quotedPost: isReplyDraft ? nil : source,
            quotedDisplayName: source.map { posterDisplayName($0.posterAddress) } ?? "",
            quotedAvatarURL: nil,
            replyTarget: isReplyDraft ? source : nil,
            onPost: { text in
                if let source, isReplyDraft {
                    draftStore.delete(draft.id)
                    scheduleReply(to: source, text: text, fromComposer: true)
                } else if let source, draft.quotedRemoteId != nil {
                    draftStore.delete(draft.id)
                    scheduleQuote(target: source, text: text)
                } else if !hasSource {
                    draftStore.delete(draft.id)
                    schedulePost(text: text)
                }
            },
            onPostThread: postThread,
            // a poll's draft comes back as a poll (audit 2026-12-28)
            onPostPoll: draft.pollOptions == nil || hasSource ? nil : { question, options, closesAt in
                draftStore.delete(draft.id)
                schedulePoll(question: question, options: options, closesAt: closesAt)
            },
            onSchedulePost: draft.pollOptions == nil || hasSource ? nil : { text, date in
                // the draft goes once it's scheduled: offline, its words would be nowhere
                scheduleDelayedPost(text: text, at: date, draftId: draft.id)
            },
            editingDraftId: draft.id,
            initialText: draft.text,
            initialThreadSegments: draft.threadSegments,
            initialPollOptions: hasSource ? [] : draft.pollOptions ?? [],
            initialPollHours: draft.pollHours,
            sourceNotice: sourceNotice,
            keptQuotedRemoteId: draft.quotedRemoteId,
            keptReplyRemoteId: draft.replyRemoteId
        )
        .task(id: sourceId) {
            draftSourcePost = nil
            draftSourceFailedId = nil
            guard let sourceId, !sourceId.isEmpty else { return }
            // Stepwise, not a `??` chain: the right-hand side of `??` is an autoclosure and
            // cannot contain `await`.
            var resolved = findPost(byRemoteId: sourceId)
            if resolved == nil { resolved = await lookUpPost(txId: sourceId).post }
            draftSourcePost = resolved
            if resolved == nil { draftSourceFailedId = sourceId }
        }
    }

    /// The one reply composer, hung off whichever hierarchy is on screen - same rule as quotes.
    /// Replying is a composer now rather than a bar at the bottom of the thread: you get the
    /// whole screen to write in, with the post you are answering rendered underneath.
    private func replyComposerSheet(for target: DraftPost) -> some View {
        KaPostComposerView(
            quotedDisplayName: posterDisplayName(target.posterAddress),
            quotedAvatarURL: nil,
            replyTarget: target,
            onPost: { text in scheduleReply(to: target, text: text, fromComposer: true) },
            initialText: restoredComposerText ?? ""
        )
    }

    /// The one quote composer, built once and hung off whichever hierarchy is on screen.
    private func quoteComposerSheet(for target: DraftPost) -> some View {
        KaPostComposerView(
            quotedPost: target,
            quotedDisplayName: posterDisplayName(target.posterAddress),
            quotedAvatarURL: nil,
            onPost: { text in scheduleQuote(target: target, text: text) },
            initialText: restoredComposerText ?? ""
        )
    }

    /// K's repost mechanism is the quote action: nil text = plain repost (marker-only message),
    /// text = quote with commentary. Runs AFTER the 5s undo window - the optimistic quote card
    /// (if any) was already inserted by scheduleQuote and is stamped here by id.
    private func performRepost(target: DraftPost, text: String?, localQuoteId: UUID?) {
        // A plain repost is held per post until it ends (`KaPostsActionHolds`); a quote is a
        // post of its own and isn't.
        let isPlainRepost = text == nil && localQuoteId == nil
        // a plain repost of a repost's row reposts the post it reposted (`repostSubject`)
        let subject = isPlainRepost ? Self.repostSubject(target) : target.remoteId.map { ($0, target.posterPubkey) }
        guard let contentId = subject?.id, let author = subject?.pubkey else { return }
        let holds = KaPostsActionHolds.shared
        if isPlainRepost {
            guard !holds.isReposting(contentId) else { return }
            holds.beginRepost(contentId)
        }
        let owner = WalletManager.shared.currentWallet?.publicAddress ?? ""
        mutatePost(id: target.id) { post in
            if !post.repostedByMe {
                post.repostedByMe = true
                post.reposts += 1
            }
        }
        Task {
            defer { if isPlainRepost { holds.endRepost(contentId) } }
            do {
                let txId = try await KaPostsAPIClient.shared.submitQuote(
                    text: text, contentId: contentId, quotedAuthorPubkey: author, expectedOwner: owner
                )
                // Remembered for this account, so a refresh doesn't offer Repost (and a second
                // payment) again: the indexer doesn't say who reposted.
                if WalletManager.shared.currentWallet?.publicAddress == owner {
                    KaPostsRepostStore.shared.set(contentId, true)
                }
                showActionToast(AppLocalization.string(text?.isEmpty == false ? "Quote posted to the network" : "Repost posted to the network"), txId: txId)
                if let localQuoteId {
                    heldPosts.release(localQuoteId)
                    mutatePost(id: localQuoteId) {
                        $0.remoteId = txId
                        $0.deliveryStatus = .sent
                    }
                }
            } catch {
                if let localQuoteId {
                    failPost(localQuoteId, text: text ?? "", error: error)
                }
                AppLog.log("[KaPosts] Quote/repost submit failed: %@", error.localizedDescription)
                if error is SendOutcomeUnknownError {
                    // It may have landed: kept as reposted, so it is never offered (and paid) twice.
                    if WalletManager.shared.currentWallet?.publicAddress == owner {
                        KaPostsRepostStore.shared.set(contentId, true)
                    }
                    return
                }
                if !target.repostedByMe {
                    mutatePost(id: target.id) { post in
                        guard post.repostedByMe else { return }
                        post.repostedByMe = false
                        post.reposts = max(0, post.reposts - 1)
                    }
                }
                // A failed quote says so on its own card, with Retry.
                if localQuoteId == nil {
                    showActionToast(Self.failureText(AppLocalization.string("Couldn't repost"), error), txId: "", isFailure: true)
                }
            }
        }
    }

    /// Withdraws our repost of `target` via the fork's unquote counter-action.
    private func performUnrepost(_ target: DraftPost) {
        guard let contentId = Self.repostSubject(target)?.id else { return }
        let holds = KaPostsActionHolds.shared
        guard !holds.isReposting(contentId) else { return }
        holds.beginRepost(contentId)
        let owner = WalletManager.shared.currentWallet?.publicAddress ?? ""
        mutatePost(id: target.id) { post in
            if post.repostedByMe {
                post.repostedByMe = false
                post.reposts = max(0, post.reposts - 1)
            }
        }
        Task {
            defer { holds.endRepost(contentId) }
            do {
                let txId = try await KaPostsAPIClient.shared.submitUnquote(contentId: contentId, expectedOwner: owner)
                if WalletManager.shared.currentWallet?.publicAddress == owner {
                    KaPostsRepostStore.shared.set(contentId, false)
                }
                showActionToast(AppLocalization.string("Repost removed on the network"), txId: txId)
            } catch {
                AppLog.log("[KaPosts] Unquote submit failed: %@", error.localizedDescription)
                if error is SendOutcomeUnknownError {
                    // Shown as removed (the card already is), the same as on screen.
                    if WalletManager.shared.currentWallet?.publicAddress == owner {
                        KaPostsRepostStore.shared.set(contentId, false)
                    }
                    return
                }
                if target.repostedByMe {
                    mutatePost(id: target.id) { post in
                        guard !post.repostedByMe else { return }
                        post.repostedByMe = true
                        post.reposts += 1
                    }
                }
                showActionToast(Self.failureText(AppLocalization.string("Couldn't remove your repost"), error), txId: "", isFailure: true)
            }
        }
    }

    private func toggleRepost(_ post: DraftPost) {
        mutatePost(id: post.id) { target in
            target.repostedByMe.toggle()
            target.reposts += target.repostedByMe ? 1 : -1
        }
    }

    /// Recursive parent lookup for retry: who owns this comment, at any nesting depth.
    private func findParent(ofCommentId id: UUID) -> DraftPost? {
        func search(_ list: [DraftPost]) -> DraftPost? {
            for post in list {
                if post.comments.contains(where: { $0.id == id }) { return post }
                if let hit = search(post.comments) { return hit }
            }
            return nil
        }
        if let hit = search(posts) ?? search(remotePosts) ?? search(posterProfilePosts)
            ?? search(posterProfileReplies) ?? search(profilesBelow.flatMap { $0.posts + $0.replies })
            ?? search(myProfileRemotePosts) ?? search(myProfileRemoteReplies)
            ?? search(chainResolvedPosts) {
            return hit
        }
        for chain in threadChains.values {
            if let hit = search(chain) { return hit }
        }
        return nil
    }

    /// Re-submits a failed post or reply (found by id; replies resolve their parent for the
    /// reply payload). Pending while in flight, back to failed on another miss.
    private func retryPost(_ post: DraftPost) {
        // A failed THREAD resumes its remaining chain (root included if it never posted)
        // instead of re-posting just the root text.
        if threadRemainders[post.id] != nil {
            continueThread(localId: post.id)
            return
        }
        // Sent as the account that wrote it, never whichever is signed in now.
        let owner = post.posterAddress
        guard owner == WalletManager.shared.currentWallet?.publicAddress else {
            actionError = KaPostsAPIClient.KaPostsAPIError.accountChanged.localizedDescription
            return
        }
        mutatePost(id: post.id) {
            $0.deliveryStatus = .pending
            $0.feeScale = nil
        }
        // its own speed, back in line for this try (M3)
        if let scale = post.feeScale { KaPostFeeChoice.set(scale, for: post.text) }
        Task {
            do {
                let txId: String
                if let quoted = post.quoted {
                    // a failed quote is retried as the quote it was, never as plain text
                    guard let contentId = quoted.remoteId, let author = quoted.posterPubkey else {
                        throw KaPostsAPIClient.KaPostsAPIError.badResponse
                    }
                    txId = try await KaPostsAPIClient.shared.submitQuote(text: post.text, contentId: contentId, quotedAuthorPubkey: author, expectedOwner: owner)
                } else if let poll = post.poll {
                    // and a failed poll as the poll - its full length again from now, so a late
                    // retry never puts an already-closed poll on chain (IOS-093)
                    let length = max(poll.length ?? poll.closesAt.timeIntervalSince(post.timestamp), 60)
                    let closesAt = Date().addingTimeInterval(length)
                    mutatePost(id: post.id) { $0.poll?.closesAt = closesAt }
                    txId = try await KaPostsAPIClient.shared.submitPoll(
                        question: post.text, options: poll.options, closesAt: closesAt,
                        mentionedPubkeys: await Self.mentionedPubkeys(in: post.text), expectedOwner: owner
                    )
                } else if let parent = findParent(ofCommentId: post.id) {
                    guard let parentRemoteId = parent.remoteId else {
                        throw KaPostsAPIClient.KaPostsAPIError.badResponse
                    }
                    txId = try await KaPostsAPIClient.shared.submitReply(
                        text: post.text, postId: parentRemoteId, parentAuthorPubkey: parent.posterPubkey,
                        mentionedPubkeys: await Self.mentionedPubkeys(in: post.text), expectedOwner: owner
                    )
                } else if let parentRemoteId = post.parentRemoteId {
                    // A comment whose parent has left memory is still a comment.
                    txId = try await KaPostsAPIClient.shared.submitReply(
                        text: post.text, postId: parentRemoteId, parentAuthorPubkey: post.parentPosterPubkey,
                        mentionedPubkeys: await Self.mentionedPubkeys(in: post.text), expectedOwner: owner
                    )
                } else if sessionReplyIds.contains(post.id) {
                    throw KaPostsAPIClient.KaPostsAPIError.badResponse
                } else {
                    txId = try await KaPostsAPIClient.shared.submitPost(text: post.text, mentionedPubkeys: await Self.mentionedPubkeys(in: post.text), expectedOwner: owner)
                }
                heldPosts.release(post.id)
                mutatePost(id: post.id) {
                    $0.remoteId = txId
                    $0.deliveryStatus = .sent
                }
            } catch {
                failPost(post.id, text: post.text, error: error)
                AppLog.log("[KaPosts] Retry failed: %@", error.localizedDescription)
            }
        }
    }

    /// Local follow toggle + on-chain K follow/unfollow. The key comes from post data, else the
    /// chain's follow list, else the person's own posts (`resolveKaPostsPubkey`); never a guessed
    /// 02/03 (IOS-099). With none of those (no post names their key yet) the follow waits on this
    /// phone and goes on chain at a later sync, once one does (`KaPostsFollowStore.syncFromChain`).
    private func toggleFollowSubmitting(address: String, pubkey: String?) {
        Self.toggleFollow(address: address, pubkey: pubkey) { text, txId, isFailure in
            showActionToast(text, txId: txId, isFailure: isFailure)
        }
    }

    /// Follow or unfollow someone: the local store at once, then the on-chain follow (shared
    /// with User Info, which has no KaPostsView). `report` gets the toast's text, the txId ("" on
    /// a failure) and whether it failed.
    static func toggleFollow(
        address: String,
        pubkey: String?,
        report: @escaping @MainActor (String, String, Bool) -> Void
    ) {
        let followStore = KaPostsFollowStore.shared
        guard let owner = WalletManager.shared.currentWallet?.publicAddress, address != owner else { return }
        // A follow or unfollow of this person still going out: more taps are ignored, so rapid
        // taps can't send several transactions.
        let holds = KaPostsActionHolds.shared
        guard !holds.isFollowSubmitting(address) else { return }
        holds.beginFollow(address)
        let willFollow = !followStore.isFollowing(address)
        followStore.toggle(address)
        Task { @MainActor in
            defer { holds.endFollow(address) }
            var key = pubkey ?? followStore.chainKeys[address]
            if key == nil {
                key = await Self.resolveKaPostsPubkey(address: address)
                // Tapped again while the key was looked up: that tap sends its own.
                guard followStore.isFollowing(address) == willFollow else { return }
            }
            // Signed in as someone else meanwhile: the follow store is theirs now, and this
            // follow must not be signed by them.
            guard WalletManager.shared.currentWallet?.publicAddress == owner else { return }
            guard let pubkey = key else {
                followStore.setAwaitingKey(address, following: willFollow)
                return
            }
            followStore.setAwaitingKey(address, following: false)
            do {
                let txId = try await KaPostsAPIClient.shared.submitFollow(willFollow, followedPubkey: pubkey, expectedOwner: owner)
                report(AppLocalization.string(willFollow ? "Follow posted to the network" : "Unfollow posted to the network"), txId, false)
            } catch {
                AppLog.log("[KaPosts] Follow submit failed: %@", error.localizedDescription)
                guard !(error is SendOutcomeUnknownError) else { return }
                guard WalletManager.shared.currentWallet?.publicAddress == owner else { return }
                if followStore.isFollowing(address) == willFollow { followStore.toggle(address) }
                let action = AppLocalization.string(willFollow ? "Couldn't follow" : "Couldn't unfollow")
                report(Self.failureText(action, error), "", true)
            }
        }
    }

    /// On chain, the bookmark is kept per account (`KaPostsBookmarkStore`); its change
    /// subscription sets the flag on every copy, in every KaPostsView. A post not on chain yet
    /// has no id to keep, so its bookmark is in memory only.
    private func toggleBookmark(_ post: DraftPost) {
        guard let remoteId = post.remoteId, !remoteId.isEmpty else {
            mutatePost(id: post.id) { $0.bookmarkedByMe.toggle() }
            return
        }
        bookmarkStore.set(remoteId, !bookmarkStore.contains(remoteId))
    }

    /// Everything bookmarked, posts and comments alike, newest first - feeds the side menu's
    /// Bookmarks screen. Saved bookmarks come from wherever the post is loaded; ones that
    /// aren't are fetched by id when the screen opens (`loadMissingBookmarks`).
    private var bookmarkedPosts: [DraftPost] {
        let ids = bookmarkStore.ids
        let loaded = loadedPosts(withRemoteIds: Set(ids))
        var result = ids.compactMap { id -> DraftPost? in
            guard var post = loaded[id] else { return nil }
            post.bookmarkedByMe = true
            return post
        }
        let unsent = posts + posts.flatMap { $0.comments }
        result += unsent.filter { $0.remoteId == nil && $0.bookmarkedByMe }
        return result.filter { !moderationStore.isHidden($0.posterAddress) }
            .sorted { $0.timestamp > $1.timestamp }
    }

    /// The first loaded copy of each post in `ids`, from every list and comment tree, in one walk.
    private func loadedPosts(withRemoteIds ids: Set<String>) -> [String: DraftPost] {
        guard !ids.isEmpty else { return [:] }
        var found: [String: DraftPost] = [:]
        func walk(_ list: [DraftPost]) {
            for post in list {
                if let id = post.remoteId, ids.contains(id), found[id] == nil { found[id] = post }
                walk(post.comments)
            }
        }
        walk(posts)
        walk(remotePosts)
        walk(posterProfilePosts)
        walk(posterProfileReplies)
        for below in profilesBelow { walk(below.posts); walk(below.replies) }
        walk(myProfileRemotePosts)
        walk(myProfileRemoteReplies)
        walk(chainResolvedPosts)
        for chain in threadChains.values { walk(chain) }
        return found
    }

    @State private var isLoadingBookmarks = false

    /// Bookmarked posts no list has loaded: each fetched by id (indexer, then chain), newest
    /// bookmark first, into `chainResolvedPosts`, where the Bookmarks screen finds them.
    private func loadMissingBookmarks() async {
        guard !isLoadingBookmarks else { return }
        let ids = bookmarkStore.ids
        let loaded = loadedPosts(withRemoteIds: Set(ids))
        let missing = ids.filter { loaded[$0] == nil }.prefix(60)
        guard !missing.isEmpty else { return }
        isLoadingBookmarks = true
        defer { isLoadingBookmarks = false }
        let wallet = WalletManager.shared.currentWallet?.publicAddress
        var fetched: [DraftPost] = []
        for id in missing {
            guard !Task.isCancelled, WalletManager.shared.currentWallet?.publicAddress == wallet else { break }
            guard findPost(byRemoteId: id) == nil else { continue }
            if let post = await lookUpPost(txId: id).post { fetched.append(post) }
        }
        resolveIdentities(for: fetched)
    }

    /// Shared-link / push landing: resolve the txid and open its comment thread. Cheapest first:
    /// what is already loaded, then the indexer's single-post lookup (one request, with this
    /// viewer's vote flags), then the post's own transaction. The feed is never reset for this -
    /// that threw away every page the reader had scrolled in.
    private func openSharedPost(txId: String) async {
        if let post = findPost(byRemoteId: txId) {
            await openResolvedPost(post)
            return
        }
        // The chain has every post that ever existed: this covers the window where a post is
        // on chain but the indexer has not caught up, and the indexer being down.
        let looked = await lookUpPost(txId: txId)
        if let post = looked.post {
            await openResolvedPost(post)
            return
        }
        // Later fallbacks, for push targets the lookups above missed. Notification targets are
        // usually YOUR OWN content: pull own posts+replies (only when stale) and look again.
        if await reloadMyProfileIfStale(), let post = findPost(byRemoteId: txId) {
            await openResolvedPost(post)
            return
        }
        // The txid may be a notification's ACTING content - someone else's reply/quote/mention.
        // The stream knows who wrote it: pull that author's posts+replies, or fall back to the
        // parent conversation when the acting content itself still can't be loaded.
        if let n = try? await KaPostsAPIClient.shared.fetchNotifications(limit: 100).notifications
            .first(where: { $0.id == txId }) {
            await reloadPosterProfileIfStale(pubkey: n.userPublicKey)
            if let post = findPost(byRemoteId: txId) {
                // For a reply notification the stream's contentId IS the parent - pass it
                // through in case the fetched mapping lost parentPostId.
                await openResolvedPost(post, parentRemoteIdHint: n.contentType == "reply" ? n.contentId : nil)
                return
            }
            if let parentId = n.contentId, !parentId.isEmpty {
                var parent = findPost(byRemoteId: parentId)
                if parent == nil { parent = await indexerPost(txId: parentId) }
                if let parent {
                    openDetail(parent)
                    return
                }
            }
        }
        showActionToast(looked.isGone ? AppLocalization.string("This post isn't available. It may have been deleted.")
                            : AppLocalization.string("Post not found - it may be older than the current feed"), txId: txId)
    }

    /// Your profile's pages are recent, and from after your last post, delete or edit.
    private var isMyProfileFresh: Bool {
        guard FeedLoadGates.isFresh(loadGates.myProfileLoadedAt), let loadedAt = loadGates.myProfileLoadedAt else { return false }
        return (KaPostsAPIClient.ownActivityAt ?? .distantPast) < loadedAt
    }

    /// Own posts+replies from page one, unless they were loaded that way within the last
    /// `FeedLoadGates.staleAfter` - `findPost` has already searched a fresh set, and resetting
    /// would discard whatever the profile screen has scrolled in. Returns whether it fetched.
    @discardableResult
    private func reloadMyProfileIfStale() async -> Bool {
        guard let pubkey = try? KaPostsAPIClient.shared.requesterPubkey() else { return false }
        let hasContent = !myProfileRemotePosts.isEmpty || !myProfileRemoteReplies.isEmpty
        guard !hasContent || !isMyProfileFresh else { return false }
        await loadMyProfilePosts(pubkey: pubkey, reset: true)
        await loadMyProfileReplies(pubkey: pubkey, reset: true)
        return true
    }

    /// Same for a poster's posts+replies: skipped only when what is loaded is THIS poster's and
    /// still fresh - a different poster's pages are no help in finding their post.
    private func reloadPosterProfileIfStale(pubkey: String) async {
        if let loaded = loadGates.posterProfileLoaded, loaded.pubkey == pubkey,
           FeedLoadGates.isFresh(loaded.at),
           !posterProfilePosts.isEmpty || !posterProfileReplies.isEmpty {
            return
        }
        await loadPosterProfilePosts(pubkey: pubkey, reset: true)
        await loadPosterProfileReplies(pubkey: pubkey, reset: true)
    }

    /// Builds a post from its own transaction, for the cases the indexer cannot answer.
    ///
    /// The payload carries the text, the author and (for a reply or a quote) what it points at;
    /// the transaction carries the time. Engagement counts are then filled from
    /// `get-post-engagement`, which works for ANY post id, so a post opened this way still shows
    /// real like/dislike/repost numbers and your own vote state rather than a row of zeros.
    /// One post from the indexer by txid, mapped and cached exactly like a chain-resolved one.
    ///
    /// Tried before `chainPost`: one request returns the post with its engagement counts AND this
    /// viewer's own vote flags, where a chain read needs a second request for engagement and
    /// cannot know what the viewer voted.
    private func indexerPost(txId: String) async -> DraftPost? {
        guard let fetched = try? await KaPostsAPIClient.shared.fetchPost(id: txId) else { return nil }
        return keepFetched(fetched, txId: txId)
    }

    /// A post by its id: the indexer's, else the chain's own. A post its author deleted stays on chain, so once the indexer has
    /// said there's no such post, only one minutes old (it may not have read it yet) is taken from there; any other is gone
    /// (audit 2027-01-01).
    private func lookUpPost(txId: String) async -> (post: DraftPost?, isGone: Bool) {
        do {
            let post = keepFetched(try await KaPostsAPIClient.shared.fetchPost(id: txId), txId: txId)
            return (post, post == nil)
        } catch {
            let isMissing = (error as? KaPostsAPIClient.KaPostsAPIError)?.isNotFound == true
            let post = await chainPost(txId: txId, onlyIfNew: isMissing)
            return (post, isMissing && post == nil)
        }
    }

    private func keepFetched(_ fetched: KaPostsAPIClient.KPost, txId: String) -> DraftPost? {
        guard let mapped = Self.mapRemotePost(fetched) else { return nil }
        // Same cache and the same replace-don't-duplicate rule as chainPost, so findPost(id:) and
        // findPost(byRemoteId:) both resolve it afterwards and a like lands on one node.
        chainResolvedPosts.removeAll { $0.remoteId == txId }
        chainResolvedPosts.append(mapped)
        pinnedOpenedIds.remove(mapped.id)
        return mapped
    }

    /// The complete ancestor chain for a post, root first, from `get-thread`.
    ///
    /// One request for every level, fetched once per post. Cached into `chainResolvedPosts` too,
    /// so tapping a rung opens a post the rest of the view can already find.
    private func loadAncestors(for post: DraftPost) async {
        guard let remoteId = post.remoteId, !remoteId.isEmpty,
              post.parentRemoteId != nil,
              fetchedAncestors[remoteId] == nil else { return }
        guard let thread = try? await KaPostsAPIClient.shared.fetchThread(id: remoteId) else { return }
        let mapped = thread.ancestors.compactMap { Self.mapRemotePost($0) }
        guard !mapped.isEmpty else { return }
        for ancestor in mapped {
            // An ancestor kept here stays for good, a pinned copy too (audit 2026-12-06 L22).
            pinnedOpenedIds.remove(ancestor.id)
            guard !chainResolvedPosts.contains(where: { $0.remoteId == ancestor.remoteId }) else { continue }
            chainResolvedPosts.append(ancestor)
        }
        fetchedAncestors[remoteId] = mapped
        resolveIdentities(for: mapped)
    }

    private func chainPost(txId: String, onlyIfNew: Bool) async -> DraftPost? {
        guard let record = await KaPostChainReader.fetch(txId: txId), !onlyIfNew || record.isNew,
              let address = KaPostsAPIClient.kaspaAddress(fromPubkey: record.authorPubkey) else { return nil }
        var post = DraftPost(
            text: record.message,
            timestamp: record.blockTimeMillis.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) } ?? Date(),
            posterAddress: address
        )
        post.id = Self.stableId(forTxId: txId)
        post.remoteId = txId
        post.posterPubkey = record.authorPubkey
        // A quote's referenced id is the post it quotes, NOT a parent - only a reply has one.
        post.parentRemoteId = record.action == "reply" ? record.referencedId : nil
        if record.action == "quote", let quotedId = record.referencedId {
            // The quoted post's own text is a second chain read, and the thread view shows it
            // under this one; a quoted card with no text is worse than resolving it properly.
            if let quoted = await KaPostChainReader.fetchUnlessDeleted(txId: quotedId),
               let quotedAddress = KaPostsAPIClient.kaspaAddress(fromPubkey: quoted.authorPubkey) {
                post.quoted = DraftPost.QuotedRef(
                    remoteId: quotedId,
                    text: quoted.message,
                    posterAddress: quotedAddress,
                    timestamp: quoted.blockTimeMillis.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
                )
            }
        }
        // Returned rather than written through an `inout` across the `await`, which is exactly
        // the shape Swift's exclusivity rules refuse.
        if let engagement = await chainEngagement(txId: txId) {
            post.likes = engagement.likes
            post.dislikes = engagement.dislikes
            post.reposts = engagement.reposts
            post.likedByMe = engagement.likedByMe
            post.dislikedByMe = engagement.dislikedByMe
            post.repostedByMe = engagement.repostedByMe
        }
        // A repost made here the indexer hasn't counted yet still counts.
        if KaPostsRepostStore.shared.contains(txId) { post.repostedByMe = true }
        post.bookmarkedByMe = KaPostsBookmarkStore.shared.contains(txId)
        // Held so the thread sheet can resolve the id it is about to be handed - see
        // `chainResolvedPosts`. Replacing an existing copy keeps the stable id pointing at one
        // node, so a like made in the thread does not land on a stale twin.
        chainResolvedPosts.removeAll { $0.remoteId == txId }
        chainResolvedPosts.append(post)
        pinnedOpenedIds.remove(post.id)
        return post
    }

    private struct ChainEngagement {
        var likes = 0
        var dislikes = 0
        var reposts = 0
        var likedByMe = false
        var dislikedByMe = false
        var repostedByMe = false
    }

    /// Counts the actor rows `get-post-engagement` returns, and spots our own among them. That
    /// endpoint works for any post id, unlike the notification stream (own content only), so a
    /// post opened off the chain still shows real numbers instead of a row of zeros.
    private func chainEngagement(txId: String) async -> ChainEngagement? {
        guard let entries = try? await KaPostsAPIClient.shared.fetchPostEngagement(postId: txId).entries else { return nil }
        let me = (try? KaPostsAPIClient.shared.requesterPubkey())?.lowercased()
        // A quote counts as a repost, matching how the feed's own counts are built.
        func isRepost(_ entry: KaPostsAPIClient.KEngagementEntry) -> Bool {
            entry.kind == "repost" || entry.kind == "quote"
        }
        var result = ChainEngagement()
        result.likes = entries.filter { $0.kind == "upvote" }.count
        result.dislikes = entries.filter { $0.kind == "downvote" }.count
        result.reposts = entries.filter(isRepost).count
        if let me {
            result.likedByMe = entries.contains { $0.kind == "upvote" && $0.actorPubkey.lowercased() == me }
            result.dislikedByMe = entries.contains { $0.kind == "downvote" && $0.actorPubkey.lowercased() == me }
            result.repostedByMe = entries.contains { isRepost($0) && $0.actorPubkey.lowercased() == me }
        }
        return result
    }

    /// A resolved deep-link/notification target that is itself a REPLY opens its PARENT's
    /// thread - the post that was replied to on top, the reply visible in the comments below
    /// and scrolled into view - instead of presenting the bare reply as a context-free thread
    /// root. The parent resolves from what's already loaded, then from own posts+replies (a
    /// reply notification always targets YOUR content); when it still can't be found, the
    /// reply's own thread opens as before.
    private func openResolvedPost(_ post: DraftPost, parentRemoteIdHint: String? = nil) async {
        guard let parentId = post.parentRemoteId ?? parentRemoteIdHint,
              !parentId.isEmpty, parentId != post.remoteId else {
            openDetail(post)
            return
        }
        if let parent = findPost(byRemoteId: parentId) {
            openDetail(parent, scrollToCommentRemoteId: post.remoteId, ensureComment: post)
            return
        }
        if await reloadMyProfileIfStale(), let parent = findPost(byRemoteId: parentId) {
            openDetail(parent, scrollToCommentRemoteId: post.remoteId, ensureComment: post)
            return
        }
        // Ask the indexer for the parent directly rather than hoping a feed contains it; not indexed yet, it's read off its
        // own transaction rather than presenting the reply as a context-free thread root.
        if let parent = await lookUpPost(txId: parentId).post {
            openDetail(parent, scrollToCommentRemoteId: post.remoteId, ensureComment: post)
            return
        }
        openDetail(post)
    }

    /// One place for the thread view's cells (root, comments, inline replies) - identical
    /// wiring everywhere; non-root cells navigate deeper on tap.
    /// `onOpen` replaces where this cell navigates to. Ancestors pass `jumpToAncestor`, which
    /// unwinds to a level already on the path instead of pushing a second copy of it; everything
    /// else dives deeper into its own thread. `truncates` clamps a long post to a few lines with
    /// the cell's own Show more, so a 25,000-character parent cannot bury the post you opened.
    private func threadCell(
        _ item: DraftPost,
        isRoot: Bool = false,
        truncates: Bool = false,
        onOpen: (() -> Void)? = nil
    ) -> some View {
        let posterName = posterDisplayName(item.posterAddress)
        return KaPostCellView(
            post: item,
            displayName: posterName,
            avatarURLString: nil,
            isFollowing: followStore.isFollowing(item.posterAddress),
            commentCount: commentCount(of: item),
            truncatesLongText: truncates,
            isFocused: isRoot,
            quotedDisplayName: item.quoted.map { posterDisplayName($0.posterAddress) },
            quotedAvatarURLString: quotedAvatarURL(item),
            // Reply opens the composer from the THREAD's own hierarchy. The focused post has no
            // reply button of its own - its Reply sits below the thread (see postDetailSheet).
            onComment: isRoot ? nil : { if canReply(to: item) { threadReplyComposerTarget = item } },
            onOpenThread: onOpen ?? { openDetail(item) },
            onMute: { moderationStore.mute(item.posterAddress) },
            onBlock: { moderationStore.block(item.posterAddress) },
            onBookmark: { toggleBookmark(item) },
            onRetry: { retryPost(item) },
            // Presented from the thread sheet's OWN hierarchy - the top-level
            // $engagementTarget sheet can't present while the thread sheet is up.
            onViewEngagement: { threadEngagementTarget = item },
            onFollowToggle: { toggleFollowSubmitting(address: item.posterAddress, pubkey: item.posterPubkey) },
            onOpenProfile: { openPosterProfile(address: item.posterAddress, pubkey: item.posterPubkey) },
            onTip: { tip(item, level: .thread) },
            onLike: { toggleLike(item) },
            onDislike: { toggleDislike(item) },
            onRepost: { handleRepostTap(item) },
            // Quoting a post or one of its comments from in here presents from the thread
            // sheet's own hierarchy - the top-level $quoteComposerTarget sheet can't present
            // while the thread sheet is up, so the composer only showed after closing the post.
            onRepostAction: { handleRepostAction(item, $0, level: .thread) },
            onOpenQuoted: { txId in Task { await openSharedPost(txId: txId) } },
            onEdit: { editPost(item, newText: $0) },
            onDelete: { deletePost(item) },
            onPollVote: { votePoll(item, option: $0) }
        )
        .equatable()
    }

    /// X-style inline reply chain under a comment: "View N replies" expands the chain in
    /// place with a connector line; tapping a reply dives into its own thread.
    @ViewBuilder
    private func threadRepliesSection(for comment: DraftPost) -> some View {
        let replyCount = commentCount(of: comment)
        if replyCount > 0 {
            if expandedCommentIds.contains(comment.id) {
                HStack(alignment: .top, spacing: 0) {
                    // Connector dropping from the comment's avatar column.
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.secondary.opacity(0.3))
                        .frame(width: 2)
                        .padding(.leading, 35)
                    VStack(alignment: .leading, spacing: 0) {
                        let replies = visibleComments(of: comment)
                        let page = threadPages[comment.id] ?? KaPostsPageState()
                        if replies.isEmpty {
                            // Emptiness alone used to mean "loading", so a comment whose
                            // repliesCount is a SUBTREE count while get-replies returns its direct
                            // replies (none) span forever. The page state knows the difference
                            // between still fetching, failed, and answered with nothing.
                            HStack(spacing: 8) {
                                if page.isLoading {
                                    ProgressView().scaleEffect(0.8)
                                    Text("Loading replies...")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                } else if let errorMessage = page.errorMessage {
                                    Text(errorMessage)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(2)
                                    Button("Retry") {
                                        threadPages[comment.id, default: KaPostsPageState()].prepareManualRetry()
                                        Task { await loadThreadReplies(for: comment, reset: true) }
                                    }
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.plain)
                                    .foregroundColor(.accentColor)
                                } else {
                                    Text("No replies")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                            .padding(.vertical, 12)
                            .padding(.leading, 16)
                        } else {
                            let triggerId = kaPostsPrefetchTriggerId(replies)
                            ForEach(replies) { reply in
                                threadCell(reply, truncates: true)
                                    .onAppear {
                                        guard reply.id == triggerId else { return }
                                        Task { await loadThreadReplies(for: comment, reset: false) }
                                    }
                            }
                            // Inline chains page endlessly too (long comment threads).
                            KaPostsLoadMoreFooter(state: threadPages[comment.id] ?? KaPostsPageState()) {
                                threadPages[comment.id, default: KaPostsPageState()].prepareManualRetry()
                                Task { await loadThreadReplies(for: comment, reset: false) }
                            }
                        }
                    }
                }
                threadToggleButton("Hide replies") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        _ = expandedCommentIds.remove(comment.id)
                    }
                }
            } else {
                threadToggleButton(replyCount == 1 ? "View 1 reply" : "View \(replyCount) replies") {
                    expandReplies(for: comment)
                }
            }
        }
    }

    private func threadToggleButton(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.secondary.opacity(0.3))
                    .frame(width: 18, height: 2)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.accentColor)
            }
            .padding(.leading, 36)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// The chain above `post`, oldest first - what X shows stacked over the focal post.
    ///
    /// Two sources, because neither is complete on its own:
    ///
    /// - The navigation stack below the top. Those ARE ancestors by construction: you reached
    ///   this post by tapping down through them, so no lookup can be wrong about it.
    /// - `findParent` walking upward from the oldest of those, for the part you did not walk -
    ///   a thread opened from a notification or a shared link starts mid-chain with nothing
    ///   beneath it.
    ///
    /// Exact when `get-thread` has answered for this post (see `loadAncestors`), and the
    /// in-memory walk below otherwise - which is all a local session post has, and all there is
    /// for the moment before the fetch lands.
    /// `level`: as `postDetailSheet`'s. A post under a profile keeps the chain it's drawn with, whatever opens over it.
    private func ancestorChain(for post: DraftPost, level: Int?) -> [DraftPost] {
        // The fetched chain is every level the indexer knows, root first, so there is nothing
        // left to infer. The walk that follows stops at the first ancestor not in memory, which
        // for a reply opened from a profile was immediately.
        if let remoteId = post.remoteId, let fetched = fetchedAncestors[remoteId], !fetched.isEmpty {
            return fetched
        }
        // Memoised per focused post (see `AncestorChainMemo`): the walk below runs `findPost` /
        // `findParent` - each a recursive search of every loaded collection - several times, and
        // the thread sheet asked for it on every body pass.
        let memo = ancestorChainMemos.memo(for: level ?? -1)
        let searched = [posts, remotePosts, posterProfilePosts, posterProfileReplies,
                        myProfileRemotePosts, myProfileRemoteReplies, chainResolvedPosts]
        // The stack of the surface on screen: a profile's thread keeps its own (audit 2026-12-06 L27).
        let stack = level.map { profileThread(at: $0) } ?? threadStack
        if memo.post == post,
           memo.threadStack == stack,
           memo.searched == searched,
           memo.threadChains == threadChains {
            return memo.result
        }
        let result = walkAncestorChain(for: post, stack: stack)
        memo.post = post
        memo.threadStack = stack
        memo.searched = searched
        memo.threadChains = threadChains
        memo.result = result
        return result
    }

    /// The last in-memory ancestor walk with the inputs it read - same shape and reasoning as
    /// `FeedMemo`: a box in @State, validated by comparing inputs (`==` on an untouched array
    /// is a storage-identity check) rather than by a counter every mutation site must bump.
    private final class AncestorChainMemo {
        var post: DraftPost?
        var threadStack: [UUID] = []
        var searched: [[DraftPost]] = []
        var threadChains: [UUID: [DraftPost]] = [:]
        var result: [DraftPost] = []
    }
    /// One for each open post's screen.
    private final class AncestorChainMemos {
        private var memos: [Int: AncestorChainMemo] = [:]
        func memo(for level: Int) -> AncestorChainMemo {
            if let memo = memos[level] { return memo }
            let memo = AncestorChainMemo()
            memos[level] = memo
            return memo
        }
    }
    @State private var ancestorChainMemos = AncestorChainMemos()

    /// The thread stack the visible cover reads (same surface rule as `openDetail`).
    private var visibleThreadStack: [UUID] {
        // none with a profile over the post it was opened from
        profileDetailTarget != nil ? profileThreadStack : (profileTarget == nil && detailTarget != nil ? threadStack : [])
    }

    private func walkAncestorChain(for post: DraftPost, stack: [UUID]) -> [DraftPost] {
        var walked = stack.dropLast().compactMap { findPost(id: $0) }
        // Guard against a stack that has drifted from the post actually on screen (a deep link
        // landing mid-thread): only trust it when its tail really is this post's ancestor.
        if let last = walked.last, findParent(ofCommentId: post.id)?.id != last.id,
           !last.comments.contains(where: { $0.id == post.id }) {
            walked = []
        }
        var above: [DraftPost] = []
        var cursor: DraftPost? = walked.first ?? post
        var hops = 0
        while let current = cursor, hops < 8, let parent = findParent(ofCommentId: current.id) {
            // A cycle would hang the view rather than merely look wrong.
            if above.contains(where: { $0.id == parent.id }) || walked.contains(where: { $0.id == parent.id }) { break }
            above.append(parent)
            cursor = parent
            hops += 1
        }
        return above.reversed() + walked
    }

    /// Jump to a post in the chain: unwind the stack to it when it is on the path already,
    /// otherwise push it - the rungs above what you walked were resolved from the loaded tree,
    /// not navigated to.
    private func jumpToAncestor(_ ancestor: DraftPost) {
        pendingThreadScrollRemoteId = nil
        // Same surface rule as openDetail: unwind the stack the visible cover actually reads.
        // A rung not on the stack is pushed: the cover draws its first post until the stack's
        // last is one it holds, so starting a fresh stack there did nothing (audit 2026-12-06 M16).
        pinOpenedPost(ancestor)
        if profileDetailTarget != nil {
            if let index = profileThreadStack.firstIndex(of: ancestor.id) {
                profileThreadStack = Array(profileThreadStack.prefix(index + 1))
                releaseClosedPins()
            } else {
                KaPostsSlideSnapshot.capture()
                profileThreadStack.append(ancestor.id)
                KaPostsSlideHandle.topmost?.slideIn()
            }
        } else if let index = threadStack.firstIndex(of: ancestor.id) {
            threadStack = Array(threadStack.prefix(index + 1))
            releaseClosedPins()
        } else {
            KaPostsSlideSnapshot.capture()
            threadStack.append(ancestor.id)
            KaPostsSlideHandle.topmost?.slideIn()
        }
        Task {
            await loadThreadReplies(for: ancestor, reset: true)
            await loadSelfThreadChain(rootId: ancestor.id)
        }
    }

    /// Whether `popThread` closes the thread's cover (nothing above), for the slide driver.
    private var popThreadCloses: Bool {
        profileDetailTarget != nil ? profileThreadStack.count <= 1 : threadStack.count <= 1
    }

    /// One level back up the thread, or out of it once there is nothing above.
    private func popThread() {
        // The profile surface keeps its own stack, for the reason on `profileThreadStack`.
        if profileDetailTarget != nil {
            guard profileThreadStack.count > 1 else {
                closeThread()
                return
            }
            pendingThreadScrollRemoteId = nil
            profileThreadStack.removeLast()
            releaseClosedPins()
            return
        }
        guard threadStack.count > 1 else {
            closeThread()
            return
        }
        pendingThreadScrollRemoteId = nil
        // Deliberately does NOT touch detailTarget. fullScreenCover(item:) re-presents whenever
        // that item's id changes, so reassigning it would dismiss and re-present the whole cover
        // on every Back - a full modal transition to move one level up a thread. The cover's
        // body reads threadStack.last, so popping the stack swaps what it draws in place.
        threadStack.removeLast()
        releaseClosedPins()
    }

    /// A cover SwiftUI dropped (presented while the tab was still coming on screen) left
    /// `detailTarget` set with nothing up, and every later open pushed onto a thread nobody
    /// could see. Cleared when the cover hasn't appeared a beat later (audit 2026-12-06 M17).
    private func clearIfDetailDropped(_ id: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            guard detailTarget?.id == id, !detailCoverOnScreen else { return }
            AppLog.log("[KaPosts] Thread cover was dropped; cleared")
            KaPostsSlideSnapshot.pop()
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                threadStack = []
                detailTarget = nil
            }
            releaseClosedPins()
        }
    }

    /// Out of the thread entirely, however deep it went.
    private func closeThread() {
        replyBarGeneration &+= 1
        unsentReplies.texts = [:]
        // A post opened from a profile closes alone: the post that profile was opened from is still under it.
        // (nor what your own profile's post is over: nothing)
        if profileDetailTarget == nil {
            threadStack = []
            detailTarget = nil
        }
        profileThreadStack = []
        profileDetailTarget = nil
        releaseClosedPins()
    }

    /// Expands a comment's reply chain inline, fetching its first page of replies from the
    /// indexer (the chain then pages endlessly like any other list).
    private func expandReplies(for comment: DraftPost) {
        withAnimation(.easeInOut(duration: 0.2)) {
            _ = expandedCommentIds.insert(comment.id)
        }
        Task { await loadThreadReplies(for: comment, reset: true) }
    }

    /// `ensureComment` is the reply a notification was tapped FOR. The thread's replies come from
    /// the indexer, which can lag the push by seconds, so opening a brand-new reply's thread
    /// routinely rendered without the reply in it - you tapped "someone replied" and landed on
    /// your own post with nothing new on it. It is spliced in when the fetch comes back without
    /// it, which needs no waiting and no retry: the reply is already resolved by the time we get
    /// here, so the indexer catching up is not something this has to depend on.
    private func openDetail(
        _ post: DraftPost,
        scrollToCommentRemoteId: String? = nil,
        ensureComment: DraftPost? = nil
    ) {
        // A repost's row opens the post it reposted, as X does, without the repost line.
        var post = post
        post.repostedBy = nil
        // nil on every normal open, so a stale pending scroll target from an earlier
        // notification landing can never yank a later thread around.
        pendingThreadScrollRemoteId = scrollToCommentRemoteId
        pinOpenedPost(post)
        // Already reading a thread: push, so Back returns here rather than closing everything.
        // Re-opening the post already on top is a no-op, so a double tap cannot stack it twice.
        //
        // WHICH stack depends on which surface is presenting. A thread opened from a profile is
        // presented by that profile's NavigationStack, and the top-level $detailTarget cannot
        // present from inside it - so the old branch set a target that presented nothing, which is
        // why tapping a comment or an ancestor inside a profile thread did nothing at all.
        if profileDetailTarget != nil {
            if profileThreadStack.last != post.id {
                // The level beneath the new one, for the slide (and for backing out of it).
                KaPostsSlideSnapshot.capture()
                profileThreadStack.append(post.id)
                KaPostsSlideHandle.topmost?.slideIn()
            }
        } else if let profile = profileTarget, profile.id == shownProfileId {
            // the post quoted in one of theirs, tapped on their profile: over it, as any post there (audit 2026-12-28 M14)
            profileThreadStack = [post.id]
            kaPostsPresent { profileDetailTarget = PostDetailTarget(id: post.id) }
        } else if detailTarget != nil {
            if threadStack.last != post.id {
                KaPostsSlideSnapshot.capture()
                threadStack.append(post.id)
                KaPostsSlideHandle.topmost?.slideIn()
            }
        } else {
            threadStack = [post.id]
            detailCoverOnScreen = false
            kaPostsPresent { detailTarget = PostDetailTarget(id: post.id) }
            clearIfDetailDropped(post.id)
        }
        // Remote post: pull its real reply thread from the indexer into the comments array,
        // then walk the author's own continuation so the Thread section can render.
        Task {
            await loadThreadReplies(for: post, reset: true)
            if let ensureComment, let ensuredId = ensureComment.remoteId, !ensuredId.isEmpty {
                mutatePost(id: post.id) { target in
                    guard !target.comments.contains(where: { $0.remoteId == ensuredId }) else { return }
                    target.comments.append(ensureComment)
                }
                resolveIdentities(for: [ensureComment])
            }
            await loadSelfThreadChain(rootId: post.id)
        }
    }

    /// Same as `openDetail`, but opens the thread from inside the poster-profile sheet (drives
    /// `profileDetailTarget`, presented by the profile's own NavigationStack). Lets you comment on
    /// a person's posts/replies straight from their profile.
    private func openProfileDetail(_ post: DraftPost) {
        var post = post
        post.repostedBy = nil
        pendingThreadScrollRemoteId = nil
        // A REPLY tapped on a profile opens the post it REPLIES TO, with the reply itself in the
        // comments below and scrolled into view - the rule notifications and shared links already
        // follow. Opening the bare reply was this screen's whole problem: no original above it,
        // and no way to reach one.
        if let parentId = post.parentRemoteId, !parentId.isEmpty, parentId != post.remoteId {
            Task {
                // Stepwise rather than a `??` chain: the right-hand side of `??` is an
                // autoclosure, which cannot contain `await`.
                var resolved = findPost(byRemoteId: parentId)
                if resolved == nil { resolved = await lookUpPost(txId: parentId).post }
                guard let parent = resolved else {
                    // Unresolvable through the indexer AND off chain: the reply on its own still
                    // beats a tap that does nothing.
                    presentProfileDetail(post)
                    return
                }
                pendingThreadScrollRemoteId = post.remoteId
                presentProfileDetail(parent, ensureComment: post)
            }
            return
        }
        presentProfileDetail(post)
    }

    /// Presents a post in the profile's own thread cover and loads its thread. `ensureComment`
    /// puts a known reply into the comments immediately, so the scroll target exists even before
    /// the reply page that contains it has loaded (same trick as `openDetail`).
    private func presentProfileDetail(_ post: DraftPost, ensureComment: DraftPost? = nil) {
        pinOpenedPost(post)
        // Seeds this surface's stack; everything deeper pushes onto it (see openDetail).
        profileThreadStack = [post.id]
        kaPostsPresent { profileDetailTarget = PostDetailTarget(id: post.id) }
        Task {
            await loadThreadReplies(for: post, reset: true)
            if let ensureComment, let ensuredId = ensureComment.remoteId, !ensuredId.isEmpty {
                mutatePost(id: post.id) { target in
                    guard !target.comments.contains(where: { $0.remoteId == ensuredId }) else { return }
                    target.comments.append(ensureComment)
                }
                resolveIdentities(for: [ensureComment])
            }
            await loadSelfThreadChain(rootId: post.id)
        }
    }

    // MARK: - My profile (side menu, X-style)

    /// A profile's picture or banner, full screen: yours and anyone's.
    @ViewBuilder
    private func photoFullScreen(_ preview: ProfilePhotoPreview) -> some View {
        if preview.isBanner {
            KNSBannerFullscreenView(bannerURLString: preview.link, title: posterDisplayName(preview.address))
        } else {
            KNSAvatarFullscreenView(
                avatarURLString: preview.link,
                fallbackText: posterDisplayName(preview.address),
                title: posterDisplayName(preview.address),
                contactAddress: preview.address
            )
        }
    }

    /// X-style profile: KNS banner across the top, avatar overlapping it, name, following/followers
    /// counts, then the feed of your own posts. Followers is a placeholder 0 until follows are
    /// wired on-chain; Following is the live local follow count.
    private var myProfileSheet: some View {
        let myAddress = WalletManager.shared.currentWallet?.publicAddress ?? ""
        // Indexer-fetched history first, then local session posts that haven't been indexed
        // yet (unstamped or too fresh), newest first.
        // Memoised on its inputs (`ProfilePostsMemo`): it was re-sorted on every pass (P10).
        let myPosts = myPostsMemo.value(remote: myProfileRemotePosts, local: posts, address: myAddress) {
            let remoteIds = Set(myProfileRemotePosts.compactMap(\.remoteId))
            let localOnly = posts.filter { post in
                post.posterAddress == myAddress
                    && (post.remoteId == nil || !remoteIds.contains(post.remoteId!))
            }
            return (myProfileRemotePosts + localOnly).sorted { $0.timestamp > $1.timestamp }
        }
        return NavigationStack {
            // One scroll for the whole page: banner, bio and tab bar are the feed's header
            // rather than pinned chrome above it, so they travel up out of the way while you
            // read. Pinning them held most of a phone screen for a name you had already read.
            // The cost is the horizontal Posts/Replies swipe - a pager needs its pages to own
            // their scrolling, which is exactly what puts the header outside them.
            profileFeedPage(
                showsFeed: postsOn,
                items: myProfileFeedTab == .posts ? presentedProfilePosts("mine", myPosts) : myProfileRemoteReplies,
                isLoading: isLoadingMyProfilePosts,
                emptyIcon: myProfileFeedTab == .posts ? "square.and.pencil" : "bubble.left",
                emptyTitle: myProfileFeedTab == .posts ? "No posts yet" : "No replies yet",
                emptyBody: myProfileFeedTab == .posts
                    ? "Your posts will show up here."
                    : "Replies you post will show up here.",
                pageState: myProfileFeedTab == .posts ? myPostsPage : myRepliesPage,
                onLoadMore: { loadMoreMyProfile(myProfileFeedTab == .posts ? .posts : .replies) },
                onRetryLoadMore: {
                    if myProfileFeedTab == .posts {
                        myPostsPage.prepareManualRetry()
                        loadMoreMyProfile(.posts)
                    } else {
                        myRepliesPage.prepareManualRetry()
                        loadMoreMyProfile(.replies)
                    }
                },
                onRefresh: {
                    if ChatOnly.isOn { _ = try? await WalletManager.shared.refreshBalance() }
                    guard postsOn, let pubkey = try? KaPostsAPIClient.shared.requesterPubkey() else { return }
                    if myProfileFeedTab == .posts {
                        await loadMyProfilePosts(pubkey: pubkey, reset: true)
                    } else {
                        await loadMyProfileReplies(pubkey: pubkey, reset: true)
                    }
                },
                header: {
                VStack(alignment: .leading, spacing: 0) {
                    // Banner (KNS profile banner when set, subtle gradient fallback).
                    // Through KNSBannerImageView, not a bare AsyncImage: a KNS bannerUrl is not
                    // always a plain https URL, so URL(string:) handed AsyncImage something it
                    // could not fetch and the banner silently never appeared. That view resolves
                    // the value the same way every other banner in the app does, and caches it.
                    // The whole banner at the full width (its own proportions, no crop); the
                    // gradient only when there is no banner.
                    if let banner = KachatLive.profileBanner(myAddress) {
                        // tap for the whole banner, full screen, as on anyone's profile (owner, 2026-12-30)
                        Button {
                            myPhotoPreview = ProfilePhotoPreview(address: myAddress, isBanner: true, link: banner)
                        } label: {
                            KNSBannerImageView(bannerURLString: banner, height: 140, cornerRadius: 0, fitsWidth: true)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Banner"))
                    } else {
                        bannerFallback
                            .frame(height: 140)
                            .clipped()
                    }

                    // Avatar overlapping the banner, X-style. Everyone's posts are the dock's
                    // Posts (See All Posts was beside the avatar until it came to the dock).
                    HStack(alignment: .bottom) {
                        Button {
                            let link = KachatNamesRegistry.shared.cachedIdentity(for: myAddress)?.profile?.avatar
                            let avatar = KachatSocialImageResolver.shared.openedProfile(for: link, address: myAddress)?.avatar
                            myPhotoPreview = ProfilePhotoPreview(address: myAddress, isBanner: false, link: avatar)
                        } label: {
                            KNSAvatarView(
                                avatarURLString: nil,
                                fallbackText: posterDisplayName(myAddress),
                                size: 76,
                                contactAddress: myAddress
                            )
                            .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 3))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Avatar"))
                        .padding(.top, -38)
                        Spacer(minLength: 0)
                        // your referral link, its pot and the gifts you've given (owner, 2026-12-06: a Wallet square before)
                        NavigationLink {
                            GiftRequestsView()
                        } label: {
                            GlassChipLabel(title: "Referral Link", systemImage: "link")
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 10)
                    }
                    .padding(.horizontal, 16)

                    VStack(alignment: .leading, spacing: 6) {
                        Text(posterDisplayName(myAddress))
                            .font(.title3.weight(.bold))
                            .lineLimit(1)
                        if postsOn {
                        HStack(spacing: 16) {
                            Button {
                                profileFollowListKind = .following
                            } label: {
                                HStack(spacing: 4) {
                                    Text("\(followStore.following.count)")
                                        .font(.subheadline.weight(.bold))
                                        .foregroundColor(.primary)
                                    Text("Following")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            Button {
                                profileFollowListKind = .followers
                            } label: {
                                HStack(spacing: 4) {
                                    Text("\(myFollowersCount ?? 0)")
                                        .font(.subheadline.weight(.bold))
                                        .foregroundColor(.primary)
                                    Text("Followers")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                        }
                        // Same as another user's profile, which has always shown this - your own
                        // was the one place your bio did not appear.
                        if let bio = KachatLive.profileBio(myAddress),
                           !bio.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            ProfileBioText(bio: bio)
                                .padding(.top, 2)
                        }
                        // Everything above this - avatar, banner, name, bio - comes from your
                        // profile, so the way to change any of it belongs here too: KaChat's own
                        // Edit KaChat Profile (`KaChatProfileEditorSheet`). Wallet and Log Out are
                        // KaChat's Wallet tab and Profile.
                        // Profile is the dock's Profile tab in KaChat: Edit Profile and Log Out,
                        // which lived on it. Share Profile sits beside the Profile title.
                        HStack(spacing: 10) {
                            Button {
                                showProfileEditor = true
                            } label: {
                                GlassChipLabel(title: "Edit Profile", systemImage: "person.text.rectangle")
                            }
                            .buttonStyle(.plain)
                            Button {
                                showLogOutConfirm = true
                            } label: {
                                GlassChipLabel(title: "Log Out", systemImage: "rectangle.portrait.and.arrow.right", isDestructive: true)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.top, 8)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 14)

                    if postsOn {
                        profileFeedTabBar(selection: $myProfileFeedTab)
                    }
                    // a chat-only account's Kaspa, gifts and usernames, where the posts would be
                    if ChatOnly.isOn { ChatOnlyProfileCards() }
                }
                },
                cell: { post in myProfileCell(post) }
            )
            // Banner starts BELOW the bar rather than ignoring the top safe area: it
            // used to run under the notch and under the dot/balance/Done row,
            // leaving the profile's own chrome sitting on top of an image.
            // Share Profile beside the title (owner's call, 2026-11-21); Edit Profile and Log
            // Out stay under your name
            // Switching accounts is a hold on the dock's Profile (`AccountMenu`, owner 2026-12-03; a button
            // at the top left before).
            .kaPostsFixedTitle("Profile") {
                ProfileShareChip { showShareProfile = true }
            }
            .navigationTitle("Profile")
            .navigationBarTitleDisplayMode(.inline)
            .kaPostsStatusChrome()
            // every notification, KaPosts' and the wallet's, behind the bell top left, and Settings top
            // right (owner, 2026-12-03: it left the dock for Posts)
            .toolbar {
                // a chat-only account has Settings on its dock and no notifications screen (owner, 2026-12-31)
                ToolbarItem(placement: .navigationBarLeading) {
                    if !ChatOnly.isOn { AllNotificationsBell { showAllNotifications = true } }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if !ChatOnly.isOn { ProfileSettingsButton { showSettings = true } }
                }
            }
            .navigationDestination(isPresented: $showSettings) {
                SettingsView(embedded: true)
            }
            // a sheet, so it has no back arrow (owner's call, 2026-11-21)
            .sheet(isPresented: $showAllNotifications) {
                AllNotificationsView()
            }
            .onAppear {
                if NotificationsRoute.pending { openBellFromRoute() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openAllNotifications)) { _ in
                openBellFromRoute()
            }
            .sheet(isPresented: $showProfileEditor) {
                KaChatProfileEditorSheet()
            }
            .fullScreenCover(item: $myPhotoPreview) { photoFullScreen($0) }
            .sheet(isPresented: $showShareProfile) {
                if let address = WalletManager.shared.currentWallet?.publicAddress,
                   let url = KaChatInternalLink.profileShareURL(for: address) {
                    ShareProfileSheet(address: address, shareURL: url)
                }
            }
            // asked in the app's panel (owner, 2026-12-05; a half sheet before)
            .panelQuestion("Log Out", note: "Signs out of this account. Wallet and message data stay on this device.",
                           isPresented: $showLogOutConfirm, choices: [
                               .init(title: "Log Out", icon: "rectangle.portrait.and.arrow.right", isDestructive: true) {
                                   Task { await WalletManager.shared.logout() }
                               },
                               .init(title: "Cancel", hint: "Leave everything as it is.", icon: "xmark"),
                           ])
            // Comment thread for a post tapped here - presented from this profile's OWN
            // NavigationStack so it stacks above the profile sheet, exactly as the poster
            // profile does it (the top-level $detailTarget cannot present from inside a sheet).
            .fullScreenCover(item: threadOver(level: 0, mine: true)) { profileThreadCover($0, level: 0) }
            .fullScreenCover(item: onlyOnTop({ isTopProfile(0, mine: true) }, $profileQuoteComposerTarget), onDismiss: { clearRestoredComposerDraft() }) { target in
                quoteComposerSheet(for: target)
            }
            .fullScreenCover(item: onlyOnTop({ isTopProfile(0, mine: true) }, $profileReplyComposerTarget), onDismiss: { clearRestoredComposerDraft() }) { target in
                replyComposerSheet(for: target)
            }
            .task {
                // Posts switched off: nothing of it to load
                guard postsOn else { return }
                guard let pubkey = try? KaPostsAPIClient.shared.requesterPubkey() else { return }
                let owner = WalletManager.shared.currentWallet?.publicAddress ?? ""
                // Coming back to the tab keeps the pages already scrolled in, as on the Feed:
                // page one is re-pulled only when nothing is loaded or it has gone stale.
                guard myProfileRemotePosts.isEmpty || !isMyProfileFresh else { return }
                loadGates.myProfileLoadedAt = Date()
                isLoadingMyProfilePosts = myProfileRemotePosts.isEmpty
                async let detailsFetch = try? KaPostsAPIClient.shared.fetchUserDetails(pubkey: pubkey)
                if let details = await detailsFetch {
                    // Never count yourself as your own follower. followedUser here means
                    // "requester follows user" - with both being us, true = a stale on-chain
                    // self-follow from before the no-self-follow rule. Display without it and
                    // submit a one-time unfollow to scrub it from the indexer.
                    if details.followedUser == true {
                        myFollowersCount = max(0, (details.followersCount ?? 0) - 1)
                        if !selfUnfollowScrubbed {
                            selfUnfollowScrubbed = true
                            Task {
                                _ = try? await KaPostsAPIClient.shared.submitFollow(false, followedPubkey: pubkey, expectedOwner: owner)
                                AppLog.log("[KaPosts] Submitted self-unfollow scrub")
                            }
                        }
                    } else {
                        myFollowersCount = details.followersCount
                    }
                }
                // First page of each tab; both then page endlessly on scroll.
                await loadMyProfilePosts(pubkey: pubkey, reset: true)
                await loadMyProfileReplies(pubkey: pubkey, reset: true)
                isLoadingMyProfilePosts = false
            }
            .navigationDestination(isPresented: Binding(
                get: { profileFollowListKind != nil },
                set: { if !$0 { profileFollowListKind = nil } }
            )) {
                if let kind = profileFollowListKind {
                    KaPostsFollowListView(
                        kind: kind,
                        localFollowing: followStore.following,
                        onToggleFollow: { address, pubkey in
                            toggleFollowSubmitting(address: address, pubkey: pubkey)
                        }
                    )
                    // Pushed inside the cover: the system back is the way out of this one.
                    .environment(\.kaPostsBack, nil)
                }
            }
        }
    }

    /// Full X-style profile for a tapped poster - banner, avatar, name, Follow +
    /// Chat, live follower/following counts, bio, then their on-chain feed. Mirrors
    /// myProfileSheet; engagement runs through the same handlers (mutatePost covers this feed).
    private func posterProfileSheet(for target: PosterProfileTarget, level: Int) -> some View {
        let address = target.address
        // under another one, it's drawn from what it held
        let below = level < profilesBelow.count ? profilesBelow[level] : nil
        let tab = below?.tab ?? posterProfileFeedTab
        let resolvedPubkey = below.map(\.resolvedPubkey) ?? posterProfileResolvedPubkey
        let isTop = { isTopProfile(level) }
        return NavigationStack {
            // One scroll for the whole page - see myProfileSheet's note.
            profileFeedPage(
                items: tab == .posts ? presentedProfilePosts("poster\(level)", below?.posts ?? posterProfilePosts) : (below?.replies ?? posterProfileReplies),
                isLoading: below == nil && isLoadingPosterProfile,
                emptyIcon: tab == .posts ? "square.and.pencil" : "bubble.left",
                emptyTitle: tab == .posts ? "No posts yet" : "No replies yet",
                emptyBody: nil,
                pageState: tab == .posts ? (below?.postsPage ?? posterPostsPage) : (below?.repliesPage ?? posterRepliesPage),
                onLoadMore: { if isTop() { loadMorePosterProfile(posterProfileFeedTab == .posts ? .posts : .replies) } },
                onRetryLoadMore: {
                    if posterProfileFeedTab == .posts {
                        posterPostsPage.prepareManualRetry()
                        loadMorePosterProfile(.posts)
                    } else {
                        posterRepliesPage.prepareManualRetry()
                        loadMorePosterProfile(.replies)
                    }
                },
                onRefresh: {
                    guard let pubkey = posterProfilePubkey else { return }
                    if posterProfileFeedTab == .posts {
                        await loadPosterProfilePosts(pubkey: pubkey, reset: true)
                    } else {
                        await loadPosterProfileReplies(pubkey: pubkey, reset: true)
                    }
                },
                header: {
                VStack(alignment: .leading, spacing: 0) {
                    // Through KNSBannerImageView - see the matching note on the own-profile
                    // banner for why a bare AsyncImage never loaded a KNS bannerUrl.
                    // The whole banner at the full width (its own proportions, no crop); the
                    // gradient only when there is no banner.
                    if let banner = KachatLive.profileBanner(address) {
                        // tap for the whole banner, full screen (owner, 2026-12-01)
                        Button {
                            profilePhotoPreview = ProfilePhotoPreview(address: address, isBanner: true, link: banner)
                        } label: {
                            KNSBannerImageView(bannerURLString: banner, height: 140, cornerRadius: 0, fitsWidth: true)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Banner"))
                    } else {
                        bannerFallback
                            .frame(height: 140)
                            .clipped()
                    }

                    // The avatar on its own; Follow and Chat sit under the follow counts (owner's
                    // call, 2026-11-23), so a long name never squeezes them.
                    HStack(alignment: .bottom, spacing: 8) {
                        // tap for the avatar full screen (owner, 2026-12-01)
                        Button {
                            let link = KachatNamesRegistry.shared.cachedIdentity(for: address)?.profile?.avatar
                            let avatar = KachatSocialImageResolver.shared.openedProfile(for: link, address: address)?.avatar
                            profilePhotoPreview = ProfilePhotoPreview(address: address, isBanner: false, link: avatar)
                        } label: {
                            KNSAvatarView(
                                avatarURLString: nil,
                                fallbackText: posterDisplayName(address),
                                size: 76,
                                contactAddress: address
                            )
                            .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 3))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Avatar"))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, -38)

                    VStack(alignment: .leading, spacing: 6) {
                        Text(posterDisplayName(address))
                            .font(.title3.weight(.bold))
                            .lineLimit(1)
                        HStack(spacing: 16) {
                            Button {
                                posterProfileFollowListKind = .following
                            } label: {
                                HStack(spacing: 4) {
                                    Text("\((below == nil ? posterProfileFollowing : below?.following) ?? 0)")
                                        .font(.subheadline.weight(.bold))
                                        .foregroundColor(.primary)
                                    Text("Following")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            Button {
                                posterProfileFollowListKind = .followers
                            } label: {
                                HStack(spacing: 4) {
                                    Text("\((below == nil ? posterProfileFollowers : below?.followers) ?? 0)")
                                        .font(.subheadline.weight(.bold))
                                        .foregroundColor(.primary)
                                    Text("Followers")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                        // no key yet: no list of theirs to show
                        .disabled(target.pubkey == nil && resolvedPubkey == nil)
                        // a size up from small (owner, 2026-11-24)
                        HStack(spacing: 10) {
                            if address != WalletManager.shared.currentWallet?.publicAddress {
                                Button {
                                    Haptics.impact(.light)
                                    // a handed pubkey, or one the indexer showed data for - never a guess
                                    toggleFollowSubmitting(address: address, pubkey: target.pubkey ?? resolvedPubkey)
                                } label: {
                                    Text(followStore.isFollowing(address) ? "Following" : "Follow")
                                        .font(.subheadline.weight(.bold))
                                        .padding(.horizontal, 6)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.regular)
                                .tint(followStore.isFollowing(address) ? Color.secondary.opacity(0.35) : Color.accentColor)
                                .fixedSize()
                            }
                            Button {
                                Haptics.impact(.light)
                                openInKaChat(address)
                            } label: {
                                GlassChipLabel(title: "Chat", systemImage: "bubble.left.and.bubble.right")
                            }
                            .buttonStyle(.plain)
                            .fixedSize()
                            // Tip beside Chat (owner, 2026-12-01): the tip sheet, as Tip In sets
                            if address != WalletManager.shared.currentWallet?.publicAddress {
                                Button {
                                    Haptics.impact(.light)
                                    profileTipTarget = TipTarget(address: address, tip: nil,
                                                                 asset: settingsViewModel.settings.kaPostsTipAssetInUse)
                                } label: {
                                    GlassChipLabel(title: "Tip", image: "KaspaLogo")
                                }
                                .buttonStyle(.plain)
                                .fixedSize()
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.top, 4)
                        if let bio = KachatLive.profileBio(address),
                           !bio.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            ProfileBioText(bio: bio)
                                .padding(.top, 2)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 14)

                    Divider()

                    profileFeedTabBar(selection: below == nil ? $posterProfileFeedTab : .constant(tab))
                        .padding(.top, 10)
                }
                },
                cell: { post in posterProfileCell(post) }
            )
            // Banner starts BELOW the bar rather than ignoring the top safe area: it
            // used to run under the notch and under the dot/balance/Done row,
            // leaving the profile's own chrome sitting on top of an image.
            .navigationTitle("Profile")
            .navigationBarTitleDisplayMode(.inline)
            .kaPostsStatusChrome()
            // Their Chatting Address as a QR, top right (owner, 2026-12-01)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Haptics.impact(.light)
                        profileQRAddress = address
                    } label: {
                        Image(systemName: "qrcode")
                    }
                    .accessibilityLabel(Text("Chatting Address"))
                }
            }
            .sheet(item: Binding(
                get: { !isTop() ? nil : profileQRAddress.map { PosterAddressQR(address: $0) } },
                set: { if isTop() { profileQRAddress = $0?.address } }
            )) { item in
                posterAddressQRSheet(item.address)
            }
            .fullScreenCover(item: onlyOnTop(isTop, $profilePhotoPreview)) { photoFullScreen($0) }
            // The profile's Tip and a tip on one of its posts (audit 2026-12-01-3 P1): the
            // feed's sheet can't present over this cover.
            .sheet(item: onlyOnTop(isTop, $profileTipTarget)) { target in
                tipSheet(target)
            }
            .navigationDestination(isPresented: Binding(
                get: { isTop() && posterProfileFollowListKind != nil },
                set: { if !$0, isTop() { posterProfileFollowListKind = nil } }
            )) {
                if let kind = posterProfileFollowListKind {
                    KaPostsFollowListView(
                        kind: kind,
                        localFollowing: followStore.following,
                        // the key it was opened with, or the one found for it: none at all is your own list (audit 2026-12-29)
                        targetPubkey: target.pubkey ?? resolvedPubkey,
                        onToggleFollow: { address, pubkey in
                            toggleFollowSubmitting(address: address, pubkey: pubkey)
                        }
                    )
                    // Pushed inside the cover: the system back is the way out of this one.
                    .environment(\.kaPostsBack, nil)
                }
            }
            // Comment thread for a post tapped on this profile — presented from the profile's OWN
            // NavigationStack so it stacks above the profile sheet (top-level $detailTarget can't).
            .fullScreenCover(item: threadOver(level: level, mine: false)) { profileThreadCover($0, level: level) }
            .fullScreenCover(item: onlyOnTop(isTop, $profileEngagementTarget)) { target in
                KaPostEngagementView(post: target)
                    .kaPostsSlideCover { profileEngagementTarget = nil }
            }
            // The feed's toast layer sits behind this cover, Undo included.
            .overlay(alignment: .bottom) { toastOverlay }
            // Quote tapped on a post in this profile - presented from the profile's OWN
            // NavigationStack for the same reason as the thread sheet above it.
            .fullScreenCover(item: onlyOnTop(isTop, $profileQuoteComposerTarget), onDismiss: { clearRestoredComposerDraft() }) { target in
                quoteComposerSheet(for: target)
            }
            .fullScreenCover(item: onlyOnTop(isTop, $profileReplyComposerTarget), onDismiss: { clearRestoredComposerDraft() }) { target in
                replyComposerSheet(for: target)
            }
            .task(id: target.id) {
                // back from a post opened over it: everything as it was, not a reload from the top (audit 2026-12-29)
                guard profileTarget?.id == target.id, posterProfileLoadedId != target.id else { return }
                // The previous profile's key must not outlive it: Follow falls back to this while
                // the new profile's key is looked up, and would post a follow for the wrong person.
                posterProfileResolvedPubkey = nil
                posterProfilePosts = []
                posterProfileReplies = []
                posterProfileFeedTab = .posts
                posterProfileFollowers = nil
                posterProfileFollowing = nil
                // A different profile means different cursors: bumping the epochs makes any
                // page still in flight for the previous poster discard its result.
                posterPostsPage.reset()
                posterRepliesPage.reset()
                // No pubkey handed over: the address gives the x-only key, but a K key starts with
                // 02 or 03 (about half of all users post with 03) - try both and keep the one the
                // indexer has posts or followers for (XP-034).
                var resolvedPubkey = target.pubkey
                if resolvedPubkey == nil {
                    resolvedPubkey = await Self.resolveKaPostsPubkey(address: address)
                    // another profile opened over this one meanwhile: what comes next is that one's
                    guard profileTarget?.id == target.id else { return }
                    posterProfileResolvedPubkey = resolvedPubkey
                }
                posterProfilePubkey = resolvedPubkey
                // nobody Posts knows: "No posts yet", never a spinner that stays
                guard let pubkey = resolvedPubkey else { isLoadingPosterProfile = false; return }
                isLoadingPosterProfile = true
                async let detailsFetch = try? KaPostsAPIClient.shared.fetchUserDetails(pubkey: pubkey)
                if let details = await detailsFetch, profileTarget?.id == target.id {
                    posterProfileFollowers = details.followersCount
                    posterProfileFollowing = details.followingCount
                }
                guard profileTarget?.id == target.id else { return }
                await loadPosterProfilePosts(pubkey: pubkey, reset: true)
                guard profileTarget?.id == target.id else { return }
                await loadPosterProfileReplies(pubkey: pubkey, reset: true)
                guard profileTarget?.id == target.id else { return }
                isLoadingPosterProfile = false
                // a load cut short (a post opened while it ran) starts over when the profile is back
                // (and one whose counts didn't come)
                if !Task.isCancelled, posterProfileFollowers != nil { posterProfileLoadedId = target.id }
            }
        }
    }

    struct ProfilePhotoPreview: Identifiable {
        let address: String
        let isBanner: Bool
        let link: String?
        var id: String { address + (isBanner ? "#banner" : "#avatar") }
    }

    private struct PosterAddressQR: Identifiable {
        let address: String
        var id: String { address }
    }

    /// Someone's Chatting Address from their Posts profile (owner, 2026-12-01): the QR, tap
    /// anywhere to copy, and View in Explorer.
    private func posterAddressQRSheet(_ address: String) -> some View {
        NavigationStack {
            AddressReceiveView(
                title: posterDisplayName(address),
                address: address,
                addressLabel: AppLocalization.string("Chatting Address"),
                notes: [ReceiveNotes.kaspaAndKusdt],
                icon: { KNSAvatarView(avatarURLString: nil, fallbackText: "", size: 30, contactAddress: address) }
            )
            .safeAreaInset(edge: .bottom) {
                if let url = settingsViewModel.settings.kaspaExplorer.addressURL(for: address) {
                    Button {
                        Haptics.impact(.light)
                        profileQRAddress = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { KaChatLinkRouter.openAnywhere(url) }
                    } label: {
                        Label("View in Explorer", systemImage: "safari")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .foregroundColor(.accentColor)
                            .background(Capsule().fill(.regularMaterial))
                            .overlay(Capsule().stroke(Color.accentColor.opacity(0.35), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                    .background(QRScreenStyle.background.ignoresSafeArea())
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { profileQRAddress = nil }
                }
            }
        }
    }

    /// The 1:1 chat with this poster, right here in KaChat (Chats): every KaPosts screen closes
    /// first, as for a tap on the dock copy.
    private func openInKaChat(_ address: String) {
        NotificationCenter.default.post(name: .kaPostsCloseCovers, object: nil)
        KaChatLinkRouter.openChat(address: address.lowercased())
    }

    struct TipTarget: Identifiable {
        let address: String
        /// The post being tipped; nil only for something that isn't on the network yet.
        var tip: KaPostTip? = nil
        /// Why the instant tip that opened this didn't go out, shown in the sheet.
        var failure: String? = nil
        /// What the tip is in (Tip In): nil asks Kaspa or kUSDT first.
        var asset: KaPostsTipAsset? = .kaspa
        var id: String { address }
    }

    /// Posts whose currency tip is waiting for a KAS price (`tip`).
    @MainActor private static var tipPriceWaits: Set<UUID> = []

    /// The tip sheet, the same on every surface. A tip naming a post counts on it once sent.
    private func tipSheet(_ target: TipTarget) -> some View {
        KaPostTipFlow(address: target.address, displayName: posterDisplayName(target.address), tip: target.tip,
                      initialError: target.failure, asset: target.asset, onTipped: { countTip(target.tip) })
    }

    /// Shows the tip sheet from the surface the tap came from: only the hierarchy on screen can
    /// present over it, so a tip on an open post or a profile's post showed nothing until it
    /// closed when this always set the feed's `tipTarget` (audit 2026-12-01-3 P1). Exactly one
    /// state is set, so exactly one sheet presents.
    private func presentTip(_ target: TipTarget, level: QuoteComposerLevel) {
        switch level {
        case .feed: tipTarget = target
        case .profile: profileTipTarget = target
        case .thread: threadTipTarget = target
        case .menu: menuTipTarget = target
        }
    }

    /// KaPosts "Tip" button: quick amount dialog, then a DIRECT send through
    /// ChatService.sendPayment - destination and funding follow the same Chats Payment
    /// Privacy rules as an in-chat payment (privacy pool address when available, else the
    /// poster's chatting address), and the payment bubble lands in the 1:1 chat.
    /// `level` is the surface the tap came from, which owns the tip sheet (audit 2026-12-01-3 P1).
    private func tip(_ post: DraftPost, level: QuoteComposerLevel = .feed, authorChecked: Bool = false) {
        let address = post.posterAddress
        let tipOwner = WalletManager.shared.currentWallet?.publicAddress
        guard address != tipOwner else { return }
        // A second tap while this post's instant tip is going out would send a second tip, and
        // so would one while a tip that was put off or got no answer can still land.
        guard !KaPostsTipHolds.shared.isSending(post.id) else { return }
        if let held = KaPostsTipHolds.shared.heldMessage(post.id) {
            showActionToast(held, txId: "", isFailure: true)
            return
        }
        // The author comes from the Posts indexer, which could name itself as the author of
        // someone else's post and collect its tips (K Desktop's audit). The tip goes only to
        // the key that signed the post's own transaction (`parseChainPayload` checks the
        // signature). One check at a time per post, so a second tap meanwhile sends nothing.
        if !authorChecked, let remoteId = post.remoteId, !remoteId.isEmpty {
            let postId = post.id
            guard Self.tipPriceWaits.insert(postId).inserted else { return }
            Task { @MainActor in
                var record = await KaPostChainReader.fetch(txId: remoteId)
                // One slow or failed read, or a post the REST API hasn't indexed yet, would
                // refuse the tip: read once more after a short pause (K Android 5.5.1). An author
                // that doesn't match is refused at once, with no second read.
                if record == nil {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    if WalletManager.shared.currentWallet?.publicAddress == tipOwner, KaPostsFeature.isEnabled {
                        record = await KaPostChainReader.fetch(txId: remoteId)
                    }
                }
                Self.tipPriceWaits.remove(postId)
                guard WalletManager.shared.currentWallet?.publicAddress == tipOwner,
                      KaPostsFeature.isEnabled else { return }
                guard let record, let claimed = post.posterPubkey,
                      record.authorPubkey.lowercased() == claimed.lowercased(),
                      KaPostsAPIClient.kaspaAddress(fromPubkey: record.authorPubkey) == address else {
                    AppLog.log("[KaPosts] Tip refused: the post's author couldn't be confirmed on chain")
                    instantTipFailed(AppLocalization.string("Tip didn't send. Try again in a moment."))
                    return
                }
                tip(post, level: level, authorChecked: true)
            }
            return
        }
        // A tip names the post it is for, so the post counts it (KAPOSTS_INDEXER.md 5.11).
        let target = post.remoteId.flatMap { id in post.posterPubkey.map { KaPostTip(postId: id, authorPubkey: $0) } }
        let settings = settingsViewModel.settings
        // Tip In (KaPost > Settings): kUSDT opens its send, Ask Each Time asks first. Only a
        // Kaspa tip can be instant.
        switch settings.kaPostsTipAssetInUse {
        case .kaspa: break
        case .kusdt, nil:
            presentTip(TipTarget(address: address, tip: target, asset: settings.kaPostsTipAssetInUse), level: level)
            return
        }
        // A default tip set in a currency sends what it is worth in KAS right now.
        if let fiat = settings.kaPostsDefaultTipFiat, fiat > 0 {
            let currency = settings.kaPostsDefaultTipFiatCurrency ?? settings.currency
            let fiatText = formatFiatAmount(fiat, currency: currency)
            let postId = post.id
            let send: (Double) -> Void = { price in
                // Checked conversion: a huge saved amount at a tiny price would trap `UInt64(_:)`.
                guard let sompi = KaPostsSettingsView.sompi(fiat: fiat, price: price) else {
                    presentTip(TipTarget(address: address, tip: target, failure: KaPostsSettingsView.instantTipLimitNotice), level: level)
                    return
                }
                guard sompi >= KaPostsSettingsView.instantTipMinimumSompi else {
                    instantTipTooSmall()
                    return
                }
                guard sompi <= KaPostsSettingsView.instantTipLimitSompi else {
                    presentTip(TipTarget(address: address, tip: target, failure: KaPostsSettingsView.instantTipLimitNotice), level: level)
                    return
                }
                sendDefaultTip(sompi, to: address, tip: target, postId: postId, fiatText: fiatText)
            }
            if let price = KasPriceModel.shared.freshPrice(in: currency), price > 0 {
                send(price)
                return
            }
            // No recent price (often a tip currency other than the app's, never fetched yet):
            // wait for one fetch before failing (audit 2026-11-29). One wait per post, so a
            // second tap meanwhile doesn't send a second tip.
            guard Self.tipPriceWaits.insert(postId).inserted else { return }
            Task { @MainActor in
                let price = await KasPriceModel.shared.loadFreshPrice(in: currency)
                Self.tipPriceWaits.remove(postId)
                guard let price, price > 0 else {
                    instantTipFailed(String(format: AppLocalization.string("Tip didn't send: there is no recent KAS price to turn %@ into KAS."), fiatText))
                    return
                }
                // The account may have changed during the wait: the tip was made as this one.
                guard WalletManager.shared.currentWallet?.publicAddress == tipOwner,
                      KaPostsFeature.isEnabled else { return }
                guard !KaPostsTipHolds.shared.isSending(postId) else { return }
                send(price)
            }
            return
        }
        if let amount = settings.kaPostsDefaultTipSompi, amount > 0 {
            // Instant tips skip Face ID, so they stay small: a bigger one goes through the swipe.
            guard amount >= KaPostsSettingsView.instantTipMinimumSompi else {
                instantTipTooSmall()
                return
            }
            guard amount <= KaPostsSettingsView.instantTipLimitSompi else {
                presentTip(TipTarget(address: address, tip: target, failure: KaPostsSettingsView.instantTipLimitNotice), level: level)
                return
            }
            sendDefaultTip(amount, to: address, tip: target, postId: post.id)
            return
        }
        presentTip(TipTarget(address: address, tip: target), level: level)
    }

    /// KaPosts > Settings > "Send a default tip instantly": the configured amount goes out at
    /// once, through exactly the path the tip sheet's Send uses - same contact creation, same
    /// funding source and destination rules as a payment in that person's chat. A failure
    /// shows in a toast (`instantTipFailed`), never the tip screen. `fiatText` is the
    /// currency amount the KAS was worked out from, for a tip set in a currency.
    private func sendDefaultTip(_ amountSompi: UInt64, to address: String, tip: KaPostTip?, postId: UUID, fiatText: String? = nil) {
        // Tips From (KaPosts > Settings): another address than the chatting one tips privately,
        // so the payment names no post and nothing is counted. One that can't be read must not
        // quietly become a public tip from the chatting address: the person picks instead.
        guard let source = SendSource.defaultTip() else {
            instantTipFailed(AppLocalization.string("Tip didn't send: your Tips From address can't be read right now."))
            return
        }
        let recipient: Contact
        if let existing = ContactsManager.shared.getContact(byAddress: address) {
            recipient = existing
        } else if let created = try? ContactsManager.shared.addContact(address: address, alias: "", isAutoAdded: true) {
            recipient = created
        } else {
            instantTipFailed(AppLocalization.string("Tip didn't send. Try again in a moment."))
            return
        }
        _ = ChatService.shared.getOrCreateConversation(for: recipient)
        Haptics.impact(.light)
        let name = posterDisplayName(address)
        let kas = Double(amountSompi) / 100_000_000.0
        var kasText = String(format: "%.8f", kas)
        while kasText.hasSuffix("0") { kasText.removeLast() }
        if kasText.hasSuffix(".") { kasText.removeLast() }
        let sourceIndex = source.spendingIndex
        let countsOnPost = sourceIndex == nil
        let holds = KaPostsTipHolds.shared
        // paid by the account that tapped, never one switched to while it's looked up (audit 2026-12-31)
        let owner = WalletManager.shared.currentWallet?.publicAddress
        holds.beginSending(postId)
        let startedAt = Date()
        Task {
            do {
                // A quantum-protected Tips From spends every coin, up to what one send takes; the rest would stay behind the
                // key this tip puts on chain, which only a Review says (audit 2026-12-20): an instant tip refuses instead.
                if let sourceIndex, WalletManager.isQuantumIndex(sourceIndex),
                   let from = WalletManager.shared.spendingAddress(at: sourceIndex),
                   let listed = try? await NodePoolService.shared.getUtxosByAddresses([from]) {
                    let vds = await NodePoolService.shared.currentVirtualDaaScore()
                    let left = ChatService.quantumSendSet(listed.filter { $0.blockDaaScore > 0 }, virtualDaaScore: vds).leftBehind
                    if left > 0 {
                        holds.finish(postId)
                        let why = String(format: AppLocalization.string("This address holds more coins than one transaction can spend: %lld stay behind the key this send puts on chain. Send them on in another transaction right after."), left)
                        instantTipFailed(String(format: AppLocalization.string("Tip didn't send: %@"), why))
                        return
                    }
                }
                let txId = try await ChatService.shared.sendPayment(
                    to: recipient, amountSompi: amountSompi, extraFeeSompi: 0,
                    sourceSpendingIndex: sourceIndex, tip: countsOnPost ? tip : nil, owner: owner
                )
                guard let txId else {
                    // Put off until the coins confirm: the retry timer sends it. Not sent yet, so
                    // not counted, and no amount screen, which would invite a second tip. Held
                    // until that payment goes out or fails (ChatService gives up after 30 minutes).
                    holds.holdDeferred(postId, contactAddress: recipient.address, since: startedAt,
                                       message: SendDeferredError.message)
                    showActionToast(SendDeferredError.message, txId: "")
                    return
                }
                holds.finish(postId)
                Haptics.success()
                if countsOnPost { countTip(tip) }
                let amountText = fiatText.map { "\(kasText) \(KaspaUnit.symbol) (\($0))" } ?? "\(kasText) \(KaspaUnit.symbol)"
                showActionToast(String(format: AppLocalization.string(countsOnPost ? "Tipped %@ to %@" : "Tipped %@ to %@ privately"),
                                       amountText, name), txId: txId)
            } catch is SendOutcomeUnknownError {
                // It may have gone through: no amount screen, which would invite a second tip.
                AppLog.log("[KaPosts] Instant tip outcome unknown")
                holds.hold(postId, message: SendOutcomeUnknownError.message)
                showActionToast(SendOutcomeUnknownError.message, txId: "")
            } catch {
                holds.finish(postId)
                AppLog.log("[KaPosts] Instant tip failed: %@", error.localizedDescription)
                instantTipFailed(String(format: AppLocalization.string("Tip didn't send: %@"),
                                        UserFacingError.message(for: error)))
            }
        }
    }

    /// An instant (default) tip that didn't go out says why in a toast, on the post: the tip
    /// screen, whose From and amount steps the default already settled, stays shut.
    private func instantTipFailed(_ message: String) {
        Haptics.error()
        showActionToast(message, txId: "", isFailure: true)
    }

    /// The default tip is under what the network takes (`instantTipMinimumSompi`), say from an
    /// older build that saved any amount.
    private func instantTipTooSmall() {
        instantTipFailed(String(format: AppLocalization.string("Tip didn't send: the smallest tip the network takes is %@. Change your default tip in Settings > Chats & Posts > Tipping."),
                                KaPostsSettingsView.instantTipMinimumText))
    }

    /// A tip just sent counts on its post at once; the indexer's own count takes over on the
    /// next refresh.
    private func countTip(_ tip: KaPostTip?) {
        guard let postId = tip?.postId else { return }
        mutatePost(id: Self.stableId(forTxId: postId)) { $0.tips += 1 }
    }

    /// Posts / Replies on a profile: the app's cycle button, fading to the other page exactly as
    /// KaPost's feed button does (owner, 2026-11-24). No sideways swipe.
    private func profileFeedTabBar(selection: Binding<ProfileFeedTab>) -> some View {
        HStack {
            CycleCapsuleButton(options: ProfileFeedTab.allCases, selection: selection,
                               title: { $0.rawValue }, hint: "Switches to the next page", isGlass: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    /// One page of a profile pager (Posts or Replies): its own ScrollView + LazyVStack with the
    /// standard trigger-row prefetch and load-more footer. The pager keeps both pages alive, so
    /// each tab's scroll position survives swiping between them.
    private func profileFeedPage<Header: View, Cell: View>(
        /// false: only the header (Profile with Posts switched off)
        showsFeed: Bool = true,
        items: [DraftPost],
        isLoading: Bool,
        emptyIcon: String,
        emptyTitle: String,
        emptyBody: String?,
        pageState: KaPostsPageState,
        onLoadMore: @escaping () -> Void,
        onRetryLoadMore: @escaping () -> Void,
        onRefresh: @escaping () async -> Void,
        /// Scrolls WITH the feed rather than sitting above it - a profile's banner, bio and tab
        /// bar are page content, and pinning them cost most of a phone screen while reading.
        @ViewBuilder header: @escaping () -> Header = { EmptyView() },
        @ViewBuilder cell: @escaping (DraftPost) -> Cell
    ) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                header()
                if !showsFeed {
                    EmptyView()
                } else if items.isEmpty, isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                } else if items.isEmpty, let failure = pageState.errorMessage {
                    // a failed first page isn't "No posts yet" (audit 2026-12-10-5 M9)
                    KaPostsLoadFailedView(message: failure) {
                        Task { await onRefresh() }
                    }
                    .padding(.vertical, 40)
                } else if items.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: emptyIcon)
                            .font(.scaled(size: 40))
                            .foregroundColor(.secondary)
                        Text(LocalizedStringKey(emptyTitle))
                            .font(.headline)
                        if let emptyBody {
                            Text(LocalizedStringKey(emptyBody))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                } else {
                    let triggerId = kaPostsPrefetchTriggerId(items)
                    ForEach(items) { post in
                        cell(post)
                            .onAppear {
                                guard post.id == triggerId else { return }
                                onLoadMore()
                            }
                        Divider()
                            .padding(.leading, 68)
                    }
                    KaPostsLoadMoreFooter(state: pageState, onLoadMore: onRetryLoadMore)
                }
            }
        }
        .refreshable { await onRefresh() }
    }

    /// The resolved KNS avatar for a post's QUOTED author, passed into the cell so the cell
    /// never has to observe KNSService itself (see KaPostCellView's observation notes).
    private func quotedAvatarURL(_ post: DraftPost) -> String? {
        guard let quoted = post.quoted, !quoted.posterAddress.isEmpty else { return nil }
        return nil
    }

    /// Who a reply answers, for "Replying to" on a reply shown outside its conversation (a
    /// profile's Replies, Bookmarks). The parent's author: known for this session's replies,
    /// else the parent's own post when it's loaded (`ReplyParentAuthors`, remembered, so a row
    /// redrawn while scrolling doesn't search again). That names the poster for their own thread
    /// reply (audit 2026-11-25 L5): K leaves the signer out of a reply's signed mentions, so for
    /// a thread reply the first mention was someone else, or none. With the parent not loaded,
    /// the first signed mention other than the poster, which K writes as the parent's author.
    /// Nil for a post.
    private func replyingToLabel(for post: DraftPost) -> String? {
        guard let parentId = post.parentRemoteId else { return nil }
        if let pubkey = post.parentPosterPubkey,
           let address = KaPostsAPIClient.kaspaAddress(fromPubkey: pubkey) {
            return posterDisplayName(address)
        }
        if let author = replyParentAuthors.author(of: parentId, find: { findPost(byRemoteId: $0) }) {
            return posterDisplayName(author)
        }
        for pubkey in post.mentionedPubkeys {
            guard let address = KaPostsAPIClient.kaspaAddress(fromPubkey: pubkey),
                  address != post.posterAddress else { continue }
            return posterDisplayName(address)
        }
        return nil
    }

    /// Parent post id -> its author's address, for "Replying to". A miss is asked again after
    /// 15 seconds, not on every redraw: the search walks every loaded list and its replies, and
    /// the parent may load later (a profile's Posts page, an opened thread). A plain box, so
    /// writing it while a row is drawn starts no new pass.
    private final class ReplyParentAuthors {
        private var known: [String: String] = [:]
        private var missedAt: [String: Date] = [:]

        func author(of parentId: String, find: (String) -> DraftPost?) -> String? {
            if let author = known[parentId] { return author }
            let now = Date()
            if let missed = missedAt[parentId], now.timeIntervalSince(missed) < 15 { return nil }
            guard let parent = find(parentId), !parent.posterAddress.isEmpty else {
                missedAt[parentId] = now
                return nil
            }
            known[parentId] = parent.posterAddress
            missedAt[parentId] = nil
            return parent.posterAddress
        }
    }
    @State private var replyParentAuthors = ReplyParentAuthors()

    /// Cell wiring shared by both of MY profile's pager pages.
    private func myProfileCell(_ post: DraftPost) -> some View {
        let posterName = posterDisplayName(post.posterAddress)
        return KaPostCellView(
            post: post,
            displayName: posterName,
            avatarURLString: nil,
            isFollowing: followStore.isFollowing(post.posterAddress),
            commentCount: commentCount(of: post),
            replyingTo: replyingToLabel(for: post),
            repostLine: repostLine(for: post),
            quotedDisplayName: post.quoted.map { posterDisplayName($0.posterAddress) },
            quotedAvatarURLString: quotedAvatarURL(post),
            // Was nil, which made every post and reply on your OWN profile the one place you
            // could not open its thread - tapping did nothing while the same card is fully
            // interactive on the feed and on other people's profiles.
            onComment: { if canReply(to: post) { profileReplyComposerTarget = post } },
            onOpenThread: { openProfileDetail(post) },
            onMute: { moderationStore.mute(post.posterAddress) },
            onBlock: { moderationStore.block(post.posterAddress) },
            onBookmark: { toggleBookmark(post) },
            onRetry: { retryPost(post) },
            onViewEngagement: { kaPostsPresent { engagementTarget = post } },
            onFollowToggle: { toggleFollowSubmitting(address: post.posterAddress, pubkey: post.posterPubkey) },
            onOpenProfile: { openRepostedAuthor(post) },
            onTip: { tip(post) },
            onLike: { toggleLike(post) },
            onDislike: { toggleDislike(post) },
            onRepost: { handleRepostTap(post) },
            // My-profile cell: inside the side-menu sheet the composer presents from that sheet;
            // on the Profile tab (rootMode .myProfile) the profile is the root, where only the
            // profile-level composer is attached (the menu one never showed, so Quote did nothing).
            onRepostAction: { handleRepostAction(post, $0, level: rootMode == .myProfile ? .profile : .menu) },
            onOpenQuoted: { txId in Task { await openSharedPost(txId: txId) } },
            onEdit: { editPost(post, newText: $0) },
                            onDelete: { deletePost(post) },
                            onPollVote: { votePoll(post, option: $0) }
        )
        .equatable()
    }

    /// The picture or name on a repost shown on a profile: its author, who isn't whose profile this is (audit 2026-12-28: nothing).
    private func openRepostedAuthor(_ post: DraftPost) {
        guard post.repostedBy != nil else { return }
        let author = post.posterAddress.lowercased()
        if author == WalletManager.shared.currentWallet?.publicAddress.lowercased() {
            if rootMode != .myProfile || profileTarget != nil { KaPostsDeepLink.openProfile(address: post.posterAddress) }
            return
        }
        guard author != profileTarget?.address.lowercased() else { return }
        openPosterProfile(address: post.posterAddress, pubkey: post.posterPubkey)
    }

    /// Cell wiring shared by both of a tapped POSTER profile's pager pages.
    private func posterProfileCell(_ post: DraftPost) -> some View {
        let posterName = posterDisplayName(post.posterAddress)
        return KaPostCellView(
            post: post,
            displayName: posterName,
            avatarURLString: nil,
            isFollowing: followStore.isFollowing(post.posterAddress),
            commentCount: commentCount(of: post),
            replyingTo: replyingToLabel(for: post),
            repostLine: repostLine(for: post),
            quotedDisplayName: post.quoted.map { posterDisplayName($0.posterAddress) },
            quotedAvatarURLString: quotedAvatarURL(post),
            onComment: { if canReply(to: post) { profileReplyComposerTarget = post } },
            onOpenThread: { openProfileDetail(post) },
            onMute: { moderationStore.mute(post.posterAddress) },
            onBlock: { moderationStore.block(post.posterAddress) },
            onBookmark: { toggleBookmark(post) },
            onRetry: nil,
            onViewEngagement: { kaPostsPresent { profileEngagementTarget = post } },
            onFollowToggle: { toggleFollowSubmitting(address: post.posterAddress, pubkey: post.posterPubkey) },
            onOpenProfile: { openRepostedAuthor(post) },
            onTip: { tip(post, level: .profile) },
            onLike: { toggleLike(post) },
            onDislike: { toggleDislike(post) },
            onRepost: { handleRepostTap(post) },
            // Poster profile is itself a sheet presented by feedLayer, so feedLayer cannot
            // put the composer up on top of it - it presents from the profile instead.
            onRepostAction: { handleRepostAction(post, $0, level: .profile) },
            onOpenQuoted: { txId in Task { await openSharedPost(txId: txId) } },
            onPollVote: { votePoll(post, option: $0) }
        )
        .equatable()
    }

    private var bannerFallback: some View {
        LinearGradient(
            colors: [Color.accentColor.opacity(0.55), Color.accentColor.opacity(0.15)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    // MARK: - Muted / Blocked (side menu)

    // MARK: - Bookmarks (side menu)

    /// Saved drafts, newest first. Tapping one reopens it in the composer; swiping deletes it.
    // MARK: - Polls

    /// Votes in a poll behind the same 5s undo as every other action; the vote is one
    /// transaction (KAPOSTS_INDEXER.md §5.9), and the card takes the new numbers at once.
    private func votePoll(_ post: DraftPost, option: Int) {
        guard let poll = post.poll, !poll.isClosed, let remoteId = post.remoteId,
              option < poll.options.count else { return }
        let holds = KaPostsActionHolds.shared
        guard !holds.isPollVoting(remoteId) else { return }
        let key = "pollvote:\(post.id)"
        let owner = WalletManager.shared.currentWallet?.publicAddress ?? ""
        showUndoToast(key: key, postId: post.id, label: "Voting")
        // Every copy of the poll, by its id on chain: one you posted this session shows the feed copy's numbers
        // (`computePosts`), so a vote marked on its own card alone didn't show.
        let showVote = {
            mutatePosts(remoteId: remoteId) { target in
                // one the feed brought with this vote already in it isn't counted twice
                guard var current = target.poll, current.myVote != option else { return }
                // Counts come from the indexer: never trust them to be in range.
                if let previous = current.myVote, previous >= 0, previous < current.counts.count {
                    current.counts[previous] = max(0, current.counts[previous] - 1)
                }
                if option >= 0, option < current.counts.count {
                    current.counts[option] = KaPostPoll.clampedCount(current.counts[option] + 1)
                }
                current.myVote = option
                target.poll = current
            }
        }
        scheduler.schedule(key: key) {
            clearUndoToast(key: key)
            // another copy of this poll was voted on during the countdown, and that vote is going out
            guard !holds.isPollVoting(remoteId) else { return }
            holds.beginPollVote(remoteId)
            Task {
                defer { holds.endPollVote(remoteId) }
                do {
                    let txId = try await KaPostsAPIClient.shared.submitPollVote(pollId: remoteId, optionIndex: option, expectedOwner: owner)
                    showVote()
                    showActionToast(AppLocalization.string("Vote posted to the network"), txId: txId)
                } catch {
                    // The card only moves once the vote has gone out, so there's nothing to undo.
                    AppLog.log("[KaPosts] Poll vote failed: %@", error.localizedDescription)
                    // it may have gone out: shown, as a like is, or the live buttons ask for a second one
                    guard !(error is SendOutcomeUnknownError) else { return showVote() }
                    showActionToast(Self.failureText(AppLocalization.string("Couldn't post your vote"), error), txId: "", isFailure: true)
                }
            }
        }
    }

    /// Posts a poll: the question is the post, the options and closing time ride with it.
    /// Same optimistic card and 5s undo as a plain post.
    private func schedulePoll(question: String, options: [String], closesAt: Date) {
        let myAddress = WalletManager.shared.currentWallet?.publicAddress ?? ""
        var newPost = DraftPost(text: question, timestamp: Date(), posterAddress: myAddress)
        newPost.posterPubkey = try? KaPostsAPIClient.shared.requesterPubkey()
        newPost.deliveryStatus = .pending
        newPost.poll = KaPostPoll(options: options, counts: Array(repeating: 0, count: options.count), closesAt: closesAt, myVote: nil,
                                  length: closesAt.timeIntervalSince(newPost.timestamp))
        let localId = newPost.id
        posts.insert(newPost, at: 0)
        // A draft has no poll, so the options are kept as lines of its text.
        heldPosts.hold(localId, text: ([question] + options.map { "- \($0)" }).joined(separator: "\n"))
        let key = "poll:\(localId)"
        showUndoToast(key: key, postId: localId, label: "Posting poll", draftText: question, pollOptions: options)
        scheduler.schedule(key: key) {
            clearUndoToast(key: key)
            Task {
                do {
                    let txId = try await KaPostsAPIClient.shared.submitPoll(
                        question: question, options: options, closesAt: closesAt,
                        mentionedPubkeys: await Self.mentionedPubkeys(in: question), expectedOwner: myAddress
                    )
                    heldPosts.release(localId)
                    mutatePost(id: localId) {
                        $0.remoteId = txId
                        $0.deliveryStatus = .sent
                    }
                } catch {
                    failPost(localId, text: question, error: error)
                    AppLog.log("[KaPosts] Poll submit failed: %@", error.localizedDescription)
                }
            }
        }
    }

    // MARK: - Scheduled posts

    /// Signs the post now and hands it to the indexer for `date` (§5.10); if the indexer
    /// cannot be reached the phone keeps it and sends it itself once the time has passed.
    private func scheduleDelayedPost(text: String, at date: Date, draftId: UUID? = nil) {
        // The account it's scheduled as: the mention lookup waits on the network, and an account
        // switched meanwhile must not sign it (audit 2026-11-29).
        let owner = WalletManager.shared.currentWallet?.publicAddress
        // in Drafts until it's scheduled: a failure, or K closing meanwhile, loses nothing (audit 2026-12-31-2 M3)
        let kept = draftId ?? draftStore.save(text: text, threadSegments: [], quotedRemoteId: nil)?.id
        // an opened draft still has its words from before they were changed in the composer
        let isChanged = draftId.map { id in
            draftStore.drafts.first { $0.id == id }?.text.trimmingCharacters(in: .whitespacesAndNewlines)
                != text.trimmingCharacters(in: .whitespacesAndNewlines)
        } ?? false
        Task {
            do {
                guard let owner else { throw KaPostsAPIClient.KaPostsAPIError.missingWallet }
                let mentions = await Self.mentionedPubkeys(in: text)
                let built = try await KaPostsAPIClient.shared.buildScheduledPost(text: text, mentionedPubkeys: mentions, expectedOwner: owner)
                // Filed under the account that signed it (`add` files under the current one).
                try KaPostsAPIClient.checkOwner(owner)
                guard let entry = await scheduledStore.add(built, text: text, notBefore: date) else {
                    throw KaPostsAPIClient.KaPostsAPIError.postsOff
                }
                if let kept { draftStore.delete(kept) }
                let when = DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short)
                // No explorer link: the transaction is not on chain until its time comes.
                showActionToast(String(format: AppLocalization.string(entry.onServer ? "Scheduled for %@" : "Scheduled for %@ - sends from this phone"), when), txId: "")
            } catch {
                AppLog.log("[KaPosts] Scheduling failed: %@", error.localizedDescription)
                var message = Self.failureText(AppLocalization.string("Couldn't schedule"), error)
                if isChanged, let owner {
                    _ = draftStore.saveRescued(text: text, forWallet: owner)
                }
                if kept != nil { message += "\n" + AppLocalization.string("Your text is in Drafts.") }
                showActionToast(message, txId: "", isFailure: true)
            }
        }
    }

    /// How close to its time a scheduled post can still be edited: the indexer sends it on its
    /// next minute tick, so a later edit could lose to the original.
    private static let scheduledEditMargin: TimeInterval = 120

    /// `now` is the Scheduled list's minute tick, so the pencil goes at the cutoff (audit
    /// 2026-12-01 M5).
    private func canEditScheduled(_ entry: KaPostScheduledEntry, now: Date = Date()) -> Bool {
        // On the indexer's clock when it runs ahead of the phone's (audit 2026-12-01-2 L15).
        entry.status == .scheduled
            && entry.notBefore.timeIntervalSince(KaPostsAPIClient.shared.indexerAwareNow(now)) > Self.scheduledEditMargin
            && !scheduledStore.editing.contains(entry.id)
    }

    /// Saves an edited scheduled post: a new version signed on the original's own coins (so the
    /// two can never both go out), the original cancelled, then the new one scheduled. If the
    /// original can't be cancelled it stays as it was; if the new one can't be scheduled after
    /// that, its text is kept as a draft of the account it belonged to.
    ///
    /// Audit 2026-12-01 M5: the original is held busy for the whole edit (no submit, cancel,
    /// remove or second edit meanwhile); the store reads it afresh and checks the margin again
    /// right before the cancel, and treats NOT_FOUND for one the indexer held as "maybe sent".
    /// H1: the new version's id is one no earlier version had, and the list of them goes on.
    private func saveScheduledEdit(_ entry: KaPostScheduledEntry, text: String, at date: Date) {
        guard text != entry.text || date != entry.notBefore else { return }
        let owner = WalletManager.shared.currentWallet?.publicAddress
        // Every refusal keeps the edited words in the owner's Drafts and says so (audit
        // 2026-12-01-2 L12): the composer has closed, so they'd be gone otherwise.
        func refuse(_ message: String) {
            guard text != entry.text, let owner, draftStore.saveRescued(text: text, forWallet: owner) else {
                scheduledCancelError = message
                return
            }
            let kept = owner == WalletManager.shared.currentWallet?.publicAddress
                ? AppLocalization.string("Your changes are saved in Drafts.")
                : AppLocalization.string("Your changes are saved in that account's Drafts.")
            scheduledCancelError = message + " " + kept
        }
        // Everything is said on the Scheduled screen's own alert: the feed's toasts sit behind
        // its sheet.
        guard scheduledStore.beginEditing(entry.id) else {
            refuse(AppLocalization.string("This post is busy right now. Try again in a moment."))
            return
        }
        Task {
            defer { scheduledStore.endEditing(entry.id) }
            var cancelled = false
            do {
                guard let owner else { throw KaPostsAPIClient.KaPostsAPIError.missingWallet }
                guard KaPostsFeature.isEnabled else { throw KaPostsAPIClient.KaPostsAPIError.postsOff }
                // The stored copy: it carries every earlier version's id.
                guard let current = scheduledStore.entries.first(where: { $0.id == entry.id }),
                      current.status == .scheduled else {
                    refuse(AppLocalization.string("This post changed while you were editing it, so your changes weren't saved."))
                    return
                }
                guard current.notBefore.timeIntervalSince(KaPostsAPIClient.shared.indexerAwareNow()) > Self.scheduledEditMargin else {
                    refuse(AppLocalization.string("This post is about to go out, so it can't be edited."))
                    return
                }
                let mentions = await Self.mentionedPubkeys(in: text)
                // Built (and its mass checked) before anything is cancelled.
                let built = try await KaPostsAPIClient.shared.buildScheduledPost(
                    text: text, mentionedPubkeys: mentions, expectedOwner: owner,
                    reusing: current.spentOutpoints, avoidingIds: current.allIds
                )
                try KaPostsAPIClient.checkOwner(owner)
                let previousIds: [String]
                switch await scheduledStore.cancelForEdit(entry.id, margin: Self.scheduledEditMargin) {
                case .refused(let message):
                    refuse(message)
                    return
                case .cancelled(let original):
                    previousIds = (original.previousIds ?? []) + [original.id]
                }
                cancelled = true
                try KaPostsAPIClient.checkOwner(owner)
                guard let added = await scheduledStore.add(built, text: text, notBefore: date, previousIds: previousIds) else {
                    throw KaPostsAPIClient.KaPostsAPIError.postsOff
                }
                if !added.onServer {
                    let when = DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short)
                    scheduledCancelError = String(format: AppLocalization.string("Scheduled for %@ - sends from this phone"), when)
                }
            } catch {
                AppLog.log("[KaPosts] Editing a scheduled post failed: %@", error.localizedDescription)
                if cancelled {
                    // The original is gone and the new version isn't scheduled: keep the words,
                    // under the account the post belonged to.
                    let current = WalletManager.shared.currentWallet?.publicAddress
                    if let owner, draftStore.saveRescued(text: text, forWallet: owner) {
                        scheduledCancelError = owner == current
                            ? AppLocalization.string("Couldn't schedule the edited post. It's saved in Drafts.")
                            : AppLocalization.string("The account changed, so the edited post wasn't scheduled. It's saved in that account's Drafts.")
                    } else {
                        scheduledCancelError = Self.failureText(AppLocalization.string("Couldn't save the changes"), error)
                    }
                } else {
                    refuse(Self.failureText(AppLocalization.string("Couldn't save the changes"), error))
                }
            }
        }
    }

    private var scheduledPage: some View {
        Group {
            KaPostsObserving(scheduledStore) {
            Group {
                if scheduledStore.entries.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "clock")
                            .font(.scaled(size: 40))
                            .foregroundColor(.secondary)
                        Text("No scheduled posts")
                            .font(.headline)
                        Text("Write a post, tap Schedule in the composer and pick a time. It is signed now and goes out then.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 40)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // Redrawn each minute, so the pencil and the tap go at the edit cutoff
                    // (audit 2026-12-01 M5).
                    TimelineView(.everyMinute) { timeline in
                    List {
                        ForEach(scheduledStore.entries) { entry in
                            let editable = canEditScheduled(entry, now: timeline.date)
                            let saving = scheduledStore.editing.contains(entry.id)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(entry.text)
                                    .font(.subheadline)
                                    .lineLimit(3)
                                HStack(spacing: 6) {
                                    Image(systemName: scheduledIcon(entry))
                                        .font(.caption)
                                    Text(scheduledLine(entry))
                                        .font(.caption)
                                    if saving {
                                        Spacer(minLength: 8)
                                        ProgressView()
                                            .controlSize(.mini)
                                    } else if editable {
                                        Spacer(minLength: 8)
                                        Image(systemName: "pencil")
                                            .font(.caption)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .foregroundColor(scheduledTint(entry))
                                // A cancel the indexer made says so too (audit 2026-12-01-2 M5).
                                if let error = entry.error, entry.status == .failed || entry.status == .cancelled {
                                    Text(error)
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if canEditScheduled(entry) { editingScheduledEntry = entry }
                            }
                            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                if editable {
                                    Button {
                                        editingScheduledEntry = entry
                                    } label: {
                                        Label("Edit", systemImage: "pencil")
                                    }
                                    .tint(.accentColor)
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                // Nothing while its edit is being saved (audit 2026-12-01 M5).
                                if saving {
                                    EmptyView()
                                } else if entry.status == .scheduled {
                                    Button(role: .destructive) {
                                        Task { scheduledCancelError = await scheduledStore.cancel(entry) }
                                    } label: {
                                        Label("Cancel", systemImage: "xmark")
                                    }
                                } else {
                                    Button(role: .destructive) {
                                        scheduledStore.remove(entry)
                                    } label: {
                                        Label("Remove", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .refreshable {
                        await scheduledStore.sendDueLocally()
                        await scheduledStore.refreshFromServer()
                    }
                    }
                }
            }
            }
            .fullScreenCover(item: $editingScheduledEntry) { entry in
                KaPostComposerView(
                    onPost: { _ in },
                    onSchedulePost: { text, date in
                        saveScheduledEdit(entry, text: text, at: date)
                    },
                    editingScheduled: true,
                    initialScheduledAt: entry.notBefore,
                    initialText: entry.text
                )
            }
            .panelNotice("Posts", $scheduledCancelError)  // the app's panel (audit 2026-12-10-6 UI4)
            .task {
                await scheduledStore.sendDueLocally()
                await scheduledStore.refreshFromServer()
            }
        }
    }

    private func scheduledIcon(_ entry: KaPostScheduledEntry) -> String {
        switch entry.status {
        case .scheduled: return entry.onServer ? "clock" : "iphone"
        case .submitted: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        case .cancelled: return "xmark.circle"
        }
    }

    private func scheduledTint(_ entry: KaPostScheduledEntry) -> Color {
        switch entry.status {
        case .scheduled: return .accentColor
        case .submitted: return .green
        case .failed: return .red
        case .cancelled: return .secondary
        }
    }

    /// Shown with `Text(String)`, so each line is looked up here (audit 2026-11-24 #31).
    private func scheduledLine(_ entry: KaPostScheduledEntry) -> String {
        let when = DateFormatter.localizedString(from: entry.notBefore, dateStyle: .medium, timeStyle: .short)
        func localized(_ key: String, _ value: String) -> String {
            String(format: AppLocalization.string(key), locale: AppLocalization.locale, value)
        }
        switch entry.status {
        case .scheduled:
            // Past its time and not out yet: on its way as soon as the network answers.
            if entry.notBefore <= Date() { return AppLocalization.string("Sending as soon as the network answers") }
            return entry.onServer
                ? localized("Goes out %@", when)
                : localized("Goes out %@ - from this phone, so open K around then", when)
        case .submitted:
            return localized("Posted %@", entry.submittedAt.map { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short) } ?? when)
        case .failed: return localized("Failed to post at %@", when)
        case .cancelled: return AppLocalization.string("Cancelled")
        }
    }

    private var draftsPage: some View {
        Group {
            KaPostsObserving(draftStore) {
            Group {
                if draftStore.drafts.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "square.and.pencil")
                            .font(.scaled(size: 40))
                            .foregroundColor(.secondary)
                        Text("No drafts")
                            .font(.headline)
                        Text("Close the composer with something written and you'll be offered a draft.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 40)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(draftStore.drafts) { draft in
                            Button {
                                editingDraft = draft
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(draft.preview)
                                        .font(.subheadline)
                                        .foregroundColor(.primary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    HStack(spacing: 6) {
                                        Text(draft.savedAt, style: .relative)
                                        if draft.segmentCount > 1 {
                                            Text("· \(draft.segmentCount) posts")
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                }
                                // the whole row opens it, not only its words (2026-12-28)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .onDelete { offsets in
                            for index in offsets { draftStore.delete(draftStore.drafts[index].id) }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            }
            // Presented from this sheet's own stack, like the profile's thread sheet - a
            // top-level presenter cannot open while this one is on screen.
            .fullScreenCover(item: $editingDraft) { draft in
                draftComposer(for: draft)
            }
            .onAppear { draftStore.reloadForCurrentWallet() }
        }
    }

    private var bookmarksPage: some View {
        let bookmarkedPosts = self.bookmarkedPosts
        return Group {
            Group {
                if bookmarkedPosts.isEmpty && isLoadingBookmarks {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if bookmarkedPosts.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "bookmark")
                            .font(.scaled(size: 44))
                            .foregroundColor(.secondary)
                        Text("No bookmarks yet")
                            .font(.headline)
                        Text("Tap the bookmark on any post to save it here.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 40)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(bookmarkedPosts) { post in
                                let posterName = posterDisplayName(post.posterAddress)
                                KaPostCellView(
                                    post: post,
                                    displayName: posterName,
                                    avatarURLString: nil,
                                    isFollowing: followStore.isFollowing(post.posterAddress),
                                    commentCount: commentCount(of: post),
                                    replyingTo: replyingToLabel(for: post),
                                    quotedDisplayName: post.quoted.map { posterDisplayName($0.posterAddress) },
                                    quotedAvatarURLString: quotedAvatarURL(post),
                                    // Bookmarks can reply; it has no thread surface of its own in
                                    // the side-menu sheet, so the card tap stays inert as before.
                                    onComment: { if canReply(to: post) { menuReplyComposerTarget = post } },
                                    onMute: { moderationStore.mute(post.posterAddress) },
                                    onBlock: { moderationStore.block(post.posterAddress) },
                                    onBookmark: { toggleBookmark(post) },
                                    onRetry: { retryPost(post) },
                                    onViewEngagement: { kaPostsPresent { menuEngagementTarget = post } },
                                    onFollowToggle: { toggleFollowSubmitting(address: post.posterAddress, pubkey: post.posterPubkey) },
                                    onOpenProfile: {},
                                    onTip: { tip(post, level: .menu) },
                            onLike: { toggleLike(post) },
                                    onDislike: { toggleDislike(post) },
                                    onRepost: { handleRepostTap(post) },
                                    // Bookmarks lives inside the side-menu sheet - same rule.
                                    onRepostAction: { handleRepostAction(post, $0, level: .menu) },
                                    // the thread's cover is the feed's: Bookmarks closes first
                                    onOpenQuoted: { txId in
                                        menuSheet = nil
                                        Task {
                                            try? await Task.sleep(nanoseconds: 450_000_000)
                                            await openSharedPost(txId: txId)
                                        }
                                    },
                                    onEdit: { editPost(post, newText: $0) },
                            onDelete: { deletePost(post) },
                            onPollVote: { votePoll(post, option: $0) }
                                )
                                .equatable()
                                Divider()
                                    .padding(.leading, 68)
                            }
                        }
                    }
                }
            }
            .task { await loadMissingBookmarks() }
            // The feed's toast layer sits behind this cover, Undo included.
            .overlay(alignment: .bottom) { toastOverlay }
        }
    }

    // MARK: - Post detail (X-style thread: post on top, comments below, reply bar at bottom)

    @ViewBuilder
    /// `level`: the profile it was opened from (`profilesBelow`); nil over the feed.
    private func postDetailSheet(postId: UUID, level: Int? = nil) -> some View {
        NavigationStack {
            if let post = findPost(id: postId) {
                VStack(spacing: 0) {
                    ScrollViewReader { scrollProxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            // X-style upward context: the chain this post hangs off, oldest
                            // first, each one tappable to jump straight to that level. Replaces
                            // the single "Replying to X" link, which only ever showed one step
                            // and left you tapping Back repeatedly to climb a deep thread.
                            //
                            // Full post cells, not summaries. The two-line rungs this replaces
                            // read as a separate block of older content stapled above the thread,
                            // and they could not be liked, reposted or replied to - the parents
                            // are posts, so they behave like posts, and the whole screen reads as
                            // one feed. Long ones truncate so the post you actually opened still
                            // owns the screen.
                            // Not a muted or blocked person's posts: the reply lists already
                            // leave them out, and the chain above put them back.
                            ForEach(ancestorChain(for: post, level: level).filter { !moderationStore.isHidden($0.posterAddress) }) { ancestor in
                                threadCell(ancestor, truncates: true, onOpen: { jumpToAncestor(ancestor) })
                                    // X's thread line, and no divider: a rule between two posts
                                    // separates them, while the line running down the avatar
                                    // column from one into the next is what makes the chain read
                                    // as one conversation. Drawn BEHIND the cell rather than
                                    // beside it, so the post keeps the same full width as every
                                    // other cell. The geometry follows the cell's own: 16pt
                                    // leading plus a 40pt avatar puts its centre at 36, and 12pt
                                    // top padding plus that avatar ends it at 52. It runs 12pt
                                    // past the cell's bottom, the next cell's top padding, so it
                                    // meets the next avatar instead of stopping short of it
                                    // (cells are see-through, so it shows there).
                                    .background(alignment: .topLeading) {
                                        RoundedRectangle(cornerRadius: 1)
                                            .fill(Color.secondary.opacity(0.3))
                                            .frame(width: 2)
                                            .padding(.leading, 35)
                                            .padding(.top, 52)
                                            .padding(.bottom, -12)
                                    }
                            }
                            threadCell(post, isRoot: true)
                            Divider()

                            // X-style thread reading: the author's own continuation renders as
                            // a connected, ordered section right under the root - separate from
                            // other people's comments below.
                            // The poster's own continuation, as X draws it (owner, 2026-11-25):
                            // their posts one under another, joined by the line down the avatar
                            // column, no header. Everyone else's replies follow below.
                            if let chain = threadChains[post.id], !chain.isEmpty {
                                ForEach(Array(chain.enumerated()), id: \.element.id) { index, segment in
                                    threadCell(segment)
                                        .background(alignment: .topLeading) {
                                            if index < chain.count - 1 {
                                                // down to the next segment's avatar, as above
                                                RoundedRectangle(cornerRadius: 1)
                                                    .fill(Color.secondary.opacity(0.3))
                                                    .frame(width: 2)
                                                    .padding(.leading, 35)
                                                    .padding(.top, 52)
                                                    .padding(.bottom, -12)
                                            }
                                        }
                                }
                                Divider()
                            }

                            // Replies follow straight on, as on X: no heading, and nothing at
                            // all while there are none.
                            let comments = commentsExcludingThread(of: post)
                            if comments.isEmpty {
                                EmptyView()
                            } else {
                                let triggerId = kaPostsPrefetchTriggerId(comments)
                                ForEach(comments) { comment in
                                    threadCell(comment, truncates: true)
                                        // Scroll anchor for the reply-notification landing.
                                        .id(comment.remoteId ?? comment.id.uuidString)
                                        .onAppear {
                                            guard comment.id == triggerId else { return }
                                            Task { await loadThreadReplies(for: post, reset: false) }
                                        }
                                    threadRepliesSection(for: comment)
                                    Divider()
                                        .padding(.leading, 68)
                                }
                            }
                            // Endless scroll for the thread's own comment list.
                            KaPostsLoadMoreFooter(state: threadPages[postId] ?? KaPostsPageState()) {
                                threadPages[postId, default: KaPostsPageState()].prepareManualRetry()
                                Task { await loadThreadReplies(for: post, reset: false) }
                            }
                        }
                    }
                    // A level swapped in place (a reply opened from its thread, or Back) starts at
                    // its top, not at the offset the level before was scrolled to (audit P5). On
                    // the scroll view alone, so the modifiers below don't re-run per level.
                    .id(postId)
                    // The exact chain above this post, fetched once: get-thread returns every
                    // level, so the rungs at the top of the sheet are the whole thread rather
                    // than however much of it happened to be in memory.
                    .task(id: post.remoteId) { await loadAncestors(for: post) }
                    // Closed: its replies are ranked afresh next time, with the likes as then.
                    .onDisappear { commentOrderMemo.forget(postId) }
                    // Reply-notification landing: this thread is the PARENT of the reply that
                    // was tapped - once the comment list actually contains that reply, bring
                    // it into view (openDetail's reset fetch changes the id list, firing this).
                    .onChange(of: commentsExcludingThread(of: post).map { $0.remoteId ?? "" }) { ids in
                        guard let target = pendingThreadScrollRemoteId, ids.contains(target) else { return }
                        pendingThreadScrollRemoteId = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            withAnimation(.easeInOut(duration: 0.3)) {
                                scrollProxy.scrollTo(target, anchor: .center)
                            }
                        }
                    }
                    // Same landing when the reply was already loaded before the sheet opened
                    // (so the reset fetch changes nothing and onChange never fires).
                    .onAppear {
                        guard let target = pendingThreadScrollRemoteId,
                              commentsExcludingThread(of: post).contains(where: { $0.remoteId == target }) else { return }
                        pendingThreadScrollRemoteId = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            withAnimation(.easeInOut(duration: 0.3)) {
                                scrollProxy.scrollTo(target, anchor: .center)
                            }
                        }
                    }
                    }
                    Divider()
                    // X's shape: a small reply box directly under the post you opened, with the
                    // replies below it. Answering a SPECIFIC reply still opens the composer (see
                    // threadCell's onComment), where that reply renders under the editor.
                    //
                    // The zero-balance gate stays: a reply costs KAS, so with a confirmed 0
                    // balance a tap presents the funding card instead of the keyboard. Reading
                    // the thread is untouched by it.
                    KaPostThreadReplyBar(
                        postId: post.id,
                        unsent: unsentReplies,
                        onSend: { scheduleReply(to: post, text: $0) },
                        onNeedsFunding: { showReplyFundingSheet = true }
                    )
                    // a bar for each post: what was half typed under one never went to the next (audit 2026-12-28)
                    .id("\(replyBarGeneration)-\(post.id)")
                }
                .navigationTitle("Post")
                .navigationBarTitleDisplayMode(.inline)
                .kaPostsStatusChrome()
                // The main view's toast layer sits BEHIND this sheet — without a copy in here,
                // a like/repost/reply made from an open thread showed no undo toast and no
                // network confirmation, reading as dead buttons for the whole 5s undo window.
                .overlay(alignment: .bottom) {
                    toastOverlay
                        .padding(.bottom, 70)
                }
                .sheet(isPresented: Binding(get: { showReplyFundingSheet && isTopThread(level) },
                                            set: { if isTopThread(level) { showReplyFundingSheet = $0 } })) {
                    // Nested sheet on the thread sheet's own content, so the funding card
                    // presents from in here rather than from MainTabView.
                    ZeroBalanceFundingSheetView()
                }
                // Tip on the open post or a comment in it, from in here for the same reason
                // (audit 2026-12-01-3 P1).
                .sheet(item: onlyOnTop({ isTopThread(level) }, $threadTipTarget)) { target in
                    tipSheet(target)
                }
                .sheet(item: onlyOnTop({ isTopThread(level) }, $threadEngagementTarget)) { target in
                    // Post Activity from INSIDE the open thread - same nested-sheet rule as
                    // the funding card above: feedLayer's $engagementTarget sheet can't
                    // present while this thread sheet is up, so it presents from in here.
                    KaPostEngagementView(post: target)
                        // its own Back: it took the post's, and closed that too (2026-12-28)
                        .environment(\.kaPostsBack, { threadEngagementTarget = nil })
                }
                .fullScreenCover(item: onlyOnTop({ isTopThread(level) }, $threadQuoteComposerTarget), onDismiss: { clearRestoredComposerDraft() }) { target in
                    // Quote on the open post OR on one of its comments. Exactly the same
                    // nested-sheet rule: feedLayer's $quoteComposerTarget sheet cannot come
                    // up while this thread sheet is, which is why the composer used to appear
                    // only after the post was dismissed.
                    quoteComposerSheet(for: target)
                }
                .fullScreenCover(item: onlyOnTop({ isTopThread(level) }, $threadReplyComposerTarget), onDismiss: { clearRestoredComposerDraft() }) { target in
                    // Reply from inside the open thread - the Reply button on this post, or on
                    // any comment in it. Same nested-sheet rule as the quote composer above.
                    replyComposerSheet(for: target)
                }
            } else {
                // An id this view cannot resolve used to render an empty NavigationStack - a
                // blank sheet with no way to tell whether it was loading, broken, or closed
                // wrong. It should not be reachable (every opener registers its post first), so
                // this says something rather than nothing if one ever slips through.
                VStack(spacing: 12) {
                    Image(systemName: "square.and.pencil")
                        .font(.scaled(size: 40))
                        .foregroundColor(.secondary)
                    Text("This post could not be loaded")
                        .font(.headline)
                    Text("It may have been removed, or the network may be unreachable.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .kaPostsStatusChrome()
            }
        }
    }
}

// MARK: - Polls

/// A poll as a post carries it: options, current counts, our vote, closing time.
struct KaPostPoll: Equatable {
    var options: [String]
    var counts: [Int]
    var closesAt: Date
    var myVote: Int?
    /// How long the author chose to keep it open, for a poll posted from this device - a retry
    /// re-opens it for exactly this long from the retry. (Re-deriving it as closesAt minus the
    /// post's time grew it on every retry: the retry moves closesAt, the post's time stays.)
    var length: TimeInterval? = nil

    /// Most votes one option is shown with. Counts come from the indexer, so a wild or negative
    /// number is clamped here rather than trusted (a sum past `Int.max` traps).
    static let maxCount = 1_000_000_000

    static func clampedCount(_ count: Int) -> Int { min(max(count, 0), maxCount) }

    /// All votes, summed without overflow (each count clamped first).
    var total: Int {
        counts.reduce(0) { sum, count in
            let (result, overflow) = sum.addingReportingOverflow(Self.clampedCount(count))
            return overflow ? Int.max : result
        }
    }
    var isClosed: Bool { closesAt <= Date() }
}

/// The poll under a post's text. Before voting (and while it is open) the options are
/// buttons; after voting, or once closed, they are bars with percentages. Voting goes through
/// the same 5s undo as every other action, so the card shows the countdown on the chosen row.
private struct KaPostPollCard: View {
    let poll: KaPostPoll
    let pendingVoteKey: UUID
    let onVote: ((Int) -> Void)?
    // The vote's countdown is watched per button (`KaPostCountdownSwitch`), not by the card:
    // a card observing the scheduler redrew on every other action's countdown (audit P4).
    private var showsResults: Bool { poll.myVote != nil || poll.isClosed || onVote == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(poll.options.enumerated()), id: \.offset) { index, option in
                if showsResults {
                    resultRow(index: index, option: option)
                } else {
                    KaPostCountdownSwitch(key: "pollvote:\(pendingVoteKey)") {
                        voteButton(index: index, option: option, pending: false)
                    } countdown: {
                        voteButton(index: index, option: option, pending: true)
                    }
                }
            }
            Text(footer)
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.primary.opacity(0.05)))
    }

    private func voteButton(index: Int, option: String, pending: Bool) -> some View {
        Button {
            Haptics.impact(.light)
            onVote?(index)
        } label: {
            HStack {
                Text(option)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.accentColor)
                Spacer()
                if pending {
                    Image(systemName: "clock")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 12).stroke(Color.accentColor.opacity(0.7), lineWidth: 1.2))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(pending)
    }

    private func resultRow(index: Int, option: String) -> some View {
        let count = index < poll.counts.count ? KaPostPoll.clampedCount(poll.counts[index]) : 0
        let total = poll.total
        let share = total > 0 ? min(1, Double(count) / Double(total)) : 0
        let mine = poll.myVote == index
        return ZStack(alignment: .leading) {
            GeometryReader { proxy in
                RoundedRectangle(cornerRadius: 10)
                    .fill(mine ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.1))
                    .frame(width: max(8, proxy.size.width * share))
            }
            HStack(spacing: 6) {
                Text(option)
                    .font(.subheadline.weight(mine ? .bold : .regular))
                if mine {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundColor(.accentColor)
                }
                Spacer()
                Text("\(Int((share * 100).rounded()))%")
                    .font(.subheadline.monospacedDigit().weight(.semibold))
            }
            .padding(.horizontal, 12)
        }
        .frame(height: 38)
    }

    private var footer: String {
        // Built here rather than in a `Text`, so each piece is looked up in the in-app language.
        func localized(_ key: String, _ value: Int) -> String {
            String(format: AppLocalization.string(key), locale: AppLocalization.locale, value)
        }
        let votes = poll.total == 1 ? AppLocalization.string("1 vote") : localized("%lld votes", poll.total)
        if poll.isClosed {
            return String(format: AppLocalization.string("%@ · Final results"), locale: AppLocalization.locale, votes)
        }
        let left = poll.closesAt.timeIntervalSinceNow
        let remaining: String
        if left >= 86_400 { remaining = localized("%lldd left", Int(left / 86_400)) }
        else if left >= 3600 { remaining = localized("%lldh left", Int(left / 3600)) }
        else { remaining = localized("%lldm left", max(1, Int(left / 60))) }
        return "\(votes) · \(remaining)"
    }
}

// MARK: - Post cell

private struct KaPostCellView: View {
    // Not observing the names registry or the social pictures: the list that builds the cells
    // observes them and passes the names in (`displayName`, `quotedDisplayName`), and the avatar
    // views observe on their own. A cell observing them too was redrawn - `.equatable()` can't
    // stop an update from the cell's own observed objects - on every name or picture landing.
    let post: KaPostsView.DraftPost
    let displayName: String
    let avatarURLString: String?
    let isFollowing: Bool
    let commentCount: Int
    /// Feed cells truncate very long posts behind "Show more" (which opens the full thread view);
    /// detail/comment/bookmark cells show everything.
    var truncatesLongText: Bool = false
    /// The post a thread is FOCUSED on: the one you tapped into.
    ///
    /// It renders larger than the posts around it, the way X sizes the tweet you opened against
    /// its ancestors and replies, and it is the only cell whose text can be selected. Those go
    /// together on purpose - selection needs the long press and the drag, and every other cell
    /// spends both on opening the post. The focused cell has no card tap at all (`onComment` is
    /// nil for the root), so there is nothing to compete with.
    var isFocused: Bool = false
    /// Who this reply answers ("Replying to Alice"), for a reply shown outside its conversation.
    /// Nil inside a conversation and for posts.
    var replyingTo: String? = nil
    /// "Alice reposted" / "You reposted" above a repost drawn as X draws it (`DraftPost.repostedBy`), worked out by
    /// the list (it knows the names); nil for any other row.
    var repostLine: String? = nil
    /// Tapping the repost line: the reposter's profile. nil leaves the line still.
    var onOpenReposter: (() -> Void)? = nil
    /// Resolved display bits for the QUOTED post's author, passed in by the parent (which
    /// observes KNSService) instead of observed here - see the observation note on `body`.
    var quotedDisplayName: String? = nil
    var quotedAvatarURLString: String? = nil
    /// nil hides the comment affordance entirely (comment cells - no nested threads).
    /// The REPLY action: opens the reply composer for this post. nil hides the affordance.
    let onComment: (() -> Void)?
    /// Tapping the card itself, which OPENS the post. Separate from `onComment` because replying
    /// and reading are now different destinations - one control cannot mean both.
    var onOpenThread: (() -> Void)? = nil
    let onMute: () -> Void
    let onBlock: () -> Void
    let onBookmark: () -> Void
    var onRetry: (() -> Void)? = nil
    var onViewEngagement: (() -> Void)? = nil
    let onFollowToggle: () -> Void
    /// What the bell just did, said for a moment under the name.
    @State private var bellNote: String?
    /// The post whose tippers are listed (the count's sheet).
    @State private var tippersPostId: String?
    private struct TippersRoute: Identifiable { let id: String }
    let onOpenProfile: () -> Void
    /// "Tip": opens the 1:1 chat with the poster in KAS-send mode. nil (or your own post) hides it.
    var onTip: (() -> Void)? = nil
    let onLike: () -> Void
    let onDislike: () -> Void
    let onRepost: () -> Void
    /// X-style repost menu: when set (and the post is on-chain), tapping repost opens a small
    /// anchored popover with Repost/Quote rows instead of the old confirmation dialog.
    var onRepostAction: ((KaPostRepostAction) -> Void)? = nil
    /// Tapping the quoted-post embed opens that post's own thread (comments and all).
    var onOpenQuoted: ((String) -> Void)? = nil
    /// Saves an edit of this post's text. Offered in the three-dots sheet while `post.canEdit`.
    var onEdit: ((String) -> Void)? = nil
    /// Deletes this post. Offered in the three-dots sheet on your own on-chain posts, any time.
    var onDelete: (() -> Void)? = nil
    /// Votes in this post's poll (option index) - nil when the viewer cannot vote from here.
    var onPollVote: ((Int) -> Void)? = nil

    private var showsDeleteRow: Bool {
        onDelete != nil && isOwnPost && post.remoteId != nil && post.deliveryStatus == .sent && !post.pendingDeletion
    }
    /// The edit composer, presented from this cell so it works at every level the cell appears
    /// (feed, thread sheet, profile sheet, bookmarks) - a parent-level cover cannot present over
    /// a sheet it does not own.
    @State private var showEditComposer = false

    private var showsEditRow: Bool {
        onEdit != nil && isOwnPost && post.isStillEditable
    }

    private var translationKey: String {
        PostTranslationService.translationKey(
            for: post.remoteId, localId: post.id, editedText: post.editedAt == nil ? nil : post.text
        )
    }

    /// The post text as it should render: the translation once one exists, the original until
    /// then and whenever the reader asks for it back.
    private var displayedText: String {
        translation.displayText(for: translationKey, original: post.text)
    }

    /// What the post's text turns into on screen: the links drawn as cards, the text left
    /// around them, and how much of it is laid out. Worked out once per body pass
    /// (`textParts`): each piece used to be its own computed property, and body read them over a
    /// dozen times, re-running the link matching on up to 25,000 characters each time.
    private struct TextParts {
        /// A payment request link in the post: drawn as a card (`KaPostPaymentRequestCard`)
        /// under the text, and left out of the text itself.
        let paymentLink: (request: PaymentRequest, matchedText: String)?
        /// A Kaspa Hub card's link (`.../hub/<slug>`): drawn as a card (`KaspaHubLinkCard`)
        /// under the text, and left out of the text itself.
        let hubLink: (tab: AppTab, matchedText: String)?
        /// A public chat room's link (`.../broadcast/<room>`): drawn as a card
        /// (`PublicRoomLinkCard`) under the text, and left out of the text itself.
        let roomLink: (channel: String, matchedText: String)?
        /// Any other of K's share links (a gift, an invite, a gift request, a profile, a post): drawn as
        /// the card chats show for it (`KaChatInternalLinkCardView`), built here with nothing fetched,
        /// and left out of the text itself (owner, 2026-12-09: a gift link showed as bare text).
        let kLink: KaChatInternalLink.Match?
        /// A KaPlay bot challenge link: drawn as a card (`KaPostBotChallengeCard`) under the
        /// text, and left out of the text itself.
        let challengeLink: KaPlayBotChallenge.Match?
        /// An arcade score challenge (`kachatarcade://`): drawn as a card (`KaPostArcadeChallengeCard`)
        /// under the text, and left out of the text itself.
        let arcadeLink: ArcadeChallenge.Match?
        /// A link to KaChat's own site: drawn as a preview card under the text, and left out of
        /// the text itself, whoever posted it (owner, 2026-12-25: only with a username before).
        let siteLink: KaChatSiteLink.Match?
        /// The post's first web link, drawn as its preview card in place of the link's text when
        /// the site is on the allowed list
        /// (`KaPostLinkPreviewPolicy`); a preview that can't load shows the link itself. Links
        /// KaPost draws its own way (posts, rooms, payment requests) and KaChat's site are left
        /// to their own cards.
        let webLink: KaPostLinkPreviewPolicy.Match?
        /// Long enough that the feed folds it behind "Show more" (X-style ~280-char threshold,
        /// or a wall of newlines). Measured on what is actually rendered, so a translation that
        /// runs longer than its original still folds.
        let isLong: Bool
        /// True while a long post is folded to eight lines.
        let isFolded: Bool
        /// What the Text lays out. A folded cell shows eight lines at most, yet it was handed
        /// the whole post - up to 25 000 characters of attributed text, detected, styled and
        /// laid out per cell, per body pass. Eight lines never need more than the first few
        /// hundred characters, so a folded cell renders a prefix and the full text only once
        /// expanded.
        let layoutText: String
    }

    private final class TextPartsBox {
        let value: TextParts
        init(_ value: TextParts) { self.value = value }
    }

    /// `textParts` per text and fold state: a row coming back on screen ran the five link
    /// matchers over up to 25,000 characters again (2026-11-25 smoothness sweep).
    private static let textPartsMemo: NSCache<NSString, TextPartsBox> = {
        let cache = NSCache<NSString, TextPartsBox>()
        cache.countLimit = 400
        return cache
    }()

    private var textParts: TextParts {
        let displayed = displayedText
        let key = "\(truncatesLongText)|\(isExpandedInline)|\(displayed)" as NSString
        if let cached = Self.textPartsMemo.object(forKey: key) {
            // its card's fetch is held to the allow-lists (idempotent)
            if let link = cached.value.webLink { KaPostLinkPreviewPolicy.markForPreview(link.url) }
            return cached.value
        }
        let parts = computeTextParts(displayed)
        Self.textPartsMemo.setObject(TextPartsBox(parts), forKey: key)
        return parts
    }

    private func computeTextParts(_ displayed: String) -> TextParts {
        var paymentLink: (request: PaymentRequest, matchedText: String)?
        var hubLink: (tab: AppTab, matchedText: String)?
        var roomLink: (channel: String, matchedText: String)?
        var kLink: KaChatInternalLink.Match?
        if let match = KaChatInternalLink.match(in: displayed) {
            switch match.link {
            case .paymentRequest(let request): paymentLink = (request, match.matchedText)
            case .hubSection(let tab): hubLink = (tab, match.matchedText)
            case .publicChatRoom(let channel): roomLink = (channel, match.matchedText)
            case .gift, .invite, .giftAsk, .profile, .kaPost: kLink = match
            }
        }
        let challengeLink = KaPlayBotChallenge.match(in: displayed)
        let arcadeLink = ArcadeChallenge.match(in: displayed)
        let siteLink = KaChatSiteLink.match(in: displayed)
        var webLink: KaPostLinkPreviewPolicy.Match?
        if siteLink == nil,
           let link = KaPostLinkPreviewPolicy.firstLink(in: displayed),
           KaChatInternalLink.parse(link.url) == nil,
           KaPostLinkPreviewPolicy.allows(link.url) {
            webLink = link
            // Its card's fetch, redirects and image are then held to the allow-lists.
            KaPostLinkPreviewPolicy.markForPreview(link.url)
        }
        // The text as drawn: the post without the links drawn as cards.
        var text = displayed
        if paymentLink != nil || hubLink != nil || roomLink != nil || kLink != nil || challengeLink != nil || arcadeLink != nil || siteLink != nil || webLink != nil {
            if let paymentLink { text = text.replacingOccurrences(of: paymentLink.matchedText, with: "") }
            if let kLink, let range = text.range(of: kLink.matchedText) { text.removeSubrange(range) }
            if let hubLink { text = text.replacingOccurrences(of: hubLink.matchedText, with: "") }
            // Only this one: the same text can also be the start of a longer room's link.
            if let roomLink, let range = text.range(of: roomLink.matchedText) { text.removeSubrange(range) }
            if let challengeLink { text = text.replacingOccurrences(of: challengeLink.matchedText, with: "") }
            if let arcadeLink { text = text.replacingOccurrences(of: arcadeLink.matchedText, with: "") }
            // Only this one: the same text can also be the start of a longer link to another page.
            if let siteLink, let range = text.range(of: siteLink.matchedText) { text.removeSubrange(range) }
            // the previewed link: its card stands in for it
            if let webLink, let range = text.range(of: webLink.matchedText) { text.removeSubrange(range) }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // The newline count only decides short posts, so it is only counted for them.
        let isLong = text.count > 280 || text.prefix(281).filter { $0 == "\n" }.count >= 8
        let isFolded = truncatesLongText && isLong && !isExpandedInline
        var layout = text
        if isFolded, text.count > 1_200 {
            var cut = String(text.prefix(1_200))
            // Never cut a markdown span or a link mid-token: fall back to the last whitespace.
            if let space = cut.lastIndex(where: { $0.isWhitespace }), cut.distance(from: cut.startIndex, to: space) > 600 {
                cut = String(cut[..<space])
            }
            layout = cut + "\u{2026}"
        }
        return TextParts(paymentLink: paymentLink, hubLink: hubLink, roomLink: roomLink, kLink: kLink, challengeLink: challengeLink, arcadeLink: arcadeLink, siteLink: siteLink,
                         webLink: webLink, isLong: isLong, isFolded: isFolded, layoutText: layout)
    }

    /// Post Activity works for EVERYONE's posts (the KaChat indexer fork serves
    /// get-post-engagement); the post's own explorer link lives inside that screen.
    private var showsPostActivityRow: Bool {
        post.remoteId != nil && onViewEngagement != nil
    }

    /// Reporting (App Store guideline 1.2, `ContentReport`): the post's id, author and text. Posts
    /// are on a public chain and cannot be taken down by anyone, so the remedies that act at once
    /// are the two rows under this one - Mute and Block remove the author from this reader's
    /// KaPosts on the spot.
    private func reportPost() {
        let report = ContentReport(body: """
        I want to report this post.

        Post: \(post.remoteId ?? "not yet on chain")
        Author: \(post.posterAddress)
        Text: \(String(post.text.prefix(500)))

        What is wrong with it:

        """)
        report.send {
            // Let whatever was closing finish before the alert goes up.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { unsentReport = report }
        }
    }

    /// "1h 12m left" / "8m left" for the Edit row.
    private var editWindowText: String {
        guard let left = post.editTimeRemaining else { return "" }
        let minutes = Int(left / 60)
        // In the in-app language (audit 2026-11-24 #31).
        return minutes >= 60
            ? String(format: AppLocalization.string("%lldh %lldm left"), locale: AppLocalization.locale, minutes / 60, minutes % 60)
            : String(format: AppLocalization.string("%lldm left"), locale: AppLocalization.locale, max(minutes, 1))
    }

    /// The ⋮'s choices, in the app's panel growing out of it (owner, 2026-12-05; a half sheet before):
    /// tap it, or hold it and slide to one. Each says what it does under its name.
    private var overflowItems: [FloatingActionMenu.Item] {
        var items: [FloatingActionMenu.Item] = []
        if showsEditRow {
            items.append(.init(
                title: "Edit",
                // The panel looks its strings up whole, so a filled-in one is formatted here
                // (audit 2026-11-24 #31).
                hint: String(format: AppLocalization.string("Change the text. Posts can be edited for two hours; after that they stay as they are. %@."), locale: AppLocalization.locale, editWindowText),
                icon: "pencil", showsHint: true
            ) {
                // a choice runs once the panel is gone (`KaPostPanel`), so the cover can go up
                showEditComposer = true
            })
        }
        if showsPostActivityRow {
            items.append(.init(title: "Post Activity", hint: "Who liked, disliked, reposted and quoted this post.",
                               icon: "globe", showsHint: true) {
                onViewEngagement?()
            })
        }
        if showsDeleteRow {
            items.append(.init(title: "Delete", hint: "Removes this post everywhere. You have five seconds to undo.",
                               icon: "trash", isDestructive: true, showsHint: true) {
                onDelete?()
            })
        }
        if !isOwnPost {
            items.append(.init(title: "Report", hint: "Report abusive or objectionable content. Opens an email with this post attached.",
                               icon: "flag", startsGroup: !items.isEmpty, isDestructive: true, showsHint: true) {
                reportPost()
            })
            items.append(.init(title: String(format: AppLocalization.string("Mute %@"), locale: AppLocalization.locale, displayName),
                               hint: "Hides their posts everywhere. They can still interact with you.",
                               icon: "speaker.slash", showsHint: true) {
                onMute()
            })
            items.append(.init(title: String(format: AppLocalization.string("Block %@"), locale: AppLocalization.locale, displayName),
                               hint: "Hides their chat, posts and room messages, and stops them interacting with you.",
                               icon: "hand.raised", isDestructive: true, showsHint: true) {
                onBlock()
            })
        }
        return items
    }

    /// Repost as it is (or take it back), or quote it: the panel growing out of the Repost button.
    private var repostItems: [FloatingActionMenu.Item] {
        let reposted = post.repostedByMe
        return [
            .init(title: reposted ? "Undo Repost" : "Repost",
                  hint: reposted ? "Removes it from your profile." : "Shares it to your followers as-is.",
                  icon: reposted ? "arrow.uturn.backward" : "arrow.2.squarepath",
                  isDestructive: reposted, showsHint: true) {
                onRepostAction?(reposted ? .removeRepost : .repost)
            },
            .init(title: "Quote", hint: "Adds your own words above it.", icon: "quote.bubble", showsHint: true) {
                onRepostAction?(.quote)
            },
        ]
    }

    /// A link tapped in the post: where it goes, then Open or Copy, in the app's panel in the middle of
    /// the screen (owner, 2026-12-05; a half sheet before). Deciding whether to open a link is reading it.
    private func askAboutLink(_ url: URL) {
        KaPostPanel.shared.ask(url.host ?? "", note: KaPostPanel.shownLink(url), choices: [
            // One of K's links inside a post opens that post here, in-app.
            .init(title: "Open Link", hint: "Opens in your browser.", icon: "safari") {
                KaChatLinkRouter.openAnywhere(url)
            },
            .init(title: "Copy Link", hint: "Copies the address to your clipboard.", icon: "doc.on.doc") {
                UIPasteboard.general.string = url.absoluteString
                Haptics.success()
            },
            .init(title: "Cancel", icon: "xmark"),
        ])
    }

    /// The Repost button, for its panel to grow from.
    @State private var repostAnchor = KaPostPanelAnchor.Reference()
    /// A report that couldn't go to Mail; non-nil shows `contentReportFallback`.
    @State private var unsentReport: ContentReport?
    /// The 5s undo countdown pills observe the scheduler in their own views
    /// (`KaPostCountdownSwitch`), so a countdown starting on one post doesn't redraw every
    /// visible cell; the bell (`KaPostBellButton`) and a hidden quote (`KaPostHiddenAuthorSwitch`)
    /// do the same for the watch and moderation stores.
    ///
    /// KNSService is deliberately NOT observed here (it used to be): its whole profileCache
    /// dictionary is one @Published property, so every avatar/profile arriving anywhere
    /// re-rendered EVERY visible cell. The parent observes it once and passes the resolved
    /// name/avatar strings in; combined with the Equatable conformance below, a cache update
    /// re-renders only the cells whose own inputs actually changed.
    ///
    /// The translation service, read but not observed: observing it redrew every cell in all
    /// three feeds on one Translate tap (audit 2026-11-27 P8). Each cell listens for its own
    /// post's key instead (`translationSeen`) and redraws only when that changes.
    private var translation: PostTranslationService { .shared }
    @State private var translationSeen = KaPostTranslationSnapshot()
    @State private var translationLanguagesTick = 0

    /// Your own post: no follow affordance (you can't follow yourself).
    /// The bell: on says "you'll be notified when they post", off says it won't - for a moment,
    /// right under the name, wherever the post is showing.
    private func toggleBell() {
        Haptics.impact(.light)
        let on = KaPostsWatchStore.shared.toggle(post.posterAddress)
        let note = on
            ? String(format: AppLocalization.string("You'll now be notified when %@ posts."), displayName)
            : String(format: AppLocalization.string("You won't be notified about %@'s posts anymore."), displayName)
        withAnimation(.easeOut(duration: 0.2)) { bellNote = note }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) {
            guard bellNote == note else { return }
            withAnimation(.easeOut(duration: 0.3)) { bellNote = nil }
        }
    }

    private var isOwnPost: Bool {
        post.posterAddress == WalletManager.shared.currentWallet?.publicAddress
    }

    /// The sent-checkmark auto-hides 60s after the post's timestamp (mirrors the reaction
    /// checkmark's timed window); pending/failed always show.
    @State private var sentCheckExpired = false

    /// "Show more" expands a long post IN PLACE. It used to open the post's thread, which meant
    /// the only way to read a long post in a feed was to leave the feed - and on an ancestor it
    /// did nothing at all. Opening the thread is what tapping the post itself is for.
    @State private var isExpandedInline = false

    /// The PARENT's openURL handler, captured from the environment ABOVE this cell's own
    /// override - @mention taps forward straight to it (profile open), never the URL dialog.
    @Environment(\.openURL) private var parentOpenURL

    // Kaspa-logo like burst: appears over the heart, spins, then dissolves into the liked state.
    @State private var burstVisible = false
    @State private var burstScale: CGFloat = 0.2
    @State private var burstRotation: Double = 0
    @State private var burstOpacity: Double = 0

    var body: some View {
        // Read so a change to either redraws this cell (a @State body never reads doesn't).
        let _ = (translationSeen, translationLanguagesTick)
        let parts = textParts
        Group {
            if isFocused {
                focusedLayout(parts)
            } else {
                rowLayout(parts)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        // Delete armed: the card fades while the undo countdown runs.
        .opacity(post.pendingDeletion ? 0.35 : 1)
        .animation(.easeInOut(duration: 0.25), value: post.pendingDeletion)
        // Tap anywhere on the card (outside a button) to open the post's comment thread.
        .onTapGesture {
            guard !KaPostsSlideDriverView.isSwiping else { return }
            onOpenThread?()
        }
        // The Kaspa-logo burst plays when the like actually lands - i.e. after the 5s
        // countdown fires, not on the tap that armed it.
        .onChange(of: post.likedByMe) { liked in
            if liked { runLikeBurst() }
        }
        // Only this post's translation redraws the cell. The publishers fire before the value is
        // stored, so the snapshot is built from what they send, not read back from the service.
        .onReceive(PostTranslationService.shared.$states
            .combineLatest(PostTranslationService.shared.$showingOriginal)
            .dropFirst()) { states, originals in
            let key = translationKey
            let seen = KaPostTranslationSnapshot(state: states[key], showingOriginal: originals.contains(key))
            if seen != translationSeen { translationSeen = seen }
        }
        // What the service can translate changes the Translate link (`canOffer`); it arrives
        // about once a session.
        .onReceive(PostTranslationService.shared.$supportedLanguages.removeDuplicates().dropFirst()) { _ in
            translationLanguagesTick &+= 1
        }
    }

    /// The avatar - tapping it opens the poster's profile.
    private var avatarButton: some View {
        Group {
            // KNS avatar (falls back to initials) - tapping it opens the poster's profile.
            Button {
                // the end of a swipe back that began here isn't a tap (see `letGoOfTouch`)
                guard !KaPostsSlideDriverView.isSwiping else { return }
                onOpenProfile()
            } label: {
                KNSAvatarView(
                    avatarURLString: avatarURLString,
                    fallbackText: displayName,
                    size: 40,
                    contactAddress: post.posterAddress
                )
            }
            .buttonStyle(.plain)
        }
    }

    /// The name line (Follow, the bell, the overflow menu) and the bell's note under it.
    @ViewBuilder
    private var headerBlock: some View {
                HStack(spacing: 6) {
                    Text(displayName)
                        .font(.subheadline.weight(.bold))
                        .lineLimit(1)
                    // Inline follow toggle: Follow -> Following -> Follow. Hidden on your own
                    // posts - you can't follow yourself.
                    if !isOwnPost {
                        Button {
                            Haptics.impact(.light)
                            onFollowToggle()
                        } label: {
                            Text(isFollowing ? "Following" : "Follow")
                                .font(.caption.weight(.bold))
                                .foregroundColor(isFollowing ? .secondary : .accentColor)
                        }
                        .buttonStyle(.plain)
                        // Notified when this person posts - its own switch, beside Follow.
                        KaPostBellButton(address: post.posterAddress, onTap: toggleBell)
                    }
                    Spacer()
                    // X-style overflow menu, in the app's panel (`overflowItems`). Mute: their
                    // content disappears everywhere but they can still interact with you. Block:
                    // content gone AND they can't interact.
                    KaPostMenuDots(items: { overflowItems })
                        .frame(width: 30, height: 24)
                        .contentReportFallback($unsentReport)
                        .fullScreenCover(isPresented: $showEditComposer) {
                            KaPostComposerView(
                                onPost: { text in onEdit?(text) },
                                editingPost: true,
                                initialText: post.text
                            )
                        }
                        // A fresh sentAt (an edit landed) gets its own green check even if the
                        // original post's minute is long over.
                        .onChange(of: post.sentAt) { _ in sentCheckExpired = false }
                }
                if let bellNote {
                    Text(bellNote)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.accentColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }

    }

    /// What the post says: text, link cards, poll, quote.
    @ViewBuilder
    private func contentBlock(_ parts: TextParts) -> some View {
                // Text-only posts, but URLs are TAPPABLE: tapping a link opens a Copy/Open
                // option menu (never auto-opens - OpenURLAction intercepts). No previews, no
                // photos, no markdown - just detected links styled accent+underline.
                if !parts.layoutText.isEmpty {
                    Text(Self.linkified(parts.layoutText))
                        .font(isFocused ? .title3 : .body)
                        .foregroundColor(.primary)
                        .tint(.accentColor)
                        .environment(\.openURL, OpenURLAction { url in
                            // @mention taps open the profile directly - the Copy/Open dialog
                            // (showing a raw kachat-mention:// string) is only for real URLs.
                            if url.scheme == "kachat-mention" {
                                // the post's signed mentions ride along, so the tap opens who the
                                // author meant (IOS-068)
                                var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
                                if !post.mentionedPubkeys.isEmpty {
                                    var items = [URLQueryItem(name: "pk", value: post.mentionedPubkeys.joined(separator: ","))]
                                    if let one = Self.keySignedForOnlyMention(post) {
                                        items.append(URLQueryItem(name: "one", value: one))
                                    }
                                    components?.queryItems = items
                                }
                                parentOpenURL(components?.url ?? url)
                                return .handled
                            }
                            askAboutLink(url)
                            return .handled
                        })
                        .lineLimit(parts.isFolded ? 8 : nil)
                        .fixedSize(horizontal: false, vertical: true)
                        // Selectable ONLY in the post you tapped into. Anywhere else the long press
                        // and the drag belong to opening the post, and a card that both navigates and
                        // selects does neither reliably - which is why holding a feed post offered
                        // copy-the-whole-thing instead of letting you highlight part of it.
                        .selectableText(isFocused)
                        // A tap on the card opens the post; VoiceOver gets the same on its text, so
                        // the action row's own buttons stay separate (audit 2026-12-10-3 L11).
                        .accessibilityAddTraits(isFocused || onOpenThread == nil ? [] : .isButton)
                        .accessibilityAction {
                            if !isFocused { onOpenThread?() }
                        }
                }
                if truncatesLongText && parts.isLong {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { isExpandedInline.toggle() }
                    } label: {
                        (isExpandedInline ? Text("Show less") : Text("Show more"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.accentColor)
                    }
                    .buttonStyle(.plain)
                }
                // A payment request link: a card with a Pay button, not the link's text.
                if let link = parts.paymentLink {
                    KaPostPaymentRequestCard(request: link.request)
                        .padding(.top, 4)
                }
                // A Kaspa Hub card's link: a card with Open, not the link's text.
                if let link = parts.hubLink {
                    KaspaHubLinkCard(tab: link.tab)
                        .padding(.top, 4)
                }
                // A public chat room's link: a card with Join or Open, not the link's text.
                if let link = parts.roomLink {
                    PublicRoomLinkCard(channel: link.channel)
                        .padding(.top, 4)
                }
                // A gift, invite, gift request, profile or post link: the card chats show, not the link's text.
                if let link = parts.kLink {
                    Group {
                        // gifts, invites and referral links: K's own cards, as arcade challenges have (owner, 2026-12-09)
                        switch link.link {
                        case .gift(let gift): KaPostGiftCard(link: gift, author: post.posterAddress, authorName: displayName)
                        case .invite(let invite): KaPostInviteCard(link: invite, author: post.posterAddress, authorName: displayName)
                        case .giftAsk(let ask): KaPostGiftAskCard(link: ask, author: post.posterAddress, authorName: displayName)
                        default:
                            KaChatInternalLinkCardView(match: link, txId: post.remoteId ?? "", fillsWidth: true)
                        }
                    }
                    .padding(.top, 4)
                }
                // A KaPlay bot challenge: a card with a Challenge button, not the link's text.
                if let link = parts.challengeLink {
                    KaPostBotChallengeCard(challenge: link.challenge)
                        .padding(.top, 4)
                }
                // An arcade score to beat: a card with a Play button, not the link's text.
                if let link = parts.arcadeLink {
                    // The post's signer, so the card names `by` only when it's them (audit 2026-11-24 #21).
                    KaPostArcadeChallengeCard(challenge: link.challenge, author: post.posterAddress)
                        .padding(.top, 4)
                }
                // A link to KaChat's site: its preview, or the link itself if that can't load.
                if let link = parts.siteLink {
                    LinkPreviewCardView(url: link.url, txId: post.remoteId ?? "", fallbackText: link.matchedText, fillsWidth: true, tapShowsChoices: false)
                        .padding(.top, 4)
                }
                // Another site's link from a poster with a .kachat name: its preview in place of
                // the link, or the link itself if the preview can't load.
                if let link = parts.webLink {
                    LinkPreviewCardView(url: link.url, txId: post.remoteId ?? "", fallbackText: link.matchedText, fillsWidth: true, tapShowsChoices: false)
                        .padding(.top, 4)
                }
                translateAffordance

                if let poll = post.poll {
                    KaPostPollCard(poll: poll, pendingVoteKey: post.id, onVote: onPollVote)
                        .padding(.top, 6)
                }

                // X-style quote embed: the quoted post in a bordered mini card under the
                // text - tappable through to the quoted post's own thread.
                if let quoted = post.quoted {
                    KaPostQuotedEmbed(
                        quoted: quoted,
                        quotedDisplayName: quotedDisplayName,
                        quotedAvatarURLString: quotedAvatarURLString,
                        onOpenQuoted: onOpenQuoted
                    )
                }

    }

    /// "Replying to Alice" above a reply shown outside its conversation (a profile's Replies, a
    /// bookmark), as X has it; inside a conversation the post it answers is right above it.
    @ViewBuilder
    private var replyingToLine: some View {
        if let replyingTo {
            Text(Self.replyingToText(replyingTo))
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
    }

    /// "Replying to Alice" in the reader's language, the name in the accent colour.
    static func replyingToText(_ name: String) -> AttributedString {
        var text = AttributedString(String(format: AppLocalization.string("Replying to %@"), name))
        if let range = text.range(of: name, options: .backwards) {
            text[range].foregroundColor = .accentColor
        }
        return text
    }

    /// A post in a list: the avatar beside everything else.
    private func rowLayout(_ parts: TextParts) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            repostLineView
            rowBody(parts)
        }
    }

    /// X's repost line: the repost icon under the avatar's column, the name where the post's name starts.
    @ViewBuilder
    private var repostLineView: some View {
        if let repostLine {
            Button {
                onOpenReposter?()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.2.squarepath")
                        .font(.caption.weight(.bold))
                        .frame(width: 40, alignment: .trailing)
                    Text(repostLine)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .foregroundColor(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(onOpenReposter == nil)
        }
    }

    private func rowBody(_ parts: TextParts) -> some View {
        HStack(alignment: .top, spacing: 12) {
            avatarButton
            VStack(alignment: .leading, spacing: 6) {
                replyingToLine
                headerBlock
                contentBlock(parts)
                // The default gaps, else tighter ones: big counts beside Tip used to make the
                // row wider than the screen and push the whole post sideways. Built once and
                // laid out by `KaPostActionRowLayout`, which measures the items and picks the
                // gap (audit 2026-11-24 #24), not ViewThatFits: that built and measured the row
                // three times per post (nine countdown subscriptions, three share links and
                // sheets), on every post scrolling in.
                actionRow
                .padding(.top, 2)

                // When the post was made - the full date and time, in its own row under the
                // actions (the name line carries only Follow / Following now).
                HStack(spacing: 4) {
                    Text(Self.fullTimestamp(post.timestamp))
                    if post.editedAt != nil {
                        Text("· edited")
                    }
                }
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.top, 6)
            }
        }
    }

    /// The post you opened, as X draws it (owner, 2026-11-25: "match X"): the avatar and name on
    /// one line, the text full width and larger under them, the full time ("12:00 PM · Nov 25,
    /// 2026"), then the actions between two rules.
    private func focusedLayout(_ parts: TextParts) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                avatarButton
                VStack(alignment: .leading, spacing: 2) {
                    headerBlock
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                contentBlock(parts)
            }
            HStack(spacing: 4) {
                Text(Self.focusedTimestamp(post.timestamp))
                if post.editedAt != nil {
                    Text("· edited")
                }
            }
            .font(.subheadline)
            .foregroundColor(.secondary)
            Divider()
            actionRow
            Divider()
        }
    }

    /// X's time on the post you opened: "12:00 PM · Nov 25, 2026", in the language picked in K.
    static func focusedTimestamp(_ date: Date) -> String {
        "\(dateFormatter(date: .none, time: .short).string(from: date)) · \(dateFormatter(date: .medium, time: .none).string(from: date))"
    }

    /// Built once per language and style: dates follow the language picked in K, not the phone's,
    /// and a language switch gets new ones (audit 2026-12-10-3 L12).
    private static var dateFormatters: [String: DateFormatter] = [:]

    private static func dateFormatter(date: DateFormatter.Style, time: DateFormatter.Style) -> DateFormatter {
        let locale = AppLocalization.locale
        let key = "\(locale.identifier)|\(date.rawValue)|\(time.rawValue)"
        if let cached = dateFormatters[key] { return cached }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateStyle = date
        formatter.timeStyle = time
        dateFormatters[key] = formatter
        return formatter
    }

    /// The action row: comment, like, dislike, repost, bookmark, share, Tip and its count, then
    /// the delivery state at the right edge. Its gap is `KaPostActionRowLayout`'s: measured, so
    /// Dynamic Type, long counts and Retry all count (audit 2026-11-24 #24, #30).
    private var actionRow: some View {
        KaPostActionRowLayout {
            if let onComment {
                engagementButton(
                    icon: "bubble.left",
                    count: commentCount,
                    tint: .secondary,
                    label: "Reply",
                    action: onComment
                )
                // Not on chain yet (sending, failed, not confirmed): nothing to reply to.
                .disabled(post.remoteId == nil)
                .opacity(post.remoteId == nil ? 0.4 : 1)
            }
            KaPostCountdownSwitch(key: "like:\(post.id)") {
                likeButton
            } countdown: {
                countdownButton(key: "like:\(post.id)")
            }
            KaPostCountdownSwitch(key: "dislike:\(post.id)") {
                engagementButton(
                    icon: post.dislikedByMe ? "hand.thumbsdown.fill" : "hand.thumbsdown",
                    count: post.dislikes,
                    tint: post.dislikedByMe ? .orange : .secondary,
                    label: "Dislike",
                    isOn: post.dislikedByMe,
                    action: onDislike
                )
            } countdown: {
                countdownButton(key: "dislike:\(post.id)")
            }
            KaPostCountdownSwitch(key: "repost:\(post.id)") {
                engagementButton(
                    icon: "arrow.2.squarepath",
                    count: post.reposts,
                    tint: post.repostedByMe ? .accentColor : .secondary,
                    label: "Repost",
                    isOn: post.repostedByMe,
                    action: {
                        // The app's panel, growing out of the button (owner, 2026-12-05; a half
                        // sheet before), each choice saying what it does under its name - "Repost"
                        // and "Quote" as bare words are only obvious once you know the difference.
                        if onRepostAction != nil, post.remoteId != nil, post.posterPubkey != nil {
                            KaPostPanel.shared.open(repostItems, from: repostAnchor.view, placement: .card)
                        } else {
                            onRepost()
                        }
                    }
                )
                .background(KaPostPanelAnchor(reference: repostAnchor))
            } countdown: {
                countdownButton(key: "repost:\(post.id)")
            }
            // Bookmark sits with the other actions (no inline count - saved posts live in
            // the side menu's Bookmarks screen).
            engagementButton(
                icon: post.bookmarkedByMe ? "bookmark.fill" : "bookmark",
                count: 0,
                tint: post.bookmarkedByMe ? .accentColor : .secondary,
                label: "Bookmark",
                isOn: post.bookmarkedByMe,
                action: onBookmark
            )
            // Share: a kachat:// link that drops other KaChat users straight into this
            // post's comment thread, plus an explorer link for everyone else. Only for
            // posts that exist on the network.
            if let remoteId = post.remoteId {
                ShareLink(item: shareURL(remoteId: remoteId)) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                // VoiceOver read the bare symbol name (audit 2026-12-10-3 M10).
                .accessibilityLabel(Text(verbatim: AppLocalization.string("Share")))
            }
            // Tip: opens the 1:1 chat with the poster already in KAS-send mode. Hidden on
            // your own posts (you can't tip yourself).
            if let onTip, !isOwnPost {
                Button {
                    Haptics.impact(.light)
                    onTip()
                } label: {
                    HStack(spacing: 3) {
                        Image("KaspaLogo")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 16, height: 16)
                        Text("Tip")
                            .lineLimit(1)
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.accentColor)
                    // Never let the row squeeze "Tip" into vertical letters - the label
                    // keeps its intrinsic width and wins the compression fight.
                    .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.plain)
                .layoutPriority(1)
            }
            // How many times it was tipped, the way likes and comments show theirs: a number
            // beside its mark (beside the Tip button, on someone else's post). A tap lists
            // who tipped (Post Activity > Tips lists them too).
            if post.tips > 0, let remoteId = post.remoteId {
                Button {
                    Haptics.impact(.light)
                    tippersPostId = remoteId
                } label: {
                    HStack(spacing: 4) {
                        // the Tip button carries the mark already
                        if isOwnPost || onTip == nil {
                            Image("KaspaLogo")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 16, height: 16)
                        }
                        Text(verbatim: "\(post.tips)")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                    // sits against the Tip button like a like count against its heart
                    .padding(.leading, (isOwnPost || onTip == nil) ? 0 : -10)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Who tipped this post"))
                .sheet(item: Binding(get: { tippersPostId.map(TippersRoute.init) }, set: { tippersPostId = $0?.id })) { route in
                    KaPostTippersView(postId: route.id)
                }
            }
            // Bottom-right: on-chain delivery state, mirroring chat bubbles - green check
            // once the K transaction is on the network, spinner while submitting, red
            // Retry when it didn't go through. The layout puts it at the right edge (it was
            // a Spacer in the HStack).
            Group {
                switch post.deliveryStatus {
                case .sent:
                    // An edit's transaction landing restarts the minute (see `sentAt`).
                    let sentReference = post.sentAt ?? post.timestamp
                    if post.remoteId != nil, !sentCheckExpired,
                       Date().timeIntervalSince(sentReference) < 60 {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundColor(.green)
                            .task(id: sentReference) {
                                let remaining = 60 - Date().timeIntervalSince(sentReference)
                                if remaining > 0 {
                                    try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                                }
                                withAnimation(.easeOut(duration: 0.3)) { sentCheckExpired = true }
                            }
                    }
                case .pending:
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.secondary)
                case .unconfirmed:
                    HStack(spacing: 4) {
                        Image(systemName: "questionmark.circle.fill")
                            .font(.caption)
                        Text("Not confirmed")
                            .font(.caption.weight(.bold))
                    }
                    .foregroundColor(.orange)
                    .accessibilityHint(Text("It may have gone through. Check before posting it again."))
                case .failed:
                    Button {
                        Haptics.impact(.light)
                        onRetry?()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.caption)
                            Text("Retry")
                                .font(.caption.weight(.bold))
                        }
                        .foregroundColor(.red)
                    }
                    .buttonStyle(.plain)
                }
            }
            .layoutValue(key: KaPostActionRowTrailing.self, value: true)
        }
    }

    /// The heart. Its countdown, while a like is held, is `KaPostCountdownSwitch`'s.
    private var likeButton: some View {
        Button {
            Haptics.impact(.light)
            onLike()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: post.likedByMe ? "heart.fill" : "heart")
                    .font(.subheadline)
                    // The heart ducks out while the logo spins, then pops back in liked.
                    .opacity(burstVisible ? 0 : 1)
                    .overlay {
                        if burstVisible {
                            Image("KaspaLogo")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 22, height: 22)
                                .scaleEffect(burstScale)
                                .rotationEffect(.degrees(burstRotation))
                                .opacity(burstOpacity)
                                .allowsHitTesting(false)
                        }
                    }
                if post.likes > 0 {
                    Text("\(post.likes)")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
            }
            // Never wraps; may truncate when even the row's tightest gap can't fit it
            // (`KaPostActionRowLayout`, audit 2026-11-24 #24).
            .fixedSize(horizontal: false, vertical: true)
            .foregroundColor(post.likedByMe ? .red : .secondary)
        }
        .buttonStyle(.plain)
        // A name, the count and whether it's on, not the symbol's name (audit 2026-12-10-3 M10).
        .accessibilityLabel(Text(verbatim: AppLocalization.string("Like")))
        .accessibilityValue(post.likes > 0 ? Text(verbatim: "\(post.likes)") : Text(verbatim: ""))
        .accessibilityAddTraits(post.likedByMe ? .isSelected : [])
    }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Compiled ONCE - this used to be built inline in the linkify pass, i.e. a fresh
    /// NSRegularExpression compile per cell per render.
    private static let mentionRegex = try? NSRegularExpression(
        pattern: "(^|[\\s(\\[{<\"'])@([a-z0-9-]+(?:\\.[a-z0-9-]+)*)",
        options: [.caseInsensitive]
    )

    /// AttributedString is a value type, so cache entries ride in a class box for NSCache.
    private final class LinkifiedBox {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }
    /// Linkified output cached by post text: data detection + mention matching over up to 25k
    /// characters is far too expensive to redo on every body pass while scrolling. Keyed by
    /// content, so edits/refreshes that keep the text hit the cache.
    private static let linkifiedCache: NSCache<NSString, LinkifiedBox> = {
        let cache = NSCache<NSString, LinkifiedBox>()
        cache.countLimit = 400
        return cache
    }()

    /// Post text ready to render: KaChat markdown applied (see `KaPostsMarkdown`), detected URLs
    /// and @mentions made tappable. Cached by SOURCE content - see `linkifiedCache`.
    static func linkified(_ text: String) -> AttributedString {
        let key = text as NSString
        if let cached = linkifiedCache.object(forKey: key) { return cached.value }
        // Markdown first: it decides what the text actually READS as (markers gone, bullets and
        // numbers materialised), and the linkifier's offsets have to be into that string, not the
        // source. Its spans are then layered on top.
        let rendered = KaPostsMarkdown.render(text)
        let built = Self.styled(rendered.text, spans: rendered.spans, isTappable: true)
        linkifiedCache.setObject(LinkifiedBox(built), forKey: key)
        return built
    }

    /// The key the author signed for a post's only @token: one token in the text and one signed
    /// key besides a reply's parent author (whom K signs on every reply). Nil when that isn't
    /// plain (a reply whose parent author isn't known, several tokens or keys), so a tapped
    /// mention never opens someone it wasn't signed for (audit 2026-12-17-2).
    static func keySignedForOnlyMention(_ post: KaPostsView.DraftPost) -> String? {
        if post.parentRemoteId != nil, post.parentPosterPubkey == nil { return nil }
        guard KaPostsView.mentionTokens(in: KaPostsMarkdown.render(post.text).text).count == 1 else { return nil }
        let parent = post.parentPosterPubkey.map(KaPostsChainPosts.xOnly)
        let own = Set(post.mentionedPubkeys.map(KaPostsChainPosts.xOnly)).subtracting(parent.map { [$0] } ?? [])
        guard own.count == 1 else { return nil }
        return post.mentionedPubkeys.first { KaPostsChainPosts.xOnly($0) == own.first }
    }

    /// How one character is drawn.
    private struct Look: Equatable {
        /// 0: as the text around it, else 1 + bold (2), italic (4), small (8).
        var font: UInt8 = 0
        var color: UInt8 = 0
        var underlined = false
        var struck = false
        /// Its place in the links found, or -1.
        var link = -1
        var mention = -1

        static let accent: UInt8 = 1
        static let secondary: UInt8 = 2
    }

    /// `text` with its links, @mentions and markdown, built in one pass from its start: each link, mention and style used to be
    /// counted out from the start of the text again, and a long reply full of them held the thread up (audit 2026-12-31).
    ///
    /// A mention is an identity, not prose: it always looks the same so it stays recognisable at a glance, and formatting never
    /// applies to it. `**@alice.kas** ships it` bolds "ships it" and leaves the mention alone. Tappable, it carries a
    /// kachat-mention:// link that KaPostsView's OpenURLAction resolves to that user's profile, and "@alice.kachat" is drawn as
    /// "@alice": the ending is never shown (owner, 2026-11-26), though its link names the whole token.
    /// An explicit `[label](url)` link wins over whatever the URL detector made of the same characters.
    private static func styled(_ text: String, spans: [KaPostsMarkdown.Span], isTappable: Bool) -> AttributedString {
        let indices = Array(text.indices) + [text.endIndex]
        let total = indices.count - 1
        guard total > 0 else { return AttributedString(text) }
        let whole = NSRange(location: 0, length: (text as NSString).length)
        /// The character this place in the text is in.
        func offset(of index: String.Index) -> Int {
            var low = 0, high = total
            while low < high {
                let middle = (low + high) / 2
                if indices[middle] < index { low = middle + 1 } else { high = middle }
            }
            return low
        }
        func characters(_ range: NSRange) -> Range<Int>? {
            guard let found = Range(range, in: text) else { return nil }
            let start = offset(of: found.lowerBound), end = offset(of: found.upperBound)
            return start < end ? start..<end : nil
        }

        var looks = [Look](repeating: Look(), count: total)
        var links: [URL] = []
        if isTappable, let linkDetector {
            for match in linkDetector.matches(in: text, options: [], range: whole) {
                guard let url = match.url, let range = characters(match.range) else { continue }
                links.append(url)
                for at in range {
                    looks[at].link = links.count - 1
                    looks[at].underlined = true
                }
            }
        }
        var mentions: [Range<Int>] = []
        for match in mentionRegex?.matches(in: text, options: [], range: whole) ?? [] {
            let name = match.range(at: 2)
            // the '@' too
            guard name.location > 0,
                  let range = characters(NSRange(location: name.location - 1, length: name.length + 1)) else { continue }
            mentions.append(range)
            var link: Int?
            if isTappable, MentionsFeature.enabled {
                // the whole token, ending included: "@bob.kas" stays a .kas mention, "@bob" and
                // "@bob.kachat" resolve .kachat first (KaPostsView.mentionAddress)
                let domain = (text as NSString).substring(with: name).lowercased()
                if let url = URL(string: "kachat-mention://\(domain)") {
                    links.append(url)
                    link = links.count - 1
                }
            }
            for at in range {
                looks[at].mention = mentions.count - 1
                if isTappable, MentionsFeature.enabled { looks[at].color = Look.accent }
                if let link { looks[at].link = link }
            }
        }
        for span in spans where span.start < span.end && span.end <= total && span.start >= 0 {
            let style = span.style
            var linked: Int?
            if isTappable, let link = style.link {
                links.append(link)
                linked = links.count - 1
            }
            for at in span.start..<span.end where looks[at].mention < 0 {
                looks[at].font = 1 | (style.bold ? 2 : 0) | (style.italic ? 4 : 0) | (style.subtext ? 8 : 0)
                if style.subtext { looks[at].color = Look.secondary }
                if style.underline || style.link != nil { looks[at].underlined = true }
                if style.strikethrough { looks[at].struck = true }
                if style.link != nil { looks[at].color = Look.accent }
                if let linked { looks[at].link = linked }
            }
        }

        var built = AttributedString()
        var start = 0
        while start < total {
            let look = looks[start]
            var end = start + 1
            while end < total, looks[end] == look { end += 1 }
            var piece = String(text[indices[start]..<indices[end]])
            if look.mention >= 0, look.link >= 0, links[look.link].scheme == "kachat-mention",
               mentions[look.mention] == start..<end, piece.lowercased().hasSuffix(".kachat") {
                piece.removeLast(7)
            }
            var part = AttributedString(piece)
            if look.font != 0 {
                var font: Font = look.font & 8 != 0 ? .footnote : .body
                if look.font & 2 != 0 { font = font.bold() }
                if look.font & 4 != 0 { font = font.italic() }
                part.font = font
            }
            if look.color != 0 { part.foregroundColor = look.color == Look.accent ? .accentColor : .secondary }
            if look.underlined { part.underlineStyle = .single }
            if look.struck { part.strikethroughStyle = .single }
            if look.link >= 0 { part.link = links[look.link] }
            built.append(part)
            start = end
        }
        return built
    }

    /// A quoted post's text for a preview card: markdown styling applied, but nothing tappable.
    ///
    /// Without this the card showed the raw `**markers**` the author typed. Links are deliberately
    /// left inert - the card is itself a button through to the quoted post, and a tappable link
    /// inside it would compete with that.
    static func markdownPreview(_ text: String) -> AttributedString {
        // A card shows five lines at most, so only the start of the text is rendered: a
        // 25,000-character quoted post isn't parsed in full on the main thread for every card.
        let source = String(text.prefix(markdownPreviewMaxCharacters))
        let key = source as NSString
        if let cached = markdownPreviewCache.object(forKey: key) { return cached.value }
        let rendered = KaPostsMarkdown.render(source)
        let attributed = rendered.hasFormatting
            ? Self.styled(rendered.text, spans: rendered.spans, isTappable: false) : AttributedString(rendered.text)
        markdownPreviewCache.setObject(LinkifiedBox(attributed), forKey: key)
        return attributed
    }

    /// How much of a quoted post's text a quote card renders.
    static let markdownPreviewMaxCharacters = 1_200

    /// Same reasoning as `linkifiedCache`: a quote card re-rendered the markdown of its quoted
    /// post on every body pass. Keyed by source text.
    private static let markdownPreviewCache: NSCache<NSString, LinkifiedBox> = {
        let cache = NSCache<NSString, LinkifiedBox>()
        cache.countLimit = 400
        return cache
    }()

    /// Takes the icon's place while the action is held: it hasn't gone to the network yet, so
    /// tapping cancels it.
    ///
    /// Deliberately NO seconds here. The ticking number belongs in the undo toast, which is the
    /// one place it can be read without hunting for the row it came from; on the icon it turned
    /// a static engagement row into several digits counting down at once, and re-rendered the
    /// cell four times a second while it did. The row just says "you can still take this back".
    private func countdownButton(key: String) -> some View {
        Button {
            Haptics.impact(.light)
            KaPostsActionScheduler.shared.cancel(key: key)
        } label: {
            Image(systemName: "arrow.uturn.backward")
                .font(.caption2.weight(.bold))
                .foregroundColor(.orange)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().stroke(Color.orange.opacity(0.55), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(AppLocalization.string("Undo"))  // (audit 2026-12-10-6 L)
    }

    /// Manual keyframes (iOS 16-safe): pop in with a spring, one full spin, then dissolve back
    /// down to the (now red) heart.
    private func runLikeBurst() {
        burstVisible = true
        burstScale = 0.2
        burstRotation = 0
        burstOpacity = 0
        withAnimation(.spring(response: 0.3, dampingFraction: 0.6)) {
            burstScale = 1.5
            burstOpacity = 1
        }
        withAnimation(.easeInOut(duration: 0.55)) {
            burstRotation = 360
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
            withAnimation(.easeIn(duration: 0.18)) {
                burstOpacity = 0
                burstScale = 0.5
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) {
            burstVisible = false
        }
    }

    /// X-style translate link under the post text. Absent unless the post is confidently in
    /// another language (and the OS can translate at all), so ordinary same-language feeds look
    /// exactly as they did.
    @ViewBuilder
    private var translateAffordance: some View {
        switch translation.state(for: translationKey) {
        case .none:
            if translation.canOffer(for: post.text) {
                translateLink("Translate post") {
                    translation.translate(key: translationKey, text: post.text, postId: post.remoteId)
                }
            }
        case .translating:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Translating...")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            .padding(.top, 2)
        case .translated(_, let sourceName):
            if translation.isShowingOriginal(translationKey) {
                translateLink("Show translation") {
                    translation.showTranslation(key: translationKey)
                }
            } else {
                HStack(spacing: 4) {
                    Text("Translated from \(sourceName)")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Text("-")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Button {
                        translation.showOriginal(key: translationKey)
                    } label: {
                        Text("Show original")
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(.accentColor)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 2)
            }
        case .failed:
            // A dropped connection or a server that was briefly away, so this stays a live button
            // rather than dead text: tapping again once there is a network is the fix.
            translateLink("Translation unavailable - try again") {
                translation.translate(key: translationKey, text: post.text, postId: post.remoteId)
            }
        case .unavailable(let reason):
            // Nothing a second tap can change - the pair is not served, the post is too long, the
            // post was already in the reader's language. Say so instead of inviting a retry.
            // The service's own reasons are English keys; a server message falls through as is.
            Text(AppLocalization.string(reason))
                .font(.footnote)
                .foregroundColor(.secondary)
                .padding(.top, 2)
        }
    }

    private func translateLink(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundColor(.accentColor)
        }
        .buttonStyle(.plain)
        .padding(.top, 2)
    }

    /// The post's link, and nothing else. It used to come with a quoted snippet of the post
    /// in front, which made "copy" hand over a paragraph rather than a link. The link is the
    /// whole story anyway: it unfurls a preview of the post in every chat app, opens KaChat when
    /// it is installed, and shows the post with download buttons when it is not
    /// (KACHAT_APP_LINKS.md). Shared as a URL so the share sheet treats it as one.
    private func shareURL(remoteId: String) -> URL {
        URL(string: KaChatInternalLink.kaPost(txId: remoteId).universalLinkString)
            ?? URL(string: "https://\(KaChatInternalLink.universalLinkHost)")!
    }

    /// `label` is a Localizable.strings key, read out by VoiceOver with the count as its value and
    /// `isOn` as Selected (audit 2026-12-10-3 M10).
    private func engagementButton(icon: String, count: Int, tint: Color, label: String, isOn: Bool = false,
                                  action: @escaping () -> Void) -> some View {
        Button {
            Haptics.impact(.light)
            action()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.subheadline)
                if count > 0 {
                    Text("\(count)")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
            }
            // As the heart's (audit 2026-11-24 #24).
            .fixedSize(horizontal: false, vertical: true)
            .foregroundColor(tint)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: AppLocalization.string(label)))
        .accessibilityValue(count > 0 ? Text(verbatim: "\(count)") : Text(verbatim: ""))
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    /// The full date and time a post was made, e.g. "Sep 24, 2026 at 9:27 AM" - in the language
    /// picked in K (audit 2026-12-10-3 L12).
    static func fullTimestamp(_ date: Date) -> String {
        dateFormatter(date: .medium, time: .short).string(from: date)
    }
}

/// Shows `countdown` while the action under `key` is held in its cool-down
/// (`KaPostsActionScheduler`), `idle` otherwise. Its own view so that only it observes the
/// scheduler: a cell observing it was redrawn, past `.equatable()`, whenever any post's
/// countdown started or ended.
/// Marks the action row's items that sit at its right edge (the delivery state).
private struct KaPostActionRowTrailing: LayoutValueKey {
    static let defaultValue = false
}

/// A post's action row (audit 2026-11-24 #24): one pass over items built once. Each item is
/// measured at its natural size and the row takes an 18 pt gap, else 12, else 8, whichever fits
/// the width it's offered; Dynamic Type, long counts and Retry are all in the measurement. If
/// even 8 doesn't fit, it keeps 8 and the last items give up width (their counts truncate), so
/// the row never grows wider than the post and pushes it sideways. Items marked
/// `KaPostActionRowTrailing` sit at the right edge, the rest from the left.
private struct KaPostActionRowLayout: Layout {
    private static let gaps: [CGFloat] = [18, 12, 8]

    private struct Plan {
        var gap: CGFloat
        var widths: [CGFloat]
        var heights: [CGFloat]
    }

    private func makePlan(width: CGFloat?, subviews: Subviews) -> Plan {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        var widths = sizes.map(\.width)
        var heights = sizes.map(\.height)
        let gapCount = CGFloat(max(widths.filter { $0 > 0 }.count - 1, 0))
        let natural = widths.reduce(0, +)
        guard let width, width.isFinite else {
            return Plan(gap: Self.gaps[0], widths: widths, heights: heights)
        }
        if let gap = Self.gaps.first(where: { natural + $0 * gapCount <= width }) {
            return Plan(gap: gap, widths: widths, heights: heights)
        }
        // Nothing fits: the tightest gap, and the last items (left-hand ones from the end, the
        // delivery state only after them) shrink toward their smallest width.
        let gap = Self.gaps[Self.gaps.count - 1]
        var overflow = natural + gap * gapCount - width
        let leading = subviews.indices.filter { !subviews[$0][KaPostActionRowTrailing.self] }
        let trailing = subviews.indices.filter { subviews[$0][KaPostActionRowTrailing.self] }
        for index in Array(leading.reversed()) + Array(trailing.reversed()) where overflow > 0 && widths[index] > 0 {
            let smallest = subviews[index].sizeThatFits(ProposedViewSize(width: 0, height: nil)).width
            let give = min(max(widths[index] - smallest, 0), overflow)
            guard give > 0 else { continue }
            widths[index] -= give
            overflow -= give
            heights[index] = subviews[index].sizeThatFits(ProposedViewSize(width: widths[index], height: nil)).height
        }
        return Plan(gap: gap, widths: widths, heights: heights)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let plan = makePlan(width: proposal.width, subviews: subviews)
        let height = plan.heights.max() ?? 0
        // Fills the width it's offered, as the HStack with its Spacer did.
        if let width = proposal.width, width.isFinite {
            return CGSize(width: width, height: height)
        }
        let gapCount = CGFloat(max(plan.widths.filter { $0 > 0 }.count - 1, 0))
        return CGSize(width: plan.widths.reduce(0, +) + plan.gap * gapCount, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let plan = makePlan(width: bounds.width, subviews: subviews)
        var x = bounds.minX
        for index in subviews.indices where !subviews[index][KaPostActionRowTrailing.self] {
            let width = plan.widths[index]
            subviews[index].place(
                at: CGPoint(x: x, y: bounds.midY),
                anchor: .leading,
                proposal: ProposedViewSize(width: width, height: nil)
            )
            if width > 0 { x += width + plan.gap }
        }
        var trailingX = bounds.maxX
        for index in subviews.indices.reversed() where subviews[index][KaPostActionRowTrailing.self] {
            let width = plan.widths[index]
            subviews[index].place(
                at: CGPoint(x: trailingX, y: bounds.midY),
                anchor: .trailing,
                proposal: ProposedViewSize(width: width, height: nil)
            )
            if width > 0 { trailingX -= width + plan.gap }
        }
    }
}

private struct KaPostCountdownSwitch<Idle: View, Countdown: View>: View {
    let key: String
    let idle: () -> Idle
    let countdown: () -> Countdown
    @ObservedObject private var scheduler = KaPostsActionScheduler.shared

    init(key: String, @ViewBuilder idle: @escaping () -> Idle, @ViewBuilder countdown: @escaping () -> Countdown) {
        self.key = key
        self.idle = idle
        self.countdown = countdown
    }

    var body: some View {
        if scheduler.deadlines[key] != nil {
            countdown()
        } else {
            idle()
        }
    }
}

/// The bell beside Follow: notified when this author posts (`KaPostsWatchStore`). Observes the
/// store itself, so a bell tapped on one post doesn't redraw every visible cell.
private struct KaPostBellButton: View {
    let address: String
    let onTap: () -> Void
    @ObservedObject private var watchStore = KaPostsWatchStore.shared

    init(address: String, onTap: @escaping () -> Void) {
        self.address = address
        self.onTap = onTap
    }

    var body: some View {
        let watching = watchStore.isWatching(address)
        Button(action: onTap) {
            Image(systemName: watching ? "bell.fill" : "bell")
                .font(.caption.weight(.bold))
                .foregroundColor(.accentColor)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(watching ? "Stop post notifications" : "Notify me when they post"))
    }
}

/// The quote card under a post. A plain repost is a quote with no words, so a repost OF a
/// repost used to show the middle reposter's name over an empty card. Here a card whose post
/// has no words shows the post that one reposted instead, as X does, looked up once
/// (`KaPostRepostOrigins`); a tap opens that original.
private struct KaPostQuotedEmbed: View {
    typealias QuotedRef = KaPostsView.DraftPost.QuotedRef

    let quoted: QuotedRef
    /// The parent's name and avatar for `quoted`'s author; not used once the card shows a
    /// different (original) author.
    let quotedDisplayName: String?
    let quotedAvatarURLString: String?
    let onOpenQuoted: ((String) -> Void)?
    @State private var original: QuotedRef?
    @State private var looking = false

    var body: some View {
        let shown = original ?? KaPostRepostOrigins.shared.cached(quoted) ?? quoted
        let sameAuthor = shown.posterAddress == quoted.posterAddress
        KaPostHiddenAuthorSwitch(address: shown.posterAddress) {
            if let onOpenQuoted, let id = shown.remoteId {
                Button {
                    // The end of a swipe back that began on this card isn't a tap on it: it opened the quoted
                    // post in the middle of the slide, and the swipe then closed that one instead (owner, 2026-12-25).
                    guard !KaPostsSlideDriverView.isSwiping else { return }
                    onOpenQuoted(id)
                } label: {
                    card(shown, name: sameAuthor ? quotedDisplayName : nil, avatar: sameAuthor ? quotedAvatarURLString : nil)
                }
                .buttonStyle(.plain)
            } else {
                card(shown, name: sameAuthor ? quotedDisplayName : nil, avatar: sameAuthor ? quotedAvatarURLString : nil)
            }
        }
        .task(id: quoted.remoteId) {
            guard original == nil, KaPostRepostOrigins.isPlainRepost(quoted),
                  KaPostRepostOrigins.shared.cached(quoted) == nil else { return }
            looking = true
            original = await KaPostRepostOrigins.shared.original(of: quoted)
            looking = false
        }
    }

    /// Reads shared services WITHOUT observing them (plain singleton reads create no
    /// subscription).
    static func name(of address: String) -> String {
        guard !address.isEmpty else { return AppLocalization.string("Unknown") }
        if let assigned = ContactsManager.shared.getContact(byAddress: address)?.assignedName {
            return KaPostsView.displayKasName(assigned)
        }
        // Who they are: their .kachat name (a .kas domain isn't identity since 5.2).
        if let name = KachatLive.identityName(address) { return name }
        return Contact.generateDefaultAlias(from: address)
    }

    private func card(_ shown: QuotedRef, name: String?, avatar: String?) -> some View {
        let displayName = name ?? Self.name(of: shown.posterAddress)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                KNSAvatarView(
                    avatarURLString: avatar,
                    fallbackText: displayName,
                    size: 20,
                    contactAddress: shown.posterAddress
                )
                Text(displayName)
                    .font(.caption.weight(.bold))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            if looking && KaPostRepostOrigins.isPlainRepost(shown) {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(KaPostCellView.markdownPreview(shown.text))
                    .font(.subheadline)
                    .foregroundColor(.primary)
                    .lineLimit(5)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
        )
        .padding(.top, 2)
    }
}

/// What a plain repost reposted. A repost goes on chain as a quote with no words, and the
/// indexer's quote reference carries only the quoted post's own words, so a repost of a repost
/// names the middle reposter with nothing to show. This follows the chain (up to 5 reposts
/// deep) to the first post with words: the indexer's `get-post`, else the chain. Answers are
/// kept for the run; a failed lookup is tried again after 2 minutes.
@MainActor
final class KaPostRepostOrigins {
    typealias QuotedRef = KaPostsView.DraftPost.QuotedRef
    static let shared = KaPostRepostOrigins()

    private var found: [String: QuotedRef] = [:]
    /// Insertion order of `found`, oldest first: both maps are capped (audit 2026-11-29), so a
    /// long session scrolling the feeds doesn't grow them for good.
    private var foundOrder: [String] = []
    private static let foundLimit = 1_000
    private var failedAt: [String: Date] = [:]
    private static let failedLimit = 500
    private var running: [String: Task<QuotedRef?, Never>] = [:]

    /// A repost of a repost was followed to its post (`KaPostsView.presentingReposts` reads that).
    static let originFound = Notification.Name("kaPostRepostOriginFound")

    static func isPlainRepost(_ quoted: QuotedRef) -> Bool {
        guard let id = quoted.remoteId, !id.isEmpty else { return false }
        return quoted.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func cached(_ quoted: QuotedRef) -> QuotedRef? {
        guard let id = quoted.remoteId else { return nil }
        return found[id]
    }

    func original(of quoted: QuotedRef) async -> QuotedRef? {
        guard Self.isPlainRepost(quoted), let id = quoted.remoteId else { return nil }
        if let hit = found[id] { return hit }
        if let failed = failedAt[id], Date().timeIntervalSince(failed) < 120 { return nil }
        if let task = running[id] { return await task.value }
        let task = Task { await Self.follow(from: id) }
        running[id] = task
        let result = await task.value
        running[id] = nil
        if let result {
            if found[id] == nil { foundOrder.append(id) }
            found[id] = result
            // a repost of a repost now stands for another post: the feed folds repeat reposts again
            NotificationCenter.default.post(name: Self.originFound, object: nil)
            failedAt[id] = nil
            if foundOrder.count > Self.foundLimit {
                let dropped = foundOrder.prefix(foundOrder.count - Self.foundLimit)
                dropped.forEach { found[$0] = nil }
                foundOrder.removeFirst(dropped.count)
            }
        } else {
            let now = Date()
            failedAt[id] = now
            // A failure only counts for its 2 minutes: past the cap, expired ones go, then the oldest.
            if failedAt.count > Self.failedLimit {
                failedAt = failedAt.filter { now.timeIntervalSince($0.value) < 120 }
                if failedAt.count > Self.failedLimit {
                    let oldest = failedAt.sorted { $0.value < $1.value }.prefix(failedAt.count - Self.failedLimit)
                    oldest.forEach { failedAt[$0.key] = nil }
                }
            }
        }
        return result
    }

    private static func follow(from id: String) async -> QuotedRef? {
        var current = id
        var seen: Set<String> = [id]
        for _ in 0..<5 {
            guard let next = await quote(of: current) else { return nil }
            guard isPlainRepost(next) else { return next }
            guard let nextId = next.remoteId, seen.insert(nextId).inserted else { return nil }
            current = nextId
        }
        return nil
    }

    /// The post `id` quotes, or nil when it quotes nothing or can't be read.
    private static func quote(of id: String) async -> QuotedRef? {
        var isMissing = false
        do {
            let post = try await KaPostsAPIClient.shared.fetchPost(id: id)
            guard let quote = post.quote,
                  let pubkey = quote.referencedSenderPubkey,
                  let address = KaPostsAPIClient.kaspaAddress(fromPubkey: pubkey) else { return nil }
            return QuotedRef(
                remoteId: quote.referencedContentId,
                text: KaPostsAPIClient.stripMarker(quote.decodedMessage ?? ""),
                posterAddress: address,
                timestamp: nil,
                posterPubkey: pubkey
            )
        } catch {
            isMissing = (error as? KaPostsAPIClient.KaPostsAPIError)?.isNotFound == true
        }
        // The indexer is down or hasn't caught up: the chain has every post. One it says isn't there was deleted, unless it's new.
        guard let record = await KaPostChainReader.fetch(txId: id), !isMissing || record.isNew,
              record.action == "quote", let quotedId = record.referencedId,
              let quoted = await KaPostChainReader.fetchUnlessDeleted(txId: quotedId),
              let address = KaPostsAPIClient.kaspaAddress(fromPubkey: quoted.authorPubkey) else { return nil }
        return QuotedRef(
            remoteId: quotedId,
            text: quoted.message,
            posterAddress: address,
            timestamp: quoted.blockTimeMillis.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) },
            posterPubkey: quoted.authorPubkey
        )
    }
}

/// A quote card's author check: the feeds drop a hidden person's own posts, but someone else
/// quoting them put their text and avatar back in front of you. Observes the moderation store
/// itself (it changes only on a mute or block), so the cell around it doesn't have to.
private struct KaPostHiddenAuthorSwitch<Shown: View>: View {
    let address: String
    let shown: () -> Shown
    @ObservedObject private var moderation = KaPostsModerationStore.shared

    init(address: String, @ViewBuilder shown: @escaping () -> Shown) {
        self.address = address
        self.shown = shown
    }

    var body: some View {
        if moderation.isHidden(address) {
            // Someone you muted or blocked: no text, name or avatar, and no way in.
            Text("You muted or blocked this account")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
                )
                .padding(.top, 2)
        } else {
            shown()
        }
    }
}

/// Content-based render skipping (used via `.equatable()` at the list call sites): the cell's
/// ~15 closure parameters defeat SwiftUI's automatic field comparison, so without this every
/// parent body pass re-ran every visible cell's body. Compare the fields that actually change
/// pixels; for the optional affordances only PRESENCE matters (nil hides the control).
extension KaPostCellView: Equatable {
    static func == (lhs: KaPostCellView, rhs: KaPostCellView) -> Bool {
        lhs.post == rhs.post &&
        lhs.displayName == rhs.displayName &&
        lhs.avatarURLString == rhs.avatarURLString &&
        lhs.isFollowing == rhs.isFollowing &&
        lhs.commentCount == rhs.commentCount &&
        lhs.truncatesLongText == rhs.truncatesLongText &&
        lhs.isFocused == rhs.isFocused &&
        lhs.replyingTo == rhs.replyingTo &&
        lhs.repostLine == rhs.repostLine &&
        (lhs.onOpenReposter == nil) == (rhs.onOpenReposter == nil) &&
        lhs.quotedDisplayName == rhs.quotedDisplayName &&
        lhs.quotedAvatarURLString == rhs.quotedAvatarURLString &&
        (lhs.onComment == nil) == (rhs.onComment == nil) &&
        (lhs.onOpenThread == nil) == (rhs.onOpenThread == nil) &&
        (lhs.onRetry == nil) == (rhs.onRetry == nil) &&
        (lhs.onViewEngagement == nil) == (rhs.onViewEngagement == nil) &&
        (lhs.onTip == nil) == (rhs.onTip == nil) &&
        (lhs.onRepostAction == nil) == (rhs.onRepostAction == nil) &&
        (lhs.onOpenQuoted == nil) == (rhs.onOpenQuoted == nil) &&
        (lhs.onEdit == nil) == (rhs.onEdit == nil) &&
        (lhs.onDelete == nil) == (rhs.onDelete == nil) &&
        (lhs.onPollVote == nil) == (rhs.onPollVote == nil)
    }
}

// MARK: - Quick tip

/// Posts an instant tip is out on, by post id. Shared by every KaPostsView (the Feed and Profile
/// tabs each have one), so no screen can start a second tip on the same post.
@MainActor
final class KaPostsTipHolds {
    static let shared = KaPostsTipHolds()

    /// A tip with no answer can still land for at least this long.
    private static let holdSeconds: TimeInterval = 2 * 60
    /// A put-off tip whose waiting payment couldn't be found in its chat: held this long instead.
    private static let deferredFallbackSeconds: TimeInterval = 30 * 60

    private enum Hold {
        case timed(until: Date, message: String)
        /// Put off until its coins confirm (`sendPayment` returned nil). ChatService retries it for
        /// up to 30 minutes, so the post stays held while that payment is still waiting in the chat:
        /// it ends once the payment goes out or fails, or the account changes (which drops the
        /// retry).
        case deferred(paymentId: UUID, contactAddress: String, owner: String?, message: String)
    }

    private var sending: Set<UUID> = []
    private var held: [UUID: Hold] = [:]

    private init() {}

    func isSending(_ postId: UUID) -> Bool { sending.contains(postId) }

    /// What to say while `postId` is still held; nil once it can be tipped again.
    func heldMessage(_ postId: UUID) -> String? {
        guard let entry = held[postId] else { return nil }
        switch entry {
        case let .timed(until, message):
            guard until > Date() else {
                held[postId] = nil
                return nil
            }
            return message
        case let .deferred(paymentId, contactAddress, owner, message):
            guard Self.isStillWaiting(paymentId: paymentId, contactAddress: contactAddress, owner: owner) else {
                held[postId] = nil
                return nil
            }
            return message
        }
    }

    func beginSending(_ postId: UUID) { sending.insert(postId) }

    /// Settled either way: sent, or failed with nothing on the network.
    func finish(_ postId: UUID) { sending.remove(postId) }

    /// Not settled: the post stays blocked after the send has returned.
    func hold(_ postId: UUID, message: String) {
        sending.remove(postId)
        held[postId] = .timed(until: Date().addingTimeInterval(Self.holdSeconds), message: message)
    }

    /// Put off until its coins confirm: held while the waiting payment (the newest pending
    /// payment to `contactAddress` made since `since`) may still go out.
    func holdDeferred(_ postId: UUID, contactAddress: String, since: Date, message: String) {
        sending.remove(postId)
        if let paymentId = Self.waitingPaymentId(contactAddress: contactAddress, since: since) {
            held[postId] = .deferred(paymentId: paymentId, contactAddress: contactAddress,
                                     owner: WalletManager.shared.currentWallet?.publicAddress, message: message)
        } else {
            held[postId] = .timed(until: Date().addingTimeInterval(Self.deferredFallbackSeconds), message: message)
        }
    }

    private static func waitingPaymentId(contactAddress: String, since: Date) -> UUID? {
        let threshold = since.addingTimeInterval(-1)
        let messages = ChatService.shared.conversations
            .first { $0.contact.address == contactAddress }?.messages ?? []
        return messages
            .filter { $0.isOutgoing && $0.messageType == .payment && $0.deliveryStatus == .pending && $0.timestamp >= threshold }
            .max { $0.timestamp < $1.timestamp }?
            .id
    }

    private static func isStillWaiting(paymentId: UUID, contactAddress: String, owner: String?) -> Bool {
        // ChatService drops a waiting payment's retry once another account is active.
        guard WalletManager.shared.currentWallet?.publicAddress == owner else { return false }
        guard let message = ChatService.shared.conversations
            .first(where: { $0.contact.address == contactAddress })?
            .messages.first(where: { $0.id == paymentId }) else { return false }
        return message.deliveryStatus == .pending
    }
}

/// Posts with a like, dislike or delete on its way to the network, by the post's transaction id
/// (a local card and its feed twin are one post on chain). Shared like `KaPostsTipHolds`: with
/// no cool-down, a second tap while the first is still submitting would send a second
/// transaction, and votes landing out of order could leave the opposite of what was tapped
/// last. While one is out, more taps on that post are ignored.
@MainActor
final class KaPostsActionHolds {
    static let shared = KaPostsActionHolds()

    private var voting: Set<String> = []
    private var deleting: Set<String> = []

    private init() {}

    func isVoting(_ remoteId: String?) -> Bool {
        guard let remoteId else { return false }
        return voting.contains(remoteId)
    }
    func beginVote(_ remoteId: String) { voting.insert(remoteId) }
    func endVote(_ remoteId: String) { voting.remove(remoteId) }

    func isDeleting(_ remoteId: String?) -> Bool {
        guard let remoteId else { return false }
        return deleting.contains(remoteId)
    }
    func beginDelete(_ remoteId: String) { deleting.insert(remoteId) }
    func endDelete(_ remoteId: String) { deleting.remove(remoteId) }

    /// A follow or unfollow going out, by the followed address: more Follow taps on that
    /// person are ignored until it ends, so rapid taps can't send several transactions.
    private var following: Set<String> = []
    func isFollowSubmitting(_ address: String) -> Bool { following.contains(address.lowercased()) }
    func beginFollow(_ address: String) { following.insert(address.lowercased()) }
    func endFollow(_ address: String) { following.remove(address.lowercased()) }

    /// A plain repost or Remove repost going out, by post id: same rule.
    private var reposting: Set<String> = []
    func isReposting(_ remoteId: String?) -> Bool {
        guard let remoteId else { return false }
        return reposting.contains(remoteId)
    }
    func beginRepost(_ remoteId: String) { reposting.insert(remoteId) }
    func endRepost(_ remoteId: String) { reposting.remove(remoteId) }

    /// A poll vote going out, by the poll's id: same rule, or a second tap paid for another vote.
    private var pollVoting: Set<String> = []
    func isPollVoting(_ remoteId: String) -> Bool { pollVoting.contains(remoteId) }
    func beginPollVote(_ remoteId: String) { pollVoting.insert(remoteId) }
    func endPollVote(_ remoteId: String) { pollVoting.remove(remoteId) }
}

/// Tip, by Tip In (KaPost > Settings): Kaspa opens `KaPostTipSheet`; kUSDT opens the kUSDT send
/// (`TokenSendView`) to the poster's chatting address; Ask Each Time (nil) asks "What are you
/// tipping in?" first, as the Wallet's Send asks what you are sending. A kUSDT tip is a plain
/// kUSDT send and isn't counted on the post: Trestly's builder sets the transaction's payload,
/// so it can't carry KaPost's tip record (KAPOSTS_INDEXER.md 5.11).
struct KaPostTipFlow: View {
    let address: String
    let displayName: String
    var tip: KaPostTip? = nil
    var initialError: String? = nil
    var onTipped: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var walletManager = WalletManager.shared
    @ObservedObject private var tokens = TokenWallet.shared
    /// What Tips From holds, when it's a spending address: the Kaspa row shows what a tip is paid from (audit 2026-12-08-6
    /// L40). nil while unknown.
    @State private var tipSourceSompi: UInt64?
    @State private var choice: KaPostsTipAsset?

    init(address: String, displayName: String, tip: KaPostTip?, initialError: String?,
         asset: KaPostsTipAsset?, onTipped: (() -> Void)?) {
        self.address = address
        self.displayName = displayName
        self.tip = tip
        self.initialError = initialError
        self.onTipped = onTipped
        _choice = State(initialValue: asset)
    }

    var body: some View {
        ZStack {
            switch choice {
            case .none:
                chooser.transition(.asymmetric(insertion: .move(edge: .leading), removal: .move(edge: .leading)))
            case .kaspa:
                KaPostTipSheet(address: address, displayName: displayName, tip: tip,
                               initialError: initialError, onTipped: onTipped)
                    .transition(.move(edge: .trailing))
            case .kusdt:
                TokenSendView(token: .kusdt, tipRecipient: address, name: displayName)
                    .environmentObject(walletManager)
                    .transition(.move(edge: .trailing))
            }
        }
    }

    private var chooser: some View {
        VStack(spacing: 0) {
            SendStepHeader(titleText: Text("Tip"))
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SendStepQuestion(text: "What are you tipping in?")
                    option(
                        icon: AnyView(
                            Image("KaspaLogo")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 44, height: 44)
                                .clipShape(Circle())
                        ),
                        title: Text(verbatim: "Kaspa"),
                        subtitle: KaspaUnit.symbol,
                        amount: (KaPostsTipSourceStore.shared.index == nil ? walletManager.currentWallet?.balanceSompi : tipSourceSompi)
                            .map(KaspaUnit.amount)
                    ) { pick(.kaspa) }
                    option(
                        icon: AnyView(TokenIcon(token: .kusdt, size: 44)),
                        title: Text(verbatim: WalletToken.kusdt.symbol),
                        subtitle: tip == nil ? WalletToken.kusdt.symbol : AppLocalization.string("Not counted on the post"),
                        amount: tokens.balance(of: .kusdt).map { TokenAmount.amount($0, token: .kusdt) }
                    ) { pick(.kusdt) }
                    Text("Set what Tip sends in Settings > Chats & Posts > Tipping.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .padding(.top, 4)
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
        }
        .background(Color(.systemBackground))
        .task { await tokens.refreshIfStale() }
        .task {
            guard let index = KaPostsTipSourceStore.shared.index, let address = WalletManager.shared.spendingAddress(at: index),
                  let read = try? await NodePoolService.shared.getUtxosByAddressesSourced([address]),
                  !(read.fromRest && read.utxos.isEmpty) else { return }
            tipSourceSompi = read.utxos.reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        }
        .safeAreaInset(edge: .bottom) {
            Button { dismiss() } label: {
                Text("Cancel")
                    .font(.headline)
                    .foregroundColor(.primary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 56)
                    .background(Capsule().fill(.regularMaterial))
                    .overlay(Capsule().stroke(Color.accentColor.opacity(0.35), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    private func pick(_ next: KaPostsTipAsset) {
        Haptics.impact(.light)
        withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { choice = next }
    }

    private func option(icon: AnyView, title: Text, subtitle: String, amount: String?,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                icon
                VStack(alignment: .leading, spacing: 3) {
                    title
                        .font(.headline)
                        .foregroundColor(.primary)
                    Text(verbatim: subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 8)
                Text(verbatim: amount ?? "--")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Image(systemName: "chevron.forward")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(sendKaspaGlass(cornerRadius: 20))
            .contentShape(RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(.plain)
    }
}

/// Quick tip sheet: the same steps as every send (SendKaspaComponents), without To since the
/// recipient is the post's author: From (only when it can change - a tip on a post always comes
/// from your address), the amount on the app's keypad, then a review with the encrypted memo, the
/// fee and coin control, and swipe up to send. The send itself goes
/// through `ChatService.sendPayment`, so the destination and funding follow the exact same Chats
/// Payment Privacy rules as an in-chat payment (privacy on + pool data -> a fresh private pool
/// address; otherwise the poster's public chatting address), and the payment bubble still lands
/// in the 1:1 conversation with them.
struct KaPostTipSheet: View {
    let address: String
    let displayName: String
    /// The post being tipped: then it is a tip that names the post, paid from the chatting
    /// address only (no From choice).
    var tip: KaPostTip? = nil
    /// Why an instant tip just failed, if that is what opened this sheet.
    var initialError: String? = nil
    /// Called once the tip has gone out (the post's count goes up at once).
    var onTipped: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var portfolioViewModel = KasPriceModel.shared
    @StateObject private var fiatAmountState = KaspaFiatAmountState()

    @State private var contact: Contact?
    /// Where the tip comes from (the From pills): the chatting address by default.
    @State private var source: SendSource = .chatting
    @State private var amountInput = ""
    @State private var memo = ""
    @State private var manualUtxos: [UTXO]?
    @State private var showCoinControl = false
    @State private var availableSompi: UInt64?
    @State private var normalFeeSompi: UInt64?
    /// The fee the tip pays, worked out with the speed's extra in the shape the send builds
    /// (change too small to keep included).
    @State private var builtFeeSompi: UInt64?
    /// Why the fee couldn't be worked out: the swipe stays off until it can.
    @State private var feeError: String?
    /// Bumped by Try Again under a failed fee estimate.
    @State private var feeRetry = 0
    /// Max stopped at the coins one transaction can spend.
    @State private var maxCapped = false
    /// The latest Max request: an older one finishing late doesn't set the amount.
    @State private var maxRequest: UUID?
    @State private var isEstimatingFee = false
    @State private var isEstimatingMax = false
    @State private var isSending = false
    /// The completed tip: the swipe-up screen's confirmation shows it.
    @State private var sentTransaction: SentTransaction?
    @State private var errorMessage: String?

    // Fee tiers, mirroring WithdrawKaspaView: Normal/Fast/Priority multiply the estimated base
    // fee; the fee's Edit sets a custom total instead (never under the network minimum).
    @State private var feeTier: WithdrawFeeTier = .normal
    @State private var customExtraFeeSompi: UInt64?
    @State private var isEditingFee = false
    @State private var customFeeText = ""

    /// The step on screen; nil until the first move (then `initialStep`).
    @State private var step: Step?
    /// The From step's Choose an Address is on (its list shows), before or after a pick.
    @State private var choosingFrom = false
    /// The last move went forward: the next step comes in from the right.
    @State private var stepForward = true
    /// The amount is Max: a fee or coin change works it out again.
    @State private var usedMax = false
    /// The fee being typed on the fee screen, in KAS.
    @State private var feeDraft = ""

    /// The same memo limit as a payment in a chat.
    private static let maxMemoLength = 140

    private enum Step: Int { case from, amount, review, fee }

    /// From first: the chatting address sends a tip that counts on the post; another address
    /// sends it privately (`ChatService.sendPayment`).
    private var initialStep: Step { .from }

    /// A tip that names the post: only one from the chatting address (KAPOSTS_INDEXER.md 5.11).
    /// From another address it's a private payment, so nothing about the post goes with it.
    private var postTip: KaPostTip? { source == .chatting ? tip : nil }

    private var currentStep: Step { step ?? initialStep }

    private var amountSompi: UInt64? {
        guard let sompi = KaspaUnit.sompi(fromUserText: amountInput), sompi > 0 else { return nil }
        return sompi
    }

    private var canSend: Bool {
        amountSompi != nil && !isSending && !exceedsBalance
            && !isEstimatingMax && !isEstimatingFee && feeError == nil && totalFeeSompi != nil
    }

    /// The amount is more than the From address holds.
    private var exceedsBalance: Bool {
        guard let amountSompi, let availableSompi else { return false }
        return amountSompi > availableSompi
    }

    private var isDust: Bool {
        guard let amountSompi else { return false }
        return amountSompi < 10_000_001
    }

    /// Extra priority tip on top of the base (Normal-tier) fee - custom overrides the tier.
    private var extraFeeSompi: UInt64 {
        if let customExtraFeeSompi { return customExtraFeeSompi }
        guard let normalFeeSompi else { return 0 }
        return normalFeeSompi * (feeTier.multiplier - 1)
    }

    private var totalFeeSompi: UInt64? { builtFeeSompi }

    private func go(to next: Step) {
        dismissSystemKeyboard()
        stepForward = next.rawValue > currentStep.rawValue
        // The leaving step re-renders with the new direction before it animates out.
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { step = next }
        }
    }

    private var stepTransition: AnyTransition {
        .asymmetric(insertion: .move(edge: stepForward ? .trailing : .leading),
                    removal: .move(edge: stepForward ? .leading : .trailing))
    }

    var body: some View {
        ZStack {
            switch currentStep {
            case .from:
                fromStep.transition(stepTransition)
            case .amount:
                amountStep.transition(stepTransition)
            case .review:
                reviewStep.transition(stepTransition)
            case .fee:
                feeStep.transition(stepTransition)
            }
        }
        .presentationDetents([.large])
        .sendKaspaSheetSizing()
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(isSending)
        .onChange(of: feeTier) { _ in
            customExtraFeeSompi = nil
            isEditingFee = false
            if usedMax { setMaxAmount() }
        }
        .onChange(of: customExtraFeeSompi) { _ in
            if usedMax { setMaxAmount() }
        }
        .task {
            // Deliberately does NOT create a contact here: opening the tip sheet and
            // cancelling must leave no trace in the Chats list. The contact (and its
            // conversation) is created in send(), only once a tip is actually sent.
            contact = ContactsManager.shared.getContact(byAddress: address)
            if errorMessage == nil, let initialError { errorMessage = initialError }
            // Starts on Tips From (KaPosts > Settings); the From step can change it.
            if step == nil {
                if let chosen = SendSource.defaultTip() {
                    source = chosen
                    choosingFrom = chosen != .chatting
                } else {
                    // Tips From can't be read: the From step waits for a real choice.
                    source = .chatting
                    choosingFrom = true
                }
            }
        }
        // coins picked on one address can't pay from another
        .onChange(of: source) { _ in
            manualUtxos = nil
            if usedMax { setMaxAmount() }
        }
        // the From address's balance: the amount's Available and its check
        .task(id: source) {
            availableSompi = nil
            guard let fromAddress = source.address else { return }
            // A failed read says nothing about the balance: left unknown, not shown as 0.
            let utxos = try? await NodePoolService.shared.getUtxosByAddresses([fromAddress])
            guard !Task.isCancelled, let utxos else { return }
            // no node answered (REST alone): unknown, "--", never 0 (audit 2026-12-07-4 L14)
            if !utxos.isEmpty, utxos.allSatisfy(\.fromRest) { return }
            // what the tip can spend: not coins just spent, held or not yet usable
            availableSompi = ChatService.shared.withdrawalSpendable(await ChatService.shared.ripened(utxos)).reduce(UInt64(0)) { $0.addingSaturated($1.amount) }
        }
        // The speed and a custom fee are in the key: a bigger extra can take another coin, or no
        // longer leave change worth keeping, so the fee is priced with the extra actually paid.
        .task(id: feeEstimationKey) {
            // The last base fee is kept when there's none to show: it prices Max's speed extra.
            guard let amountSompi else {
                builtFeeSompi = nil
                coinsLeftBehind = 0
                feeError = nil
                isEstimatingFee = false
                return
            }
            isEstimatingFee = true
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            let contact = estimationContact
            let note = memo
            let index = source.spendingIndex
            let coins = manualUtxos
            func estimate(extra: UInt64) async throws -> SendFeeEstimate {
                try await ChatService.shared.estimatePaymentFee(
                    to: contact, amountSompi: amountSompi, note: note,
                    sourceSpendingIndex: index, manualUtxos: coins, extraFeeSompi: extra, tip: postTip
                )
            }
            do {
                let base = try await estimate(extra: 0)
                guard !Task.isCancelled else { return }
                let extra = customExtraFeeSompi ?? base.networkFee * (feeTier.multiplier - 1)
                var paid = base
                if extra > 0 { paid = try await estimate(extra: extra) }
                guard !Task.isCancelled else { return }
                normalFeeSompi = base.networkFee
                builtFeeSompi = paid.networkFee + paid.foldedChange
                coinsLeftBehind = paid.coinsLeftBehind
                feeError = nil
            } catch {
                guard !Task.isCancelled else { return }
                builtFeeSompi = nil
                coinsLeftBehind = 0
                feeError = UserFacingError.message(for: error)
            }
            isEstimatingFee = false
        }
        .sheet(isPresented: $showCoinControl) {
            if let fundingAddress = source.address {
                CoinControlView(fromAddress: fundingAddress, initialSelection: manualUtxos) { selection in
                    manualUtxos = selection
                    if usedMax { setMaxAmount() }
                }
            }
        }
    }

    // MARK: Step 1 - From

    /// "Where are you sending from?": Your Address, or Choose an Address with your addresses
    /// listed right here (no sheet).
    private var fromStep: some View {
        SendStepScreen(title: Text("Tip"), onCancel: { dismiss() },
                       canContinue: !(choosingFrom && source == .chatting)) {
            go(to: .amount)
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SendStepQuestion(text: "Where are you sending from?")
                    HStack(spacing: 10) {
                        SelectablePill(title: "Chatting Address", selected: !choosingFrom) {
                            choosingFrom = false
                            source = .chatting
                        }
                        SelectablePill(title: "Choose an Address", selected: choosingFrom) {
                            choosingFrom = true
                        }
                    }
                    // only a tip on a post is counted anywhere
                    if tip != nil {
                    Text(choosingFrom
                         ? "From another address the tip is private: the author gets it, and sees it in your chat, but it doesn't count on the post or name you as a tipper."
                         : "From your Chatting Address the tip counts on the post, and you're listed as a tipper.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    if choosingFrom {
                        Text("Pick which of your addresses the Kaspa leaves from.")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                        OwnAddressList(selected: source == .chatting ? nil : source.address) { picked in
                            source = picked
                            // your address picked from the list: back on its own pill
                            if picked == .chatting { choosingFrom = false }
                        }
                    } else if let fromAddress = source.address {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Chatting Address")
                                    .font(.subheadline.weight(.semibold))
                                Text(verbatim: "\(fromAddress.prefix(14))...\(fromAddress.suffix(6))")
                                    .font(.caption.monospaced())
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if let availableSompi {
                                Text(verbatim: "\(KaspaUnit.plain(availableSompi)) \(KaspaUnit.symbol)")
                                    .font(.subheadline.monospacedDigit().weight(.semibold))
                            } else {
                                ProgressView().controlSize(.small)
                            }
                        }
                        .padding(14)
                        .background(sendKaspaGlass(cornerRadius: 16))
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
        }
    }

    // MARK: Step 2 - Amount

    private var amountStep: some View {
        SendStepScreen(title: Text("Tip"),
                       onBack: amountBack,
                       onCancel: { dismiss() }, continueTitle: "Review",
                       canContinue: amountSompi != nil && !exceedsBalance && !isEstimatingMax) {
            go(to: .review)
        } content: {
            VStack(spacing: 0) {
                VStack(spacing: 8) {
                    recipientChip
                    fromChip
                }
                .padding(.horizontal, 20)
                .padding(.top, 4)

                KaspaKeypadAmountEntry(
                    fiatAmountState: fiatAmountState,
                    onAmountChange: { amountInput = $0 },
                    isEstimatingMax: isEstimatingMax,
                    footnote: amountFootnote,
                    footnoteIsError: exceedsBalance || errorMessage != nil,
                    onMax: setMaxAmount,
                    onKeyTyped: {
                        usedMax = false
                        errorMessage = nil
                    }
                )
            }
        }
    }

    private var feeEstimationKey: String {
        let manualKey = manualUtxos?.map { "\($0.outpoint.transactionId):\($0.outpoint.index)" }.sorted().joined(separator: ",") ?? ""
        return "\(amountSompi ?? 0)#\(manualKey)#\(memo)#\(source.spendingIndex ?? -1)#\(feeTier.rawValue)#\(customExtraFeeSompi.map { String($0) } ?? "")#\(feeRetry)"
    }

    /// Why Max isn't the whole balance: one transaction spends at most
    /// `maxInputsPerTransaction` coins, and this address holds more.
    private var maxCappedNote: String {
        String(format: AppLocalization.string("Max is what one transaction can carry: its largest %d coins. Compound UTXOs, under More, combines the rest."),
               locale: AppLocalization.locale, KasiaTransactionBuilder.maxInputsPerTransaction)
    }

    /// Under the typed amount: what's wrong with it, else what's available.
    private var amountFootnote: String? {
        if let errorMessage { return errorMessage }
        if exceedsBalance { return AppLocalization.string("This is more than the address you're sending from holds.") }
        if usedMax && maxCapped { return maxCappedNote }
        guard let availableSompi else { return nil }
        return KaspaUnit.label(String(format: AppLocalization.string("Available: %@ KAS"), locale: AppLocalization.locale, formatKasTrimmed(availableSompi)))
    }

    /// "To <the poster>", so the amount step says where the tip goes.
    private var recipientChip: some View {
        SendStepChip(label: "To", value: displayName)
    }

    /// Back from the amount: to From, when the tip started there.
    private var amountBack: (() -> Void)? {
        guard initialStep == .from else { return nil }
        return { go(to: .from) }
    }

    /// "From Your Address" (or the picked address), on the amount step.
    private var fromChip: some View {
        SendStepChip(label: "From", value: sourceTitle)
    }

    // MARK: Step 3 - Review

    private var reviewStep: some View {
        SwipeUpToSendScrollView(
            screenTitle: "Review",
            onCancel: { dismiss() },
            onBack: { go(to: .amount) },
            title: "Swipe up to Send",
            isBusy: isSending,
            isEnabled: canSend,
            amountSompi: amountSompi,
            recipient: displayName,
            sent: sentTransaction,
            failureMessage: errorMessage,
            onDone: {
                sentTransaction = nil
                dismiss()
            },
            action: send
        ) {
            VStack(spacing: 18) {
                reviewAmount
                    .padding(.top, 8)

                VStack(alignment: .leading, spacing: 14) {
                    // both sides with their picture, name and full address, as every send's Review
                    // (owner, 2026-12-01)
                    SendReviewParty(label: "To", address: address, name: displayName, isRecipient: true)
                    Divider()
                    if let fromAddress = source.address {
                        SendReviewParty(label: "From", address: fromAddress, fallbackName: sourceTitle)
                    } else {
                        reviewRow("From") {
                            Text(verbatim: sourceTitle).fontWeight(.semibold)
                        }
                    }
                    Divider()
                    reviewRow("Total") {
                        if let amountSompi, let totalFeeSompi {
                            Text(verbatim: "\(formatKasTrimmed(amountSompi + totalFeeSompi)) \(KaspaUnit.symbol)")
                                .fontWeight(.semibold)
                                .monospacedDigit()
                        } else if isEstimatingFee || isEstimatingMax {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(verbatim: "—").foregroundColor(.secondary)
                        }
                    }
                }
                .font(.subheadline)
                .padding(14)
                .background(sendKaspaGlass(cornerRadius: 20))

                memoField

                // The only things that can still change: the memo, the fee and the coins it spends.
                SendFeeControls(
                    feeTier: $feeTier,
                    isEditingFee: $isEditingFee,
                    customFeeText: $customFeeText,
                    isEstimatingFee: isEstimatingFee,
                    feeText: totalFeeSompi.map { "\(formatKasTrimmed($0)) \(KaspaUnit.symbol)" },
                    onStartEditing: startEditingFee,
                    onCommit: commitCustomFee,
                    // a quantum source spends every coin it has, so there's nothing to pick
                    showsCoinControl: (source.spendingIndex ?? -1) < WalletManager.quantumIndexBase,
                    coinControlSummary: coinControlSummary(manualUtxos),
                    onCoinControl: { showCoinControl = true },
                    onEditFee: openFeeEditor,
                    isCustomFee: customExtraFeeSompi != nil
                )

                if coinsLeftBehind > 0 {
                    Text(String(format: AppLocalization.string("This address holds more coins than one transaction can spend: %lld stay behind the key this send puts on chain. Send them on in another transaction right after."),
                                locale: AppLocalization.locale, Int64(coinsLeftBehind)))
                        .font(.footnote)
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let message = errorMessage ?? feeError {
                    Text(message)
                        .font(.footnote)
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                    // Without a fee the swipe stays off: a dropped connection mustn't strand it.
                    if errorMessage == nil, !isEstimatingFee {
                        Button("Try Again") { feeRetry += 1 }
                            .font(.footnote.weight(.semibold))
                    }
                } else if isDust {
                    // Said before the swipe, since a swipe can't stop to ask.
                    KaspaUnit.text("Sending less than 0.1 KAS may fail due to the network dust protection limit.")
                        .font(.footnote)
                        .foregroundColor(.orange)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    /// The tip being sent, big, with its value in your currency under it.
    private var reviewAmount: some View {
        VStack(spacing: 6) {
            Text("You're sending")
                .font(.subheadline)
                .foregroundColor(.secondary)
            if let amountSompi {
                Text(verbatim: "\(formatKasTrimmed(amountSompi)) \(KaspaUnit.symbol)")
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                if let price = portfolioViewModel.currentPriceUsd, price > 0 {
                    Text(verbatim: formatFiatAmount(Double(amountSompi) / 100_000_000.0 * price,
                                                    currency: portfolioViewModel.currentCurrency))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            } else {
                ProgressView()
                    .frame(height: 48)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func reviewRow<Value: View>(_ label: LocalizedStringKey, @ViewBuilder value: () -> Value) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .foregroundColor(.secondary)
            Spacer(minLength: 12)
            value()
                .multilineTextAlignment(.trailing)
        }
    }

    private var sourceTitle: String {
        switch source {
        case .chatting: return AppLocalization.string("Chatting Address")
        case .spending(_, _, let label): return label
        }
    }

    private var memoField: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "lock.fill")
                .font(.subheadline)
                .foregroundColor(.secondary)
            TextField("Add a memo (encrypted)", text: $memo, axis: .vertical)
                .lineLimit(1...3)
                .onChange(of: memo) { newValue in
                    if newValue.count > Self.maxMemoLength { memo = String(newValue.prefix(Self.maxMemoLength)) }
                    // the memo changes the fee, so what's left to send too (audit 2026-12-31-2 L)
                    if usedMax { setMaxAmount() }
                }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(sendKaspaGlass(cornerRadius: 22))
    }

    // MARK: Network fee (from the review)

    /// The fee editor: the whole fee typed on the keypad, Confirm back to the review.
    private var feeStep: some View {
        SendFeeEditorScreen(draft: $feeDraft, minimumSompi: normalFeeSompi,
                            onCancel: { go(to: .review) }) { typed in
            // never under the network's minimum
            guard normalFeeSompi != nil else { return }
            // past 1 KAS it asks first, as every other send (audit 2026-12-29)
            if typed > MessageFeeLimit.maxSompi {
                pendingHighFee = typed
                return
            }
            applyTypedFee(typed)
        }
        .highFeeQuestion(isPresented: pendingHighFee != nil,
                         note: AppLocalization.string("This is much more than the network needs."),
                         onUse: {
                             if let typed = pendingHighFee { applyTypedFee(typed) }
                             pendingHighFee = nil
                         },
                         onCancel: { pendingHighFee = nil })
    }

    /// A typed fee past 1 KAS, waiting for "Use a High Fee?".
    @State private var pendingHighFee: UInt64?
    /// Coins a quantum source can't fit in this tip: said on the Review.
    @State private var coinsLeftBehind = 0

    private func applyTypedFee(_ typed: UInt64) {
        guard let normalFeeSompi else { return }
        customExtraFeeSompi = typed > normalFeeSompi ? typed - normalFeeSompi : 0
        go(to: .review)
    }

    private func openFeeEditor() {
        guard let totalFeeSompi else { return }
        feeDraft = formatKasTrimmed(totalFeeSompi)
        go(to: .fee)
    }

    /// Estimation-only stand-in when the poster isn't a contact yet: fee/max sizing needs a
    /// Contact value but must NOT persist one - the real contact is only created on send().
    private var estimationContact: Contact {
        contact ?? Contact(address: address, isAutoAdded: true)
    }

    private func setMaxAmount() {
        usedMax = true
        isEstimatingMax = true
        errorMessage = nil
        let request = UUID()
        maxRequest = request
        Task {
            do {
                let max = try await ChatService.shared.estimateMaxPaymentAmount(
                    to: estimationContact, note: memo, sourceSpendingIndex: source.spendingIndex,
                    manualUtxos: manualUtxos, extraFeeSompi: extraFeeSompi,
                    feeMultiplier: customExtraFeeSompi == nil ? feeTier.multiplier : nil, tip: postTip
                )
                await MainActor.run {
                    // a newer Max (another speed tapped meanwhile) decides the amount
                    guard maxRequest == request else { return }
                    isEstimatingMax = false
                    maxCapped = max.cappedAtInputLimit
                    // Max = balance minus the send-all fee; Available keeps showing the source's
                    // full spendable balance, matching the Send Kaspa screen's semantics.
                    amountInput = fiatAmountState.setMaxKas(
                        Double(max.amountSompi) / 100_000_000.0,
                        priceInCurrency: portfolioViewModel.currentPriceUsd
                    )
                }
            } catch {
                await MainActor.run {
                    guard maxRequest == request else { return }
                    isEstimatingMax = false
                    maxCapped = false
                    errorMessage = UserFacingError.message(for: error)
                }
            }
        }
    }

    private func startEditingFee() {
        guard let totalFeeSompi else { return }
        customFeeText = formatKasTrimmed(totalFeeSompi)
        isEditingFee = true
    }

    /// Commits the manually-typed total fee. Values below the network-computed minimum are
    /// clamped up to that minimum, matching WithdrawKaspaView.
    private func commitCustomFee() {
        defer { isEditingFee = false }
        guard let normalFeeSompi, let totalSompi = KaspaUnit.sompi(fromUserText: customFeeText) else { return }
        customExtraFeeSompi = totalSompi > normalFeeSompi ? totalSompi - normalFeeSompi : 0
    }

    private func send() {
        guard let amountSompi, !isSending else { return }
        // The chat with the poster is created HERE, on an actual send - not when the
        // sheet opened - so a cancelled tip never leaves an orphan conversation.
        let recipient: Contact
        if let existing = contact ?? ContactsManager.shared.getContact(byAddress: address) {
            recipient = existing
        } else if let created = try? ContactsManager.shared.addContact(address: address, alias: "", isAutoAdded: true) {
            recipient = created
        } else {
            errorMessage = AppLocalization.string("Couldn't prepare the recipient.")
            return
        }
        contact = recipient
        _ = ChatService.shared.getOrCreateConversation(for: recipient)
        isSending = true
        errorMessage = nil
        let tipExtraFee = extraFeeSompi
        let tipMemo = memo.trimmingCharacters(in: .whitespacesAndNewlines)
        let tipUtxos = manualUtxos
        let tipSource = source.spendingIndex
        let countsOnPost = postTip != nil
        let sentTip = postTip
        let expectedFee = totalFeeSompi
        Task {
            do {
                try await SendFailureSimulation.failIfEnabled()
                let txId = try await ChatService.shared.sendPayment(
                    to: recipient, amountSompi: amountSompi, note: tipMemo, extraFeeSompi: tipExtraFee,
                    sourceSpendingIndex: tipSource, manualUtxos: tipUtxos, tip: sentTip,
                    expectedFeeSompi: expectedFee
                )
                await MainActor.run {
                    guard let txId else {
                        // Put off until the coins confirm: the retry timer sends it. The screen
                        // says so, with Done and no Try Again, which would tip twice.
                        isSending = false
                        errorMessage = SendDeferredError.message
                        return
                    }
                    Haptics.success()
                    // a private tip (another address) doesn't count on the post
                    if countsOnPost { onTipped?() }
                    isSending = false
                    sentTransaction = SentTransaction(
                        txId: txId,
                        amountSompi: amountSompi,
                        recipient: displayName
                    )
                }
            } catch {
                await MainActor.run {
                    isSending = false
                    errorMessage = UserFacingError.message(for: error)
                    // The coins changed since the Review: show the fee it would pay now.
                    if error is SendFeeChangedError { feeRetry += 1 }
                }
            }
        }
    }
}

// MARK: - Composer

/// Text-only post composer. Deliberately NO attachment affordances (no photo picker, no link
/// tools) - a KaPost is plain text, full stop.
/// The X-style anchored repost menu's choices (see KaPostCellView's popover).
enum KaPostRepostAction {
    case repost, removeRepost, quote
}

/// Reusable @mention autocomplete for the comment/reply bar - the exact same suggestion
/// source as KaPostComposerView (chatted contacts' KNS domains + a live-resolved any-KNS
/// match). Rendered above the input so the keyboard can never hide it; tapping a row
/// completes the @token in the bound text.
/// The @token being typed at the caret ("" right after "@"), lowercased, or nil. It must start
/// the text or follow whitespace or opening punctuation, so emails don't trigger it. Walks back
/// over the token only: the regex it replaced (`(^|[\s(\[{<"'])@([a-z0-9-]*)$`) scanned the whole
/// post, several times per keystroke (audit 2026-11-27 P6).
///
/// At the caret, not the end of the text (owner, 2026-11-30): editing a post puts the caret
/// inside text that's already there, and an @ typed mid-post offered nothing.
enum KaPostsMentionToken {
    private static func isTokenChar(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-")
    }

    /// The token around a collapsed caret: from its "@" up to the caret (what's typed so far) and
    /// on to the end of the word (what a completion replaces). nil for a highlighted range.
    static func token(in text: String, selection: ClosedRange<Int>) -> (replace: Range<String.Index>, query: String)? {
        guard selection.lowerBound == selection.upperBound else { return nil }
        let count = text.count
        let offset = max(0, min(selection.upperBound, count))
        // The usual case (typing at the end) costs no walk from the start.
        let caret = offset == count ? text.endIndex : text.index(text.startIndex, offsetBy: offset)
        var start = caret
        while start > text.startIndex {
            let before = text.index(before: start)
            guard isTokenChar(text[before]) else { break }
            start = before
        }
        guard start > text.startIndex else { return nil }
        let at = text.index(before: start)
        guard text[at] == "@" else { return nil }
        if at > text.startIndex {
            let lead = text[text.index(before: at)]
            guard lead.isWhitespace || "([{<\"'".contains(lead) else { return nil }
        }
        var end = caret
        while end < text.endIndex, isTokenChar(text[end]) { end = text.index(after: end) }
        return (at..<end, String(text[start..<caret]).lowercased())
    }

    static func query(in text: String, selection: ClosedRange<Int>) -> String? {
        token(in: text, selection: selection)?.query
    }

    /// Replaces the token at the caret with "@handle" and returns the caret after it, or nil when
    /// there's no token there (the text is left alone). At the end of the text a space follows;
    /// before a space the caret steps over it; before a line break or punctuation ("@al|,")
    /// nothing is added and the caret stays right after the name (K Desktop's port, 2026-11-30:
    /// it went past a line break, and wrote "@alice ,").
    static func complete(_ handle: String, in text: inout String, selection: ClosedRange<Int>) -> Int? {
        guard let token = token(in: text, selection: selection) else { return nil }
        let next: Character? = token.replace.upperBound < text.endIndex ? text[token.replace.upperBound] : nil
        let inserted = "@\(handle)"
        let replacement = next == nil ? inserted + " " : inserted
        let start = text.distance(from: text.startIndex, to: token.replace.lowerBound)
        let caret = start + replacement.count + (next == " " ? 1 : 0)
        text.replaceSubrange(token.replace, with: replacement)
        return min(caret, text.count)
    }
}

/// The inline reply box under the post you opened (X's shape): you answer where you are
/// reading, and every reply sits below it. Replying to a specific REPLY still opens the
/// composer, where that reply renders under the editor. Its text lives here, not on KaPostsView:
/// there every keystroke re-ran the whole Posts screen, the feed under it and the thread
/// (audit 2026-11-27 P2). The text reaches the thread only on Send.
/// Half-typed replies by post, for one open of a thread. Not observed: only a bar coming up reads it.
private final class KaPostUnsentReplies {
    var texts: [UUID: String] = [:]
}

private struct KaPostThreadReplyBar: View {
    let postId: UUID
    let unsent: KaPostUnsentReplies
    /// False when the reply wasn't taken: the words stay.
    let onSend: (String) -> Bool
    /// The zero-balance gate: a reply costs KAS, so with a confirmed 0 balance a tap presents
    /// the funding card instead of the keyboard.
    let onNeedsFunding: () -> Void

    @State private var text = ""
    /// Caret / highlighted range in CHARACTER offsets. Completing an @mention rewrites the text
    /// from outside the field, so the caret has to be moved with it - without this it keeps its
    /// old offset and the next keystroke lands mid-sentence.
    @State private var selection: ClosedRange<Int> = 0...0
    /// A plain Bool, not @FocusState: the editor is a UIViewRepresentable and SwiftUI's focus
    /// system cannot drive one.
    @State private var isFocused = false

    /// Kept with the letter itself: `onChange` runs a moment later, and never for the last letters
    /// before another post opened (2026-12-28).
    private var typed: Binding<String> {
        Binding(get: { text }, set: { newValue in
            text = newValue
            unsent.texts[postId] = newValue.isEmpty ? nil : newValue
        })
    }

    var body: some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(spacing: 0) {
            if MentionsFeature.enabled {
                KaPostMentionSuggestionBar(text: $text, selection: $selection)
            }
            HStack(spacing: 10) {
                MarkdownComposerField(
                    text: typed,
                    selection: $selection,
                    isFocused: $isFocused,
                    // A UILabel's text: looked up here (audit 2026-11-24 #31).
                    placeholder: AppLocalization.string("Post your reply"),
                    // Roughly four lines: past that the field scrolls instead of pushing
                    // the post you are answering off the screen.
                    maxHeight: 92
                )
                    .onChange(of: text) { newValue in
                        if KaPostsView.postLength(newValue) > KaPostsView.postCharacterLimit {
                            text = KaPostsView.clampedToPostLimit(newValue)
                        }
                        unsent.texts[postId] = newValue.isEmpty ? nil : newValue
                    }
                    .onAppear {
                        if text.isEmpty, let kept = unsent.texts[postId] { text = kept }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    // A fixed radius, not a Capsule: a capsule's corners are half its
                    // height, so a grown multi-line field curves into its own text.
                    .background(RoundedRectangle(cornerRadius: 18).fill(Color.secondary.opacity(0.12)))
                KaPostCharacterMeter(count: KaPostsView.postLength(text))
                Button {
                    guard !trimmed.isEmpty else { return }
                    Haptics.impact(.light)
                    guard onSend(trimmed) else { return }
                    text = ""
                    selection = 0...0
                    isFocused = false
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.scaled(size: 28))
                        .foregroundColor(trimmed.isEmpty ? .secondary : .accentColor)
                        // A 44 pt target around the 28 pt arrow (audit 2026-11-24 #39).
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Send"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .modifier(KaPostZeroBalanceGate { onNeedsFunding() })
        }
    }
}

private struct KaPostMentionSuggestionBar: View {
    /// Names landing redraw the list (usernames are looked up as people are considered).
    @ObservedObject private var registry = KachatNamesRegistry.shared
    @Binding var text: String
    /// The bound field's caret: the @token is the one at the caret, and completing it rewrites the
    /// text from OUTSIDE the field, so the caret is moved to just after the name.
    @Binding var selection: ClosedRange<Int>
    @State private var resolvedAnyDomain: String? = nil

    /// Read several times per keystroke; walks back from the caret over the token only.
    private var mentionQuery: String? { KaPostsMentionToken.query(in: text, selection: selection) }

    /// Computed once per body pass (body binds it to a local): it walks every contact, and the
    /// old body read it four times, including once per row inside the ForEach.
    private var suggestions: [String] {
        guard let query = mentionQuery else { return [] }
        // follows, recent posters and contacts with a username (`KaPostMentionSources`)
        return KaPostMentionSources.handles(query: query, extra: resolvedAnyDomain)
    }

    var body: some View {
        let suggestions = self.suggestions
        VStack(alignment: .leading, spacing: 0) {
            if !suggestions.isEmpty {
                let rows = VStack(alignment: .leading, spacing: 0) {
                    ForEach(suggestions, id: \.self) { domain in
                        Button {
                            var updated = text
                            if let caret = KaPostsMentionToken.complete(domain, in: &updated, selection: selection) {
                                text = updated
                                DispatchQueue.main.async { selection = caret...caret }
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Text("@")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundColor(.accentColor)
                                Text(domain)
                                    .font(.subheadline)
                                    .foregroundColor(.primary)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if domain != suggestions.last {
                            Divider()
                        }
                    }
                }
                Group {
                    if suggestions.count > 4 {
                        ScrollView { rows }.frame(height: 168)
                    } else {
                        rows
                    }
                }
                .frame(maxWidth: 280, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 14).fill(Color.primary.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.12), lineWidth: 1))
                .padding(.horizontal, 16)
                .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Anyone-with-a-KNS-domain mentions: debounce-resolve the typed @query live.
        .task(id: mentionQuery ?? "") {
            resolvedAnyDomain = nil
            guard let query = mentionQuery, query.count >= 2 else { return }
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            // anyone with a .kachat name
            let results = await NameServicesClient.shared.resolveEverywhere(query)
            guard let resolution = NameServicesClient.primary(of: results, typed: query) else { return }
            guard !Task.isCancelled, mentionQuery == query else { return }
            resolvedAnyDomain = resolution.fullName
        }
    }
}

private extension Notification.Name {
    /// A route is closing Posts' screens: every composer up saves what's written to Drafts (audit 2026-12-07 M13).
    static let kaPostsComposersKeepDrafts = Notification.Name("kaPostsComposersKeepDrafts")
}

private struct KaPostComposerView: View {
    // When quoting: the post being quoted renders X-style below the editor - you write above it.
    var quotedPost: KaPostsView.DraftPost? = nil
    var quotedDisplayName: String = ""
    var quotedAvatarURL: String? = nil
    /// When replying: the post being replied to, rendered below the editor exactly as a quote is.
    /// You write above it and can see what you are answering, instead of typing into a bar with
    /// the post scrolled off somewhere behind the keyboard.
    var replyTarget: KaPostsView.DraftPost? = nil

    /// The post shown beneath the editor, whichever kind of composer this is.
    private var sourcePost: KaPostsView.DraftPost? { replyTarget ?? quotedPost }
    let onPost: (String) -> Void
    /// Thread posting (X-style): when set (and not quoting), a + button appears once you start
    /// typing - each tap stacks the current text as a thread segment. "Post All" hands every
    /// segment here; single posts still go through `onPost`.
    var onPostThread: (([String]) -> Void)? = nil
    /// Posting a poll (question, options, closing time) - set on the new-post composer only.
    var onPostPoll: ((String, [String], Date) -> Void)? = nil
    /// Scheduling the post for later - set on the new-post composer only.
    var onSchedulePost: ((String, Date) -> Void)? = nil

    @EnvironmentObject private var settingsViewModel: SettingsViewModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.dismiss) private var dismiss
    // This view deliberately does NOT observe KNSService. The on-appear contact sweep publishes
    // once per profile that lands, and observing it here re-rendered the WHOLE composer each
    // time - including MarkdownComposerField, a UIViewRepresentable whose updateUIView then ran
    // against a live UITextView on every one of them, while the keyboard was coming up. The
    // @mention list still updates live: KaPostComposerMentionBar is its own small view and
    // observes the service itself, so a landing profile re-renders the bar and nothing else.
    @State private var text = ""
    /// The thread's other posts, in order: all but the one in the editor.
    @State private var threadSegments: [String] = []
    /// Where the editor's post sits among them when an earlier one was brought back (owner, 2026-12-30); nil is the end.
    @State private var editorIndex: Int?
    /// A KaPlay challenge link (a bot's or an arcade score's) the post carries. It is taken out of
    /// the text and shown as the card the feed will draw, so the composer previews the post
    /// rather than showing the raw link (owner, 2026-11-24); it goes back on the end when posted.
    @State private var attachedChallenge: String?
    /// The text the link previews are worked out from: the editor's, a moment after typing stops,
    /// so a link half typed doesn't fetch a preview for every letter.
    @State private var previewSource = ""
    /// The fee row's estimate, worked out with the link previews once typing pauses
    /// (`refreshFeeEstimate`): it encodes the post and prices it, which ran on every keystroke
    /// (audit 2026-11-27 P6).
    @State private var feeEstimate: UInt64?
    /// The fee line tapped: the Network Fee panel at the bottom (owner, 2026-12-08, as chats have it).
    @State private var showFeePanel = false
    @State private var feePanelEditing = false
    @State private var postFeeTier: WithdrawFeeTier = .normal
    /// The post's own fee times this; 1 is the network's.
    @State private var postFeeScale: Double = 1
    @State private var feeDraft = ""
    /// What the panel found when it opened: Cancel puts it back (audit 2026-12-08-2 L4).
    @State private var postFeeSnapshot: (tier: WithdrawFeeTier, scale: Double)?
    /// A speed whose fee passes 0.01 KAS, waiting for "Use a High Fee?" (audit 2026-12-08-2 M3).
    @State private var pendingHighPostScale: Double?
    /// A live KNS resolution of the CURRENT @query - lets you mention anyone with a KNS
    /// domain, not just chatted contacts (those come from the local cache).
    @State private var resolvedAnyDomain: String?
    /// A plain Bool, not @FocusState: the editor is a UIViewRepresentable now (see
    /// `MarkdownComposerField`) and SwiftUI's focus system cannot drive one.
    @State private var isFocused = false
    /// Caret / highlighted range in the editor, in character offsets - what the formatting
    /// toolbar acts on.
    @State private var selection: ClosedRange<Int> = 0...0
    /// Set when this composer was opened from a saved draft, so re-saving updates that draft
    /// rather than piling up a new one each time.
    var editingDraftId: UUID? = nil
    /// Editing an existing post's text (the two-hour window): no threading, no quote or reply
    /// framing, "Save" instead of "Post", and closing discards rather than offering a draft.
    var editingPost: Bool = false
    /// Editing a scheduled post that hasn't gone out (owner, 2026-12-01): its text and time,
    /// "Save" through `onSchedulePost`. No poll or thread, the time can't be cleared, and
    /// closing discards the changes.
    var editingScheduled: Bool = false
    /// The scheduled post's time, when editing one.
    var initialScheduledAt: Date? = nil
    /// Prefilled when reopening a draft, or with the current text of a post being edited.
    var initialText: String = ""
    var initialThreadSegments: [String] = []
    /// An undone poll's options: the composer reopens with Poll on and these filled in.
    var initialPollOptions: [String] = []
    /// How long a draft poll's voting stays open; a day when it doesn't say.
    var initialPollHours: Int? = nil
    /// A draft's source post hasn't loaded: why, and Post is off until it has.
    var sourceNotice: String? = nil
    /// What a reopened draft points at, for saving it again while its source hasn't loaded.
    var keptQuotedRemoteId: String? = nil
    var keptReplyRemoteId: String? = nil
    /// The X, for the Save Draft / Discard panel to grow from.
    @State private var closeAnchor = KaPostPanelAnchor.Reference()
    /// Closing with something written: keep it in Drafts, or throw it away, or Cancel to go on writing.
    private var closeChoices: [FloatingActionMenu.Item] {
        [
            .init(title: "Save Draft", hint: "Keep it in Drafts to finish later.", icon: "square.and.arrow.down", showsHint: true) {
                saveDraft()
                dismiss()
            },
            .init(title: "Discard", hint: "Throw this away.", icon: "trash", isDestructive: true, showsHint: true) {
                dismiss()
            },
            .init(title: "Cancel", icon: "xmark"),
        ]
    }
    @ObservedObject private var draftStore = KaPostsDraftStore.shared
    // Poll: two to four options and how long voting stays open.
    @State private var pollEnabled = false
    @State private var pollOptions: [String] = ["", ""]
    @State private var pollDurationHours = 24
    // Scheduling: when this post goes out instead of now.
    @State private var scheduledAt: Date? = nil
    @State private var showSchedulePicker = false
    @State private var pickerDate = Date().addingTimeInterval(3600)

    /// Polls and scheduling are for a fresh post - not a reply, a quote, an edit or a thread.
    private var extrasAvailable: Bool {
        onPostPoll != nil && onSchedulePost != nil && sourcePost == nil && !editingPost && threadSegments.isEmpty
    }
    private var validPollOptions: [String] {
        pollOptions.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    private var pollIsValid: Bool {
        let options = validPollOptions
        return options.count >= 2 && options.count <= 4 && Set(options).count == options.count
            && options.allSatisfy { $0.unicodeScalars.count <= Self.maxPollOptionScalars }
    }

    /// The indexer counts a poll option in Unicode scalars and drops the whole poll when one is
    /// over 40 (KAPOSTS_INDEXER.md §5.9) - an emoji is one character on screen but up to seven
    /// scalars. Counted the same way here, so a poll is never paid for and then discarded.
    static let maxPollOptionScalars = 40

    /// `text` cut to at most `max` Unicode scalars, at a character boundary (never half an emoji).
    static func prefixScalars(_ text: String, max: Int) -> String {
        var out = ""
        var used = 0
        for ch in text {
            let n = ch.unicodeScalars.count
            if used + n > max { break }
            out.append(ch)
            used += n
        }
        return out
    }

    private var trimmed: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What is posted from the editor: its text, with the attached challenge link on the end.
    private var postBody: String {
        guard let link = attachedChallenge else { return trimmed }
        return trimmed.isEmpty ? link : "\(trimmed)\n\n\(link)"
    }

    /// Anything the user has written that would be lost by closing.
    private var hasUnsavedContent: Bool {
        !allSegments.isEmpty
    }

    /// The draft a route saved this composer to, so a later save updates it instead of adding a second.
    @State private var routeDraftId: UUID?

    private func saveDraft() {
        // a draft keeps the last post as its text: with an earlier one in the editor, the thread is put back in order
        let inOrder = editorIndex == nil ? nil : allSegments
        let saved = draftStore.save(
            id: routeDraftId ?? editingDraftId,
            text: inOrder?.last ?? (attachedChallenge == nil ? text : postBody),
            threadSegments: inOrder.map { Array($0.dropLast()) } ?? threadSegments,
            quotedRemoteId: quotedPost?.remoteId ?? keptQuotedRemoteId,
            replyRemoteId: replyTarget?.remoteId ?? keptReplyRemoteId,
            pollOptions: pollEnabled ? pollOptions : nil,
            pollHours: pollEnabled ? pollDurationHours : nil
        )
        if let saved { routeDraftId = saved.id }
    }

    private var threadingEnabled: Bool {
        // A reply is one post to one parent, and a quote is one post about one source: neither
        // stacks into a thread. Nor does an edit.
        onPostThread != nil && quotedPost == nil && replyTarget == nil && !editingPost && !pollEnabled && scheduledAt == nil
    }

    /// Everything that would be posted right now: stacked segments, with the editor's text in its place.
    private var allSegments: [String] {
        guard !postBody.isEmpty else { return threadSegments }
        var all = threadSegments
        all.insert(postBody, at: editorSlot)
        return all
    }

    private var editorSlot: Int { min(editorIndex ?? threadSegments.count, threadSegments.count) }

    /// A stacked post tapped: it comes back into the editor, and what was there takes its own place in the thread.
    private func bringBack(_ index: Int) {
        guard threadSegments.indices.contains(index) else { return }
        var all = threadSegments
        var target = index
        if !postBody.isEmpty {
            all.insert(postBody, at: editorSlot)
            if index >= editorSlot { target += 1 }
        }
        let body = all.remove(at: target)
        threadSegments = all
        editorIndex = target == all.count ? nil : target
        attachedChallenge = nil
        text = body
        previewSource = body
        attachPastedChallenge()
        isFocused = true
        let end = text.count
        DispatchQueue.main.async { selection = end...end }
    }

    private func removeSegment(_ index: Int) {
        guard threadSegments.indices.contains(index) else { return }
        let slot = editorSlot
        threadSegments.remove(at: index)
        if editorIndex != nil {
            let moved = index < slot ? slot - 1 : slot
            editorIndex = moved >= threadSegments.count ? nil : moved
        }
    }

    /// The editor's post joins the thread, and the editor is empty for a new one at the end.
    private func stackEditorPost() {
        if editorIndex != nil {
            threadSegments = allSegments
            editorIndex = nil
            attachedChallenge = nil
        } else {
            threadSegments.append(trimmed)
        }
        text = ""
        isFocused = true
    }

    private var canPost: Bool {
        if sourceNotice != nil { return false }
        if pollEnabled { return !trimmed.isEmpty && pollIsValid }
        return !allSegments.isEmpty
    }

    /// The composer's title. One `Text` per case, each its own key (audit 2026-11-24 #31).
    private var composerTitle: Text {
        if editingPost { return Text("Edit Post") }
        if editingScheduled { return Text("Edit Scheduled Post") }
        if replyTarget != nil { return Text("Reply to Post") }
        if quotedPost != nil { return Text("Quote Post") }
        return threadSegments.isEmpty ? Text("New Post") : Text("New Thread")
    }

    /// The post button's label, as `composerTitle` (audit 2026-11-24 #31).
    private var postButtonTitle: Text {
        if editingPost || editingScheduled { return Text("Save") }
        if replyTarget != nil { return Text("Reply") }
        if pollEnabled { return Text("Post Poll") }
        if scheduledAt != nil { return Text("Schedule") }
        return allSegments.count > 1 ? Text("Post All (\(allSegments.count))") : Text("Post")
    }

    var body: some View {
        VStack(spacing: 0) {
            // Same dot/balance row every other KaPosts screen carries, above the X. A post
            // costs KAS, so this is the one screen where the balance is not just reassurance,
            // and the composer covers the feed that would otherwise be showing both.
            ZStack {
                BalanceToolbarLabel()
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)

            // Header card row, matching the desktop composer: X in a rounded square, bold
            // title, and a teal capsule Post button.
            HStack(spacing: 12) {
                Button {
                    // Anything written is worth asking about - closing used to throw it away
                    // silently, which is the whole reason drafts exist. Asked in the app's panel,
                    // growing out of the X (owner, 2026-12-05; a half sheet before).
                    if hasUnsavedContent, !editingPost, !editingScheduled {
                        KaPostPanel.shared.open(closeChoices, from: closeAnchor.view, placement: .below,
                                                question: .init(title: "Save this post?", note: "", mustAnswer: true))
                    } else {
                        dismiss()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.bold))
                        .foregroundColor(.primary)
                        .frame(width: 38, height: 38)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalization.string("Close"))  // (audit 2026-12-10-6 L)
                .background(KaPostPanelAnchor(reference: closeAnchor))
                composerTitle
                    .font(.title3.weight(.bold))
                Spacer()
                characterMeter
                Button {
                    postAll()
                } label: {
                    postButtonTitle
                        .font(.subheadline.weight(.bold))
                        .foregroundColor(canPost ? Color.black : Color.secondary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(canPost ? Color.accentColor : Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .disabled(!canPost)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 10)

            // @mention autocomplete stays PINNED between the header and the scroll view, so
            // scrolling the post text can never carry the suggestion list out of sight.
            mentionSuggestionBar

            // Everything that can grow lives in ONE scroll view, which respects the keyboard's
            // safe area. This used to be a plain VStack: with the keyboard up, the header plus
            // the editor's 120pt floor plus the quote card and fee row exceeded what was left of
            // the sheet, the VStack overflowed its container, and the bottom of the editor -
            // where the caret is - sat behind the keyboard with no way to bring it back.
            // ScrollViewReader so the editor can be kept in view as it grows. A ScrollView
            // alone is not enough: it makes room for the keyboard, but nothing scrolls the
            // growing field back up, so a long post walks its own last line off the bottom.
            // Anchoring on the EDITOR rather than the content bottom keeps the line being typed
            // against the keyboard, instead of scrolling past it to show the fee row.
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        threadSegmentsList(0..<editorSlot)
                        composerEditor
                            .id(Self.composerEditorAnchor)
                        attachedChallengeCard
                        threadSegmentsList(editorSlot..<threadSegments.count)
                            .padding(.top, editorSlot < threadSegments.count ? 8 : 0)
                        threadAppendButton
                        extrasRow
                        pollEditor
                        // The post this composer is ABOUT - quoted or replied to. Both render the
                        // same card in the same place: you write above it and can see what you
                        // are answering.
                        if let sourcePost {
                            quotedPostCard(sourcePost)
                                .padding(.horizontal, 16)
                                .padding(.top, 10)
                        }
                        if let sourceNotice {
                            Text(verbatim: sourceNotice)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16)
                                .padding(.top, 10)
                        }
                        scheduleRow
                        feeEstimateRow
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                // the fee line's panel, where the keyboard would be; typing closes it
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if showFeePanel {
                        postFeePanel
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .onChange(of: isFocused) { focused in
                    if focused, showFeePanel { showFeePanel = false }
                }
                // any keyboard (a poll option's too) closes the fee panel: it would sit on top of it (audit 2026-12-08-2 L29)
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                    if showFeePanel { showFeePanel = false }
                }
                // the app's panel, never a system alert (audit 2026-12-08-4 L28)
                .highFeeQuestion(isPresented: pendingHighPostScale != nil,
                                 note: KaspaUnit.label(String(format: AppLocalization.string("%@ KAS is much more than the network needs to send a message."),
                                                              locale: AppLocalization.locale,
                                                              KaspaUnit.plain(FeeSpeed.scaled(feeEstimate ?? 0, pendingHighPostScale ?? 1)))),
                                 onUse: {
                                     if let scale = pendingHighPostScale { postFeeScale = scale }
                                     pendingHighPostScale = nil
                                     syncPostFeeTier()
                                 },
                                 onCancel: {
                                     pendingHighPostScale = nil
                                     syncPostFeeTier()
                                 })
                .onChange(of: text) { _ in
                    keepEditorVisible(proxy, onlyNearEnd: true)
                }
                // The keyboard arriving shrinks the scroll viewport without the text changing,
                // so re-reveal on focus too.
                .onChange(of: isFocused) { focused in
                    guard focused else { return }
                    keepEditorVisible(proxy)
                }
            }
            // Pinned below the scroll view so it rides directly on top of the keyboard, where a
            // formatting bar belongs. Only while the editor has focus - with the keyboard down it
            // would just be a row of icons with nothing to act on.
            if isFocused {
                Divider().opacity(0.4)
                MarkdownFormattingToolbar(onAction: applyFormatting)
                    .padding(.bottom, 2)
            }
        }
        .onAppear {
            // Seed once, from a draft being reopened. Guarded so a re-appear (returning from a
            // sheet) cannot overwrite what has been typed since.
            if text.isEmpty, threadSegments.isEmpty {
                text = initialText
                threadSegments = initialThreadSegments
                if !editingPost {
                    if let match = ArcadeChallenge.match(in: text) {
                        attachedChallenge = match.matchedText
                        text = text.replacingOccurrences(of: match.matchedText, with: "")
                    } else if let match = KaPlayBotChallenge.match(in: text) {
                        attachedChallenge = match.matchedText
                        text = text.replacingOccurrences(of: match.matchedText, with: "")
                    }
                    if attachedChallenge != nil { text = text.trimmingCharacters(in: .whitespacesAndNewlines) }
                }
                // The caret at the end of a seeded post (an edit, a draft), not before its
                // first letter, so typing carries on from where it stops.
                if !text.isEmpty {
                    let end = text.count
                    DispatchQueue.main.async { selection = end...end }
                }
                if let initialScheduledAt { scheduledAt = initialScheduledAt }
                if !initialPollOptions.isEmpty {
                    pollEnabled = true
                    pollOptions = initialPollOptions.count >= 2 ? Array(initialPollOptions.prefix(4))
                        : initialPollOptions + Array(repeating: "", count: 2 - initialPollOptions.count)
                    if let initialPollHours { pollDurationHours = initialPollHours }
                }
            }
            isFocused = true
        }
        // Anyone-with-a-KNS-domain mentions: debounce-resolve the typed @query live; a hit
        // appends its row to the list even when they're not a contact.
        .task(id: mentionQuery ?? "") {
            resolvedAnyDomain = nil
            guard let query = mentionQuery, query.count >= 2 else { return }
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            // anyone with a .kachat name
            let results = await NameServicesClient.shared.resolveEverywhere(query)
            guard let resolution = NameServicesClient.primary(of: results, typed: query) else { return }
            guard !Task.isCancelled, mentionQuery == query else { return }
            resolvedAnyDomain = resolution.fullName
        }
        .task(id: text) {
            if previewSource.isEmpty, !text.isEmpty {
                previewSource = text
                refreshFeeEstimate()
                return
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            previewSource = text
            attachPastedChallenge()
            refreshFeeEstimate()
        }
        .onChange(of: attachedChallenge) { _ in refreshFeeEstimate() }
        .onChange(of: settingsViewModel.settings.showFeeEstimate) { _ in refreshFeeEstimate() }
        // A route closing Posts' screens takes this composer with them: what's written goes to Drafts,
        // as Save Draft would; an edit is dropped, as its X does (audit 2026-12-07 M13).
        .onReceive(NotificationCenter.default.publisher(for: .kaPostsComposersKeepDrafts)) { _ in
            guard hasUnsavedContent, !editingPost, !editingScheduled else { return }
            saveDraft()
        }
        .onChange(of: text) { newValue in
            // Hard cap at the limit, X-style (in bytes: see `postLength`).
            if KaPostsView.postLength(newValue) > KaPostsView.postCharacterLimit {
                text = KaPostsView.clampedToPostLimit(newValue)
            }
        }
    }

    /// Already-stacked thread segments, numbered, each tapped to write on it again or removed: those before the
    /// editor's post, and those after it. No longer its own ScrollView: it rides inside the composer's single outer
    /// scroll view, and a vertical scroll view nested in another one fights it for the drag.
    @ViewBuilder
    private func threadSegmentsList(_ range: Range<Int>) -> some View {
        if !range.isEmpty {
            VStack(spacing: 8) {
                ForEach(Array(range), id: \.self) { index in
                    // the range is worked out from the same list
                    let segment = index < threadSegments.count ? threadSegments[index] : ""
                    HStack(alignment: .top, spacing: 10) {
                        Button {
                            bringBack(index)
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Text(verbatim: "\(index < editorSlot ? index + 1 : index + 2)")
                                    .font(.caption.weight(.bold))
                                    .foregroundColor(.accentColor)
                                    .frame(width: 20, height: 20)
                                    .background(Circle().fill(Color.accentColor.opacity(0.15)))
                                Text(verbatim: segment)
                                    .font(.subheadline)
                                    .foregroundColor(.primary)
                                    .multilineTextAlignment(.leading)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Image(systemName: "pencil")
                                    .foregroundColor(.accentColor)
                                    .accessibilityHidden(true)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint(AppLocalization.string("Edit"))
                        Button {
                            removeSegment(index)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(AppLocalization.string("Remove"))  // (audit 2026-12-10-6 L)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.05)))
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
        }
    }

    /// @mention autocomplete: a SCROLLABLE vertical list of the KNS domains of everyone you've
    /// chatted with 1:1 (plus a live-resolved non-contact match), shown the moment an @token is
    /// being typed. Pinned ABOVE the editor - below it the keyboard pushed the list off-screen,
    /// which read as "no list at all".
    @ViewBuilder
    private var mentionSuggestionBar: some View {
        if MentionsFeature.enabled {
            KaPostComposerMentionBar(
                query: mentionQuery,
                resolvedAnyDomain: resolvedAnyDomain,
                onSelect: { insertMention($0) }
            )
        }
    }

    /// The bordered editor card. A growing multi-line TextField, deliberately NOT a TextEditor:
    /// TextEditor is greedy in both axes and has no intrinsic content height, so inside a scroll
    /// view it cannot size itself and the scroll view has no caret rectangle to bring above the
    /// keyboard. An axis-based TextField grows line by line with a real intrinsic height (the
    /// same control the post thread's reply bar uses), so as the post gets longer the caret rides
    /// down with the text and SwiftUI's keyboard avoidance scrolls it back into view. The empty
    /// card keeps its 120pt look via the minHeight floor.
    /// Scroll anchor for the editor, so the line being typed can be pinned above the keyboard.
    private static let composerEditorAnchor = "kaPostComposerEditor"

    /// Keeps the editor's bottom edge, where the caret sits while composing, against the bottom
    /// of the visible area. Deferred a runloop turn so the field has already grown to its new
    /// height by the time we scroll, otherwise this lands one line short on every keystroke.
    ///
    /// `onlyNearEnd` (typing): only while the caret is near the end of the text, where the
    /// editor's bottom is. Typing higher up in a long post scrolled away from the caret, and
    /// animated a scroll on every keystroke (audit 2026-11-27 P6).
    private func keepEditorVisible(_ proxy: ScrollViewProxy, onlyNearEnd: Bool = false) {
        DispatchQueue.main.async {
            if onlyNearEnd {
                // the field has pushed its selection by now (it's sent with the text)
                let fromEnd = text.count - selection.upperBound
                guard fromEnd <= 300 else { return }
            }
            withAnimation(.easeOut(duration: 0.12)) {
                proxy.scrollTo(Self.composerEditorAnchor, anchor: .bottom)
            }
        }
    }

    /// Applies a toolbar button to whatever is selected. The markers written here are exactly the
    /// ones a person could type by hand, so both routes produce identical post text.
    private func applyFormatting(_ action: KaPostsMarkdown.ToolbarAction) {
        let edit = KaPostsMarkdown.apply(
            action,
            to: text,
            selectionStart: selection.lowerBound,
            selectionEnd: selection.upperBound
        )
        text = edit.text
        // Deferred one runloop turn: the text has to reach the text view before a selection into
        // it means anything, otherwise this lands on the pre-edit string and is clamped away.
        DispatchQueue.main.async {
            selection = edit.selectionStart...edit.selectionEnd
        }
    }

    private var composerEditor: some View {
        MarkdownComposerField(
            text: $text,
            selection: $selection,
            isFocused: $isFocused,
            // A UILabel's text: looked up here (audit 2026-11-24 #31).
            placeholder: AppLocalization.string(replyTarget != nil
                ? "Post your reply"
                : (quotedPost == nil
                   ? (threadSegments.isEmpty ? "What's happening on Kaspa?" : "Add another post")
                   : "Add a comment"))
        )
        .padding(12)
        .frame(minHeight: 120, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.primary.opacity(0.35), lineWidth: 1)
        )
        .padding(.horizontal, 16)
    }

    /// X-style +: appears once you start typing; stacks this text as a segment and clears the
    /// editor for the next post in the thread.
    ///
    /// Sits BELOW the field rather than floating inside it. As an overlay it covered the
    /// bottom-right of the text area, so a post long enough to reach that corner ran underneath
    /// it - the one place in the composer where your own words could be hidden.
    @ViewBuilder
    private var threadAppendButton: some View {
        // with Poll and Schedule shown, it's on their row (owner, 2026-12-18)
        if threadPillShown, !extrasRowShown {
            HStack {
                Spacer()
                threadAppendPill
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
    }

    private var threadPillShown: Bool { threadingEnabled && !trimmed.isEmpty }

    /// Create Thread beside Poll and Schedule; with a thread begun, + Add to thread on its own row.
    private var threadAppendPill: some View {
        Button {
            stackEditorPost()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.subheadline.weight(.bold))
                Text("Add to thread")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundColor(.accentColor)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
            .fixedSize()
        }
        .buttonStyle(.plain)
    }

    /// Live network-fee estimate while typing (Settings > Show Fee Estimate), matching the chat
    /// composer's behavior.
    private var feeEstimateRow: some View {
        HStack {
            Spacer()
            // a scheduled post goes at the network's fee: the speed only shows where it applies (L4)
            if settingsViewModel.settings.showFeeEstimate, !postBody.isEmpty,
               let fee = postFeeIsAdjustable ? scaledPostFee : feeEstimate {
                KaspaUnit.text("Est. fee: %@ KAS", KaspaUnit.plain(fee))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundColor(.secondary)
                    .underline(postFeeIsAdjustable)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                    // a tap: its speed, in the panel (owner, 2026-12-08)
                    .onTapGesture {
                        guard postFeeIsAdjustable else { return }
                        isFocused = false
                        feePanelEditing = false
                        postFeeSnapshot = (postFeeTier, postFeeScale)
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) { showFeePanel = true }
                    }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
    }

    /// A post, reply, quote, thread or poll going out now (not an edit or a scheduled post) can pick its speed.
    private var postFeeIsAdjustable: Bool { !editingPost && !editingScheduled && scheduledAt == nil && feeEstimate != nil }

    private var scaledPostFee: UInt64? {
        feeEstimate.map { FeeSpeed.scaled($0, postFeeScale) }
    }

    private func closeFeePanel() {
        postFeeSnapshot = nil
        withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) { showFeePanel = false }
    }

    private func cancelPostFeePanel() {
        if let snap = postFeeSnapshot {
            postFeeTier = snap.tier
            postFeeScale = snap.scale
        }
        closeFeePanel()
    }

    /// A speed, capped at Priority's; past 0.01 KAS it asks first, as chats do (audit 2026-12-08-2 M3).
    private func askPostScale(_ scale: Double) {
        let scale = FeeSpeed.clamp(scale)
        if let base = feeEstimate, scale > 1.0001, FeeSpeed.scaled(base, scale) > MessageFeeLimit.warnSompi {
            pendingHighPostScale = scale
            return
        }
        postFeeScale = scale
    }

    private func syncPostFeeTier() {
        if let tier = WithdrawFeeTier.allCases.first(where: { abs(Double($0.multiplier) - postFeeScale) < 0.001 }), tier != postFeeTier {
            postFeeTier = tier
        }
    }

    private var postFeePanel: some View {
        ZStack {
            if feePanelEditing {
                SendFeeEditorScreen(draft: $feeDraft, minimumSompi: feeEstimate,
                                    onCancel: { withAnimation { feePanelEditing = false } }, compact: true) { typed in
                    // the fee typed: never under the network's
                    // never past Priority's (audit 2026-12-08 M4); asked about past 0.01 KAS (2026-12-08-2 M3)
                    if let base = feeEstimate, base > 0 { askPostScale(Double(typed) / Double(base)) }
                    syncPostFeeTier()
                    withAnimation { feePanelEditing = false }
                }
                .transition(.move(edge: .trailing))
            } else {
                SendStepScreen(title: Text("Network Fee"), onCancel: cancelPostFeePanel, continueTitle: "Done",
                               canContinue: true, compact: true, onContinue: closeFeePanel) {
                    ScrollView {
                        SendFeeControls(
                            feeTier: Binding(get: { postFeeTier }, set: { tier in
                                // a tap applies it; setting it from code never does (audit 2026-12-08-2 L4)
                                postFeeTier = tier
                                askPostScale(Double(tier.multiplier))
                            }),
                            isEditingFee: .constant(false),
                            customFeeText: .constant(""),
                            isEstimatingFee: feeEstimate == nil,
                            feeText: scaledPostFee.map { "\(KaspaUnit.plain($0)) \(KaspaUnit.symbol)" },
                            onStartEditing: {},
                            onCommit: {},
                            showsCoinControl: false,
                            onEditFee: {
                                guard let fee = scaledPostFee else { return }
                                feeDraft = KaspaUnit.plain(fee)
                                withAnimation { feePanelEditing = true }
                            },
                            alwaysFull: true
                        )
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                    }
                }
                .transition(.move(edge: .leading))
            }
        }
        // fixed heights: very large text would cut Done off (audit 2026-12-08-2 L30)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .frame(height: KeyboardHeightMemory.panelHeight)
        .clipped()
        .background(Color(.systemBackground).ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Divider() }
        .task { KeyboardHeightMemory.start() }
    }

    /// The speed picked, for each text about to go out (`KaPostFeeChoice`, read when it's submitted).
    private func notePostFee(_ texts: [String]) {
        for text in texts { KaPostFeeChoice.set(postFeeScale, for: text) }
    }

    private func refreshFeeEstimate() {
        let body = postBody
        guard settingsViewModel.settings.showFeeEstimate, !body.isEmpty else {
            if feeEstimate != nil { feeEstimate = nil }
            return
        }
        // a thread: every post of it, as every one pays (audit 2026-12-08 L4)
        let segments = allSegments
        let fee: UInt64?
        if segments.count > 1 {
            let fees = segments.map { KaPostsAPIClient.estimatePostFee(text: $0) }
            fee = fees.contains(where: { $0 == nil }) ? nil : fees.compactMap { $0 }.reduce(0, +)
        } else {
            fee = KaPostsAPIClient.estimatePostFee(text: body)
        }
        if fee != feeEstimate { feeEstimate = fee }
    }

    private func postAll() {
        guard sourceNotice == nil else { return }
        if pollEnabled, let onPostPoll {
            guard !trimmed.isEmpty, pollIsValid else { return }
            // The indexer accepts a close at most 7 days after the block time; a phone clock a few
            // seconds fast would push a "7 days" poll past it and the poll would be dropped. The
            // longest poll closes 5 minutes early.
            let maxLength: TimeInterval = 7 * 86_400 - 300
            if !editingPost { notePostFee([postBody]) }
            onPostPoll(postBody, validPollOptions, Date().addingTimeInterval(min(TimeInterval(pollDurationHours) * 3600, maxLength)))
            dismiss()
            return
        }
        if let scheduledAt, let onSchedulePost {
            guard !postBody.isEmpty else { return }
            onSchedulePost(postBody, scheduledAt)
            dismiss()
            return
        }
        let segments = allSegments
        guard !segments.isEmpty else { return }
        // an edit is submitted without a speed: nothing noted for it to leave behind (audit 2026-12-08-4 L17)
        if !editingPost { notePostFee(segments) }
        if segments.count > 1, let onPostThread {
            onPostThread(segments)
        } else {
            onPost(segments[0])
        }
        dismiss()
    }

    /// A challenge link pasted into the text becomes the post's card, as one Share to KaPost
    /// writes does (one challenge a post: the feed draws only the first).
    private func attachPastedChallenge() {
        guard !editingPost, attachedChallenge == nil else { return }
        if let match = ArcadeChallenge.match(in: text) {
            attachedChallenge = match.matchedText
            text = text.replacingOccurrences(of: match.matchedText, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let match = KaPlayBotChallenge.match(in: text) {
            attachedChallenge = match.matchedText
            text = text.replacingOccurrences(of: match.matchedText, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// The links in the text the feed draws as cards, worked out as the feed does
    /// (`KaPostCellView.textParts`; owner, 2026-11-24: the composer shows the post as it will look).
    typealias InlinePreviews = (payment: KaChatInternalLink.Match?, payRequest: PaymentRequest?, hub: (match: KaChatInternalLink.Match, tab: AppTab)?, room: (match: KaChatInternalLink.Match, channel: String)?, kLink: KaChatInternalLink.Match?, site: KaChatSiteLink.Match?, web: KaPostLinkPreviewPolicy.Match?)

    /// The last `inlinePreviews` and what it was worked out from. `previewSource` only changes
    /// once typing pauses, but the four link matchers ran on every keystroke (audit P6). A box,
    /// so filling it never costs a render.
    private final class InlinePreviewsMemo {
        var source: String?
        var value: InlinePreviews = (nil, nil, nil, nil, nil, nil, nil)
    }
    @State private var inlinePreviewsMemo = InlinePreviewsMemo()

    private var inlinePreviews: InlinePreviews {
        let source = previewSource
        guard !source.isEmpty else { return (nil, nil, nil, nil, nil, nil, nil) }
        let memo = inlinePreviewsMemo
        if memo.source == source {
            // its card's fetch is held to the allow-lists (idempotent), as on a fresh match
            if let web = memo.value.web { KaPostLinkPreviewPolicy.markForPreview(web.url) }
            return memo.value
        }
        let value = computeInlinePreviews(source)
        memo.source = source
        memo.value = value
        return value
    }

    private func computeInlinePreviews(_ source: String) -> InlinePreviews {
        var payment: KaChatInternalLink.Match?
        var request: PaymentRequest?
        var hub: (match: KaChatInternalLink.Match, tab: AppTab)?
        var room: (match: KaChatInternalLink.Match, channel: String)?
        var kLink: KaChatInternalLink.Match?
        if let match = KaChatInternalLink.match(in: source) {
            switch match.link {
            case .paymentRequest(let r):
                payment = match
                request = r
            case .hubSection(let tab):
                hub = (match, tab)
            case .publicChatRoom(let channel):
                room = (match, channel)
            case .gift, .invite, .giftAsk, .profile, .kaPost:
                kLink = match
            }
        }
        let site = KaChatSiteLink.match(in: source)
        var web: KaPostLinkPreviewPolicy.Match?
        if site == nil, let link = KaPostLinkPreviewPolicy.firstLink(in: source),
           KaChatInternalLink.parse(link.url) == nil, KaPostLinkPreviewPolicy.allows(link.url) {
            web = link
            KaPostLinkPreviewPolicy.markForPreview(link.url)
        }
        return (payment, request, hub, room, kLink, site, web)
    }

    /// A preview card with an x that takes its link out of the post.
    private func removablePreview<Card: View>(_ card: Card, remove: @escaping () -> Void) -> some View {
        ZStack(alignment: .topTrailing) {
            // a preview: its buttons do nothing here
            card.allowsHitTesting(false)
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { remove() }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Color.white, Color.black.opacity(0.6))
            }
            .buttonStyle(.plain)
            .padding(8)
            .accessibilityLabel("Remove")
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
    }

    private func removeFromText(_ matched: String) {
        guard let range = text.range(of: matched) else { return }
        text.removeSubrange(range)
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        previewSource = text
    }

    /// Every card the post will show, under the editor: the attached challenge, then the links
    /// in the text.
    @ViewBuilder
    private var attachedChallengeCard: some View {
        let previews = inlinePreviews
        if let match = previews.payment, let request = previews.payRequest {
            removablePreview(KaPostPaymentRequestCard(request: request)) { removeFromText(match.matchedText) }
        }
        if let hub = previews.hub {
            removablePreview(KaspaHubLinkCard(tab: hub.tab, interactive: false)) { removeFromText(hub.match.matchedText) }
        }
        if let room = previews.room {
            removablePreview(PublicRoomLinkCard(channel: room.channel, interactive: false)) { removeFromText(room.match.matchedText) }
        }
        if let link = previews.kLink {
            switch link.link {
            case .gift(let gift): removablePreview(KaPostGiftCard(link: gift)) { removeFromText(link.matchedText) }
            case .invite(let invite): removablePreview(KaPostInviteCard(link: invite)) { removeFromText(link.matchedText) }
            case .giftAsk(let ask): removablePreview(KaPostGiftAskCard(link: ask)) { removeFromText(link.matchedText) }
            default: removablePreview(KaChatInternalLinkCardView(match: link, txId: "", fillsWidth: true)) { removeFromText(link.matchedText) }
            }
        }
        if let site = previews.site {
            removablePreview(LinkPreviewCardView(url: site.url, txId: "", fallbackText: site.matchedText, fillsWidth: true, tapShowsChoices: false)) { removeFromText(site.matchedText) }
        }
        if let web = previews.web {
            removablePreview(LinkPreviewCardView(url: web.url, txId: "", fallbackText: web.matchedText, fillsWidth: true, tapShowsChoices: false)) { removeFromText(web.matchedText) }
        }
        if let link = attachedChallenge {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let match = ArcadeChallenge.match(in: link) {
                        KaPostArcadeChallengeCard(challenge: match.challenge)
                    } else if let match = KaPlayBotChallenge.match(in: link) {
                        KaPostBotChallengeCard(challenge: match.challenge)
                    }
                }
                // a preview: its Play button does nothing here
                .allowsHitTesting(false)
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { attachedChallenge = nil }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Color.white, Color.black.opacity(0.6))
                }
                .buttonStyle(.plain)
                .padding(8)
                .accessibilityLabel("Remove")
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
        }
    }

    private var characterMeter: some View {
        KaPostCharacterMeter(count: KaPostsView.postLength(text))
    }

    private var extrasRowShown: Bool { extrasAvailable || editingScheduled }

    /// How the chips are drawn to keep them on one row: as they are, closer together, without their icons, then smaller.
    private enum ChipFit { case full, close, noIcons, shrunk }

    /// Poll, Schedule and Create Thread, as chips under the editor - only on a fresh post. Always one row
    /// (owner, 2026-12-30), but for the accessibility text sizes, where Create Thread has the row above.
    @ViewBuilder
    private var extrasRow: some View {
        if extrasRowShown {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) {
                        if threadPillShown { createThreadChip(.full) }
                        HStack(spacing: 8) { extrasChips(.full) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ViewThatFits(in: .horizontal) {
                        chipsRow(.full)
                        chipsRow(.close)
                        chipsRow(.noIcons)
                        chipsRow(.shrunk)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .sheet(isPresented: $showSchedulePicker) {
                VStack(spacing: 16) {
                    Text("Schedule post")
                        .font(.headline)
                        .padding(.top, 20)
                    Text("Signed now, posted then - by the indexer, or by this phone if the indexer can't be reached.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    DatePicker(
                        "When",
                        selection: $pickerDate,
                        in: Date().addingTimeInterval(300)...Date().addingTimeInterval(30 * 86_400),
                        displayedComponents: [.date, .hourAndMinute]
                    )
                    .datePickerStyle(.graphical)
                    .padding(.horizontal, 16)
                    Button {
                        scheduledAt = pickerDate
                        showSchedulePicker = false
                    } label: {
                        Text("Schedule for \(DateFormatter.localizedString(from: pickerDate, dateStyle: .medium, timeStyle: .short))")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color.accentColor)
                            .foregroundColor(.black)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 24)
                    Spacer(minLength: 0)
                }
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
            }
        }
    }

    private func chipsRow(_ fit: ChipFit) -> some View {
        HStack(spacing: fit == .full ? 8 : 6) {
            extrasChips(fit)
            if threadPillShown { createThreadChip(fit) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chipLabel(_ title: LocalizedStringKey, icon: String?, isOn: Bool, _ fit: ChipFit) -> some View {
        HStack(spacing: 6) {
            if let icon, fit == .full || fit == .close { Image(systemName: icon) }
            Text(title)
                .lineLimit(1)
                .minimumScaleFactor(fit == .shrunk ? 0.6 : 1)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundColor(isOn ? .black : .accentColor) // (audit 2026-12-10-6 UI3)
        .padding(.horizontal, fit == .full ? 12 : 9)
        .padding(.vertical, 7)
        .background(Capsule().fill(isOn ? Color.accentColor : Color.accentColor.opacity(0.15)))
        .fixedSize(horizontal: fit != .shrunk, vertical: true)
    }

    private func createThreadChip(_ fit: ChipFit) -> some View {
        Button {
            stackEditorPost()
        } label: {
            chipLabel("Create Thread", icon: nil, isOn: false, fit)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func extrasChips(_ fit: ChipFit) -> some View {
        if !editingScheduled {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    pollEnabled.toggle()
                    if pollEnabled { scheduledAt = nil }
                }
            } label: {
                chipLabel(pollEnabled ? "Remove poll" : "Poll", icon: "chart.bar", isOn: pollEnabled, fit)
            }
            .buttonStyle(.plain)
        }
        Button {
            pickerDate = scheduledAt ?? Date().addingTimeInterval(3600)
            showSchedulePicker = true
        } label: {
            chipLabel(scheduledAt == nil ? "Schedule" : "Reschedule", icon: "clock", isOn: scheduledAt != nil, fit)
        }
        .buttonStyle(.plain)
        .disabled(pollEnabled)
        .opacity(pollEnabled ? 0.4 : 1)
    }

    /// The poll's options and duration, under the question.
    @ViewBuilder
    private var pollEditor: some View {
        if pollEnabled {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(pollOptions.indices, id: \.self) { index in
                    HStack(spacing: 8) {
                        TextField(String(format: AppLocalization.string("Option %lld"), locale: AppLocalization.locale, index + 1), text: Binding(
                            get: { index < pollOptions.count ? pollOptions[index] : "" },
                            set: { newValue in
                                guard index < pollOptions.count else { return }
                                pollOptions[index] = Self.prefixScalars(newValue, max: Self.maxPollOptionScalars)
                            }
                        ))
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.3), lineWidth: 1))
                        if pollOptions.count > 2 {
                            Button {
                                pollOptions.remove(at: index)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(AppLocalization.string("Remove"))  // (audit 2026-12-10-6 L)
                        }
                    }
                }
                if pollOptions.count < 4 {
                    Button {
                        pollOptions.append("")
                    } label: {
                        Label("Add option", systemImage: "plus.circle")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.accentColor)
                    }
                    .buttonStyle(.plain)
                }
                HStack {
                    Text("Poll length")
                        .font(.subheadline)
                    Spacer()
                    Picker("Poll length", selection: $pollDurationHours) {
                        Text("1 hour").tag(1)
                        Text("6 hours").tag(6)
                        Text("12 hours").tag(12)
                        Text("1 day").tag(24)
                        Text("3 days").tag(72)
                        Text("7 days").tag(168)
                    }
                    .pickerStyle(.menu)
                }
                Text("Voting is one transaction per vote. The question is the post; the options go out with it. Two to four options, 40 characters each.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
        }
    }

    /// "Scheduled for ..." with a way to clear it.
    @ViewBuilder
    private var scheduleRow: some View {
        if let scheduledAt {
            HStack(spacing: 8) {
                Image(systemName: "clock")
                    .foregroundColor(.accentColor)
                Text("Scheduled for \(DateFormatter.localizedString(from: scheduledAt, dateStyle: .medium, timeStyle: .short))")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                // An edited scheduled post keeps a time: Reschedule moves it.
                if !editingScheduled {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { self.scheduledAt = nil }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(AppLocalization.string("Remove"))  // (audit 2026-12-10-6 L)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
        }
    }

    /// The @token being typed at the caret ("" right after "@"), or nil. Must start the text or
    /// follow whitespace/opening punctuation so emails don't trigger it.
    private var mentionQuery: String? { KaPostsMentionToken.query(in: text, selection: selection) }

    /// Completes the @token at the caret (anywhere in the post: editing puts the caret inside
    /// text that's already there).
    private func insertMention(_ domain: String) {
        var updated = text
        guard let caret = KaPostsMentionToken.complete(domain, in: &updated, selection: selection) else { return }
        text = updated
        // The editor's caret has to be moved with it: this rewrites the text from OUTSIDE the
        // field, so the old offset would leave the caret mid-sentence.
        DispatchQueue.main.async { selection = caret...caret }
    }

    /// X-style embedded preview of the post being quoted. Quoting a plain repost (no words of
    /// its own) shows the post it reposted, as the feed's quote card does.
    private func quotedPostCard(_ quoted: KaPostsView.DraftPost) -> some View {
        let reposted = quoted.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? quoted.quoted : nil
        let address = reposted?.posterAddress ?? quoted.posterAddress
        let name = reposted.map { KaPostQuotedEmbed.name(of: $0.posterAddress) } ?? quotedDisplayName
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                KNSAvatarView(
                    avatarURLString: reposted == nil ? quotedAvatarURL : nil,
                    fallbackText: name,
                    size: 22,
                    contactAddress: address
                )
                Text(name)
                    .font(.caption.weight(.bold))
                    .lineLimit(1)
                if let time = reposted == nil ? quoted.timestamp : reposted?.timestamp {
                    Text(time.formatted(.relative(presentation: .named).locale(AppLocalization.locale)))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 0)
            }
            Text(KaPostCellView.markdownPreview(reposted?.text ?? quoted.text))
                .font(.subheadline)
                .foregroundColor(.primary)
                .lineLimit(5)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
        )
    }
}


/// The composer's @mention list, split out so it - and not the whole composer - is what
/// re-renders when a KNS lookup lands. See the note on `KaPostComposerView.knsService`.
private struct KaPostComposerMentionBar: View {
    /// Names landing redraw the list (usernames are looked up as people are considered).
    @ObservedObject private var registry = KachatNamesRegistry.shared
    let query: String?
    let resolvedAnyDomain: String?
    let onSelect: (String) -> Void


    private var mentionSuggestions: [String] {
        guard let query else { return [] }
        // follows, recent posters and contacts with a username (`KaPostMentionSources`)
        return KaPostMentionSources.handles(query: query, extra: resolvedAnyDomain)
    }

    private func insertMention(_ domain: String) { onSelect(domain) }

    @ViewBuilder
    var body: some View {
        if !mentionSuggestions.isEmpty {
            let rows = VStack(alignment: .leading, spacing: 0) {
                ForEach(mentionSuggestions, id: \.self) { domain in
                    Button {
                        insertMention(domain)
                    } label: {
                        HStack(spacing: 8) {
                            Text("@")
                                .font(.subheadline.weight(.bold))
                                .foregroundColor(.accentColor)
                            Text(domain)
                                .font(.subheadline)
                                .foregroundColor(.primary)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if domain != mentionSuggestions.last {
                        Divider()
                    }
                }
            }
            Group {
                // Short lists hug their content; longer ones get an EXACT-height ScrollView
                // (~4.5 rows so it visibly reads as scrollable) - group chat's pattern.
                if mentionSuggestions.count > 4 {
                    ScrollView {
                        rows
                    }
                    .frame(height: 168)
                } else {
                    rows
                }
            }
            .frame(maxWidth: 280, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color.primary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.12), lineWidth: 1))
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Action scheduler (5s undo window)

/// Holds each on-chain action (like/dislike/repost/post) for a short countdown before it
/// actually submits. Keyed "kind:postId"; the UI shows a countdown in the icon's place (or an
/// Undo toast for posts) and cancelling the key drops the action entirely - nothing has touched
/// the network yet. Singleton so countdowns survive cell recycling and screen switches.
///
/// With KaPosts > Settings > Cool down before post off, there is no window: `schedule` runs
/// the action at once and no Undo toast shows.
@MainActor
final class KaPostsActionScheduler: ObservableObject {
    static let shared = KaPostsActionScheduler()
    static let undoDelay: TimeInterval = 5

    /// Whether actions wait out the undo window (the "Cool down before post" setting).
    static var cooldownEnabled: Bool { AppSettings.load().kaPostsCooldownEnabled }

    /// Fire deadline per pending key - cells read this to render the countdown.
    @Published private(set) var deadlines: [String: Date] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]

    private init() {}

    func schedule(key: String, action: @escaping @MainActor () -> Void) {
        cancel(key: key)
        guard Self.cooldownEnabled else {
            action()
            return
        }
        // The account the action was made as: if another is active when it fires, it is
        // dropped rather than signed by the wrong one.
        let owner = WalletManager.shared.currentWallet?.publicAddress
        deadlines[key] = Date().addingTimeInterval(Self.undoDelay)
        tasks[key] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.undoDelay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if self?.deadlines[key] != nil { self?.deadlines[key] = nil }
            self?.tasks[key] = nil
            guard WalletManager.shared.currentWallet?.publicAddress == owner else { return }
            // Posts switched off during the countdown: nothing of it goes on chain (audit
            // 2026-11-29). `KaPostsFeature.didChange` cancels too; this covers a race with it.
            guard KaPostsFeature.isEnabled else { return }
            action()
        }
    }

    /// Account switch, or Posts switched off: every held action is dropped.
    func cancelAll() {
        tasks.values.forEach { $0.cancel() }
        tasks = [:]
        if !deadlines.isEmpty { deadlines = [:] }
    }

    /// Writes `deadlines` only when the key is there: every write publishes, and each visible
    /// cell watches this, so a no-op cancel (each `schedule` starts with one) redrew them all.
    func cancel(key: String) {
        if let task = tasks.removeValue(forKey: key) { task.cancel() }
        if deadlines[key] != nil { deadlines[key] = nil }
    }
}

// MARK: - Follow store

/// Followed poster addresses, persisted locally in UserDefaults: what every Follow button and the
/// Following feed read. `toggleFollowSubmitting` puts a change on chain, and `syncFromChain`
/// rebuilds the set from the chain's follow graph.
///
/// Scoped per account: follows belong to the identity that made them, and every saved
/// account is a different identity on KaPosts. One shared list used to follow the device
/// instead, so a brand-new account opened KaPosts already "following" everyone the first
/// account follows. `WalletManager` calls `setCurrentWallet` beside its other per-account
/// stores on every load, switch, logout and delete.
@MainActor
final class KaPostsFollowStore: ObservableObject {
    static let shared = KaPostsFollowStore()

    @Published private(set) var following: Set<String> = []

    /// The pre-scoping key. Adopted by the account when the device has only one (it is the
    /// owner by construction); with more it is unassignable and left alone - the on-chain
    /// graph rebuilds each account's set anyway (see `syncFromChain`).
    private static let legacyDefaultsKey = "kachat_kaposts_following"
    private var walletAddress: String?

    private var defaultsKey: String? {
        walletAddress.map { "kachat_kaposts_following_\($0)" }
    }

    private init() {
        setCurrentWallet(WalletManager.shared.currentWallet?.publicAddress)
    }

    /// Loads the given account's follow set (empty when logged out) and forgets the previous
    /// account's chain sync so the new one gets its own.
    func setCurrentWallet(_ address: String?) {
        let normalized = address?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        walletAddress = (normalized?.isEmpty == false) ? normalized : nil
        chainSyncStarted = false
        toggledThisSession = []
        chainKeys = [:]
        guard let defaultsKey else {
            following = []
            return
        }
        if let stored = UserDefaults.standard.stringArray(forKey: defaultsKey) {
            following = Set(stored)
        } else if let legacy = UserDefaults.standard.stringArray(forKey: Self.legacyDefaultsKey),
                  WalletManager.shared.savedAccounts.count <= 1 {
            following = Set(legacy)
            UserDefaults.standard.set(legacy, forKey: defaultsKey)
            UserDefaults.standard.removeObject(forKey: Self.legacyDefaultsKey)
        } else {
            following = []
        }
    }

    private func persist() {
        guard let defaultsKey else { return }
        UserDefaults.standard.set(Array(following), forKey: defaultsKey)
    }

    /// Delete Account: one wallet's follows, from this device, with its Tips From and any post
    /// text still held for it.
    static func removeAllData(forWalletAddress walletAddress: String) {
        let normalized = walletAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        UserDefaults.standard.removeObject(forKey: "kachat_kaposts_following_\(normalized)")
        UserDefaults.standard.removeObject(forKey: "kachat_kaposts_following_chain_\(normalized)")
        UserDefaults.standard.removeObject(forKey: "kachat_kaposts_following_pending_\(normalized)")
        KaPostsTipSourceStore.removeAllData(forWalletAddress: walletAddress)
        KaPostsHeldPostStore.removeAllData(forWalletAddress: walletAddress)
        KaPostsBookmarkStore.shared.removeAllData(forWalletAddress: walletAddress)
        KaPostsRepostStore.shared.removeAllData(forWalletAddress: walletAddress)
        if shared.walletAddress == normalized { shared.following = [] }
    }

    func isFollowing(_ address: String) -> Bool {
        following.contains(address)
    }

    func toggle(_ address: String) {
        guard !address.isEmpty,
              address != WalletManager.shared.currentWallet?.publicAddress else { return }
        if following.contains(address) {
            following.remove(address)
        } else {
            following.insert(address)
        }
        toggledThisSession.insert(address)
        persist()
    }

    /// Addresses followed or unfollowed here this session: their state here wins over a chain
    /// read that may not list the transaction yet.
    private var toggledThisSession = Set<String>()

    /// The keys the chain's follow list named, by address (from the last sync): an unfollow
    /// signs the key the follow named.
    private(set) var chainKeys: [String: String] = [:]

    /// The follow list the last complete chain read gave: an address it listed that the next
    /// one doesn't was unfollowed elsewhere (another device, KaChat).
    private var chainListKey: String? { walletAddress.map { "kachat_kaposts_following_chain_\($0)" } }
    private var pendingKey: String? { walletAddress.map { "kachat_kaposts_following_pending_\($0)" } }

    /// Follows that couldn't go on chain: no post names the person's key yet, and Follow never
    /// signs a guessed 02/03 (IOS-099). Each chain sync tries them again. Per account.
    private var pendingChainFollows: Set<String> {
        guard let pendingKey else { return [] }
        return Set(UserDefaults.standard.stringArray(forKey: pendingKey) ?? [])
    }

    /// Marks a follow as waiting for the person's key (`following`), or no longer waiting.
    func setAwaitingKey(_ address: String, following: Bool) {
        guard let pendingKey else { return }
        var pending = pendingChainFollows
        guard following ? pending.insert(address).inserted : pending.remove(address) != nil else { return }
        UserDefaults.standard.set(Array(pending).sorted(), forKey: pendingKey)
    }

    /// Puts waiting follows on chain once the person's key can be read from their posts.
    private func submitPendingFollows(listedOnChain chain: Set<String>) async {
        let wallet = walletAddress
        for address in pendingChainFollows.sorted() {
            guard walletAddress == wallet else { return }
            // Unfollowed since, or on chain already (made elsewhere): nothing to send.
            guard following.contains(address), !chain.contains(address) else {
                setAwaitingKey(address, following: false)
                continue
            }
            guard let key = await KaPostsView.resolveKaPostsPubkey(address: address),
                  walletAddress == wallet, following.contains(address) else { continue }
            do {
                _ = try await KaPostsAPIClient.shared.submitFollow(true, followedPubkey: key)
                setAwaitingKey(address, following: false)
            } catch is SendOutcomeUnknownError {
                // It may have landed: never sent twice.
                setAwaitingKey(address, following: false)
            } catch {
                AppLog.log("[KaPosts] Waiting follow submit failed: %@", error.localizedDescription)
            }
        }
    }

    /// Scrubs a stale entry (used to drop any old self-follow left from before the
    /// no-self-follow rule).
    func removeIfPresent(_ address: String) {
        guard !address.isEmpty, following.contains(address) else { return }
        following.remove(address)
        persist()
    }

    /// One-shot per session: rebuild this LOCAL set from the on-chain follow graph. Every
    /// Follow button and the Following feed filter read the local set, and it lives only in
    /// UserDefaults — so a reinstall/upgrade that cleared app data left users "following 0"
    /// with Follow buttons beside people they already follow on-chain. A follow is removed only
    /// when a full read stops listing what the previous one listed, and this session's own taps
    /// always win, so a just-tapped follow or unfollow the indexer hasn't caught up on holds.
    private var chainSyncStarted = false
    func syncFromChain() {
        guard !chainSyncStarted else { return }
        chainSyncStarted = true
        Task { @MainActor in
            do {
                let pubkey = try KaPostsAPIClient.shared.requesterPubkey()
                var chain: Set<String> = []
                var keys: [String: String] = [:]
                var complete = false
                var cursor: String? = nil
                var pagesLeft = 10 // far beyond any real follow list
                while pagesLeft > 0 {
                    pagesLeft -= 1
                    let result = try await KaPostsAPIClient.shared.fetchFollowList(
                        ofPubkey: pubkey, followers: false, limit: 100, before: cursor
                    )
                    for user in result.users {
                        if let address = KaPostsAPIClient.kaspaAddress(fromPubkey: user.userPublicKey) {
                            chain.insert(address)
                            keys[address] = user.userPublicKey
                        }
                    }
                    guard result.pagination?.hasMore == true,
                          let next = result.pagination?.nextCursor else {
                        complete = true
                        break
                    }
                    cursor = next
                }
                let myAddress = WalletManager.shared.currentWallet?.publicAddress
                // The account may have switched while the pages loaded; this graph belongs
                // to the one that asked for it.
                guard myAddress?.lowercased() == walletAddress else { return }
                chainKeys = keys
                var merged = following.union(chain)
                // Only adding left an unfollow made on another device or in KaChat as
                // "Following" here for good. What the last full read listed and this one doesn't
                // was unfollowed elsewhere; a follow only ever on this phone was never listed,
                // so it stays. Only from a full read: a cut-off list proves nothing.
                if complete, let chainListKey {
                    if let last = UserDefaults.standard.stringArray(forKey: chainListKey) {
                        merged.subtract(Set(last).subtracting(chain))
                    }
                    UserDefaults.standard.set(Array(chain).sorted(), forKey: chainListKey)
                }
                // This session's own taps win: the chain may not list them yet.
                for address in toggledThisSession {
                    if following.contains(address) { merged.insert(address) } else { merged.remove(address) }
                }
                merged.remove(myAddress ?? "")
                if merged != following {
                    following = merged
                    persist()
                }
                await submitPendingFollows(listedOnChain: chain)
            } catch {
                chainSyncStarted = false // network miss — retry on the next KaPosts open
            }
        }
    }
}

// MARK: - Moderation store (local-only; interaction enforcement lands with wiring)

/// Muted + blocked poster addresses, persisted locally. Both hide the author's content
/// everywhere in KaPosts; the distinction - a muted user can still interact with you, a blocked
/// user cannot - takes effect when real feeds/interactions are wired.

/// KaPosts' bell: the people this account wants a push from whenever they post
/// (PUSH_EXTENSIONS.md §3a). Kept per account (each account is its own KaPosts identity) and
/// sent to the push service with the device registration, which re-registers on every change.
/// Follows the current account by itself - no per-account wiring needed.
@MainActor
final class KaPostsWatchStore: ObservableObject {
    static let shared = KaPostsWatchStore()
    private init() {}

    private var cache: (wallet: String, addresses: Set<String>)?

    private var walletKey: String? {
        WalletManager.shared.currentWallet?.publicAddress.lowercased()
    }

    private var watching: Set<String> {
        guard let wallet = walletKey else { return [] }
        if let cache, cache.wallet == wallet { return cache.addresses }
        let stored = Set(UserDefaults.standard.stringArray(forKey: "kachat_kaposts_watch_\(wallet)") ?? [])
        cache = (wallet, stored)
        return stored
    }

    func isWatching(_ address: String) -> Bool {
        watching.contains(address.lowercased())
    }

    /// Turns the bell on or off for `address`; returns whether it is now on.
    @discardableResult
    func toggle(_ address: String) -> Bool {
        guard let wallet = walletKey else { return false }
        let key = address.lowercased()
        guard !key.isEmpty, key != wallet else { return false }
        var set = watching
        let on = !set.contains(key)
        if on { set.insert(key) } else { set.remove(key) }
        objectWillChange.send()
        cache = (wallet, set)
        UserDefaults.standard.set(Array(set).sorted(), forKey: "kachat_kaposts_watch_\(wallet)")
        Task { await PushNotificationManager.shared.updateWatchedAddresses() }
        return on
    }

    /// The watched authors as KaPosts pubkeys (66-hex compressed; the push service compares the
    /// x-only part), for the push registration.
    var watchedPubkeys: [String] {
        let blocked = Set(KaPostsModerationStore.shared.blocked.map { $0.lowercased() })
        return watching.sorted().compactMap { address in
            guard !blocked.contains(address),
                  let parsed = KaspaAddress(address: address), parsed.type == .pubKey, parsed.payload.count == 32 else { return nil }
            return "02" + parsed.payload.map { String(format: "%02x", $0) }.joined()
        }
    }
}

@MainActor
final class KaPostsModerationStore: ObservableObject {
    static let shared = KaPostsModerationStore()

    @Published private(set) var muted: Set<String> = []
    @Published private(set) var blocked: Set<String> = [] {
        didSet {
            guard blocked != oldValue else { return }
            // Next turn of the main queue: this also runs while `shared` is being made.
            let current = blocked
            Task { @MainActor in
                PublicChatService.shared.setBlockedSenders(current)
                // private messages too: the Chats list and the push extension's lists (audit 2026-12-28 M2)
                ChatService.shared.chatRequestsRevision &+= 1
            }
        }
    }

    /// Per account, like `KaPostsFollowStore` - who you mute is a decision of one identity, not
    /// of the device. Same legacy rule: the pre-scoping lists go to the account when it is the
    /// only one saved; otherwise they are unassignable and left untouched.
    private static let legacyMutedKey = "kachat_kaposts_muted"
    private static let legacyBlockedKey = "kachat_kaposts_blocked"
    private var walletAddress: String?

    private var mutedKey: String? { walletAddress.map { "kachat_kaposts_muted_\($0)" } }
    private var blockedKey: String? { walletAddress.map { "kachat_kaposts_blocked_\($0)" } }

    private init() {
        setCurrentWallet(WalletManager.shared.currentWallet?.publicAddress)
    }

    func setCurrentWallet(_ address: String?) {
        let normalized = address?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        walletAddress = (normalized?.isEmpty == false) ? normalized : nil
        guard let mutedKey, let blockedKey else {
            muted = []
            blocked = []
            return
        }
        let defaults = UserDefaults.standard
        let hasScoped = defaults.object(forKey: mutedKey) != nil || defaults.object(forKey: blockedKey) != nil
        if !hasScoped, WalletManager.shared.savedAccounts.count <= 1,
           defaults.object(forKey: Self.legacyMutedKey) != nil || defaults.object(forKey: Self.legacyBlockedKey) != nil {
            muted = Set(defaults.stringArray(forKey: Self.legacyMutedKey) ?? [])
            blocked = Set(defaults.stringArray(forKey: Self.legacyBlockedKey) ?? [])
            persist()
            defaults.removeObject(forKey: Self.legacyMutedKey)
            defaults.removeObject(forKey: Self.legacyBlockedKey)
            return
        }
        muted = Set(defaults.stringArray(forKey: mutedKey) ?? [])
        blocked = Set(defaults.stringArray(forKey: blockedKey) ?? [])
    }

    func isHidden(_ address: String) -> Bool {
        muted.contains(address) || blocked.contains(address)
    }

    func isBlocked(_ address: String) -> Bool {
        blocked.contains(address)
    }

    func mute(_ address: String) {
        guard !address.isEmpty else { return }
        muted.insert(address)
        persist()
    }

    func unmute(_ address: String) {
        muted.remove(address)
        persist()
    }

    func block(_ address: String) {
        guard !address.isEmpty else { return }
        blocked.insert(address)
        // Block supersedes mute - no need to track both.
        muted.remove(address)
        persist()
        // Their bell goes too: the push service sends every new post by a watched author, and
        // a background push never passes the block list. Turning it off re-registers without
        // them (and `watchedPubkeys` leaves out anyone blocked before this, at the next update).
        if KaPostsWatchStore.shared.isWatching(address) {
            KaPostsWatchStore.shared.toggle(address)
        }
    }

    func unblock(_ address: String) {
        let kept = blocked.filter { $0.lowercased() != address.lowercased() }
        guard kept.count != blocked.count else { return }
        blocked = kept
        persist()
    }

    private func persist() {
        guard let mutedKey, let blockedKey else { return }
        UserDefaults.standard.set(Array(muted), forKey: mutedKey)
        UserDefaults.standard.set(Array(blocked), forKey: blockedKey)
    }

    /// Delete Account: one wallet's mutes and blocks, from this device.
    static func removeAllData(forWalletAddress walletAddress: String) {
        let normalized = walletAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        UserDefaults.standard.removeObject(forKey: "kachat_kaposts_muted_\(normalized)")
        UserDefaults.standard.removeObject(forKey: "kachat_kaposts_blocked_\(normalized)")
        if shared.walletAddress == normalized {
            shared.muted = []
            shared.blocked = []
        }
    }
}


// MARK: - Post engagement screen (who liked/disliked/reposted/quoted, each row -> explorer)

/// Who tipped a post, newest first: name, avatar, amount and when - from the indexer's
/// `get-post-tippers` (KAPOSTS_INDEXER.md 5.11).
struct KaPostTippersView: View {
    let postId: String
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var contactsManager: ContactsManager
    @State private var tips: [KaPostsAPIClient.KTip] = []
    @State private var nextCursor: String?
    @State private var hasMore = false
    @State private var loading = true
    @State private var loadError: String?

    var body: some View {
        NavigationStack {
            Group {
                if loading && tips.isEmpty {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if tips.isEmpty {
                    Text(loadError ?? AppLocalization.string("No tips yet."))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(tips) { tip in
                            row(tip)
                        }
                        if hasMore {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .task { await load(more: true) }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Tips")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task { await load(more: false) }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func row(_ tip: KaPostsAPIClient.KTip) -> some View {
        let address = KaPostsAPIClient.kaspaAddress(fromPubkey: tip.userPublicKey) ?? ""
        let name = address.isEmpty ? tip.userPublicKey : contactsManager.displayName(for: address)
        return HStack(spacing: 12) {
            KNSAvatarView(avatarURLString: nil, fallbackText: name, size: 36, contactAddress: address.isEmpty ? nil : address)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(Date(timeIntervalSince1970: TimeInterval(tip.timestamp) / 1000), style: .relative)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Text(verbatim: "\(KaspaUnit.plain(tip.amountSompi)) \(KaspaUnit.symbol)")
                .font(.subheadline.monospacedDigit().weight(.semibold))
        }
    }

    private func load(more: Bool) async {
        if more, nextCursor == nil { return }
        loading = true
        defer { loading = false }
        do {
            let page = try await KaPostsAPIClient.shared.fetchTippers(postId: postId, before: more ? nextCursor : nil)
            let known = Set(tips.map(\.id))
            tips = (more ? tips : []) + page.tips.filter { !more || !known.contains($0.id) }
            nextCursor = page.pagination?.nextCursor
            hasMore = page.pagination?.hasMore == true && nextCursor != nil
        } catch {
            loadError = UserFacingError.message(for: error)
            hasMore = false
        }
    }
}

/// Intermediate screen behind "Post Activity": one square card per kind (Likes, Dislikes,
/// Reposts, Quotes, Tips) showing its count, each opening that kind's list of people, every row
/// linking to THAT action's transaction on the explorer; plus a link to the post's own
/// transaction. Actor identity resolves through contacts/KNS as everywhere.
///
/// Data reality: the K API exposes no per-post voter/quoter list - the only actor-level source is
/// the requester's own notification stream, so actor lists populate for YOUR posts; other
/// authors' posts show counts with an explanatory empty state until K grows list endpoints.
struct KaPostEngagementView: View {
    /// `.kachat` names, banners and bios (`KachatLive.identityName` and friends) land on their own: through
    /// `IdentityChangeTicker`, one batch per quarter second, not each store (audit 2026-12-10-2 L10).
    @ObservedObject private var identityTicker = IdentityChangeTicker.shared
    let post: KaPostsView.DraftPost

    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var settingsViewModel: SettingsViewModel

    enum EngagementTab: String, CaseIterable {
        case likes = "Likes"
        case dislikes = "Dislikes"
        case reposts = "Reposts"
        case quotes = "Quotes"
        case tips = "Tips"
    }

    struct EngagementEntry: Identifiable {
        let id: String        // the ACTION's txid (notification id)
        let actorPubkey: String
        let timestamp: Date
    }

    @State private var entries: [EngagementTab: [EngagementEntry]] = [:]
    @State private var isLoading = false
    @State private var loadFailed = false
    @State private var tipsFailed = false
    /// One cursor for the whole actor stream (`type=all`), which the view fans out into the
    /// four tabs - so "load more" from any tab advances the same underlying pagination.
    @State private var page = KaPostsPageState()
    /// Action txids already shown, across all four tabs (the server can repeat across pages).
    @State private var seenActionIds: Set<String> = []
    /// Who tipped the post (`get-post-tippers`): its own list, with amounts.
    @State private var tips: [KaPostsAPIClient.KTip] = []
    @State private var tipsCursor: String?
    @State private var tipsHasMore = false
    @State private var tipsLoaded = false

    private var isOwnPost: Bool {
        post.posterAddress == WalletManager.shared.currentWallet?.publicAddress
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // One square per kind, the count big on it (0 included) - the .kachat domains
                // cards' look. Each opens that kind's people.
                ScrollView {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 14) {
                        ForEach(EngagementTab.allCases, id: \.self) { tab in
                            NavigationLink {
                                kindScreen(tab)
                            } label: {
                                kindCard(tab)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 16)
                }

                Divider()
                Button {
                    if let txId = post.remoteId,
                       let url = settingsViewModel.settings.kaspaExplorer.txURL(for: txId) {
                        openURL(url)
                    }
                } label: {
                    Label("View Post Transaction in Explorer", systemImage: "globe")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
            }
            .navigationTitle("Post Activity")
            .navigationBarTitleDisplayMode(.inline)
            .kaPostsStatusChrome()
            .task { await load() }
            .task { await loadTips(more: false) }
        }
    }

    /// The people behind one card: tips with their amounts, the rest with a link to the
    /// action's transaction.
    @ViewBuilder
    private func kindScreen(_ tab: EngagementTab) -> some View {
        VStack(spacing: 0) {
            if tab == .tips {
                tipsList
            } else if isLoading {
                Spacer()
                ProgressView()
                Spacer()
            } else {
                let rows = entries[tab] ?? []
                if rows.isEmpty, loadFailed {
                    Spacer()
                    KaPostsLoadFailedView(message: AppLocalization.string("Couldn't reach the network. Try again in a moment.")) {
                        Task { await load() }
                    }
                    Spacer()
                } else if rows.isEmpty {
                    emptyState
                } else {
                    let triggerId = kaPostsPrefetchTriggerId(rows)
                    List {
                        ForEach(rows) { entry in
                            entryRow(entry)
                                .onAppear {
                                    guard entry.id == triggerId else { return }
                                    Task { await loadMore() }
                                }
                        }
                        KaPostsLoadMoreFooter(state: page) {
                            page.prepareManualRetry()
                            Task { await loadMore() }
                        }
                        .listRowSeparator(.hidden)
                    }
                    .listStyle(.plain)
                }
            }
        }
        .navigationTitle(LocalizedStringKey(tab.rawValue))
        .navigationBarTitleDisplayMode(.inline)
        .kaPostsStatusChrome()
    }

    /// A square like the .kachat domains cards: the kind's icon, its count big in the middle,
    /// the kind's name under it. A dash while the first count is still loading.
    private func kindCard(_ tab: EngagementTab) -> some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .overlay {
                VStack(spacing: 8) {
                    kindIcon(tab)
                        .frame(height: 26)
                    Text(verbatim: countText(tab))
                        .font(.system(size: 40, weight: .heavy, design: .rounded).monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                    Text(LocalizedStringKey(tab.rawValue))
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .padding(.horizontal, 8)
            }
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(.regularMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(KPalette.hairline, lineWidth: 0.8)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    /// The same symbols and tints as the post's action bar.
    @ViewBuilder
    private func kindIcon(_ tab: EngagementTab) -> some View {
        switch tab {
        case .likes:
            Image(systemName: "heart.fill").font(.title2).foregroundColor(.red)
        case .dislikes:
            Image(systemName: "hand.thumbsdown.fill").font(.title2).foregroundColor(.orange)
        case .reposts:
            Image(systemName: "arrow.2.squarepath").font(.title2.weight(.semibold)).foregroundColor(.accentColor)
        case .quotes:
            Image(systemName: "quote.bubble.fill").font(.title2).foregroundColor(.accentColor)
        case .tips:
            Image("KaspaLogo").resizable().scaledToFit().frame(width: 26, height: 26)
        }
    }

    /// The card's number. Likes, dislikes and tips also have the post's own counters, so the
    /// larger of those and the people loaded so far; reposts and quotes are counted from the
    /// list, with a "+" while more pages are still to load.
    private func countText(_ tab: EngagementTab) -> String {
        if tab == .tips {
            return (tipsLoaded && !tipsFailed) || post.tips > 0 ? "\(max(post.tips, tips.count))" : "\u{2013}"
        }
        let loaded = entries[tab]?.count ?? 0
        // a failed read says nothing about how many (audit 2026-12-31-2 L)
        let firstPageIn = !entries.isEmpty || post.remoteId == nil
        switch tab {
        case .likes: return firstPageIn || post.likes > 0 ? "\(max(post.likes, loaded))" : "\u{2013}"
        case .dislikes: return firstPageIn || post.dislikes > 0 ? "\(max(post.dislikes, loaded))" : "\u{2013}"
        default:
            guard firstPageIn else { return "\u{2013}" }
            return page.hasMore && loaded > 0 ? "\(loaded)+" : "\(loaded)"
        }
    }

    /// Tips: who tipped, how much and when, newest first.
    @ViewBuilder
    private var tipsList: some View {
        if !tipsLoaded {
            Spacer()
            ProgressView()
            Spacer()
        } else if tips.isEmpty, tipsFailed {
            Spacer()
            KaPostsLoadFailedView(message: AppLocalization.string("Couldn't reach the network. Try again in a moment.")) {
                tipsLoaded = false
                Task { await loadTips(more: false) }
            }
            Spacer()
        } else if tips.isEmpty {
            Spacer()
            Text("No tips yet.")
                .foregroundColor(.secondary)
            Spacer()
        } else {
            List {
                ForEach(tips) { tip in
                    tipRow(tip)
                }
                if tipsHasMore {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .task { await loadTips(more: true) }
                        .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
        }
    }

    private func tipRow(_ tip: KaPostsAPIClient.KTip) -> some View {
        let address = KaPostsAPIClient.kaspaAddress(fromPubkey: tip.userPublicKey) ?? ""
        return HStack(spacing: 12) {
            KNSAvatarView(
                avatarURLString: nil,
                fallbackText: displayName(for: address),
                size: 38,
                contactAddress: address
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(displayName(for: address))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(Date(timeIntervalSince1970: TimeInterval(tip.timestamp) / 1000), style: .relative)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Text(verbatim: "\(KaspaUnit.plain(tip.amountSompi)) \(KaspaUnit.symbol)")
                .font(.subheadline.monospacedDigit().weight(.semibold))
                .foregroundColor(.accentColor)
        }
    }

    private func loadTips(more: Bool) async {
        guard let postId = post.remoteId else { tipsLoaded = true; return }
        if more, tipsCursor == nil { return }
        do {
            let page = try await KaPostsAPIClient.shared.fetchTippers(postId: postId, before: more ? tipsCursor : nil)
            let known = Set(tips.map(\.id))
            tips = (more ? tips : []) + page.tips.filter { !more || !known.contains($0.id) }
            tipsCursor = page.pagination?.nextCursor
            tipsHasMore = page.pagination?.hasMore == true && tipsCursor != nil
            tipsFailed = false
        } catch {
            tipsHasMore = false
            if !more { tipsFailed = true }
        }
        tipsLoaded = true
    }

    private func entryRow(_ entry: EngagementEntry) -> some View {
        let address = KaPostsAPIClient.kaspaAddress(fromPubkey: entry.actorPubkey) ?? ""
        return HStack(spacing: 12) {
            KNSAvatarView(
                avatarURLString: nil,
                fallbackText: displayName(for: address),
                size: 38,
                contactAddress: address
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(displayName(for: address))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(entry.timestamp.formatted(.relative(presentation: .named).locale(AppLocalization.locale)))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button {
                if let url = settingsViewModel.settings.kaspaExplorer.txURL(for: entry.id) {
                    openURL(url)
                }
            } label: {
                Text("View")
                    .font(.caption.weight(.bold))
                    .foregroundColor(.accentColor)
                    .underline()
            }
            .buttonStyle(.plain)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "chart.bar")
                .font(.scaled(size: 40))
                .foregroundColor(.secondary)
            Text("Nothing here yet")
                .font(.headline)
            Text("When someone engages with this post, they'll show up here.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func displayName(for address: String) -> String {
        guard !address.isEmpty else { return AppLocalization.string("Unknown") }
        if let assigned = ContactsManager.shared.getContact(byAddress: address)?.assignedName {
            return KaPostsView.displayKasName(assigned)
        }
        // Who they are: their .kachat name (a .kas domain isn't identity since 5.2).
        if let name = KachatLive.identityName(address) { return name }
        return Contact.generateDefaultAlias(from: address)
    }

    /// Actor lists come from the KaChat indexer fork's get-post-engagement - works for ANY
    /// post. Falls back to the notification-stream derivation (own posts only) if the endpoint
    /// isn't available (older indexer deployment).
    private func load() async {
        await loadPage(reset: true)
    }

    private func loadMore() async {
        await loadPage(reset: false)
    }

    private func loadPage(reset: Bool) async {
        guard let postId = post.remoteId else { return }
        guard !page.isLoading else { return }
        guard reset || (page.hasMore && page.errorMessage == nil && !page.stalled) else { return }
        if reset {
            page.reset()
            seenActionIds = []
            loadFailed = false
        }
        let epoch = page.epoch
        let cursor = reset ? nil : page.cursor
        page.isLoading = true
        page.errorMessage = nil
        if reset { isLoading = true }
        defer { if reset { isLoading = false } }
        do {
            var seen = seenActionIds
            let batch = try await KaPostsPaginator.collect(
                from: cursor,
                fetch: { (before: String?, limit: Int) -> (items: [KaPostsAPIClient.KEngagementEntry], pagination: KaPostsAPIClient.KPagination?) in
                    let result = try await KaPostsAPIClient.shared.fetchPostEngagement(
                        postId: postId, limit: limit, before: before
                    )
                    return (result.entries, result.pagination)
                },
                keep: { (rows: [KaPostsAPIClient.KEngagementEntry]) -> [KaPostsAPIClient.KEngagementEntry] in
                    rows.filter { row in
                        guard !seen.contains(row.actionTxId) else { return false }
                        seen.insert(row.actionTxId)
                        return true
                    }
                }
            )
            guard page.epoch == epoch else { return }
            seenActionIds = seen
            var likes: [EngagementEntry] = reset ? [] : (entries[.likes] ?? [])
            var dislikes: [EngagementEntry] = reset ? [] : (entries[.dislikes] ?? [])
            var reposts: [EngagementEntry] = reset ? [] : (entries[.reposts] ?? [])
            var quotes: [EngagementEntry] = reset ? [] : (entries[.quotes] ?? [])
            for row in batch.items {
                let entry = EngagementEntry(
                    id: row.actionTxId,
                    actorPubkey: row.actorPubkey,
                    timestamp: Date(timeIntervalSince1970: TimeInterval(row.timestamp) / 1000)
                )
                switch row.kind {
                case "upvote": likes.append(entry)
                case "downvote": dislikes.append(entry)
                case "repost": reposts.append(entry)
                case "quote": quotes.append(entry)
                default: break
                }
            }
            entries = [.likes: likes, .dislikes: dislikes, .reposts: reposts, .quotes: quotes]
            page.apply(batch)
        } catch {
            guard page.epoch == epoch else { return }
            page.isLoading = false
            // Keep whatever is already listed; only a failed FIRST page falls back.
            guard reset else {
                page.errorMessage = UserFacingError.message(for: error)
                AppLog.log("[KaPosts] Engagement page failed: %@", error.localizedDescription)
                return
            }
            AppLog.log("[KaPosts] Engagement endpoint failed, falling back: %@", error.localizedDescription)
            if isOwnPost {
                await loadFromNotifications(postId: postId)
            } else {
                loadFailed = true
            }
        }
    }

    /// Legacy path: derive the lists from the requester's notification stream, filtered to this
    /// post. Reposts vs Quotes split on whether the quote carried text beyond the KaChat marker.
    /// Deliberately single-page: filtering a whole notification stream down to one post's
    /// actions is so sparse that paging it would burn requests for nothing - so this fallback
    /// marks the surface exhausted and shows no load-more affordance.
    private func loadFromNotifications(postId: String) async {
        page.hasMore = false
        do {
            let notifications = try await KaPostsAPIClient.shared.fetchNotifications(limit: 100).notifications
            var likes: [EngagementEntry] = []
            var dislikes: [EngagementEntry] = []
            var reposts: [EngagementEntry] = []
            var quotes: [EngagementEntry] = []
            for notification in notifications where notification.contentId == postId {
                let entry = EngagementEntry(
                    id: notification.id,
                    actorPubkey: notification.userPublicKey,
                    timestamp: Date(timeIntervalSince1970: TimeInterval(notification.timestamp) / 1000)
                )
                switch notification.contentType {
                case "vote":
                    if notification.voteType == "upvote" { likes.append(entry) }
                    else if notification.voteType == "downvote" { dislikes.append(entry) }
                case "quote":
                    let text = KaPostsAPIClient.stripMarker(notification.decodedContent ?? "")
                    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        reposts.append(entry)
                    } else {
                        quotes.append(entry)
                    }
                default:
                    break
                }
            }
            entries = [.likes: likes, .dislikes: dislikes, .reposts: reposts, .quotes: quotes]
        } catch {
            loadFailed = true
            AppLog.log("[KaPosts] Engagement load failed: %@", error.localizedDescription)
        }
    }
}

// MARK: - Follow lists (profile > Following / Followers)

/// Full list of accounts you follow or that follow you, reached by tapping the counts on the
/// KaPosts profile. Server (K indexer) is the source for followers; Following merges the
/// server list with the local follow store so pre-wiring follows still show.
struct KaPostsFollowListView: View {
    /// `.kachat` names, banners and bios (`KachatLive.identityName` and friends) land on their own: through
    /// `IdentityChangeTicker`, one batch per quarter second, not each store (audit 2026-12-10-2 L10).
    @ObservedObject private var identityTicker = IdentityChangeTicker.shared
    enum Kind {
        case following
        case followers

        var title: String { self == .following ? "Following" : "Followers" }
    }

    let kind: Kind
    let localFollowing: Set<String>
    /// The profile whose follow list this is. nil = the signed-in user's own list (loaded via
    /// requesterPubkey, with locally-stored follows merged in); non-nil = another user's list.
    let targetPubkey: String?
    /// Routes through KaPostsView.toggleFollowSubmitting - local store toggle + the on-chain
    /// follow/unfollow tx (and its toast) when the pubkey is known.
    let onToggleFollow: (String, String?) -> Void

    /// Own list when no target pubkey is supplied; only then do we merge local-only follows.
    private var isOwnList: Bool { targetPubkey == nil }

    @ObservedObject private var followStore = KaPostsFollowStore.shared

    struct Entry: Identifiable {
        let address: String
        let pubkey: String?
        let timestamp: Date?
        var id: String { address }
    }

    @State private var entries: [Entry] = []
    @State private var isLoading = true
    /// Endless-scroll state for the server-side follow list (the locally-merged rows are a
    /// fixed tail, see `load`).
    @State private var page = KaPostsPageState()

    init(kind: Kind, localFollowing: Set<String>, targetPubkey: String? = nil, onToggleFollow: @escaping (String, String?) -> Void) {
        self.kind = kind
        self.localFollowing = localFollowing
        self.targetPubkey = targetPubkey
        self.onToggleFollow = onToggleFollow
    }

    var body: some View {
        followListBody.environment(\.avatarLooksUpAnyone, true)
    }

    private var followListBody: some View {
        Group {
            if isLoading, entries.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if entries.isEmpty {
                // Pull to refresh works here too, and a failed first page says so instead of
                // "No followers yet" (audit 2026-12-10-5 M9).
                ScrollView {
                    if let failure = page.errorMessage {
                        KaPostsLoadFailedView(message: failure) {
                            Task { await load() }
                        }
                        .padding(.top, 120)
                    } else {
                        emptyState
                            .padding(.top, 120)
                    }
                }
                .refreshable { await load() }
            } else {
                let triggerId = kaPostsPrefetchTriggerId(entries)
                List {
                    ForEach(entries) { entry in
                        entryRow(entry)
                            .onAppear {
                                guard entry.id == triggerId else { return }
                                Task { await loadPage(reset: false) }
                            }
                    }
                    KaPostsLoadMoreFooter(state: page) {
                        page.prepareManualRetry()
                        Task { await loadPage(reset: false) }
                    }
                    .listRowSeparator(.hidden)
                }
                .listStyle(.plain)
                .refreshable { await load() }
            }
        }
        .navigationTitle(LocalizedStringKey(kind.title))
        .navigationBarTitleDisplayMode(.inline)
        .kaPostsStatusChrome()
        .task { await load() }
    }

    private func entryRow(_ entry: Entry) -> some View {
        HStack(spacing: 12) {
            KNSAvatarView(
                avatarURLString: nil,
                fallbackText: displayName(for: entry.address),
                size: 38,
                contactAddress: entry.address
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(displayName(for: entry.address))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if let timestamp = entry.timestamp {
                    Text(timestamp.formatted(.relative(presentation: .named).locale(AppLocalization.locale)))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            // Quick follow controls: Unfollow in the Following list; Follow Back (or Unfollow)
            // in your own Followers list. Rows stay in place after a toggle so it's reversible.
            if entry.address != WalletManager.shared.currentWallet?.publicAddress {
                let isFollowing = followStore.isFollowing(entry.address)
                Button {
                    Haptics.impact(.light)
                    onToggleFollow(entry.address, entry.pubkey)
                } label: {
                    Text(isFollowing ? "Unfollow" : (kind == .followers && targetPubkey == nil ? "Follow Back" : "Follow"))
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .tint(isFollowing ? Color.secondary.opacity(0.35) : Color.accentColor)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: kind == .following ? "person.badge.plus" : "person.2")
                .font(.scaled(size: 40))
                .foregroundColor(.secondary)
            (kind == .following ? Text("Not following anyone yet") : Text("No followers yet"))
                .font(.headline)
            Text(kind == .following
                 ? "Accounts you follow will show up here."
                 : "When someone follows you, they'll show up here.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func displayName(for address: String) -> String {
        guard !address.isEmpty else { return AppLocalization.string("Unknown") }
        if let assigned = ContactsManager.shared.getContact(byAddress: address)?.assignedName {
            return KaPostsView.displayKasName(assigned)
        }
        // Who they are: their .kachat name (a .kas domain isn't identity since 5.2).
        if let name = KachatLive.identityName(address) { return name }
        return Contact.generateDefaultAlias(from: address)
    }

    private func load() async {
        await loadPage(reset: true)
    }

    /// Pages the server list (newest-first, cursor-driven). Locally-stored follows the indexer
    /// hasn't caught up on are merged in as a fixed tail AFTER the server rows, and stay there
    /// as further pages arrive - they have no cursor position of their own.
    private func loadPage(reset: Bool) async {
        guard !page.isLoading else { return }
        guard reset || (page.hasMore && page.errorMessage == nil && !page.stalled) else { return }
        if reset { page.reset() }
        let epoch = page.epoch
        let cursor = reset ? nil : page.cursor
        page.isLoading = true
        page.errorMessage = nil
        if reset { isLoading = true }
        guard let pubkey = targetPubkey ?? (try? KaPostsAPIClient.shared.requesterPubkey()) else {
            page.isLoading = false
            page.hasMore = false
            isLoading = false
            if reset { entries = localOnlyEntries(excluding: []) }
            return
        }
        // Only hide the signed-in user from their OWN list (you never follow yourself). On another
        // user's list you legitimately may appear, and should - the row hides just the Follow button.
        let myAddress = isOwnList ? WalletManager.shared.currentWallet?.publicAddress : nil
        do {
            var seen: Set<String> = reset ? [] : Set(entries.map(\.address))
            let batch = try await KaPostsPaginator.collect(
                from: cursor,
                fetch: { (before: String?, limit: Int) -> (items: [KaPostsAPIClient.KFollowUser], pagination: KaPostsAPIClient.KPagination?) in
                    let result = try await KaPostsAPIClient.shared.fetchFollowList(
                        ofPubkey: pubkey, followers: kind == .followers, limit: limit, before: before
                    )
                    return (result.users, result.pagination)
                },
                keep: { (users: [KaPostsAPIClient.KFollowUser]) -> [Entry] in
                    users.compactMap { user in
                        guard let address = KaPostsAPIClient.kaspaAddress(fromPubkey: user.userPublicKey),
                              address != myAddress,
                              !seen.contains(address) else { return nil }
                        seen.insert(address)
                        let date = user.timestamp.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
                        return Entry(address: address, pubkey: user.userPublicKey, timestamp: date)
                    }
                }
            )
            guard page.epoch == epoch else { return }
            // Server rows keep their (descending) order; the local-only tail is recomputed so
            // an entry that just arrived from the indexer stops being duplicated locally.
            var serverRows = reset ? [] : entries.filter { $0.pubkey != nil }
            serverRows.append(contentsOf: batch.items)
            entries = serverRows + localOnlyEntries(excluding: Set(serverRows.map(\.address)))
            page.apply(batch)
            isLoading = false
        } catch {
            guard page.epoch == epoch else { return }
            page.isLoading = false
            page.errorMessage = UserFacingError.message(for: error)
            isLoading = false
            if reset {
                // First page failed: still show the local follows rather than an empty screen.
                entries = localOnlyEntries(excluding: [])
            }
            AppLog.log("[KaPosts] Follow list load failed: %@", error.localizedDescription)
        }
    }

    /// Locally-stored follows the indexer hasn't reported (own Following list only).
    private func localOnlyEntries(excluding known: Set<String>) -> [Entry] {
        guard isOwnList, kind == .following else { return [] }
        return localFollowing
            .filter { !known.contains($0) && $0 != WalletManager.shared.currentWallet?.publicAddress }
            .sorted()
            .map { Entry(address: $0, pubkey: nil, timestamp: nil) }
    }
}


// MARK: - Notifications (Profile's bell)

/// Who did what to YOUR content, from the indexer's notification stream - likes, dislikes,
/// replies, quotes/reposts, X-style. Identity is KNS-resolved from the actor's pubkey like
/// everywhere else; muted/blocked actors are filtered out.
/// Shown only behind Profile's bell (`AllNotificationsView`): the wallet's notifications mixed in
/// by time, as a sheet with a large title and Done - no gear, no back arrow, no KaPosts status bar.
struct KaPostsNotificationsView: View {
    /// A wallet-only account's dock tab, with the other tabs' title and balance; Profile's bell's sheet otherwise.
    var inDock = false
    /// A follower's User Info, up over the bell (owner, 2026-12-02): nothing closes first, and
    /// closing it is back to the list.
    @State private var followerInfo: FollowerInfo?
    /// That screen's contact once it edits it; nobody is added just by looking.
    @State private var followerContact: Contact?
    private struct FollowerInfo: Identifiable {
        let address: String
        var id: String { address }
    }
    @ObservedObject private var walletCenter = GlobalNotificationCenter.shared
    @Environment(\.dismiss) private var dismiss
    /// `.kachat` names, banners and bios (`KachatLive.identityName` and friends) land on their own,
    /// through the ticker's quarter-second batch: observing the registry and the pictures
    /// re-sorted the whole list for every name the rows' own avatars looked up (audit P7).
    @ObservedObject private var identityTicker = IdentityChangeTicker.shared
    @ObservedObject private var moderationStore = KaPostsModerationStore.shared
    /// When the list was last loaded on appearing (see the `.task` below).
    @State private var lastLoadedAt: Date?
    @State private var showClearAllConfirm = false

    struct Item: Identifiable {
        enum Kind {
            case like, dislike, reply, quote, repost, follow, mention, tip, other

            var icon: String {
                switch self {
                case .like: return "heart.fill"
                case .dislike: return "hand.thumbsdown.fill"
                case .reply: return "bubble.left.fill"
                case .quote, .repost: return "arrow.2.squarepath"
                case .follow: return "person.fill.badge.plus"
                case .mention: return "at"
                case .tip: return "dollarsign.circle.fill" // drawn as the Kaspa logo in the row
                case .other: return "bell.fill"
                }
            }

            var tint: Color {
                switch self {
                case .like: return .red
                case .dislike: return .orange
                case .reply: return .accentColor
                case .quote, .repost: return .green
                case .follow: return .accentColor
                case .mention: return .accentColor
                case .tip: return .accentColor
                case .other: return .secondary
                }
            }

            /// The row's key, with the name in it (audit 2026-12-01-2 L14).
            var headlineKey: String {
                switch self {
                case .like: return "%@ liked your post"
                case .dislike: return "%@ disliked your post"
                case .reply: return "%@ replied to your post"
                case .quote: return "%@ quoted your post"
                case .repost: return "%@ reposted your post"
                case .follow: return "%@ followed you"
                case .mention: return "%@ mentioned you in a post"
                case .tip: return "%@ tipped your post"
                case .other: return "%@ interacted with your post"
                }
            }
        }

        let id: String        // the ACTION's txid
        let actorAddress: String
        let kind: Kind
        let snippet: String?  // reply/quote text, marker-stripped
        let timestamp: Date
        /// Post to open in-app when the row is tapped: the reply/quote itself (it's a post,
        /// shown with its "Replying to"/embed context), or YOUR post for votes/reposts.
        /// Nil for follows (nothing to open).
        let targetTxId: String?
        /// Tips only: what the tip paid, in sompi.
        var tipAmountSompi: UInt64? = nil

        /// The row's sentence with `name` in bold, from one key per action with the name in it,
        /// so each language puts the name where its word order wants it (audit 2026-12-01-2 L14).
        func headline(name: String) -> AttributedString {
            let locale = AppLocalization.locale
            // Formatted around a stand-in, then split there, so the bold range is the name's
            // place in the sentence whatever the name contains.
            let mark = "\u{E000}"
            let sentence: String
            if kind == .tip, let tipAmountSompi {
                sentence = String(format: AppLocalization.string("%1$@ tipped your post: %2$@"), locale: locale,
                                  mark, "\(KaspaUnit.plain(tipAmountSompi)) \(KaspaUnit.symbol)")
            } else {
                sentence = String(format: AppLocalization.string(kind.headlineKey), locale: locale, mark)
            }
            var result = AttributedString()
            let pieces = sentence.components(separatedBy: mark)
            for (position, piece) in pieces.enumerated() {
                if position > 0 {
                    var bold = AttributedString(name)
                    bold.inlinePresentationIntent = .stronglyEmphasized
                    result += bold
                }
                result += AttributedString(piece)
            }
            return result
        }
    }

    @State private var items: [Item] = []
    @State private var isLoading = true
    /// Endless-scroll state for the notification stream (cursor-paginated by the indexer).
    @State private var page = KaPostsPageState()

    /// `items` without anyone muted or blocked since they loaded: a load already leaves them
    /// out, and this takes their rows away at once rather than at the next reload.
    private var visibleItems: [Item] {
        items.filter { !moderationStore.isHidden($0.actorAddress) }
    }

    /// A row of the list: a KaPosts action, or (all-in-one only) a wallet notification.
    enum Row: Identifiable {
        case post(Item)
        case wallet(GlobalNotificationCenter.Entry)

        var id: String {
            switch self {
            case .post(let item): return "p:" + item.id
            case .wallet(let entry): return "w:" + entry.id
            }
        }

        var date: Date {
            switch self {
            case .post(let item): return item.timestamp
            case .wallet(let entry): return Date(timeIntervalSince1970: TimeInterval(entry.timestamp) / 1000)
            }
        }
    }

    /// The KaPosts rows with the wallet's mixed in, newest first. While older KaPosts pages are
    /// still to come, a wallet row older than the last loaded post waits for them, so the order
    /// stays right as the list grows.
    private func rows(_ visible: [Item]) -> [Row] {
        let posts = visible.map(Row.post)
        var wallet = walletCenter.entries.map(Row.wallet)
        if page.hasMore, page.errorMessage == nil, let oldest = visible.map(\.timestamp).min() {
            wallet = wallet.filter { $0.date >= oldest }
        }
        return (posts + wallet).sorted { $0.date > $1.date }
    }

    var body: some View {
        notificationsBody.environment(\.avatarLooksUpAnyone, true)
    }

    private var notificationsBody: some View {
        NavigationStack {
            Group {
                if inDock {
                    VStack(spacing: 0) {
                        PinnedListHeader(title: "Notifications")
                        listContent
                    }
                } else {
                    listContent
                }
            }
                .navigationTitle("Notifications")
                .navigationBarTitleDisplayMode(inDock ? .inline : .large)
                .toolbar {
                    if inDock {
                        ToolbarItem(placement: .principal) { BalanceToolbarLabel() }
                    }
                    // Clear All, top left (owner, 2026-11-28); rows also swipe left to delete.
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Clear All") { showClearAllConfirm = true }
                            .disabled(rows(visibleItems).isEmpty)
                    }
                    if !inDock {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { dismiss() }
                        }
                    }
                }
        }
        // asked in the app's panel (owner, 2026-12-05; the system's dialog before)
        .panelQuestion("Clear All Notifications?",
                       note: "They're removed from this list on this phone. New notifications still come in.",
                       isPresented: $showClearAllConfirm, choices: [
                           .init(title: "Clear All", icon: "trash", isDestructive: true) { clearAll() },
                           .init(title: "Cancel", icon: "xmark"),
                       ])
    }

    /// Clear All: the wallet's rows go with their ids, KaPost's up to the newest one loaded (the
    /// indexer serves them again, so `KaPostsNotificationCenter` keeps them out).
    private func clearAll() {
        // Only what was loaded sets the cut-off: with no Posts rows yet (still loading, the
        // indexer down) nothing unseen is hidden for good (audit 2026-11-28 M9).
        if let newestLoaded = items.map({ Int64(($0.timestamp.timeIntervalSince1970 * 1000).rounded()) }).max() {
            KaPostsNotificationCenter.shared.clearAll(through: newestLoaded)
        }
        // Only the wallet rows on screen: `rows` holds back ones older than the oldest loaded
        // post while more pages are to come, and those weren't seen (audit 2026-11-29).
        let shownWalletIds: [String] = rows(visibleItems).compactMap { row in
            if case .wallet(let entry) = row { return entry.id }
            return nil
        }
        walletCenter.remove(ids: shownWalletIds)
        items = []
        // a page still loading is dropped, so it can't put cleared rows back (nor end the spinner: done here, audit 2026-12-31)
        page.reset()
        page.hasMore = false
        isLoading = false
        Haptics.success()
    }

    private func deleteButton(_ action: @escaping () -> Void) -> some View {
        Button(role: .destructive, action: action) {
            Label("Delete", systemImage: "trash")
        }
        .tint(.red)
    }

    private var listContent: some View {
            Group {
                let visible = visibleItems
                let all = rows(visible)
                if isLoading, all.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if all.isEmpty {
                    ScrollView {
                        // a failed first page isn't "Nothing yet" (audit 2026-12-10-5 M9)
                        if let failure = page.errorMessage, !page.isLoading {
                            KaPostsLoadFailedView(message: failure) {
                                Task { if await load() { lastLoadedAt = Date() } }
                            }
                            .padding(.top, 120)
                        } else {
                            emptyState
                                .frame(maxWidth: .infinity)
                                .padding(.top, 120)
                        }
                    }
                    .refreshable { await load() }
                } else {
                    let triggerId = kaPostsPrefetchTriggerId(visible)
                    List {
                        ForEach(all) { row in
                            switch row {
                            case .post(let item):
                                itemRow(item)
                                    .onAppear {
                                        guard item.id == triggerId else { return }
                                        Task { await loadMore() }
                                    }
                                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                        deleteButton {
                                            KaPostsNotificationCenter.shared.dismiss(id: item.id)
                                            withAnimation { items.removeAll { $0.id == item.id } }
                                        }
                                    }
                            case .wallet(let entry):
                                walletRow(entry)
                                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                        deleteButton {
                                            withAnimation { walletCenter.remove(id: entry.id) }
                                        }
                                    }
                            }
                        }
                        KaPostsLoadMoreFooter(state: page) {
                            page.prepareManualRetry()
                            Task { await loadMore() }
                        }
                        .listRowSeparator(.hidden)
                    }
                    .listStyle(.plain)
                    .refreshable { await load() }
                }
            }
            .task {
                // Coming back to the tab keeps what was scrolled in, unless something arrived since;
                // pull to refresh still reloads. Stamped only once a load worked.
                if let at = lastLoadedAt, Date().timeIntervalSince(at) < 120,
                   (KaPostsNotificationCenter.shared.lastArrivalAt ?? .distantPast) < at { return }
                if await load() { lastLoadedAt = Date() }
            }
            // The open-conversation rule for KaPosts: while this stream is on screen,
            // AppDelegate.willPresent suppresses kaposts banners (local and push alike).
            .sheet(item: $followerInfo) { target in
                ChatInfoView(
                    contact: Binding(
                        get: {
                            if let shown = followerContact, shown.address == target.address { return shown }
                            return ContactsManager.shared.getContact(byAddress: target.address)
                                ?? Contact(address: target.address, isAutoAdded: true)
                        },
                        set: { followerContact = $0 }
                    ),
                    // Open Chat and See All Posts leave for another tab: the bell goes with it
                    closeHost: { dismiss() }
                )
            }
            .onAppear { KaPostsNotificationService.shared.isNotificationsScreenVisible = true }
            .onDisappear { KaPostsNotificationService.shared.isNotificationsScreenVisible = false }
            // the indexer's back: the real list, not the saved one
            .onReceive(NotificationCenter.default.publisher(for: .kaPostsIndexerAvailabilityChanged)) { _ in
                guard !KaPostsIndexerHealth.shared.isDown else { return }
                Task { if await load() { lastLoadedAt = Date() } }
            }
    }

    /// A tapped notification goes straight to what it is about: the post (a reply or quote
    /// itself, or your post for a like, repost or tip), on the Feed tab. A follow has no post,
    /// so it opens the follower's User Info.
    private func open(_ item: Item) {
        if item.targetTxId == nil, !item.actorAddress.isEmpty,
           item.actorAddress.lowercased() != WalletManager.shared.currentWallet?.publicAddress.lowercased() {
            followerContact = nil
            followerInfo = FollowerInfo(address: item.actorAddress)
            return
        }
        // the sheet closes first, then the post or profile opens on the KaPosts tab
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { route(item) }
    }

    private func route(_ item: Item) {
        if let target = item.targetTxId {
            KaPostsDeepLink.pendingPostTxId = target
            NotificationCenter.default.post(name: .openKaPost, object: nil, userInfo: [:])
        } else if !item.actorAddress.isEmpty {
            KaPostsDeepLink.openProfile(address: item.actorAddress)
        }
    }

    /// Built once per language, like KaPostCellView's relative formatter: `.relative(presentation:)`
    /// makes a fresh style per call, and this runs for every notification row on every render. In
    /// the language picked in K, not the phone's (audit 2026-12-10-3 L12).
    private static var relativeTimeFormatCache: (id: String, style: Date.RelativeFormatStyle)?
    private static var relativeTimeFormat: Date.RelativeFormatStyle {
        let locale = AppLocalization.locale
        if let cached = relativeTimeFormatCache, cached.id == locale.identifier { return cached.style }
        let style = Date.RelativeFormatStyle(presentation: .named, locale: locale)
        relativeTimeFormatCache = (locale.identifier, style)
        return style
    }

    /// A wallet notification (Kaspa or kUSDT received), drawn like the KaPosts rows; it opens
    /// the address or token it is about (`GlobalNotificationCenter.open`).
    private func walletRow(_ entry: GlobalNotificationCenter.Entry) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(Color.accentColor.opacity(0.15))
                if entry.source == .wallet {
                    Image("KaspaLogo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 22, height: 22)
                } else {
                    Image(systemName: entry.source.icon)
                        .font(.scaled(size: 18, weight: .semibold))
                        .foregroundColor(.accentColor)
                }
            }
            .frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title)
                    .font(.subheadline.weight(.bold))
                    .lineLimit(2)
                if !entry.body.isEmpty {
                    Text(entry.body)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .lineLimit(3)
                }
                Text(Date(timeIntervalSince1970: TimeInterval(entry.timestamp) / 1000)
                    .formatted(Self.relativeTimeFormat))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.forward")
                .font(.caption2.weight(.bold))
                .foregroundColor(.secondary)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            Haptics.impact(.light)
            GlobalNotificationCenter.open(entry) { dismiss() }
        }
        // One element VoiceOver can open, as a tap does (audit 2026-12-10-3 L11).
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { GlobalNotificationCenter.open(entry) { dismiss() } }
    }

    private func itemRow(_ item: Item) -> some View {
        HStack(alignment: .top, spacing: 12) {
            KNSAvatarView(
                avatarURLString: nil,
                fallbackText: displayName(for: item.actorAddress),
                size: 38,
                contactAddress: item.actorAddress
            )
            .overlay(alignment: .bottomTrailing) {
                Group {
                    if item.kind == .tip {
                        // the Tip button's own mark
                        Image("KaspaLogo")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 12, height: 12)
                    } else {
                        Image(systemName: item.kind.icon)
                            .font(.scaled(size: 10, weight: .bold))
                            .foregroundColor(item.kind.tint)
                    }
                }
                    .padding(3)
                    .background(Circle().fill(Color(uiColor: .systemBackground)))
                    .offset(x: 4, y: 4)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(item.headline(name: displayName(for: item.actorAddress)))
                    .font(.subheadline)
                    .lineLimit(2)
                if let snippet = item.snippet, !snippet.isEmpty {
                    Text(verbatim: snippet)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .lineLimit(3)
                }
                Text(item.timestamp.formatted(Self.relativeTimeFormat))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.forward")
                .font(.caption2.weight(.bold))
                .foregroundColor(.secondary)
        }
        .contentShape(Rectangle())
        // The whole row opens the post; no explorer link.
        .onTapGesture {
            Haptics.impact(.light)
            open(item)
        }
        // One element VoiceOver can open, as a tap does (audit 2026-12-10-3 L11).
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open(item) }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "bell")
                .font(.scaled(size: 40))
                .foregroundColor(.secondary)
            Text("Nothing yet")
                .font(.headline)
            Text(accountWord("When someone likes, replies to or shares your posts, or Kaspa or kUSDT arrives in your wallet, it shows up here."))
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
        }
    }

    private func displayName(for address: String) -> String {
        guard !address.isEmpty else { return AppLocalization.string("Unknown") }
        if let assigned = ContactsManager.shared.getContact(byAddress: address)?.assignedName {
            return KaPostsView.displayKasName(assigned)
        }
        // Who they are: their .kachat name (a .kas domain isn't identity since 5.2).
        if let name = KachatLive.identityName(address) { return name }
        return Contact.generateDefaultAlias(from: address)
    }

    /// Pull-to-refresh / first load: back to page one with the end-reached state cleared.
    /// Whether it loaded.
    @discardableResult
    private func load() async -> Bool {
        await loadPage(reset: true)
        return !page.isLoading && page.errorMessage == nil
    }

    private func loadMore() async {
        await loadPage(reset: false)
    }

    private func loadPage(reset: Bool) async {
        guard !page.isLoading else { return }
        guard reset || (page.hasMore && page.errorMessage == nil && !page.stalled) else { return }
        // Posts switched off: the bell lists the wallet's and mentions only
        guard KaPostsFeature.isEnabled else {
            items = []
            isLoading = false
            page.hasMore = false
            return
        }
        if reset { page.reset() }
        let epoch = page.epoch
        let cursor = reset ? nil : page.cursor
        page.isLoading = true
        page.errorMessage = nil
        if reset { isLoading = true }
        do {
            let myAddress = WalletManager.shared.currentWallet?.publicAddress
            // Muted/blocked actors and your own actions are dropped client-side, so a server
            // page can shrink a lot - the paginator keeps pulling until enough rows survive.
            var seen: Set<String> = reset ? [] : Set(items.map(\.id))
            var newestSeenTimestamp: Int64 = 0
            var oldestSeenTimestamp: Int64 = .max
            let removedFromBell = KaPostsNotificationCenter.shared
            let batch = try await KaPostsPaginator.collect(
                from: cursor,
                fetch: { (before: String?, limit: Int) -> (items: [KaPostsAPIClient.KNotification], pagination: KaPostsAPIClient.KPagination?) in
                    // the last page reached what Clear All hid: nothing older can show
                    if oldestSeenTimestamp <= removedFromBell.clearedThrough { return ([], nil) }
                    let result = try await KaPostsAPIClient.shared.fetchNotifications(limit: limit, before: before)
                    return (result.notifications, result.pagination)
                },
                keep: { (notifications: [KaPostsAPIClient.KNotification]) -> [Item] in
                    // Read once per page rather than per row - AppSettings.load() reads and
                    // decodes UserDefaults, and this runs over every notification fetched.
                    let settings = AppSettings.load()
                    // a reply listed as a reply and as a mention reads "replied" (`oneRowPerAction`)
                    return KaPostsAPIClient.oneRowPerAction(notifications).compactMap { notification in
                        newestSeenTimestamp = max(newestSeenTimestamp, notification.timestamp)
                        oldestSeenTimestamp = min(oldestSeenTimestamp, notification.timestamp)
                        guard !seen.contains(notification.id),
                              // deleted or cleared from the bell (owner, 2026-11-28)
                              !removedFromBell.isRemoved(id: notification.id, timestampMs: notification.timestamp),
                              let address = KaPostsAPIClient.kaspaAddress(fromPubkey: notification.userPublicKey),
                              address != myAddress,
                              !moderationStore.isHidden(address),
                              // A kind you switched off in Settings does not belong in this list
                              // either. The switch reads "do not tell me about this", and a list
                              // full of the thing you muted is the switch not working.
                              settings.shouldNotifyKaPostsAction(
                                  contentType: notification.contentType,
                                  voteType: notification.voteType
                              ) else { return nil }
                        seen.insert(notification.id)
                        let text = KaPostsAPIClient.stripMarker(notification.decodedContent ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let kind: Item.Kind
                        let targetTxId: String?
                        switch notification.contentType {
                        case "vote":
                            kind = notification.voteType == "downvote" ? .dislike : .like
                            targetTxId = notification.contentId
                        case "tip":
                            kind = .tip
                            targetTxId = notification.contentId
                        case "reply":
                            kind = .reply
                            targetTxId = notification.id
                        case "quote":
                            kind = text.isEmpty ? .repost : .quote
                            targetTxId = text.isEmpty ? notification.contentId : notification.id
                        case "follow":
                            kind = .follow
                            targetTxId = nil
                        case "mention":
                            kind = .mention
                            // A mention's acting content IS the post/comment mentioning you, so
                            // when the indexer leaves contentId empty fall back to the
                            // notification's own txid — otherwise mention rows have no target.
                            targetTxId = (notification.contentId?.isEmpty == false) ? notification.contentId : notification.id
                        default:
                            kind = .other
                            targetTxId = notification.contentId
                        }
                        return Item(
                            id: notification.id,
                            actorAddress: address,
                            kind: kind,
                            snippet: text.isEmpty ? nil : text,
                            timestamp: Date(timeIntervalSince1970: TimeInterval(notification.timestamp) / 1000),
                            targetTxId: targetTxId,
                            tipAmountSompi: kind == .tip ? notification.tipAmountSompi : nil
                        )
                    }
                }
            )
            guard page.epoch == epoch else { return }
            if reset {
                items = batch.items
                // Everything now on screen counts as seen - the local-notification poller
                // won't ping for it later. Only the first (newest) page can advance this.
                if newestSeenTimestamp > 0 {
                    KaPostsNotificationService.shared.markSeen(upTo: newestSeenTimestamp)
                }
            } else {
                items.append(contentsOf: batch.items)
            }
            page.apply(batch)
            // Past Clear All everything is hidden: stop paging through history that can't show.
            if oldestSeenTimestamp <= removedFromBell.clearedThrough { page.hasMore = false }
            isLoading = false
        } catch {
            guard page.epoch == epoch else { return }
            page.isLoading = false
            page.errorMessage = UserFacingError.message(for: error)
            isLoading = false
            AppLog.log("[KaPosts] Notifications load failed: %@", error.localizedDescription)
        }
    }
}


// MARK: - KaPosts page wrapper (shared navigation chrome)

/// KaPosts inside its navigation chrome - used by BOTH the standalone dock tab and the
/// chats-slot presentation, so the header (balance centered, green connection dot top right,
/// bold large title) is rendered by the exact same UIKit bar as Chats and Public Chats and
/// never shifts between pages.
struct KaPostsPageView: View {
    var body: some View {
        NavigationStack {
            KaPostsView()
                // Inline, because the title itself is now pinned chrome inside KaPostsView -
                // see feedTabBar. The bar keeps the dot and the balance either side of it.
                .navigationTitle("Posts")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        BalanceToolbarLabel()
                    }
                }
        }
    }
}


/// X-style ring meter shared by the post composer and the reply bar: fills toward the
/// 25,000 limit, flips orange in the final 10% with a live remaining count, red at the wall.
/// Hidden while empty.
struct KaPostCharacterMeter: View {
    /// `KaPostsView.postLength` of the text: bytes, one per English character.
    let count: Int

    var body: some View {
        let limit = KaPostsView.postCharacterLimit
        let progress = min(1, Double(count) / Double(limit))
        let remaining = limit - count
        let nearLimit = progress >= 0.9
        let ringColor: Color = remaining <= 0 ? .red : (nearLimit ? .orange : .accentColor)
        return HStack(spacing: 6) {
            if nearLimit {
                Text("\(remaining)")
                    .font(.caption2.weight(.bold))
                    .monospacedDigit()
                    .foregroundColor(ringColor)
            }
            ZStack {
                Circle()
                    .stroke(Color.secondary.opacity(0.25), lineWidth: 2.5)
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(ringColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 20, height: 20)
            .animation(.easeOut(duration: 0.15), value: progress)
        }
        .opacity(count == 0 ? 0 : 1)
    }
}


/// A profile's bio, always whole, as on X: no More, no Show less, no sheet (owner, 2026-12-25). Its links open when tapped,
/// whoever's profile it is.
struct ProfileBioText: View {
    let bio: String

    var body: some View {
        Text(Self.linked(bio))
            .font(.subheadline)
            .fixedSize(horizontal: false, vertical: true)
            // the bio is anyone's: its links go through K's router, which keeps K's own in K and opens only the
            // web and email outside it
            .environment(\.openURL, OpenURLAction { url in
                KaChatLinkRouter.openAnywhere(url)
                return .handled
            })
    }

    private final class LinkedBox {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }
    private static let linkedCache: NSCache<NSString, LinkedBox> = {
        let cache = NSCache<NSString, LinkedBox>()
        cache.countLimit = 100
        return cache
    }()

    /// The bio with its links tappable, only those K would open: no other app's scheme looks like a link.
    private static func linked(_ bio: String) -> AttributedString {
        if let cached = linkedCache.object(forKey: bio as NSString) { return cached.value }
        var text = AttributedString(bio)
        let whole = NSRange(location: 0, length: (bio as NSString).length)
        for match in linkDetector?.matches(in: bio, options: [], range: whole) ?? [] {
            guard let url = match.url, let found = Range(match.range, in: bio), let range = Range(found, in: text),
                  KaChatInternalLink.parse(url) != nil || KaChatLinkRouter.isSafeExternalLink(url) else { continue }
            text[range].link = url
            text[range].underlineStyle = .single
        }
        linkedCache.setObject(LinkedBox(text), forKey: bio as NSString)
        return text
    }
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
}

// MARK: - Persistent status chrome

extension View {
    /// Repeats the feed's own header indicators - chatting balance centered, green connection dot
    /// top right - on every screen that stacks in front of it. Reading a thread or a profile is
    /// still "being in KaPosts", and both indicators answer questions that come up mid-read:
    /// whether a like that isn't landing is the network's fault, and whether there is enough KAS
    /// to reply at all.
    ///
    /// The balance takes the inline title's slot deliberately. "Post" and "Profile" restate what
    /// is plainly on screen; the connection state and the balance are not visible anywhere else
    /// once a sheet covers the feed.
    /// `.textSelection(.enabled)` and `.disabled` are different concrete types, so the choice
    /// cannot be a ternary. Non-selectable is the default, hence the plain `self`.
    @ViewBuilder
    func selectableText(_ enabled: Bool) -> some View {
        if enabled {
            self.textSelection(.enabled)
        } else {
            self
        }
    }

    /// A KaPosts cover that behaves like a pushed screen: it slides in from the right, and a
    /// drag from the left edge pulls it out with the finger - let go past a third of the way
    /// (or flick) and it is gone, otherwise it settles back. The covers are full-screen covers
    /// because each must stack above the one that opened it, and a cover's own transition is
    /// vertical; openers present it through `kaPostsPresent` (no cover animation) and this
    /// draws the push instead, over a clear presentation background so the screen beneath
    /// shows through. `onBack` is the same action the old Back button ran.
    /// `closes` says whether `onBack` closes the cover (a thread one level deep) rather than
    /// swapping a level in place; nil means it always closes.
    func kaPostsSlideCover(closes: (() -> Bool)? = nil, onBack: @escaping () -> Void) -> some View {
        modifier(KaPostsSlideCover(onBack: onBack, closes: closes ?? { true }))
    }

    func kaPostsStatusChrome() -> some View {
        modifier(KaPostsStatusChrome())
    }

    /// A dock tab's title, fixed above its scrolling content like the Feed's: the status chrome
    /// fills the nav bar's center, and a system large title would move with the scroll view.
    /// With something beside it (Profile's
    /// Share Profile, owner's call, 2026-11-21).
    func kaPostsFixedTitle<Accessory: View>(
        _ title: LocalizedStringKey,
        @ViewBuilder accessory: () -> Accessory
    ) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Text(title)
                    .font(.largeTitle.weight(.bold))
                    .lineLimit(1)
                accessory()
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
            Divider()
            self
        }
    }
}

/// The dot-and-balance bar every KaPosts screen carries - and, on a screen that is the root of
/// a slide cover, a back chevron on the leading side, since otherwise the only way out of it
/// is the edge swipe. The dot sits top right, so the leading side is free for Back. The action comes down the environment from `kaPostsSlideCover`; a
/// screen pushed INSIDE a cover (a follow list) has the system back and clears it.
private struct KaPostsStatusChrome: ViewModifier {
    @Environment(\.kaPostsBack) private var back

    func body(content: Content) -> some View {
        content.toolbar {
            if let back {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        Haptics.selection()
                        back()
                    } label: {
                        Image(systemName: "chevron.backward")
                            .font(.body.weight(.semibold))
                    }
                    .accessibilityLabel("Back")
                }
            }
            ToolbarItem(placement: .principal) {
                BalanceToolbarLabel()
            }
        }
    }
}

private struct KaPostsBackKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    /// Closes the KaPosts cover this screen is the root of, with the slide - nil where there
    /// is no cover to close (the feed itself, a screen pushed inside a cover).
    var kaPostsBack: (() -> Void)? {
        get { self[KaPostsBackKey.self] }
        set { self[KaPostsBackKey.self] = newValue }
    }
}

/// Lets SwiftUI (the chrome's back button) reach the UIKit driver that owns the slide.
final class KaPostsSlideHandle {
    weak var driver: KaPostsSlideDriverView?
    var onBack: () -> Void = {}

    /// The cover on top right now - the one a thread opened from within it lives in.
    private static var attached: [KaPostsSlideHandle] = []
    static var topmost: KaPostsSlideHandle? { attached.last }
    static func didAttach(_ handle: KaPostsSlideHandle) {
        attached.removeAll { $0 === handle }
        attached.append(handle)
    }
    static func didDetach(_ handle: KaPostsSlideHandle) {
        attached.removeAll { $0 === handle }
    }

    func back() {
        if let driver {
            driver.slideOutThenBack()
        } else {
            kaPostsDismiss { self.onBack() }
        }
    }

    /// Content swapped in place for a deeper level (a comment opened from its thread): slide
    /// the new content in from the right over the picture of the level beneath.
    func slideIn() {
        driver?.slideInFromRight()
    }
}

/// Presents or dismisses a KaPosts cover with the cover's own animation off - the push is
/// drawn by `kaPostsSlideCover`. Takes the picture of the screen the slide reveals first.
func kaPostsPresent(withPicture: Bool = false, _ body: () -> Void) {
    KaPostsSlideSnapshot.capture(withPicture: withPicture)
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction, body)
}

/// The screen beneath a sliding cover, as a picture. A cover with a clear background had the
/// live feed composited under the moving screen on every frame of the drag - a second
/// full-screen list to draw - which is what made the slide stutter. A snapshot of the window,
/// taken the instant before the cover appears and shown dimmed behind the slide, is one static
/// image instead; the cover itself stays opaque. Captured at 1x: it is only ever seen dimmed
/// and moving.
enum KaPostsSlideSnapshot {
    /// One picture per level on screen: the feed under the first cover, that cover under the
    /// next, a thread under the comment opened from it. The slide (and the drag) reveals the
    /// level right beneath, so backing out of a comment shows its thread, not the feed.
    /// nil where only the snapshot view was taken: rendering the window on the CPU cost a
    /// hitch on every open (audit 2026-11-27 P3), and only the menu drawer, which draws its
    /// backdrop as an image, needs it.
    private static var stack: [UIImage?] = []
    /// The same levels as full-resolution snapshot views (`snapshotView`, drawn by the render
    /// server, no CPU render), for the slide. The 1x picture alone was blurry where the slide
    /// shows it undimmed - the last frames of a swipe back - and then snapped to the sharp feed
    /// (owner, 2026-11-25: "glitchy" sliding out of a post). nil where a snapshot wasn't given.
    private static var views: [UIView?] = []
    static var image: UIImage? { stack.last ?? nil }
    static var view: UIView? { views.last ?? nil }

    /// `withPicture` also renders the 1x image (the drawer's backdrop). It's rendered anyway
    /// when no snapshot view came back, so the slide still has something beneath it.
    static func capture(withPicture: Bool = false) {
        guard let window = UIApplication.shared.connectedScenes
                .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { return }
        let snapshot = window.snapshotView(afterScreenUpdates: false)
        var picture: UIImage?
        if withPicture || snapshot == nil {
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(bounds: window.bounds, format: format)
            picture = renderer.image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
            }
        }
        stack.append(picture)
        views.append(snapshot)
        if stack.count > 8 { stack.removeFirst(stack.count - 8) }
        if views.count > 8 { views.removeFirst(views.count - 8) }
    }

    static func pop() {
        if !stack.isEmpty { stack.removeLast() }
        if !views.isEmpty { views.removeLast() }
    }

    /// Every cover closed at once (the dock copy): no level is left to reveal.
    static func reset() {
        stack.removeAll()
        views.removeAll()
    }

    /// What goes beneath a sliding cover: the full-resolution snapshot, else the picture.
    static func beneathView() -> UIView {
        if let view {
            view.removeFromSuperview()
            return view
        }
        let picture = UIImageView(image: image)
        picture.contentMode = .scaleAspectFill
        return picture
    }
}

/// Dismisses a KaPosts cover, or pops a thread one level in place, with the cover's own
/// animation off - the driver has already drawn the slide - and drops the picture of the level
/// that is going away.
func kaPostsDismiss(_ body: () -> Void) {
    KaPostsSlideSnapshot.pop()
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction, body)
}

private struct KaPostsSlideCover: ViewModifier {
    let onBack: () -> Void
    let closes: () -> Bool
    @State private var handle = KaPostsSlideHandle()

    func body(content: Content) -> some View {
        content
            // Opaque from the SwiftUI side, whatever UIKit does to the hosting view's own
            // background (coming back from Safari reset it once, and the slide driver's
            // snapshot of the screen beneath showed through the whole cover).
            .background(Color(.systemBackground).ignoresSafeArea())
            .background(KaPostsSlideDriver(onBack: onBack, closes: closes, handle: handle))
            // The chrome's back chevron: same slide out as the edge swipe.
            .environment(\.kaPostsBack, { handle.back() })
    }
}

/// The push, driven by UIKit. The SwiftUI version moved the screen by writing an offset into
/// state on every frame of the drag, which re-evaluated the whole cover hierarchy each time
/// - a long list behind a moving finger. This does what a navigation pop does: it finds the
/// cover's own view controller, transforms its view's layer with Core Animation, and lets an
/// edge-pan recognizer drive that transform directly. Nothing in SwiftUI re-renders while the
/// finger moves. The snapshot of the screen beneath and a dim sit in the presentation
/// container under the moving view.
private struct KaPostsSlideDriver: UIViewRepresentable {
    let onBack: () -> Void
    let closes: () -> Bool
    let handle: KaPostsSlideHandle

    func makeUIView(context: Context) -> KaPostsSlideDriverView {
        let view = KaPostsSlideDriverView(onBack: onBack)
        view.closes = closes
        view.handle = handle
        handle.driver = view
        handle.onBack = onBack
        return view
    }

    func updateUIView(_ uiView: KaPostsSlideDriverView, context: Context) {
        uiView.onBack = onBack
        uiView.closes = closes
        handle.driver = uiView
        handle.onBack = onBack
    }
}

final class KaPostsSlideDriverView: UIView, UIGestureRecognizerDelegate {
    var onBack: () -> Void
    /// Whether `onBack` closes the cover (see `kaPostsSlideCover(closes:)`).
    var closes: () -> Bool = { true }
    weak var handle: KaPostsSlideHandle?
    /// A swipe back is under way: from the finger moving until the screen has gone, or is back in its place.
    private(set) static var isSwiping = false
    private weak var host: UIViewController?
    private weak var dim: UIView?
    private weak var beneath: UIView?
    private var attached = false
    /// The dock copy over this cover (`KaPostsDockCopy`), in the presentation container above
    /// the sliding view, so it holds still while the screen moves.
    private var dockHost: UIHostingController<KaPostsDockCopy>?
    /// The fade under the dock copy (`KaPostsDockFade`).
    private var fadeHost: UIHostingController<KaPostsDockFade>?
    /// How much the dock copy adds to the cover's bottom safe area, so the screen's last rows
    /// and its reply box sit above the dock instead of under it.
    private var dockSafeAreaInset: CGFloat = 0
    private var keyboardObservers: [NSObjectProtocol] = []

    init(onBack: @escaping () -> Void) {
        self.onBack = onBack
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        keyboardObservers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Lays the dock copy where the system dock sits: a floating capsule inset from the sides
    /// and a little into the bottom safe area.
    private func installDock(in container: UIView, for controller: UIViewController) {
        let dock = UIHostingController(rootView: KaPostsDockCopy())
        if #available(iOS 16.4, *) { dock.safeAreaRegions = [] }
        dock.view.backgroundColor = .clear
        let bottomInset = container.window?.safeAreaInsets.bottom ?? container.safeAreaInsets.bottom
        let gap = max(bottomInset - 12, 8)
        let height = KaPostsDockCopy.height
        dock.view.frame = CGRect(x: 21,
                                 y: container.bounds.height - gap - height,
                                 width: container.bounds.width - 42,
                                 height: height)
        dock.view.autoresizingMask = [.flexibleTopMargin, .flexibleWidth]
        // The screen fades out under the dock, as it does under the real one: without it the
        // copy's glass showed posts' text running through the icons (owner, 2026-11-25).
        let fade = UIHostingController(rootView: KaPostsDockFade())
        if #available(iOS 16.4, *) { fade.safeAreaRegions = [] }
        fade.view.backgroundColor = .clear
        fade.view.isUserInteractionEnabled = false
        let fadeTop = container.bounds.height - gap - height - KaPostsDockFade.rise
        fade.view.frame = CGRect(x: 0, y: fadeTop, width: container.bounds.width,
                                 height: container.bounds.height - fadeTop)
        fade.view.autoresizingMask = [.flexibleTopMargin, .flexibleWidth]
        container.addSubview(fade.view)
        fadeHost = fade
        container.addSubview(dock.view)
        dockHost = dock

        dockSafeAreaInset = max(0, height + gap + 6 - bottomInset)
        controller.additionalSafeAreaInsets.bottom = dockSafeAreaInset

        // The keyboard covers where the dock is: it steps aside, and so does its inset, so a
        // reply box sits right on the keyboard.
        let center = NotificationCenter.default
        keyboardObservers = [
            center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] _ in
                self?.setDockHidden(true)
            },
            center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in
                self?.setDockHidden(false)
            },
        ]
    }

    private func setDockHidden(_ hidden: Bool) {
        guard let dockView = dockHost?.view else { return }
        let fadeView = fadeHost?.view
        UIView.animate(withDuration: 0.2) {
            dockView.alpha = hidden ? 0 : 1
            fadeView?.alpha = hidden ? 0 : 1
        }
        dockView.isUserInteractionEnabled = !hidden
        host?.additionalSafeAreaInsets.bottom = hidden ? 0 : dockSafeAreaInset
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { Self.isSwiping = false }
        if window == nil, let handle {
            KaPostsSlideHandle.didDetach(handle)
        }
        guard window != nil else { return }
        // back in the window too, once what was over it closed: the next post opened there had no slide (audit 2026-12-31)
        if let handle { KaPostsSlideHandle.didAttach(handle) }
        guard !attached else { return }
        // The nearest view controller up the responder chain is the cover's own host.
        var responder: UIResponder? = self
        var found: UIViewController?
        while let current = responder {
            if let controller = current as? UIViewController { found = controller; break }
            responder = current.next
        }
        guard let controller = found, let container = controller.view.superview else { return }
        attached = true
        host = controller

        let width = container.bounds.width
        let picture = KaPostsSlideSnapshot.beneathView()
        picture.frame = container.bounds
        picture.transform = .identity
        picture.backgroundColor = .systemBackground
        picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let shade = UIView(frame: container.bounds)
        shade.backgroundColor = .black
        shade.alpha = 0
        shade.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.insertSubview(picture, belowSubview: controller.view)
        container.insertSubview(shade, aboveSubview: picture)
        beneath = picture
        dim = shade
        installDock(in: container, for: controller)

        let view = controller.view!
        view.backgroundColor = .systemBackground
        view.layer.shadowColor = UIColor.black.cgColor
        view.layer.shadowOpacity = 0.25
        view.layer.shadowRadius = 8
        view.layer.shadowOffset = CGSize(width: -4, height: 0)
        // A shadow path makes the shadow a one-time raster rather than per-frame work.
        view.layer.shadowPath = UIBezierPath(rect: view.bounds).cgPath

        view.transform = CGAffineTransform(translationX: width, y: 0)
        // the fade under the dock comes in with the screen, and leaves with it (`slideOut`)
        fadeHost?.view.alpha = 0
        UIView.animate(withDuration: 0.28, delay: 0, options: [.curveEaseOut]) {
            view.transform = .identity
            shade.alpha = 0.3
            self.fadeHost?.view.alpha = 1
        } completion: { _ in
            // The picture beneath is only for the slide; nothing sits under the cover once
            // it is in place (a drag puts it back for as long as the finger is down).
            self.removeBeneath()
        }

        let pan = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.edges = .left
        pan.delegate = self
        view.addGestureRecognizer(pan)
    }

    /// A deeper level drawn into this same view (see KaPostsSlideHandle.slideIn): the picture
    /// of the level beneath goes under, the view starts off to the right and slides in.
    func slideInFromRight() {
        guard let controller = host, let view = controller.view, let container = view.superview else { return }
        let width = max(container.bounds.width, 1)
        removeBeneath()
        insertBeneath(in: container, below: view)
        dim?.alpha = 0
        view.transform = CGAffineTransform(translationX: width, y: 0)
        UIView.animate(withDuration: 0.26, delay: 0, options: [.curveEaseOut]) {
            view.transform = .identity
            self.dim?.alpha = 0.3
        } completion: { _ in
            self.removeBeneath()
        }
    }

    /// The back chevron in the chrome: the same leaving as a completed swipe.
    func slideOutThenBack() {
        guard let controller = host, let view = controller.view, let container = view.superview else {
            kaPostsPresent { self.onBack() }
            return
        }
        insertBeneath(in: container, below: view)
        slideOut(view: view, controller: controller, width: max(container.bounds.width, 1), duration: 0.22)
    }

    private func slideOut(view: UIView, controller: UIViewController, width: CGFloat, duration: Double) {
        UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut]) {
            view.transform = CGAffineTransform(translationX: width, y: 0)
            self.dim?.alpha = 0
            self.fadeHost?.view.alpha = 0
        } completion: { _ in
            Self.isSwiping = false
            // Closing: UIKit takes the cover away at once, as `closeAllCovers` does. iOS still
            // ran the cover's own slide down, off screen, whatever the transaction said, and
            // its transition held every touch until it ended, so a tap right after Back (the
            // dock, the same post again) was lost (release audit T2).
            // Not a cover over another cover (a post, or Post Activity, opened from a profile): SwiftUI, told by `onBack`, then
            // dismissed what was left, the profile, so one Back closed both (2026-12-28). There SwiftUI alone takes it
            // away, its slide down switched off for as long as that takes.
            if self.closes(), let presenter = controller.presentingViewController,
               controller.presentedViewController == nil {
                if presenter.presentingViewController == nil {
                    UIView.performWithoutAnimation { presenter.dismiss(animated: false) }
                } else {
                    UIView.setAnimationsEnabled(false)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { UIView.setAnimationsEnabled(true) }
                }
            }
            kaPostsDismiss { self.onBack() }
            // A thread popping one level swaps its content in place rather than closing: the
            // parent is drawn into this same view, and the picture that was showing beneath
            // the slide IS that parent - so it simply takes the view's place, no animation.
            // Checked a moment later, not on the next turn of the run loop: a cover that's
            // closing hasn't started dismissing by then, so it was put back on screen for a
            // frame before it went - the flash after every swipe back (owner, 2026-11-25). Until
            // then the picture beneath, the same parent, is what shows.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                guard view.window != nil, controller.presentingViewController != nil,
                      controller.isBeingDismissed == false else { return }
                view.transform = .identity
                self.fadeHost?.view.alpha = 1
                self.removeBeneath()
            }
        }
    }

    private func removeBeneath() {
        beneath?.removeFromSuperview()
        dim?.removeFromSuperview()
        beneath = nil
        dim = nil
    }

    private func insertBeneath(in container: UIView, below view: UIView) {
        guard beneath == nil else { return }
        let picture = KaPostsSlideSnapshot.beneathView()
        picture.frame = container.bounds
        picture.transform = .identity
        picture.backgroundColor = .systemBackground
        picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let shade = UIView(frame: container.bounds)
        shade.backgroundColor = .black
        shade.alpha = 0.3
        shade.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.insertSubview(picture, belowSubview: view)
        container.insertSubview(shade, aboveSubview: picture)
        beneath = picture
        dim = shade
    }

    @objc private func handlePan(_ pan: UIScreenEdgePanGestureRecognizer) {
        guard let controller = host, let view = controller.view, let container = view.superview else {
            // gone mid-swipe: quoted posts take taps again (audit 2026-12-26)
            Self.isSwiping = false
            return
        }
        let width = max(container.bounds.width, 1)
        let translation = max(0, pan.translation(in: container).x)
        switch pan.state {
        case .began:
            Self.isSwiping = true
            letGoOfTouch(except: pan)
            insertBeneath(in: container, below: view)
        case .changed:
            view.transform = CGAffineTransform(translationX: translation, y: 0)
            dim?.alpha = 0.3 * (1 - translation / width)
            fadeHost?.view.alpha = 1 - translation / width
        case .ended, .cancelled:
            let velocity = pan.velocity(in: container).x
            if translation > width * 0.33 || velocity > 800 {
                let remaining = Double(max(0.08, min(0.22, (width - translation) / max(velocity, 1200))))
                slideOut(view: view, controller: controller, width: width, duration: remaining)
            } else {
                UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut]) {
                    view.transform = .identity
                    self.dim?.alpha = 0.3
                    self.fadeHost?.view.alpha = 1
                } completion: { _ in
                    Self.isSwiping = false
                    self.removeBeneath()
                }
            }
        default:
            Self.isSwiping = false
        }
    }

    /// Whatever the finger came down on lets go of it: the screen moves with the finger, so a button at its edge (a
    /// quoted post, a picture, the heart) still had it when it lifted, and took the swipe for a tap. The touch itself
    /// says who holds it: looking through the screen's views missed the ones on its list, and a swipe back that began on
    /// a commenter's picture opened their profile for a moment (owner, 2026-12-30).
    private func letGoOfTouch(except pan: UIGestureRecognizer) {
        for recognizer in swipeTouch?.gestureRecognizers ?? [] where recognizer !== pan && recognizer.isEnabled {
            // a list keeps its own: scrolling already waits for this swipe to fail
            if let list = recognizer.view as? UIScrollView,
               recognizer === list.panGestureRecognizer || recognizer === list.pinchGestureRecognizer { continue }
            guard let on = recognizer.view, let screen = host?.view, on.isDescendant(of: screen) else { continue }
            recognizer.isEnabled = false
            recognizer.isEnabled = true
        }
        swipeTouch = nil
    }

    /// The touch a swipe back starts with, for `letGoOfTouch`.
    private weak var swipeTouch: UITouch?

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        swipeTouch = touch
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }

    /// A list's own pan waits for the edge swipe to fail (it does at once for a touch that
    /// didn't start at the edge), so the post doesn't scroll up and down while it's being swiped
    /// back (owner, 2026-11-25).
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer is UIScreenEdgePanGestureRecognizer
            && otherGestureRecognizer is UIPanGestureRecognizer
            && otherGestureRecognizer.view is UIScrollView
    }
}

/// One post's translation as its cell last saw it (`KaPostCellView.translationSeen`).
private struct KaPostTranslationSnapshot: Equatable {
    var state: PostTranslationService.State? = nil
    var showingOriginal = false
}

/// A feed stacked under the one on screen (Following, Feed, Popular): kept alive so it keeps its
/// place and posts, but not redrawn while hidden. Two hidden passes compare equal, so SwiftUI
/// skips the subtree; the pass that shows it again redraws it with what changed meanwhile.
private struct KaPostsHiddenFreeze<Content: View>: View, Equatable {
    let shown: Bool
    @ViewBuilder let content: () -> Content

    static func == (lhs: Self, rhs: Self) -> Bool { !lhs.shown && !rhs.shown }

    var body: some View { content() }
}

/// Redraws `content` when `object` changes. KaPostsView reads a store a single sheet shows
/// through this instead of observing it itself, so the store's changes redraw that sheet, not
/// the whole KaPost screen twice over (Profile and the feed are both KaPostsView roots).
private struct KaPostsObserving<Object: ObservableObject, Content: View>: View {
    @ObservedObject private var object: Object
    private let content: () -> Content

    init(_ object: Object, @ViewBuilder content: @escaping () -> Content) {
        _object = ObservedObject(wrappedValue: object)
        self.content = content
    }

    var body: some View { content() }
}

/// Calls `onSwitch` when the account changes (after the new one is stored, as `onChange` does).
/// Observes the wallet so KaPostsView doesn't have to: a balance change redraws only this.
private struct KaPostsWalletSwitchWatcher: View {
    @ObservedObject private var wallet = WalletManager.shared
    let onSwitch: () -> Void

    init(onSwitch: @escaping () -> Void) {
        self.onSwitch = onSwitch
    }

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .onChange(of: wallet.currentWallet?.publicAddress) { _ in onSwitch() }
    }
}

/// The reply bar's zero-balance look: greyed out, and a tap offers funding instead of sending.
/// Observes the wallet itself, so a balance change redraws this bar only.
private struct KaPostZeroBalanceGate: ViewModifier {
    @ObservedObject private var wallet = WalletManager.shared
    let onBlockedTap: () -> Void

    init(onBlockedTap: @escaping () -> Void) {
        self.onBlockedTap = onBlockedTap
    }

    func body(content: Content) -> some View {
        let blocked = wallet.hasConfirmedZeroChattingBalance
        return content
            .grayscale(blocked ? 1 : 0)
            .opacity(blocked ? 0.45 : 1)
            .overlay {
                if blocked {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            Haptics.impact(.light)
                            onBlockedTap()
                        }
                }
            }
            .animation(.easeInOut(duration: 0.25), value: blocked)
    }
}

// MARK: - KaPost's composer over another screen

/// KaPost's new-post composer over another screen (owner, 2026-11-24): KaPlay's Share to KaPost
/// slides it up over the game instead of leaving for KaPost. Post sends the post at once (there is
/// no feed here for the five-second undo); the X closes it and leaves you where you were.
struct KaPostQuickComposer: View {
    let text: String
    /// Post was tapped: the post is on its way.
    var onPosting: () -> Void = {}
    /// The post's txid, or why it didn't go.
    let onResult: (Result<String, Error>) -> Void

    var body: some View {
        KaPostComposerView(
            onPost: { text in
                onPosting()
                Task { @MainActor in
                    let owner = WalletManager.shared.currentWallet?.publicAddress ?? ""
                    do {
                        let txId = try await KaPostsAPIClient.shared.submitPost(
                            text: text,
                            mentionedPubkeys: await KaPostsView.mentionedPubkeys(in: text),
                            expectedOwner: owner
                        )
                        onResult(.success(txId))
                    } catch {
                        AppLog.log("[KaPosts] Quick post failed: %@", error.localizedDescription)
                        // what was written isn't lost with the closed composer (audit 2027-01-01); one that may have gone out
                        // isn't kept, or it would be posted twice
                        if !(error is SendOutcomeUnknownError) { KaPostsDraftStore.shared.saveRescued(text: text, forWallet: owner) }
                        onResult(.failure(error))
                    }
                }
            },
            initialText: text
        )
    }
}

// MARK: - A post's panels

/// A post's ⋮, its Repost choice, a link tapped in it and the composer's Save Draft / Discard, in the
/// app's panel (owner, 2026-12-05; half sheets before). A post is drawn on many screens (the feeds, a
/// post, profiles, Bookmarks, covers over sheets), so the panel is drawn over the whole window, as a held
/// message's is (`MessageHold`): no screen holds an overlay for it.
@MainActor
final class KaPostPanel: ObservableObject {
    static let shared = KaPostPanel()

    /// Growing out of its button (`open`).
    let menu = PanelMenu()

    /// In the middle of the screen (`ask`): something with no button to grow from.
    struct Question {
        let title: String
        let note: String
        let choices: [FloatingActionMenu.Item]
    }
    @Published private(set) var question: Question?
    @Published fileprivate private(set) var asking = false

    private var host: UIHostingController<AnyView>?
    private weak var source: UIView?
    /// Between putting the panel over the window and opening it, a turn later.
    private var opening = false
    private var watch: AnyCancellable?

    private init() {
        watch = menu.$isOpen.dropFirst().removeDuplicates().sink { [weak self] open in
            if !open { self?.closing() }
        }
    }

    /// A panel of `items` growing out of `view` (the ⋮, Repost, the composer's X); `question` over them.
    func open(_ items: [FloatingActionMenu.Item], from view: UIView?, placement: PanelMenu.Placement,
              question: PanelMenu.Question? = nil) {
        guard let view, let window = view.window, !items.isEmpty, !menu.isOpen, !asking, !opening else { return }
        Haptics.impact(.light)
        source = view
        opening = true
        install(in: window)
        let frame = view.convert(view.bounds, to: nil)
        let items = items.map(afterClosing)
        // a turn later, so it grows from its button
        DispatchQueue.main.async { [self] in
            opening = false
            menu.open(items, selected: nil, at: frame, placement: placement, question: question)
            // another panel was up first: the clear layer goes again (audit 2026-12-26)
            if !menu.isOpen { closing() }
        }
    }

    /// A question in the middle of the screen. Only a choice closes it.
    func ask(_ title: String, note: String, choices: [FloatingActionMenu.Item]) {
        guard let window = Self.keyWindow, !choices.isEmpty, !menu.isOpen, !asking, !opening else { return }
        question = Question(title: title, note: note, choices: choices.map(afterClosing))
        opening = true
        install(in: window)
        DispatchQueue.main.async { [self] in
            opening = false
            asking = true
        }
    }

    fileprivate func answered() {
        guard asking else { return }
        asking = false
        closing()
    }

    /// The button it grew from is gone (its post scrolled away, the screen closed): nothing to grow back into.
    fileprivate func sourceLeft(_ view: UIView) {
        guard source === view, menu.isOpen else { return }
        menu.close()
    }

    /// A link as the panel shows it: whole up to a point, then with its middle cut out. The panel reads
    /// its text as Markdown, so the marks in it are escaped.
    static func shownLink(_ url: URL) -> String {
        var text = url.absoluteString
        if text.count > 240 { text = String(text.prefix(150)) + "\u{2026}" + String(text.suffix(80)) }
        var shown = ""
        for character in text {
            if "\\*_`[]~".contains(character) { shown.append("\\") }
            shown.append(character)
        }
        return shown
    }

    private static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
    }

    private func install(in window: UIWindow) {
        if let host, host.view.window === window {
            host.view.isUserInteractionEnabled = true
            window.bringSubviewToFront(host.view)
            return
        }
        host?.view.removeFromSuperview()
        let host = UIHostingController(rootView: AnyView(
            KaPostPanelHost(panel: self).environment(\.locale, AppLocalization.locale)
        ))
        host.view.backgroundColor = .clear
        host.view.frame = window.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.accessibilityViewIsModal = true
        window.addSubview(host.view)
        host.view.layoutIfNeeded()
        self.host = host
    }

    /// Closed: the screen takes taps again at once, and the panel leaves the window once it has faded.
    private func closing() {
        host?.view.isUserInteractionEnabled = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.removeIfIdle() }
    }

    private func removeIfIdle() {
        guard !menu.isOpen, !asking, !opening else { return }
        host?.view.removeFromSuperview()
        host = nil
        source = nil
        question = nil
    }

    /// A choice runs once the panel is gone: it may open a screen that slides in over a picture of this
    /// one, which must not have the panel in it.
    private func afterClosing(_ item: FloatingActionMenu.Item) -> FloatingActionMenu.Item {
        var item = item
        let action = item.action
        item.action = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                self?.removeIfIdle()
                action()
            }
        }
        return item
    }
}

/// What `KaPostPanel` lays over the window.
private struct KaPostPanelHost: View {
    @ObservedObject var panel: KaPostPanel

    var body: some View {
        Color.clear
            .overlay { PanelMenuOverlay(menu: panel.menu) }
            .panelQuestion(panel.question?.title ?? "", note: panel.question?.note ?? "",
                           isPresented: Binding(get: { panel.asking }, set: { if !$0 { panel.answered() } }),
                           choices: panel.question?.choices ?? [])
    }
}

/// A post's ⋮: tap it, or hold it and slide to a choice (as a card's ⋮, `PanelMenuDots`). In UIKit for
/// the touches: the feed still scrolls from it, and the post under it isn't opened.
private struct KaPostMenuDots: UIViewRepresentable {
    let items: () -> [FloatingActionMenu.Item]

    func makeUIView(context: Context) -> DotsView {
        let view = DotsView()
        view.items = items
        return view
    }

    func updateUIView(_ view: DotsView, context: Context) {
        view.items = items
    }

    final class DotsView: UIView {
        var items: () -> [FloatingActionMenu.Item] = { [] }
        private let dots = UIImageView()
        private var start: CGPoint = .zero

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isAccessibilityElement = true
            accessibilityTraits = .button
            accessibilityLabel = AppLocalization.string("More")
            dots.image = UIImage(systemName: "ellipsis", withConfiguration: UIImage.SymbolConfiguration(textStyle: .subheadline))
            dots.tintColor = .secondaryLabel
            dots.contentMode = .center
            addSubview(dots)
            addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(open)))
            let press = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
            press.minimumPressDuration = 0.22
            addGestureRecognizer(press)
        }

        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            dots.frame = bounds
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { KaPostPanel.shared.sourceLeft(self) }
        }

        override func accessibilityActivate() -> Bool {
            open()
            return true
        }

        @objc private func open() {
            KaPostPanel.shared.open(items(), from: self, placement: .card)
        }

        @objc private func held(_ press: UILongPressGestureRecognizer) {
            let menu = KaPostPanel.shared.menu
            let point = press.location(in: nil)
            let distance = hypot(point.x - start.x, point.y - start.y)
            switch press.state {
            case .began:
                start = point
                open()
            case .changed: menu.slide(to: distance > 16 ? point : nil)
            case .ended: menu.release(at: distance > 16 ? point : nil, movedAway: distance > 40)
            // a call or the like: the menu stays, nothing picked
            case .cancelled: menu.slide(to: nil)
            default: break
            }
        }

        // Not passed on: the post would take the touch as its own tap.
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { dots.alpha = 0.4 }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {}
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { dots.alpha = 1 }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { dots.alpha = 1 }
    }
}

/// Behind a button, taking no touches: where it is, for a `KaPostPanel` to grow from.
struct KaPostPanelAnchor: UIViewRepresentable {
    final class Reference {
        weak var view: UIView?
    }
    let reference: Reference

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        reference.view = view
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        reference.view = view
    }

    final class ProbeView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { KaPostPanel.shared.sourceLeft(self) }
        }
    }
}
